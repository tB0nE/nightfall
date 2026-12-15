# Controller models and stereo welcome backgrounds

Branch `feat/controller-models-stereo-welcome`, from `release/0.9.3`.

## Controller models

Projectionless builds removed the Touch Plus models in August 2026. There is no
3D scene to draw them in, and an earlier offscreen-render approach (the
hand-skeleton capture) cost too much. With frame time now comfortable, they
return as an option, on by default.

- Settings → Input → **Controller Models** (`controller/models`, default on).
  Off gives today's behaviour: markers and rays only.
- `src/composition_controller_models.gd`: one quad layer per eye (2 layers in
  all; Quest's limit is 16). Each eye's quad is fitted around the shown models
  as seen from that eye. A camera at the eye, with an off-axis frustum through
  the quad, renders the models into a 1024² viewport (2× MSAA) in a world of
  their own. The result is real stereo depth with no projection layer.
- Sort order 1002: above screens, menus, keyboard and rays, because a
  controller in hand is nearer than any of them.
- Fades with the existing per-hand inactivity alpha (`main._hand_alpha`). A
  model below 3% alpha isn't drawn. With nothing to draw, the viewports stop
  updating and the quads shrink to nothing, so no visibility toggling and no
  swapchain churn. The setting itself does toggle layer visibility, which
  removes the layers from the frame (this is rare).
- Shown only for Meta Touch interaction profiles (the profile name contains
  `touch`). Hidden while hands own the pointers. The models also stay visible in
  controller (gamepad) mode.
- Assets: `models/controller_models/` (mesh without skeleton, base colour at
  1024 px, about 350 KB), generated from the excluded FBX by
  `tools/export_controller_models.gd`.
- Mesh-projection builds: the setting shows or hides the existing FBX models.

## Stereo welcome backgrounds

- `tools/welcome_stereo.py` runs Depth Anything V2 Large offline and writes
  `src/assets/<name>.stereo.png`. The R and G channels hold the per-eye
  horizontal offsets, from a forward warp with occlusion handling. The two
  sky-only pictures are built `--flat`: everything at the same distance, behind
  the screen.
- `src/shaders/welcome_background.gdshader` samples the picture with each eye's
  offset. The background moves from the welcome viewport into each composition
  viewport; the welcome viewport becomes transparent.
- On welcome, the primary screen shows its left/right eye layers (stereo mode
  0, welcome texture), independent of the AI 3D setting.
- The far scene sits about twice as far away as the screen, set by the screen's
  current width.

## Verification

- [x] `tools/verify.py unit` (240 Rust, all GDScript)
- [x] Offscreen render of both eye views of the models (framing, texture, parallax)
- [ ] `tools/verify.py xr`: per-eye welcome view and no script errors (blocked on
      2026-12-15: the RTX 3090 needed a reset after an Xid 51 fault mid-run)
- [ ] Headset: welcome depth on all four backgrounds, and that text edges are
      clean with Sharpen on
- [ ] Headset: models track without lag or swim, fade when set down and return
      when picked up; toggle; hand tracking hides them; frame time is
      unchanged when they're faded
