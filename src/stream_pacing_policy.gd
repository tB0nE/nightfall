extends RefCounted
## Decoder release pacing is independent of how video/depth textures are latched.
var active := false
var owned_latch := false
var xr_clock := false
var diagnostic_active := false
var failed := false

func platform_available() -> bool:
	return OS.get_name() == "Android"

func update(manager) -> void:
	if diagnostic_active: return
	var main = manager.main
	var wanted: bool = main.settings.get("balanced_pacing") == true and main.is_streaming
	var eligible: bool = platform_available() and wanted and manager.active and not manager.presentation_suspended \
		and not main.browser_content_active() and not main.settings.host.ai_3d_depth_sync \
		and manager.diagnostic_redraw_override != 0
	if not eligible:
		stop(manager)
		failed = false
		return
	# The late latch runs the existing capture update on its owning GL
	# context, returning a coherent transform/guide/colour/fence snapshot.
	# Model-sized AI capture and HDR colour conversion are preserved.
	var want_owned := true
	# AI capture and HDR can move the Surface-ready callback across the XR
	# latch deadline. Release after the current poll for the next XR frame.
	# Keep the established flat-SDR clock and the same bounded queue size.
	var want_xr_clock: bool = main.settings.host.ai_3d_speed > 0 or main.stream_backend.get_color_transfer_type() != 0
	if active and (owned_latch != want_owned or xr_clock != want_xr_clock):
		stop(manager)
	if failed: return
	if active:
		if not main.stream_backend.is_display_pacing_active():
			stop(manager)
			failed = true
		return
	var backend = main.stream_backend
	if want_owned:
		if not backend.native_frame_latch_callback().is_valid(): return
		if not backend.set_xr_owned_latch(true): return
		manager.renderer.set_frame_latch_callback(backend.native_frame_latch_callback())
	if not backend.configure_display_pacing(true, 2, want_xr_clock):
		if want_owned:
			backend.set_xr_owned_latch(false)
			manager.renderer.set_frame_latch_callback(Callable())
		failed = true
		return
	owned_latch = want_owned
	xr_clock = want_xr_clock
	active = true

func stop(manager) -> void:
	if not active: return
	manager.main.stream_backend.configure_display_pacing(false)
	if owned_latch:
		manager.main.stream_backend.set_xr_owned_latch(false)
		if manager.renderer: manager.renderer.set_frame_latch_callback(Callable())
	active = false
	owned_latch = false
	xr_clock = false
