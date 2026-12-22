# Features others have that Nightfall doesn't

Status: list, 2026-12-05. Compared with Virtual Desktop, Immersed, Moonlight
XR and WiVRn + WayVR while preparing a comparison table for Reddit.

Ordered from easiest to hardest. Rough estimates for one developer, testing
included.

1. **Virtual surround sound** (about 1–3 days). Merged into `release/0.9.3`.
   Listened to on the headset 2026-12-22 with `tools/surround_test.py` (a
   window on the Linux PC that plays a spoken name and noise on one speaker
   at a time, through the host's 5.1/7.1 output): "seems alright".
   The tool plays through `pw-play`: `paplay` folded raw 5.1/7.1 into front
   left/right, and WirePlumber reapplies a saved per-app volume.
   - Nightfall already decodes 5.1 from the host but mixed it to plain stereo
     (`addons/nightfall-stream/src/audio/audio_renderer.cpp`), and always asked
     the host for stereo.
   - Ask the host for 5.1/7.1 when the user picks it, and play each channel as
     a virtual speaker around the screen in the headphones. The speakers stay
     at the screen when you turn your head. Moonlight XR has virtual 5.1/7.1.

2. **Finish PC VR hand tracking** (Windows: testing; Linux: about a week).
   - Built on `feat/pcvr-hand-tracking`
     ([plan](pcvr-hand-tracking.md)); needs a VRChat test on Windows.
   - Linux (stage C): feed the same joints into Meteor's Monado runtime.

3. **AV1 for PC VR** (about a week).
   - The headset receiver only knows H.264/HEVC
     (`extensions/nightfall-xr/src/pcvr_meteor_receiver.cpp`); Meteor refuses
     other codecs (`meteor/src/xr_control.rs`).
   - Most of the work is Meteor's encoders: NVENC (RTX 40+), VA-API/AMF on
     AMD (RX 7000+), Intel Arc.
   - Quest 3/3S only: Quest 2 can't decode AV1.
   - Desktop and game streaming already uses AV1 where host and headset
     support it.

4. **Eye and face tracking in PC VR** (about 1–2 weeks).
   - Same path as hand joints.
   - Games mostly read face tracking through VRCFaceTracking (VRChat), so it
     needs that connection too.
   - Only Quest Pro has eye and face tracking.

5. **Video player** (about 1–2 weeks for the basics).
   - Nightfall's decoders, screens and SBS modes do most of the work.
   - Needed: picking files on the headset (storage permission), Meteor serving
     PC files with seeking, playback controls. 180°/360° adds about a week.

6. **Body tracking in PC VR** (about 2–3 weeks).
   - Meta's body tracking on the headset; hip and feet trackers in the SteamVR
     driver and in Monado on Linux.
   - Meta infers the legs, so quality is mixed, but VRChat full-body users
     care.

7. **Virtual environments** (about 2–4 weeks per good one).
   - Small code; the time is art and frame rate, since the Quest is already
     busy with the stream, AI 3D and passthrough. Bought or commissioned assets
     cut this a lot. A cinema room is on the roadmap.

8. **More headsets: Pico, Galaxy XR** (about 2–4 weeks each, with hardware).
   - Godot's OpenXR makes the basics portable, but Nightfall uses several
     Meta-only extensions (hand aim, passthrough, SpaceWarp later) that need
     fallbacks. Each adds a store listing and testing.

9. **Frame smoothing / SpaceWarp** (about 4–8 weeks, risky).
   - Plan and groundwork on `spike/pcvr-spacewarp`
     (`docs/plans/active/pcvr-headset-frame-synthesis.md` there).
   - Stage 1, whether Nightfall can drive Meta's SpaceWarp from Godot's frame
     loop at all, could fail and force Nightfall to warp frames itself. Test
     stage 1 (1–2 days) before committing.

10. **Virtual webcam for meetings** (about 3–6 weeks).
    - A virtual camera on each PC system: v4l2loopback on Linux, Windows 11's
      virtual camera API, a signed camera extension on macOS.
    - Plus deciding what it shows: Quest 3's passthrough camera or an avatar.

11. **Shared screens / co-working** (months).
    - Accounts, rooms, relay servers (an ongoing cost), voice, avatars,
      moderation. Immersed's whole business; probably not worth competing on.

## Suggested order

1–3 are quick wins that also improve the comparison table. Then the video
player and environments are what most people would notice. SpaceWarp is the
most valuable for PC VR; do its cheap stage 1 test first.
