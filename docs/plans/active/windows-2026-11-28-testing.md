# Windows rebuild and regression triage — 2026-11-28

Branch: `fix/windows-post-091-testing`, based on `origin/main` at `0fb8a30`.
The previous Windows PCVR branch is already merged. This checkout includes
the subsequent store/first-run changes and the shared macOS tray work.

Current interpretation (supersedes earlier short-run conclusions): the local
single-target HDR/selection fix passed its virtual-secondary negotiation test.
Flat-video redraw changes are installed in APK 90108, but short A/B repeat
counts are phase-confounded and are not release-grade proof of a general pacing
fix. Offline phase analysis now demonstrates strong phase dependence; the
exact hardware clock mismatch is unmeasured. No presentation buffer or AI 3D
policy change has been enabled. See the final sections for fresh AI evidence,
invalidated stage comparisons and longer-baseline preparation.

## TensorRT/VDA rebuild

PR #114 / commit `52a9fc5` adds Windows builder-resource pins for SM75, SM80,
SM89, SM90, SM100 and SM120 alongside SM86. The previous Windows catalog only
offered SM86, rejecting otherwise supported RTX 20/40/50-series cards before
downloading. This fix is already merged; no duplicate runtime change is needed.

Built release installer:
`meteor/target/windows-release/Nightfall-Meteor-0.9.1-Setup-x64.exe`

SHA-256: `8a84cd5a51c8fc9fefa1b090b3e861a3f446dee52218be22d54f3a5e27f334ba`.
It retains version 0.9.1. It has not been installed or uploaded to a release.
The previous shared G: build directory was unavailable.

Validation:

- 231 Windows release Rust tests passed, including
  `download::tests::picks_the_builder_resource` (SM120 selection).
- Geometry, bootstrap, native pipe, registration preview and release-app checks
  passed in `meteor/target/windows-steamvr-integration/summary.json`.
- Relocated fresh-profile package setup and bundled-host startup passed in
  `meteor/target/windows-packaged-{setup,host}-summary.json`.
- The package check still required the intentionally removed Windows xrizer
  DLL. Updated that obsolete expectation; Monado/OpenXR and SteamVR DLL loading
  remain checked.
- Local hardware is RTX 3090. This is not physical RTX 50-series inference
  validation. Connected Quest has Nightfall 0.9.1, versionCode 90103; its app was
  not running when inspected. No Quest update or pairing reset was performed.

## PR regression review

Reviewed isolated checkouts; neither PR was merged or added to the installer.
Reviews have not been posted to GitHub.

### #111 — remember the selected host

Head `b1b5826`. No blocking finding in the reviewed change. Saving the selected
paired host's unique ID addresses two hosts sharing an IP but using different
ports. Pairing a new host remains on the existing path. The change applies to
Quest as well as Frame. Full GDScript suite passed.

### #112 — Steam Frame/Linux fixes

Head `a3fcc11`. Full GDScript suite passed. The new scan-guard source compiles
with warnings-as-errors in both its Linux implementation and its non-Linux
no-op branch. This is not a full native Quest build or physical Frame test.
The CMake source glob includes the added source file. Linux-only scan requests
and refresh-preference writes are gated away from Quest and Windows. Monitor
capability changes retain browser restrictions on non-Android clients.

**P2 finding: initialise watchdog timestamp before starting the connection.**
`addons/nightfall-stream/src/video/stream_connection.cpp:1328` clears
`last_decode_unit_ms_` after `LiStartConnection` starts asynchronous video
delivery. A decode callback during connection startup can write a valid
timestamp which this reset then erases. If delivery subsequently stops, the
watchdog sees zero and skips its recovery logic indefinitely, even though the
initial frame already satisfied the underlying first-frame watchdog. Move
initialisation before connection startup and add coverage for a frame arriving
before startup returns, followed by silence. This shared watchdog runs on Quest
too; it is not isolated to Steam Frame.

Also exercise static desktops, disconnect/start cycles, suspend/resume and a
Meteor restart on Quest before claiming the watchdog has no other-client
regressions. No conclusion about physical Frame behavior is possible here.

## Issue #92: separate the reported problems

Latest report is Windows 10/VaM, a secondary dummy-plug display, depth blinking
or freezing, secondary-screen blackout after Big Picture, and audio selection
after desktop/PCVR switching. Do not treat these as one established root cause.

- Earlier local VaM controller failures were traced to an incorrect working
  directory; see `windows-pcvr-routing.md`. That does not explain or resolve the
  reporter's recurring whiteout.
- Cached custom Vibepollo source `display_multi.h` explicitly returns false
  from `is_hdr()` and `get_hdr_metadata()`. Its legacy multi-output path is SDR.
  Establish which capture backend the affected session actually used before
  attributing the reporter's secondary-display HDR problem to this limitation.
- Compare the primary and secondary physical outputs, then repeat Big Picture
  exit and screen switching. Record capture backend, output IDs/rectangles,
  requested/negotiated HDR and depth rates before and after the transition.
- Compare AI 3D off/on and desktop versus PCVR separately. Inspect depth age and
  map/frame alignment rather than assuming a frozen debug preview is benign.

## Issue #66: presentation pacing is not AMD-only

Original report: Quest 3, Windows/AMD, periodic repeat/drop-looking motion with
low network latency/loss. A newer report is Quest 2 + RTX 5060 Ti + Windows 11,
including AI 3D disabled and both bundled Vibepollo and standalone Sunshine.
Moonlight XR reportedly remains smooth. These reports weaken an AMD-only or
Meteor-depth-only explanation, but do not prove a particular client bug.

Record host-display Hz, requested stream FPS, actual headset Hz, codec, video
dimensions, render cap, frame arrival/decode/presentation cadence and queue
drops. Compare 72/72 and 120/120 where supported, plus 60 FPS on 120 Hz; avoid
mistaking expected refresh-ratio repeats for irregular frame pacing. Current
`apply_display_refresh_rate()` intentionally caps app rendering to stream FPS
outside PCVR; test that policy against uncapped/display-paced rendering rather
than changing it without measurements. The queue capacity is four compressed
decode units and recovers from overflow through an IDR; correlate drops with
visible glitches before changing buffering.

This session has not reproduced either issue. The local Quest 3/3090 cannot
exactly reproduce the Quest 2/5060 Ti or dummy-plug reports. Start with a baseline
with AI 3D off, then add depth, HDR and multi-monitor transitions independently.

## Unattended pacing preparation

Added an opt-in diagnostic probe behind the existing local development bridge:
`pacing_start` with `seconds` (5–180), and `pacing_result`. Nothing is sampled
until explicitly requested. Each sample records elapsed microseconds, the
backend's latest frame ID handed toward the display, cumulative decoded frames
and compressed-decode queue depth. This is application sampling, **not physical
panel scanout or an independent timestamp for each decoder completion**.
The analyser keeps expected repeated samples (e.g. 144 render / 72 video)
separate from long frame-change intervals. Skipped frame IDs alone do not prove
network loss. Pair this with Meteor's dumped video/frame-arrival trace.

Tools: `src/frame_pacing_probe.gd`, `test/analyze_frame_pacing.py`, and the
`-Port` / `-RequestFile` arguments of `test/windows_nf_bridge.ps1`.
Fixed local ports were unavailable on Windows; use `adb forward tcp:0 tcp:47950`
and pass the returned port to the helper. Do not remove unrelated forwards.

The three Python analyser tests and the focused GDScript probe test passed.
The probe test also joins the normal GDScript suite.
The full GDScript suite subsequently passed; its native-stream shutdown check
was skipped because the Linux editor addon is unavailable in this checkout.

Built and installed a release-signed diagnostic APK **in place**, with no
uninstall or app-data reset:

- `Nightfall-Android-arm64-v8a-dev.apk`
- versionName `0.9.1-dev+0fb8a30-dirty`, versionCode **90104**
- SHA-256 `1da88a754f6bbffc5e7ee1a4e01aeee7fb503c5a9cd10af6a16daefb423eb332`
- APK v2 signature verified; no GDScript export errors.

**No valid headset pacing run was collected.** Android reported the diagnostic
app's exit as `OTHER KILLS BY SYSTEM`, `destroyTimeout`, while Guardian was in
front; this is not evidence of a decoder crash. Subsequently the Quest vanished
from both ADB and Windows' present USB devices. Do not label a baseline or any
AI 3D/HDR comparison as passed. The old crash buffer included an unrelated
earlier Nightfall abort and an Oculus Horizon OOM; neither establishes the cause
of this session's problem.

Temporary Meteor used the existing installation, `--no-depth` and
`--dump-video .../meteor/target/windows-pacing-dump`. No stream was established.
Normal Quit timed out; after verifying the PID, executable and capture command
line, stopped only that owned test process. Its bundled host also exited.
Meteor was stopped before testing and is stopped again. Persistent Meteor
settings were not edited.

Reconnect checklist:

1. Confirm device/foreground/tracking and resolve the `destroyTimeout` startup.
2. Restore desk-test proximity mode and `debug.oculus.guardian_pause` after
   testing (USB disappeared before this could be done).
3. The diagnostic APK remains installed. To return to a production build,
   preserve the signing key and use versionCode **90104 or higher**; do not
   uninstall to bypass a downgrade or signing error.
4. Snapshot relevant client settings, run 72/72 SDR with AI 3D off, then the
   matched 120 Hz and direct-host/Meteor comparisons. Save raw samples and
   summaries; restore all settings after the runs.

## Measured follow-up — 2026-11-29

The diagnostic bridge works when Nightfall stays in the foreground. Its paused
state, not a confirmed socket or decoder crash, explained the earlier timeout.
Windows PowerShell's console encoding also corrupted Unicode JSON status text;
the bridge helper now explicitly emits UTF-8.

Ran two verified 60-second captures on Quest 3 / RTX 3090, one 2560x1440 HEVC
screen, SDR, AI 3D off. USB was connected for ADB, but USB streaming was disabled;
`ip route get 10.0.0.13` selected `wlan0`, source `10.0.0.12`.

| Measurement | 72 FPS / 72 Hz | 120 FPS / 120 Hz |
| --- | ---: | ---: |
| Host frames in matching frame-ID range | 4,320 | 7,200 |
| Mean host arrival FPS | 71.998 | 120.000 |
| Host arrival interval p99 | 15.310 ms | 9.844 ms |
| App sampling FPS | 72.000 | 119.980 |
| App interval p99 | 15.342 ms | 9.473 ms |
| Decoded counter advance between endpoints | 4,319 | 7,199 |
| Consecutive app samples retaining the same frame ID | 1 | 368 |
| Skipped IDs between app samples | 0 | 369 |
| Longest sampled frame-change interval | 25.221 ms | 18.018 ms |
| Maximum sampled compressed-decode queue | 1 | 1 |

These are samples of the **latest decoder/display-handoff frame ID**, not a
record of the exact texture latched for every physical display refresh. The
120 Hz repeats/skips are consistent with asynchronous arrival/decode/sampling
phase interacting with jitter; they do not establish actual panel repeats or
network loss. Almost all frames completed decoding within the observed range.
Do not close #66 based on these runs, and do not claim this reproduces the
Quest 2 / RTX 5060 Ti report. Next: timestamp actual presentation/latching and
compare deadline/buffered pacing against the immediate/latest-frame policy.

### Source calibration matters

The initial WinForms timer pattern ran at roughly 64 FPS, despite a nominal
1 ms timer interval. Discard `motion-72` and `motion-120` as high-rate source
tests, and treat `baseline-72` only as a static/preflight run. Its repeated
frames are not evidence of a streaming defect.

The replacement `windows_frame_pattern.cs` draws on `Application.Idle`, paced
by `DwmFlush`. All 120 frames decoded for calibration contained a readable
counter; encoded frame timing was 119.96 FPS. The counter advanced fast enough
for every captured frame to contain new source content. Do not mistake the
draw counter's roughly 475 updates/sec for physical display refresh. Windows
reported a 2560x1440, 240 Hz primary display.

### Additional reproduced transition failure

Changing 120 to 72 FPS on the live stream failed with "Another stream operation
is still running". Only one Meteor and one bundled host were present. Logs
showed the previous session ended and a new RTSP launch queued. Restarted only
the owned Meteor/host and reconnected through the saved-host action, preserving
pairings; the subsequent 72 FPS run succeeded. This is a separate recovery /
rate-transition issue, not evidence of a competing standalone Vibepollo.

### Artifacts and cleanup

`build/verify/windows-pacing-20261129/summary.json` compares the verified runs.
Each run directory retains raw client samples and its summary. Arrival traces
and small video samples are retained; completed full-length test videos are
removed to avoid unnecessary disk use. No captures were published.

User settings were verified restored to `[72 FPS, HDR false, AI 3D Standard,
resolution scale 100%]`. The test stream and desktop pattern were stopped.
Meteor is restarted normally without `--dump-video`; the diagnostic APK remains
installed. Desk-test proximity and Guardian overrides are reset after testing.

Commands for a subsequent run (allocate a free Windows ADB forward first):

```text
adb.exe -s 2G0YC1ZF8P08QN forward tcp:0 tcp:47950
/usr/bin/python3 test/capture_windows_pacing.py --port RETURNED_PORT --seconds 60 --out build/verify/RUN
/usr/bin/python3 test/analyze_frame_pacing.py build/verify/RUN/capture.json --host-frames MATCHING_STREAM.frames.tsv
```

Use `test/start_windows_frame_pattern.ps1` for a bounded motion source, and
calibrate the encoded counter before interpreting requested-versus-observed
rates. The capture runner no longer polls growing raw samples during the run,
avoiding JSON serialisation overhead in the app's measured frame loop.

### Native decode-to-render tracing (29 November)

The release-signed dev APK now has opt-in native tracing keyed by codec PTS:
codec output callback, release-to-Surface call, SurfaceTexture timestamp after
updateTexImage, and RenderingServer frame_post_draw. All durations use the same
steady clock. The Surface timestamp identifies the buffer; it is not treated
as a wall-clock timestamp. These are texture/render-boundary measurements,
not physical panel scanout or a proof of which frame the XR compositor showed.

`native-controlled-120` recorded 7,195 codec outputs in 60 seconds, 7,162
distinct latched textures, and 318 same-PTS render boundaries. Median
output-callback-to-release was 0.015 ms; release-to-latch 1.472 ms (p99
6.831 ms); latch-to-first-post-draw 3.313 ms (p99 4.438 ms). The decode queue
never exceeded one. This identifies a client scheduling question, without
establishing that the reported Quest 2 issue is reproduced.

An opt-in experiment defers texture updates to once per frame_pre_draw. Its
default remains false. The first new capture after charging the headset,
`ab-immediate-before`, had a mostly static desktop and only 1,146 codec outputs
in 30 seconds. Exclude it from full-rate comparisons.

With the bounded animated desktop pattern running, `ab-motion-immediate-before`
recorded 3,597 codec outputs, 3,596 latched PTS and 31 same-PTS render boundaries
in 30 seconds. Release-to-latch median was 4.453 ms and latch-to-post-draw
3.832 ms. `ab-motion-render` recorded 7,179 outputs, 6,873 latched PTS and 327
same-PTS boundaries in 60 seconds. Its release-to-latch median rose to 6.057 ms,
although latch-to-post-draw fell to 1.950 ms. The experiment does not improve
pacing in this run; do not enable it by default. A reversal run follows with
the original schedule restored. Phase and arrival jitter vary between runs;
do not compare the two median components as if they were matched per-frame
end-to-end latency.

`ab-motion-immediate-after` is not a valid full-rate reversal: it saw only
3,200 codec outputs in 30 seconds, and the bounded pattern process had exited
by the end-of-run check. Exclude it from causal comparisons of the scheduling
policies. The baseline versus experimental result above is descriptive, not a
confirmed A/B/A reversal. The experimental setting was restored to false.
Matched codec-output-to-first-post-draw timings (not summed component medians)
were 8.311 ms median / 10.103 ms p99 for the motion baseline, and 8.070 ms
median / 10.489 ms p99 for the experimental schedule. The baseline latched
27 interior-window textures that were not seen at a post-draw boundary; the
experimental run counted zero, but discarded more releases before latching.
`native-comparison.json` retains the recomputed native metrics.

### Secondary virtual output and mixed HDR investigation

`test/windows_display_inventory.cpp` reads actual Windows target HDR support
and enabled state, using AdvancedColorInfo2 where available; unknown values
are null. It can save/restore topology and temporarily change mode/HDR.
`test/check_windows_mixed_hdr.ps1` successfully created an HDR Sunshine virtual
secondary beside the SDR physical primary and restored both HDR and topology
(`meteor/target/windows-monitor-test/mixed-hdr-summary.json`). This tests the
Windows API setup, not HDR streamed image quality. Extending globally can drop
the primary from 240 to 60 Hz; restoring the saved topology restores its mode.

A virtual output is useful for selection/negotiation tests but is not identical
to a dummy plug: the Windows host marks Sunshine SDD outputs virtual and removes
them from the selectable physical list in display_base.cpp::make_plan. Driver
state distinguishes permanent and session-created displays, but that provenance
is not exposed in the monitor manifest. The manifest currently lacks per-output
HDR state. OS primary, configured output_name, effective capture target and
client primary screen must be kept distinct. make_plan's empty-request fallback
does not itself consult output_name; verify the surrounding launch path before
changing precedence.

The Windows multi-output compositor in display_multi.h uses BGRA8 and reports
is_hdr=false / no HDR metadata. One packed video stream has one colour transfer
function, so HDR and SDR sources need an explicit host conversion policy, not
only a client HDR toggle. No mixed-HDR compositor fix has been made yet.

Client staging and layout rescaling now preserve capturable and deep-copy hint
metadata instead of discarding or aliasing it. Focused GDScript tests passed.
These changes prepare metadata handling; they do not add missing host metadata
or establish correct HDR rendering by themselves.

The paired-host manifest test was also run with the SDR primary and HDR
secondary active (`check_windows_mixed_hdr.ps1 -BridgePort PORT`). Both queries
succeeded: the default plan returned DISPLAY1, and an explicit
`outputs=DISPLAY15` query returned planned=true but still only DISPLAY1.
DISPLAY15 was absent from both manifests, with no per-target HDR metadata.
The test saved both replies and restored the topology/HDR successfully.
This reproduces the persistent-virtual-output selection fallback at the host
plan level; it does not prove the same behaviour for a physical dummy plug or
for configured output_name (which has not yet been changed/tested).

### Current HDR scope (user clarification)

Prioritise one host-selected capture monitor, including a physical dummy-plug
output. Honour the host's configured capture target (which need not be the OS
primary), and negotiate HDR using that target's enabled state. Mixed HDR/SDR
composition is deferred. Do not make HDR depend on the Windows primary's state
or automatically override the client's HDR preference.

Code inspection found that display_base.cpp::display routes every DXGI capture
through create_multi_display whenever METEOR_WINDOWS_MULTIMONITOR is set, even
for a single output. That compositor reports SDR. The ordinary display_base_t
already tracks the captured output's HDR state and provides HDR metadata.
Investigate selecting the ordinary capture path for a single effective target,
while preserving planned frame geometry, virtual-output startup, scaling and
the multi-screen path. Merely changing is_hdr on the BGRA8 compositor is not a
valid fix. This code-path finding is not yet an end-to-end dummy-plug HDR test.

### Single-monitor HDR fix and live verification

Implemented against Vibepollo `b185a7b5d276d231609dd30cc772321d964efca1`,
retained reproducibly in `test/vibepollo_windows_single_monitor_hdr.patch`.
`test/build_vibepollo_windows_single_hdr.ps1` applies/checks the patch and
rebuilds the existing Release configuration. Runtime packaging includes the
patch in its source notices. The stale Boost FetchContent source override was
removed from the local CMake cache and pinned Boost 1.89.0 was restored.

For one enabled tile filling the planned frame, select the native single-output
capture backend and the output resolved by the plan. Encoder scaling remains
available. Multiple enabled tiles, padded/offset tiles and not-yet-attached
session outputs retain the compositor path. Empty client selection with no
new virtual displays now resolves the host-configured target through
display_device::map_output_name; an unavailable configured target fails rather
than silently substituting the OS primary. An explicitly selected existing
Sunshine virtual target is selectable as a fixed output, without requesting a
new session display.

Release host build, patch reverse-application check, PowerShell syntax checks,
and the C++ single-output routing regression test passed. The C++ test covers
a secondary target, virtual target, encoder-scaled target, multiple tiles,
offset tiles, an empty plan and a padded frame.

Live trial used `windows_single_monitor_hdr_trial.ps1` with private backups of
the host binary/config and saved Windows topology. With DISPLAY1 SDR and
DISPLAY15 HDR, host output_name pointed at DISPLAY15 and virtual display
creation was disabled for the trial. The paired manifest selected DISPLAY15
and disabled DISPLAY1. The host logged the native HDR-capable capture path
for DISPLAY15 and HDR Rec.2020/SMPTE2084 PQ encoding. The Quest received
1920x1080 with colour transfer type 1 (PQ), HDR requested=true. This verifies
target selection and HDR stream negotiation using a virtual stand-in, not
HDR visual calibration or a real dummy plug. The mostly static desktop is not
a frame-pacing benchmark.

After restoring the original host config, a normal Quest stream passed at
2560x1440, 72 Hz, HDR requested=false, transfer=0 (SDR), AI 3D Standard enabled.
The patched host binary remains installed; its hash matches the Release build.
Original host config is byte-for-byte restored. After the test stream ended,
topology was restored again following session-display teardown: only DISPLAY1
active, 2560x1440 at 240 Hz, HDR off. Proximity/Guardian overrides reset.
Stopping Meteor can detach the temporary target before its HDR flag is reset;
the restoration helper reattaches it briefly before restoring HDR/topology.

Artifacts: `build/verify/windows-single-hdr-20261129/summary.json` and per-stream
capture summaries; private rollback/state evidence is under ignored
`meteor/target/windows-single-hdr-trial/`. Do not publish the private config
backup. No client APK rebuild was needed for this host fix. Mixed HDR/SDR
multi-monitor composition remains deferred.

### Resumed stutter investigation: controlled runner ready

`test/run_windows_pacing_comparison.py --port PORT --seconds 30 --out DIR`
automates immediate/render/immediate captures at 120 Hz with depth off. It
backs up and restores FPS, AI 3D and latch mode, disconnects test streams, and
stops only its own pattern process. The desktop pattern now writes a bounded
heartbeat every 500 ms; each run checks heartbeat freshness and counter
advancement. Comparisons require codec output >=97% of requested FPS, avoiding
the expired/static-source mistake in the earlier reversal. No new comparison
results should be claimed until the runner actually completes.

The Quest emits per-app VrApi log telemetry with FPS and Stale counters. The
runner captures logcat filtered to Nightfall's PID and scopes samples to each
native capture window. These counters can help distinguish XR frame misses
from reused video textures, but do not identify the texture physically shown
or prove photon timing. Godot's OpenXR API exposes predicted display time,
which is a prediction, not actual presentation completion.

Eight Python analysis tests passed, including log time-window selection and
stale-counter parsing. Python syntax checks, direct Windows ADB invocation and
a five-second animated-source/heartbeat smoke test passed. The live comparison
is currently blocked: the Quest is connected, charging at 100%, but Guardian's
boundary dialog is foreground and prevents Nightfall from staying open. An
app-only restart and temporary desk-test overrides did not clear that dialog.
The user was asked to dismiss it and open Nightfall. No stutter fix has been
enabled, and no fresh live comparison has completed during this resumed task.

### Controlled live A/B/A completed

After waking the sleeping Quest and resuming Nightfall, `controlled-aba`
completed three 30-second captures. The animated source heartbeat advanced
through every run, each delivered about 120.02--120.05 codec outputs/sec, and
cleanup reported no errors. Each run sampled 3,600 render boundaries:

| Schedule | Repeated texture samples | Per-app VrApi Stale counter sum |
| --- | ---: | ---: |
| Immediate before | 51 | 0 |
| Frame-pre-draw latch | 288 | 4 |
| Immediate after | 332 | 4 |

All three runtime windows had 30 telemetry samples at median 120 FPS and
requested 120 Hz. This is a valid full-rate/source-live comparison, but it
does **not** demonstrate a reversible benefit or harm caused by the latch
policy: the return to immediate remained worse. Timing/phase variation or
state carried across the switch needs investigation. Leave the experiment off.
The first baseline's output-to-render median was 5.309 ms, p99 8.690 ms. Of
51 repeated render samples, 36 already had a newer codec output available by
that post-draw boundary. Codec output interval p99 was 10.607 ms, max 16.865 ms.
This supports investigating video scheduling independently of gross XR frame
misses; it is not proof that the host/network contributes no jitter.

Next controlled variable: Godot's Engine.max_fps cap, which currently equals
the stream FPS while OpenXR also paces the session. The local Godot OS code
adds its own timer delay for max_fps>0. Added development-only
`pacing_render_cap` bridge command (0 or 1..240, no persistence), with focused
bridge regression tests passing. A release-signed dev APK versionCode 90105 is
being built for a capped/uncapped/capped/uncapped comparison. No production
render-cap change has been made. The runner records the actual cap and restores
the previous cap, FPS and AI 3D settings after the trial.

The 90105 APK export completed, signature verified (v2), and installed in place
successfully. Bridge control tests and nine Python analysis tests passed.
The frame-cap comparison has not run yet: after installation Nightfall is not
remaining foreground, the shell owns focus, and bridge requests return no
reply. User was asked to open Nightfall manually once. Do not claim cap removal
improves stutter until `render-cap-abab/summary.json` contains completed runs.
The runner now checks the live captured output is the animated primary and
that its Windows refresh is >=120 Hz after host session display setup.

More precise interpretation of `controlled-aba`: newer decoded frames at
repeated post-draw samples were only 1.144 ms old median (2.120 ms max) in the
first baseline, versus ~3.4 ms from latch to post-draw. They may have arrived
too late for that draw. This is not evidence of already-ready frames being
ignored for a whole render interval. Average decoder throughput alone cannot
separate arrival jitter and frame-phase effects from client scheduling.

Also corrected headless export's runnable-flag backup order: temporary device
discovery suppression now happens after the preset backup, so the original
runnable flags are restored. The current export presets are restored cleanly.

### Frame-cap comparison completed with headset awake

`render-cap-abab-live` was interrupted when Nightfall's activity went to sleep
during the uncapped capture. Exclude that comparison. Retained its partial
artifacts; do not attribute the bridge timeout to uncapped rendering. Some
cleanup calls timed out while paused; AI 3D Standard was explicitly restored
after waking the app, before starting the final trial.

The runner now uses a bounded background helper that refreshes only the
proximity-close broadcast every 10 seconds, with no repeated wake-key presses.
It stops the helper and resets proximity/Guardian behaviour during cleanup.
`render-cap-abab-awake/summary.json` completed successfully with no cleanup
errors. All four 20-second captures had a live advancing source, captured
DISPLAY1 at 2560x1440/240 Hz/HDR off, and decoded >=97% of requested 120 FPS.

| Godot cap | Repeats / render boundaries | Repeat fraction | Codec FPS | Codec-to-post-draw median | VrApi Stale sum |
| --- | ---: | ---: | ---: | ---: | ---: |
| 120 | 12 / 2401 | 0.50% | 120.07 | 5.866 ms | 1 |
| 0 (OpenXR only) | 92 / 2379 | 3.87% | 119.07 | 3.458 ms | 4 |
| 120 | 35 / 2400 | 1.46% | 120.07 | 4.502 ms | 4 |
| 0 (OpenXR only) | 125 / 2400 | 5.21% | 120.01 | 3.256 ms | 3 |

Cap removal reduces median handoff latency but increases repeated texture
samples in both reversals. Preserve the existing cap; it is not a stutter fix.
These counts describe post-draw texture sampling, not physical presentation.
Both policies have close to full decoder throughput and low XR runtime stale
counts. Codec output p99 spacing was 10.9--11.4 ms versus an 8.33 ms display
period; a 36.2 ms outlier occurred in the second capped run. Arrival/decode
jitter and phase relative to rendering remain relevant despite good averages.

Original settings [72 FPS, AI 3D Standard, immediate latch, cap 72] restored
without errors; test stream disconnected and owned pattern stopped. No new
production pacing change enabled. Release-signed diagnostic APK 90105 remains
installed. Further work should trace the native XR texture consumption/copy
point (native_xr_renderer.gd can skip submit_frame when new_frame=false), then
test a bounded presentation buffer against those actual consumption timings.
Avoid treating a newer texture at frame_post_draw as proof it was copied into
the native XR swapchain in that frame.

### Native XR copy trace and flat-video redraw improvement

Added opt-in trace stages 6 (OES source identity immediately before the native
eye draw) and 7 (last successfully released native swapchain image at XR layer
collection). The trace callback binds directly to the native uploader, never
GDScript on the render thread. Retained 2D/depth-sync colour is explicitly not
labelled with the live OES timestamp. These are CPU submission identities, not
physical scanout or GPU-completion timestamps.

Godot queries layer counts three times per draw. The analyser groups those
queries into post-draw windows and keeps the final layer identity per frame;
do not divide the raw 7,200 query rows as if they were 7,200 display frames.
Regression coverage includes several count queries within one draw and an
updated OES texture that has not yet been copied to the XR image.

`xr-copy-abab/summary.json`: four complete 20-second runs, AI off, 120 Hz,
source DISPLAY1 240 Hz, advancing source heartbeat and full decoder throughput.
The native copy gate is controlled by the development-only `pacing_xr_redraw`
command. Results after query deduplication:

| Copy policy | Repeated native XR image / 2400 frames | Fraction | Runtime Stale sum |
| --- | ---: | ---: | ---: |
| Early new-frame gate | 404 | 16.83% | 11 |
| Draw each render tick | 25 | 1.04% | 2 |
| Early new-frame gate | 326 | 13.58% | 4 |
| Draw each render tick | 73 | 3.04% | 1 |

This is a reversible improvement in actual native image admission, beyond the
earlier post-draw texture-only samples. The early GDScript new_frame snapshot
can be false even when a render-thread decoder update arrives before the later
native XR copy. The existing gate then reuses the old XR image. Median
output-to-layer time was 3.5/7.3/4.0/7.9 ms respectively; those statistics only
include frames actually admitted, so do not interpret the lower gated median
as a latency win for the frames that were discarded entirely. No explicit
presentation-delay buffer was introduced.

`xr-copy-depth-abab` is an incomplete AI 3D trial: first gated run had 99/2400
repeats and first continuous run 468/2400; the third run was interrupted by
the system ClearActivity screen, blocking bridge replies and cleanup. It does
not establish a reversible AI result. Given that it did not demonstrate the
flat-video benefit, the production change is limited to AI 3D off, no retained
depth sync, streaming video, and no browser. The existing FPS cap is preserved.
The guard regression test passed; ten Python analysis tests and the native
trace concurrency/lifetime/bounds test passed.

The final native path also consumes the latest OES transform and GPU fence
together immediately before copying, via a native-only source callback. This
ensures a frame admitted after the early snapshot has its matching producer
synchronisation, not only the early snapshot's fence. Browsers and AI paths
retain the original gate. Default policy uses an unpersisted diagnostic
override of -1; 0/1 explicitly select gated/continuous for A/B, and reset clears
the override. A release-signed APK 90108 containing this final handoff is being
built for an in-place update and production-default smoke test. APK 90106 was
used for the completed A/B; 90107 was an intermediate build and not deployed.

Final build 90108 completed, v2 release signature verified, and installed in
place successfully (installed versionCode confirmed by dumpsys). Both native
modules compiled with the final late-source callback. Renderer policy and
probe GDScript tests passed; ten Python analysis tests, Python syntax and
diff checks passed. Presets restored cleanly. No commit/push performed.

**Outstanding live check:** the Quest shell's FocusPlaceholderActivity is
foreground after installation, Nightfall is not starting remotely, and the
bridge returns no reply. Final synchronized-source/default-policy smoke test
has NOT completed. User was asked to open Nightfall manually. Both setup and
test proximity helpers have been stopped; normal proximity/Guardian restored.
The prior depth-test cleanup timed out, so **do not claim client settings are
verified restored**: once the bridge answers, disconnect any test stream,
restore 72 FPS and AI 3D Standard, clear `pacing_xr_redraw` override with reset,
and verify those values before testing. `pacing_xr_redraw` should report
override=-1, with value=false while AI 3D is enabled or idle.

Prepared final check (fresh ADB forward required after reconnect):
`run_windows_pacing_comparison.py --port PORT --seconds 20 --experiment production
--out build/verify/windows-pacing-20261129/xr-copy-production`. It verifies the
production policy is active without override with AI off, records native XR
identities, then restores the saved settings. Do the explicit 72/Standard
restoration above FIRST so the runner saves the user's intended values.

### Final production check and cleanup completed

After the user opened Nightfall, original settings were verified restored and
`xr-copy-production/summary.json` completed with ok=true, no cleanup errors,
the default override=-1 policy active for AI-off video, source DISPLAY1 240 Hz,
and about 120.09 decoded FPS. Native XR image repeats were **175/2400 (7.29%)**;
runtime reported one Stale in twenty samples. This verifies the final
synchronised source/fence path is operational, but it does NOT reproduce the
prototype's 1--3% result or establish that residual stutter is resolved.

An additional same-build reversal `xr-copy-final-abab` was attempted because
of that difference, but the Quest system overlay interrupted connection setup.
It completed zero runs and is excluded from comparisons. Do not cite its
cleanup as successful: calls timed out while Nightfall was out of focus.
Following the user's continuation, Nightfall was remotely resumed and cleanup
explicitly completed and verified: `[72,3,false,false]` for FPS, AI 3D tier,
frame-paced GLES and streaming. Redraw override reset=-1, value=false with
AI 3D Standard. Evidence: `xr-copy-restored-settings.json`. Normal proximity
and Guardian behaviour reset; no test stream remains. Installed APK is 90108.

Remaining: quantify the final synchronized build with fresh same-build
reversals while tracking stays stable; trace remaining late-latch jitter; AI
3D requires its own scheduling investigation. Do not close #66 as fully fixed
or imply the flat-video change fixes the AI-enabled case.

### Safety review and fresh AI investigation

The pacing runtime change is moderate-risk render scheduling/synchronisation
work, not merely a settings change: the native Android flat-video path redraws
at each app render tick and obtains the latest OES transform/fence together at
native copy time. AI 3D, retained depth sync and browsers retain their existing
gate; the FPS cap remains. Extra GPU work, fence ownership and pause/restart
lifecycles require broader validation. Current short Quest 3/3090 SDR tests do
not establish release safety on other hardware or all modes. Timing traces are
opt-in; failed pre-draw scheduling remains disabled. Do not claim the final
build achieved the prototype's 1--3% result or is a universal stutter fix.

The HDR defects were in our host routing/selection, not a claim that the
Windows virtual display driver intrinsically lacks HDR. Single-output sessions
were forced through an SDR compositor; existing Sunshine virtual targets were
excluded from selectable outputs; empty client selection did not honour the
configured host target. The fixed path negotiated PQ on an HDR virtual
secondary beside an SDR physical primary. A real dummy plug/visual calibration
was not tested; mixed-output HDR remains deferred.

Fresh `ai-load-fresh/summary.json` completed four 20-second captures with the
early redraw gate forced constant, full ~120 fps decoder throughput, advancing
source and no cleanup errors. Current Auto resolves to on-headset EdgePad-512
(Java model 25, 512x288 GPU), NOT Meteor host inference. Standard tier, requested
20 Hz, no depth sync. Sampled inference times ~43--47 ms, effective ~18--19 Hz.

| AI | VrApi Stale sum / 20 s | Native XR repeated images |
| --- | ---: | ---: |
| On | 29 | 129 / 2400 |
| Off | 1 | 218 / 2400 |
| On | 26 | 219 / 2399 |
| Off | 1 | 9 / 2399 |

This is repeatable AI-associated runtime staleness, separate from the
phase-dependent video-image repeat count. Logged native depth GPU averaging
windows were about 0.41 ms. These are averages of the depth passes, not a
complete GPU frame profile or individual spike measurements. Inference/capture
contention is a hypothesis, not yet an isolated cause.

**Invalidated stage test:** `ai-stage-fresh` toggled ai_3d_process_debug 5/1,
but Android get_depth_process_stage() ignores that preference and forces the
model's production reconstruction stage. Full/raw labels therefore did NOT
change the effective pipeline. Exclude it as a stage A/B. It is useful only as
a same-policy variability control (repeat counts 395/29/279/35 despite unchanged
effective rendering). The runner now checks the effective stage and refuses
unsupported comparisons. This should have been checked before collecting it.
Settings after both completed AI tests verified [72 FPS, Standard, stage 5].

### Clock-beat review, corrected rates and offline phase analysis

Added `test/analyze_frame_phase.py`, tested on synthetic clock drift/jitter.
Plots/results: `build/verify/windows-phase-20261129/plots/`. Uses fitted CPU
post-draw phase; OpenXR predicted display times are NOT present in these old
traces. Rate estimates use N-1 over native timestamp span, plus fitted slopes,
not output count divided by the app-sample window. The old 120.02--120.05-style
values can contain endpoint/window bias: 2401 events across exactly 20 seconds
are 120.00 Hz, not 120.05. Decoder event rate is also not the host capture clock
and can be reduced by missing events; rounded VrApi FPS is not exact display Hz.

In `xr-copy-production/1-default`, fitted decoder-event cadence is 119.996675
Hz and fitted CPU render cadence 119.975720 Hz: an exploratory difference
corresponding to ~47.7 s, not an established 20 s hardware beat. Across other
traces missing events/jitter yield inconsistent candidates. Do not treat these
as precise headset/host clock measurements.

Phase dependence is strong: in that production trace, 80% of unseen outputs
fell in 3/16 of the phase cycle, which contained ~18.2% of output exposure.
Unseen fraction was ~32% inside versus ~1.8% outside. Two 60-second traces also
show ~82--85% of unseen outputs in 3/16 of the cycle (18--19% of exposure), with
~19--21% unseen inside versus <1% outside. Plots omit sparse bins (<30 outputs)
and show exposure rather than implying unobserved phases passed.

The unchanged-stage control has an exploratory ~48 s peak, but it lies at the
search boundary and covers only two cycles with gaps: insufficient to confirm
periodicity. The short A/B conclusions above must therefore remain tentative;
long phase-binned same-build baselines are needed before causal claims.

Read Jonathan-Eid fork `refs/forks/jonathan-eid/main` at c76028e3. Its PCVR
receiver does FIFO ImageReader acquisition, nonblocking acquire fences,
two-refresh age trimming, catch-up after stalls and allow-frame-drop=0. Its
notes explicitly report workload variation in a longer 120-second sample;
it is prior art, not verified desktop-path performance. The desktop GLES
SurfaceTexture path cannot retain 2--3 images merely by delaying updateTexImage.
Decoded-buffer retention, GPU ownership/fences and HDR must be designed before
reusing that approach.

Added offline `replay_presentation_buffer.py`: two-frame priming, capacity 3,
age limit 2 periods versus latest and delayed-latest. Synthetic tests show that
delaying latest selection alone moves jitter rather than absorbing it, while
bounded FIFO can absorb it and catch up after stalls. On a recorded 60-second
trace, idealized latest/delayed/FIFO repeat rates were 1.50%/1.70%/0.07%, with
FIFO median first-selection age 10.8 ms versus 4.2 ms for ideal latest. This is
COUNTERFACTUAL simulation: it ignores GPU cost and real texture handoff. In the
production trace even simulated latest is 0.58% against measured 7.29%, showing
that the model does not explain the whole pipeline. No simulated rate should
be advertised as an achieved fix.

Prepared `--experiment baseline --fps 72|120 --seconds 60 --segments 3` in the
runner: three same-policy blocks avoid overflowing the 100k-event trace buffer.
At that point the long baselines had not run: the Quest overlay blocked bridge
replies. The completed 120 Hz baseline is recorded below; 72 Hz remains pending. No new APK/runtime policy
change was made during this review. Fifteen timing/phase analysis tests plus
two buffer-replay tests pass. Temporary plotting dependencies live under /tmp;
standalone plots/results are retained in build/verify. Normal proximity and
Guardian overrides reset after the completed AI tests and failed readiness check.


### Long 120 Hz baseline: phase and periodicity agree

Completed three 60-second samples on one connection with the production flat
video policy, AI 3D off. Source heartbeat advanced throughout, the physical
source was 240 Hz, and no native trace events were dropped. Results:
`build/verify/windows-pacing-20261129/long-baseline-120/summary.json`.

Released XR image repeats were 241/7199, 292/7199 and 281/7199: 814/21597,
or 3.77% across 180 sampled seconds. Decoder endpoint rates were 119.9765,
119.9950 and 119.9739 Hz. Runtime stale sums were 2, 3 and 2; those counters
are distinct from repeated video image identities.

Combined phase analysis, including retrieval gaps, spans 206.37 seconds:
`build/verify/windows-phase-20261129/long-120/summary.json` and
`group-overview.png`. Arrival circular phase drift predicts a 53.61-second
cycle (3.86 observed cycles, 0.017-cycle fit residual); the independently fitted
repeat envelope peaks at 53.36 seconds, away from the search boundary, across
3.87 cycles. This strongly supports phase-driven repeat clusters in this setup.
It still uses CPU render phase, not actual OpenXR display timestamps, and does
not establish the exact physical host/display clock mismatch or validate a fix.

The matching 72 Hz baseline has not collected samples: the Quest shell's
FocusPlaceholderActivity remains foreground and the bridge times out. Failed
attempts stopped before changing settings. The completed 120 Hz runner restored
72 FPS, Standard AI 3D and the default redraw policy. User was asked to open
Nightfall and keep tracking active for the next baseline.

Read-only inspection confirms bundled Vibepollo already accepts
x-nv-video[0].clientRefreshRateX100 and uses framerateX100 rational pacing;
Nightfall supplies that field. Fractional-rate experiments should wait for
actual OpenXR predicted-period measurement, rather than deriving a requested
rate from the CPU phase proxy. No new APK or runtime policy was installed for
these long-baseline/analysis steps.


### Long 72 Hz baseline completed

User opened Nightfall; collected three 60-second same-connection samples with
production flat-video policy, AI off. Summary:
`build/verify/windows-pacing-20261129/long-baseline-72/summary.json`.
All source heartbeats advanced, native trace drops were zero, cleanup had no
errors. Original settings were [72 FPS, Standard AI 3D, immediate latch,
default redraw policy] and were restored; the test disconnected afterward.

Released XR image repeats: 481/4320, 1/4321 and 1/4321, totaling 483/12962
(3.73%). Decoder endpoint rates: 71.99768, 71.99636 and 71.99760 Hz. Runtime
stale sums: 2, 1 and 1. These are different metrics: a reused video image does
not necessarily mean the XR compositor missed a frame.

Phase plots/summary: `build/verify/windows-phase-20261129/long-72/`.
478 of 480 outputs not seen in XR fell in the final quarter of the phase
cycle, which contained 4561/12945 outputs (35.2% exposure). This is consistent
with boundary-sensitive admission. Circular phase drift spans only 0.575 cycles
across 206.41 seconds; its ~316.5-second candidate is not a confirmed period.
The repeat-envelope fit hits the search boundary with only two fitted cycles
and must not be treated as a detected periodicity. Compared with 120 Hz, this
sample shows slower phase drift, not evidence that the problem is fixed at72.
The 11.13% -> 0.023% -> 0.023% same-policy sequence is direct evidence that
short A/B windows can be badly confounded. No new runtime behavior installed.

Next implementation should first expose exact OpenXR predicted display timing
in the bounded trace, then add experimental retained-frame scheduling behind
an override. Buffer ownership/fences and HDR paths must remain explicit; simply
delaying the latest SurfaceTexture cannot provide a real decoded-frame FIFO.


### Runtime display-schedule instrumentation (next diagnostic build)

Added bounded trace stages 8 (predicted display XrTime) and 9 (predicted
period in ns). Samples run only while the existing diagnostic trace callback
is enabled. Verified the local matching Godot source: engine processing runs
xrWaitFrame on the main thread owning frame_state; get_next_frame_time returns
predictedDisplayTime + predictedDisplayPeriod. Sampling is explicitly invoked
from the diagnostic probe main-thread _process, rather than reading frame_state
from the render thread. The provider does NOT receive wrapper _on_process. No scheduling or buffer-selection
policy changes accompany this instrumentation.

Analyzer reports runtime period/refresh, observed predicted-time intervals and
missing prediction gaps. It deduplicates repeated predicted timestamps and
rejects backward timelines. XrTime is a separate clock domain: no subtraction
from steady_ns or decoder PTS, and no claim of actual panel scanout latency.
The current renderer-layer identity analysis still uses post-draw windows;
these events alone do not establish exact image-to-predicted-tick association.

Seventeen timing/phase tests and two counterfactual FIFO replay tests pass.
Native Android release compilation passed before packaging; final APK/live
validation is pending. Capture runner now rejects overflow and missing native
XR events for baselines as well as A/B redraw tests. No presentation buffer or
fractional-rate request is enabled yet.


Initial 90109 live smoke at72 decoded72.002 Hz, 0 dropped trace rows and no
cleanup errors, but predicted-display events were ABSENT: the renderer is only
a composition-layer provider, not a registered extension wrapper, so its
_on_process hook never runs. Exclude that test as runtime timing validation.
The following120 attempt failed its initial bridge read before mutating settings.
Corrected wiring uses an explicitly bound sample_predicted_display_timing call
from FramePacingProbe._process; focused GDScript test verifies active/stopped
sampling behavior. 90110 packaging/live verification follows. No buffer enabled.


### 90110 predicted-display probe live validation (2026-11-30)

Release-signed optimized diagnostic APK90110 built and installed in place;
app data/pairings preserved. Export presets restored. Focused probe GDScript
check,17 timing/phase tests,2 replay tests and native trace concurrency/bounds
check pass. No frame selection/buffering changes in this build.

Corrected explicit main-thread sampler produces stages8/9. Both short live
checks pass, all source heartbeats advance, trace drops0, cleanup errors0:
`build/verify/windows-pacing-20261130/predicted-probe-72/summary.json`
and `predicted-probe-120/summary.json`. Settings restored after each; normal
Quest proximity/Guardian handling restored by the runner. The first120 attempt
lost bridge focus before changing settings; a single wake/launch retry passed.

72:1440 unique predictions, runtime period-derived71.999994Hz, observed median
predicted-time cadence71.999901Hz; no >1.5-period predicted gaps. Decoder
endpoint71.9491Hz;4/1439 released-image repeats, runtime stale0.

120:2400 unique predictions, runtime period-derived119.996923Hz, observed
median predicted-time cadence119.975242Hz; no >1.5-period predicted gaps.
Decoder endpoint119.993587Hz;222/2400 released-image repeats, runtime stale1.
The reported predicted period and actual differences between successive
predicted targets differ (~8.33355 versus8.33505ms); retain BOTH metrics.
The latter is consistent with the prior CPU-render phase cadence and ~53s
clusters. A20s telemetry smoke does not establish another full beat or causal
performance comparison. Do not request fractional FPS solely from reported
period, and do not call this a frame-pacing fix. No physical scanout or
cross-domain latency has been measured. Instrumentation itself has bounded
allocation/locking overhead only during opt-in diagnostic captures.

Next: design an opt-in retained-frame presentation queue with explicit image
ownership/fences, bounded age/catch-up, HDR/transform handling, then long
phase-aware A/B tests. Latest SurfaceTexture delay alone is insufficient.


### Restart recovery and decoded-output FIFO prototype

Restarted installed Meteor; confirmed its bundled host is the running Sunshine.
Quest visible over USB ADB. Prototype retains decoded MediaCodec output indices
before SurfaceTexture release, leaving pixel format/OES transforms/HDR/GPU fences
unchanged. It primes with two outputs, trims above three and older than two
runtime periods, admits at most one per distinct XR target, and fails open after
three periods without ticks. Decode consumer alone releases indices; codec stop
invalidates retained outputs. XR targets identify ticks, steady time ages outputs;
media PTS is never used as a wall-clock deadline. This is a FIFO release gate,
not yet a full GPU image/deadline selector.

Only pacing_start buffered=true enables it. Rejects AI3D/browser/unsupported
paths, disables at capture end/tree exit/disconnect/mode change; codec init
resets policy. Watchdog emits trace stage10; A/B runner rejects buffered samples
with fallback. Default behavior unchanged; no production fix claimed.

Native presentation_gate_test.cpp covers priming, single admission per unique
tick, queue/age bounds, invalid periods, watchdog and reset. Focused GDScript
mode/cleanup test passes after explicit bool inference correction. 17 timing/
phase tests and2 replay tests pass. --experiment buffer alternates latest and
buffered blocks (segments=pairs), keeping one connection/source/FPS cap/redraw
policy. Packaging/live validation pending; no performance outcome claimed.


### FIFO prototype90112 packaged; live comparison blocked

Release-signed optimized APK90112 built successfully and installed in place.
Decoder library in APK matches current native build; extracted compiled probe
passes Godot --check-only. Export presets restored. Unit/probe checks above pass.
Prototype remains OFF for ordinary sessions; no buffered capture has run and
no pacing improvement is claimed.

Post-reboot retries did not collect A/B samples. Initial stream-start timeout
led to a harness correction: detect hit=false on Connect instead of treating
successful mouse-event dispatch as a successful click; save connect-press.json.
Later connection did succeed with [120FPS,AIoff,depth-syncfalse,SBSoff,120Hz],
but the stream dropped before capture. Host log repeatedly reports newly created
virtual target {d0b59445-b388-553f-8aa7-e5a85192277e} absent from capture list,
which contains only DISPLAY1. This predates enabling the buffer. Do not attribute
it to FIFO. Saved host records use49989; no re-pairing or host-port edits made.

Added reversible windows_physical_pacing_fixture.ps1 to pin DISPLAY1 and disable
virtual creation for this measurement. Its smoke attempt failed the initial
bridge read because Quest paused Nightfall, before any stream/settings change.
Finally restored original sunshine.conf byte-for-byte, restarted Meteor, and
reset Guardian/proximity overrides. Long alternating comparison did NOT run.
Fixture state: build/verify/windows-pacing-20261130/physical-host-fixture/state.json
(restored=true). Earlier non-fixture failed runs report cleanup_errors=[] and
restore [72FPS,StandardAI,immediate latch,default redraw].

Need user to keep Nightfall foreground with normal tracking. Then prepare the
physical fixture, run --experiment buffer --fps120 --seconds20 --segments1 for
smoke; if valid, --seconds60 --segments3 for6 alternating blocks. Always restore
fixture/headset settings in finally. Reject watchdog fallback, trace overflow,
missing native events, wrong effective mode or low decoder rate. Record added
codec-release/layer latency as well as phase-binned repeats. Investigate virtual
GUID capture failure separately; do not close#66/#92 from these attempts.


### User-ready attempt and public-wrapper correction (90113)

With user foreground,90112 physical-monitor unbuffered20s sample completed:
119.796 decoded FPS,44/2400 reused XR images, runtime stale0. Buffered start
was refused BEFORE enabling the gate: StreamBackend._v2 is NightfallStream,
not StreamConnection; the facade lacked the new methods. Added both forwarding
methods and ClassDB bindings to NightfallStream. Rebuilt/release-signed90113,
in-place install; live reflection confirms both methods present [true,true].
This is wiring validation only, not a buffered performance outcome.

Following host setup/rebuild delays, Quest again switched to system UI. Final
bounded retry had correct [120FPS,AIoff,depthsyncfalse,SBSoff,120Hz], then bridge
stopped during readiness, before pacing_start. ADB confirms Nightfall PID31754
alive, focused app com.oculus.os.clearactivity/.ClearActivity, no Nightfall
crash in crash buffer. No buffered trace or long alternating test collected.

Fixed physical-fixture cleanup process-exit race: a host can vanish after WMI
enumeration; check the live installed path and tolerate an already-exited child.
Original sunshine.conf now restored byte-for-byte; Meteor restarted; normal
Guardian/proximity handling restored. HOWEVER final client cleanup has5 bridge
timeouts, so client settings restoration is PENDING foreground recovery.
Original baseline values [72FPS,StandardAI3,immediate latch,redraw override-1].
Likely current values [120FPS,AIoff]; VERIFY/RESTORE before the next test so
these temporary values are not mistaken for user originals. Last failed run:
`build/verify/windows-pacing-20261130/buffer-wrapper-awake-smoke/summary.json`.
User asked to reopen Nightfall after the update and keep it worn/tracking;
no additional APK build is pending. Buffer remains off in ordinary sessions.


### Completed 90113 long reversal: FIFO release gate is not a useful fix

User reopened Nightfall. First restored and verified [72FPS,StandardAI3];
then prepared reversible physical DISPLAY1 fixture (HDRoff,240Hz). Smoke20s
latest/buffered passed with native gate API present. Long run completed six
alternating60s blocks, same connection/source,120Hz,AIoff,default flat redraw,
immediate GLES latch. Three sampled minutes per condition. This tests holding
MediaCodec output indices before SurfaceTexture release, NOT the review's full
ImageReader/deadline-based presentation buffer.

Results: `build/verify/windows-pacing-20261130/buffer-open-long/summary.json`
and `comparison-summary.json`; standalone `comparison.png`.

| Block | Repeated video images / XR layer samples | Repeat % | Runtime stale sum | Decoder output Hz | Median output-to-layer ms |
|---|---:|---:|---:|---:|---:|
| A1 latest |280/7198|3.89|3|119.928|5.187|
| B1 gate |284/7199|3.94|13|119.643|11.449|
| A2 latest |265/7199|3.68|4|119.993|6.346|
| B2 gate |207/7198|2.88|12|119.411|8.816|
| A3 latest |277/7199|3.85|6|119.993|5.652|
| B3 gate |312/7197|4.34|8|119.540|18.546|

Aggregated normal:822/21596=3.8063%, runtime stale13,119.9713 outputHz.
Gate:803/21594=3.7186%, stale33,119.5315 outputHz. Difference only0.0876
percentage points, inconsistent across reversals; gate adds substantial/variable
latency and is associated with more stale frames/lower decoded throughput.
All source heartbeats advanced; every native trace dropped0 events; all gated
samples had0 watchdog fallbacks. No runtime policy guard changed midcapture.
A successful validity check does NOT mean performance acceptance. Keep OFF.
No claim that decoded image identity repetitions equal physical missed scanout.

Phase reports/plots: `build/verify/windows-phase-20261130/buffer-latest/` and
`buffer-buffered/`. Repeat envelopes still peak at54.07/54.11 seconds, with
~6 cycles of elapsed coverage (alternating gaps). Group circular unwrapping
has75s gaps, longer than half a suspected cycle, so its88/93s drift estimates
can alias and must be excluded. Individual short block period fits remain
limited; the envelope supports persistence, not a new exact hardware clock rate.

Code inspection identifies limitations of this first gate: two-frame priming
is only at startup; there is no maintained minimum presentation delay, and an
unused tick credit can admit a later-arriving output. It does not enforce an
arrival cutoff against a display deadline. Thus this result does not rule out
true presentation buffering. Retaining codec-owned outputs may also constrain
the decoder pool; lower output rate is observed, mechanism not isolated.
Next implementation should evaluate released-image FIFO ownership/nonblocking
fences (ImageReader prior art), a real display deadline and bounded delay;
keep AI/HDR/transform/lifecycle exclusions explicit and repeat long reversals.
Do not enable this gate as a production pacing fix or close#66.

Both smoke and long runner cleanup_errors=[]; original [72,3,false,-1] restored
by successful bridge actions. Host fixture restored original sunshine.conf
byte-for-byte, Meteor restarted, proximity/Guardian overrides reset. Final
independent bridge reread timed out after the user could remove the headset;
restoration evidence is the completed cleanup, not that extra reread. No commit,
push or release publication. Installed diagnostic APK90113; normal sessions
do not invoke the gate. Virtual GUID capture failure remains separate/open.


### Final-test boundary requested by user

User permits ONE final headset comparison; if no material benefit, STOP this
investigation rather than propose further tuning tests. Do not iterate through
more headset tests/builds after that comparison.

Offline analysis of normal blocks A1/A2/A3:822 repeated native source-copy
identities;748 had a newer codec output already surface-released,74 did not.
All748 releases happened after the most recent TextureLatched event. Release
age at copy: medians0.996/1.077/1.239ms, maxima2.20/2.09/2.24ms. No cases>4ms.
This identifies a narrow release-to-latch boundary; it does NOT by itself prove
RenderServer queueing rather than Android producer readiness is responsible.

Final intervention: opt-in native latch callback executes a pending SurfaceTexture
update immediately before switching FROM its owning Godot EGL context TO the
native shared XR context; then uses its matching transform/fence for the copy.
No holding decoded output buffers or target-delay change. Checks exact owner
context/readiness/native-direct/browser state; records stages11/12 for attempts
and unsupported context. No GDScript on the GL thread. Normal path unchanged
unless probe installs callback; cleared at capture end/tree exit/mode change.
Fence ownership is retained across EGL-switch failure for normal teardown.

Native Android compile and focused GDScript guards/cleanup pass;17 timing/phase
tests pass including new telemetry counters. Release-signed90114 packaging.
Plan one --experiment handoff --seconds45 --segments4 --fps120 comparison:
4 alternating pairs,180 sampled seconds per mode, bounded trace capacity. Same
physical source/FPS cap/flat redraw; old FIFO gate off throughout. Reject context
failures, missing exercise, overflow, wrong effective mode or low decoder rate.
Acceptance requires a clear, repeatable reduction (target>=50% aggregate and
consistent direction in reversals) without a material throughput/stale/latency
regression. Otherwise leave off, report inconclusive/negative and stop.


Final handoff build90114 successfully packaged and installed in place. Packaged
stream library matches current native build; extracted compiled probe passes
Godot --check-only; export presets clean. Physical fixture prepared before
asking user to reopen/wear headset. User readiness reply not yet received;
bridge check63518 times out, so NO final comparison has begun. Restoring host
fixture while waiting. One final comparison remains, not an authorization for
additional iterative tests. New APIs are on TextureUploader and native XR
renderer (existing wrapper getter used); no facade methods required.

Next ready turn: bridge port63518. Verify normal [72FPS,StandardAI3,immediate,
redrawoverride-1] first; pending restore from prior runs was resolved before
successful buffer-open-long cleanup. Prepare physical fixture, await completion,
then run ONE --experiment handoff --seconds45 --segments4 --fps120 comparison,
no separate smoke. Always restore host/headset/client settings in finally.
If negative, invalid or inconclusive, stop as requested; do not propose more
headset tuning. No FIFO output gate during this test. If positive, report its
limits without silently enabling for normal sessions.


### FINAL COMPARISON COMPLETE — stop this investigation as requested

User reopened Nightfall; verified normal72FPS/StandardAI3, both native APIs
available. Ran the single authorized --experiment handoff --seconds45
--segments4 --fps120 comparison on physical DISPLAY1 (240Hz,SDR), same stream,
AIoff,FIFOgateoff,default flat redraw/immediate latch. Four45s samples per mode
=180s each; eight alternating blocks. No additional headset tests authorized or
planned for this investigation. Final diagnostic APK90114 remains installed;
late latch and FIFO gate are both opt-in and OFF for ordinary use.

Artifacts: `build/verify/windows-pacing-20261130/last-handoff-abab/summary.json`,
`comparison-summary.json`, `comparison.png`; per-mode phase plots under
`build/verify/windows-phase-20261130/last-queued/` and `last-xr-latch/`.

| Pair | Normal repeated images / layer samples | Late latch repeated images / samples | Normal/late runtime stale sums |
|---|---:|---:|---:|
|1|108/5399|202/5399|9/4|
|2|239/5400|101/5400|9/7|
|3|251/5400|142/5399|8/10|
|4|270/5400|243/5400|14/6|

Normal868/21599=4.0187%; late688/21598=3.1855%,20.73% relative reduction,
0.8332 percentage points absolute. Direction improved in3/4 pairs, first pair
worsened. This misses the preregistered>=50% acceptance target; do not lower
that target post hoc or call this a decisive fix. Native video image identity
is not actual panel scanout; no causal/statistical generalization to the Quest2
reporter or AMD made. Clock phase, missing outputs and workload variability
remain interpretation limits.

Runtime stale sums40 normal vs27 late. Decoder output119.8334 vs119.8492Hz,
essentially unchanged. Per-block median output-to-layer latency normal
6.101/5.579/5.090/5.309ms versus late5.107/5.141/4.727/4.274ms. These are
per-block medians, NOT pooled percentiles. No artificial presentation delay.
All source heartbeats advanced; trace overflow0 and context failures0 across
all blocks. All2309 native late-latch attempts picked up a newer texture. In
1732 cases the pre-latch identity matched the previous source identity; this
is a within-intervention counterfactual observation, NOT1732 measured repeats
prevented relative to the control condition. Do not conflate it with868vs688.

Conclusion: measurable narrow release-to-latch handoff effect, but no decisive
pacing fix under the stated criteria. LEAVE EXPERIMENTS OFF. STOP this frame
pacing investigation here per user; no more speculative builds, tuning loops,
or proposed headset tests unless user explicitly reopens the work. #66 not
closed. Existing production redraw/cap policies are not changed by this test.

Cleanup: summaryok=true,cleanup_errors=[]; original[72,3,false,-1] restored by
successful runner bridge actions. Original sunshine.conf restored byte-for-byte;
Meteor restarted; Guardian/proximity overrides reset. Final independent bridge
reread timed out after headset could leave foreground; no further wake/retry
performed. Restoration evidence is successful cleanup, not that extra reread.
No commits,pushes or release publication in this investigation. Separate virtual
GUID capture failure remains open; this final test used reversible physical
capture only.


### New user authorization: MoonlightXR reference comparison (2026-12-01)

User explicitly reopens headset testing for a MoonlightXR/Nightfall comparison
and requests rereading issue#66. This supersedes the earlier stop for this
reference comparison; it is NOT a request to resume speculative Nightfall
tuning. Do not silently run further experimental latch/FIFO variants.

Read issue#66 including Dec1 update. Important distinctions: original Quest3/
WindowsAMD report names MoonlightXR Balanced pacing and latest60FPS mode;
actual headset Hz was not confirmed. Separate Quest2/RTX5060Ti/Win11 report
uses120Hz1440p virtual display, also tried72; video interruptions reportedly
leave the headset scene smooth. Exact software versions/UFO settings unknown.
This PC is RTX3090/Quest3, so comparative evidence is not exact reproduction.

MoonlightXR source75d92f25, version12.1-xr0.4.3/code31407, locally signed stock
release at C:/Users/Ty/Development/moonlight-android-xr/build/releases/
MoonlightXR-0.4.3-local-release.apk. Source clean;335 Java tests,47933 native
checks pass. No Moonlight APK installation, pairing or comparison run yet.
ADB devices-l is EMPTY; Windows Get-PnpDevice also shows no Quest/Oculus/ADB
USB device. User asked to power on/reconnect data cable and accept debugging.
Do not reset/uninstall apps to resolve missing physical USB detection.

Source review: Moonlight MediaCodecDecoderRenderer Balanced uses a two-output
queue, Choreographer releaseOutputBuffer(index, frameTimeNanos), and records
render counts at release. Its XR loop consumes SurfaceTexture onFrameAvailable
counter after nativeWaitBeginFrame, then calls updateTexImage before native
render. Nightfall has no equivalent stock Balanced policy. Comparing Moonlight
network loss or output-release counts with Nightfall native XR image reuse
would be invalid; same event definitions are required for exact repeat claims.

Plan after USB returns: check installed package/signature first, preserve all
existing app data. Install local Moonlight release only if absent/compatible;
never uninstall to bypass signature mismatch. Pair independently to same host.
Match physical capture target, codec,1440p,bitrate,SDR,network,AIoff. Compare
Moonlight Balanced and Nightfall normal, experiments off. Start60 streamFPS/
120 actual panelHz as issue requests, then120/120 as a separate condition.
Record actual application loop/submission rate too: Nightfall's current
apply_display_refresh_rate maps60FPS to120Hz but sets Engine.max_fps=60;
Moonlight's XR loop waits on every XR tick. Expected regular2:1 repetition must
be distinguished from excess repeats. Existing capture runner only supports
matched72/120; DO NOT pass60 into it and interpret raw repeat counts unchanged.

Start with stock-client configuration/whole-app metrics. For exact video-image
repeat comparison, Moonlight needs equivalent source-timestamp/XR submission
telemetry; stock rendered/network counters are not proof of smooth presentation.
If instrumentation is needed, keep a separate comparison build, bound logging,
and establish no obvious observer regression against stock. Avoid confusing
Moonlight Comfort/Balanced depth PRESET with the frame-pacing Balanced setting.
No RTSS install/system capture-policy changes yet; report current limiter state.
Always save/restore test settings and the reversible physical-host fixture.


### 2026-12-01: MoonlightXR black screen / host retry failure

User also reports earlier failures from a plain Moonlight laptop client. Pairing
is not the immediate blocker: MoonlightXR opens AppView and loads the app list.
Host log at 22:16:04 reports video UDP 49998 bind failure; retries at 22:22:20
and 22:22:59 fail control UDP 49999, returning RTSP ANNOUNCE 500 before frames
can start. Windows endpoint inspection shows control 49999 owned by the same
bundled sunshine.exe (PID 6388), not another Vibepollo instance. At inspection,
video 49998 and audio 50000/50002 can bind; control cannot. Windows lists a
50000–50059 exclusion, but direct UDP probes succeed for audio: do not infer
that exclusion is the current cause.

Root cause of sticky retries: safe::shared_t::ref placement-constructs its
context, but fails to destroy it when the startup callback returns nonzero.
The next attempt placement-constructs over live ENet/Asio socket owners, leaking
those handles. Fix destroys the context on failed/throwing startup without
calling the full shutdown callback (workers were not fully started). Successful
reference lifetime and shutdown are unchanged. Reproducible patch is
`test/vibepollo_failed_start_cleanup.patch`; the Windows host patch build script
applies it along with the existing single-output HDR patch.

Validation: all 33 upstream thread-safe tests pass, including failure/retry and
throwing-startup regression tests. `test/vibepollo_startup_socket_test.cpp` uses
real exclusive Windows UDP sockets: unpatched header fails with “failed startup
retained control socket”; patched header passes four induced partial bind
failures, then a successful retry and normal shutdown. Artifacts under
`build/verify/moonlight-reference-20261201/`. Full Windows release host rebuild
and live stream verification pending at this point; do not claim capture/image
quality fixed from socket tests alone. Existing pairings/config preserved.


Live verification completed: rebuilt Windows Release sunshine.exe deployed with
original binary backup; installed SHA256
`29a17cc48cb3aa82f6e00ee145505efece0c7c8d2b8b7038295e55d79986241e`.
Meteor and bundled host restarted on the same base 49989; config and pairings
unchanged. MoonlightXR Desktop now reaches video/audio setup, native WGC capture
of DISPLAY1, HEVC NVENC, and MediaCodec 2560x1440 output at requested 90 fps.
A local headset screenshot confirms the real desktop image is visible, not
black. This stock setup has default local depth enabled and is NOT yet the
controlled Balanced/AI-off pacing baseline. No performance conclusion drawn.
Screenshot/log artifacts may contain private desktop content: do not publish.
Original trigger of the first video-port conflict remains unestablished; the
subsequent sticky control-port leak is reproduced and fixed. No permanent host
capture-policy override, unpairing, or Nightfall APK change was needed.


### MoonlightXR comparable presentation probe prepared (2026-12-01)

User confirms the host fix works and explicitly authorizes proceeding with
MoonlightXR versus Nightfall pacing analysis. No further speculative Nightfall
pacing-policy changes. Separate Moonlight branch
`analysis/nightfall-frame-pacing-reference`, based on `75d92f2559a9`.
Release-signed diagnostic APK installed IN PLACE, pairing preserved:
`C:/Users/Ty/Development/moonlight-android-xr/build/releases/MoonlightXR-0.4.3-pacing-local-release.apk`
SHA256 `b3b9ba8f15609ff09ecffdf6482a25159e360c907f1fe3758f9096576d002ac0`.
The original locally signed stock APK remains beside it. Java suite: 339 tests,
0 failures/errors/skips (335 upstream plus four recorder/identity tests).
Native release libraries compile for all four ABIs. No debug APK used.

Source patch saved as `test/moonlight_xr_pacing_probe.patch`. Opt-in file:
`/sdcard/Android/data/com.gilleece.moonlightxr/files/pacing.properties`.
No file means original preferences and no tracing. With a file, temporary
in-memory stream overrides (not persisted): 2560x1440, HEVC, 40 Mbps, SDR,
AI depth OFF, requested FPS, Balanced or latency. Bounded recorder has 524288
three-integer rows, warmup default20s, sample max180s; CSV file I/O only on a
background thread AFTER sampling. Native extra array is null without recording.

Important timestamp correction: MediaCodec.releaseOutputBuffer(index,long)
assigns the surface timestamp, so SurfaceTexture.getTimestamp() must NOT be
assumed equal to media PTS. Probe maps explicitly assigned render timestamps
back to known decoded PTS, also verifies preserved-PTS producers; unresolved
identity/unsupported buffer index/overflow invalidates a trace. See official
https://developer.android.com/reference/android/media/MediaCodec . Native probe
tracks media identity only after successful video swapchain release, and records
that identity on successful XR frame submission with a visible video layer.
Predicted XrTime/period recorded in their own epoch, never subtracted from PTS.
This is XR submission identity, NOT physical scanout.

Common analyzer `test/compare_client_pacing.py` normalizes native Nightfall
layer queries to one final image per post-draw interval, compares them with
Moonlight's per-XR-frame image, and reports output→release→latch→XR timing,
actual codec/runtime rates, repeated video images and omitted decoder outputs.
Four analyzer tests pass; existing12 pacing analyzer tests pass. Existing NF
trace cross-check reproduces108 repeated layer images for last-handoff block1.
No new reference measurements collected yet; no performance conclusion.

Prepared bounded runner `test/run_moonlight_reference.py`: default sequence
Moonlight Balanced → Nightfall default → Moonlight latency → Moonlight Balanced
→ Nightfall default, 180 sampled seconds each, 120FPS/120Hz. Nightfall traces
split into three60s windows to stay below its existing100000-row cap. Uses
reversible physical-host fixture (same DISPLAY1), same animated desktop pattern,
same40Mbps/HEVC/1440p/SDR settings; existing native FIFO/late-latch OFF. Saves and
restores extra Nightfall preferences, original probe file, host configuration,
source process and proximity/Guardian overrides. Existing NF baseline runner
independently restores AI/FPS/latch/redraw. Check live effective settings and
metadata before interpreting any run. Initial short instrumentation validation,
if needed, is a smoke check, not evidence comparing pacing policies.

CURRENT BLOCKER: launching Nightfall hit Quest Guardian/ClearActivity; USB works
and device is awake but Nightfall is paused, bridge63518 read times out. User
asked asynchronously to dismiss tracking/boundary prompt and leave Nightfall
visible. DO NOT repeatedly ask for readiness, do not call failed captures a
negative result. No physical-host fixture currently active; no Moonlight probe
file pushed yet. Nightfall installed90114 unchanged. Ordinary Quest overrides
reset before yielding. On readiness, verify bridge first; then one bounded
instrumentation smoke to check identity mapping/actual120Hz, followed by planned
comparison if valid. Do not silently resume Nightfall experimental tuning.


### 2026-12-02 recovery / Ethernet-only comparison status

User explicitly requires Windows host Ethernet10.0.0.13; they disabled Wi-Fi
and reseated Ethernet. Both adapters were Up before that change (.13Ethernet,
.24WiFi); Quest TCP connect to .13 timed out before cable reseat and connects
successfully afterward. Quest USB Link remains OFF; do not confuse host Ethernet
with USB networking. Do not change Nightfall's paired host address to .24.
Moonlight's paired PC entry was refreshed via its normal Add PC flow to
10.0.0.13:49989, without deleting/re-pairing anything. An ADB-injected stray 'o'
in its text field was corrected and normal PC list returned.

New reference APK installed in place:
`MoonlightXR-0.4.3-pacing-ethernet-release.apk`, SHA256
`4a6c4428ce395dfa399831caf446cda0009c3de78ca363f47bca1259bead118b`.
339 Java tests pass. Optional host=10.0.0.13 and route=direct|proxy override
ONLY Game's in-memory endpoint (49989/49984 or50989/50984), preserving paired
identity and pinned certificate. This matches direct versus Meteor on exactly
the same Ethernet address. Updated source patch archived in parent test folder.

Only valid full-rate reference so far is the20s instrumentation smoke:
`instrumentation-smoke-3/1-moonlight-balanced/1-moonlight-balanced-120.csv`.
120fps/120Hz verified, dropped rows0/unresolved identities0, repeated submitted
video194/2399=8.0867%, output→XR p50=13.775ms/p99=15.965ms. Output2397,
surface releases2398 (window boundary), latched/copied/submitted unique2206;
explicit decoder queue drops0. Short, older Wi-Fi/direct setup: NOT evidence
Moonlight is smoother or worse than Nightfall, and not the final comparison.

Long `moonlight-direct-long` attempt interrupted by user disabling Wi-Fi:
control connection failed around119s and trace never completed. Discard.
Long Ethernet `ethernet-direct120-b` DID complete180s, but is NOT full-rate:
actual codec18.572Hz versus runtime119.997Hz. Host captured DISPLAY15 while
animated source was on another monitor. 84.52% repeated XR images and zero
omitted decoder outputs are expected under-rate input, NOT an84% pacing defect.
Report under `ethernet-direct120-analysis/summary.json`; do not present its plot
as a valid client comparison. A physical-host fixture is required to pin both
capture and source to DISPLAY1 for this control.

No fresh Nightfall trace succeeded yet. Early test setup used stale selected
Desktop881448767 versus current cached Desktop1463301596, and WelcomeConnect
hit testing was not a reliable launch. Baseline runner now resolves cached
Desktop by name and calls the normal start_stream deferred path directly.
Connection attempts before Ethernet reseat reached no host launch; no pacing
result. They restored FPS/AI/latch/redraw and extra preferences. Later cold
starts encountered Guardian; preserve Nightfall process across app switches.
No experimental FIFO/late-latch policy enabled.

Current physical attempts `ethernet-physical-direct` and `...-b` stopped BEFORE
sampling: Quest intercepts fresh launches with Guardian / Finding position in
room. Sometimes Android exposes Continue without tracking, sometimes hierarchy
is blank; do not repeatedly blind-click or claim a capture ran. Physical host
fixture state is restored=true, no capture/source process active, probe file
removed by finally, normal proximity/Guardian restored. Latest async question
asks user to put on Quest, dismiss prompt, and leave MOONLIGHT PC LIST visible
WITHOUT starting stream. Await response; no repeated readiness request.

Runner now supports --reference-only (no Nightfall settings), --physical-host
(reversible DISPLAY1 config), --preserve-reference (no Moonlight cold stop),
--route direct|proxy, bounded early startup validation, unique file names and
abort marker. It analyzes each completed trace and rejects overflow/unresolved
identity or failed matched-rate checks instead of reporting success for slow
input. Four common analyzer tests pass. Best next command once user is ready:
`/usr/bin/python3 -u test/run_moonlight_reference.py --reference-only --physical-host --preserve-reference --route direct --seconds180 --sequence moonlight-balanced --out build/verify/moonlight-reference-20261201/ethernet-ready-direct`
(use separate --seconds and180 arguments). Verify logged capture DISPLAY1 and
endpoint13:49989 before letting the sample finish. Then same Moonlight Balanced
through proxy13:50989, then fresh Nightfall through Meteor13. Report Moonlight
numbers first; user correctly challenged repeated setup claims without stats.
No production pacing fix, commit, push or GitHub issue update in this work.


## 2026-12-02 — completed matched client/route comparison

All captures use host Ethernet 10.0.0.13, Quest 3, physical DISPLAY1,
2560x1440 HEVC 40 Mbps SDR, 120 fps / 120 Hz, AI off and animated source.
No experimental FIFO, redraw or late-latch policy was enabled. MoonlightXR
uses Balanced pacing, with diagnostic instrumentation only. Each condition
contains 180 sampled seconds; Nightfall uses three 60-second windows to stay
within the native trace capacity. Every included trace passes identity,
overflow and measured-rate validation. Analyzer's matched-rate threshold is
97% of target, not a claim that the two clocks are synchronized.

| Client / route | XR transitions | Repeats | Repeat % | Decoded outputs not submitted | Released not latched | Latched not submitted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonlightXR direct | 21595 | 165 | 0.764 | 111 | 110 | 0 |
| MoonlightXR Meteor | 21596 | 437 | 2.024 | 361 | 361 | 0 |
| Nightfall Meteor | 21594 | 856 | 3.964 | 843 | 24 | 819 |
| Nightfall direct | 21594 | 943 | 4.367 | 908 | 29 | 879 |

Repeated images and omitted decoded frames describe related consequences;
do not add them. These are XR image submission identities, not panel scanout
or network packet-loss counts. Eligible output counts exclude window edges.
Measured codec rate ranges: Moonlight direct119.672, proxy119.5595;
Nightfall proxy119.7595–119.9952, direct119.5762–119.9608 fps. Runtime about120Hz.

Codec output interval p99 (ms): Moonlight direct10.537 / proxy10.816;
Nightfall direct11.103 / proxy10.770. Codec-output-to-first-XR CPU sample
p50/p99 (ms): Moonlight direct12.057/18.309, proxy9.599/15.982;
Nightfall direct5.712/10.031, proxy5.556/9.996. CPU submission endpoints differ
slightly across clients; this is not full end-to-end or photon latency.

The useful localization is AFTER texture latch in Nightfall:819/843 and
879/908 omitted decoded outputs had latched but never reached an observed
released XR layer. Moonlight's omissions are mostly before latch. Nightfall
uses less post-decode delay but repeats more, on both routes. This supports
investigating presentation admission/copy scheduling and its buffering versus
latency tradeoff; it does not prove a specific fix or exclude upstream jitter.
Both clients still have bursts; a single sequential pair does not establish
that Meteor causes Moonlight's direct/proxy difference. Source/refresh clock
phase and run variation remain confounds. This is120Hz Quest3/RTX3090 evidence,
not confirmation of the issue reporter's60Hz or Quest2/RTX5060Ti result.

Artifacts under build/verify/moonlight-reference-20261202/:
- ethernet-ready-direct and ethernet-ready-proxy: full Moonlight traces.
- nightfall-matched-routes/1-nightfall-default/captures: full Meteor Nightfall.
- nightfall-direct-complete: full direct Nightfall, summary ok=true, no cleanup errors.
- comparison/summary.json and comparison/comparison.png: eight traces, four groups.
- interrupted-run-recovery.json: verified final restoration, ok=true, cleanup_errors=[].

The original combined controller was terminated during its second condition;
its root summary remains incomplete and must NOT be called successful. Its
first direct60s block is supplemental and excluded from the four-group result.
Reran direct as a complete3x60s capture, then manually restored the outer state.
Original settings restored:72fps, AI mode3, USBoff, HDRoff, all saved extra
preferences; physical host fixture restored; proximity/Guardian restored.

Route validation exposed a separate trust mismatch: saved Meteor public key
97f150... differs from locally verified Windows service keyc76808.... Nightfall
silently falls back to direct when rejecting it. To measure proxy honestly,
verified the key from the locally owned service discovery endpoint and used a
temporary public pin. Original complete public pins backed up before mutation
and restored/compared byte-for-byte afterward. No GameStream pairing or private
key was changed. Normal Windows Meteor discovery still needs intentional user
trust rotation if this is the desired host; do not silently delete trust pins.

Four analyzer unit tests pass. No production pacing changes, APK replacement,
commit, push or GitHub issue update in this comparison. Next work should examine
why latched frames miss Nightfall's XR image admission near recurring bursts,
using these traces and Moonlight's buffered release policy as the reference.

## Direct-only follow-up after the restart

Restarted the installed Meteor only when absent; verified its bundled host
and discovery/direct/proxy listeners (49900/49989/50989). Quest is connected,
ADB forward63518 restored, Nightfall reopened and bridge responds in server
selection. Pairings and trust pins were not changed.

`test/analyze_direct_handoff.py` adds CPU event-order analysis with three
regression tests distinguishing overwrite, duplicate latch calls and an
actually stale source copy. Saved output:
`build/verify/moonlight-reference-20261202/direct-handoff/summary.json`.

Important refinement of the earlier localization: **zero native copies used
an older-than-latest latched identity** in all three direct Nightfall windows.
The copy source repeats290/291/362 times (943 total). Each repeated copy has
zero intervening distinct texture latch updates. Conversely,274/274/331 copy
intervals contain two distinct latches:879 intermediate textures overwritten
before the next copy. A second updateTexImage call returning the same identity
is correctly excluded. This explains the879 latched-but-not-submitted images
without implying a stale swapchain selection bug.

779/943 repeated copies had a newer codec output callback already recorded;
its age at the copy was about1ms median (per-window0.925–1.028ms). An available
codec output does NOT prove its asynchronously released Surface buffer was
ready for updateTexImage. Need distinguish producer readiness, queued render
callbacks and sample phase before changing ownership or adding waits.

Code comparison: Nightfall releases codec outputs immediately and queues a
Godot render-thread texture update from its decode worker. Native flat-video
copies already run every XR frame and select the latest latched identity.
Moonlight Balanced instead maintains a codec output queue (limit2), releases
at most one output per Choreographer tick with a display timestamp, and drops
oldest outputs only when full. Minimum-latency mode drains to the latest codec
output and releases immediately. Both ultimately use a latest-image
SurfaceTexture, so a client-name comparison alone does not isolate buffering.

The earlier Nightfall FIFO gate remains rejected/off: it failed the long
reversal, and its unused tick credit can admit late arrivals. Do not equate
that gate with Moonlight's display-callback release policy or silently enable
it. Next controlled test is direct Moonlight minimum latency followed by a
fresh direct Balanced capture,180 seconds each, same physical source/settings.
Runner artifacts: `build/verify/moonlight-reference-20261202/direct-pacing-policy`.
This changes diagnostics/preferences temporarily, not production pacing code.

Live follow-up status: both `direct-pacing-policy` and
`direct-pacing-policy-retry` stopped before any valid capture. First attempt
found no Moonlight process immediately after launch; opening PcView explicitly
started PID18814. Retry stayed in PcView, never logged probe configuration or
decoder startup. Fresh UIAutomator dumps returned null root; activity state
showed Nightfall foreground and Moonlight PcView paused/invisible. Sending Home
and reordering PcView did not expose a usable UI tree. Do not label old SQLite
legacy-database migration warnings as the cause or old Dec1 crash logs as a
fresh crash. No new performance result from these attempts. Both runner
summaries have cleanup_errors=[], physical fixture restored=true, probe files
restored/removed. Meteor/managed host left running. Async question asks user
to open Moonlight's PC list manually; keep question pending until reply.

New offline handoff analysis tests3/3 and common comparison tests4/4 pass.
No production pacing change or new APK deployed. Temporary matplotlib target
from the previous session is absent after restart; no new timeline plot was
produced (existing four-condition chart is intact).

### Subsequent proceed: Guardian confirmed during launch, no new timings

Additional direct-only startup attempts (`direct-policy-ready`, `...-explicit`,
`...-foreground`, `...-fresh`, `...-waited`, `...-awake`) all stopped BEFORE a
valid measurement. All final runner summaries have no runs/cleanup_errors=[];
physical fixture restored=true. Do not mix these with successful Dec2 traces.
Installed Moonlight APK SHA256 verified4a6c4428...: instrumented build remains
installed, no reinstall or pairing reset performed. Public host serverinfo
verified UUID5E323545-30E8-812B-799E-9F9EA722EAB9 and expected display name.

One startup smoke using explicit UUID/Desktop ID reached GameXR after stopping
Nightfall's process. That proves only activity launch, not a valid probe run
or cause of the earlier failure. Subsequent collector relaunches still failed.
During `direct-policy-awake`, checked power/foreground WHILE launch pending:
power=Awake, foreground=com.oculus.guardian/...GuardianDialogActivity, Moonlight
PID absent. Fresh UIAutomator dump exposes no controls. This establishes the
current blocker. A post-cleanup status had said asleep; cleanup resets normal
proximity, so that alone does not establish sleep caused an earlier failure.
Old Dec1 crash reports are not fresh crashes.

Runner diagnostic improvements: optional --host-uuid/--desktop-id bypass cache
lookup, print launch replies, explicit wake event in heartbeat, inspect
`dumpsys activity activities` for immersive Guardian focus (the Quest's window
dump missed it). Do not wait for PcView resume before checking Guardian: -W
there stalls45s behind the prompt. Shortcut launch still uses bounded -W.
Seven analysis tests pass; runner source compiles. Production pacing untouched.

Plot dependencies restored under /tmp/nightfall-phase-py. New illustrative
saved-trace timeline: `build/verify/moonlight-reference-20261202/direct-handoff/timeline.png`
and timeline.json. Shows F2 released about1ms before a repeated XR copy,
latched about6ms afterward, then overwritten by F3 before the next copy.
Does not distinguish actual Surface readiness from render callback scheduling.

Pending async user request now specifically asks to dismiss Guardian and leave
MOONLIGHT PC LIST visible, then reply “MoonlightXR is visible”. No more blind
retries until foreground is usable. Next run should preserve Moonlight process:
`/usr/bin/python3 -u test/run_moonlight_reference.py --reference-only --physical-host --preserve-reference --route direct --host-uuid 5E323545-30E8-812B-799E-9F9EA722EAB9 --desktop-id1463301596 --seconds180 --sequence moonlight-latency,moonlight-balanced --out build/verify/moonlight-reference-20261202/direct-policy-visible`
(separate --desktop-id/1463301596 and --seconds/180 arguments). Nightfall's
process was stopped without clearing app data; do not relaunch it before the
reference test. Installed Meteor and bundled host remain running. No commit,
push, APK change, trust mutation or new measured pacing outcome this turn.

### Completed new direct minimum-latency reference (after user dismissed Guardian)

User confirmed Moonlight visible. Preserved process; full180s low-latency run
completed at `direct-policy-visible/1-moonlight-latency/`. Probe configured
120fps,1440pHEVC40MbpsSDR,depthoff,direct13:49989; measured codec119.78285fps,
runtime119.99805Hz. Valid identities, no overflow, matched-rate checks pass.
21596 XR transitions,418 repeats=1.93554%,381 eligible outputs not submitted,
all381 released-but-not-latched,0 latched-but-not-submitted,0 explicit codec
queue drops. Decoder output interval p99=10.871ms. Output-to-XR p50/p95/p99=
5.167/8.507/9.025ms; output-to-release median0.243ms;
release-to-latch median4.230ms; latch-to-XR median0.666ms.

The second Balanced condition actually logged a new probe/decoder startup,
but runner falsely rejected it because a PRIOR stream's normal disconnect
message remained in the same process's logcat backlog. Fixed active_probe_log
to scope startup/error checks after the exact current tag marker; three tests
verify old error exclusion, current error preservation and tag-prefix safety.
The combined root summary remains ok=false; only its FIRST completed trace
is valid and included. Second condition was interrupted before completion.

Fresh Balanced retry `direct-policy-balanced-final` returned to PcView without
starting a probe. No valid measurements; cleanup_errors=[]. A new explicit
--manual-launch option prepares config/fixture then waits120s for user Desktop
launch while logging and monitoring (no automatic activity switch). User was
asked to start Desktop after `direct-policy-balanced-manual` reported ready;
no stream started within the window, runner restored fixture/config/proximity,
summary has no runs, cleanup_errors=[]. Fresh Balanced recheck remains undone.
No live capture is left armed. Do not equate this timeout with pairing failure
or speculate further on launch cause without current evidence.

Direct-only chart/report now at `direct-policy-comparison/comparison.png` and
summary.json: NEW minimum-latency trace + EARLIER valid direct Balanced trace
from ethernet-ready-direct + EARLIER3x60s direct Nightfall traces. All traces
pass measured-rate/identity checks. Three sampled minutes per condition, not
an alternating same-session causal trial. Explicitly label the earlier runs.

| Direct120Hz condition | Repeats | Omitted decoded outputs | Output→XR median | Latch→XR median |
| --- | ---: | ---: | ---: | ---: |
| Moonlight minimum latency (new) |418 /21596=1.936%|381|5.167ms|0.666ms|
| Moonlight Balanced (earlier) |165 /21595=0.764%|111|12.057ms|0.637ms|
| Nightfall normal (earlier) |943 /21594=4.367%|908|5.712ms|3.238ms|

Interpretation: Balanced buffering is not the whole client gap. Moonlight's
unbuffered path still repeats less at comparable post-decode latency. Its code
uses SurfaceTexture.OnFrameAvailable to increment pendingFrames, then updates
texture inside the XR frame loop, immediately before native copy. Nightfall
updates texture in separately queued decode-triggered render callbacks and
copies continuously later. Its zero-update / two-update copy intervals remain
the concrete localization. API confirms updateTexImage selects latest image
and may skip intervening frames:
https://developer.android.com/reference/android/graphics/SurfaceTexture

Next distinct diagnostic should evaluate an exclusively XR-loop-owned texture
latch for flat video, with async latch callbacks disabled in that mode, rather
than another extra late-latch call alongside the old callbacks. Earlier late
latch experiment did not isolate exclusive ownership and did not decisively
improve cadence. Keep off by default, preserve browser/AI/depth-sync/HDR/lifecycle
paths, verify actual mode and compare long direct runs before any production
change. No implementation or performance claim for this proposal yet. CPU
endpoint differences and sequential run phase remain limits; no physical
scanout or full end-to-end latency claim and no closure of#66.

Host fixture verified restored=true; Meteor/managed host left running;
Nightfall process stopped earlier, data/pairings preserved. No new APK, trust
mutation, production pacing change, commit or push. Ten analysis regression
tests pass; runner source compiles. The manual-launch question is unanswered,
but its capture window has expired: user should NOT assume collector armed.

## Exclusive XR-owned latch prototype and completed direct A/B/A/B/A/B

User authorized proceeding with the distinct ownership experiment. Added
TextureUploader.set_xr_owned_latch(bool), OFF/default/nonpersistent. When enabled,
decode notifications do not schedule updates; already-queued callbacks retire
without updating. Native XR latch callback polls updateTexImage once per copy
on the owning Godot EGL context before the shared native context switch. This
is NOT Java OnFrameAvailable notification parity with Moonlight: it polls each
copy, including when no new buffer has become available. No extra queue, sleep
or delay target. Potential producer/GPU readiness blocking still needs checking.

Admission rejects unsupported/non-native GLES, browser, HDR transfer and
frame-paced GLES. Probe additionally excludes AI/depth sync/HDR requests and
requires continuous native redraw. Capture end, context change in those guards,
tree exit, native direct-mode deactivation and surface teardown clear ownership;
normal scheduling resumes. PCVR handover and broader lifecycle behavior have
not been validated for this prototype. Kept OFF; do not promote as a general
desktop/AI/HDR policy. New bridge pacing_start option xr_owned_latch, collector
--xr-owned-latch and runner --experiment owned-handoff expose diagnostics only.
Common comparison distinguishes xr-owned and default groups.

Optimized release-signed diagnostic APK90115 (0.9.1-dev+0fb8a30-dirty) built,
v2 signature verified, installed in place successfully; package/data/pairing
preserved. SHA2562f37613d67c845e6d25df9d09392d8bcda210a59495b4196f93f94870a95aee8.
Packaged native stream .so matches build and contains new API. Guard/cleanup
tests pass against source AND compiled probe extracted from APK. Android C++
compile succeeded. Five common comparison tests pass, including group separation.
No release/push/commit requested. User confirmed Nightfall active after install.

Completed six60s windows on ONE direct connection at120fps/120Hz,1440pHEVC,
40MbpsSDR,physicalDISPLAY1,AIoff. No FIFO/old late-latch variant active. All six
traces have zero overflow, full-rate decoding (>=97% requested), valid source
heartbeats, unchanged context, no unsupported latch-context events. Every owned
window has zero intermediate latched images overwritten between copies, so
the intended mechanism was exercised. Inner runner summary ok=true,
cleanup_errors=[]. Artifacts:
`build/verify/moonlight-reference-20261202/nightfall-xr-owned-abab/1-nightfall-default/captures/`.

| Window | Repeats / XR transitions | Repeat % | Runtime stale sum |
| --- | ---: | ---: | ---: |
| A1 queued |120/7197|1.667|6|
| B1 XR-owned |108/7199|1.500|20|
| A2 queued |567/7199|7.876|5|
| B2 XR-owned |210/7199|2.917|6|
| A3 queued |628/7199|8.723|6|
| B3 XR-owned |344/7199|4.779|2|

Pooled current-session normal:1315/21595=6.08937%; XR-owned662/21597=3.06524%,
about49.7% relative reduction. All three pair directions improve, but effect
size varies. This is just under the earlier nominal50% threshold, not a basis
to declare acceptance/close#66. Do not compare only the low first minute or
replace this session's normal baseline with an earlier4.37% run.

| Pooled metric | Normal | XR-owned |
| --- | ---: | ---: |
| Output→XR median / p99 |6.007/10.096ms|4.446/8.508ms|
| Latch→XR median / p99 |3.230/4.251ms|0.317/0.566ms|
| Intermediate latched images overwritten |1176|0|
| Decoder output interval p99 |12.143ms|11.798ms|
| Runtime stale total (full windows) |17|28|

Full stale result includes a14-frame reading0.59s into B1. Cause unconfirmed;
do not silently discard or call it definitely instrumentation/initialization.
Supplemental POST-HOC analysis trimming the first5s of EVERY window gives13
normal versus9 owned stale reports across165s per mode (B1 remaining5,B2=4,
B3=0). This helps localize the excess to transition/startup, but is not the
primary result and does not establish a safe production transition.

Chart and common report: `nightfall-xr-owned-abab/comparison/comparison.png`
and summary.json (six traces, two groups; three sampled minutes each). XR image
identities and CPU endpoints, NOT panel scanout or full end-to-end latency.
Improvement supports texture-update scheduling as a real contributor. Residual
repeats and output jitter remain; lack of display-paced buffering is still a
candidate, not proved by these results. Next work should resolve the startup
stale burst and compare a proper bounded pacing buffer, keeping ownership
fixed rather than reviving the already-rejected unused-credit FIFO gate.

Outer wrapper root summary ok=false: AFTER all samples and successful inner
cleanup, its extra-preferences query timed out because the inner runner had
restored normal proximity. This did not interrupt measurement. Outer cleanup
completed with cleanup_errors=[], physical fixture restored=true. Fixed future
wrapper to wake via launch_nf before that post-check. Do not rewrite the old
root status to success. Captured settings at each start supply actual resolution,
codec/bitrate/HDR/route evidence. Explicit post-cleanup bridge verification:
set_xr_owned_latch(false) returnedtrue; preferences [72fps,AI3,HDRfalse,USBfalse,
virtual_count0,virtual_onlyfalse] restored. Proximity override reset. No capture
or experiment remains active; installed Meteor/host left running, trust pins
unchanged. Prototype stays OFF/default in installed90115.

### Source-driven follow-up: actual MoonlightXR policy

User emphasized comparing actual reference code. Full decode/release/readiness/
XR-loop comparison and tested model results are in
[moonlight-xr-pacing-code-comparison.md](moonlight-xr-pacing-code-comparison.md).
Key correction: Moonlight's queue2 does NOT prime two frames at startup or use
the rejected gate's age cutoff/late credit. A dedicated Choreographer callback
selects one oldest queued output, and a real Surface frame-available listener
signals the XR loop.90115 implements neither of those pieces yet.

Saved owned-repeat readiness classification:513 no newer output by copy,94
new output after poll begins,55 before poll by at most0.177ms.607/662 repeats
therefore had no newer decoded output when polling began. New offline replay
implements the reference queue rules, sweeps callback phase/readiness lag and
shows phase sensitivity; best synthetic cases are NOT actual improvements.
Six handoff-classifier tests and five new reference-policy tests pass.

Stale14 boundary has an FPS107 log BEFORE the B1 request and no>11.117ms copy
gap INSIDE B1. This suggests checking measurement transitions and report-window
alignment; no proven cause and raw full counts retained. No fresh APK/headset
run or production change in this follow-up. Next useful native work is the
actual platform-callback queue with readiness/timestamp mapping, not another
Godot-tick approximation of Moonlight Balanced.

### Dec3 replacement completed: four qualified pairs

User kept Nightfall visible for replacement. Before capture, restored original
AI mode3 and confirmed [streaming=false,FPS72,AI3,HDRfalse,USBfalse].
Replacement artifacts: `build/verify/moonlight-reference-20261203/display-paced-replacement-worn/`.
Both inner and outer summaries ok=true, cleanup_errors=[]; automated preference,
physical fixture and wake override restoration completed. A subsequent bridge
read after normal wake restoration timed out, so no additional live state claim.

Replacement45s pair: owned codec119.993Hz,260/5398 repeats; display-paced
codec119.995Hz,0/5398 repeats. Runtime stale counts7 versus2; native render
logged-window median0.281 versus0.280ms (p990.306 versus0.301ms). These are
averaged log windows, not individual-frame CPU/GPU percentiles.

Qualified aggregate (old pairs1/2,5/6,7/8 plus replacement1/2 after restart):
`build/verify/moonlight-reference-20261203/display-paced-qualified-pairs/`.
Selection manifest records excluded disturbed pair3/4. Approximately180 measured
seconds per mode,21592 sample transitions each, all matched-rate/identity checks pass.
- XR-owned immediate:1123 repeats,5.201%; output-to-XR median4.251ms,p998.812ms.
- XR-owned display-paced:20 repeats,0.0926%; median15.250ms,p9920.153ms.
- Relative repeat reduction98.22%; approximately11.0ms additional median
  post-decode delay. Codec interval p99 remains11.538 versus11.598ms: the
  improvement is presentation scheduling rather than faster decode.
- Eligible decoded outputs not submitted:5.169% versus0.0278%; this is video
  identity omission, not network packet loss and not independent of repeat counts.
- Queue stores at most two waiting codec outputs; no additional image copy or
  inference pass. Dedicated display callback thread; total CPU,power and retained
  codec memory impact have not been profiled. Choreographer interval median8.334ms.

This supports a smoothing/latency trade-off on Quest3/RTX3090 direct SDR120Hz.
It is not input-to-photon timing or physical scanout, not a simultaneous Moonlight
comparison, and not validation for AI3D,HDR,PCVR,72Hz or issue reporter hardware.
Both prototypes remain opt-in/off by default. Next decision: offer balanced pacing
as an explicit option, retaining immediate low-latency behavior, then separately
validate AI3D before integrating. No further user capture required for this result.
Eight comparison eligibility tests passed again after replacement.
