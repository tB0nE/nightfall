# PC VR hand tracking

Status: in progress (2026-12-05), branch `feat/pcvr-hand-tracking`.

## Problem

In PC VR through Meteor (VRChat on Windows), only controllers work. With the
controllers put down, the game gets no hands at all. Nightfall's own Tracking
option isn't the cause: it only chooses what points at Nightfall's screens.

Why:

- The headset sends Meteor the controllers' grip and aim poses, triggers, sticks
  and buttons (`NFXJ`, `extensions/nightfall-xr/src/pcvr_projection_test.cpp`),
  read from Godot's OpenXR actions. Nothing else.
- With hands, those actions have no pose: the action map binds the OpenXR hand
  profile (`/interaction_profiles/ext/hand_interaction_ext`), but
  `project.godot` never enabled `XR_EXT_hand_interaction`, so the Quest offers
  no hand controller. Nightfall's own hand pointer reads the hand joints and
  Meta's aim state instead, which never reach the PC.
- The Windows SteamVR driver (`test/steamvr-driver/driver.cpp`) shows two Touch
  controllers and has no hand skeleton, so VRChat can't show finger tracking.

## How WiVRn does it

- The Quest sends 26 joints per hand (`from_headset::hand_tracking` in
  `common/wivrn_packets.h`): pose, velocities, radius, flags, tagged with a
  hand or controller data source.
- The Monado server exposes each hand both as joints (`XR_EXT_hand_tracking`)
  and as an `XR_EXT_hand_interaction` controller (pinch, poke, grasp, aim).
- VRChat runs through xrizer, which builds SteamVR's 31-bone hand from the
  joints (`src/input/skeletal.rs`), with curls from the joint angles, or
  estimates fingers from button touches when there are only controllers.

Meteor on Windows uses SteamVR with its own driver instead of xrizer, so the
driver has to build the 31-bone hand itself, as Virtual Desktop's
`CHandSkeletonShimDriver` does.

## Plan

### Stage A: hands as controllers (headset only)

When a hand's controller isn't tracked, the PC VR provider fills that hand's
controller sample from hand tracking instead, so the existing `NFXJ` path and
the Meteor already installed send it unchanged:

- Grip pose from the palm joint, turned into the OpenXR grip convention (+X
  normal to the palm, -Z through the curled fingers from little finger to
  thumb).
- Aim pose and pinch from Meta's hand aim (`XR_FB_hand_tracking_aim`, already
  enabled): index pinch as the trigger, middle pinch as the grip.

Enabling `XR_EXT_hand_interaction` in Godot instead would give the same poses
from the runtime, but it changes Nightfall's own input in about 25 places
(pinch would read as a trigger for the gamepad mapping, keyboard and pointer
clicks). The provider's own `XrHandTrackerEXT` keeps Nightfall untouched, and
stage B needs it for the joints anyway.

### Stage B: finger tracking on Windows

1. **Headset:** send the 26 joints the stage A trackers already locate.
   Finger estimates while controllers are held need
   `XR_EXT_hand_tracking_data_source`; Godot's setting would also keep its own
   hand trackers live with controllers, which changes Nightfall's hand/controller
   switching, so decide that separately.
2. **Wire:** a new `NFXK` request (hand joints, version 1, 1504 bytes): the
   usual 32-byte header, then per hand a 4-byte flags word (bit 0 joints valid,
   bit 1 from a controller), 4 reserved bytes, and 26 joints of position xyz and
   orientation xyzw (floats). The endpoint answers it like `NFXJ`.
3. **Negotiation:** Meteor's control replies say `hand_joints: true`; only
   then does the headset add `hand_joints: true` to `configure_video` (older
   Meteors refuse unknown fields). Meteor sets `METEOR_XR_HAND_JOINTS=1` for
   the runtime only when the headset said so, so an older headset is never
   asked for `NFXK` (its endpoint would drop the connection). Meteor's relay
   and payload checks accept `NFXK` and its size.
4. **Bridge:** asks for `NFXK` after `NFXJ` when the flag is set and exports
   `meteor_tracking_hand_v1(hand, at_ns, joints[182], flags, stamp)`.
5. **Driver:** a skeleton component on each controller
   (`/input/skeleton/left|right`, `/skeleton/hand/left|right`, base
   `/pose/raw`), created only when `METEOR_XR_HAND_JOINTS` is set, so older
   headsets keep today's button-only Touch controllers. Each frame,
   `test/steamvr-driver/hand_skeleton.h` makes the joints relative to the
   controller's raw pose and converts them to SteamVR's 31 bones (the
   conversion Monado's SteamVR driver, ALVR and xrizer use), and both motion
   ranges are updated. Tracking level Partial, as Index controllers report.
   Without joints (controllers held), the hand is posed from the buttons:
   index from the trigger, the other fingers from the grip, the thumb from the
   face buttons and stick.

### Stage C: Linux

Meteor's Linux runtime is Monado-based: give its controller devices hand
tracking inputs fed from the same joints, so xrizer builds VRChat's skeleton as
it does with WiVRn.

## Testing

- Native unit tests: the `NFXK` wire (encode, accept, reject bad sizes,
  non-finite values, non-unit quaternions, replays), joint-to-bone conversion
  with a recorded Quest hand.
- Rust: `xr_data` and `xr_relay` accept `NFXK`, refuse other sizes; the
  negotiation sets the flag only when offered.
- GDScript suite.
- Headset (user): Nightfall's own hand pointer still works; in VRChat on
  Windows, hands move the avatar's hands and pinch clicks (stage A); fingers
  curl (stage B), with controllers and with hands.

## Progress

- 2026-12-05: plan written.
- 2026-12-05: stages A and B implemented on `feat/pcvr-hand-tracking`,
  not yet tried in a headset:
  - headset: hand trackers, controller emulation, joints in `NFXK`
    (`pcvr_meteor_hands.h`, `pcvr_projection_test.cpp`, the endpoint and relay
    client); the Android extension builds.
  - bridge: `meteor_tracking_hand_v1`, tested against the synthetic endpoint
    (`test/test_meteor_tracking_endpoint.py`).
  - Meteor: `NFXK` in `xr_data`/`xr_relay`, the `hand_joints` negotiation and
    `METEOR_XR_HAND_JOINTS` on Windows (`cargo test` passes; the Windows-only
    files couldn't be compiled here: no MinGW).
  - client: `hand_joints` in `configure_video` when Meteor offers it
    (`test/test_pcvr_hand_joints_offer.gd`).
  - driver: skeleton component and `hand_skeleton.h`
    (`hand_skeleton_test.cpp`, run by `test/run_native_unit_tests.sh`); checked
    against the OpenVR header, not yet built on Windows.
- To check on Windows: that `{oculus}/input/touch_profile.json` exposes the
  skeleton inputs, the hand's orientation in VRChat (the bone conversion
  follows the reference drivers but is untried here), and that Nightfall's own
  hand pointer still works.
- 2026-12-18: stage A tried in VRChat on Linux: hands move and pinch clicks,
  but fingers only take a few poses (xrizer's estimate from buttons).
- 2026-12-18: stage C built, not yet tried in a headset:
  - `test/monado_hand_tracking.patch` with `test/monado_hand_dispatch.h`: with
    `METEOR_XR_HAND_JOINTS`, the simulated Touch controllers get the
    unobstructed and conforming hand-tracking inputs, answer
    `get_hand_tracking` from the bridge's `meteor_tracking_hand_v1` (wrist as
    the hand pose, joints relative to it, as WiVRn does), and take the hand
    roles, so Monado offers `XR_EXT_hand_tracking` and xrizer builds the
    skeleton from the joints. Without joints the hand is inactive and xrizer
    keeps its estimate.
  - Meteor sets `NIGHTFALL_XR_HAND_JOINTS` for the Linux runtime when the
    headset offered joints; `run_monado_nvenc_spike.py` turns it into
    `METEOR_XR_HAND_JOINTS`.
  - `test/run_monado_hand_dispatch_test.sh` tests the conversion against the
    pinned Monado's math (in the XR build image).
  - The XR runtime bundle needs rebuilding (`build_meteor_xr_bundle.sh`) and
    reinstalling (`nightfall-meteor --install-xr-runtime`).
- 2026-12-18: first try of stage C hung VRChat's start: the headset's
  tracking channel (`meteor_xr_data.h`) sealed replies only up to 192 bytes,
  so the first 1504-byte NFXK reply failed and the headset dropped tracking
  (a stage B bug too). Fixed, with `meteor_xr_data_bound_test.cpp`.
  Left for later: when tracking fails at start, `simulated_hmd_create`
  returns NULL and `simulated_open_system_impl` dereferences it, so
  monado-service crashes and the game waits instead of failing quickly.
- 2026-12-22: stage B tried in VRChat on Windows (launched from Steam in the
  desktop stream), APK `0.9.2-dev+a1d95125`:
  - First, VRChat started in desktop mode every time. Meteor now sends
    `METEOR_XR_HAND_JOINTS` in the SteamVR bootstrap settings, and the driver's
    allow-list (`bootstrap.h`) refused the whole session over the unknown key,
    so SteamVR found no headset. Fixed; `driver_accepts_every_key_meteor_sends`
    in `xr_steamvr_windows.rs` checks Meteor's keys against the driver's list.
  - A runtime staged before stage B lacks `meteor_tracking_hand_v1` in
    `meteor-windows-tracking.dll` ("Missing Meteor tracking export"). The
    installer rebuilds it; hand-updated installs need it copied too.
  - Then fingers followed the hands, but snapped to the open button pose
    whenever the headset sent no joints (it sends a hand only when all 26 are
    valid; out of view, or one joint unsure). The driver now keeps the last
    tracked fingers until new ones come (`Hold` in `hand_skeleton.h`) and
    poses them from buttons only with a controller in the hand (its stick
    reports; a hand acting as a controller never does). It logs per hand every
    10 s how many frames were tracked, held or from buttons; both hands were
    tracked in nearly every frame.
  - A flat hand with fingers together still shows spread fingers. Joints were
    tracked throughout, so this is VRChat's Hand Open gesture or the avatar's
    animation for it (VRChat may not show splay from SteamVR); accepted.
