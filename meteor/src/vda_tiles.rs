//! VDA "2× detail": two VDA passes at 392x392, each on one square half of
//! the frame (they overlap in the middle), stitched into one depth map.
//!
//! One 518x294 pass spreads 518 samples across the whole width; the pair
//! spreads about 700, and 392 rows instead of 294, for roughly twice the
//! samples. Each tile keeps its own temporal history. The right tile's
//! depth is fitted to the left's on their overlap (a positive scale and
//! offset, trimmed least squares), then the two are feathered together.
//!
//! The approach comes from the depth-fusion spike (discussion #59); this is
//! its "two square VDA tiles" mode, without the centre-detail experiments.

use std::path::Path;

use crate::nvdec::CuDevicePtr;
use crate::onnx::Backend;
use crate::vda::VdaModel;

/// The stitched map: about the pair's native sample count, at 16:9.
pub const SIZE: (usize, usize) = (696, 392);
/// The graphs' input and output.
const TILE: usize = 392;
/// The tiles disagreed this frame (no positive fit); keep the last map.
pub const DISAGREEMENT: &str = "the two 2× detail tiles disagree on depth";

pub struct VdaTiles {
    left: VdaModel,
    right: VdaModel,
}

/// Where the tiles sit in a frame `sw` x `sh`: the left one's width
/// (the right one ends at the frame's right edge), or None when one tile
/// covers the frame. Square tiles on a 16:9 frame; on wider frames they
/// stretch to keep at least 1/8 of the width overlapping.
pub fn tile_width(sw: usize, sh: usize) -> Option<usize> {
    let width = sh.max((sw * 9).div_ceil(16));
    (width < sw).then_some(width)
}

impl VdaTiles {
    pub fn load(models_dir: &Path, backend: Backend, cache_dir: &Path) -> Result<VdaTiles, String> {
        let left = VdaModel::load_square(models_dir, backend, cache_dir)?;
        let right = VdaModel::load_square(models_dir, backend, cache_dir)?;
        Ok(VdaTiles { left, right })
    }

    pub fn reset(&mut self, reason: &str) {
        self.left.reset(reason);
        self.right.reset(reason);
    }

    pub fn set_edge_softening(&mut self, sigma: f32) {
        self.left.edge_softening = sigma;
        self.right.edge_softening = sigma;
    }

    pub fn description(&self) -> String {
        format!("2 x {}", self.left.description)
    }

    /// Depth for a frame in GPU memory (planar RGB floats in 0..1).
    pub fn infer_device(&mut self, frame: CuDevicePtr, size: (usize, usize)) -> Result<Vec<f32>, String> {
        self.infer(size, |model, columns| model.infer_device_columns(frame, size, columns))
    }

    /// Depth for an RGB24 frame in system memory.
    pub fn infer_rgb(&mut self, rgb: &[u8], size: (usize, usize)) -> Result<Vec<f32>, String> {
        self.infer(size, |model, columns| model.infer_rgb_columns(rgb, size, columns))
    }

    fn infer(
        &mut self,
        (sw, sh): (usize, usize),
        mut run: impl FnMut(&mut VdaModel, (usize, usize)) -> Result<crate::vda::StepReport, String>,
    ) -> Result<Vec<f32>, String> {
        let Some(width) = tile_width(sw, sh) else {
            let report = run(&mut self.left, (0, sw))?;
            let depth = self.left.download_depth(report.depth)?;
            return Ok(resize(&depth, (TILE, TILE), SIZE));
        };
        let report = run(&mut self.left, (0, width))?;
        let left = self.left.download_depth(report.depth)?;
        let report = run(&mut self.right, (sw - width, width))?;
        let right = self.right.download_depth(report.depth)?;
        stitch(&left, &right, sw, width, SIZE)
    }
}

/// Bilinear resize with pixel centres aligned.
fn resize(src: &[f32], (sw, sh): (usize, usize), (w, h): (usize, usize)) -> Vec<f32> {
    let mut out = Vec::with_capacity(w * h);
    for y in 0..h {
        for x in 0..w {
            out.push(sample(src, (sw, sh), (x as f32 + 0.5) * sw as f32 / w as f32 - 0.5, (y as f32 + 0.5) * sh as f32 / h as f32 - 0.5));
        }
    }
    out
}

/// Bilinear sample at pixel coordinates, clamped to the edges.
fn sample(src: &[f32], (w, h): (usize, usize), fx: f32, fy: f32) -> f32 {
    let fx = fx.clamp(0.0, (w - 1) as f32);
    let fy = fy.clamp(0.0, (h - 1) as f32);
    let (x0, y0) = (fx as usize, fy as usize);
    let (x1, y1) = ((x0 + 1).min(w - 1), (y0 + 1).min(h - 1));
    let (tx, ty) = (fx - x0 as f32, fy - y0 as f32);
    let top = src[y0 * w + x0] * (1.0 - tx) + src[y0 * w + x1] * tx;
    let bottom = src[y1 * w + x0] * (1.0 - tx) + src[y1 * w + x1] * tx;
    top * (1.0 - ty) + bottom * ty
}

/// Joins the left tile (frame columns 0..width) and the right one
/// (sw - width..sw) into one map `out` in size, in the left tile's units.
pub fn stitch(left: &[f32], right: &[f32], sw: usize, width: usize, (w, h): (usize, usize)) -> Result<Vec<f32>, String> {
    if left.len() != TILE * TILE || right.len() != TILE * TILE || width >= sw || 2 * width <= sw || w < 16 || h < 16 {
        return Err("2× detail: tiles and frame don't match".into());
    }
    if left.iter().chain(right).any(|v| !v.is_finite()) {
        return Err("2× detail: non-finite depth".into());
    }
    let start = (sw - width) as f32; // the right tile's first column
    let end = width as f32; // the left tile's last column, plus one
    let scale_x = TILE as f32 / width as f32;
    let source_x = |x: usize| (x as f32 + 0.5) * sw as f32 / w as f32 - 0.5;
    let tile_y = |y: usize| (y as f32 + 0.5) * TILE as f32 / h as f32 - 0.5;
    let at_left = |sx: f32, y: usize| sample(left, (TILE, TILE), (sx + 0.5) * scale_x - 0.5, tile_y(y));
    let at_right = |sx: f32, y: usize| sample(right, (TILE, TILE), (sx - start + 0.5) * scale_x - 0.5, tile_y(y));

    // Pairs (right, left) on every other pixel of the overlap.
    let mut pairs = Vec::new();
    for y in (0..h).step_by(2) {
        for x in (0..w).step_by(2) {
            let sx = source_x(x);
            if sx >= start && sx < end {
                pairs.push((f64::from(at_right(sx, y)), f64::from(at_left(sx, y))));
            }
        }
    }
    let (scale, offset) = robust_fit(&pairs).ok_or(DISAGREEMENT)?;

    let mut out = Vec::with_capacity(w * h);
    for y in 0..h {
        for x in 0..w {
            let sx = source_x(x);
            let fitted = || at_right(sx, y) * scale + offset;
            out.push(if sx < start {
                at_left(sx, y)
            } else if sx >= end {
                fitted()
            } else {
                let t = (sx - start) / (end - start);
                let t = t * t * (3.0 - 2.0 * t);
                at_left(sx, y) * (1.0 - t) + fitted() * t
            });
        }
    }
    Ok(out)
}

/// left ≈ scale * right + offset, refitted five times on the 85% of pairs
/// that fit best. None unless the scale comes out positive.
fn robust_fit(pairs: &[(f64, f64)]) -> Option<(f32, f32)> {
    let mut keep = vec![true; pairs.len()];
    let (mut scale, mut offset) = (1.0, 0.0);
    let mut errors = Vec::with_capacity(pairs.len());
    for _ in 0..5 {
        let (mut n, mut sx, mut sy, mut xx, mut xy) = (0.0, 0.0, 0.0, 0.0, 0.0);
        for (&(x, y), _) in pairs.iter().zip(&keep).filter(|(_, k)| **k) {
            n += 1.0;
            sx += x;
            sy += y;
            xx += x * x;
            xy += x * y;
        }
        if n < 8.0 {
            return None;
        }
        let spread = xx - sx * sx / n;
        // A flat overlap says nothing about scale: keep 1, match the means.
        scale = if spread > 1e-10 { (xy - sx * sy / n) / spread } else { 1.0 };
        offset = (sy - scale * sx) / n;
        errors.clear();
        errors.extend(pairs.iter().map(|(x, y)| (x * scale + offset - y).abs()));
        let rank = errors.len() * 85 / 100;
        let threshold = *errors.clone().select_nth_unstable_by(rank, f64::total_cmp).1;
        for (k, e) in keep.iter_mut().zip(&errors) {
            *k = *e <= threshold;
        }
    }
    (scale.is_finite() && offset.is_finite() && scale > 0.0).then_some((scale as f32, offset as f32))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A tile's view of a scene whose depth rises left to right across a
    /// 1280-wide frame, in the tile's own (scale, offset) units.
    fn tile(x0: usize, width: usize, scale: f32, offset: f32) -> Vec<f32> {
        (0..TILE * TILE)
            .map(|i| {
                let sx = x0 as f32 + ((i % TILE) as f32 + 0.5) * width as f32 / TILE as f32 - 0.5;
                (sx / 1280.0) * scale + offset
            })
            .collect()
    }

    #[test]
    fn square_tiles_on_16_9() {
        assert_eq!(tile_width(1280, 720), Some(720));
        assert_eq!(tile_width(1920, 1080), Some(1080));
        // 32:9 stretches the tiles to keep an overlap.
        assert_eq!(tile_width(1280, 360), Some(720));
        // Square and portrait frames take one tile.
        assert_eq!(tile_width(720, 720), None);
        assert_eq!(tile_width(720, 1280), None);
    }

    #[test]
    fn stitching_matches_the_right_tile_to_the_left() {
        let width = 720;
        let left = tile(0, width, 1.0, 0.0);
        // Same scene, but the right tile's model chose other units.
        let right = tile(1280 - width, width, 3.0, 5.0);
        let map = stitch(&left, &right, 1280, width, SIZE).unwrap();
        assert_eq!(map.len(), SIZE.0 * SIZE.1);
        for row in map.chunks_exact(SIZE.0) {
            assert!(row.windows(2).all(|p| p[1] >= p[0] - 1e-4), "not monotonic");
            // Back in the left tile's units across the whole width.
            assert!((row[0] - 0.0).abs() < 0.01 && (row[SIZE.0 - 1] - 1.0).abs() < 0.01, "{} {}", row[0], row[SIZE.0 - 1]);
        }
    }

    #[test]
    fn disagreeing_tiles_are_reported() {
        let left = tile(0, 720, 1.0, 0.0);
        let right = tile(560, 720, -1.0, 0.0);
        assert_eq!(stitch(&left, &right, 1280, 720, SIZE).unwrap_err(), DISAGREEMENT);
    }

    #[test]
    fn bad_input_is_rejected() {
        let ok = tile(0, 720, 1.0, 0.0);
        let mut nan = ok.clone();
        nan[7] = f32::NAN;
        assert!(stitch(&ok, &nan, 1280, 720, SIZE).is_err());
        assert!(stitch(&[], &ok, 1280, 720, SIZE).is_err());
        assert!(stitch(&ok, &ok, 1280, 640, SIZE).is_err(), "no overlap");
    }

    #[test]
    fn flat_overlap_keeps_unit_scale() {
        let flat = vec![0.5; TILE * TILE];
        let shifted = vec![0.7; TILE * TILE];
        let map = stitch(&flat, &shifted, 1280, 720, SIZE).unwrap();
        assert!(map.iter().all(|v| (v - 0.5).abs() < 1e-5));
    }
}
