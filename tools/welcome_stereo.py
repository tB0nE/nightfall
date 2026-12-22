#!/usr/bin/env python3
"""Make the per-eye lookup maps behind the stereo welcome backgrounds.

For each welcome image this writes `<name>.stereo.png` beside it. Its red
channel tells the left eye, and its green channel the right eye, where along
the row to read the picture for every pixel. welcome_background.gdshader
scales those offsets at run time to the screen's real size, so the far
scenery always sits at a comfortable depth behind the menu.

How the map is made:

1. Depth Anything V2 Large estimates relative inverse depth (disparity).
2. That becomes "farness": 0 for the nearest content, which stays on the
   screen with the menu, and 1 for the sky, which sits furthest behind it.
3. Each eye's view is made by moving every pixel sideways by its farness,
   half the shift per eye, the nearer pixel winning where two land on one.
4. Gaps opened behind near edges are filled from the farther side, so the
   background stretches into them rather than the foreground.

Offsets are stored for a half shift of REFERENCE_HALF_SHIFT_PX pixels of the
image, as 0.5 + 0.5 * offset / REFERENCE_HALF_SHIFT_PX in 8 bits.

Run with a Python that has torch, transformers, numpy and Pillow:

    python tools/welcome_stereo.py src/assets/early_twilight.png ...
    python tools/welcome_stereo.py --preview build/welcome_stereo src/assets/*.png

--flat NAME (repeatable) puts a whole picture at the far depth instead of
estimating it, for pictures with nothing in front, like an open sky.
"""
import argparse
import pathlib

import numpy as np
from PIL import Image

# Must match welcome_background.gdshader's reference_half_shift_px.
REFERENCE_HALF_SHIFT_PX = 32.0
MODEL = "depth-anything/Depth-Anything-V2-Large-hf"


def estimate_disparity(image: Image.Image) -> np.ndarray:
    import torch
    from transformers import AutoImageProcessor, AutoModelForDepthEstimation

    processor = AutoImageProcessor.from_pretrained(MODEL, local_files_only=True)
    model = AutoModelForDepthEstimation.from_pretrained(MODEL, local_files_only=True)
    device = "cuda" if torch.cuda.is_available() else "cpu"
    model = model.to(device).eval()
    # A larger input than the default 518 keeps thin branches and leaves.
    w, h = image.size
    short = 770
    size = {"height": int(round(short / 14)) * 14, "width": int(round(short * w / h / 14)) * 14}
    inputs = processor(images=image, return_tensors="pt", size=size, keep_aspect_ratio=False,
                       ensure_multiple_of=14, do_resize=True)
    with torch.no_grad():
        out = model(**{k: v.to(device) for k, v in inputs.items()}).predicted_depth
    out = torch.nn.functional.interpolate(out[:, None], size=(h, w), mode="bicubic", align_corners=False)
    return out[0, 0].float().cpu().numpy()


def farness_from_disparity(disp: np.ndarray) -> np.ndarray:
    far = np.percentile(disp, 1.0)
    near = np.percentile(disp, 99.5)
    n = np.clip((disp - far) / max(near - far, 1e-6), 0.0, 1.0)
    return 1.0 - n


def eye_offsets(farness: np.ndarray, sign: float, half_shift: float) -> np.ndarray:
    """Source x minus target x for each pixel of one eye, in pixels."""
    h, w = farness.shape
    sub = 4
    xs = np.arange(w * sub, dtype=np.float64) / sub
    out = np.empty((h, w), dtype=np.float64)
    for y in range(h):
        f = np.interp(xs, np.arange(w), farness[y])
        t = np.rint(xs + sign * f * half_shift).astype(np.int64)
        ok = (t >= 0) & (t < w)
        t, s, fo = t[ok], xs[ok], f[ok]
        # Per target pixel keep the nearest source (smallest farness).
        order = np.lexsort((fo, t))
        t, s, fo = t[order], s[order], fo[order]
        first = np.unique(t, return_index=True)[1]
        src = np.full(w, np.nan)
        far_of = np.full(w, np.nan)
        src[t[first]] = s[first]
        far_of[t[first]] = fo[first]
        hole = np.isnan(src)
        if hole.any():
            idx = np.arange(w)
            # Nearest filled pixel on each side.
            left_i = np.where(~hole, idx, -1)
            left_i = np.maximum.accumulate(left_i)
            right_i = np.where(~hole, idx, w)
            right_i = np.minimum.accumulate(right_i[::-1])[::-1]
            for x in np.nonzero(hole)[0]:
                li, ri = left_i[x], right_i[x]
                candidates = []
                if li >= 0:
                    candidates.append((far_of[li], src[li] + (x - li)))
                if ri < w:
                    candidates.append((far_of[ri], src[ri] - (ri - x)))
                # The farther neighbour is what a near edge uncovered.
                src[x] = max(candidates)[1] if candidates else x
        out[y] = src - np.arange(w)
    return out


def encode(left: np.ndarray, right: np.ndarray) -> Image.Image:
    def q(o):
        return np.clip(np.rint((0.5 + 0.5 * o / REFERENCE_HALF_SHIFT_PX) * 255.0), 0, 255).astype(np.uint8)
    rgb = np.dstack([q(left), q(right), np.zeros_like(q(left))])
    return Image.fromarray(rgb, "RGB")


def render_eye(image: np.ndarray, offsets: np.ndarray, scale: float) -> np.ndarray:
    h, w = offsets.shape
    xs = np.clip(np.arange(w)[None, :] + offsets * scale, 0, w - 1)
    x0 = np.floor(xs).astype(int)
    x1 = np.minimum(x0 + 1, w - 1)
    a = (xs - x0)[..., None]
    rows = np.arange(h)[:, None]
    return (image[rows, x0] * (1 - a) + image[rows, x1] * a).astype(np.uint8)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("images", nargs="+", type=pathlib.Path)
    ap.add_argument("--flat", action="append", default=[], help="image stem to place wholly at the far depth")
    ap.add_argument("--preview", type=pathlib.Path, help="also write depth, side-by-side and anaglyph previews here")
    ap.add_argument("--preview-half-shift", type=float, default=12.0,
                    help="half shift in image pixels for the previews (12 = the default 2.24 m screen)")
    args = ap.parse_args()
    for path in args.images:
        image = Image.open(path).convert("RGB")
        if path.stem in args.flat:
            farness = np.ones((image.height, image.width))
        else:
            farness = farness_from_disparity(estimate_disparity(image))
        left = eye_offsets(farness, -1.0, REFERENCE_HALF_SHIFT_PX)
        right = eye_offsets(farness, 1.0, REFERENCE_HALF_SHIFT_PX)
        out = path.with_name(path.stem + ".stereo.png")
        encode(left, right).save(out, optimize=True)
        print(f"{out}: farness mean {farness.mean():.2f}")
        if args.preview:
            args.preview.mkdir(parents=True, exist_ok=True)
            px = np.asarray(image)
            scale = args.preview_half_shift / REFERENCE_HALF_SHIFT_PX
            le, re = render_eye(px, left, scale), render_eye(px, right, scale)
            Image.fromarray((farness * 255).astype(np.uint8)).save(args.preview / f"{path.stem}-farness.png")
            Image.fromarray(np.hstack([le, re])).save(args.preview / f"{path.stem}-sbs.jpg", quality=90)
            ana = np.dstack([le[..., 0], re[..., 1], re[..., 2]])
            Image.fromarray(ana).save(args.preview / f"{path.stem}-anaglyph.jpg", quality=90)


if __name__ == "__main__":
    main()
