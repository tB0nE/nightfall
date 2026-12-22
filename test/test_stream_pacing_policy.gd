extends SceneTree
const Policy = preload("res://src/stream_pacing_policy.gd")
class Harness extends Policy:
	var clock_msec := 1000
	func platform_available() -> bool: return true
	func now_msec() -> int: return clock_msec
class Backend extends RefCounted:
	var paced := false
	var owned := false
	var reject := false
	var transfer := 0
	var starts := 0
	var clock := -1
	func _latch() -> void: pass
	func native_frame_latch_callback() -> Callable: return _latch
	func set_xr_owned_latch(on: bool) -> bool:
		owned = on
		return true
	var two_phase := false
	func configure_display_pacing(on: bool, capacity: int = 2, use_xr_clock: bool = false, latch: bool = false) -> bool:
		assert(capacity == 2)
		if on:
			starts += 1
			two_phase = latch
		paced = on and not reject
		clock = (1 if use_xr_clock else 0) if paced else -1
		return paced if on else true
	func is_display_pacing_active() -> bool: return paced
	func get_color_transfer_type() -> int: return transfer
class Renderer extends RefCounted:
	var callback := Callable()
	func set_frame_latch_callback(value: Callable) -> void: callback = value
class Owner extends RefCounted:
	var settings := AppSettings.new()
	var is_streaming := true
	var stream_backend := Backend.new()
	var browser := false
	func browser_content_active() -> bool: return browser
class Manager extends RefCounted:
	var main := Owner.new()
	var renderer := Renderer.new()
	var diagnostic_redraw_override := -1
	var active := true
	var presentation_suspended := false
	func continuous_video_redraw() -> bool:
		return main.settings.host.ai_3d_speed == 0 and not main.settings.host.ai_3d_depth_sync
func _init() -> void:
	var manager := Manager.new()
	manager.main.settings.host.ai_3d_speed = 0
	manager.main.settings.frame_pacing = AppSettings.PACING_OFF  # Low Latency is the default
	var policy := Harness.new()
	policy.update(manager)
	assert(not policy.active and manager.main.stream_backend.starts == 0)
	manager.main.settings.balanced_pacing = true
	policy.update(manager)
	assert(policy.active and manager.main.stream_backend.owned and manager.renderer.callback.is_valid())
	assert(not policy.xr_clock and manager.main.stream_backend.clock == 0)
	policy.update(manager)
	assert(manager.main.stream_backend.starts == 1, "Do not restart the callback thread each frame")
	manager.main.settings.hdr_enabled = true
	# Use actual negotiated transfer, not merely a requested HDR preference.
	policy.update(manager)
	assert(not policy.xr_clock and manager.main.stream_backend.starts == 1)
	manager.main.stream_backend.transfer = 1
	policy.update(manager)
	assert(policy.active and manager.main.stream_backend.paced and manager.main.stream_backend.owned)
	assert(policy.owned_latch and policy.xr_clock and manager.main.stream_backend.clock == 1)
	policy.update(manager)
	assert(manager.main.stream_backend.starts == 2)
	assert(manager.renderer.callback.is_valid())
	manager.main.settings.hdr_enabled = false
	manager.main.stream_backend.transfer = 0
	manager.main.settings.host.ai_3d_speed = 3
	policy.update(manager)
	assert(policy.active and policy.owned_latch and manager.main.stream_backend.paced and policy.xr_clock)
	assert(manager.renderer.callback.is_valid())
	manager.main.settings.host.ai_3d_depth_sync = true
	policy.update(manager)
	assert(not policy.active)
	manager.main.settings.host.ai_3d_depth_sync = false
	manager.main.settings.host.ai_3d_speed = 0
	policy.update(manager)
	assert(policy.active and not policy.xr_clock and manager.main.stream_backend.clock == 0)
	manager.main.stream_backend.paced = false # Native watchdog failure.
	policy.update(manager)
	assert(not policy.active and policy.failed)
	var starts := manager.main.stream_backend.starts
	policy.update(manager)
	assert(manager.main.stream_backend.starts == starts, "Do not fight the watchdog")
	# After a pause it comes back by itself, waiting longer after each failure.
	policy.clock_msec += 2000
	policy.update(manager)
	assert(policy.active and manager.main.stream_backend.paced)
	manager.main.stream_backend.paced = false
	policy.update(manager)
	starts = manager.main.stream_backend.starts
	policy.clock_msec += 2000
	policy.update(manager)
	assert(manager.main.stream_backend.starts == starts, "The second wait is longer")
	policy.clock_msec += 2000
	policy.update(manager)
	assert(policy.active)
	# Running well for a while makes the next wait short again.
	policy.clock_msec += 30000
	manager.main.stream_backend.paced = false
	policy.update(manager)
	policy.clock_msec += 2000
	policy.update(manager)
	assert(policy.active)
	manager.main.stream_backend.paced = false
	policy.update(manager)
	manager.main.is_streaming = false
	policy.update(manager)
	manager.main.is_streaming = true
	policy.update(manager)
	assert(policy.active)
	policy.stop(manager)
	manager.diagnostic_redraw_override = 0
	policy.update(manager)
	assert(not policy.active and not manager.main.stream_backend.owned)
	manager.diagnostic_redraw_override = -1
	policy.diagnostic_active = true
	policy.update(manager)
	assert(not policy.active)
	# Two-phase latch: flat SDR runs on the XR clock too, and switching it
	# restarts pacing.
	policy.diagnostic_active = false
	policy.update(manager)
	assert(policy.active and not policy.latched and manager.main.stream_backend.clock == 0)
	manager.main.settings.frame_pacing = AppSettings.PACING_LOW_LATENCY
	policy.update(manager)
	policy.update(manager)
	assert(policy.active and policy.latched and policy.xr_clock)
	assert(manager.main.stream_backend.two_phase and manager.main.stream_backend.clock == 1)
	manager.main.settings.frame_pacing = AppSettings.PACING_OFF
	policy.update(manager)
	assert(not policy.active)
	print("Stream pacing: AI/HDR release pacing, texture ownership transitions, depth-sync exclusion and watchdog fallback passed")
	quit()
