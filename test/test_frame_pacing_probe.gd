extends SceneTree

class Backend extends RefCounted:
	var gated := false
	var gate_ticks := 0
	var owned := false
	var display_paced := false
	var capacity := 2
	var clock := 0
	func configure_display_pacing(enabled: bool, queue_capacity: int = 2, xr_clock: bool = false, _two_phase: bool = false) -> bool:
		clock = int(xr_clock)
		capacity = queue_capacity
		display_paced = enabled
		return true
	func get_display_pacing_clock() -> int: return clock if display_paced else -1
	func get_display_pacing_capacity() -> int: return capacity if display_paced else 0
	func is_display_pacing_active() -> bool: return display_paced
	func set_xr_owned_latch(enabled: bool) -> bool:
		owned = enabled
		return true
	func configure_presentation_gate(enabled: bool) -> bool:
		gated = enabled
		return true
	func tick_presentation_gate(_target: int, _period: int) -> void:
		gate_ticks += 1
	func native_frame_latch_callback() -> Callable:
		return Callable(self, "latch_state")
	func latch_state() -> Dictionary:
		return {}
	func get_presented_frame_number() -> int: return 42
	func get_frames_decoded() -> int: return 50
	func get_decode_queue_size() -> int: return 2

class Renderer extends RefCounted:
	var timing_samples := 0
	var latch_callback := Callable()
	func set_frame_latch_callback(callback: Callable) -> void:
		latch_callback = callback
	func sample_predicted_display_timing() -> Dictionary:
		timing_samples += 1
		return {"target": 9000000000000, "period": 8333333}

class RendererOwner extends RefCounted:
	var renderer := Renderer.new()
	var active := true
	var presentation_suspended := false
	func continuous_video_redraw() -> bool: return true

class Owner extends Node:
	var is_streaming := false
	var settings := {"host": {"stream_fps": 72, "ai_3d_speed": 0}}
	var display_refresh_rate := 72.0
	var stream_backend := Backend.new()
	var native_xr_renderer := RendererOwner.new()

func _init() -> void:
	var owner := Owner.new()
	var probe = preload("res://src/frame_pacing_probe.gd").new(owner)
	assert(not probe.begin(5).ok, "An idle app cannot provide video cadence")
	owner.is_streaming = true
	assert(probe.begin(5).ok)
	assert(not probe.begin(5).ok, "An active capture must not be overwritten")
	probe._process(0.01)
	assert(probe.result().rows[0].slice(1) == [42, 50, 2])
	assert(owner.native_xr_renderer.renderer.timing_samples == 1, "Active diagnostics must sample the runtime schedule")
	owner.is_streaming = false
	probe._process(0.01)
	assert(not probe.result().running)
	assert(not probe.result().metadata.ended_streaming)
	assert(owner.native_xr_renderer.renderer.timing_samples == 1, "Stopped diagnostics must not sample the runtime")
	owner.is_streaming = true
	owner.settings.host.ai_3d_speed = 3
	assert(not probe.begin(5, true).ok, "AI 3D must not use the buffer prototype")
	owner.settings.host.ai_3d_speed = 0
	assert(probe.begin(5, true).ok)
	assert(owner.stream_backend.gated)
	probe._process(0.01)
	assert(owner.stream_backend.gate_ticks == 1)
	owner.is_streaming = false
	probe._process(0.01)
	assert(not owner.stream_backend.gated, "Capture completion must disable the gate")
	owner.is_streaming = true
	assert(not probe.begin(5, true, true).ok, "Do not combine experiments")
	assert(probe.begin(5, false, true).ok)
	assert(owner.native_xr_renderer.renderer.latch_callback.is_valid())
	owner.is_streaming = false
	probe._process(0.01)
	assert(not owner.native_xr_renderer.renderer.latch_callback.is_valid(), "Stop must remove the render-thread callback")
	owner.is_streaming = true
	assert(not probe.begin(5, true, false, true).ok, "Exclusive latch must not combine with buffering")
	owner.settings["hdr_enabled"] = true
	assert(probe.begin(5, false, false, true).ok, "HDR uses the same coherent late frame snapshot")
	owner.is_streaming = false
	probe._process(0.01)
	owner.is_streaming = true
	owner.settings.hdr_enabled = false
	assert(probe.begin(5, false, false, true).ok)
	assert(owner.stream_backend.owned and owner.native_xr_renderer.renderer.latch_callback.is_valid())
	assert(probe.result().metadata.xr_owned_latch)
	owner.settings.host.ai_3d_speed = 3
	probe._process(0.01)
	assert(not probe.running and probe.result().metadata.buffer_mode_changed)
	assert(not owner.stream_backend.owned, "Mode change must restore decode-driven updates")
	assert(not owner.native_xr_renderer.renderer.latch_callback.is_valid())
	owner.settings.host.ai_3d_speed = 0
	assert(probe.begin(5, false, false, true).ok)
	probe._exit_tree()
	assert(not owner.stream_backend.owned, "Tree exit must restore updates even while capturing")
	probe.free()
	var paced = preload("res://src/frame_pacing_probe.gd").new(owner)
	owner.settings.host.ai_3d_speed = 3
	owner.settings.hdr_enabled = true
	assert(paced.begin(5, false, false, false, true, 5).ok, "Release pacing can preserve normal texture updates")
	assert(not owner.stream_backend.owned and owner.stream_backend.display_paced)
	assert(paced.metadata.ai_3d_speed == 3 and paced.metadata.hdr_requested)
	owner.is_streaming = false
	paced._process(0.01)
	owner.is_streaming = true
	owner.settings.host.ai_3d_speed = 0
	owner.settings.hdr_enabled = false
	assert(not paced.begin(5, false, false, true, true, 0).ok, "Timed surfaces require warmup")
	assert(paced.begin(5, false, false, true, true, 5).ok)
	assert(owner.stream_backend.display_paced and owner.stream_backend.owned)
	assert(paced.warming and paced.result().rows.is_empty())
	paced.started_us -= 6000000
	paced._process(0.01)
	assert(not paced.warming and paced.result().metadata.has("measurement_started_unix_us"))
	owner.native_xr_renderer.presentation_suspended = true
	paced._process(0.01)
	assert(not paced.running and paced.result().metadata.buffer_mode_changed)
	assert(not owner.stream_backend.display_paced and not owner.stream_backend.owned, "PCVR suspension must restore both modes")
	owner.native_xr_renderer.presentation_suspended = false
	assert(paced.begin(5, false, false, true, true, 5).ok)
	owner.stream_backend.display_paced = false
	paced._process(0.01)
	assert(not paced.running and paced.result().metadata.warmup_interrupted, "A missing platform callback must fail the capture")
	assert(not paced.begin(5, false, false, true, true, 5, 0).ok)
	assert(paced.begin(5, false, false, true, true, 5, 1).ok)
	assert(paced.metadata.display_queue_capacity == 1)
	owner.stream_backend.capacity = 2
	paced._process(0.01)
	assert(not paced.running and paced.metadata.buffer_mode_changed, "Capacity changes invalidate the run")
	assert(not paced.begin(5, false, false, false, true, 5, 2, true).ok)
	assert(paced.begin(5, false, false, true, true, 5, 2, true).ok)
	assert(paced.metadata.display_release_clock == 1)
	owner.stream_backend.clock = 0
	paced._process(0.01)
	assert(not paced.running and paced.metadata.buffer_mode_changed)
	paced.free()
	owner.free()
	print("Frame pacing probe tests passed")
	quit()
