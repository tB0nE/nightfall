extends Node
## Opt-in diagnostics: client sampling cadence, not physical panel presentation.
## No work or allocation occurs unless the local development bridge starts it.

var main: Node
var rows: Array = []
var running := false
var started_us := 0
var duration_us := 0
var metadata: Dictionary = {}
var native_trace: Dictionary = {}
var buffered := false
var late_latch := false
var xr_owned_latch := false
var display_paced := false
var two_phase_latch := false
var warming := false
var warmup_us := 0

func _init(owner: Node) -> void:
	main = owner
	set_process(false)

func begin(seconds: float, use_buffer: bool = false, use_late_latch: bool = false, use_xr_owned_latch: bool = false, use_display_pacing: bool = false, warmup_seconds: float = 0.0, queue_capacity: int = 2, xr_release_clock: bool = false, two_phase: bool = false) -> Dictionary:
	if running:
		return {"ok": false, "error": "A pacing capture is already running"}
	if queue_capacity not in [1, 2]:
		return {"ok": false, "error": "Display queue capacity must be one or two"}
	if two_phase and not xr_release_clock:
		return {"ok": false, "error": "The two-phase latch requires the XR release clock"}
	if xr_release_clock and (not use_display_pacing or not use_xr_owned_latch):
		return {"ok": false, "error": "XR release clock requires paced, XR-owned video"}
	if not main.is_streaming:
		return {"ok": false, "error": "Start a desktop stream first"}
	if int(use_buffer) + int(use_late_latch) + int(use_xr_owned_latch) > 1:
		return {"ok": false, "error": "Choose one handoff experiment at a time"}
	if use_display_pacing and (use_buffer or use_late_latch or warmup_seconds < 2.0):
		return {"ok": false, "error": "Display pacing requires its own release policy and at least two seconds of warmup"}
	if main.get("native_xr_renderer") and main.native_xr_renderer.get("pacing_policy") != null:
		main.native_xr_renderer.pacing_policy.stop(main.native_xr_renderer)
	if use_buffer or use_late_latch or use_xr_owned_latch:
		if ((use_buffer or use_late_latch) and int(main.settings.host.get("ai_3d_speed")) != 0) or main.settings.host.get("ai_3d_depth_sync") == true \
				or (main.has_method("browser_content_active") and main.browser_content_active()):
			return {"ok": false, "error": "Presentation buffer experiment requires flat desktop video with AI 3D off"}
		if not main.get("native_xr_renderer") or not main.native_xr_renderer.renderer \
				or not main.native_xr_renderer.renderer.has_method("sample_predicted_display_timing"):
			return {"ok": false, "error": "Presentation buffer requires runtime predicted-display timing"}
		if use_buffer and (not main.stream_backend.has_method("configure_presentation_gate") \
				or not main.stream_backend.configure_presentation_gate(true)):
			return {"ok": false, "error": "Presentation buffer requires the native external-surface decoder"}
	if use_late_latch or use_xr_owned_latch:
		if not main.native_xr_renderer.renderer.has_method("set_frame_latch_callback") \
				or not main.stream_backend.has_method("native_frame_latch_callback") \
				or not main.stream_backend.native_frame_latch_callback().is_valid():
			return {"ok": false, "error": "Late latch requires the native uploader and renderer APIs"}
	if use_xr_owned_latch:
		if not main.native_xr_renderer.active or main.native_xr_renderer.presentation_suspended:
			return {"ok": false, "error": "XR-owned latch requires active desktop presentation"}
		if not main.stream_backend.has_method("set_xr_owned_latch") or not main.stream_backend.set_xr_owned_latch(true):
			return {"ok": false, "error": "XR-owned latch requires the updated native GLES uploader"}
		if not main.native_xr_renderer.has_method("continuous_video_redraw") or not main.native_xr_renderer.continuous_video_redraw():
			main.stream_backend.set_xr_owned_latch(false)
			return {"ok": false, "error": "XR-owned latch requires continuous native XR copies"}
	if use_display_pacing and (not main.stream_backend.has_method("configure_display_pacing") or not main.stream_backend.configure_display_pacing(true, queue_capacity, xr_release_clock, two_phase)):
		main.stream_backend.set_xr_owned_latch(false)
		return {"ok": false, "error": "Android display pacing unavailable"}
	if main.get("native_xr_renderer") and main.native_xr_renderer.get("pacing_policy") != null:
		main.native_xr_renderer.pacing_policy.diagnostic_active = true
	two_phase_latch = two_phase and use_display_pacing
	if use_display_pacing and (main.stream_backend.get_display_pacing_capacity() != queue_capacity or main.stream_backend.get_display_pacing_clock() != int(xr_release_clock)):
		main.stream_backend.configure_display_pacing(false)
		main.stream_backend.set_xr_owned_latch(false)
		if main.native_xr_renderer.get("pacing_policy") != null:
			main.native_xr_renderer.pacing_policy.diagnostic_active = false
		return {"ok": false, "error": "Native display queue capacity differs from request"}
	buffered = use_buffer
	late_latch = use_late_latch
	xr_owned_latch = use_xr_owned_latch
	display_paced = use_display_pacing
	rows.clear()
	native_trace.clear()
	if late_latch or xr_owned_latch:
		main.native_xr_renderer.renderer.set_frame_latch_callback(main.stream_backend.native_frame_latch_callback())
	duration_us = int(clampf(seconds, 5.0, 180.0) * 1000000.0)
	metadata = {"stream_fps": main.settings.host.stream_fps,
		"ai_3d_speed": main.settings.host.get("ai_3d_speed"),
		"hdr_requested": main.settings.get("hdr_enabled") == true,
		"presentation_buffer": buffered,
		"xr_late_latch": late_latch,
		"xr_owned_latch": xr_owned_latch,
		"display_paced": display_paced,
		"two_phase": two_phase_latch,
		"display_release_clock": main.stream_backend.get_display_pacing_clock() if display_paced else -1,
		"display_queue_capacity": main.stream_backend.get_display_pacing_capacity() if display_paced else 0,
		"warmup_seconds": clampf(warmup_seconds, 0.0, 15.0),
		"frame_paced_gles": main.stream_backend.get_frame_paced_gles() if main.stream_backend.has_method("get_frame_paced_gles") else false,
		"display_hz": main.display_refresh_rate, "render_cap": Engine.max_fps,
		"columns": ["elapsed_us", "selected_frame", "decoded_frames", "decode_queue"],
		"measurement": "application frame sampling; not physical display scanout"}
	started_us = Time.get_ticks_usec()
	warmup_us = int(metadata.warmup_seconds * 1000000.0)
	warming = warmup_us > 0
	if not warming:
		_start_recording()
	running = true
	set_process(true)
	return {"ok": true, "metadata": metadata}

func _start_recording() -> void:
	warming = false
	if main.stream_backend.has_method("begin_frame_timing_trace"):
		main.stream_backend.begin_frame_timing_trace()
	if main.native_xr_renderer.renderer and main.native_xr_renderer.renderer.has_method("set_frame_timing_callback"):
		main.native_xr_renderer.renderer.set_frame_timing_callback(main.stream_backend.native_frame_timing_callback())
	metadata["measurement_started_unix_us"] = int(Time.get_unix_time_from_system() * 1000000.0)
	started_us = Time.get_ticks_usec()

func _process(_delta: float) -> void:
	var elapsed := Time.get_ticks_usec() - started_us
	var mode_changed: bool = (buffered or late_latch or xr_owned_latch) and (((buffered or late_latch) and int(main.settings.host.get("ai_3d_speed")) != 0) \
		or main.settings.host.get("ai_3d_depth_sync") == true \
		or (main.has_method("browser_content_active") and main.browser_content_active()) \
		or (xr_owned_latch and (not main.native_xr_renderer.active or main.native_xr_renderer.presentation_suspended)))
	mode_changed = mode_changed or ((display_paced or xr_owned_latch) and (main.settings.host.get("ai_3d_speed") != metadata.ai_3d_speed or (main.settings.get("hdr_enabled") == true) != metadata.hdr_requested))
	mode_changed = mode_changed or (display_paced and (not main.stream_backend.is_display_pacing_active() or main.stream_backend.get_display_pacing_capacity() != metadata.display_queue_capacity or main.stream_backend.get_display_pacing_clock() != metadata.display_release_clock))
	if (not warming and elapsed >= duration_us) or rows.size() >= 40000 or not main.is_streaming or mode_changed:
		running = false
		set_process(false)
		metadata["ended_streaming"] = main.is_streaming
		metadata["buffer_mode_changed"] = mode_changed
		metadata["warmup_interrupted"] = warming
		if main.get("native_xr_renderer") and main.native_xr_renderer.renderer \
				and main.native_xr_renderer.renderer.has_method("set_frame_timing_callback"):
			main.native_xr_renderer.renderer.set_frame_timing_callback(Callable())
		if not warming and main.stream_backend.has_method("end_frame_timing_trace"):
			native_trace = main.stream_backend.end_frame_timing_trace()
		_stop_modes()
		return
	if warming:
		if elapsed >= warmup_us:
			_start_recording()
		return
	var backend = main.stream_backend
	if main.get("native_xr_renderer") and main.native_xr_renderer.renderer \
			and main.native_xr_renderer.renderer.has_method("sample_predicted_display_timing"):
		var timing = main.native_xr_renderer.renderer.sample_predicted_display_timing()
		if buffered and timing is Dictionary and timing.has("target"):
			backend.tick_presentation_gate(int(timing.target), int(timing.period))
	if backend.has_method("sample_latched_frame"):
		backend.sample_latched_frame()
	rows.append([elapsed, backend.get_presented_frame_number(),
		backend.get_frames_decoded(), backend.get_decode_queue_size()])

func result() -> Dictionary:
	return {"ok": true, "running": running, "metadata": metadata, "rows": rows, "native_trace": native_trace}

func _stop_modes() -> void:
	if is_instance_valid(main) and main.get("native_xr_renderer") and main.native_xr_renderer.get("pacing_policy") != null:
		main.native_xr_renderer.pacing_policy.diagnostic_active = false
	if display_paced and is_instance_valid(main) and main.stream_backend:
		main.stream_backend.configure_display_pacing(false)
	if xr_owned_latch and is_instance_valid(main) and main.stream_backend:
		main.stream_backend.set_xr_owned_latch(false)
	if (late_latch or xr_owned_latch) and is_instance_valid(main) and main.get("native_xr_renderer") and main.native_xr_renderer.renderer:
		main.native_xr_renderer.renderer.set_frame_latch_callback(Callable())
	if buffered and is_instance_valid(main) and main.stream_backend:
		main.stream_backend.configure_presentation_gate(false)

func _exit_tree() -> void:
	_stop_modes()
