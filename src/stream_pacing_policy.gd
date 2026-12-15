extends RefCounted
## Decoder release pacing is independent of how video/depth textures are latched.
var active := false
var owned_latch := false
var xr_clock := false
## Low Latency pacing, the two-phase latch (Nightfall discussion #127):
## outputs go straight through unless they arrive near the XR poll. It needs
## the XR clock. Set from settings.frame_pacing on each update.
var two_phase := false
var latched := false
var diagnostic_active := false
var failed := false

# The native watchdog turns pacing off whenever frames stop: headset asleep,
# a system dialog, a long hitch. Try again after a wait that doubles each
# time, so a headset that can't keep it up isn't restarted constantly.
const RETRY_FIRST_MSEC := 2000
const RETRY_MAX_MSEC := 30000
var _retry_wait := RETRY_FIRST_MSEC
var _retry_at := 0
var _started_at := 0

func platform_available() -> bool:
	return OS.get_name() == "Android"

func now_msec() -> int:
	return Time.get_ticks_msec()

func _fail() -> void:
	var now := now_msec()
	if _started_at > 0 and now - _started_at >= RETRY_MAX_MSEC:
		_retry_wait = RETRY_FIRST_MSEC # It worked for a good while first.
	_started_at = 0
	failed = true
	_retry_at = now + _retry_wait
	_retry_wait = mini(_retry_wait * 2, RETRY_MAX_MSEC)

func update(manager) -> void:
	if diagnostic_active: return
	var main = manager.main
	var mode: int = int(main.settings.get("frame_pacing")) if main.settings.get("frame_pacing") != null else AppSettings.PACING_OFF
	var wanted: bool = mode != AppSettings.PACING_OFF and main.is_streaming
	two_phase = mode == AppSettings.PACING_LOW_LATENCY
	var eligible: bool = platform_available() and wanted and manager.active and not manager.presentation_suspended \
		and not main.browser_content_active() and not main.settings.host.ai_3d_depth_sync \
		and manager.diagnostic_redraw_override != 0
	if not eligible:
		stop(manager)
		failed = false
		_retry_wait = RETRY_FIRST_MSEC
		return
	# The late latch runs the existing capture update on its owning GL
	# context, returning a coherent transform/guide/colour/fence snapshot.
	# Model-sized AI capture and HDR colour conversion are preserved.
	var want_owned := true
	# AI capture and HDR can move the Surface-ready callback across the XR
	# latch deadline. Release after the current poll for the next XR frame.
	# Keep the established flat-SDR clock and the same bounded queue size.
	var want_xr_clock: bool = two_phase or main.settings.host.ai_3d_speed > 0 or main.stream_backend.get_color_transfer_type() != 0
	if active and (owned_latch != want_owned or xr_clock != want_xr_clock or latched != two_phase):
		stop(manager)
	if failed:
		if now_msec() < _retry_at: return
		failed = false
	if active:
		if not main.stream_backend.is_display_pacing_active():
			stop(manager)
			_fail()
		return
	var backend = main.stream_backend
	if want_owned:
		if not backend.native_frame_latch_callback().is_valid(): return
		if not backend.set_xr_owned_latch(true): return
		manager.renderer.set_frame_latch_callback(backend.native_frame_latch_callback())
	if not backend.configure_display_pacing(true, 2, want_xr_clock, two_phase):
		if want_owned:
			backend.set_xr_owned_latch(false)
			manager.renderer.set_frame_latch_callback(Callable())
		_fail()
		return
	owned_latch = want_owned
	xr_clock = want_xr_clock
	latched = two_phase
	active = true
	_started_at = now_msec()

func stop(manager) -> void:
	if not active: return
	manager.main.stream_backend.configure_display_pacing(false)
	if owned_latch:
		manager.main.stream_backend.set_xr_owned_latch(false)
		if manager.renderer: manager.renderer.set_frame_latch_callback(Callable())
	active = false
	owned_latch = false
	xr_clock = false
	latched = false
