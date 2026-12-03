# MoonlightXR pacing source comparison

Reference checkout: `C:/Users/Ty/Development/moonlight-android-xr`, upstream
commit `75d92f2559a91c92a68f05f14fc472b7284cc034`. Local PacingProbe changes
record identities/timestamps and override test preferences; they do not change
the underlying pacing policy. Investigation remains direct-only, SDR, AI off.

## The actual reference path

`app/src/main/java/com/limelight/binding/video/MediaCodecDecoderRenderer.java`:

- `OUTPUT_BUFFER_QUEUE_LIMIT` (line123) is2. In Balanced, the output consumer
  enqueues each decoded output; when already full it discards/releases the
  oldest BEFORE adding the newest (lines1155–1179).
- `startChoreographerThread` (line1084) creates a separate HandlerThread. Display
  callbacks therefore do not depend on the Android activity/Godot main loop.
- `doFrame` (line1034) subtracts the display app-vsync offset, checks an80%-of-
  refresh-period minimum against the last successful release, polls ONE oldest
  index and calls `MediaCodec.releaseOutputBuffer(index, frameTimeNanos)`.
  There is no two-output startup priming requirement and no fixed age cutoff.
  An empty callback leaves no reusable release permission for future arrivals.
- Stop removes the callback and quits/joins its thread (lines1314 onward).

`app/src/main/java/com/limelight/binding/video/XrRenderer.java`:

- Surface initialization installs OnFrameAvailableListener (line673).
- Listener only increments an atomic pending counter (line2570); it does NOT
  latch or draw on the callback thread.
- XR loop calls nativeWaitBeginFrame (line1103), handles input, consumes that
  counter once, and calls updateTexImage/getTransformMatrix on its GL thread
  only if a frame was signaled (line1160). Native copy and submission follow.
- Therefore decoder output available, buffer released to Surface, Surface frame
  available, texture latched, copied XR image and submitted image are distinct
  events. A release notification cannot substitute for Surface readiness.

The recorded Balanced direct trace has21541 scheduled render timestamps, ALL
in the past relative to the CPU scheduling call: median−1.256ms, range−2.447
to−1.178ms. Do not describe this as an arbitrary fixed one-frame future delay.
The bounded queue and display-callback cadence provide buffering/pacing.

## Differences from Nightfall's earlier gate

| Behavior | MoonlightXR Balanced | Rejected Nightfall gate |
| --- | --- | --- |
| Release clock | Dedicated Android Choreographer thread | Main-thread probe's runtime timing query |
| Queue bound |2, drop oldest on producer overflow|Trims when count>3 or oldest age>2 periods|
| Startup |One queued output is eligible at callback|Waits for2 outputs once|
| Empty tick |No selection; next arrival waits for another callback|Unused credit may admit a later arrival|
| Surface release |Timestamped, derived from display frame time|Immediate boolean render release|
| Texture readiness |Actual Surface frame-available notification|Decode-triggered render callback (or diagnostic per-XR polling)|

The90115 XR-owned experiment addresses WHEN/WHERE texture updates happen. It
does not implement the Choreographer queue or Surface readiness listener, and
polls even when no new buffer has been signaled. Its positive A/B result is a
partial step, not reference parity. Do not repeat the rejected gate unchanged
and label it Moonlight's algorithm.

## Remaining repeats in the measured XR-owned traces

`test/analyze_direct_handoff.py` now classifies output availability relative to
the actual native poll-start marker (stage11), not only the later source-copy
marker (stage6). Output in
`build/verify/moonlight-reference-20261202/moonlight-policy-replay/readiness.json`.

Across662 repeats:

-513: no newer decoded output even by source-copy time.
-94: a newer output arrived after the texture poll started.
-55: a newer output existed before poll start, but only0.004–0.177ms earlier.

Thus607/662 had no newer decoded output when the poll began. The remaining55
do not establish stale selection: async Surface readiness is not guaranteed
within a fraction of a millisecond of codec output availability. This supports
testing presentation buffering, not moving the latch progressively later.

## Tested offline reference model

`test/replay_moonlight_balanced.py` models the EXACT bounded release queue rules
above, with synthetic display callbacks and latest-ready Surface selection.
Five tests cover single-output startup, no late credit, producer-side overflow,
the callback-rate guard and absorption of alternating input jitter. Three new
readiness-classifier tests also pass (six handoff tests total).

Replay uses measured decoded outputs/XR poll times from three90115 owned
captures. It sweeps16 callback phases and readiness-lag assumptions0/0.2/0.5/1ms.
Artifacts: `build/verify/moonlight-reference-20261202/moonlight-policy-replay/lag-*.json`.
At0.2ms assumed lag, simulated Balanced repeat min/median/max across phases:

| Recorded input window | Simulated phase min / median / max |
| --- | --- |
| B1 |0.125 /2.879 /3.574%|
| B2 |0.264 /3.192 /4.200%|
| B3 |0.598 /2.921 /4.173%|

These are NOT headset measurements or predictions of a native implementation.
The model excludes actual Choreographer phase/jitter, frame-available dispatch,
codec-buffer backpressure, GPU fences and policy feedback on decoding. Its
immediate-poll model is also sensitive to the assumed readiness lag. Do not
cherry-pick the best synthetic phase and promise sub1% actual repeats.

Useful conclusion: a two-output queue alone does not ensure parity; the release
callback's phase relative to XR polling matters. Next native experiment should
use actual platform display callbacks, record callback/release/frame-available/
poll timestamps, and keep XR-owned latching fixed. Preserve the reference queue
semantics; do not add arbitrary priming, age limits or late credits. Timestamped
release would change SurfaceTexture timestamp identities, so port the explicit
render-timestamp→media-PTS mapping already used by the Moonlight probe before
comparing frames. Keep behavior opt-in, with lifecycle cleanup and backpressure
checks, until direct long reversals and runtime-stale checks pass.

## The14-frame stale burst

B1's first stale14 reading occurs0.59s after its host start request. However,
the VrApi line immediately BEFORE that request already reports FPS107/120;
the subsequent line reports FPS121 with stale14. Inside the B1 native trace,
the largest XR-copy interval is11.117ms, not a14-refresh CPU stall. Producer
texture update window averages around this boundary remain about0.12ms.

This localizes the suspicious event to a transition/measurement boundary and
does not show an ongoing120ms CPU stall in the owned loop. VrApi report windows
and GPU/compositor timing differ; it does NOT prove the stale14 event happened
before mode activation or prove instrumentation is the cause. Keep full raw
counts17 versus28 in the primary A/B report and inspect transition timing in
the next native test. Do not discard the reading as an established artifact.

No new APK, live session, production-policy change, trust mutation, commit or
push in this source/model follow-up. Installed90115 remains off/default.

## Native display-pacing implementation (90116; measured follow-up)

User authorized implementation. Added a diagnostic Java DisplayPacer with its
own HandlerThread/Choreographer, actual frame timestamp minus app-vsync offset,
and native token callbacks. AndroidDisplayPacer caches no raw codec pointer:
registry tokens own weak callback state; callback captures weak codec lifetime.
Stop invalidates token before removing/joining the Java callback thread, outside
codec event mutex. A heartbeat wakes the decoder watchdog if vsync pauses.

Native DisplayPacingQueue implements limit2, drop oldest on producer overflow,
oldest one-per-callback selection and80%-period guard. No priming/age cutoff/
late credit. Selection is handed to existing decoder worker for actual timed
AMediaCodec release; the Java callback never releases codec buffers itself.
Discards are also returned by the worker. Callback timestamps, release target,
discarded outputs, worker-busy and watchdog fallback are recorded.

SurfaceFrameIds keeps scheduled Surface timestamp separate from media identity,
accepting only known scheduled timestamps or verified released media PTS. It
persists across capture windows and resets at codec session init. Unknown
surface timestamps become stage98 and invalidate the collector. No production
pacing default changed. Owned texture polling remains fixed in BOTH conditions;
this isolates release pacing, not a simultaneous OnFrameAvailable adaptation.

Probe requires SDR/AIoff/native active desktop, owned latching, at least2s warmup
for paced release. Both comparison conditions use5s warmup, then record actual
measurement-start wall time for runtime-log alignment. Mode change, PCVR
suspension, missing callback/watchdog, stop and tree exit restore modes. Native
queue has fail-open on missing vsync; collector rejects fallback/partial/missing
identity or callback rate below97% of requested. 45s blocks avoid100k trace cap;
four alternating pairs give180 measured seconds per mode. Outer runner now owns
proximity restore when it invokes inner runner (--leave-awake), avoiding a
nested cleanup sleep between measurement and final preference verification.

Build90116 optimized/release-signed, APK SHA256
34af24e41434f06caa0e2e3f5dee323ff839ad9a3c1aaaadd11b2438acc743b6.
Verified v2 signature, packaged native hash match, Java factory/JNI callback
presence, and guard/cleanup tests AGAINST COMPILED APK probe; installed in place,
data/pairings preserved. Native queue/identity and timing-trace C++ tests pass;
six common analyzer tests and expanded GDScript lifecycle tests pass.

Short integration completed: `build/verify/moonlight-reference-20261202/display-paced-smoke/summary.json`
ok=true,cleanup_errors=[]. Direct120Hz/120fps/1440pHEVC40MbpsSDR,physicalDISPLAY1,
20 measured seconds each after5s warmup. Unbuffered owned59/2399 repeats(2.459%);
paced4/2399(0.167%), codec119.992fps, display callbacks about120Hz, no unresolved
IDs/overflow/watchdog/owned-invariant failure, paced runtime stale0. Paced
output→XR median15.903ms,p99=18.346ms versus owned3.146/5.622ms. This is wiring
validation ONLY, not long-run acceptance or a parity claim. Fixture/settings
restored successfully.

Long alternating run (completed; see validity qualification below), command:
`/usr/bin/python3 -u test/run_moonlight_reference.py --physical-host --route direct --seconds180 --sequence nightfall-default --nightfall-experiment display-paced --out build/verify/moonlight-reference-20261202/display-paced-long-abab`
(separate --seconds and180 arguments). Log /tmp/display-paced-long-abab.log.
Eight45s windows (owned/paced repeated4), all5s warmup. Modes remain off/default
outside each diagnostic window. No commit/push requested or performed.

### Validity correction and Dec3 restart

All eight traces were collected, but inner AND outer summaries are ok=false:
window3-xr-owned has codec output110.085fps, below the predeclared97%-of120
threshold. Output callbacks fall to32–66fps for seconds26–31, then recover.
At the same time the client logs audio queue overflow/network dropped audio;
XR loop remains120Hz with no matching CPU stall. This is evidence of a shared
stream disturbance, but host/network/decoder cause is not established.

Do not use the unfiltered1787 versus27 repeat totals as a valid four-pair
cadence comparison. Exclude the WHOLE pair3/4, retaining both raw traces for
diagnosis. Remaining pairs1/2,5/6,7/8 provide135 measured seconds per mode:
863/16194=5.329% unbuffered versus20/16194=0.124% paced. Pooled output→XR
median/p99:4.095/8.707ms versus14.420/20.083ms. This is approximately10.3ms
extra median post-decode delay; it is intentional buffering, not measured
CPU processing time or full input-to-photon latency. A native render window
average around0.25ms in both modes and callback→release median0.021ms in
the first valid pair suggest light overhead; total CPU/power was not profiled.

After user's Windows restart, started Meteor and verified managed49989/proxy
50989/discovery49900. Separate standalone host47989 was left alone. Quest
still has90116. No APK rebuild. First Dec3 replacement attempt:
`build/verify/moonlight-reference-20261203/display-paced-replacement-pair`.
Guardian launched6.8s after capture request; system ClearActivity took focus
and Nightfall logged application paused. Capture retrieval/inner preference
cleanup timed out. No valid replacement data; outer fixture/extra preferences
restored. An explicit recovery confirmed display pacing and owned latch OFF,
stream disconnected, FPS72/HDRoff/USBoff, but AI speed was0 rather than original3.
Subsequent AI restore attempt could not reach bridge. **Restore AI3 before
starting the next capture so its saved originals are correct.** Proximity/
Guardian overrides may still need resetting if ending without resuming.

Pending async question asks user to dismiss Guardian/open Nightfall and keep
headset worn/visible for about3 minutes. Do not blind retry or treat opening
the app once as proof it remains focused. Once ready, restore original [72,3]
and verify selected host HTTP49989/HTTPS49984 (public host fields only); then
rerun one45s pair with the same direct/SDR settings to replace excluded pair3/4.
Pool only complete, matched-rate PAIRS, disclose replacement occurred after a
restart, and keep source-failure data in the diagnostic record.

Common comparison CLI now rejects rate-mismatched traces by default. Explicit
--allow-unmatched produces a diagnostic chart labeled as such; corrupt IDs or
overflow can never be overridden. Eight comparison tests pass. Readiness
classification is not applied to paced frames, since newer codec outputs may
be intentionally queued rather than late/missing at the Surface.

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

### Product integration: opt-in Balanced and PCVR desktop pin (Dec3)

Stream tab now has saved Balanced Pacing toggle, default off. On Android it
activates the measured two-output display queue and XR-owned latch only while
native continuous SDR desktop presentation is eligible. AI3D, retained depth
sync, browser primary content, HDR and renderer suspension return to normal
scheduling. Native watchdog failure is latched until eligibility changes;
no retry/thread creation loop each frame. Diagnostics temporarily own these
switches; stop/deactivate paths clear them. There is no claim of validated
AI3D/HDR smoothing. Bezel moved to Screens; Crop moved to Picture.

PCVR grab strip adds a contextual pin icon (active desktop overlay only).
Pin retains live desktop video at its existing world placement after the
wristwatch returns focus to the game. The blocked-workspace branch continues
video/depth/browser presentation without pointer, keyboard or grab processing.
Non-video composition chrome/background is hidden while pinned; game input
focus remains independent. Wristwatch reopens desktop to unpin. State is
session-only, cleared on stop/restore. Room-origin preservation continues;
normal head-follow and grab processing do not run while playing the game.

Middle-mode investigation: replay now accepts --capacity1 or2; both retain
reference semantics by default. Four qualified immediate captures replayed
with16 synthetic display phases and0.2ms Surface readiness lag:
- One output slot: phase-median output-to-selection latency8.0–8.4ms;
  phase-median repeats3.0–4.3%, worst phase16.5–21.5%.
- Two slots: phase-median latency14.8–15.4ms; repeats2.5–2.7%.
The model does NOT reproduce the live two-slot result0.093%, so these are
hypothesis screening numbers, not predicted real headset performance. A one
slot queue may save6–7ms but is strongly phase-sensitive; do not ship it as
an improvement from this model. Next experiment should use actual display
callbacks and either one-slot or a deadline/age-guard policy, behind diagnostics,
with the same long paired validation. No new middle setting exposed yet.
Artifact: build/verify/moonlight-reference-20261203/middle-queue-replay.json.

Regression coverage: menu placement, saved setting roundtrip, pin/unpin focus
and rendering state, icon spacing and visibility, translated tooltip widths/
font coverage, pacing eligibility/watchdog/reconnect/diagnostic ownership.
APK release-signed diagnostic90118 is being packaged for in-place Quest update;
final build/device outcome is recorded separately below. PCVR HUD comfort and
live screen layering still require a game session; unit coverage is not a
substitute for that visual check.

Final product build90118 installed in place successfully; v2 signature verified.
SHA256:98ed77f094783a97c7d62bc2bbdb94e7abf41fd999f6e8a10f421d844e28e516.
All85 GDScript scripts passed (native shutdown check skips without Linux addon),
14 Python comparison/replay tests pass. Extra PCVR layer test verifies video
ownership is retained while unrelated chrome hides, then restores on reopening.
Installed Quest UI verified toggle on/off and persistence path, actual tab ancestry,
and contextual pin unavailable outside PCVR. All3 tab screenshots reviewed:
`build/verify/pacing-toggle-pin-20261203/{stream,picture,screens}.png`.
First screenshot attempt paused midway; repeated with periodic proximity pulses
completed, restored normal wake behavior. Final state: disconnected, Balanced off,
FPS72,AI3,HDRoff,USBoff. Startup log has no script errors or fatal crashes.
Build/test summary: `build/verify/pacing-toggle-pin-20261203/summary.json`.
User PCVR visual/comfort test remains: show desktop from watch, click pin, hide
desktop via watch, verify moving video stays world-fixed while game controls work,
reopen through watch and unpin. Also verify game exit clears the session-only pin.
No commits or pushes in this task.

### Live middle-mode protocol (Dec3, predeclared)

User requested headset measurement. Diagnostic queue capacity override accepts
only1 or2; default/production Balanced stays2. Native capacity readback is saved
and checked throughout each capture. Comparison groups keep one-slot separate.
New optimized release-signed diagnostic90119 includes this override.

Plan: short wiring smoke first, then4 blocks of3x45 measured seconds per mode,
5-second warmup each. Orders ABC,CBA,ABC,CBA, where A=XR-owned immediate release,
B=display callback queue1, C=display callback queue2. Same direct managed host,
physicalDISPLAY1,2560x1440HEVC40Mbps,SDR,120fps/120Hz,AIoff,USBLinkoff.
180 measured seconds each. Source fixture and app settings restored afterwards.
Both queued modes use the same callback/thread/time mapping/latch; capacity is
sole queue policy change. Report repeat identities separately from omitted IDs,
post-decode CPU-to-XR timings, runtime stale counts and render window means.
Reject trace overflow, unknownIDs, watchdog/mode/capacity changes or codec rate
below97%of120. Reject whole3-condition block if any condition fails; preserve
all raw failure evidence. No interpretation of CPU endpoint as input-to-photon.
Two-second proximity heartbeat used equally during all modes (USBADB only).
If Guardian interrupts, stop and request visibility instead of blind retries.

90119 installed in place; v2 signature verified. APK SHA256:
2989fbad760f8c3279565a4e50b7c7f0503e2c26052c8008c117597b6b6bdcda.
Native queue tests,9 comparison tests,6 replay tests and GDScript diagnostic
capacity-change/fallback tests passed. Production queue default remains2.

Short15s-per-mode wiring smoke completed:
`build/verify/moonlight-reference-20261203/middle-paced-smoke/`.
Both root/inner ok=true,cleanup_errors=[]. All120fps matched; counts immediate
191/1799,one-slot33/1799,two-slot1/1799. Runtime stale counts1/0/0.
Do not treat these short, sequential phase samples as an acceptance comparison.
Common summary is in smoke/comparison/summary.json.

Long attempt `.../middle-paced-long/` stopped BEFORE streaming/fixture Prepare:
bridge read timed out at disconnect_if_streaming. runs=[],cleanup_errors=[].
Post-failure desk inspection initially showed asleep/Nightfall foreground;
explicit wake then demonstrated ClearActivity in front and bridge paused.
Battery100%,34C. Do not label this an app crash or a pacing-mode failure.
No long-run measurement collected. Wake overrides reset after diagnosis.
Async user request pending: dismiss system/tracking prompt, open Nightfall,
keep worn/visible~12min and reply ready. Do not blind retry until answered.
Next use fresh output dir middle-paced-long-visible, same180s protocol.

### Long headset middle-mode measurement completed

User dismissed the system prompt and kept Nightfall visible. Full predeclared
ABC/CBA/ABC/CBA run: `build/verify/moonlight-reference-20261203/middle-paced-long-visible/`.
Root AND inner summaries ok=true,12 runs,cleanup_errors=[]. All4 complete
three-condition blocks qualified; no blocks excluded. About180 measured sec per
mode; measured codec rates119.569–120.001Hz, XR120Hz. No unknown identities,
trace overflow, capacity/mode changes or watchdog fallbacks. Automated app,
source fixture and wake override cleanup completed. User told headset may be
removed only after cleanup completed.

Pooled frame identities at XR submission (not physical scanout):
| Policy | Repeats/transitions | Repeat % | Output→XR median | p99 |
| --- | --- | --- | --- | --- |
| XR-owned immediate |706/21593|3.270%|4.582ms|8.707ms|
| Display queue1 |1277/21592|5.914%|8.383ms|14.207ms|
| Balanced queue2 |27/21592|0.125%|15.166ms|21.237ms|

Queue1 saves6.783ms median versus Balanced, but adds3.801ms versus immediate
while repeating more. Its45s-window repeat range4.24–8.37% is unstable; the
15s smoke's1.83% did not generalize. Balanced range0.037–0.185%; immediate
range2.17–6.11%. This is strong reason NOT to ship queue1 as the proposed
small-repeat-cost compromise. It is not proof every source/phase is worse.

Explicit producer discards:0 immediate,1255 queue1,22 queue2. Video changes
with gaps>1.5refresh:698/1260/25; >2.5refresh:6/17/2. These are related identity
metrics, not additive independent packet-loss counts. One waiting output does
not provide enough reserve for the observed arrival jitter; phase sensitivity
is consistent with the earlier replay warning, not fixed by just reducing queue
capacity. Codec interval long gaps are present in all modes; no decoding speed
improvement claimed. Runtime stale counts11/5/8 are a separate compositor metric
and do not track repeated video identities.

Native rendering logged-window median ranges:
immediate0.248–0.266ms,queue1 0.254–0.264ms,Balanced0.245–0.267ms.
No material render CPU change shown; these are window averages, not per-frame
GPU cost or totalCPU/power. No extra image copy/inference stage. All latency
endpoints are decode completion→firstXRsubmission; exclude network,input,scanout.

Common weighted/pooled summary and selection manifest:
`.../middle-paced-long-visible/qualified-comparison/{summary,selection}.json`.
One-slot remains diagnostic only; production Balanced stilldefault2/off until
user enables toggle. A future middle policy needs a deadline/age reserve or
phase-aware design and its own validation; do not promote the one-slot candidate
based on the short smoke. AI3D,HDR,PCVR and reporter hardware remain outside
this SDRQuest3/RTX3090 comparison. No further test run needed for this decision.

### AI/HDR priority: renderer explanation and integration work

Native here means custom C++ OpenXR direct video renderer, normally used on
Quest (including AI/HDR). Godot viewport fallback still exists for PyroWave,
some image filters, raw/input depth views and mixed-source configurations.
Initial AI/HDR exclusion belonged to new pacing/latch policy, not renderer
feature support. User prioritised AI3D and HDR; DepthSync deferred.

90120 first separated display release queue from exclusive latching. Full85
GDScript tests and10 comparison tests passed. Installed release-signed APK SHA:
930a9c2d673e879b1e0d3b80c217d353eeaf0812a78d8bbb71b0890ffd5e7775.
AI SDR30s A/B `.../ai-balanced-sdr-smoke`: inner/root oktrue,cleanup[].
Production activation [true,false,2]; local native capture true, stereo6,
depth revisions266→1066 and1153→1948, inference~20Hz. No inference-model or
warp changes. But notification-paced repeats7% vs9.84% in short phase windows,
far from flat-exclusive's result. These are compatibility smokes, not long
acceptance measurements or Meteor/VDA validation (local maps, Meteorfalse).

HDR monitorDISPLAY1 supportsHDR,was off; reversible wrappers enabled/restored
it. First trial readiness failed before streaming; next AI-HDR trial foundSBS1
(stereo overridesAI) and zero advancing depth, correctly rejected. Test harness
now temporarily clears/restores SBS and verifies actual AI stereo6/10.
Read-only startup state guards now retry up to35s; stream mutations never retried.

`.../hdr-pacing-compatibility-ai-verified/ai-hdr`: genuinePQ transfer1 andAI3.
Normal baseline decoded109.96fps due7s callback-rate dip (seconds17–23:58–105fps),
Balanced119.25fps. Maps advanced2066→2642 and2714→3243,~16Hz,stereo6.
Inner/rootfalse due baseline rate requirement; no matched-rate pacing claim.
All cleanup[],HDRrestoredfalse(original). Capture proved feature coexistence,
not full smoothing. `.../hdr-only-pacing-compatibility/hdr-flat`: innertrue,
119.999/119.995fps, HDRtransfer1,AI0,activation[true,false,2]. Outerfalse due
obsolete SDR-only postcondition; fixed to compare hdr_enabled with args.hdr.
Raw results preserved. Notification path repeated17/1798 vs290/1798 with289
intermediate latched frames overwritten: release pacing alone is insufficient.
User told captures finished/HDRrestored and may remove headset.

Next implementation: fully XR-owned AI/HDR latching; native late snapshot now
includes current guide texture ID and colour transfer with transform/fence.
Preserve intentional guide0 for Meteor (never revive stale local guide).
AI late capture runs the existing model-sized PBO path on its original GLcontext;
full driver-state guard during capture prevents inheriting canvas scissor/blend/
samplers and restores pixel-pack binding. No extra inference or image-copy pass.
Continuous redraw follows actual uploader ownership; no early-new-frame gating
for owned AI. DepthSync/browser primary remain excluded. HDR setter exclusion
removed; actual shader colour path unchanged. Profile changes abort diagnostics.
Production owns same latch for AI/HDR; new feature-paced A/B and actual native
activation assert[true,true,2]. 90121 build was started before final GL-state fix;
DO NOT deploy it. Wait for its build to exit, then build90122 with current sources.
Current installed90120 stilldefaultBalancedoff; no new aligned path headset test
until90122. Existing GDScript suite for aligned sources running/passing so far.
Next: build/install90122, short AI SDR +AI HDR+HDR flat smokes with feature-paced,
verify live depth, realHDR, no late-latch/unresolved-ID failures and cleanup.
Do not claim flat-SDR smoothing parity without valid long AI/HDR runs.

### 90122 installed and aligned AI/HDR feature checks completed

Final APK v2 signature verified, installed in place; SHA256:
59b7180d1cce066a84a4c781fa25528f1527d670a8ff90aeddb4f68dabd99785.
90121 never deployed. Full85 GDScript suite passed, extra actual-uploader-owned
AI continuous-redraw test passed,10 common comparison tests passed. Current
production Balanced uses coherent XR latch for nativeAI/HDR too; depthsync and
browser primary/legacy fallback remain excluded. Guide0 stays0 for Meteor.
Existing inference/shader/tonemapping maths unchanged; late capture restores
fullGL driver state only on existing AI capture frames, including pixel-pack.

User kept headset visible for final checks. Artifacts and reproducible runner:
`build/verify/moonlight-reference-20261203/aligned-ai-hdr-smokes/`.
Three15s-A/B profiles, immediate-owned vs Balanced-owned, physicalDISPLAY1,
120/120,HEVC1440p40Mbps,direct, genuinePQ when requested, local GPU AI when on.
All3 FUNCTIONAL checks passed: productionactivation[true,true,2], live maps,
stereo6, native capture, no context/watchdog/unknownID/overflow failures;
zero intermediate latched images overwritten between XR copies.

- AI SDR: both roots/innertrue,119.93/120.00decodedfps, maps264→745 and835→1308,
  ~20Hz. Repeats387/1799(21.51%)→299/1799(16.62%), CPU output→XR1.91→14.34ms.
  This is NOT flat-SDR smoothing parity. Effective depth backend2 means GPU;
  inference walltime~36–39ms. SharedGPU contention is a hypothesis, not proved.
- HDR flat: functionaltrue, but overallrate acceptance FALSE:120.02fps immediate
  versus97.47fps Balanced. Preserve this failure; no acceptedpacing comparison.
  Repeats12.12→21.85% reflect source-rate disturbance too. Cause unproved.
- AI HDR: roots/innertrue,119.997/119.993fps, maps~17–18Hz,stereo6,transfer1.
  Repeats14.34→1.445%, CPU output→XR2.45→16.84ms. Shortphase samples only,
  no long-run smoothness claim. Inference walltime~61–63ms, effectiveGPU2.

Summary deliberately keeps ok=false for HDR-only rate failure, while separately
records all_functional_checks_passed=true. Allapp/sourcefixture cleanup arrays
empty and physical HDR restored tooriginaloff; user told headset may be removed.
No commits/push. Installed preference remains opt-in/off as restored, not forcedon.

Answer to user should distinguish: Quest usually uses native renderer including
AI/HDR; initial restriction was pacing/latch policy. New code now coexists with
AI/HDR, but performance work remains. Longer AI/HDR pacing tests, identifying
localGPU stalls, and actual Meteor/VDA proxy host inference are next priority.
These direct smokes used localGPU inference, NOT Meteor/VDA; never claim latter
validated. Do not close#66 or claim production AI/HDR smoothing acceptance.
SBS is a separate existing mode that overrides AI; tests temporarily clear and
restore it. User visual check still needed for stereo/depth/HDR image quality.

## December 3: reboot recovery and diagnostic XR release clock (90123)

Restarted installed Meteor and verified bundled host listeners 49989/49984,
RTSP50010, Meteor49900/proxy50989. Initial direct test failed before capture:
the selected saved host was standalone47989, which was offline after reboot.
Selected the existing paired bundled49989 host; preserved both pairings.

90123 adds diagnostic XR-driven queue release: after the XR-owned SurfaceTexture
latch, release one queued decoder output for the next XR poll. Same bounded
queue2, no additional image copy/inference. Choreographer remains production
default; its helper retains the watchdog. Clock choice is recorded and checked
throughout each capture. Runner experiment `xr-phase` compares clock0/clock1
in counterbalanced ABBA order for longer runs. Native queue checks, probe
checks, runner-mode tests and all85 GDScript scripts passed before installation.

Short wiring check artifacts:
`build/verify/moonlight-reference-20261203/xr-clock-ai-smoke-bundled/`.
Root and inner summaries ok=true, both cleanup_errors=[]; physical HDR off
and source/app preferences restored. Direct bundled host, physicalDISPLAY1,
1440pHEVC40Mbps,120/120, local GPU AI backend2 (not Meteor/VDA), stereo6.

- Choreographer:119.957 decodedHz,768/3600 repeated XR video identities
  (21.33%), median codec-output to first XR layer11.898ms,p9924.177ms.
- XR release:119.493 decodedHz,22/3600 repeats(0.611%), median16.675ms,
  p9924.555ms. Depth revisions advanced and inference continued17-18Hz.
- Both zero watchdog fallback/trace overflow and intermediate latched images
  overwritten. XR clock released images all latched within the measurement.

This30s-per-mode smoke is promising, not long-run acceptance or physical
scanout evidence. Added median latency4.777ms; no production clock change.
Requested a longer180s-per-mode counterbalanced AI comparison. HDR and actual
Meteor/VDA depth compatibility still need their own validated measurements.

### Qualified longer AI SDR comparison

`build/verify/moonlight-reference-20261203/xr-clock-ai-long/` completed:
root/inner ok=true, cleanup_errors=[]; ABBAABBA, eight45s windows,
180s per clock, direct bundled49989, physicalDISPLAY1,120/120, localGPUAI.
Common identity/latency aggregate is `comparison/summary.json`.

| Release clock | Eligible XR transitions | Repeats | Repeat rate | Output-to-XR median | p95 | p99 |
|---|---:|---:|---:|---:|---:|---:|
| Choreographer | 21593 | 844 | 3.9087% | 13.714ms | 19.126ms | 20.604ms |
| XR-owned poll | 21593 | 47 | 0.2177% | 18.381ms | 23.248ms | 24.466ms |

All8 traces valid and matched-rate verified. Individual baseline repeats varied
776,60,5,3; XR clock2,8,35,2. Keep every accepted window, including clock1
119.217Hz segment with35repeats. Baseline phase sensitivity is still visible;
clock1 was consistently low across these sampled windows.
AI remained localGPU backend2, active native capture, about19.8-20Hz.
Logged render-window total medians0.309-0.336ms, depthGPU0.551-0.566ms
across both policies: no evident added render-processing cost at this resolution.
These are averaging-window medians, not individual-frame spike percentiles.
CPU output-to-XR median increases4.667ms; no input-to-photon claim.

Keep clock1 diagnostic pending genuine HDR and actual Meteor/VDA proxy checks.
Production Balanced remains Choreographer clock0; default preference stays off.
Plot generation unavailable in host Python (matplotlib missing); JSON aggregate
was successfully written before optional plotting failed. No chart produced.

## Submission preparation: HDR and Meteor/VDA checks

`xr-clock-hdr-smokes/summary.json` reports ok=true, both profile roots/inners
ok=true, no cleanup errors, physical HDR restored. Genuine PQ negotiated.
15s per clock is functional compatibility evidence only:
- AI+HDR:119.991/120.040decodedHz,462/1800 vs0/1800 submitted-image repeats.
  Depth revisions advanced, localGPUAI19.4-19.9Hz. Median output-to-XR
  9.811ms vs21.527ms; phase affects the old policy's timing distribution.
- HDR flat:119.994/120.012decodedHz,258/1800 vs0/1800 repeats, median
  15.955ms vs20.566ms. No recurrence of the previous97Hz acceptance failure
  in these particular windows; its original failed result remains documented.

`xr-clock-meteor-smoke/summary.json`: root/innerok=true, cleanup_errors=[].
Proxy route confirmed50984. Both captures had meteor_in_use=true, advancing
depth revisions, stereo6 and nonnull depth texture. Status reported host depth
120.0-120.1Hz at8.4-8.6ms host inference; these are actual Meteor/VDA maps,
not local fallback. Decoded120.010/119.996Hz, repeats12/1799 vs1/1800.
No temporary pin edits were needed; existing paired bundled host was trusted.

Production policy now chooses XR release for enabled AI or actual negotiated
HDR transfer, and retains Choreographer for flatSDR. Queue capacity stays2,
Balanced remains off by default, depth-sync/browser/non-native exclusions and
watchdog fallback remain. Tests verify HDR request alone does not switch the
clock, actual transfer does, AI enables clock1, returning to flatSDR restores
clock0, no per-frame restart, and watchdog fallback does not thrash.
Building optimized release-signed diagnostic90124 for final automatic-policy
smoke; do not claim installed/verified until that completes.

### Final automatic-policy verification: 90124

Initial packaging failed because C: had188MB free. With user authorization,
removed only generated `meteor/target/debug` and Gradle8.11.1 `transforms`;
no source, installed app, pairing or measurement artifacts removed. C: then
had18GB free. No cache move toG: occurred. Rebuild succeeded, optimized
release-signed diagnostic90124, signaturev2 verified, installed in place.
APK SHA256:b5dc8b95a23c06b7aad256076cf6e6827fb7beec01c2b53f92d6147a121a43fc.

`production-clock-meteor-90124/submission-check.json` collects final checks.
Root/inner summariesok=true, cleanup_errors=[]. Before diagnostic overrides,
normal Balanced toggle activated[true,true,2] and actual clock context[1,3,0]
(XR clock, AI speed3, SDR transfer0). This verifies automatic production choice.
Subsequent15s proxy captures:120.003/119.993decodedHz,2/1800 and0/1800
repeated identities; Meteor depth active and revisions advancing in both.

Post-cleanup bridge state[false,false,-1,false]: Balanced preference restored
off, decoder pacer inactive, no release clock, no XR-owned texture latch.
Meteor remains running. Full85-script GDScript suite passed (desktop native
stream-shutdown check skipped because Linux native addon is unavailable);
5runner-mode and11comparison tests passed; git diff --check clean.
Actual Android stream lifecycle covered by the final live connect/disconnect.

Code now automatically uses XR release for AI/negotiatedHDR when Balanced is
on, preserving flatSDR clock0 and defaultoff. Headset has the diagnostic build,
not a newly published/store-submitted release. No commit/push performed here.
User comfort, stereo/HDR image quality and actual PCVR pin visual behavior
remain subjective checks; do not claim those proved by timing instrumentation.

### User acceptance and commit review

User confirmed the PCVR pinned-screen feature works well in actual use.
The remaining subjective pin acceptance item above is therefore resolved.
Reviewed all pending source, tests, patches and investigation notes together.
Runtime staging now includes the failed-startup cleanup patch alongside the
single-monitor HDR patch, so both bundled host changes can be reproduced.
Updated DisplayPacer's stale diagnostic-only comment; playback code unchanged.
Generated binaries, SDKs/caches, recordings and private configuration remain
ignored and are not included in the commit.

Final commit checks:50Python analysis/replay/runner tests passed; all3 standalone
C++ queue/trace/presentation tests passed;9changed Windows PowerShell scripts
parsed successfully without executing mutations. Sensitive-data/artifact scan
covered106pending files, with no private-key/token patterns or files over1MB.
Updated stale API comments to reflect production AI/HDR support; playback
behavior is identical to verified90124. No further full build needed for these
comment, documentation and patch-packaging corrections.
