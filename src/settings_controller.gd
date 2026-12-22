class_name SettingsController
extends RefCounted
const PCVRTiming = preload("res://src/pcvr_timing_policy.gd")
var pcvr_timing := PCVRTiming.new()
var _pcvr_wait_for_desktop := false
var _pcvr_previous_render_cap := 0

var main: Node3D
var _monitor_selection_override: Variant = null
var _restart_pending: bool = false
var _restart_seq: int = 0
var _restart_worker_active := false
var _restart_latest := {}
var _monitor_apply_seq := 0
var _virtual_apply_active := false
var _virtual_apply_latest := {}
var _monitor_relaunch_required := false
var _monitor_restart_info := {}
var _last_applied_virtual_count: int = 0
var _ai_3d_commit_seq: int = 0
var _last_effective_backend: int = -1
var _last_backend_status: String = ""
var _auto_depth_fallback: bool = false
var _stereo_sdr_shader: Shader = null
var _stereo_picture_shader: Shader = null
var _refresh_request_seq: int = 0
var _steamvr_refresh_pref_checked := false

var sbs_labels: Array = ["Off", "Stretch", "Crop"]
# MiDaS-GPU (stereo_mode 5) is REMOVED, not disabled - its underlying
# fp16 model/weights, gradle deps, and Java code are gone
# (DepthEstimator.java, build.sh). The real bug (wrong quantization
# parameters on the w8a8 model, see git history 2026-08-18) is fixed now,
# so GPU isn't needed as a working comparison point anymore. Don't restore
# a mapping for stereo_mode 5 without re-adding that code.
# The original "MiDaS" mode (a single-sample parallax shift, stereo_mode 3)
# is REMOVED too (2026-08-18) - stereo_mode 3/4's shader branch in
# yuv_display.gdshader is dead code left in place (harmless, costs nothing
# unless selected) rather than deleted - see stereo_mode 4/5's own history
# for the same pattern.
#
# Collapsed (2026-08-24) from four independent controls (model/backend/
# quality/debug) down to two, per user request - "AI 3D" and "AI Model" felt
# like they should each be a single toggle, not four:
#   ai_3d_speed_labels  - is AI-3D on at all, and at which performance tier.
#                         Off/Auto/Fast/Standard - absorbs both the
#                         old on/off state (previously ai_3d_model==0) and
#                         the old ai_3d_quality_labels tier picker. Fast/
#                         Standard directly select depth_estimator.gd's
#                         warp_tier 1/0 (see MiDaS-Fast's own history in
#                         main.gd for what it trades off - Fastest/tier 2
#                         was removed 2026-08-25, on-device benchmarking
#                         showed it near-identical to Fast at every tested
#                         resolution). Auto instead picks BOTH a tier and a
#                         model from the current resolution/passthrough
#                         state, via a literal lookup table (AUTO_TABLE
#                         below) built from an on-device GPU-inference
#                         benchmark matrix, not a formula - see
#                         resolve_quality_tier()/get_auto_selection() below.
#   ai_3d_models        - WHICH model, dictionaries of {label, java_index,
#                         gpu}. Re-split back into two independent
#                         controls (2026-08-28, AI 3D tab) - Model here and
#                         Type (main.settings.host.ai_3d_backend_pref, GPU/CPU) are now
#                         orthogonal, matching Mode/Debug's own independence
#                         above; gpu records which Type exposes each entry.
#                         Linux has CPU and Vulkan entries for MiDaS and
#                         DA-V2-252, while platform flags hide unavailable
#                         variants. YOLO26-N/
#                         MiDaS/Depth Anything V2 all share the exact same
#                         downstream warp/postProcess pipeline
#                         (DepthEstimator.java's postProcess() works on a
#                         plain float[] regardless of source model, and the
#                         warp shaders read textureSize(depth_texture, 0)
#                         dynamically), so the speed-tier selection above is
#                         completely orthogonal to which model is active -
#                         only apply_stereo()'s final set_depth_model() call
#                         and depth_estimator.gd's sync_model_size() (256 vs
#                         YOLO's 768) need to know which one is picked here.
#   ai_3d_debug_labels  - debug depth-data VIEWS
#                         (DMap/-Raw/-Input/-Warp), overlaid
#                         on whichever tier is active rather than a mode of
#                         its own - see get_stereo_mode() and
#                         _schedule_ai_3d_commit(). Left untouched by this
#                         collapse (still its own hidden/disabled button).
# History prior to the collapse (model roster, retired entries, etc.) lives
# in git blame for this file rather than repeated here - see commits through
# 2026-08-20 for the YOLO26-S/MiDaS-GPU/YOLO26-N-resolution/7-way-lineup
# history that produced the roster below.
var ai_3d_speed_labels: Array = ["Off", "Auto", "Fast", "Standard"]
# Persisted values: 0 protects stream/render cadence (the product default),
# while 1 gives the inference delegate the driver's normal-priority context.
# "AI 3D" describes that user-visible tradeoff more clearly than "Default".
var ai_3d_gpu_priority_labels: Array = ["Stream", "Adaptive", "AI 3D"]
const AI3D_GPU_PRIORITY_STREAM := 0
const AI3D_GPU_PRIORITY_ADAPTIVE := 1
const AI3D_GPU_PRIORITY_AI_3D := 2
var _ai3d_pacer := Ai3dAdaptivePacer.new()
var ai_3d_gpu_api_labels: Array = ["OpenCL", "OpenGL"] # GPU delegate choice only; "CPU" (get_ai_3d_gpu_api_label()) is a third state layered on top, not index 2 here - it's not a GPU delegate backend at all.
const MODEL_ZIPDEPTH_384 := 2
const ANDROID_MODEL_AUTO := 9
# Stable persisted/UI slots repurposed for the final Android quality tiers.
# The historical entries remain in ai_3d_models below so old saves and Linux
# indices do not shift; Android cycles only Auto and the manual EdgePad slots.
const ANDROID_MODEL_STANDARD := 18
# Slot 19 uses the square EdgePad-256 model for Quest 2 and GPU fallback.
const ANDROID_MODEL_LEGACY_EDGEPAD_256 := 19
const ANDROID_MODEL_EDGEPAD_320 := 21
const ANDROID_MODEL_EDGEPAD_256_CPU := 22
const ANDROID_MODEL_EDGEPAD_384_CPU := 23
const ANDROID_MODEL_LEGACY_EDGEPAD_384 := 24
const ANDROID_DEPTH_PROCESS_FULL := 5
# Native renderer-only production mode: retain Full's occlusion/Newton warp,
# but resize the reconstructed Standard depth with one linear texture sample
# instead of running the 5x5 joint-bilateral pass.
const ANDROID_DEPTH_PROCESS_FULL_LINEAR := 6
# Native renderer-only experiment: four bilinear depth taps receive
# scale-matched colour weights only where those taps already contain a depth
# boundary. Flat-depth text and texture therefore remain ordinary linear.
const ANDROID_DEPTH_PROCESS_FULL_GUIDED_LINEAR := 7
# Back to its original 5-entry shape (2026-08-28, AI 3D tab - briefly
# deduplicated to 3 entries with an independent Type control, corrected
# after clarifying the actual request: Type doesn't just gate Model, it
# FILTERS which entries Model cycles through. Linux deliberately exposes a
# compact production-oriented roster: Vulkan
# shows only ZipDepth-384, while CPU keeps MiDaS-256 and DA-V2-252 as
# compatibility/tinkering choices. Historical slots remain in this array so
# persisted indices and Android mappings never shift; `linux = false` merely
# removes them from Linux's Model cycle.
# cycle_ai_3d_model() below only cycles entries whose .gpu matches
# main.settings.host.ai_3d_backend_pref;
# cycle_ai_3d_type() snaps main.settings.host.ai_3d_model to the new Type's first entry
# whenever the current selection doesn't match. Same order/indices as the
# original list for MiDaS-256-GPU (0) and MiDaS-192-GPU (1), so AUTO_TABLE/
# QUEST2_AUTO_TABLE's stored model_idx values need no changes. ZipDepth
# entries (below) are additive on top of this same 5-entry shape.
var ai_3d_models: Array = [
	{"label": "MiDaS-256-GPU", "java_index": 3, "gpu": true, "linux": false},
	{"label": "MiDaS-192-GPU", "java_index": 10, "gpu": true, "linux": false},
	{"label": "ZipDepth-384-GPU", "java_index": 14, "gpu": true},
	{"label": "MiDaS-192", "java_index": 10, "gpu": false, "linux": false},
	{"label": "MiDaS-256", "java_index": 3, "gpu": false},
	{"label": "DA-V2-252", "java_index": 1, "gpu": false},
	{"label": "ZipDepth-512x288-GPU (Experimental)", "java_index": 15, "gpu": true, "linux": false},
	{"label": "ZipDepth-672x384-GPU (Experimental)", "java_index": 16, "gpu": true, "linux": false},
	# Keep this appended so existing persisted indices for the experimental
	# widescreen GPU models do not change. Type=CPU includes it in the model
	# cycle; it shares Java index 14 with the GPU entry above, while Type selects
	# the full-head W8A32/XNNPACK interpreter instead of the GPU delegate.
	{"label": "ZipDepth-384", "java_index": 14, "gpu": false, "linux": false},
	# Android-only entries appended to preserve existing saved model indices.
	{"label": "Auto", "java_index": 14, "gpu": true, "android": true, "linux": false},
	{"label": "Fastest", "java_index": 18, "gpu": true, "android": true, "linux": false},
	# Linux Vulkan variant; appended so every existing persisted index remains stable.
	{"label": "DA-V2-252-GPU", "java_index": 1, "gpu": true, "android": false, "linux": false},
	# Temporary exact-graph optimization comparison. Appended so every
	# existing persisted model index remains stable.
	{"label": "ZipDepth-384-Standard-v2-GPU", "java_index": 19, "gpu": true, "android": true, "linux": false},
	{"label": "ZipDepth-384-Hybrid-v2-GPU", "java_index": 20, "gpu": true, "android": true, "linux": false},
	{"label": "ZipDepth-384-Standard-v3-GPU", "java_index": 21, "gpu": true, "android": true, "linux": false},
	{"label": "Fast", "java_index": 22, "gpu": true, "android": true, "linux": false},
	{"label": "ZipDepth-384-Standard-Packed-GPU", "java_index": 23, "gpu": true, "android": true, "linux": false},
	{"label": "ZipDepth-384-Standard-Optimized-GPU", "java_index": 24, "gpu": true, "android": true, "linux": false},
	# Linux: only when Meteor's ncnn export is in depth_models/ (linux_file).
	{"label": "EdgePad-512", "java_index": 25, "gpu": true, "android": true, "linux_file": "edgepad-512x288-vulkan"},
	{"label": "EdgePad-256", "java_index": 26, "gpu": true, "android": true, "linux_file": "edgepad-256-vulkan"},
	{"label": "Direct-128", "java_index": 27, "gpu": true, "android": true, "linux": false},
	# Retired slot: retain persisted indices; never selectable or bundled.
	{"label": "EdgePad-320 (retired)", "java_index": 28, "gpu": true, "android": false, "linux": false},
	# CPU twins (XNNPACK, no GPU delegate) - selected via the "Backend"
	# control's CPU option, not the locked Model list. _android_cpu_model_index()
	# picks between them to match whatever Model is actually selected.
	{"label": "EdgePad-256-CPU", "java_index": 29, "gpu": false, "android": true, "linux": false},
	{"label": "EdgePad-384-CPU", "java_index": 14, "gpu": false, "android": true, "linux": false},
	# Exact square v0.7.11 export. It uses a fresh Java index because index 25
	# now belongs to the current widescreen EdgePad-512 model.
	{"label": "EdgePad-384 (Reference)", "java_index": 30, "gpu": true, "android": true, "linux": false},
	# Linux: ncnn Vulkan slot 18 (zipdepth-base-256-vulkan), ~11 ms vs ~18 ms for ZipDepth-384 on a Steam Frame.
	{"label": "ZipDepth-256-GPU", "java_index": 18, "gpu": true, "android": false},
]
var ai_3d_debug_labels: Array = ["Off", "DMap-Final", "DMap-Raw", "DMap-Input", "DMap-Warp"]
var ai_3d_process_debug_labels: Array = ["Off", "Raw", "Spatial", "Guided", "Occlusion", "Full"]
const AI3D_BACKEND_CPU := 1
const AI3D_BACKEND_GPU := 2
const AI3D_HZ_CAP_VALUES: Array = [12, 15, 20, 30, 40, 60]
const AI3D_SEPARATION_VALUES: Array = [50, 75, 100]
const AI3D_CONVERGENCE_VALUES: Array = [30, 40, 50, 60, 70]
const AI3D_CURSOR_POSITION_LABELS: Array = ["Left", "Default", "Right"]
# stereo_screen.gdshader's own live-path separation constant (mesh-
# projection rendering, not the composition path yuv_display.gdshader
# covers) - independently tuned to a different magnitude than
# depth_estimator.gd's _pass_parallax (0.006), matching that file's own
# comment about the two paths never having been unified. Scaled by
# main.settings.host.ai_3d_separation_pct the same way, just against its own base.
const STEREO_SCREEN_BASE_PARALLAX := 0.042

# Picture tab (2026-08-31). Brightness is additive (-20%..20%, mapped to
# -0.2..0.2 in apply_filter()); Contrast/Gamma are multiplier/exponent-style
# like AI3D_SEPARATION_VALUES above (50%..150% around a neutral 100%).
const PICTURE_BRIGHTNESS_VALUES: Array = [-20, -10, 0, 10, 20]
const PICTURE_CONTRAST_VALUES: Array = [50, 75, 100, 125, 150]
const PICTURE_GAMMA_VALUES: Array = [50, 75, 100, 125, 150]

# HorizonOS v2.7 accepts arbitrary integer display rates through 207 Hz on
# Quest 3 using the standard API. Rates above that require developer-only
# global display scaling, so they are deliberately not exposed here.
# Keep the stream choices device-independent. apply_display_refresh_rate()
# requests the unlisted standard extended rates only on known Quest 3
# hardware, then verifies them and falls back to the runtime's reported list.
const STREAM_FPS_RATES: Array = [30, 60, 72, 90, 120, 144, 165, 200, 207]
const QUEST3_REFRESH_REQUEST_MAX := 207.0
# The Quest runtime recreates display surfaces asynchronously after accepting
# a refresh-rate request. Do not allocate/resize any stream GLES resources
# until that transition has completed. A fixed post-request settling window is
# intentional: get_display_refresh_rate() can report the new value before the
# Android surface transition itself has finished.
const REFRESH_SURFACE_SETTLE_SEC := 0.35

# Auto-mode resolution classification (2026-08-25) - aspect first (ultrawide
# vs 16:9; 2560x1080's aspect is 2.37 and 3440x1440's is 2.39, both cleanly
# separated from 16:9's 1.778 by a 2.0 threshold), then bucket by pixel
# count within that aspect class at the midpoint between each pair of named
# reference resolutions - anything below the lowest or above the highest
# named bucket clamps to the nearest end rather than extrapolating. See
# _classify_auto_resolution()/get_auto_selection() below.
const AUTO_ASPECT_ULTRAWIDE_THRESHOLD := 2.0
const AUTO_CLASS_16_9 := [
	{"name": "720p", "px": 1280 * 720},
	{"name": "HD", "px": 1920 * 1080},
	{"name": "2K", "px": 2560 * 1440},
	{"name": "4K", "px": 3840 * 2160},
]
const AUTO_CLASS_ULTRAWIDE := [
	{"name": "21:9 HD", "px": 2560 * 1080},
	{"name": "21:9 2K", "px": 3440 * 1440},
]

# The Auto-mode target table (2026-08-25, on-device GPU-inference benchmark
# matrix - MiDaS-192-GPU/MiDaS-256-GPU x Fast/Fastest/Standard x six
# resolution classes x passthrough on/off, Quest 3/3s). A literal lookup,
# NOT a formula - which model wins (192 vs 256) does not follow a
# monotonic rule against resolution or passthrough alone (2K-on picks 192
# but 2K-off picks 256; 21:9-2K-on picks 256 but -off picks 192) - these
# are direct empirical judgment calls per combo. tier: 0=Standard/1=Fast
# (matches depth_estimator.gd's warp_tier - Fastest/2 was removed the same
# day). model_idx: index into ai_3d_models above (0=MiDaS-256, 1=MiDaS-192
# - Auto never picks DA-V2, and always resolves to GPU - see
# get_depth_backend_index()). cap_px: 0 = no
# cap, else the sqrt-pixel-budget resolution cap compute_requested_resolution()
# applies (replaces the old flat MIDAS_FAST_MAX_PIXELS/MIDAS_FASTEST_MAX_PIXELS
# constants, which this table's per-combo caps supersede - see main.gd).
# Keyed by class name, then main.settings.passthrough_enabled (bool).
const AUTO_TABLE := {
	"720p":    {false: {"tier": 0, "model_idx": 0, "cap_px": 0}, true: {"tier": 0, "model_idx": 0, "cap_px": 0}},
	"HD":      {false: {"tier": 0, "model_idx": 0, "cap_px": 0}, true: {"tier": 1, "model_idx": 0, "cap_px": 0}},
	"21:9 HD": {false: {"tier": 1, "model_idx": 0, "cap_px": 0}, true: {"tier": 1, "model_idx": 0, "cap_px": 0}},
	"2K":      {false: {"tier": 1, "model_idx": 0, "cap_px": 0}, true: {"tier": 1, "model_idx": 1, "cap_px": 0}},
	"21:9 2K": {false: {"tier": 1, "model_idx": 1, "cap_px": 0}, true: {"tier": 1, "model_idx": 0, "cap_px": 2560 * 1080}},
	"4K":      {false: {"tier": 1, "model_idx": 0, "cap_px": 2560 * 1440}, true: {"tier": 1, "model_idx": 1, "cap_px": 2560 * 1440}},
}

# Quest 2 Auto table (2026-08-27) - NOT benchmarked on real Quest 2 hardware
# (none available) - extrapolated from Meta's own published XR2 Gen 1 vs
# Gen 2 GPU figures (roughly 2-2.5x slower on Quest 2, worse under sustained
# thermal load) applied to the real Quest 3 benchmark data above. main.gd's
# QUEST2_MAX_RESOLUTION already hard-caps the stream to 1080p before this
# table is even consulted (Quest 2's own display is lower-res than Quest 3's
# anyway, and dividing AUTO_TABLE's 4K/cap_px=2560x1440 entry by ~2.2x lands
# almost exactly on 1080p's pixel count) - so only 720p/HD rows exist here,
# always the cheapest surviving tier+model (Fast, MiDaS-192-GPU), with an
# extra pixel-budget cap on HD+passthrough since passthrough adds real GPU
# cost this hardware has much less headroom for. Treat as a starting point
# to be corrected once real on-device Quest 2 feedback comes in, not a
# measured result like the table above.
const QUEST2_AUTO_TABLE := {
	"720p": {false: {"tier": 1, "model_idx": 1, "cap_px": 0}, true: {"tier": 1, "model_idx": 1, "cap_px": 0}},
	"HD":   {false: {"tier": 1, "model_idx": 1, "cap_px": 0}, true: {"tier": 1, "model_idx": 1, "cap_px": 1280 * 720}},
}
var idle_labels: Array = ["Off", "5m", "15m", "30m", "60m"]
var idle_values: Array = [0, 5, 15, 30, 60]

func _init(owner: Node3D):
	main = owner

func get_stereo_mode() -> int:
	if main.settings.host.sbs_mode > 0:
		return main.settings.host.sbs_mode
	if main.settings.host.ai_3d_speed == 0:
		return 0
	if main.settings.host.ai_3d_depth_view:
		return 7 # User-facing Final depth-map view.
	if main.settings.host.ai_3d_debug == 1:
		return 7 # DMap-Final: exact production upsampled depth
	elif main.settings.host.ai_3d_debug == 2:
		return 8 # MiDaS-DMap-Raw
	elif main.settings.host.ai_3d_debug == 3:
		return 9 # MiDaS-DMap-Input
	elif main.settings.host.ai_3d_debug == 4:
		return 12 # DMap-Warp: final occlusion/displacement field
	match resolve_quality_tier():
		1: return 10 # MiDaS-Fast
		_: return 6 # MiDaS-Std

# 0=Standard, 1=Fast - matches depth_estimator.gd's warp_tier numbering
# exactly, so apply_stereo() can pass this straight through. Fastest/2 was
# removed 2026-08-25 (was ai_3d_speed==3) - near-identical to Fast at every
# resolution benchmarked, not worth the extra tier. ai_3d_speed_labels =
# ["Off", "Auto", "Fast", "Standard"] - Off never reaches here
# (get_stereo_mode() short-circuits on it above).
func resolve_quality_tier() -> int:
	match main.settings.host.ai_3d_speed:
		2: return 1 # Fast
		3: return 0 # Standard
		_: return get_auto_selection().tier

# Reads the pre-AI3D-cap BASE resolution (compute_requested_resolution(false),
# NOT the live/possibly-already-capped value - reading the capped value
# would be circular, since Auto's own tier choice is what determines the
# cap in the first place), classifies it (aspect + pixel-count bucket, see
# AUTO_CLASS_16_9/AUTO_CLASS_ULTRAWIDE above), and looks up the matching
# AUTO_TABLE row. Public (unlike the old _auto_quality_tier()) - main.gd's
# compute_requested_resolution() and ui_controller.gd's AI-Model-button
# labeling both need this same combo, not just resolve_quality_tier() here.
# Deliberately NOT cached - get_stereo_mode() (which calls this via
# resolve_quality_tier()) already gets called every frame from several
# places with no caching today, and this is exactly as cheap as the
# function it replaces (one Vector2i compute + a handful of comparisons,
# no allocations) - a cache/invalidation path would be new complexity for
# no measured benefit.
func _classify_auto_resolution(w: int, h: int) -> String:
	if h <= 0:
		return "720p"
	var aspect := float(w) / float(h)
	var refs: Array = AUTO_CLASS_ULTRAWIDE if aspect >= AUTO_ASPECT_ULTRAWIDE_THRESHOLD else AUTO_CLASS_16_9
	var pixels := w * h
	for i in range(refs.size() - 1):
		var midpoint: float = (refs[i].px + refs[i + 1].px) / 2.0
		if pixels <= midpoint:
			return refs[i].name
	return refs[refs.size() - 1].name

func get_auto_selection() -> Dictionary:
	var res: Vector2i = main.compute_requested_resolution(false)
	var cls := _classify_auto_resolution(res.x, res.y)
	if main.device_is_quest2:
		# QUEST2_AUTO_TABLE only has 720p/HD rows (see its own comment) -
		# QUEST2_MAX_RESOLUTION means classification should never actually
		# produce anything above HD on Quest 2, but clamp defensively rather
		# than throw if it somehow does.
		var quest2_cls = cls if QUEST2_AUTO_TABLE.has(cls) else "HD"
		return QUEST2_AUTO_TABLE[quest2_cls][main.settings.passthrough_enabled]
	return AUTO_TABLE[cls][main.settings.passthrough_enabled]

func cycle_frame_pacing() -> void:
	main.settings.frame_pacing = (main.settings.frame_pacing + 1) % AppSettings.PACING_LABELS.size()
	_save_setting(main._ui_pacing_btn, AppSettings.PACING_LABELS[main.settings.frame_pacing])

func _save_setting(btn: Button, label: String):
	if btn:
		main.ui_controller.update_option_btn(btn, label)
	main.state_manager.save_state()

func cycle_sbs_mode():
	set_sbs_mode((main.settings.host.sbs_mode + 1) % sbs_labels.size())

func toggle_sbs_mode():
	set_sbs_mode(0 if main.settings.host.sbs_mode > 0 else main.settings.host.sbs_last_mode)
	if main.get("composition_toast") != null:
		main.composition_toast.show("SBS: %s" % sbs_labels[main.settings.host.sbs_mode], main.xr_camera, 2.5)

func set_sbs_mode(requested_mode: int):
	var previous_mode: int = main.settings.host.sbs_mode
	main.settings.host.sbs_mode = clampi(requested_mode, 0, sbs_labels.size() - 1)
	if main.settings.host.sbs_mode > 0:
		main.settings.host.sbs_last_mode = main.settings.host.sbs_mode
	elif previous_mode > 0:
		main.settings.host.sbs_last_mode = previous_mode
	_save_setting(main._ui_sbs_btn, sbs_labels[main.settings.host.sbs_mode])
	main.ui_controller.update_3d_btn_state()
	apply_stereo()
	if main.screen_shortcuts:
		main.screen_shortcuts.refresh_visuals(main.primary_screen)
	main._log("[SBS] Mode changed: %s -> %s" % [
		sbs_labels[previous_mode], sbs_labels[main.settings.host.sbs_mode]])
	if main.settings.host.sbs_mode > 0 and main.screens.size() > 1:
		main._ui_status_label.text = "SBS applies to primary screen only"

# AI-3D depth estimation is native (no JNI/JVM) on Linux as of 2026-08-20
# (see depth_bridge.cpp's NIGHTFALL_PLATFORM_LINUX branch / MidasDepthEngine) -
# Linux uses the same selectable native TFLite models as Android. A shared
# check here avoids repeating "Android or Linux" three times below.
func _ai_3d_supported() -> bool:
	return OS.get_name() == "Android" or OS.get_name() == "Linux"

# Main-page On/Off toggle (2026-08-28) - replaces the old direct
# Off/Auto/Fast/Standard cycle on this button. Flips main.settings.host.ai_3d_speed
# between 0 and whichever mode was last active (main.settings.host.ai_3d_last_mode,
# kept current by cycle_ai_3d_mode() below) instead of always landing on
# Auto - tier selection itself now lives on the AI 3D tab.
func toggle_ai_3d_enabled():
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0:
		return
	if main.settings.host.ai_3d_speed == 0:
		main.settings.host.ai_3d_speed = main.settings.host.ai_3d_last_mode
	else:
		main.settings.host.ai_3d_last_mode = main.settings.host.ai_3d_speed
		main.settings.host.ai_3d_speed = 0
	_save_setting(main._ui_3d_speed_btn, "On" if main.settings.host.ai_3d_speed != 0 else "Off")
	main.ui_controller.update_option_btn(main._ui_3d_enable_btn, "On" if main.settings.host.ai_3d_speed != 0 else "Off")
	main.ui_controller.update_3d_btn_state()
	if main.settings.host.ai_3d_speed != 0 and main.screens.size() > 1:
		main._ui_status_label.text = "AI 3D applies to the primary screen only"
	_schedule_ai_3d_commit()

# AI 3D tab's "3D Mode" control (2026-08-28) - cycles Auto/Fast/Standard
# (1-3) only; Off lives on the main page's toggle instead
# (toggle_ai_3d_enabled() above). Greyed out via update_3d_btn_state()
# whenever ai_3d_speed==0, but guarded here too since a disabled Button
# still technically has this connected.
func cycle_ai_3d_mode():
	set_ai_3d_mode((main.settings.host.ai_3d_speed % 3) + 1)

func set_ai_3d_mode(value: int):
	if value < 1 or value > 3 or value == main.settings.host.ai_3d_speed: return
	if not _ai_3d_supported() or ai3d_options_locked():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0:
		return
	# Only the label updates immediately - actually applying the mode
	# (apply_stereo(), which reconfigures depth_estimator and can trigger a
	# resolution-cap stream restart) is debounced below, same UX as
	# cycle_resolution()/_schedule_stream_restart(): click through to find
	# the setting you want, and it only commits once you stop, instead of
	# reconfiguring/restarting on every single click along the way.
	main.settings.host.ai_3d_speed = value
	main.settings.host.ai_3d_last_mode = main.settings.host.ai_3d_speed
	# Type can now change while Auto is active (2026-08-30, cycle_ai_3d_type())
	# without touching Model (frozen/table-driven under Auto) - re-sync Model
	# to Type here on the way OUT of Auto, in case they drifted apart while
	# Auto was active.
	normalize_ai_3d_model_for_type()
	_save_setting(main._ui_3d_mode_btn, ai_3d_speed_labels[main.settings.host.ai_3d_speed])
	main.ui_controller.update_3d_btn_state()
	_schedule_ai_3d_commit()

# Returns the indices into ai_3d_models whose .gpu matches want_gpu -
# shared by cycle_ai_3d_model() (cycles within the current Type's subset)
# and cycle_ai_3d_type() (snaps Model to the new Type's subset).
func _ai_3d_model_indices_for_type(want_gpu: bool) -> Array:
	var result: Array = []
	for i in range(ai_3d_models.size()):
		if OS.get_name() == "Linux" and not linux_model_available(ai_3d_models[i]):
			continue
		if ai_3d_models[i].gpu == want_gpu:
			result.append(i)
	return result

## Whether a model can run in this Linux build: not Android-only, and its model
## file is installed when it names one (depth_models/ beside the executable).
static func linux_model_available(model: Dictionary, models_dir: String = "") -> bool:
	if not model.get("linux", true):
		return false
	var file := str(model.get("linux_file", ""))
	if file.is_empty():
		return true
	if models_dir.is_empty():
		models_dir = OS.get_executable_path().get_base_dir().path_join("depth_models")
	return FileAccess.file_exists(models_dir.path_join(file + ".param")) and FileAccess.file_exists(models_dir.path_join(file + ".bin"))

# AI 3D tab's "Type" control (2026-08-28) - filters which ai_3d_models
# entries Model can cycle through (GPU: MiDaS-256-GPU/MiDaS-192-GPU; CPU:
# MiDaS-192/MiDaS-256/DA-V2-252), not just a passive preference. Snaps
# main.settings.host.ai_3d_model to the new Type's first matching entry whenever the
# current selection doesn't belong to it (e.g. switching CPU->GPU while
# DA-V2-252 was selected).
func cycle_ai_3d_type():
	set_ai_3d_type(AI3D_BACKEND_CPU if main.settings.host.ai_3d_backend_pref == AI3D_BACKEND_GPU else AI3D_BACKEND_GPU)

func set_ai_3d_type(value: int):
	if value not in [AI3D_BACKEND_CPU, AI3D_BACKEND_GPU] or value == main.settings.host.ai_3d_backend_pref: return
	if not _ai_3d_supported() or ai3d_options_locked():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0:
		return
	main.settings.host.ai_3d_backend_pref = value
	# Under Auto (2026-08-30), Model stays table-driven (AUTO_TABLE/
	# get_auto_selection()) - main.settings.host.ai_3d_model itself is frozen/irrelevant,
	# so there's nothing to snap here; only Fast/Standard need Model kept in
	# sync with the new Type.
	if main.settings.host.ai_3d_speed != 1:
		var candidates = _ai_3d_model_indices_for_type(main.settings.host.ai_3d_backend_pref == AI3D_BACKEND_GPU)
		if not candidates.is_empty() and not candidates.has(main.settings.host.ai_3d_model):
			main.settings.host.ai_3d_model = candidates[0]
	main.state_manager.save_state()
	main.ui_controller.update_stereo_shader() # refreshes both Type's and Model's labels
	_schedule_ai_3d_commit()

# AI 3D tab's "Hz Cap" control (2026-08-28).
## Screen Res cycles Full -> Auto 1 ... Auto 6 -> Full (Auto N = strength N).
func cycle_eye_resolution():
	var steps: int = EyeResolution.STRENGTH_SHARPNESS.size()
	if not main.settings.eye_resolution_auto:
		main.settings.eye_resolution_auto = true
		main.settings.eye_resolution_strength = 1
	elif main.settings.eye_resolution_strength >= steps:
		main.settings.eye_resolution_auto = false
	else:
		main.settings.eye_resolution_strength += 1
	_save_setting(main._ui_eye_res_btn, get_eye_resolution_label())

func get_eye_resolution_label() -> String:
	if not main.settings.eye_resolution_auto:
		return "Full"
	return "%s %d" % [Localization.t("Auto"), main.settings.eye_resolution_strength]

func cycle_ai_3d_hz_cap():
	var idx = AI3D_HZ_CAP_VALUES.find(main.settings.host.ai_3d_hz_cap)
	set_ai_3d_hz_cap(AI3D_HZ_CAP_VALUES[(maxi(idx, 0) + 1) % AI3D_HZ_CAP_VALUES.size()])

func set_ai_3d_hz_cap(value: int):
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0 or main.settings.host.ai_3d_speed == 1:
		return
	if not AI3D_HZ_CAP_VALUES.has(value) or value == main.settings.host.ai_3d_hz_cap: return
	main.settings.host.ai_3d_hz_cap = value
	_save_setting(main._ui_3d_hz_cap_btn, "%dhz" % main.settings.host.ai_3d_hz_cap)
	_schedule_ai_3d_commit()

# AI 3D tab's "Stereo Separation" control (2026-08-28) - a percentage
# multiplier on top of the warp shaders' own tuned base values (see
# STEREO_SCREEN_BASE_PARALLAX/depth_estimator.gd's _pass_parallax), not a
# replacement absolute value. Left live under Auto (unlike Type/Model/Hz
# Cap) - it's a general 3D-strength tune, not something the Auto table
# decides.
func cycle_ai_3d_separation():
	var idx = AI3D_SEPARATION_VALUES.find(main.settings.host.ai_3d_separation_pct)
	set_ai_3d_separation(AI3D_SEPARATION_VALUES[(maxi(idx, 0) + 1) % AI3D_SEPARATION_VALUES.size()])

func set_ai_3d_separation(value: int):
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0:
		return
	if value < 50 or value > 100 or value == main.settings.host.ai_3d_separation_pct: return
	main.settings.host.ai_3d_separation_pct = value
	_save_setting(main._ui_3d_separation_btn, get_ai_3d_separation_label())
	_schedule_ai_3d_commit()

func get_ai_3d_separation_label() -> String:
	var value: int = main.settings.host.ai_3d_separation_pct
	return "%d%%%s" % [value, " (Default)" if value == 75 else ""]

# AI 3D tab's "Convergence" control (2026-08-28) - maps directly to the
# warp shaders' already-declared "convergence" uniform (0.30-0.70), which
# was never actually driven from GDScript before this - see
# _push_ai3d_effect_uniforms(). Left live under Auto, same reasoning as
# Separation above.
func cycle_ai_3d_convergence():
	var idx = AI3D_CONVERGENCE_VALUES.find(main.settings.host.ai_3d_convergence_pct)
	set_ai_3d_convergence(AI3D_CONVERGENCE_VALUES[(maxi(idx, 0) + 1) % AI3D_CONVERGENCE_VALUES.size()])

func set_ai_3d_convergence(value: int):
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0:
		return
	if value < 30 or value > 70 or value == main.settings.host.ai_3d_convergence_pct: return
	main.settings.host.ai_3d_convergence_pct = value
	_save_setting(main._ui_3d_convergence_btn, get_ai_3d_convergence_label())
	_schedule_ai_3d_commit()

func get_ai_3d_convergence_label() -> String:
	var value: int = main.settings.host.ai_3d_convergence_pct
	return "%d%%%s" % [value, " (Default)" if value == 50 else ""]

# Moves the rendered cursor over the AI-warped image without changing the
# raycast or host click coordinates. This corrects visual click alignment;
# it deliberately does not alter cursor depth/binocular disparity.
func cycle_ai_3d_cursor_position():
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0:
		return
	set_ai_3d_cursor_position(((clampi(main.settings.host.ai_3d_cursor_position, -1, 1) + 1 + 1) % AI3D_CURSOR_POSITION_LABELS.size()) - 1)

func set_ai_3d_cursor_position(value: int):
	if not _ai_3d_supported() or main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0: return
	if value not in [-1, 0, 1] or value == main.settings.host.ai_3d_cursor_position: return
	main.settings.host.ai_3d_cursor_position = value
	_save_setting(main._ui_3d_cursor_position_btn, get_ai_3d_cursor_position_label())

func get_ai_3d_cursor_position_label() -> String:
	return AI3D_CURSOR_POSITION_LABELS[clampi(main.settings.host.ai_3d_cursor_position, -1, 1) + 1]

func toggle_ai_3d_depth_sync():
	if OS.get_name() != "Android" or main.settings.host.sbs_mode > 0 \
			or main.settings.host.ai_3d_speed == 0:
		return
	main.settings.host.ai_3d_depth_sync = not main.settings.host.ai_3d_depth_sync
	_save_setting(main._ui_3d_depth_sync_btn,
		"On" if main.settings.host.ai_3d_depth_sync else "Off")

func toggle_ai_3d_edge_alignment():
	main.settings.host.ai_3d_edge_alignment = not main.settings.host.ai_3d_edge_alignment
	_save_setting(main._ui_3d_edge_alignment_btn,
		"On" if main.settings.host.ai_3d_edge_alignment else "Off")
	main.ui_controller.update_3d_btn_state()
	if main.native_xr_renderer:
		main.native_xr_renderer.request_redraw()

func toggle_ai_3d_contour_cleanup():
	if not main.settings.host.ai_3d_edge_alignment:
		return
	main.settings.host.ai_3d_contour_cleanup = not main.settings.host.ai_3d_contour_cleanup
	_save_setting(main._ui_3d_contour_cleanup_btn,
		"On" if main.settings.host.ai_3d_contour_cleanup else "Off")
	if main.native_xr_renderer:
		main.native_xr_renderer.request_redraw()

func toggle_ai_3d_depth_view():
	if OS.get_name() != "Android" or main.settings.host.sbs_mode > 0 \
			or main.settings.host.ai_3d_speed == 0:
		return
	main.settings.host.ai_3d_depth_view = not main.settings.host.ai_3d_depth_view
	# Both controls select a renderer diagnostic mode. Keep their state
	# separate, but never display both when a development build exposes the
	# full Raw/Input/Warp selector alongside this user-facing Final view.
	if main.settings.host.ai_3d_depth_view and main.settings.host.ai_3d_debug != 0:
		main.settings.host.ai_3d_debug = 0
		_save_setting(main._ui_3d_debug_btn, ai_3d_debug_labels[0])
	_save_setting(main._ui_3d_depth_view_btn,
		"On" if main.settings.host.ai_3d_depth_view else "Off")
	# This changes only the renderer's view of the depth already flowing. It
	# never changes stream resolution or model state, so apply it immediately.
	apply_stereo()

func cycle_ai_3d_process_debug():
	if OS.get_name() != "Android" or main.settings.host.sbs_mode > 0 \
			or main.settings.host.ai_3d_speed == 0:
		return
	set_ai_3d_process_debug((main.settings.host.ai_3d_process_debug + 1) % ai_3d_process_debug_labels.size())

func set_ai_3d_process_debug(value: int):
	if OS.get_name() != "Android" or main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0: return
	if value < 0 or value >= ai_3d_process_debug_labels.size() or value == main.settings.host.ai_3d_process_debug: return
	main.settings.host.ai_3d_process_debug = value
	_save_setting(main._ui_3d_process_debug_btn,
		ai_3d_process_debug_labels[main.settings.host.ai_3d_process_debug])
	if main.native_xr_renderer:
		main.native_xr_renderer.request_redraw()

# AI 3D tab's "Reset" button (2026-08-28) - restores only this tab's own
# settings to their defaults (today's real, previously-hardcoded values -
# see each field's own comment on main.gd). Deliberately does NOT touch
# the main-page On/Off state: if AI-3D is currently off, it stays off, just
# with ai_3d_last_mode reset to Auto for whenever it's turned back on; if
# currently on, its active mode is reset to Auto too (matching "3D Mode
# -> Auto" being one of the reset targets).
func reset_ai_3d_effect_settings():
	if not _ai_3d_supported():
		return
	main.settings.host.ai_3d_last_mode = 1
	if main.settings.host.ai_3d_speed != 0:
		main.settings.host.ai_3d_speed = 1
	main.settings.host.ai_3d_backend_pref = AI3D_BACKEND_GPU
	main.settings.host.ai_3d_model = MODEL_ZIPDEPTH_384 if OS.get_name() == "Linux" else 0
	main.settings.host.ai_3d_gpu_api = 0
	main.settings.host.ai_3d_hz_cap = 20
	main.settings.host.ai_3d_separation_pct = 75
	main.settings.host.ai_3d_convergence_pct = 50
	main.settings.host.ai_3d_cursor_position = 0
	main.settings.host.ai_3d_depth_sync = false
	main.settings.host.ai_3d_edge_alignment = true
	main.settings.host.ai_3d_contour_cleanup = true
	main.settings.host.ai_3d_process_debug = 5
	enforce_ai3d_platform_lock()
	main.state_manager.save_state()
	main.ui_controller.update_stereo_shader()
	_schedule_ai_3d_commit()

# Stands for Nightfall Meteor's host depth in the Model cycle. Not an index
# into ai_3d_models: Meteor is only offered per stream, so it never replaces
# the saved on-device model (see meteor_depth_selected()).
const MODEL_METEOR := -1

## The PC's Nightfall Meteor offered host depth for the current stream.
func meteor_depth_offered() -> bool:
	return not primary_is_browser() and main.is_streaming and main.stream_manager != null and not main.stream_manager.meteor_depth_info().is_empty()

func primary_is_browser() -> bool:
	return main.get("browser_prototype") != null and main.browser_prototype.active

func selected_depth_model_index() -> int:
	if primary_is_browser():
		var choice = main.browser_prototype.get("depth_model_override")
		return int(choice) if choice != null else ANDROID_MODEL_AUTO
	return main.settings.host.ai_3d_model

## Meteor depth is chosen automatically whenever it's offered, unless the
## user picked an on-device model while it was (per host, until they pick
## Meteor again). depth_estimator.gd falls back to on-device depth while
## Meteor's maps aren't arriving.
func meteor_depth_selected() -> bool:
	return meteor_depth_offered() and not main.settings.host.ai_3d_meteor_declined

# Cycles only within the entries matching the current Type
# (main.settings.host.ai_3d_backend_pref) - see _ai_3d_model_indices_for_type() above.
# Meteor comes first while it's offered.
func cycle_ai_3d_model():
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0 or (OS.get_name() != "Android" and main.settings.host.ai_3d_speed == 1):
		return
	var candidates = get_ai_3d_model_choices()
	if candidates.is_empty(): return
	var pos = 0 if meteor_depth_selected() else candidates.find(selected_depth_model_index())
	var next = candidates[(maxi(pos, -1) + 1) % candidates.size()]
	set_ai_3d_model(next)

func get_ai_3d_model_choices() -> Array:
	var candidates = [ANDROID_MODEL_AUTO, ANDROID_MODEL_STANDARD, ANDROID_MODEL_LEGACY_EDGEPAD_256, ANDROID_MODEL_LEGACY_EDGEPAD_384] if OS.get_name() == "Android" else _ai_3d_model_indices_for_type(main.settings.host.ai_3d_backend_pref == AI3D_BACKEND_GPU)
	var offered := meteor_depth_offered()
	if offered:
		candidates = [MODEL_METEOR] + candidates
	return candidates

func set_ai_3d_model(value: int):
	if not _ai_3d_supported() or main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0: return
	if OS.get_name() != "Android" and main.settings.host.ai_3d_speed == 1: return
	if not get_ai_3d_model_choices().has(value): return
	var selected: int = MODEL_METEOR if meteor_depth_selected() else selected_depth_model_index()
	if value == selected: return
	var offered := meteor_depth_offered()
	var next := value
	if next == MODEL_METEOR:
		main.settings.host.ai_3d_meteor_declined = false
	elif primary_is_browser():
		main.browser_prototype.depth_model_override = next
	else:
		main.settings.host.ai_3d_model = next
		if offered:
			main.settings.host.ai_3d_meteor_declined = true
	_save_setting(main._ui_3d_btn, get_depth_model_label())
	if main._ui_3d_gpu_api_btn:
		main.ui_controller.update_option_btn(main._ui_3d_gpu_api_btn, get_ai_3d_gpu_api_label())
	main.ui_controller.update_3d_btn_state()
	# Match the resolution selector's settling window: model labels update on
	# every click, but only the final choice tears down/compiles an OpenCL
	# delegate after the user stops cycling.
	_schedule_ai_3d_commit(0.8)

func get_ai_3d_gpu_api_effective() -> int:
	if is_android_ai3d_auto():
		# Quest 2 lacks the OpenCL library exposed on Quest 3. Auto starts on
		# the compatible EdgePad-256/OpenGL tier there; Quest 3 starts
		# EdgePad-512/OpenCL and uses the 256/OpenGL path only after a real
		# OpenCL failure.
		return 1 if main.device_is_quest2 or _auto_depth_fallback else 0
	return main.browser_prototype.depth_gpu_api_override if primary_is_browser() else main.settings.host.ai_3d_gpu_api

func is_android_ai3d_auto() -> bool:
	return OS.get_name() == "Android" and selected_depth_model_index() == ANDROID_MODEL_AUTO

func get_ai_3d_gpu_api_label() -> String:
	if OS.get_name() == "Android" and get_depth_backend_index() == AI3D_BACKEND_CPU:
		return "CPU"
	return ai_3d_gpu_api_labels[get_ai_3d_gpu_api_effective()]

# On Android this is the only exposed way to choose CPU inference (the "Type"
# row with GPU/CPU is hidden, see ai3d_options_locked()) - cycles OpenCL ->
# OpenGL -> CPU -> OpenCL. CPU runs the CPU twin matching whatever Model the
# locked button shows (_android_cpu_model_index()), so AI 3D can run using no
# GPU time at all; see get_depth_model_index()/_label().
func cycle_ai_3d_gpu_api() -> void:
	var value := 2 if get_depth_backend_index() == AI3D_BACKEND_CPU else get_ai_3d_gpu_api_effective()
	set_ai_3d_gpu_api((value + 1) % 3)

func set_ai_3d_gpu_api(value: int) -> void:
	if OS.get_name() != "Android" or is_android_ai3d_auto() or main.settings.host.ai_3d_speed == 0 or main.settings.host.sbs_mode > 0: return
	if value < 0 or value > 2: return
	var current := 2 if get_depth_backend_index() == AI3D_BACKEND_CPU else get_ai_3d_gpu_api_effective()
	if current == value: return
	if primary_is_browser():
		main.browser_prototype.depth_backend_override = AI3D_BACKEND_CPU if value == 2 else AI3D_BACKEND_GPU
		if value != 2: main.browser_prototype.depth_gpu_api_override = value
	else:
		main.settings.host.ai_3d_backend_pref = AI3D_BACKEND_CPU if value == 2 else AI3D_BACKEND_GPU
		if value != 2: main.settings.host.ai_3d_gpu_api = value
	_save_setting(main._ui_3d_gpu_api_btn, get_ai_3d_gpu_api_label())
	_schedule_ai_3d_commit()

func _android_depth_class() -> Object:
	var wrapper: Object = Engine.get_singleton("JavaClassWrapper") if OS.get_name() == "Android" else null
	return wrapper.wrap("com.godot.game.GodotApp") if wrapper else null

func cycle_ai_3d_gpu_priority():
	set_ai_3d_gpu_priority((main.settings.ai_3d_gpu_priority + 1) % ai_3d_gpu_priority_labels.size())

func set_ai_3d_gpu_priority(value: int):
	if value < 0 or value >= ai_3d_gpu_priority_labels.size() or value == main.settings.ai_3d_gpu_priority: return
	if not depth_gpu_priority_available():
		return
	var was_stream: bool = main.settings.ai_3d_gpu_priority == AI3D_GPU_PRIORITY_STREAM
	main.settings.ai_3d_gpu_priority = value
	_save_setting(main._ui_3d_priority_btn, ai_3d_gpu_priority_labels[main.settings.ai_3d_gpu_priority])
	# Only crossing to or from Stream changes the OpenCL context priority, which
	# reloads the inference delegate; Adaptive <-> AI 3D just changes pacing.
	var reloads: bool = was_stream != (main.settings.ai_3d_gpu_priority == AI3D_GPU_PRIORITY_STREAM)
	apply_depth_gpu_priority(true, reloads)

func apply_depth_gpu_priority(notify: bool = false, reloads: bool = true):
	if not depth_gpu_priority_available() or not main.stream_backend:
		return
	if not main.stream_backend.has_method("set_depth_gpu_priority"):
		return
	# The OpenCL context only has two levels: LOW (Stream) and default. Adaptive
	# uses default and paces inference instead (see Ai3dAdaptivePacer).
	var opencl_default_priority: bool = main.settings.ai_3d_gpu_priority != AI3D_GPU_PRIORITY_STREAM
	main.stream_backend.set_depth_gpu_priority(1 if opencl_default_priority else 0)
	_ai3d_pacer.reset(_base_hz_cap())
	main.stream_backend.set_depth_hz_cap(get_effective_hz_cap())
	var label: String = ai_3d_gpu_priority_labels[main.settings.ai_3d_gpu_priority]
	main._log("[DEPTH] GPU priority selected: %s" % label)
	if notify and main.ui_controller:
		main.ui_controller.set_status("Depth GPU priority: %s%s" % [label, " (reloading inference)" if reloads else ""])

# Safety net for main.settings.host.ai_3d_model/ai_3d_backend_pref disagreeing (e.g. a
# save file edited/corrupted outside the normal cycle_ai_3d_model()/
# cycle_ai_3d_type() paths, which otherwise always keep them in sync) -
# called after loading persisted state. Snaps Model to Type's first entry
# if the current selection doesn't belong to it; a no-op otherwise.
func normalize_ai_3d_model_for_type():
	var candidates = _ai_3d_model_indices_for_type(main.settings.host.ai_3d_backend_pref == AI3D_BACKEND_GPU)
	if not candidates.is_empty() and not candidates.has(main.settings.host.ai_3d_model):
		main.settings.host.ai_3d_model = candidates[0]

# Android keeps Type and the legacy 3D Mode hidden, but exposes one concise
# model selector: Auto, EdgePad-512, EdgePad-256 and EdgePad-384 reference. See
# docs/guides/zipdepth-quest-tiers.md for the model and reconstruction
# decisions behind those names. Linux retains its independent model library.
func ai3d_options_locked() -> bool:
	return SettingsPlatformPolicy.ai3d_options_locked()

func depth_gpu_priority_available() -> bool:
	return SettingsPlatformPolicy.depth_gpu_priority_available()

func _locked_ai3d_model_index() -> int:
	return ANDROID_MODEL_AUTO

# Called after loading persisted state (any format/migration branch - see
# load_host_state()'s own comment) and by reset_ai_3d_effect_settings(), so
# a save file from before this lock existed (or Reset's own MiDaS/Auto
# defaults) can never leave Android pointed at a model that isn't actually
# bundled. No-op on Linux.
func enforce_ai3d_platform_lock(prefer_auto: bool = false):
	if not ai3d_options_locked():
		return
	# CPU is a real, persisted choice here (the "Backend" control's third
	# state, EdgePad-256-CPU) - only an unrecognized value falls back to GPU.
	if main.settings.host.ai_3d_backend_pref != AI3D_BACKEND_CPU:
		main.settings.host.ai_3d_backend_pref = AI3D_BACKEND_GPU
	# Preserve manual intent for saves that selected the retired 320 tier.
	if main.settings.host.ai_3d_model == ANDROID_MODEL_EDGEPAD_320:
		main.settings.host.ai_3d_model = ANDROID_MODEL_LEGACY_EDGEPAD_256
	if prefer_auto or not [ANDROID_MODEL_AUTO, ANDROID_MODEL_STANDARD, ANDROID_MODEL_LEGACY_EDGEPAD_384, ANDROID_MODEL_LEGACY_EDGEPAD_256].has(main.settings.host.ai_3d_model):
		main.settings.host.ai_3d_model = ANDROID_MODEL_AUTO
	main.settings.host.ai_3d_gpu_api = clampi(main.settings.host.ai_3d_gpu_api, 0, 1)
	main.settings.host.ai_3d_last_mode = 3
	# Diagnostic selectors start in the normal picture. The permanent Final
	# view is deliberately session-only so a forgotten diagnostic cannot make
	# the next launch appear broken.
	main.settings.host.ai_3d_depth_view = false
	main.settings.host.ai_3d_debug = 0
	main.settings.host.ai_3d_process_debug = 5
	if main.settings.host.ai_3d_speed != 0:
		main.settings.host.ai_3d_speed = 3

# Maps main.settings.host.ai_3d_model (the persisted UI selection, an index into
# ai_3d_models) to DepthEstimator's real Java-side model index. Under Auto
# (ai_3d_speed==1), main.settings.host.ai_3d_model is frozen/irrelevant - the table picks
# the model instead (see get_auto_selection()/AUTO_TABLE above).
func get_depth_model_index() -> int:
	if main.settings.host.ai_3d_speed == 0:
		return 0
	if OS.get_name() == "Android" and get_depth_backend_index() == AI3D_BACKEND_CPU:
		return ai_3d_models[_android_cpu_model_index()].java_index
	if is_android_ai3d_auto():
		return 26 if main.device_is_quest2 or _auto_depth_fallback else 25
	# Linux Auto is intentionally simple: ZipDepth-384 on Vulkan by default,
	# or MiDaS-256 when the user explicitly changes Type to CPU. The old Auto
	# table was calibrated for the retired MiDaS GPU roster and must not make
	# Linux silently select a slower model.
	if OS.get_name() == "Linux" and main.settings.host.ai_3d_speed == 1:
		return 14 if main.settings.host.ai_3d_backend_pref == AI3D_BACKEND_GPU else 3
	if main.settings.host.ai_3d_speed == 1:
		return ai_3d_models[get_auto_selection().model_idx].java_index
	return ai_3d_models[selected_depth_model_index()].java_index

# The model actually running on Android, for the stats overlay. Under Auto
# the menu shows "Auto"; this names what Auto chose. Looked up in
# ai_3d_models rather than a separate list: a hand-kept copy went stale when
# Java index 25 became EdgePad-512 and kept calling it EdgePad-384.
func active_android_depth_model_name() -> String:
	if get_depth_backend_index() == AI3D_BACKEND_CPU:
		return ai_3d_models[_android_cpu_model_index()].label
	var java_index := get_depth_model_index()
	for model in ai_3d_models:
		if model.java_index == java_index and model.gpu and model.get("android", false) and model.label != "Auto":
			return model.label
	return "ZipDepth (model %d)" % java_index

func get_depth_model_label() -> String:
	if meteor_depth_selected():
		return "Meteor"
	if OS.get_name() == "Android" and get_depth_backend_index() == AI3D_BACKEND_CPU:
		return ai_3d_models[_android_cpu_model_index()].label
	if OS.get_name() == "Linux" and main.settings.host.ai_3d_speed == 1:
		return "ZipDepth-384-GPU" if main.settings.host.ai_3d_backend_pref == AI3D_BACKEND_GPU else "MiDaS-256"
	return ai_3d_models[selected_depth_model_index()].label

# Which CPU model twin to run while Backend==CPU. Matches whatever Model the
# locked button is actually showing, so switching Model while on CPU picks the
# equivalent CPU tier instead of silently always running one fixed size.
func _android_cpu_model_index() -> int:
	if selected_depth_model_index() in [ANDROID_MODEL_STANDARD, ANDROID_MODEL_LEGACY_EDGEPAD_384]:
		return ANDROID_MODEL_EDGEPAD_384_CPU
	return ANDROID_MODEL_EDGEPAD_256_CPU

# Android production reconstruction is part of the tier definition rather
# than a hidden debug preference. Both EdgePad models retain ZipDepth's full
# learned reconstruction head. Hardware-linear produced the best practical
# quality/cost result; the 5x5 and conservative 2x2 colour-guided experiments
# remain available in the native renderer and comparison tools for reference.
func get_depth_process_stage() -> int:
	if OS.get_name() == "Android":
		var model_index := get_depth_model_index()
		if model_index in [25, 26, 30]:
			return ANDROID_DEPTH_PROCESS_FULL_LINEAR
	return ANDROID_DEPTH_PROCESS_FULL if OS.get_name() == "Android" \
		else main.settings.host.ai_3d_process_debug

# The backend to actually request from configure_depth() (2026-08-28 -
# now driven by main.settings.host.ai_3d_backend_pref, the "Type" control). Model is
# always kept filtered to match Type by cycle_ai_3d_model()/
# cycle_ai_3d_type(), so main.settings.host.ai_3d_backend_pref and
# ai_3d_models[main.settings.host.ai_3d_model].gpu can never disagree - no need to
# fall back based on the model's own .gpu flag here.
func get_depth_backend_index() -> int:
	# Preserve the selected backend while AI 3D is off. Returning a CPU sentinel
	# here mislabeled fresh Auto/OpenCL installs as EdgePad-256-CPU. Inference
	# enablement remains gated separately by ai_3d_speed/get_depth_model_index().
	if primary_is_browser():
		var backend = main.browser_prototype.get("depth_backend_override")
		return AI3D_BACKEND_GPU if selected_depth_model_index() == ANDROID_MODEL_AUTO or backend == null else int(backend)
	# PyroWave's own decode already costs real GPU time every frame (it's a
	# Vulkan compute codec) - Auto pairs it with CPU-only inference on every
	# headset instead of adding GPU-delegate depth work on top.
	if OS.get_name() == "Android" and is_android_ai3d_auto() and main.settings.codec_preference == 4:
		return AI3D_BACKEND_CPU
	# 2026-08-30: Auto follows the Type control the same as Fast/Standard do -
	# it was never meant to force GPU unconditionally, just default to it
	# (main.settings.host.ai_3d_backend_pref's own default value). AUTO_TABLE's model_idx
	# entries (0/1, the "-GPU"-labeled rows) resolve to the exact same
	# java_index as their CPU-labeled counterparts (2/3) - GPU vs CPU is
	# entirely this return value's job, not which model_idx AUTO_TABLE
	# picked, so honoring Type here needs no AUTO_TABLE change.
	return main.settings.host.ai_3d_backend_pref

# AI 3D tab's Hz Cap control ignores itself under Auto (which always
# targets a fixed 20Hz) - see cycle_ai_3d_hz_cap()'s own comment. Used both
# for the button's displayed label and the actual value pushed to the
# Java inference loop, so they can never disagree.
func get_effective_hz_cap() -> int:
	var base := _base_hz_cap()
	if is_ai3d_adaptive_active() and _ai3d_pacer.current_hz > 0.0:
		return mini(base, int(_ai3d_pacer.current_hz))
	return base

func _base_hz_cap() -> int:
	return 20 if main.settings.host.ai_3d_speed == 1 else main.settings.host.ai_3d_hz_cap

func is_ai3d_adaptive_active() -> bool:
	return main.settings.ai_3d_gpu_priority == AI3D_GPU_PRIORITY_ADAPTIVE \
		and depth_gpu_priority_available() \
		and main.is_streaming \
		and main.settings.host.ai_3d_speed > 0 \
		and get_stereo_mode() >= 3 \
		and get_depth_backend_index() == AI3D_BACKEND_GPU

# Called once per second with the app/video frame-rate telemetry sample.
func on_performance_sample(sample: Dictionary) -> void:
	if not is_ai3d_adaptive_active():
		_ai3d_pacer.reset(_base_hz_cap())
		return
	var new_hz := _ai3d_pacer.on_sample(
		float(sample.get("app_fps", 0.0)),
		float(sample.get("video_update_fps", 0.0)),
		float(main.display_refresh_rate),
		float(main.settings.host.stream_fps),
		_base_hz_cap())
	if new_hz > 0 and main.stream_backend:
		main.stream_backend.set_depth_hz_cap(new_hz)
		main._log("[DEPTH] Adaptive: AI 3D inference rate %d Hz (app %.1f fps, video %.1f fps)" % [
			new_hz, float(sample.get("app_fps", 0.0)), float(sample.get("video_update_fps", 0.0))])

func get_ai_3d_gpu_priority_label() -> String:
	var label: String = ai_3d_gpu_priority_labels[main.settings.ai_3d_gpu_priority]
	if is_ai3d_adaptive_active():
		label += " (%d Hz)" % get_effective_hz_cap()
	return label

# 2026-08-30: only ever "GPU" or "CPU" now - no silent runtime GPU->CPU
# substitution to represent as a third hybrid state (see
# runScheduledGpuInference()/configureDepth() in DepthEstimator.java, and
# refresh_depth_backend_status() below for how a GPU failure is surfaced
# instead: a persistent status message, not a quiet backend swap).
func get_depth_backend_label() -> String:
	if get_depth_backend_index() != AI3D_BACKEND_GPU:
		return "CPU"
	return "Vulkan" if OS.get_name() == "Linux" else "GPU"

# A non-empty backend_status while GPU is requested means GPU depth failed
# and (per 2026-08-30's "fail visibly, no fallback" request) is simply not
# producing frames - not that it silently switched to CPU. Shown as a
# persistent status message for as long as the failure lasts, not just a
# one-off transition blip, so it stays visible the whole time it's true
# (matters most for Auto, which now defaults to GPU but never used to
# surface this at all).
func refresh_depth_backend_status(notify_transition: bool = false):
	if not main.stream_backend:
		return
	# Host settings are restored on the welcome screen, and SBS can override
	# a saved AI-3D selection. Neither state runs depth inference, so a GPU
	# warning from their placeholder configuration must not reach the UI.
	if not main.primary_media_active() or get_stereo_mode() < 3:
		_last_backend_status = ""
		return
	var status = main.stream_backend.get_depth_backend_status()
	if is_android_ai3d_auto() and get_depth_backend_index() == AI3D_BACKEND_GPU \
			and get_ai_3d_gpu_api_effective() == 0 and not _auto_depth_fallback \
			and not status.is_empty() and main.primary_media_active():
		_auto_depth_fallback = true
		main._log("[DEPTH] Auto: EdgePad-512/OpenCL failed (%s); switching to EdgePad-256/OpenGL for this session" % status)
		if main.ui_controller:
			main.ui_controller.update_stereo_shader()
			main.ui_controller.show_temporary_status("AI 3D fallback: EdgePad-256 / OpenGL", 3.0)
		apply_stereo()
		return
	var requested = get_depth_backend_index()
	var failed = not status.is_empty() and requested == AI3D_BACKEND_GPU
	if notify_transition and failed and status != _last_backend_status:
		main._log("[DEPTH] GPU depth failed: " + status)
		if main.ui_controller:
			main.ui_controller.set_status(status)
	elif notify_transition and not failed and not _last_backend_status.is_empty():
		main._log("[DEPTH] GPU depth recovered")
		if main.ui_controller:
			main.ui_controller.set_status("GPU depth recovered")
	_last_backend_status = status if failed else ""

func cycle_ai_3d_debug():
	if not _ai_3d_supported():
		return
	if main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0:
		return
	set_ai_3d_debug((main.settings.host.ai_3d_debug + 1) % ai_3d_debug_labels.size())

func set_ai_3d_debug(value: int):
	if not _ai_3d_supported() or main.settings.host.sbs_mode > 0 or main.settings.host.ai_3d_speed == 0: return
	if value < 0 or value >= ai_3d_debug_labels.size() or value == main.settings.host.ai_3d_debug: return
	main.settings.host.ai_3d_debug = value
	if main.settings.host.ai_3d_debug != 0 and main.settings.host.ai_3d_depth_view:
		main.settings.host.ai_3d_depth_view = false
		_save_setting(main._ui_3d_depth_view_btn, "Off")
	_save_setting(main._ui_3d_debug_btn, ai_3d_debug_labels[main.settings.host.ai_3d_debug])
	_schedule_ai_3d_commit()

func _schedule_ai_3d_commit(delay_seconds: float = 0.6):
	_ai_3d_commit_seq += 1
	var my_seq = _ai_3d_commit_seq
	# Shorter than _schedule_stream_restart()'s own 0.8s - this one's mostly
	# used for fast click-through debugging (checking DMap/DMap-Raw/-Input/-Warp
	# against whichever tier is active), where quick feedback matters more
	# than matching the restart delay exactly. Shared across all three
	# cycle_ai_3d_*() functions above (one sequence counter), so clicking
	# between model/quality/debug controls in quick succession still only
	# commits once, for whatever the final combined state ends up being.
	await main.get_tree().create_timer(delay_seconds).timeout
	if _ai_3d_commit_seq != my_seq:
		return
	# MiDaS-DMap/-Raw/-Input/-Warp are debug VIEWS of whatever depth data is
	# already flowing, not a separate mode with its own resolution needs -
	# deliberately inherit whatever resolution (including a MiDaS-Fast
	# cap) is already active instead of recomputing/restarting back
	# to the full uncapped resolution. That restart actively worked against
	# debugging: switching to a debug view to inspect what a tier was doing
	# changed the very thing being inspected (a different, uncapped
	# resolution) and interrupted the stream to do it. They never restart,
	# so apply_stereo() is always safe to call immediately here.
	if main.settings.host.ai_3d_debug != 0 or main.settings.host.ai_3d_depth_view:
		apply_stereo()
		return
	# MiDaS-Fast caps the actual requested stream resolution (see
	# AUTO_TABLE's cap_px above, applied in main.gd). Checked BEFORE apply_stereo(), not
	# after - if a restart is needed, apply_stereo() is skipped here
	# entirely and left to main.gd's _on_stream_started(), which now calls
	# it once the new session actually lands, instead of calling it here too
	# and applying the new stereo/depth mode against the OLD, about-to-be-
	# replaced video for the ~0.8-1.3s the restart takes. That was a real,
	# visible bug (2026-08-18, user diagnosed it directly): the new effect
	# would visibly apply and then get lost the moment the restart landed,
	# since depth_estimator's pre-pass/warp state got initialized against a
	# session that was seconds from being torn down, not the one that
	# actually mattered.
	var new_res = main.compute_requested_resolution()
	if new_res != main.host_resolution:
		main.host_resolution = new_res
		refresh_resolution_btn_label()
		if main.is_streaming:
			_schedule_stream_restart()
			return
	apply_stereo()

const DEPTH_MODEL_LOAD_SEC := 2.5
# The (model, backend) last sent to configure_depth().
var _configured_depth := Vector2i.ZERO

static func depth_model_switch_loads(previous: Vector2i, next: Vector2i) -> bool:
	return next.x != 0 and next.y == AI3D_BACKEND_GPU and next != previous

func apply_stereo():
	if "pcvr_test" in main and main.pcvr_test.is_exclusive(): return
	var mode = get_stereo_mode()
	var media_active: bool = main.primary_media_active()
	var depth_active: bool = mode >= 3 and media_active
	var display_mode = mode if media_active else 0
	# native_xr_renderer.gd's refresh() re-activates on its own the moment the
	# decoder reports the new stream's video size (normally within a frame or
	# two of _on_stream_started(), which calls this), calling
	# _disable_legacy_video() to turn comp_viewport's update mode back off.
	# Unconditionally switching to the legacy composition layer here first -
	# on every single connect/restart, not just ones legacy actually ends up
	# serving - re-acquires that OpenXRCompositionLayerQuad's own OpenXR
	# swapchain for the brief window in between, racing whatever teardown/
	# recreate it was left in by the *previous* native-active session. That
	# race, not anything resolution-specific, is what was producing the
	# repeatable fault-addr-0xe0 GLThread SIGSEGV on resolution/refresh-rate
	# changes (confirmed via on-device logging: comp_viewport's own size
	# never lined up with crash/no-crash, but this activation window is
	# common to every case that crashed). Skip it here when native rendering
	# is eligible for the new config - can_render_current_config() is the
	# same static check native_xr_renderer.gd's own _eligible() uses, so this
	# stays in sync with whatever it decides moments later. If native
	# rendering then fails to actually start, deactivate(true)'s own
	# switch_to_comp_layer()/switch_to_stereo_comp_layer() fallback still
	# covers activating legacy properly.
	main.video_presentation.apply_mode(display_mode, media_active)
	if main.screen_mesh.material_override is ShaderMaterial:
		main.screen_mesh.material_override.set_shader_parameter("stereo_mode", display_mode)
	if main.depth_estimator:
		# mode 7 (MiDaS-DMap) visualizes upsampled_depth_texture (the real
		# post-upsample data the actual warp uses), so it needs the warp
		# passes running too. mode 8 (MiDaS-DMap-Raw) visualizes the raw
		# pre-upsample depth_texture directly - no warp passes needed. mode 9
		# (MiDaS-DMap-Input) visualizes the literal color capture fed to the
		# model - also no warp passes needed. mode 10 (MiDaS-Fast) is the
		# same warp passes as mode 6, just throttled/shrunk - see
		# warp_update_interval's comment in depth_estimator.gd. warp_tier
		# (0=Standard, 1=Fast - Fastest/2 removed 2026-08-25) comes from
		# resolve_quality_tier() - the SAME tier drives the pre-pass config
		# whether you're looking at the real warp (mode 6/10) or a debug
		# view of it (mode 7/8/9), since debug views are just a lens on
		# whichever tier is actually active, not a tier of their own. mode
		# 11 (MiDaS-Fastest) below is unreachable dead code, left in place
		# same as this file's other retired-stereo_mode conventions.
		var warp_tier = resolve_quality_tier() if main.settings.host.ai_3d_speed > 0 else 0
		main.depth_estimator.set_enabled(depth_active, mode == 6 or mode == 7 or mode == 10 or mode == 11 or mode == 12, warp_tier)
		# Direct decoder textures feed the small depth-input viewport without a
		# third full-resolution mono render. refresh_stream_source() keeps the
		# old mono path available only when a backend cannot expose those textures.
		main.depth_estimator.refresh_stream_source()
	# Which Java-side model/interpreter to run is entirely orthogonal to mode
	# (stereo_mode only encodes speed tier / debug view, see ai_3d_models'
	# comment above) - it comes straight from main.settings.host.ai_3d_model. Modes
	# 6/7/8/9/10/12 (Std, DMap, DMap-Raw, DMap-Input,
	# Fast) are pure visualizations/warp-pass variants of whatever
	# model's depth data is already flowing, not a separate source - mode 9
	# doesn't even read the model's output (just the color capture), but
	# MUST still resolve to the same model index here: leaving it out
	# previously silently swapped the active model down to a different one
	# every time mode 9 was selected, which then poisoned the other modes
	# with stale/wrong-quality data the next time they ran, since all modes
	# share one depth_texture/ImageTexture.
	var model_idx = get_depth_model_index() if depth_active else 0
	if OS.get_name() == "Android":
		var java_class := _android_depth_class()
		if java_class:
			java_class.setDepthGpuApi(get_ai_3d_gpu_api_effective())
	var backend = get_depth_backend_index() if depth_active else AI3D_BACKEND_CPU
	main.stream_backend.configure_depth(model_idx, backend)
	# A GPU model switch pauses depth for ~2.5 s while the previous model's
	# GPU context retires and the new one compiles (DepthEstimator.java's
	# switch cooldown); the 3D effect stands still meanwhile. Say so instead
	# of looking frozen.
	if depth_model_switch_loads(_configured_depth, Vector2i(model_idx, backend)) and main.ui_controller:
		main.ui_controller.show_temporary_status("Loading depth model…", DEPTH_MODEL_LOAD_SEC)
	_configured_depth = Vector2i(model_idx, backend)
	main.stream_backend.set_depth_hz_cap(get_effective_hz_cap())
	refresh_depth_backend_status(true)
	# sync_model_size() (2026-08-27 - moved BEFORE the texture-capture block
	# below, was after) resizes depth_viewport in place, which recreates
	# its underlying render-target texture - reading/pushing
	# de.depth_viewport.get_texture() etc. into the comp shader materials
	# before this ran meant every model switch that actually changed size
	# (e.g. 256<->192) pushed a texture reference that was about to go
	# stale, confirmed via on-device logcat showing "Condition
	# 't->is_render_target' is true" / "Parameter 'from_tex' is null"
	# errors at the exact moment of a model switch, and reported as
	# "sometimes stops loading the depth map" after switching models.
	# configure_depth() above must still run first - sync_model_size()
	# reads get_depth_model_width()/get_depth_model_height(), which only
	# reflect the new model once the Java side has been reconfigured.
	if depth_active and main.depth_estimator:
		main.depth_estimator.sync_model_size()
		main.depth_estimator.set_separation_pct(main.settings.host.ai_3d_separation_pct)
		if main.depth_estimator.depth_texture:
			var de = main.depth_estimator
			var upsampled_tex = de.upsample_viewport.get_texture() if de.upsample_viewport else null
			var offset_tex = de.offset_viewport.get_texture() if de.offset_viewport else null
			var guide_tex = de.depth_viewport.get_texture() if de.depth_viewport else null
			if main.comp_shader_mat_left:
				main.comp_shader_mat_left.set_shader_parameter("depth_texture", de.depth_texture)
				main.comp_shader_mat_left.set_shader_parameter("upsampled_depth_texture", upsampled_tex)
				main.comp_shader_mat_left.set_shader_parameter("offset_texture", offset_tex)
				main.comp_shader_mat_left.set_shader_parameter("depth_guide_texture", guide_tex)
			if main.comp_shader_mat_right:
				main.comp_shader_mat_right.set_shader_parameter("depth_texture", de.depth_texture)
				main.comp_shader_mat_right.set_shader_parameter("upsampled_depth_texture", upsampled_tex)
				main.comp_shader_mat_right.set_shader_parameter("offset_texture", offset_tex)
				main.comp_shader_mat_right.set_shader_parameter("depth_guide_texture", guide_tex)
	_push_ai3d_effect_uniforms()

# Pushes Stereo Separation/Convergence to every material that reads them -
# unconditional (not gated on mode >= 3) so a value change while AI-3D is
# off is already correct the instant it's turned back on. mode5_parallax on
# comp_shader_mat_left/right is handled separately by depth_estimator.gd's
# set_separation_pct() above (it needs _pass_size, which only depth_
# estimator.gd tracks) - this covers stereo_screen.gdshader's own
# independently-tuned copy plus convergence everywhere, including
# depth_offset.gdshader's offset_mat, which nothing pushed to before this.
func _push_ai3d_effect_uniforms():
	var convergence = main.settings.host.ai_3d_convergence_pct / 100.0
	if main.screen_mesh.material_override is ShaderMaterial:
		main.screen_mesh.material_override.set_shader_parameter("mode5_parallax", STEREO_SCREEN_BASE_PARALLAX * (main.settings.host.ai_3d_separation_pct / 100.0))
		main.screen_mesh.material_override.set_shader_parameter("convergence", convergence)
	for mat in [main.comp_shader_mat_left, main.comp_shader_mat_right]:
		if mat:
			mat.set_shader_parameter("convergence", convergence)
	if main.depth_estimator and main.depth_estimator.offset_mat:
		main.depth_estimator.offset_mat.set_shader_parameter("convergence", convergence)

func toggle_passthrough():
	if not main.is_xr_active or not main.passthrough_supported:
		main._log("[PASSTHROUGH] toggle ignored: is_xr_active=%s passthrough_supported=%s" % [str(main.is_xr_active), str(main.passthrough_supported)])
		return
	main.settings.passthrough_enabled = not main.settings.passthrough_enabled
	main._log("[PASSTHROUGH] Begin enable=%s streaming=%s native=%s background=%d pcvr=%d" % [main.settings.passthrough_enabled, main.is_streaming, main.video_presentation.is_native_active(), main.settings.background_mode, main.pcvr_handover.state])
	main._flush_log()
	apply_passthrough(main.settings.passthrough_enabled)
	_save_setting(main._ui_pt_btn, "On" if main.settings.passthrough_enabled else "Off")
	main._log("[PASSTHROUGH] toggled to %s and saved" % str(main.settings.passthrough_enabled))
	main._flush_log()
	# AUTO_TABLE's tier/model/cap picks all key off passthrough_enabled (see
	# get_auto_selection()) - and manual Fast's resolution cap does too, same
	# table. Refresh the AI Model button immediately (was showing a stale
	# label otherwise - Auto's resolved model can silently change here, e.g.
	# 2K flips between MiDaS-192-GPU and MiDaS-256-GPU) and re-commit the
	# actual depth config/resolution cap the same debounced way any other
	# AI-3D-affecting change does - nothing else calls apply_stereo() on a
	# passthrough toggle otherwise, so the server-side model/cap would
	# silently stay stale too, not just the label.
	if main.settings.host.ai_3d_speed != 0 and main.ui_controller:
		main.ui_controller.update_stereo_shader()
		_schedule_ai_3d_commit()

func apply_passthrough(enable: bool):
	if "pcvr_handover" in main and main.pcvr_handover.owns_workspace(): return
	if "pcvr_test" in main and main.pcvr_test.is_exclusive(): return
	if not main.is_xr_active:
		return
	_hide_all_backgrounds()
	main._sync_comp_background()
	var interface = XRServer.find_interface("OpenXR")
	if not interface:
		return
	var fade_layer: bool = main.passthrough_fade.setup(main, main.xr_origin)
	main.passthrough_fade.apply(enable, main.settings.passthrough_fade_pct)
	if enable:
		main.environment_manager.apply(&"")
		main.get_viewport().transparent_bg = true
		main.world_env.environment.background_mode = Environment.BG_COLOR
		# Without the fade layer, dim through the projection layer instead;
		# that reaches the compositor only when Godot submits it.
		var fade_alpha: float = 0.0 if fade_layer else main.settings.passthrough_fade_pct / 100.0
		main.world_env.environment.background_color = Color(0, 0, 0, fade_alpha)
		interface.environment_blend_mode = XRInterface.XR_ENV_BLEND_MODE_ALPHA_BLEND
	else:
		interface.environment_blend_mode = XRInterface.XR_ENV_BLEND_MODE_OPAQUE
		main.get_viewport().transparent_bg = false
		apply_background(main.settings.background_mode)

func cycle_background():
	set_background(next_background(main.settings.background_mode, main.background_labels.size()))

func set_background(value: int):
	if value < 0 or value >= main.background_labels.size() or value == main.settings.background_mode: return
	main.settings.background_mode = value
	var rooms := RoomLibrary.rooms()
	var index: int = value - _first_room_background()
	main.settings.background_room = rooms[index].id if index >= 0 and index < rooms.size() else ""
	apply_background(main.settings.background_mode)
	_save_setting(main._ui_bg_btn, main.background_labels[main.settings.background_mode])
	sync_room_backgrounds()

static func next_background(current: int, count: int) -> int:
	return (current + 1) % maxi(count, 1)

func _first_room_background() -> int:
	return main.bg_names.size() + 2  # after Red Room

func red_room_background() -> int:
	return main.bg_names.size() + 1

## The Background index of room `id`, or -1.
func room_background(id: String) -> int:
	var index := RoomLibrary.find(id)
	return _first_room_background() + index if index >= 0 else -1

## Shows room `id` (downloaded or imported) as the background.
func select_room(id: String) -> void:
	sync_room_backgrounds()
	var index := room_background(id)
	if index >= 0:
		set_background(index)

## The room Background shows, or {}.
func background_room_entry() -> Dictionary:
	return _selected_room()

## Background lists the built-in backgrounds, then each imported room by name;
## the chosen room is kept by id, so importing or removing others keeps it.
func sync_room_backgrounds() -> void:
	var rooms := RoomLibrary.rooms()
	var labels: Array = main.BASE_BACKGROUND_LABELS.duplicate()
	for room in rooms:
		labels.append(room.name)
	main.background_labels = labels
	var first := _first_room_background()
	# A chosen imported room is kept by id, even if the built-ins before it
	# changed.
	if main.settings.background_mode >= first or not main.settings.background_room.is_empty():
		var index := RoomLibrary.find(main.settings.background_room)
		if index < 0 and main.settings.background_room.is_empty() and not rooms.is_empty():
			index = 0  # a 0.9.3 preview's single "Your Room"
		if index >= 0:
			main.settings.background_mode = first + index
			main.settings.background_room = rooms[index].id
		else:
			main.settings.background_mode = 0
			main.settings.background_room = ""

func _selected_room() -> Dictionary:
	var index: int = main.settings.background_mode - _first_room_background()
	var rooms := RoomLibrary.rooms()
	return rooms[index] if index >= 0 and index < rooms.size() else {}

var _room_import_running := false
var _room_name_prompt: RoomNamePrompt = null

# Background > Custom > Import: the system file picker (no storage
# permission), then RoomImport.java copies the .glb into user://rooms/, it's
# checked, and the user names it. `done` gets the new room's id.
func import_room(done: Callable = Callable()) -> void:
	if _room_import_running or OS.get_name() != "Android":
		return
	var app = Engine.get_singleton("JavaClassWrapper").wrap("com.godot.game.GodotApp")
	if app == null:
		return
	_room_import_running = true
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(RoomLibrary.DIR))
	var room := RoomLibrary.new_room()
	app.pickRoomFile(ProjectSettings.globalize_path(RoomLibrary.DIR.path_join(room.file)))
	var status := "picking"
	while status in ["picking", "copying"]:
		await main.get_tree().create_timer(0.5).timeout
		status = str(app.roomImportStatus())
	_room_import_running = false
	main._log("[ENV] Room import: %s" % status)
	if status == "done":
		var problem := RoomLibrary.check_glb(RoomLibrary.DIR.path_join(room.file))
		if not problem.is_empty():
			DirAccess.remove_absolute(ProjectSettings.globalize_path(RoomLibrary.DIR.path_join(room.file)))
			main.ui_controller.set_status("Room import failed: " + problem)
			return
		RoomLibrary.add(room.id, room.file, RoomLibrary.name_from_file(str(app.roomImportName())))
		sync_room_backgrounds()
		if done.is_valid():
			done.call(room.id)
		rename_room(room.id, func(): if done.is_valid(): done.call(room.id))
	elif status.begins_with("failed:"):
		main.ui_controller.set_status("Room import failed: " + status.trim_prefix("failed:"))

## Names room `id` (default: the one Background shows), typed on
## Nightfall's keyboard. `done` runs once it's renamed.
func rename_room(id: String = "", done: Callable = Callable()) -> void:
	var room := RoomLibrary.get_room(id) if not id.is_empty() else _selected_room()
	if room.is_empty():
		return
	if _room_name_prompt:
		_room_name_prompt.finish(false)
	_room_name_prompt = RoomNamePrompt.new(main, room.name, func(name: String):
		_room_name_prompt = null
		RoomLibrary.rename(room.id, name)
		sync_room_backgrounds()
		_save_setting(main._ui_bg_btn, main.background_labels[main.settings.background_mode])
		main.ui_controller.show_temporary_status("Room: %s" % name, 3.0)
		if done.is_valid():
			done.call())
	_room_name_prompt.begin()

## Deletes room `id` (default: the one Background shows). If it's showing,
## Background goes back to Black first, which frees the room.
func remove_room(id: String = "") -> void:
	var room := RoomLibrary.get_room(id) if not id.is_empty() else _selected_room()
	if room.is_empty():
		return
	if main.settings.background_room == room.id:
		main.settings.background_room = ""
		set_background(0)
	var showing := _selected_room()
	RoomLibrary.remove(room.id)
	if not showing.is_empty():
		main.settings.background_room = showing.id
	sync_room_backgrounds()
	_save_setting(main._ui_bg_btn, main.background_labels[main.settings.background_mode])
	main.ui_controller.show_temporary_status("Removed %s" % room.name, 3.0)

func apply_background(bg_mode: int):
	if "pcvr_test" in main and main.pcvr_test.is_exclusive(): return
	if not main.is_xr_active or main.settings.passthrough_enabled:
		return
	_hide_all_backgrounds()
	var room := EnvironmentManager.room_for_background(bg_mode, main.bg_names.size())
	if room == EnvironmentManager.CUSTOM:
		var chosen := _selected_room()
		if chosen.is_empty():
			room = &""
		else:
			main.environment_manager.set_custom_path(RoomLibrary.path(chosen))
	main.environment_manager.apply(room)
	if room != &"":
		main._sync_comp_background()
		return
	main.world_env.environment.background_color = Color(0, 0, 0, 1 if bg_mode == 0 else 0)
	if bg_mode > 0:
		var bg_idx = bg_mode - 1
		if bg_idx >= 0 and bg_idx < main.bg_names.size():
			var bg = main.get_node_or_null(main.bg_names[bg_idx])
			if bg:
				bg.visible = true
				bg.emitting = true
	main._sync_comp_background()

func _hide_all_backgrounds():
	for name in main.bg_names:
		var bg = main.get_node_or_null(name)
		if bg:
			bg.visible = false
			bg.emitting = false

func cycle_cursor_mode():
	set_cursor_mode((main.settings.cursor_mode + 1) % main.cursor_labels.size())

func set_cursor_mode(value: int):
	if value < 0 or value >= main.cursor_labels.size() or value == main.settings.cursor_mode: return
	main.settings.cursor_mode = value
	_save_setting(main._ui_cursor_btn, main.cursor_labels[main.settings.cursor_mode])

func cycle_steady():
	set_steady((main.settings.pointer_steady + 1) % main.pointer_steady_labels.size())

func set_steady(value: int):
	if value < 0 or value >= main.pointer_steady_labels.size() or value == main.settings.pointer_steady: return
	main.settings.pointer_steady = value
	main._reset_steady_filter()
	_save_setting(main._ui_steady_btn, main.pointer_steady_labels[main.settings.pointer_steady])

func cycle_double_click_mode():
	set_double_click_mode((main.settings.double_click_mode + 1) % main.double_click_mode_labels.size())

func set_double_click_mode(value: int):
	if value < 0 or value >= main.double_click_mode_labels.size() or value == main.settings.double_click_mode: return
	main.settings.double_click_mode = value
	_save_setting(main._ui_double_click_btn, main.double_click_mode_labels[main.settings.double_click_mode])

func is_codec_available(idx: int) -> bool:
	var client_ok = false
	var server_ok = false
	match idx:
		0:
			client_ok = main._client_codec_support.get("h264", true)
			server_ok = main._server_codec_support.get("h264", true)
		1:
			client_ok = main._client_codec_support.get("hevc", true)
			server_ok = main._server_codec_support.get("hevc", true)
		2:
			client_ok = main._client_codec_support.get("av1", true)
			server_ok = main._server_codec_support.get("av1", true)
		3:
			client_ok = main._client_codec_support.get("raw", true)
			server_ok = main._server_codec_support.get("raw", true)
		4:
			client_ok = main._client_codec_support.get("pyrowave", false)
			server_ok = main._server_codec_support.get("pyrowave", false)
	if main._server_codec_support.is_empty():
		return client_ok
	return client_ok and server_ok

func _get_available_codecs() -> PackedInt32Array:
	var result = PackedInt32Array()
	for i in range(main.codec_labels.size()):
		if is_codec_available(i):
			result.append(i)
	return result

func desktop_codec_choice() -> int:
	return VideoEncodingOptions.H264_PLUS if main.settings.codec_preference == 0 and main.settings.h264_high_bitrate else main.settings.codec_preference

func desktop_manual_bitrate() -> int:
	if main.settings.host.bitrate_mbps > 0: return main.settings.host.bitrate_mbps
	var idx: int = main.settings.host.bitrate_idx
	return int(main.bitrates[idx]) if idx >= 0 and idx < main.bitrates.size() else 0

func toggle_extended_bitrate_limits() -> void:
	main.settings.extended_bitrate_limits = not main.settings.extended_bitrate_limits
	var host = main.settings.host
	for choice in VideoEncodingOptions.CHOICES:
		var key := str(choice)
		if host.codec_bitrates.has(key): host.codec_bitrates[key] = VideoEncodingOptions.clamp_bitrate(int(host.codec_bitrates[key]), choice)
	var previous := desktop_manual_bitrate()
	var bounded := VideoEncodingOptions.clamp_bitrate(previous, desktop_codec_choice())
	if bounded != previous:
		host.bitrate_mbps = bounded
		host.bitrate_idx = -1
		_schedule_stream_restart()
	main.state_manager.save_state()
	main.ui_controller.refresh_bitrate_limits()

func normalize_desktop_encoding():
	# The earlier unrestricted slider allowed >150 Mbps on ordinary H.264.
	if main.settings.codec_preference == 0 and desktop_manual_bitrate() > VideoEncodingOptions.maximum_bitrate(VideoEncodingOptions.H264):
		main.settings.h264_high_bitrate = true
	var choice := desktop_codec_choice()
	if main.settings.host.bitrate_mbps > 0:
		main.settings.host.bitrate_mbps = VideoEncodingOptions.clamp_bitrate(main.settings.host.bitrate_mbps, choice)

func set_desktop_codec_choice(choice: int, restart_stream: bool = true):
	if not VideoEncodingOptions.CHOICES.has(choice): return
	var wire := VideoEncodingOptions.wire_index(choice)
	if not is_codec_available(wire): return
	var old := desktop_codec_choice()
	if old == choice: return
	var previous_bitrate := desktop_manual_bitrate()
	main.settings.host.codec_bitrates[str(old)] = previous_bitrate
	var selected := int(main.settings.host.codec_bitrates.get(str(choice), previous_bitrate))
	selected = VideoEncodingOptions.clamp_bitrate(selected, choice)
	main.settings.host.bitrate_mbps = selected
	main.settings.host.bitrate_idx = -1
	main.settings.h264_high_bitrate = choice == VideoEncodingOptions.H264_PLUS
	var wire_changed: bool = wire != main.settings.codec_preference
	if wire_changed:
		set_codec(wire) if restart_stream else _set_codec_without_restart(wire)
	else:
		main.state_manager.save_state()
		if restart_stream and previous_bitrate != selected: _schedule_stream_restart()
	main.ui_controller.update_codec_btn()
	main.ui_controller.update_option_btn(main._ui_bitrate_btn, bitrate_label())

func cycle_codec():
	var available = _get_available_codecs()
	if available.is_empty(): return
	var current := available.find(main.settings.codec_preference)
	set_codec(available[(current + 1) % available.size()])

func set_codec(value: int):
	if not _get_available_codecs().has(value) or value == main.settings.codec_preference: return
	main.settings.codec_preference = value
	main.ui_controller.update_codec_btn()
	# H.264's hardware-decoder dimension cap in compute_requested_resolution() is keyed
	# off codec_preference - recompute host_resolution now that it just changed, or a
	# switch to H.264 while already at (e.g.) 100% would restart still requesting the
	# uncapped resolution left over from whatever codec was active before.
	main.host_resolution = main.compute_requested_resolution()
	refresh_resolution_btn_label()
	main.state_manager.save_state()
	if main.is_streaming:
		_schedule_stream_restart()
	if main.settings.codec_preference == 4 and main.ui_controller:
		# PyroWave decode is GPU compute work; next to passthrough and AI 3D it
		# leaves AI 3D only a few updates a second.
		main.ui_controller.set_status("PyroWave: lowest latency for fast-paced 2D streaming. GPU-heavy - not recommended with AI 3D.")

func fallback_codec():
	if is_codec_available(1):
		main.settings.codec_preference = 1
	else:
		var available = _get_available_codecs()
		main.settings.codec_preference = available[0] if not available.is_empty() else 0

func cycle_sharpen_mode():
	var choices := get_sharpen_choices()
	var current_idx := choices.find(main.settings.sharpen_mode)
	set_sharpen_mode(choices[(maxi(current_idx, -1) + 1) % choices.size()])

func set_sharpen_mode(value: int):
	if not get_sharpen_choices().has(value) or value == main.settings.sharpen_mode: return
	main.settings.sharpen_mode = value
	_save_setting(main._ui_sharpen_btn, get_sharpen_label(main.settings.sharpen_mode))
	apply_filter()

func get_sharpen_choices() -> Array:
	return SettingsPlatformPolicy.sharpen_choices(
		OS.get_name(),
		main.SHARPEN_RUNTIME_NORMAL,
		main.SHARPEN_RUNTIME_QUALITY,
		main.sharpen_labels.size())

func get_sharpen_label(mode: int) -> String:
	return SettingsPlatformPolicy.sharpen_label(
		OS.get_name(),
		mode,
		main.SHARPEN_RUNTIME_NORMAL,
		main.SHARPEN_RUNTIME_QUALITY,
		main.sharpen_labels)

func cycle_brightness():
	var idx = PICTURE_BRIGHTNESS_VALUES.find(main.settings.brightness_pct)
	set_brightness(PICTURE_BRIGHTNESS_VALUES[(maxi(idx, 0) + 1) % PICTURE_BRIGHTNESS_VALUES.size()])

func set_brightness(value: int):
	if value < -20 or value > 20 or value == main.settings.brightness_pct: return
	main.settings.brightness_pct = value
	_save_setting(main._ui_brightness_btn, "%+d%%" % main.settings.brightness_pct)
	apply_filter()

func cycle_contrast():
	var idx = PICTURE_CONTRAST_VALUES.find(main.settings.contrast_pct)
	set_contrast(PICTURE_CONTRAST_VALUES[(maxi(idx, 0) + 1) % PICTURE_CONTRAST_VALUES.size()])

func set_contrast(value: int):
	if value < 50 or value > 150 or value == main.settings.contrast_pct: return
	main.settings.contrast_pct = value
	_save_setting(main._ui_contrast_btn, "%d%%" % main.settings.contrast_pct)
	apply_filter()

func cycle_gamma():
	var idx = PICTURE_GAMMA_VALUES.find(main.settings.gamma_pct)
	set_gamma(PICTURE_GAMMA_VALUES[(maxi(idx, 0) + 1) % PICTURE_GAMMA_VALUES.size()])

func set_gamma(value: int):
	if value < 50 or value > 150 or value == main.settings.gamma_pct: return
	main.settings.gamma_pct = value
	_save_setting(main._ui_gamma_btn, "%d%%" % main.settings.gamma_pct)
	apply_filter()

func cycle_ambient_mode():
	set_ambient_mode((main.settings.ambient_mode + 1) % main.ambient_mode_labels.size())

func set_ambient_mode(value: int):
	if value < 0 or value >= main.ambient_mode_labels.size() or value == main.settings.ambient_mode: return
	main.settings.ambient_mode = value
	_save_setting(main._ui_ambient_btn, main.ambient_mode_labels[main.settings.ambient_mode])
	main.comp.apply_ambient_settings()
	main.ui_controller.update_ambient_btn_state()

func cycle_ambient_color():
	set_ambient_color((main.settings.ambient_color + 1) % main.ambient_color_labels.size())

func set_ambient_color(value: int):
	if main.settings.ambient_mode != 1: return
	if value < 0 or value >= main.ambient_color_labels.size() or value == main.settings.ambient_color: return
	main.settings.ambient_color = value
	_save_setting(main._ui_ambient_color_btn, main.ambient_color_labels[main.settings.ambient_color])
	main.comp.apply_ambient_settings()
	main.ui_controller.update_ambient_btn_state()

func toggle_grip_scroll():
	main.settings.grip_scroll_enabled = not main.settings.grip_scroll_enabled
	_save_setting(main._ui_grip_scroll_btn, "On" if main.settings.grip_scroll_enabled else "Off")

func toggle_button_guide():
	main.settings.button_guide_enabled = not main.settings.button_guide_enabled
	_save_setting(main._ui_button_guide_btn, "On" if main.settings.button_guide_enabled else "Off")

func toggle_controller_models():
	main.settings.controller_models_enabled = not main.settings.controller_models_enabled
	main.apply_controller_models_setting()
	_save_setting(main._ui_controller_models_btn, "On" if main.settings.controller_models_enabled else "Off")

func toggle_mouse_follows_pointer():
	main.settings.mouse_follows_pointer = not main.settings.mouse_follows_pointer
	_save_setting(main._ui_mouse_follows_btn, "On" if main.settings.mouse_follows_pointer else "Off")

func cycle_auto_reconnect():
	main.settings.auto_reconnect_enabled = not main.settings.auto_reconnect_enabled
	if main.stream_backend and main.stream_backend._v2:
		main.stream_backend._v2.set_auto_reconnect(main.settings.auto_reconnect_enabled)
	_save_setting(main._ui_reconnect_btn, "On" if main.settings.auto_reconnect_enabled else "Off")

func set_language(code: String):
	main.settings.language = code
	apply_language()
	main.state_manager.save_state()

# Applies the saved language (or the OS language when none was chosen) and
# refreshes text that was composed before the change.
func apply_language():
	Localization.apply(Localization.resolve_language(main.settings.language))
	if main.ui_controller:
		main.ui_controller.retranslate()
	if main.welcome_screen:
		main.welcome_screen.retranslate()

func cycle_quick_start():
	main.settings.quick_start_enabled = not main.settings.quick_start_enabled
	_save_setting(main._ui_quick_start_btn, "On" if main.settings.quick_start_enabled else "Off")

# Multipath (second network) is chosen at launch, so a live stream restarts.
func toggle_multipath():
	main.settings.multipath_enabled = not main.settings.multipath_enabled
	_save_setting(main._ui_multipath_btn, "Auto" if main.settings.multipath_enabled else "Off")
	if main.is_streaming:
		_schedule_stream_restart()

# HDR is negotiated at launch (10-bit codec + hdrMode), so a live stream
# restarts to pick it up, the same as a codec change.
func toggle_hdr():
	main.settings.hdr_enabled = not main.settings.hdr_enabled
	_save_setting(main._ui_hdr_btn, "On" if main.settings.hdr_enabled else "Off")
	if main.is_streaming:
		_schedule_stream_restart()

# Meteor's keys are remembered per host (MeteorClient.check_key()); this
# lets a reinstalled Meteor be trusted again.
func forget_meteor_keys():
	MeteorClient.forget_keys()
	main._log("[METEOR] Forgot the remembered Meteor keys")
	main.ui_controller.show_temporary_status("Meteor keys forgotten", 2.0)

# The headset microphone to Nightfall Meteor (MeteorMicrophone). Turning it on
# asks for the microphone permission the first time.
## False while streaming from a PC that offers no microphone.
func microphone_available() -> bool:
	return not main.is_streaming or main.stream_manager == null or not main.stream_manager.meteor_mic_info().is_empty()

func toggle_microphone():
	if main.settings.microphone_enabled:
		_set_microphone(false)
		return
	if not MeteorMicrophone.is_supported():
		main.ui_controller.show_temporary_status("Microphone unavailable", 2.0)
		return
	# Without an offer there is nothing to send to, and Android's permission dialog
	# would pause the app in the middle of the stream (#124).
	if not microphone_available():
		main._log("[METEOR-MIC] Not turned on: this PC offers no microphone (Meteor not running, or it couldn't make the device)")
		# A toast: Advanced Settings and the grab bar don't show the status line.
		main.composition_toast.show("This PC has no Nightfall microphone.\nCheck that Meteor is running.", main.xr_camera, 4.0)
		return
	main.meteor_microphone.request_permission(func(granted: bool) -> void:
		if granted:
			_set_microphone(true)
		else:
			main._log("[METEOR-MIC] Microphone permission denied")
			main.ui_controller.show_temporary_status("Microphone permission denied", 2.0))

func _set_microphone(enabled: bool) -> void:
	main.settings.microphone_enabled = enabled
	_save_setting(main._ui_microphone_btn, "On" if enabled else "Off")

func cycle_audio_boost():
	var values: Array = SettingsPersistence.AUDIO_BOOST_VALUES
	var idx = values.find(main.settings.audio_boost_db)
	set_audio_boost(values[(maxi(idx, 0) + 1) % values.size()])

func set_audio_boost(value: int):
	if value < 0 or value > 24 or value == main.settings.audio_boost_db: return
	main.settings.audio_boost_db = value
	_save_setting(main._ui_audio_boost_btn, get_audio_boost_label())
	apply_audio_boost()

func get_audio_boost_label() -> String:
	return "Normal" if main.settings.audio_boost_db == 0 else "+%d dB" % main.settings.audio_boost_db

func get_audio_output_label() -> String:
	return "AudioTrack" if main.settings.android_audio_output == 1 else "Native"

func cycle_audio_output():
	set_audio_output(1 - main.settings.android_audio_output)

func set_audio_output(value: int):
	if OS.get_name() != "Android" or value not in [0, 1] or value == main.settings.android_audio_output: return
	main.settings.android_audio_output = value
	_save_setting(main._ui_audio_output_btn, get_audio_output_label())
	apply_audio_boost()
	if main.is_streaming:
		_schedule_stream_restart()

func get_surround_label() -> String:
	var idx := SettingsPersistence.SURROUND_CHANNELS.find(main.settings.surround_channels)
	return SettingsPersistence.SURROUND_LABELS[maxi(idx, 0)]

func cycle_surround():
	var values: Array = SettingsPersistence.SURROUND_CHANNELS
	set_surround(values[(maxi(values.find(main.settings.surround_channels), 0) + 1) % values.size()])

func set_surround(value: int):
	if value not in SettingsPersistence.SURROUND_CHANNELS or value == main.settings.surround_channels: return
	main.settings.surround_channels = value
	_save_setting(main._ui_surround_btn, get_surround_label())
	# The host agrees the channel layout when the stream starts.
	if main.is_streaming:
		_schedule_stream_restart()

## Each frame while streaming: tell the audio where the screen is, so 5.1/7.1
## speakers stay at the screen as the head turns.
func process_surround() -> void:
	if main.settings.surround_channels == 2 or not main.is_xr_active:
		return
	if not (main.stream_backend and main.stream_backend._v2) or not main.primary_screen or not main.xr_camera:
		return
	var audio = main.stream_backend._v2.get_audio_renderer()
	if audio and audio.has_method("set_screen_azimuth"):
		audio.set_screen_azimuth(VirtualSurroundMath.screen_azimuth(main.xr_camera.global_transform, main.primary_screen.global_position))

func apply_audio_boost():
	if not (main.stream_backend and main.stream_backend._v2):
		return
	var audio = main.stream_backend._v2.get_audio_renderer()
	if audio:
		audio.set_volume_boost_db(float(main.settings.audio_boost_db))
		# Meteor's "Audio plays on: PC" streams with the PC playing; the
		# headset stays silent. Older native builds lack set_muted.
		if audio.has_method("set_muted") and main.stream_manager:
			audio.set_muted(main.stream_manager.audio_muted())
		if OS.get_name() == "Android" and audio.has_method("set_android_output"):
			audio.set_android_output(main.settings.android_audio_output)

# USB Link (docs/plans/active/usb-link-streaming.md) - requests Horizon OS
# 2.5+'s TRANSPORT_USB network so streaming can use the USB-C cable instead
# of Wi-Fi. _usb_link_bridge() returns a fresh, stateless proxy each call,
# same convention as MdnsBrowser's own ad-hoc ClassDB.instantiate() use - the
# real state lives in Java's static UsbLinkManager singleton regardless of
# how many of these wrapper instances exist.
func _usb_link_bridge() -> Object:
	if not ClassDB.class_exists("UsbLinkBridge"):
		return null
	return ClassDB.instantiate("UsbLinkBridge")

func usb_link_supported() -> bool:
	var bridge = _usb_link_bridge()
	return bridge != null and bridge.is_supported()

# Called after loading persisted state - a saved "on" has to actually
# re-request the link, not just redraw the button label as "On" (unlike a
# plain cosmetic setting, this one does something only while an underlying
# system request is live, and that request does not survive a process
# restart on its own).
func apply_usb_link():
	if not main.settings.usb_link_enabled:
		return
	var bridge = _usb_link_bridge()
	if bridge == null or not bridge.is_supported():
		main.settings.usb_link_enabled = false
		return
	var started: bool = bridge.start()
	if main._ui_usb_link_btn:
		main.ui_controller.update_option_btn(main._ui_usb_link_btn, "Requesting..." if started else "Failed")
	main._log("[USB LINK] Re-requested on load: %s" % ("ok" if started else "failed"))

func toggle_usb_link():
	main._log("[USB LINK] toggle pressed, class_exists=%s" % ClassDB.class_exists("UsbLinkBridge"))
	var bridge = _usb_link_bridge()
	if bridge == null:
		main._log("[USB LINK] bridge instantiate failed")
		return
	var supported: bool = bridge.is_supported()
	main._log("[USB LINK] bridge.is_supported()=%s" % supported)
	if not supported:
		return
	main.settings.usb_link_enabled = not main.settings.usb_link_enabled
	if main.settings.usb_link_enabled:
		var started: bool = bridge.start()
		_save_setting(main._ui_usb_link_btn, "Requesting..." if started else "Failed")
		main._log("[USB LINK] Requested: %s" % ("ok" if started else "failed"))
	else:
		bridge.stop()
		_save_setting(main._ui_usb_link_btn, "Off")
		main._log("[USB LINK] Released")

# Polled once a second (own timer, deliberately NOT main.gd's telemetry
# frame_sample - that one only ever fires while is_streaming, which would
# leave this stuck on "Requesting..." at the welcome screen forever, exactly
# the bug this replaced) while the setting is on, so the button label
# actually reflects link state - start() only means "requested", not "up"
# (the link comes up asynchronously, same reason the reference PR's own UI
# has to react to a callback rather than show success immediately).
var _usb_link_poll_elapsed: float = 0.0

func poll_usb_link_status(delta: float):
	if not main.settings.usb_link_enabled or not main._ui_usb_link_btn:
		return
	_usb_link_poll_elapsed += delta
	if _usb_link_poll_elapsed < 1.0:
		return
	_usb_link_poll_elapsed = 0.0
	var bridge = _usb_link_bridge()
	if bridge == null:
		return
	var up: bool = bridge.is_up()
	var label = "Up" if up else "Requesting..."
	if main._ui_usb_link_btn.get_meta(UIController.OPTION_VALUE_META, "") != label:
		main.ui_controller.update_option_btn(main._ui_usb_link_btn, label)
	if up and not _usb_link_was_up:
		_learn_usb_addresses()
	_usb_link_was_up = up
	if up:
		_maybe_return_to_usb_link()

var _usb_link_was_up := false
const USB_SEARCH_ATTEMPTS := 3
const USB_SEARCH_RETRY_SEC := 5.0

# Streams use the cable only for hosts with a saved usb_address, which used
# to be learned only by pairing over the cable: a PC paired over Wi-Fi kept
# streaming over Wi-Fi while USB Link said "Up" (Rush_iam). When the link
# comes up, find saved hosts on it by their unique ID and save the address.
func _learn_usb_addresses() -> void:
	var iface: String = main.stream_manager._usb_link_iface()
	var cm = main.stream_backend.get_computer_manager()
	var config = main.stream_backend.get_config_manager()
	if iface.is_empty() or cm == null or config == null:
		return
	var found: Array = []
	# Right as the link comes up the PC's end isn't ready yet, and the first
	# search finds nothing (seen on Linux); try again before saying so.
	for attempt in USB_SEARCH_ATTEMPTS:
		if attempt > 0:
			await main.get_tree().create_timer(USB_SEARCH_RETRY_SEC).timeout
			if not _usb_link_was_up or not main.settings.usb_link_enabled:
				return
		var thread := Thread.new()
		thread.start(func(): found.append_array(main.stream_backend.browse_mdns_usb(iface, 3.0)))
		while thread.is_alive():
			await main.get_tree().create_timer(0.1).timeout
		thread.wait_to_finish()
		if not found.is_empty():
			break
	if found.is_empty() and not main.stream_backend.get_hosts().is_empty():
		# A host listening on IPv4 only isn't seen on the cable at all; streams
		# then quietly stay on Wi-Fi while the button says "Up" (Reddit, 0.9.2).
		main._log("[USB] No PC found on USB Link")
		_show_usb_link_problem(USB_LINK_NO_PC)
	for usb_host in found:
		var ip: String = usb_host.get("ip", "")
		if ip.is_empty():
			continue
		cm.connect_to_computer(ip, int(usb_host.get("port", main.DEFAULT_PAIR_PORT)), func(result: Dictionary):
			if result.get("status", "") != "online":
				# Seen on the cable (its mDNS reached us) but its web server
				# doesn't answer there.
				_usb_host_silent(ip, int(usb_host.get("port", main.DEFAULT_PAIR_PORT)))
				return
			var host_id := usb_host_to_update(main.stream_backend.get_hosts(), ip, str(result.get("uniqueid", "")))
			if host_id >= 0:
				config.update_host(host_id, {"usb_address": ip})
				main._log("[USB] Learned USB Link address %s for host %d" % [ip, host_id])
				main.ui_controller.show_temporary_status("USB Link: PC found on the cable", 3.0))

# A host that doesn't answer on the cable (listening on IPv4 only) still
# streams there through Meteor, whose proxy listens on IPv6: only warn when
# Meteor isn't there either. Pairing over the cable still needs the host on
# IPv6, and says so if it fails (StreamManager.pair_failure_message).
func _usb_host_silent(ip: String, http_port: int) -> void:
	var meteor: Dictionary = await MeteorClient.probe(main, ip, http_port - 5)
	if not meteor.is_empty():
		main._log("[USB] %s: the host doesn't answer on USB Link, but Meteor does; streaming through Meteor" % ip)
		return
	main._log("[USB] %s advertises on USB Link but doesn't answer there" % ip)
	_show_usb_link_problem(USB_LINK_NO_ANSWER)

const USB_LINK_FIX := "The host must listen on IPv6: set address_family = both in its config and restart it. On Windows, also allow the host through the firewall on Public networks."
const USB_LINK_NO_PC := "USB Link is up, but no PC was found on the cable. " + USB_LINK_FIX
const USB_LINK_NO_ANSWER := "USB Link is up, but the PC doesn't answer over the cable. " + USB_LINK_FIX

## The menu's status line can't be seen from the welcome screens, so say it on both.
func _show_usb_link_problem(text: String) -> void:
	main.ui_controller.set_status(text)
	if main.welcome_screen:
		main.welcome_screen.show_notice(text)

## Whether USB Link is on and its network is up.
func usb_link_up() -> bool:
	if not main.settings.usb_link_enabled:
		return false
	var bridge = _usb_link_bridge()
	return bridge != null and bridge.is_up()

## What to add to a failed connection when USB Link is up but `host` was never
## found on the cable, so the attempt went over a network that may be off.
func usb_link_hint(host: Dictionary) -> String:
	if not main.settings.usb_link_enabled:
		return ""
	var bridge = _usb_link_bridge()
	return usb_link_hint_for(bridge != null and bridge.is_up(), str(host.get("usb_address", "")))

static func usb_link_hint_for(link_up: bool, usb_address: String) -> String:
	if not link_up or not usb_address.is_empty():
		return ""
	return "This PC wasn't found on USB Link, so Nightfall tried the network. " + USB_LINK_FIX

## The saved host that `unique_id` identifies, if its USB address isn't `ip`
## yet; -1 otherwise.
static func usb_host_to_update(hosts: Array, ip: String, unique_id: String) -> int:
	if unique_id.is_empty():
		return -1
	for host in hosts:
		if str(host.get("server_unique_id", "")) == unique_id:
			return -1 if str(host.get("usb_address", "")) == ip else int(host.get("id", -1))
	return -1

var _usb_return_probe_in_flight: bool = false
var _usb_return_last_probe_ms: int = 0

# A stream that fell back to the network when the cable was pulled moves back
# onto USB Link once the host answers over it again (the link coming up on the
# headset doesn't mean the PC side is configured yet, so probe, don't assume).
func _maybe_return_to_usb_link():
	if not main.is_streaming or _restart_pending or _usb_return_probe_in_flight:
		return
	if main.session_lifecycle.phase != SessionLifecycle.Phase.STREAMING:
		return
	if main.stream_manager.connection_label() == "USB Link":
		return
	var host: Dictionary = {}
	for h in main.stream_backend.get_hosts():
		if h.get("id") == main.current_host_id:
			host = h
			break
	var usb_address: String = host.get("usb_address", "")
	if usb_address.is_empty():
		return
	var now := Time.get_ticks_msec()
	if now - _usb_return_last_probe_ms < 5000:
		return
	_usb_return_last_probe_ms = now
	var cm = main.stream_backend.get_computer_manager()
	if cm == null:
		return
	_usb_return_probe_in_flight = true
	var expected_id: String = host.get("server_unique_id", "")
	cm.connect_to_computer(usb_address, int(host.get("http_port", main.DEFAULT_PAIR_PORT)), func(result: Dictionary):
		_usb_return_probe_in_flight = false
		if result.get("status", "") != "online":
			return
		if not expected_id.is_empty() and result.get("uniqueid", "") != expected_id:
			return
		if not main.is_streaming or main.stream_manager.connection_label() == "USB Link":
			return
		main._log("[USB LINK] Host reachable over USB again - moving stream back onto it")
		_schedule_stream_restart()
	)

func cycle_idle_timeout():
	var idx = idle_values.find(main.settings.idle_timeout_min)
	idx = (idx + 1) % idle_values.size()
	set_idle_timeout(idle_values[idx])

func set_idle_timeout(value: int):
	var idx := idle_values.find(value)
	if idx < 0 or value == main.settings.idle_timeout_min: return
	main.settings.idle_timeout_min = value
	_save_setting(main._ui_idle_btn, idle_labels[idx])

func toggle_host_cursor():
	if not main._host_cursor_toggle_supported or not main.is_streaming:
		return
	var target = not main.host_cursor_visible
	main.stream_backend.set_cursor_visible(main.current_host_id, target, func(response: Dictionary):
		if response.get("status", "") == "success":
			main.host_cursor_visible = response.get("visible", target)
			main.ui_controller.update_host_cursor_btn_state()
	)

func apply_filter():
	if not main.is_xr_active:
		return
	# The standalone Blur control was removed. Keep the legacy shader uniform
	# neutral; its neighbourhood taps remain available only for shader-sharpen
	# fallback on runtimes without compositor sharpening.
	var filter_val = 0
	var runtime_sharpen_requested = main.settings.sharpen_mode >= main.SHARPEN_RUNTIME_NORMAL
	var runtime_sharpen_active = main.comp.apply_compositor_sharpen(main.settings.sharpen_mode) if main.comp else false
	# Retain an application-shader fallback for desktop, stock Godot templates,
	# and runtimes that do not advertise XR_FB_composition_layer_settings.
	var sharp_val: float
	if runtime_sharpen_requested:
		sharp_val = 0.0 if runtime_sharpen_active else (0.5 if main.settings.sharpen_mode == main.SHARPEN_RUNTIME_NORMAL else 1.0)
	else:
		sharp_val = float(main.settings.sharpen_mode) * 0.5
	# Picture tab (2026-08-31) - percent state -> shader-unit conversion
	# lives here, shaders themselves stay unit-agnostic (0.0/1.0/1.0
	# neutral defaults).
	var brightness_val = main.settings.brightness_pct / 100.0
	var contrast_val = main.settings.contrast_pct / 100.0
	var gamma_val = main.settings.gamma_pct / 100.0
	var picture_adjusted = main.settings.brightness_pct != 0 or main.settings.contrast_pct != 100 or main.settings.gamma_pct != 100
	# Keep pow() and the three grading uniforms out of the default mesh and
	# composition shader programs. Shader swaps only occur when crossing the
	# neutral/adjusted boundary, not for every value within that state.
	if not _stereo_sdr_shader:
		_stereo_sdr_shader = load("res://src/shaders/stereo_screen.gdshader")
	if not _stereo_picture_shader:
		_stereo_picture_shader = load("res://src/shaders/stereo_screen_picture.gdshader")
	var mat = main.screen_mesh.material_override
	if mat and mat is ShaderMaterial:
		var desired_shader = _stereo_picture_shader if picture_adjusted else _stereo_sdr_shader
		if mat.shader != desired_shader:
			mat.shader = desired_shader
		mat.set_shader_parameter("filter_mode", filter_val)
		mat.set_shader_parameter("sharpen", sharp_val)
		mat.set_shader_parameter("blur_scale", main.get_blur_scale(main.primary_screen))
		mat.set_shader_parameter("brightness", brightness_val)
		mat.set_shader_parameter("contrast", contrast_val)
		mat.set_shader_parameter("gamma", gamma_val)
	main.comp.refresh_picture_shader_state()
	for s in main.screens:
		for cm in main.comp.get_shader_mats(s):
			if cm:
				cm.set_shader_parameter("filter_mode", filter_val)
				cm.set_shader_parameter("sharpen", sharp_val)
				cm.set_shader_parameter("blur_scale", main.get_blur_scale(s))
				cm.set_shader_parameter("brightness", brightness_val)
				cm.set_shader_parameter("contrast", contrast_val)
				cm.set_shader_parameter("gamma", gamma_val)

func effective_stream_fps() -> int:
	return pcvr_timing.effective_fps(main.settings.host.stream_fps)

func pcvr_timing_active() -> bool:
	return pcvr_timing.active

func prepare_pcvr_timing(fps: int) -> bool:
	if not begin_pcvr_timing(fps): return false
	if _pcvr_wait_for_desktop:
		var deadline := Time.get_ticks_msec() + 12000
		while pcvr_timing.active and not pcvr_desktop_timing_ready():
			if Time.get_ticks_msec() >= deadline: return false
			await main.get_tree().process_frame
	else:
		if not await apply_display_refresh_rate(): return false
	if not pcvr_timing.active: return false
	var interface = XRServer.find_interface("OpenXR")
	return interface != null and absf(interface.get_display_refresh_rate() - pcvr_timing.display_hz) < 0.6

func begin_pcvr_timing(fps: int) -> bool:
	var interface = XRServer.find_interface("OpenXR")
	if not interface: return false
	if not pcvr_timing.begin(fps, interface.get_display_refresh_rate()): return false
	_refresh_request_seq += 1 # Retire any older asynchronous display request.
	_pcvr_previous_render_cap = Engine.max_fps
	Engine.max_fps = int(ceil(pcvr_timing.display_hz))
	main.display_refresh_rate = pcvr_timing.display_hz
	_pcvr_wait_for_desktop = main.is_streaming and (main.settings.host.stream_fps != fps or absf(interface.get_display_refresh_rate() - pcvr_timing.display_hz) >= 0.6)
	refresh_pcvr_timing_ui()
	main._log("[PCVR-TIMING] Override desktop video=%dfps display=%.0fHz; saved desktop=%dfps" % [fps, pcvr_timing.display_hz, main.settings.host.stream_fps])
	if _pcvr_wait_for_desktop: _schedule_stream_restart(0.0)
	return true

func pcvr_desktop_timing_ready() -> bool:
	return not _pcvr_wait_for_desktop or (not _restart_pending and main.is_streaming and main.session_lifecycle.phase == SessionLifecycle.Phase.STREAMING)

func end_pcvr_timing() -> void:
	if not pcvr_timing.active: return
	var restart: bool = main.is_streaming and effective_stream_fps() != main.settings.host.stream_fps
	pcvr_timing.end()
	_refresh_request_seq += 1
	Engine.max_fps = _pcvr_previous_render_cap
	_pcvr_wait_for_desktop = false
	refresh_pcvr_timing_ui()
	main._log("[PCVR-TIMING] Restoring desktop preference %dfps" % main.settings.host.stream_fps)
	if restart:
		_schedule_stream_restart(0.0)
	else:
		apply_display_refresh_rate()

func refresh_pcvr_timing_ui() -> void:
	if not main._ui_fps_btn: return
	main._ui_fps_btn.disabled = pcvr_timing.active
	main.ui_controller.update_option_btn(main._ui_fps_btn, "%d%s" % [effective_stream_fps(), " (PCVR)" if pcvr_timing.active else ""])
	main._ui_fps_btn.set_meta(&"nightfall_tooltip", "Controlled by PCVR while active. Your desktop preference is restored on exit." if pcvr_timing.active else "Choose the stream frame rate and matching headset refresh rate.")

func apply_display_refresh_rate() -> bool:
	if not main.is_xr_active:
		return false
	var interface = XRServer.find_interface("OpenXR")
	if not interface:
		return false
	_refresh_request_seq += 1
	var request_seq = _refresh_request_seq
	var stream_fps := effective_stream_fps()
	var target_hz: float = float(stream_fps)
	match stream_fps:
		30: target_hz = 90.0
		# 2026-08-29: testing 120Hz again now that stereo rendering is
		# projectionless (no more per-eye mesh reprojection cost) - this was
		# 72.0 since 1132efd (2026-06-12), when 120Hz was too expensive for
		# the old mesh-projection render path and caused stutter. Revert to
		# 72.0 if that's still true here.
		60: target_hz = 120.0
	if pcvr_timing.active: target_hz = pcvr_timing.display_hz
	var available = interface.get_available_display_refresh_rates()
	Engine.max_fps = int(ceil(pcvr_timing.display_hz)) if pcvr_timing.active else stream_fps
	if available.is_empty():
		main._log("[REFRESH] No available refresh rates reported")
		main.display_refresh_rate = target_hz
		return false
	available.sort()
	var current_hz: float = interface.get_display_refresh_rate()
	main._log("[REFRESH] Runtime rates=%s current=%.0fHz target=%.0fHz" % [str(available), current_hz, target_hz])

	# Preserve an exact current rate. Otherwise request every Quest 3 extended
	# target through the standard API up to the documented 207 Hz maximum;
	# verification below selects a reported fallback if the runtime rejects it.
	var target_already_active := absf(current_hz - target_hz) < 0.6
	var best: float = 0.0
	if target_already_active:
		best = current_hz
	elif main.device_is_quest3 and target_hz > 120.0 and target_hz <= QUEST3_REFRESH_REQUEST_MAX:
		# Meta deprecated the enumeration API; HorizonOS still returns only
		# legacy presets even though Quest 3 accepts arbitrary integer rates.
		# Request the unlisted rate directly, then verify it and fall back to
		# the reported list on older/currently-limited runtime versions.
		interface.set_display_refresh_rate(target_hz)
		await main.get_tree().create_timer(REFRESH_SURFACE_SETTLE_SEC).timeout
		if request_seq != _refresh_request_seq:
			return false
		var applied_hz: float = interface.get_display_refresh_rate()
		if absf(applied_hz - target_hz) < 0.6:
			best = applied_hz
		else:
			best = _reported_refresh_fallback(available, target_hz)
			interface.set_display_refresh_rate(best)
			main._log("[REFRESH] Quest 3 rejected unlisted %.0fHz (actual %.0fHz); using reported %.0fHz" % [target_hz, applied_hz, best])
			await main.get_tree().create_timer(REFRESH_SURFACE_SETTLE_SEC).timeout
			if request_seq != _refresh_request_seq:
				return false
	else:
		best = _reported_refresh_fallback(available, target_hz)
		interface.set_display_refresh_rate(best)
		await main.get_tree().create_timer(REFRESH_SURFACE_SETTLE_SEC).timeout
		if request_seq != _refresh_request_seq:
			return false
	# Always report what the runtime says it actually applied. This matters on
	# desktop OpenXR runtimes such as WiVRN, where accepting a request and
	# presenting at that rate are separate concerns.
	var applied_hz: float = interface.get_display_refresh_rate()
	if applied_hz > 0.0:
		if absf(applied_hz - best) >= 0.6:
			main._log("[REFRESH] Runtime reported %.0fHz after requesting %.0fHz" % [applied_hz, best])
		best = applied_hz
	main.display_refresh_rate = best
	# 2026-08-29: capping render fps to the stream's own fps again (was
	# uncapped since 8ffa8fe, 2026-05-05, "remove 60fps cap causing Quest ASW
	# reprojection blur") - testing whether that ASW blur was a symptom of
	# the old mesh-projection render path specifically, now that rendering
	# is projectionless. Revert to 0 (uncapped) if the blur is still there.
	if pcvr_timing.active:
		main._log("[PCVR-TIMING] Display %.0fHz; desktop video %dfps; app cap %d" % [best, stream_fps, Engine.max_fps])
	elif target_already_active:
		main._log("[REFRESH] Preserved active %.0fHz for %dfps, capped render to %dfps" % [best, main.settings.host.stream_fps, main.settings.host.stream_fps])
	elif absf(best - target_hz) < 0.6:
		main._log("[REFRESH] Set headset to %.0fHz for %dfps, capped render to %dfps" % [best, main.settings.host.stream_fps, main.settings.host.stream_fps])
	else:
		main._log("[REFRESH] %.0fHz unavailable; fell back to reported %.0fHz for %dfps stream, capped render to %dfps" % [target_hz, best, main.settings.host.stream_fps, main.settings.host.stream_fps])
		if best + 0.6 < target_hz:
			_check_steamvr_refresh_pref(target_hz)
	return true

# SteamVR on Linux only offers the per-app stored rate (72 Hz by default) to an
# app not launched through Steam; store the wanted rate once when none is set.
func _check_steamvr_refresh_pref(target_hz: float) -> void:
	if _steamvr_refresh_pref_checked or OS.get_name() != "Linux":
		return
	if main.has_method("_xr_runtime_is_steamvr") and not main._xr_runtime_is_steamvr():
		return
	_steamvr_refresh_pref_checked = true
	WorkerThreadPool.add_task(func():
		var result := SteamVRRefreshPref.ensure(target_hz)
		main.call_deferred("_log", "[REFRESH] " + result))

func _reported_refresh_fallback(available: Array, target_hz: float) -> float:
	var best := 0.0
	for rate in available:
		if rate >= target_hz and (best == 0.0 or rate < best):
			best = rate
	if best == 0.0:
		best = available[available.size() - 1]
	# Changing the OpenXR display rate tears down/recreates runtime-owned
	# surfaces on Quest, which can race a stream restart's just-rebuilt native
	# and Godot GLES resources. That protection now lives in the caller,
	# apply_display_refresh_rate()'s target_already_active check above (computed
	# once, before either set_display_refresh_rate() call site) - this helper
	# only computes which rate to fall back to, it doesn't apply anything.
	return best

func cycle_fps():
	set_stream_fps(next_fps_rate(main.settings.host.stream_fps, main.settings.high_refresh_rates))

func set_stream_fps(value: int):
	if pcvr_timing.active: return
	if not STREAM_FPS_RATES.has(value) or (value >= HIGH_REFRESH_MIN and not main.settings.high_refresh_rates): return
	if value == main.settings.host.stream_fps: return
	main.settings.host.stream_fps = value
	_save_setting(main._ui_fps_btn, "%d" % main.settings.host.stream_fps)
	if main.is_streaming:
		# A resume would keep a Default virtual monitor at the old fps's rate.
		var sources = main.get("screen_sources")
		if sources != null and sources.refresh_follows_stream_fps(): _monitor_relaunch_required = true
		_schedule_stream_restart()
	else:
		_schedule_display_refresh()

# 200 and 207 Hz glitch some headsets; they're offered only when Settings >
# High Refresh Rates is on.
const HIGH_REFRESH_MIN := 200

static func next_fps_rate(current: int, high_refresh_rates: bool) -> int:
	var rates := STREAM_FPS_RATES.filter(func(rate): return high_refresh_rates or rate < HIGH_REFRESH_MIN)
	var idx := rates.find(current)
	if idx < 0:
		# A hidden rate, or one no longer offered: continue from the next lower one.
		idx = rates.size() - 1
		for i in rates.size():
			if rates[i] > current:
				idx = i - 1
				break
	return rates[(idx + 1) % rates.size()]

var _display_refresh_seq := 0

# Apply the headset rate only once cycling stops, so stepping from 90 to 72 Hz
# doesn't switch the display through every rate between (Rush_iam: 207 Hz
# glitched the headset on the way past).
func _schedule_display_refresh():
	_display_refresh_seq += 1
	var my_seq := _display_refresh_seq
	await main.get_tree().create_timer(0.8).timeout
	if _display_refresh_seq == my_seq and not main.is_streaming:
		apply_display_refresh_rate()

func cycle_passthrough_fade():
	set_passthrough_fade(PassthroughFade.next_fade(main.settings.passthrough_fade_pct))

func set_passthrough_fade(value: int):
	if value < 0 or value > 100 or value == main.settings.passthrough_fade_pct: return
	main.settings.passthrough_fade_pct = value
	if main.settings.passthrough_enabled:
		apply_passthrough(true)
	_save_setting(main._ui_pt_fade_btn, PassthroughFade.label(main.settings.passthrough_fade_pct))

func toggle_high_refresh_rates():
	main.settings.high_refresh_rates = not main.settings.high_refresh_rates
	_save_setting(main._ui_high_refresh_btn, "On" if main.settings.high_refresh_rates else "Off")

func cycle_resolution():
	if main.settings.host.is_polaris_host:
		var opts = main.compute_resolution_options()
		# opts[0] is always the current max (see compute_resolution_options()) - find by
		# value for everything else, but treat "currently at-or-past the max" as being
		# at slot 0 rather than falling through to opts.find()'s -1-not-found case,
		# which used to skip straight past MAX to the second entry on the very next
		# click after a codec/monitor change made the old selection unreachable.
		var idx = 0 if main.settings.host.resolution_scale_pct >= opts[0] else opts.find(main.settings.host.resolution_scale_pct)
		main.settings.host.resolution_scale_pct = opts[(maxi(idx, 0) + 1) % opts.size()]
	else:
		main.settings.host.resolution_idx = (main.settings.host.resolution_idx + 1) % main.resolutions.size()
	_commit_resolution_selection()

func set_default_resolution(index: int):
	if index < 0 or index >= main.resolutions.size(): return
	if main.settings.host.default_resolution_selected and index == main.settings.host.resolution_idx: return
	main.settings.host.resolution_idx = index
	main.settings.host.default_resolution_selected = true
	_commit_resolution_selection()

func set_resolution(value: int, scaled: bool):
	if scaled != main.settings.host.is_polaris_host: return
	if scaled:
		if not main.compute_resolution_options().has(value) or value == main.settings.host.resolution_scale_pct: return
		main.settings.host.resolution_scale_pct = value
	else:
		if value < 0 or value >= main.resolutions.size() or value == main.settings.host.resolution_idx: return
		main.settings.host.resolution_idx = value
	_commit_resolution_selection()

func _commit_resolution_selection():
	main.host_resolution = main.compute_requested_resolution()
	_save_setting(main._ui_res_btn, _resolution_btn_label())
	_schedule_stream_restart()

# The MAX ceiling (compute_resolution_options()[0]) depends on codec_preference
# and native_resolution, both of which can change without the user ever
# touching the resolution button itself (codec cycling, monitors being
# added/removed, the host's real desktop turning out a different size than
# assumed) - call this after any of those to keep the button's label honest
# instead of showing a stale percentage that no longer matches what's actually
# being requested.
func refresh_resolution_btn_label():
	if main._ui_res_btn:
		main.ui_controller.update_option_btn(main._ui_res_btn, _resolution_btn_label())

func _resolution_btn_label() -> String:
	if main.settings.host.default_resolution_selected or not main.settings.host.is_polaris_host:
		var selected: Vector2i = main.resolutions[main.settings.host.resolution_idx]
		return "%dx%d" % [selected.x, selected.y]
	var opts = main.compute_resolution_options()
	# Show the actual resulting pixel dimensions, not just an abstract
	# percentage - a bare "%" doesn't tell you what you're really getting once
	# any of compute_requested_resolution()'s caps are in play (which is
	# exactly the case whenever this shows "MAX"). No parens/space between
	# the two - this has to fit the same 250px/26pt budget every other
	# option button uses (2026-08-18: this used to get its own wider button
	# + smaller font instead of fitting the shared size, which looked
	# inconsistent next to the rest of the row).
	var res = main.compute_requested_resolution()
	var dims = "%dx%d" % [res.x, res.y]
	if main.settings.host.resolution_scale_pct >= opts[0]:
		return "MAX %s" % dims
	return "%d%% %s" % [main.settings.host.resolution_scale_pct, dims]

# Best-effort, cached, one-time-per-host-selection probe for whether this host
# is a Polaris server running Nightfall's multi-monitor extension (in
# development, not part of stock Polaris), which reports its real, possibly
# multi-monitor desktop size via a display manifest no other GameStream-
# compatible host implements, vs everything else, e.g. Sunshine, which is
# client-driven - the
# client picks a resolution and the host adapts to match it, so there's
# nothing for it to report and main.settings.host.is_polaris_host correctly defaults to
# false (the old fixed-list picker) for it. Deliberately decoupled from the
# connect/launch flow itself: the original pre-launch probe (removed in
# 6a5c17d) shared an HTTP/session lock with establish_stream() and was a
# plausible contributor to a real connection hang. This fires once when a
# host is selected in the welcome-screen UI, well before any stream launch,
# and never blocks or gates anything - is_polaris_host just keeps whatever
# value it already had (loaded from host_state.cfg, or the false default for
# a never-seen host) until this resolves.
func detect_polaris_host(ip: String, host_id: int):
	if ip.is_empty() or host_id < 0:
		return
	main.stream_backend.fetch_display_manifest(host_id, func(manifest: Dictionary):
		var was_polaris = main.settings.host.is_polaris_host
		main.settings.host.is_polaris_host = manifest is Dictionary and not manifest.is_empty()
		if main.settings.host.is_polaris_host != was_polaris:
			refresh_resolution_btn_label()
			main.ui_controller.update_monitor_tab()
			main.state_manager.save_host_state()
	)

func bitrate_label() -> String:
	if main.settings.host.bitrate_mbps > 0:
		return "%d Mbps" % main.settings.host.bitrate_mbps
	var idx: int = main.settings.host.bitrate_idx
	return "%d Mbps" % main.bitrates[idx] if idx >= 0 and idx < main.bitrates.size() else "Auto"

func set_bitrate_mbps(value: int):
	var next_value := VideoEncodingOptions.clamp_bitrate(value, desktop_codec_choice())
	if main.settings.host.bitrate_mbps == next_value and (next_value > 0 or main.settings.host.bitrate_idx == -1):
		return
	main.settings.host.bitrate_mbps = next_value
	main.settings.host.codec_bitrates[str(desktop_codec_choice())] = next_value
	main.settings.host.bitrate_idx = -1
	_save_setting(main._ui_bitrate_btn, bitrate_label())
	_schedule_stream_restart()

func cycle_bitrate():
	main.settings.host.bitrate_mbps = 0
	main.settings.host.bitrate_idx += 1
	if main.settings.host.bitrate_idx >= main.bitrates.size():
		main.settings.host.bitrate_idx = -1
	var label = main.bitrate_labels[main.settings.host.bitrate_idx + 1] if main.settings.host.bitrate_idx >= 0 else "Auto"
	_save_setting(main._ui_bitrate_btn, label)
	_schedule_stream_restart()

func cycle_double_h():
	main.settings.host.double_h = not main.settings.host.double_h
	main.state_manager.save_state()
	_schedule_stream_restart()

func _restart_context_valid(request: Dictionary) -> bool:
	return is_instance_valid(main) and main.current_host_id == request.host_id and main.session_lifecycle.phase in [SessionLifecycle.Phase.STREAMING, SessionLifecycle.Phase.RESTARTING]

func _restart_is_current(request: Dictionary) -> bool:
	return request.seq == _restart_seq and _restart_context_valid(request)

func _schedule_stream_restart(debounce_seconds: float = 0.8, reconnect_delay: float = 0.0, end_host_session: bool = false, restart_info: Dictionary = {}):
	if main.current_host_id < 0 or (not main.is_streaming and not main.session_lifecycle.is_restarting()): return
	_restart_pending = true
	_restart_seq += 1
	_restart_latest = {"seq": _restart_seq, "host_id": main.current_host_id, "app_id": main._selected_app_id,
		"debounce": debounce_seconds, "delay": reconnect_delay, "end_host": end_host_session or _monitor_relaunch_required,
		"info": (restart_info if not restart_info.is_empty() else _monitor_restart_info).duplicate()}
	if _restart_worker_active: return
	_restart_worker_active = true
	while not _restart_latest.is_empty():
		var request: Dictionary = _restart_latest
		_restart_latest = {}
		if request.debounce > 0:
			await main.get_tree().create_timer(request.debounce).timeout
		if not _restart_is_current(request): continue
		await _perform_stream_restart(request)
		# Never send a newer cancel/launch across an older launch's HTTP work.
		while main.stream_manager.launch_pending and _restart_context_valid(request):
			await main.get_tree().process_frame
	_restart_worker_active = false
	_restart_pending = false

func _perform_stream_restart(request: Dictionary) -> void:
	# A simultaneous FPS/codec request must not race a pending virtual-count
	# POST. Its successful reply may replace this request with a fresh launch.
	while _virtual_apply_active and _restart_is_current(request):
		await main.get_tree().process_frame
	if not _restart_is_current(request): return
	main._log("[RESTART] Restarting stream request=%d" % request.seq)
	main.session_lifecycle.request_restart()
	main.stream_manager.record_monitor_transition_stage("client_drain")
	# The native renderer owns an OpenXR swapchain and a shared EGL context.
	# Stop it before changing the display rate or destroying decoder textures;
	# otherwise the runtime can recreate its display surface while either
	# renderer still references the old one, which crashes Quest's GLThread.
	if main.video_presentation:
		main.video_presentation.deactivate_native(false)
	# Stop the composition layer shader from referencing the current session's
	# texture BEFORE tearing the connection down. stop_play_stream() triggers
	# native decoder cleanup, which frees the underlying GPU texture/uniform
	# set synchronously (on the decode/cleanup thread) - if the shader
	# material still points at it when that happens, the OpenXR compositor's
	# own render pass (independent of our own binding code) can end up
	# rebuilding a uniform set against an already-freed texture on the render
	# thread, which crashes (not just renders wrong). Clearing first and
	# yielding a frame gives the renderer a chance to actually pick up the
	# null texture before the free happens, closing that race instead of
	# just narrowing it.
	main._clear_comp_yuv_textures()
	await main.get_tree().process_frame
	await main.get_tree().process_frame
	if not _restart_context_valid(request): return
	main.stream_backend.stop_play_stream()
	main.stream_manager.record_monitor_transition_stage("client_stopped")
	if not _restart_is_current(request): return
	if request.end_host:
		if not await _wait_for_replacement_host(request): return
		if not await _end_host_session_ready(request): return
		if not _restart_is_current(request): return
		_monitor_relaunch_required = false
		_monitor_restart_info = {}
	# Retain existing decoder/GPU settling in this pass; remove only the
	# unrelated 4/15-second monitor sleeps and the explicit-Apply debounce.
	await main.get_tree().create_timer(0.5 + float(request.delay)).timeout
	if not _restart_is_current(request): return
	main.stream_manager.record_monitor_transition_stage("reconnect_ready")
	await main.stream_manager.start_stream(request.host_id, request.app_id, Vector2i.ZERO,
		func() -> bool: return _restart_is_current(request))

func _restart_failed(request: Dictionary, message: String) -> void:
	if not _restart_is_current(request): return
	main._log("[RESTART] %s" % message)
	main.stream_manager.monitor_first_frame_pending = false
	main.restore_after_failed_connect(message)

func _wait_for_replacement_host(request: Dictionary) -> bool:
	if not request.info.get("host_restarting", false): return true
	if int(request.info.get("restart_status", 0)) != 1:
		# Older Meteor cannot identify the replacement process. Keep its
		# conservative fallback instead of racing the old listener.
		var legacy_deadline := Time.get_ticks_msec() + 15000
		while Time.get_ticks_msec() < legacy_deadline:
			if not _restart_is_current(request): return false
			await main.get_tree().create_timer(0.1).timeout
		return true
	var deadline := Time.get_ticks_msec() + 15000
	while _restart_is_current(request) and Time.get_ticks_msec() < deadline:
		var status: Dictionary = await main.stream_manager.host_restart_status()
		if not _restart_is_current(request): return false
		if StreamRestartPolicy.replacement_ready(status, str(request.info.get("previous_instance", ""))):
			main.stream_manager.record_monitor_transition_stage("replacement_host")
			return true
		await main.get_tree().create_timer(0.1).timeout
	_restart_failed(request, "Timed out waiting for the host to restart")
	return false

func _end_host_session_ready(request: Dictionary) -> bool:
	var deadline := Time.get_ticks_msec() + 16000
	while _restart_is_current(request) and Time.get_ticks_msec() < deadline:
		var ended := {"done": false, "reply": ""}
		main.stream_backend.stop_host_session(request.host_id, main.stream_manager.meteor_https_port(), func(reply) -> void:
			ended.reply = str(reply)
			ended.done = true)
		# Drain this request even if superseded: an old /cancel must never
		# still be in flight when a newer worker launches a replacement.
		while not ended.done and Time.get_ticks_msec() < deadline:
			await main.get_tree().process_frame
		if not _restart_is_current(request): return false
		if ended.done and StreamRestartPolicy.cancel_outcome(ended.reply) < 0:
			_restart_failed(request, "Host refused to end the previous session")
			return false
		if ended.done and StreamRestartPolicy.cancel_acknowledged(ended.reply):
			main.stream_manager.record_monitor_transition_stage("host_session_ended")
			return true
		await main.get_tree().create_timer(0.1).timeout
	_restart_failed(request, "Host did not confirm that the previous session ended")
	return false

func toggle_hand_tracking():
	var modes := [0, 3, 1]
	var current: int = main.effective_tracking_mode()
	set_tracking_mode(modes[(modes.find(current) + 1) % modes.size()])

func set_tracking_mode(value: int):
	if value not in [0, 3, 1]: return
	main.startup_hand_fallback.explicit_choice()
	main.settings.tracking_mode = value
	main.state_manager.save_state()
	main.state_manager.sync_ui_to_settings()

func apply_screen_layout(new_layout: ScreenLayout):
	if main.get("browser_prototype") != null and main.browser_prototype.active and not main.is_streaming:
		main._log("[LAYOUT] Close browser screens before applying a PC monitor layout")
		return
	var err = new_layout.validate(new_layout.frame_size)
	if err != "":
		main._log("[LAYOUT] Refusing invalid layout: %s" % err)
		return
	var wanted_ids: Array = []
	var view_monitors: Array = main.screen_sources.visible_manifest_monitors(new_layout) if main.screen_sources.has_method("visible_manifest_monitors") else new_layout.enabled_monitors()
	for m in view_monitors:
		wanted_ids.append(m.id)
	# The screen about to be replaced as primary (e.g. the welcome screen's
	# placeholder on the very first real connect) - used below to hand its exact
	# position off to whatever takes over as primary, instead of add_screen()
	# positioning the new one "next to" a screen that's about to disappear.
	var old_primary_being_replaced: VRScreen = main.primary_screen if (main.primary_screen and not wanted_ids.has(main.primary_screen.monitor_id)) else null
	var new_primary: VRScreen = null
	var created: Array = [] # [screen, monitor] made by this layout.
	# add_screen() positions each new VRScreen relative to whichever screens
	# already exist, purely by insertion order (grows left/right of primary).
	# The manifest's monitor array order is the host's own RandR enumeration
	# order, not spatial order (confirmed: a 4-monitor grid capture came back
	# as [HDMI-0, DP-0, DP-2, DP-4], not left-to-right) - inserting in that
	# raw order scattered screens in VR space in an order that didn't match
	# their real desktop_rect positions, looking "scrambled". Sort by real
	# x-position first so insertion order matches physical left-to-right order.
	var ordered_monitors := view_monitors
	ordered_monitors.sort_custom(func(a, b): return a.desktop_rect.position.x < b.desktop_rect.position.x)
	# Free the slots of screens this layout drops before adding any, so a layout with as many
	# screens as MAX_SCREENS allows fits (e.g. one physical + three virtual to four virtual).
	for s in main.screens.duplicate():
		if s != main.primary_screen and not wanted_ids.has(s.monitor_id) and not main.screen_sources.is_browser_screen(s):
			main.remove_screen(s.monitor_id)
	# The outgoing primary can only go once another screen is primary. When the new primary
	# already has a screen, hand over now so the old one's slot is free for the screens added below.
	if old_primary_being_replaced and not main.screen_sources.is_browser_screen(old_primary_being_replaced):
		var primary_spec = new_layout.get_primary()
		for s in main.screens:
			if primary_spec and s != old_primary_being_replaced and s.monitor_id == primary_spec.id:
				s.global_transform = old_primary_being_replaced.global_transform
				main.set_primary_screen(s)
				if main.screen_sources.has_method("adopt_monitor_primary"): main.screen_sources.adopt_monitor_primary(s)
				if main.get("screen_tab_strip") != null and s.comp_corner_viewport:
					main.screen_tab_strip.attach(s, s.comp_corner_viewport)
				apply_stereo()
				main.remove_screen(old_primary_being_replaced.monitor_id)
				old_primary_being_replaced = null
				break
	for m in ordered_monitors:
		var existing: VRScreen = null
		for s in main.screens:
			if s.monitor_id == m.id:
				existing = s
				break
		# A browser workspace already owns the other physical slots. Reuse
		# the primary welcome surface rather than allocating a fifth screen
		# temporarily or shifting every browser when the host manifest arrives.
		if existing == null and m.is_primary and main.primary_screen != null \
				and not wanted_ids.has(main.primary_screen.monitor_id):
			for candidate in main.screens:
				if main.screen_sources.is_browser_screen(candidate):
					existing = main.primary_screen
					existing.monitor_id = m.id
					break
		var s = existing if existing else main.add_screen(m.id, m.desktop_rect.position.x, m.is_primary)
		if s == null:
			continue
		s.apply_monitor(m, new_layout.frame_size)
		if existing == null and not m.is_primary: created.append([s, m])
		if m.is_primary:
			new_primary = s
	if old_primary_being_replaced and new_primary and new_primary != old_primary_being_replaced and not main.screen_sources.is_browser_screen(old_primary_being_replaced):
		new_primary.global_transform = old_primary_being_replaced.global_transform
	main.layout = new_layout
	# Reassign primary BEFORE removing unwanted screens below - remove_screen()
	# refuses to remove whatever is currently primary_screen (a real safety net
	# for normal add/remove-monitor flows), but on the very first real connect
	# the welcome screen's placeholder VRScreen *is* primary_screen, with a
	# monitor_id that's essentially never going to match the real manifest's
	# primary id. Removing in the old order left that placeholder permanently
	# stuck (un-removable, since it was still primary_screen at removal time)
	# with its own grab bar, while the real primary got added next to it
	# instead of replacing it - "screen appears in the wrong position, two
	# grab bars" was this, not a positioning bug in add_screen() itself.
	if new_primary and new_primary != main.primary_screen:
		main.set_primary_screen(new_primary)
		if main.screen_sources.has_method("adopt_monitor_primary"): main.screen_sources.adopt_monitor_primary(new_primary)
		# Host layout changes retire the old primary and its controls atlas.
		# Carry the primary toolbar to the replacement before removing it.
		if main.get("screen_tab_strip") != null and new_primary.comp_corner_viewport:
			main.screen_tab_strip.attach(new_primary, new_primary.comp_corner_viewport)
		# Stereo/AI-3D (switch_to_stereo_comp_layer()) only ever activates
		# whatever was primary AT THE TIME it was called - it sets up that
		# screen's own comp_cylinder_left/right visibility, viewport update
		# mode, and stereo_mode shader param, none of which set_primary_screen()
		# above carries over to the new primary. On the very first real
		# connect (this branch always runs then: the welcome screen's
		# placeholder VRScreen is primary with a monitor_id that can't match
		# any real manifest id), that left the real primary silently stuck in
		# flat/non-stereo comp-layer mode even with SBS/AI-3D still toggled
		# on - looked correct on the welcome screen (where it WAS applied)
		# and broken the moment the stream's real manifest swapped primary in.
		apply_stereo()
	for s in main.screens.duplicate():
		if not wanted_ids.has(s.monitor_id) and not main.screen_sources.is_browser_screen(s):
			main.remove_screen(s.monitor_id)
	# resize_screen_to_aspect() now calls update_cylinder_params() itself
	# (2026-08-20) - no need to pair it here anymore.
	main.screen_manager.resize_screen_to_aspect(new_layout.frame_size.x, new_layout.frame_size.y)
	# A monitor added from a screen's + Add menu goes where it was placed.
	if main.screen_sources.has_method("claim_pending_placement"):
		for pair in created:
			if is_instance_valid(pair[0]) and main.screens.has(pair[0]): main.screen_sources.claim_pending_placement(pair[0], pair[1])
	# Newly created screens use default positions for now. Reusing a closed
	# monitor ID must not resurrect an inaccessible manually placed screen.
	# Existing screen nodes keep their placement; explicit host-state loading
	# remains responsible for restoring a saved workspace.
	if main.comp and main.comp.available:
		main.comp.update_cylinder_params()
	if main.comp and main.comp.in_use and main.is_streaming:
		main.comp.invalidate_yuv_cache()
		main.comp.bind_yuv_textures()
	main.ui_controller.update_monitor_tab()

# ---------------------------------------------------------------------------
# Monitors tab (grid-mode redesign): staged Monitors/Virtual counts + preset
# picker, committed together by Apply. Nothing below auto-restarts the stream
# or touches main.layout/screens until apply_staged_monitor_config() runs -
# per spec this needed "a lot more to consider" than the old per-toggle
# auto-restart behavior above. Grid/free screen placement here is purely
# client-side VR presentation (MonitorGrid) and never touches ScreenLayout/
# MonitorSpec beyond enabled/is_primary, which apply_screen_layout() (above,
# unmodified) already owns.
# ---------------------------------------------------------------------------

func _real_monitor_count() -> int:
	var count = 0
	for m in main.layout.monitors:
		if not m.hint.get("virtual", false) and m.capturable:
			count += 1
	return count

func browser_screen_count() -> int:
	var sources = main.get("screen_sources")
	if sources == null: return 0
	var count := 0
	for screen in main.screens:
		if sources.is_browser_screen(screen): count += 1
	return count

func monitor_screen_capacity() -> int:
	var tabs: int = main.screen_sources.monitor_tab_count() if main.screen_sources.has_method("monitor_tab_count") else 0
	return maxi(tabs, maxi(0, main.MAX_SCREENS - browser_screen_count()))

func staged_total() -> int:
	return main._staged_physical_count + main._staged_virtual_count + browser_screen_count()

func _clear_staged_preset_if_mismatched():
	if main._staged_preset_id == &"":
		return
	var p = MonitorPresets.find_preset(String(main._staged_preset_id))
	if p.is_empty() or p.get("screen_count", -1) != staged_total():
		main._staged_preset_id = &""

# Call whenever the Monitors tab is opened, so its dropdowns reflect what's
# actually live rather than whatever was last staged in a previous visit.
func sync_staged_from_current_layout():
	var real_enabled = 0
	var virtual_enabled = 0
	for m in main.layout.monitors:
		if not m.enabled:
			continue
		if m.hint.get("virtual", false):
			virtual_enabled += 1
		else:
			real_enabled += 1
	# No physical monitor in the stream is a real state when virtual ones are.
	main._staged_physical_count = maxi(real_enabled, 1 if virtual_enabled == 0 else 0)
	main._staged_virtual_count = virtual_enabled
	# Left alone while the layout is empty, e.g. between a relaunch and its manifest.
	if real_enabled > 0:
		main.settings.host.virtual_only = false
	elif virtual_enabled > 0:
		main.settings.host.virtual_only = true
	# What the host reports is what exists, whatever this app run last applied.
	_last_applied_virtual_count = virtual_enabled
	main._staged_preset_id = &""

# Fewest physical monitors the stream may have: none when the host can make virtual ones
# (the stream then runs on virtual screens alone), else one.
func min_physical_count() -> int:
	var settings = main.get("settings")
	if settings == null:
		return 1
	return 0 if settings.host.virtual_display_installed and settings.host.virtual_display_max_count > 0 else 1

func stage_monitor_count(n: int):
	main._staged_physical_count = clampi(n, min_physical_count(), maxi(1, mini(_real_monitor_count(), monitor_screen_capacity())))
	# At least one screen has to remain.
	if main._staged_physical_count == 0 and main._staged_virtual_count == 0:
		main._staged_virtual_count = 1
	var low := 1 if main._staged_physical_count == 0 else 0
	main._staged_virtual_count = clampi(main._staged_virtual_count, low, maxi(low, monitor_screen_capacity() - main._staged_physical_count))
	_clear_staged_preset_if_mismatched()
	main._log("[LAYOUT] stage_monitor_count(%d): real_monitor_count=%d -> staged_physical=%d" % [n, _real_monitor_count(), main._staged_physical_count])

func stage_virtual_count(n: int):
	var low := 1 if main._staged_physical_count == 0 else 0
	main._staged_virtual_count = clampi(n, low, maxi(low, monitor_screen_capacity() - main._staged_physical_count))
	_clear_staged_preset_if_mismatched()

func select_monitor_preset(id: StringName):
	if MonitorPresets.find_preset(String(id)).is_empty():
		return
	main._staged_preset_id = id

# Builds the ScreenLayout implied by the current staged counts: the N
# leftmost real (non-virtual) monitors from the live manifest, plus M
# client-side-only virtual placeholders (hint.virtual=true, see
# stream_manager.gd::_compute_capture_outputs() for why those are excluded
# from the real outputs= request). Real monitors' frame_rect/desktop_rect are
# carried over untouched; only enabled/is_primary and the synthetic virtual
# entries are new.
func _build_staged_layout(preserve_current: bool = false) -> ScreenLayout:
	var real_monitors: Array = []
	for m in main.layout.monitors:
		# Excludes capturable=false (connected-but-disabled host outputs) too, not just
		# virtual placeholders - otherwise the N-leftmost-by-x pick below can select a
		# monitor the host will always refuse, silently wasting a slot (the host drops it
		# from capture but this client still thinks it asked for N real monitors).
		if not m.hint.get("virtual", false) and m.capturable:
			real_monitors.append(m)
	main._log("[LAYOUT] _build_staged_layout: main.layout.monitors=%d real=%d staged_physical=%d staged_virtual=%d source=%s" % [main.layout.monitors.size(), real_monitors.size(), main._staged_physical_count, main._staged_virtual_count, str(main.layout.source)])
	if real_monitors.is_empty():
		return null
	real_monitors.sort_custom(func(a, b): return a.desktop_rect.position.x < b.desktop_rect.position.x)
	var phys_floor := 0 if main._staged_virtual_count > 0 and min_physical_count() == 0 else 1
	var phys_count = clampi(main._staged_physical_count, phys_floor, maxi(1, mini(real_monitors.size(), monitor_screen_capacity())))
	var picked: Array = real_monitors.slice(0, phys_count)
	if preserve_current:
		picked = []
		for monitor in real_monitors:
			if monitor.enabled and picked.size() < phys_count: picked.append(monitor)
		for monitor in real_monitors:
			if not picked.has(monitor) and picked.size() < phys_count: picked.append(monitor)
	if _monitor_selection_override != null:
		picked = []
		for monitor in real_monitors:
			if monitor.id in _monitor_selection_override: picked.append(monitor)

	var new_layout := ScreenLayout.new()
	new_layout.version = main.layout.version
	new_layout.source = main.layout.source
	new_layout.frame_size = main.layout.frame_size
	new_layout.desktop_bounds = main.layout.desktop_bounds
	new_layout.any_selection = main.layout.any_selection
	new_layout.virtual_modes_supported = main.layout.virtual_modes_supported
	new_layout.virtual_refresh_supported = main.layout.virtual_refresh_supported
	new_layout.packing_budget_version = main.layout.packing_budget_version
	new_layout.packing_profiled = main.layout.packing_profiled

	for m in real_monitors:
		var nm := ScreenLayout.MonitorSpec.new()
		nm.id = m.id
		nm.label = m.label
		nm.frame_rect = m.frame_rect
		nm.desktop_rect = m.desktop_rect
		nm.capturable = m.capturable
		# Preserve host output identity/color metadata through client staging.
		nm.hint = m.hint.duplicate(true)
		nm.enabled = picked.has(m)
		nm.is_primary = false
		new_layout.monitors.append(nm)

	var vcount = clampi(main._staged_virtual_count, 0, maxi(0, monitor_screen_capacity() - phys_count))
	_append_virtual_placeholders(new_layout, vcount)

	var enabled := new_layout.enabled_monitors()
	if enabled.is_empty():
		return null
	var previous_primary = main.layout.get_primary() if preserve_current else null
	var kept_primary := false
	if previous_primary != null:
		for monitor in enabled:
			if monitor.id == previous_primary.id:
				monitor.is_primary = true
				kept_primary = true
	if not kept_primary: enabled[0].is_primary = true
	return new_layout

# Client-side-only synthetic monitors (no real RandR output behind them - see
# stream_manager.gd::_compute_capture_outputs(), which skips hint.virtual
# entries when building the real outputs= request). Placed just past the real
# desktop's right edge so they don't overlap any real monitor's desktop_rect.
func _append_virtual_placeholders(layout: ScreenLayout, vcount: int):
	var max_x = layout.desktop_bounds.position.x + layout.desktop_bounds.size.x
	for i in range(vcount):
		var vm := ScreenLayout.MonitorSpec.new()
		vm.id = StringName("virtual_%d" % i)
		vm.label = ""
		vm.enabled = true
		vm.is_primary = false
		vm.frame_rect = Rect2i(0, 0, layout.frame_size.x, layout.frame_size.y)
		vm.desktop_rect = Rect2i(max_x + i * layout.frame_size.x, layout.desktop_bounds.position.y, layout.frame_size.x, layout.frame_size.y)
		vm.hint = {"virtual": true}
		layout.monitors.append(vm)

# Primary first (never repositioned by preset apply - it's the free-mode
# anchor everything else is placed relative to), then the rest sorted by real
# desktop x position - deterministic and matches apply_screen_layout()'s own
# insertion order in the common case.
func _screens_in_ordinal_order() -> Array:
	if not main.primary_screen:
		return []
	var rest: Array = []
	for s in main.screens:
		if s != main.primary_screen:
			rest.append(s)
	rest.sort_custom(func(a, b):
		var ax = a.monitor.desktop_rect.position.x if a.monitor else a.global_position.x
		var bx = b.monitor.desktop_rect.position.x if b.monitor else b.global_position.x
		return ax < bx
	)
	var ordered: Array = [main.primary_screen]
	ordered.append_array(rest)
	return ordered

func _place_secondaries_default(secondaries: Array):
	var primary: VRScreen = main.primary_screen
	if primary.grid_pos == Vector2i(-1, -1):
		primary.grid_pos = Vector2i(3, 1)
	primary.grid_mode = true
	var occupied: Array = [primary.grid_pos]
	for s in secondaries:
		if s.has_meta(&"placement_grid_owned"): continue
		var cand = main.nearest_free_grid_cell(s.global_position, occupied, primary.grid_pos.x, primary.grid_pos.y)
		if cand.x < 0:
			continue
		occupied.append(cand)
		s.grid_mode = true
		s.grid_pos = cand
		s.global_transform = main.grid_cell_transform(cand.x, cand.y, primary.grid_pos.x, primary.grid_pos.y)
		if main.get("placement_grid") != null: main.placement_grid.adhere(s)

# Applies the selected preset's per-screen grid/free position onto the
# VRScreens apply_screen_layout() just created/kept, in ordinal order. Falls
# back to a sane grid default (primary keeps its grid_pos or [3,1], others
# auto-placed via nearest_free_cell) when no preset is staged or its
# screen_count no longer matches what's actually enabled.
func _apply_preset_positions_to_screens():
	var ordered: Array = _screens_in_ordinal_order()
	if ordered.is_empty():
		return
	var primary: VRScreen = ordered[0]
	var preset := {}
	if main._staged_preset_id != &"":
		var p = MonitorPresets.find_preset(String(main._staged_preset_id))
		if not p.is_empty() and p.get("screen_count", -1) == ordered.size():
			preset = p
	if preset.is_empty():
		_place_secondaries_default(ordered.slice(1))
	else:
		var screens_data: Array = preset.get("screens", [])
		for i in range(ordered.size()):
			var s: VRScreen = ordered[i]
			var data: Dictionary = screens_data[i]
			var is_grid: bool = data.get("grid_mode", true)
			s.grid_mode = is_grid
			if is_grid:
				var gp: Array = data.get("grid_pos", [3, 1])
				s.grid_pos = Vector2i(gp[0], gp[1])
			if s == primary:
				continue
			if is_grid:
				s.global_transform = main.grid_cell_transform(s.grid_pos.x, s.grid_pos.y, primary.grid_pos.x, primary.grid_pos.y)
				if main.get("placement_grid") != null: main.placement_grid.adhere(s)
			else:
				var fp: Array = data.get("free_pos", [s.position.x, s.position.y, s.position.z])
				var fr: Array = data.get("free_rot", [s.rotation.x, s.rotation.y, s.rotation.z])
				s.position = Vector3(fp[0], fp[1], fp[2])
				s.rotation = Vector3(fr[0], fr[1], fr[2])
	# Primary itself is deliberately never repositioned above (it's the free-
	# mode anchor everything else is placed relative to) - but Godot's
	# CollisionObject3D only pushes a node's transform to PhysicsServer3D on
	# NOTIFICATION_TRANSFORM_CHANGED, which a node that never actually moves
	# never receives. Confirmed live: right after adding a second monitor,
	# primary's own pointer/raycast interaction went laggy/unusable (its
	# Area3D's physics-side transform was stale relative to whatever the new
	# secondary's Area3D just did to the broadphase) until manually grabbing
	# and moving primary even slightly, which fixed it - because a real grab
	# always writes global_position, firing the notification this never
	# otherwise gets. Reassigning to its own current transform is a no-op
	# geometrically but still fires that notification, without needing an
	# actual (visible) move.
	primary.global_transform = primary.global_transform
	if main.comp.available:
		main.comp.update_cylinder_params()

# Re-derives world transform for every grid-mode secondary from its existing
# grid_pos. Needed whenever curvature changes: a grid cell's world position
# depends on curvature/radius (_grid_screen_transforms() measures gaps against
# the curved edge, see main.gd), but grid_pos itself is just coordinates and
# doesn't change with curvature - so without this, a screen placed under the
# old curvature keeps its old (now wrong) position/rotation until something
# else, like a drag, happens to recompute it.
func reflow_grid_screens():
	var primary: VRScreen = main.primary_screen
	if not primary or primary.grid_pos == Vector2i(-1, -1):
		return
	for s in main.screens:
		if s == primary or not s.grid_mode or s.grid_pos == Vector2i(-1, -1):
			continue
		s.global_transform = main.grid_cell_transform(s.grid_pos.x, s.grid_pos.y, primary.grid_pos.x, primary.grid_pos.y)
		if main.get("placement_grid") != null: main.placement_grid.adhere(s)

# The only place that actually calls apply_screen_layout() from the new
# Monitors tab. Cycling the Monitors/Virtual dropdowns or picking a preset
# (Row 1/Row 2) never restarts anything on their own - clarification #9 asked
# for that ("a lot more to consider") - but Apply is the explicit commit
# point, and if the real (server-facing) monitor selection actually changed,
# the host needs a fresh outputs= request to capture the new set.
#
# A monitor's frame_rect (its position within the CAPTURED/composited video
# frame) is only meaningful once it's actually part of a live capture - one
# we haven't asked the host to capture yet reports frame_rect (0,0) in the
# manifest (there's no video content for it at all), which
# apply_screen_layout()'s validate() correctly refuses. So when the real
# selection changes, this does NOT try to build/position VR screens against
# that stale/invalid geometry up front - it only updates which real monitors
# are enabled/primary (what the next launch's outputs= will request) and
# restarts; the restart's own fresh manifest response
# (stream_manager.gd::_on_v2_launch_response) re-derives and applies a fully
# valid ScreenLayout once the host actually replies with real geometry for the
# new set, and finish_pending_monitor_apply() (called from there) finishes the
# job - adding virtual placeholders (never reported by any real manifest) and
# positioning every screen per the staged preset.
func apply_staged_monitor_config(preserve_current: bool = false):
	var target = _build_staged_layout(preserve_current)
	if target == null:
		main._log("[LAYOUT] apply_staged_monitor_config: _build_staged_layout() returned null (no real monitors known yet)")
		return
	# Layout-only edits and removals do not need an admission round trip.
	var adding: bool = main._staged_virtual_count > main.settings.host.virtual_display_count
	for monitor in target.enabled_monitors():
		if monitor.hint.get("virtual", false): continue
		for previous in main.layout.monitors:
			if previous.id == monitor.id and not previous.enabled: adding = true
	if adding and main.is_streaming:
		var modes: String = main.screen_sources.virtual_modes_query(main._staged_virtual_count)
		if not await main.stream_manager.admit_monitor_set(target, main._staged_virtual_count, modes, main.primary_screen, true):
			sync_staged_from_current_layout()
			_monitor_selection_override = null
			return
	_monitor_selection_override = null
	_monitor_apply_seq += 1
	var apply_seq := _monitor_apply_seq
	var transition_pending: bool = _restart_pending or main.session_lifecycle.is_restarting()
	if _restart_pending: _restart_seq += 1
	var old_real_ids: Array = []
	for m in main.layout.enabled_monitors():
		if not m.hint.get("virtual", false):
			old_real_ids.append(m.id)
	var new_real_ids: Array = []
	for m in target.enabled_monitors():
		if not m.hint.get("virtual", false):
			new_real_ids.append(m.id)
	var real_changed = old_real_ids != new_real_ids
	main._log("[LAYOUT] apply_staged_monitor_config: staged=%d+%dvirtual old_real=%s new_real=%s real_changed=%s streaming=%s" % [main._staged_physical_count, main._staged_virtual_count, str(old_real_ids), str(new_real_ids), str(real_changed), str(main.is_streaming)])

	var virtual_changed = main._staged_virtual_count != _last_applied_virtual_count or _virtual_apply_active
	main.settings.host.virtual_only = main._staged_physical_count == 0 and main._staged_virtual_count > 0
	var vdd_available = main.settings.host.virtual_display_installed and main.stream_manager != null
	# A virtual-display change restarts the stream itself (see the Meteor reply below): the host
	# session has to end before a new virtual display can appear, and a plain restart resumes it.
	var needs_stream: bool = main.is_streaming or main.session_lifecycle.is_restarting()
	var restart_via_meteor = virtual_changed and vdd_available and needs_stream
	if (real_changed or virtual_changed or transition_pending) and needs_stream:
		main.stream_manager.begin_monitor_transition(apply_seq)

	if real_changed and main.is_streaming:
		var new_primary = target.get_primary()
		var new_primary_id = new_primary.id if new_primary else &""
		for m in main.layout.monitors:
			if m.hint.get("virtual", false):
				continue
			m.enabled = new_real_ids.has(m.id)
			m.is_primary = (m.id == new_primary_id)
		# Narrowing to exactly one real monitor makes the resulting capture
		# size exactly knowable right now, client-side: that monitor's own
		# frame_rect (already reported in the last manifest) doesn't change
		# size when captured alone - only its position within the composite
		# does (ScreenLayout always repositions a lone monitor to the
		# origin). Update native_resolution before scheduling the restart so
		# the very first launch of the new session already requests the
		# right size, instead of restarting at the OLD (still-cached)
		# composite size and relying on _process()'s "doesn't match cached
		# size" mismatch-retry to correct it via a SECOND restart -
		# confirmed via logcat to cost a real ~10s stall decoding an
		# oversized stream before self-correcting. General N>1 targets are
		# deliberately left to that same mismatch-retry (see its comment in
		# main.gd) - an arbitrary multi-monitor composite's exact frame_size
		# depends on host-side gap-filling this client can't predict.
		# With virtual screens in the stream the frame holds more than this monitor, so only a
		# lone physical monitor makes the size knowable here.
		if new_real_ids.size() == 1 and main._staged_virtual_count == 0:
			for m in main.layout.monitors:
				if m.id == new_real_ids[0]:
					# A monitor that was switched off has an empty frame_rect (that once asked the
					# host for a 320x180 stream); its desktop_rect still holds its real size.
					var lone_size: Vector2i = m.frame_rect.size if m.frame_rect.size.x > 0 and m.frame_rect.size.y > 0 else m.desktop_rect.size
					if lone_size.x > 0 and lone_size.y > 0:
						main.settings.host.native_resolution = lone_size
					break
		main._pending_monitor_apply = true
		if not restart_via_meteor:
			_schedule_stream_restart(0.0, 0.0, _monitor_relaunch_required, _monitor_restart_info)

	# A change that restarts through Meteor leaves the screens alone until the
	# new session's manifest arrives. Removing virtual screens now would leave a
	# lone primary on the old multi-screen frame until then.
	if main.is_streaming and not real_changed and not virtual_changed:
		# Layout/orientation is local geometry only. Rebuilding from the
		# staged synthetic placeholders would delete real virtual screens,
		# and no reconnect would bring a fresh manifest to put them back.
		_apply_preset_positions_to_screens()
	elif not (real_changed and main.is_streaming) and not restart_via_meteor:
		if vdd_available and main._staged_virtual_count > 0:
			# Don't render placeholder — real virtual monitor arrives after stream restart.
			# Strip synthetic virtual entries before applying so the user doesn't see a
			# duplicate-frame screen in the interim.
			var without_placeholders := ScreenLayout.new()
			without_placeholders.version = target.version
			without_placeholders.source = target.source
			without_placeholders.frame_size = target.frame_size
			without_placeholders.desktop_bounds = target.desktop_bounds
			without_placeholders.any_selection = target.any_selection
			for m in target.monitors:
				if not m.hint.get("virtual", false):
					without_placeholders.monitors.append(m)
			apply_screen_layout(without_placeholders)
		else:
			apply_screen_layout(target)
		_apply_preset_positions_to_screens()
	if virtual_changed and vdd_available:
		var vcount = main._staged_virtual_count
		main.settings.host.virtual_display_count = vcount
		main.settings.host.virtual_only = main._staged_physical_count == 0 and vcount > 0
		_queue_virtual_apply({"seq": apply_seq, "count": vcount, "host_id": main.current_host_id,
			"restart": needs_stream, "real_changed": real_changed})
	elif transition_pending and not real_changed and needs_stream:
		_schedule_stream_restart(0.0, 0.0, _monitor_relaunch_required, _monitor_restart_info)

	main.host_resolution = main.compute_requested_resolution()
	main.state_manager.save_host_state()
	if main._ui_status_label:
		if (real_changed or (virtual_changed and vdd_available)) and main.is_streaming:
			main.ui_controller.set_status("Applying - restarting stream for new monitor selection...")
		elif main._staged_virtual_count > 0 and vdd_available:
			main.ui_controller.set_status("Virtual monitor(s) will appear on next stream connect")
		else:
			main.ui_controller.set_status("Monitor layout applied")

# A saved virtual count already applied by a successful launch must not look
# like a new change on the first layout-only Apply after startup.
func note_virtual_count_launched(count: int) -> void:
	if not _virtual_apply_active and not _restart_pending:
		_last_applied_virtual_count = count

func _queue_virtual_apply(request: Dictionary) -> void:
	_virtual_apply_latest = request
	if _virtual_apply_active: return
	_virtual_apply_active = true
	while not _virtual_apply_latest.is_empty():
		var current: Dictionary = _virtual_apply_latest
		_virtual_apply_latest = {}
		var response := {"done": false, "ok": false, "reply": {}}
		main.stream_manager.post_meteor_virtual(current.count, func(ok: bool, reply: Dictionary) -> void:
			response.ok = ok
			response.reply = reply
			response.done = true)
		while not response.done: await main.get_tree().process_frame
		if current.host_id != main.current_host_id: continue
		if response.ok:
			_last_applied_virtual_count = current.count
			if current.restart:
				_monitor_relaunch_required = true
				_monitor_restart_info = response.reply
		if current.seq != _monitor_apply_seq or not _virtual_apply_latest.is_empty(): continue
		if not response.ok:
			main._log("[METEOR] Virtual display configuration failed; keeping applied count %d" % _last_applied_virtual_count)
			main.settings.host.virtual_display_count = _last_applied_virtual_count
			main.state_manager.save_host_state()
			if current.restart and (current.real_changed or main.session_lifecycle.is_restarting()):
				_schedule_stream_restart(0.0, 0.0, _monitor_relaunch_required, _monitor_restart_info)
		elif current.restart and (main.is_streaming or main.session_lifecycle.is_restarting()):
			main.stream_manager.record_monitor_transition_stage("virtual_configured")
			main._pending_monitor_apply = true
			_schedule_stream_restart(0.0, 0.0, true, _monitor_restart_info)
	_virtual_apply_active = false

# Called once by stream_manager.gd's launch-response handler right after it
# applies the fresh post-restart manifest (real frame_rect data now valid for
# the newly-requested set). Re-adds any staged virtual placeholders (the
# server-sourced manifest only ever describes real outputs, so
# apply_screen_layout() would otherwise have just dropped them) and applies
# the staged preset's grid/free positions now that every screen actually exists.
func finish_pending_monitor_apply():
	if main._staged_virtual_count > 0 and not main.settings.host.virtual_display_installed:
		# VDD not available: Vibepollo won't create a real virtual monitor, so
		# add a placeholder so the layout doesn't look empty.
		var with_virtual := ScreenLayout.new()
		with_virtual.version = main.layout.version
		with_virtual.source = main.layout.source
		with_virtual.frame_size = main.layout.frame_size
		with_virtual.desktop_bounds = main.layout.desktop_bounds
		with_virtual.any_selection = main.layout.any_selection
		with_virtual.monitors = main.layout.monitors.duplicate()
		_append_virtual_placeholders(with_virtual, main._staged_virtual_count)
		apply_screen_layout(with_virtual)
	# When VDD is available, Vibepollo creates a real virtual display that
	# appears in the manifest as an ordinary monitor — no placeholder needed.
	_apply_preset_positions_to_screens()

func save_current_as_preset():
	var ordered = _screens_in_ordinal_order()
	if ordered.is_empty():
		return
	var screens_data: Array = []
	for s in ordered:
		var gp = s.grid_pos if s.grid_pos != Vector2i(-1, -1) else Vector2i(3, 1)
		screens_data.append({
			"is_primary": s == main.primary_screen,
			"grid_mode": s.grid_mode,
			"grid_pos": [gp.x, gp.y],
			"free_pos": [s.position.x, s.position.y, s.position.z],
			"free_rot": [s.rotation.x, s.rotation.y, s.rotation.z],
		})
	var customs = MonitorPresets.load_custom_presets()
	var id = MonitorPresets.next_custom_id(customs)
	customs.append({
		"version": 1,
		"id": id,
		"built_in": false,
		"screen_count": screens_data.size(),
		"screens": screens_data,
	})
	MonitorPresets.save_custom_presets(customs)
	main._staged_preset_id = StringName(id)
	if main._ui_status_label:
		main.ui_controller.set_status("Preset saved")

func remove_selected_preset():
	if main._staged_preset_id == &"":
		return
	var p = MonitorPresets.find_preset(String(main._staged_preset_id))
	if p.is_empty() or p.get("built_in", false):
		return
	MonitorPresets.remove_custom_preset(String(main._staged_preset_id))
	main._staged_preset_id = &""
	if main._ui_status_label:
		main.ui_controller.set_status("Preset removed")

func toggle_grid_mode():
	main.settings.grid_mode_enabled = not main.settings.grid_mode_enabled
	main.placement_grid.reshape()
	main.state_manager.save_state()
	if main._ui_grid_mode_btn:
		main.ui_controller.update_option_btn(main._ui_grid_mode_btn, "On" if main.settings.grid_mode_enabled else "Off")

func toggle_screen_lock() -> void:
	main.settings.secondary_screens_locked = not main.settings.secondary_screens_locked
	if main.screen_shortcuts:
		main.screen_shortcuts.revealed_screen = null
	main.state_manager.save_state()
	if main.ui_controller and main.ui_controller._lock_btn:
		main.ui_controller.update_option_btn(main.ui_controller._lock_btn, "On" if main.settings.secondary_screens_locked else "Off")

func cycle_screen_crop() -> void:
	main.screen_image_options.cycle_crop()

func cycle_screen_key() -> void:
	main.screen_image_options.cycle_key()

func cycle_screen_crt() -> void:
	main.screen_image_options.cycle_crt()

func cycle_screen_key_tolerance() -> void:
	main.screen_image_options.cycle_key_tolerance()

func toggle_host_background() -> void:
	main.settings.screen_host_background = not main.settings.screen_host_background
	main.ui_controller.update_option_btn(main._ui_host_background_btn, "On" if main.settings.screen_host_background else "Off")
	main.state_manager.save_state()

func _set_codec_without_restart(value: int) -> void:
	main.settings.codec_preference = value
	main.host_resolution = main.compute_requested_resolution()
	refresh_resolution_btn_label()
	main.state_manager.save_state()
