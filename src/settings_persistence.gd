class_name SettingsPersistence
extends RefCounted

## ConfigFile encoding and legacy migrations for typed settings objects.
## This codec does not touch UI, renderers, stream sessions, or filesystem paths.

const BRIGHTNESS_VALUES: Array = [-20, -10, 0, 10, 20]
const PICTURE_SCALE_VALUES: Array = [50, 75, 100, 125, 150]
# The renderer allows up to +24 dB; a soft limiter keeps loud passages from clipping.
const AUDIO_BOOST_VALUES: Array = [0, 3, 6, 9, 12, 15, 18, 21, 24]
## Stereo, 5.1, 7.1.
const SURROUND_CHANNELS: Array = [2, 6, 8]
const SURROUND_LABELS: Array = ["Off", "5.1", "7.1"]

static func write_app(config: ConfigFile, settings: AppSettings) -> void:
	config.set_value("stream", "frame_pacing", settings.frame_pacing)
	config.set_value("screen", "crop_mode", settings.screen_crop_mode)
	config.set_value("screen", "key_mode", settings.screen_key_mode)
	config.set_value("screen", "host_background", settings.screen_host_background)
	config.set_value("screen", "key_tolerance", settings.screen_key_tolerance)
	config.set_value("screen", "crt_mode", settings.screen_crt_mode)
	config.set_value("meta", "settings_version", AppSettings.APP_STATE_VERSION)
	config.set_value("browser", "resolution", settings.browser_resolution)
	config.set_value("screen", "bezel", settings.bezel_enabled)
	config.set_value("screen", "passthrough_enabled", settings.passthrough_enabled)
	config.set_value("screen", "background_mode", settings.background_mode)
	config.set_value("screen", "background_room", settings.background_room)
	config.set_value("screen", "sharpen_mode", settings.sharpen_mode)
	config.set_value("screen", "brightness_pct", settings.brightness_pct)
	config.set_value("screen", "contrast_pct", settings.contrast_pct)
	config.set_value("screen", "gamma_pct", settings.gamma_pct)
	config.set_value("screen", "ambient_gain", settings.ambient_gain)
	config.set_value("screen", "ambient_mode", settings.ambient_mode)
	config.set_value("screen", "ambient_color", settings.ambient_color)
	config.set_value("screen", "eye_resolution_auto", settings.eye_resolution_auto)
	config.set_value("screen", "eye_resolution_strength", settings.eye_resolution_strength)
	config.set_value("screen", "cursor_mode", settings.cursor_mode)
	config.set_value("screen", "pointer_steady", settings.pointer_steady)
	config.set_value("screen", "double_click_mode", settings.double_click_mode)
	config.set_value("controller", "grip_scroll", settings.grip_scroll_enabled)
	config.set_value("controller", "button_guide", settings.button_guide_enabled)
	config.set_value("controller", "models", settings.controller_models_enabled)
	config.set_value("controller", "mouse_follows_pointer", settings.mouse_follows_pointer)
	config.set_value("screen", "high_refresh_rates", settings.high_refresh_rates)
	config.set_value("screen", "passthrough_fade_pct", settings.passthrough_fade_pct)
	config.set_value("screen", "h264_high_bitrate", settings.h264_high_bitrate)
	config.set_value("screen", "extended_bitrate_limits", settings.extended_bitrate_limits)
	config.set_value("screen", "codec_preference", settings.codec_preference)
	config.set_value("screen", "grid_mode_enabled", settings.grid_mode_enabled)
	config.set_value("screen", "placement_grid_shape", settings.placement_grid_shape)
	config.set_value("screen", "placement_grid_spacing", settings.placement_grid_spacing)
	config.set_value("screen", "placement_grid_curve", settings.placement_grid_curve)
	config.set_value("screen", "secondary_screens_locked", settings.secondary_screens_locked)
	config.set_value("diagnostics", "performance_overlay", settings.performance_overlay_enabled)
	config.set_value("ai_3d", "gpu_priority_mode", settings.ai_3d_gpu_priority)
	config.set_value("controller", "hand_tracking_enabled", settings.tracking_mode)
	config.set_value("stream", "auto_reconnect", settings.auto_reconnect_enabled)
	config.set_value("stream", "quick_start", settings.quick_start_enabled)
	config.set_value("stream", "audio_boost_db", settings.audio_boost_db)
	config.set_value("stream", "android_audio_output", settings.android_audio_output)
	config.set_value("stream", "surround_channels", settings.surround_channels)
	config.set_value("stream", "microphone", settings.microphone_enabled)
	config.set_value("stream", "idle_timeout_min", settings.idle_timeout_min)
	config.set_value("local_capture", "restore_token", settings.pipewire_restore_token)
	config.set_value("stream", "usb_link_enabled", settings.usb_link_enabled)
	config.set_value("stream", "hdr_enabled", settings.hdr_enabled)
	config.set_value("stream", "multipath_enabled", settings.multipath_enabled)
	config.set_value("general", "language", settings.language)

static func read_app(
		config: ConfigFile,
		settings: AppSettings,
		passthrough_supported: bool,
		sharpen_choices: Array) -> Dictionary:
	# Saved before 0.9.3 as balanced_pacing: on stays Balanced; off was the
	# old default, so it moves to the new default, Low Latency.
	settings.frame_pacing = int(config.get_value("stream", "frame_pacing",
		AppSettings.PACING_BALANCED if config.get_value("stream", "balanced_pacing", false) else AppSettings.PACING_LOW_LATENCY))
	settings.screen_crop_mode = clampi(int(config.get_value("screen", "crop_mode", AppSettings.DEFAULT_SCREEN_CROP_MODE)), 0, ScreenImageOptions.CROP_LABELS.size() - 1)
	settings.screen_host_background = bool(config.get_value("screen", "host_background", false))
	settings.screen_key_mode = clampi(int(config.get_value("screen", "key_mode", 0)), 0, 3)
	settings.screen_key_tolerance = clampi(int(config.get_value("screen", "key_tolerance", 1)), 0, 2)
	settings.screen_crt_mode = clampi(int(config.get_value("screen", "crt_mode", 0)), 0, ScreenImageOptions.CRT_LABELS.size() - 1)
	settings.bezel_enabled = config.get_value(
		"screen", "bezel", AppSettings.DEFAULT_BEZEL_ENABLED)
	var browser_resolution = config.get_value("browser", "resolution", AppSettings.DEFAULT_BROWSER_RESOLUTION)
	settings.browser_resolution = browser_resolution if typeof(browser_resolution) == TYPE_INT and browser_resolution in [0, 1] else AppSettings.DEFAULT_BROWSER_RESOLUTION
	settings.background_mode = config.get_value(
		"screen", "background_mode", AppSettings.DEFAULT_BACKGROUND_MODE)
	var room = config.get_value("screen", "background_room", "")
	settings.background_room = room if room is String else ""

	var result := {"current_passthrough_value": null}
	# The current key takes precedence when both formats exist. Old files stored
	# passthrough and background together as 0=on, 1-5=background while off.
	if config.has_section_key("screen", "passthrough_enabled"):
		var raw_saved = config.get_value(
			"screen", "passthrough_enabled", AppSettings.DEFAULT_PASSTHROUGH_ENABLED)
		settings.passthrough_enabled = raw_saved and passthrough_supported
		result.current_passthrough_value = raw_saved
	elif config.has_section_key("screen", "passthrough"):
		var old := clampi(config.get_value("screen", "passthrough", 0), 0, 5)
		if passthrough_supported:
			settings.passthrough_enabled = old == 0
			settings.background_mode = maxi(old - 1, 0)
		else:
			settings.passthrough_enabled = false
			settings.background_mode = old
	else:
		settings.passthrough_enabled = AppSettings.DEFAULT_PASSTHROUGH_ENABLED and passthrough_supported

	var max_sharpen_mode: int = sharpen_choices.max() if not sharpen_choices.is_empty() else 0
	settings.sharpen_mode = clampi(config.get_value(
		"screen", "sharpen_mode", AppSettings.DEFAULT_SHARPEN_MODE), 0, max_sharpen_mode)
	if not sharpen_choices.has(settings.sharpen_mode):
		settings.sharpen_mode = AppSettings.DEFAULT_SHARPEN_MODE
	settings.brightness_pct = config.get_value(
		"screen", "brightness_pct", AppSettings.DEFAULT_BRIGHTNESS_PCT)
	if not settings.brightness_pct is int or settings.brightness_pct < -20 or settings.brightness_pct > 20:
		settings.brightness_pct = AppSettings.DEFAULT_BRIGHTNESS_PCT
	settings.contrast_pct = config.get_value(
		"screen", "contrast_pct", AppSettings.DEFAULT_CONTRAST_PCT)
	if not settings.contrast_pct is int or settings.contrast_pct < 50 or settings.contrast_pct > 150:
		settings.contrast_pct = AppSettings.DEFAULT_CONTRAST_PCT
	settings.gamma_pct = config.get_value(
		"screen", "gamma_pct", AppSettings.DEFAULT_GAMMA_PCT)
	if not settings.gamma_pct is int or settings.gamma_pct < 50 or settings.gamma_pct > 150:
		settings.gamma_pct = AppSettings.DEFAULT_GAMMA_PCT
	var gain = config.get_value("screen", "ambient_gain", 1.0)
	settings.ambient_gain = clampf(float(gain), 0.0, 2.0) if (gain is float or gain is int) and is_finite(float(gain)) else 1.0
	var grip_scroll = config.get_value("controller", "grip_scroll", false)
	settings.grip_scroll_enabled = grip_scroll if grip_scroll is bool else false
	var button_guide = config.get_value("controller", "button_guide", true)
	settings.button_guide_enabled = button_guide if button_guide is bool else true
	var controller_models = config.get_value("controller", "models", true)
	settings.controller_models_enabled = controller_models if controller_models is bool else true
	settings.ambient_mode = clampi(
		config.get_value("screen", "ambient_mode", AppSettings.DEFAULT_AMBIENT_MODE), 0, 3)
	settings.eye_resolution_auto = bool(config.get_value("screen", "eye_resolution_auto", true))
	settings.eye_resolution_strength = clampi(int(config.get_value("screen", "eye_resolution_strength",
		AppSettings.DEFAULT_EYE_RESOLUTION_STRENGTH)), 1, EyeResolution.STRENGTH_SHARPNESS.size())
	settings.ambient_color = clampi(
		config.get_value("screen", "ambient_color", AppSettings.DEFAULT_AMBIENT_COLOR), 0, 5)
	settings.cursor_mode = config.get_value(
		"screen", "cursor_mode", AppSettings.DEFAULT_CURSOR_MODE)
	var saved_steady = config.get_value(
		"screen", "pointer_steady", AppSettings.DEFAULT_POINTER_STEADY)
	if saved_steady is bool:
		settings.pointer_steady = 1 if saved_steady else 0
	else:
		settings.pointer_steady = clampi(int(saved_steady), 0, 3)
	settings.double_click_mode = clampi(config.get_value(
		"screen", "double_click_mode", AppSettings.DEFAULT_DOUBLE_CLICK_MODE), 0, 1)
	settings.mouse_follows_pointer = bool(config.get_value(
		"controller", "mouse_follows_pointer", AppSettings.DEFAULT_MOUSE_FOLLOWS_POINTER))
	settings.high_refresh_rates = bool(config.get_value(
		"screen", "high_refresh_rates", AppSettings.DEFAULT_HIGH_REFRESH_RATES))
	var fade := int(config.get_value("screen", "passthrough_fade_pct", AppSettings.DEFAULT_PASSTHROUGH_FADE_PCT))
	settings.passthrough_fade_pct = clampi(fade, 0, 100)
	settings.h264_high_bitrate = config.get_value("screen", "h264_high_bitrate", false) == true
	settings.extended_bitrate_limits = config.get_value("screen", "extended_bitrate_limits", false) == true
	settings.codec_preference = config.get_value(
		"screen", "codec_preference", AppSettings.DEFAULT_CODEC_PREFERENCE)
	settings.grid_mode_enabled = config.get_value(
		"screen", "grid_mode_enabled", AppSettings.DEFAULT_GRID_MODE_ENABLED)
	settings.performance_overlay_enabled = config.get_value(
		"diagnostics", "performance_overlay", AppSettings.DEFAULT_PERFORMANCE_OVERLAY_ENABLED)
	settings.placement_grid_shape = clampi(int(config.get_value("screen", "placement_grid_shape", 1)), 0, 2)
	var spacing := float(config.get_value("screen", "placement_grid_spacing", 0.1))
	settings.placement_grid_spacing = spacing if spacing in [0.05, 0.1, 0.2] else 0.1
	settings.placement_grid_curve = clampi(int(config.get_value("screen", "placement_grid_curve", 0)), 0, 100)
	settings.secondary_screens_locked = bool(config.get_value("screen", "secondary_screens_locked", false))

	# "gpu_priority_mode" is 0 Stream / 1 Adaptive / 2 AI 3D. Older saves only have
	# "gpu_priority" (0 Stream / 1 AI 3D), so map that across when the new key is absent.
	if config.has_section_key("ai_3d", "gpu_priority_mode"):
		settings.ai_3d_gpu_priority = clampi(config.get_value("ai_3d", "gpu_priority_mode"), 0, 2)
	else:
		var legacy_priority := clampi(config.get_value(
			"ai_3d", "gpu_priority", AppSettings.DEFAULT_AI_3D_GPU_PRIORITY), 0, 1)
		settings.ai_3d_gpu_priority = 2 if legacy_priority == 1 else 0
	var raw_tracking = config.get_value(
		"controller", "hand_tracking_enabled", AppSettings.DEFAULT_TRACKING_MODE)
	settings.tracking_mode = (1 if raw_tracking else 0) if raw_tracking is bool else int(raw_tracking)
	settings.auto_reconnect_enabled = config.get_value(
		"stream", "auto_reconnect", AppSettings.DEFAULT_AUTO_RECONNECT_ENABLED)
	settings.quick_start_enabled = config.get_value(
		"stream", "quick_start", AppSettings.DEFAULT_QUICK_START_ENABLED)
	settings.audio_boost_db = config.get_value(
		"stream", "audio_boost_db", AppSettings.DEFAULT_AUDIO_BOOST_DB)
	settings.audio_boost_db = clampi(int(settings.audio_boost_db), 0, 24)
	settings.android_audio_output = clampi(int(config.get_value("stream", "android_audio_output", 0)), 0, 1)
	settings.surround_channels = int(config.get_value("stream", "surround_channels", 2))
	if settings.surround_channels not in SURROUND_CHANNELS: settings.surround_channels = 2
	settings.microphone_enabled = config.get_value(
		"stream", "microphone", AppSettings.DEFAULT_MICROPHONE_ENABLED) == true
	settings.idle_timeout_min = config.get_value(
		"stream", "idle_timeout_min", AppSettings.DEFAULT_IDLE_TIMEOUT_MIN)
	settings.pipewire_restore_token = config.get_value(
		"local_capture", "restore_token", AppSettings.DEFAULT_PIPEWIRE_RESTORE_TOKEN)
	settings.usb_link_enabled = config.get_value(
		"stream", "usb_link_enabled", AppSettings.DEFAULT_USB_LINK_ENABLED)
	settings.hdr_enabled = config.get_value(
		"stream", "hdr_enabled", AppSettings.DEFAULT_HDR_ENABLED)
	settings.multipath_enabled = config.get_value(
		"stream", "multipath_enabled", AppSettings.DEFAULT_MULTIPATH_ENABLED) == true
	settings.language = str(config.get_value("general", "language", AppSettings.DEFAULT_LANGUAGE))
	return result

static func write_host(config: ConfigFile, section: String, host: HostSettings) -> void:
	config.set_value(section, "host_settings_version", HostSettings.HOST_STATE_VERSION)
	config.set_value(section, "fps", host.stream_fps)
	config.set_value(section, "resolution_scale_pct", host.resolution_scale_pct)
	config.set_value(section, "native_resolution", [host.native_resolution.x, host.native_resolution.y])
	config.set_value(section, "is_polaris_host", host.is_polaris_host)
	config.set_value(section, "default_resolution_selected", host.default_resolution_selected)
	config.set_value(section, "resolution_idx", host.resolution_idx)
	config.set_value(section, "sbs_mode", host.sbs_mode)
	config.set_value(section, "sbs_last_mode", host.sbs_last_mode)
	config.set_value(section, "ai_3d_model", host.ai_3d_model)
	config.set_value(section, "ai_3d_gpu_api", host.ai_3d_gpu_api)
	config.set_value(section, "ai_3d_speed", host.ai_3d_speed)
	# Distinguishes the current four-value speed range from the historical five-value range.
	config.set_value(section, "ai_3d_speed_v2", true)
	config.set_value(section, "ai_3d_debug", host.ai_3d_debug)
	config.set_value(section, "ai_3d_process_debug", host.ai_3d_process_debug)
	config.set_value(section, "ai_3d_process_debug_v2", true)
	config.set_value(section, "ai_3d_last_mode", host.ai_3d_last_mode)
	config.set_value(section, "ai_3d_backend_pref", host.ai_3d_backend_pref)
	config.set_value(section, "ai_3d_hz_cap", host.ai_3d_hz_cap)
	config.set_value(section, "ai_3d_separation_pct", host.ai_3d_separation_pct)
	config.set_value(section, "ai_3d_convergence_pct", host.ai_3d_convergence_pct)
	config.set_value(section, "ai_3d_cursor_position_v2", host.ai_3d_cursor_position)
	config.set_value(section, "ai_3d_depth_sync", host.ai_3d_depth_sync)
	config.set_value(section, "ai_3d_edge_alignment", host.ai_3d_edge_alignment)
	config.set_value(section, "ai_3d_contour_cleanup", host.ai_3d_contour_cleanup)
	config.set_value(section, "ai_3d_meteor_declined", host.ai_3d_meteor_declined)
	config.set_value(section, "virtual_display_count", host.virtual_display_count)
	config.set_value(section, "virtual_only", host.virtual_only)
	config.set_value(section, "start_screen", host.start_screen)
	config.set_value(section, "start_virtual_size", [host.start_virtual_size.x, host.start_virtual_size.y])
	config.set_value(section, "start_virtual_refresh", host.start_virtual_refresh)
	config.set_value(section, "virtual_refresh_supported", host.virtual_refresh_supported)
	config.set_value(section, "known_monitors", host.known_monitors)
	config.set_value(section, "last_primary", host.last_primary)
	config.set_value(section, "codec_bitrates", host.codec_bitrates)
	config.set_value(section, "bitrate_mbps", host.bitrate_mbps)
	config.set_value(section, "bitrate_idx", host.bitrate_idx)
	config.set_value(section, "double_h", host.double_h)

static func read_host(
		config: ConfigFile,
		section: String,
		host: HostSettings,
		fps_rates: Array,
		resolution_scale_options: Array,
		resolution_count: int,
		ai_model_count: int) -> void:
	host.stream_fps = int(config.get_value(section, "fps", HostSettings.DEFAULT_STREAM_FPS))
	if not fps_rates.has(host.stream_fps):
		host.stream_fps = HostSettings.DEFAULT_STREAM_FPS
	host.resolution_scale_pct = config.get_value(section, "resolution_scale_pct", 100)
	if not resolution_scale_options.has(host.resolution_scale_pct):
		host.resolution_scale_pct = 100
	var native_arr = config.get_value(section, "native_resolution", [1920, 1080])
	host.native_resolution = Vector2i(native_arr[0], native_arr[1])
	host.is_polaris_host = config.get_value(section, "is_polaris_host", false)
	host.default_resolution_selected = config.get_value(section, "default_resolution_selected", false) == true
	host.resolution_idx = clampi(config.get_value(section, "resolution_idx", 1), 0, resolution_count - 1)
	host.bitrate_idx = clampi(int(config.get_value(section, "bitrate_idx", -1)), -1, 10)
	host.codec_bitrates = {}
	var profiles = config.get_value(section, "codec_bitrates", {})
	if profiles is Dictionary:
		for choice in VideoEncodingOptions.CHOICES:
			var saved = profiles.get(str(choice))
			if saved is int and saved >= 0:
				host.codec_bitrates[str(choice)] = VideoEncodingOptions.clamp_bitrate(saved, choice)
	var custom_bitrate = config.get_value(section, "bitrate_mbps", 0)
	host.bitrate_mbps = clampi(custom_bitrate, HostSettings.MIN_MANUAL_BITRATE_MBPS, HostSettings.MAX_MANUAL_BITRATE_MBPS) if custom_bitrate is int and custom_bitrate > 0 else 0
	host.double_h = config.get_value(section, "double_h", false)
	host.ai_3d_gpu_api = clampi(int(config.get_value(section, "ai_3d_gpu_api", 0)), 0, 1)
	if config.has_section_key(section, "sbs_mode"):
		host.sbs_mode = clampi(config.get_value(section, "sbs_mode", 0), 0, 2)
		if config.has_section_key(section, "ai_3d_speed"):
			# ai_3d_models is back to its original 5-entry indexing (2026-08-28,
			# see its own comment) - no migration needed here, same as before
			# the brief 3-entry detour.
			host.ai_3d_model = clampi(config.get_value(section, "ai_3d_model", 0), 0, ai_model_count - 1)
			host.ai_3d_debug = clampi(config.get_value(section, "ai_3d_debug", 0), 0, 4)
			var process_stage = clampi(config.get_value(section, "ai_3d_process_debug", 5), 0, 5)
			host.ai_3d_process_debug = process_stage if config.has_section_key(section, "ai_3d_process_debug_v2") \
				else (process_stage + 1 if process_stage >= 2 else process_stage)
			host.ai_3d_last_mode = clampi(config.get_value(section, "ai_3d_last_mode", 1), 1, 3)
			host.ai_3d_backend_pref = 1 if config.get_value(section, "ai_3d_backend_pref", 2) == 1 else 2
			host.ai_3d_hz_cap = config.get_value(section, "ai_3d_hz_cap", 20)
			if not [12, 15, 20, 30, 40, 60].has(host.ai_3d_hz_cap):
				host.ai_3d_hz_cap = 20
			host.ai_3d_separation_pct = config.get_value(section, "ai_3d_separation_pct", 75)
			if host.ai_3d_separation_pct < 50 or host.ai_3d_separation_pct > 100:
				host.ai_3d_separation_pct = 75
			host.ai_3d_convergence_pct = config.get_value(section, "ai_3d_convergence_pct", 50)
			if host.ai_3d_convergence_pct < 30 or host.ai_3d_convergence_pct > 70:
				host.ai_3d_convergence_pct = 50
			if config.has_section_key(section, "ai_3d_cursor_position_v2"):
				host.ai_3d_cursor_position = clampi(config.get_value(section, "ai_3d_cursor_position_v2", 0), -1, 1)
			else:
				# Migrate the short-lived seven-position control: old Default,
				# Right, and Right+ are the new Left, Default, and Right.
				host.ai_3d_cursor_position = clampi(config.get_value(section, "ai_3d_cursor_position", 1) - 1, -1, 1)
			host.ai_3d_depth_sync = bool(config.get_value(section, "ai_3d_depth_sync", false))
			host.ai_3d_edge_alignment = bool(config.get_value(section, "ai_3d_edge_alignment", true))
			host.ai_3d_contour_cleanup = bool(config.get_value(section, "ai_3d_contour_cleanup", true))
			host.ai_3d_meteor_declined = bool(config.get_value(section, "ai_3d_meteor_declined", false))
			host.virtual_display_count = int(config.get_value(section, "virtual_display_count", 0))
			host.virtual_only = bool(config.get_value(section, "virtual_only", false))
			host.start_screen = str(config.get_value(section, "start_screen", ""))
			var start_size = config.get_value(section, "start_virtual_size", [0, 0])
			host.start_virtual_size = Vector2i(int(start_size[0]), int(start_size[1])) if start_size is Array and start_size.size() == 2 else Vector2i.ZERO
			host.start_virtual_refresh = int(config.get_value(section, "start_virtual_refresh", 0))
			host.virtual_refresh_supported = bool(config.get_value(section, "virtual_refresh_supported", false))
			var known = config.get_value(section, "known_monitors", [])
			host.known_monitors = known if known is Array else []
			var last = config.get_value(section, "last_primary", {})
			host.last_primary = last if last is Dictionary else {}
			if config.has_section_key(section, "ai_3d_speed_v2"):
				host.ai_3d_speed = clampi(config.get_value(section, "ai_3d_speed", 1), 0, 3)
			else:
				# Migrate the pre-2026-08-25 5-label range (Off/Auto/Fast/
				# Fastest/Standard, 0-4) to the new 4-label range
				# (Off/Auto/Fast/Standard, 0-3) - old index 3 (Fastest,
				# removed - near-identical to Fast on-device) falls back to
				# Fast (new index 2); old index 4 (Standard) shifts down to
				# new index 3. 0/1/2 (Off/Auto/Fast) are unchanged.
				var old_speed = clampi(config.get_value(section, "ai_3d_speed", 1), 0, 4)
				match old_speed:
					3: host.ai_3d_speed = 2 # Fastest -> Fast
					4: host.ai_3d_speed = 3 # Standard (shifted)
					_: host.ai_3d_speed = old_speed # Off/Auto/Fast unchanged
		elif config.has_section_key(section, "ai_3d_model"):
			# Migrate the old 4-control config format (2026-08-24 collapse to
			# two controls - see settings_controller.gd's ai_3d_speed_labels/
			# ai_3d_models comment) - old ai_3d_model was 0=Off plus 8 models
			# in a different order (Off, MiDaS-192, YOLO-256/320/384,
			# MiDaS-256, MiDaS-256-GPU, DA-V2-196/252); old ai_3d_quality was
			# 0=Auto/1=Fastest/2=Fast/3=Standard, with no on/off state of its
			# own (that lived in ai_3d_model==0 instead).
			var old_model = clampi(config.get_value(section, "ai_3d_model", 0), 0, 8)
			var old_quality = clampi(config.get_value(section, "ai_3d_quality", 0), 0, 3)
			host.ai_3d_debug = clampi(config.get_value(section, "ai_3d_debug", 0), 0, 4)
			var process_stage = clampi(config.get_value(section, "ai_3d_process_debug", 5), 0, 5)
			host.ai_3d_process_debug = process_stage if config.has_section_key(section, "ai_3d_process_debug_v2") \
				else (process_stage + 1 if process_stage >= 2 else process_stage)
			if old_model == 0:
				host.ai_3d_speed = 0
				host.ai_3d_model = 0
			else:
				match old_quality:
					1: host.ai_3d_speed = 2 # Fastest -> Fast (removed 2026-08-25)
					2: host.ai_3d_speed = 2 # Fast
					3: host.ai_3d_speed = 3 # Standard
					_: host.ai_3d_speed = 1 # Auto
				match old_model:
					1: host.ai_3d_model = 2 # MiDaS-192
					2: host.ai_3d_model = 3 # YOLO26-N-256 (removed, fallback MiDaS-256)
					3: host.ai_3d_model = 3 # YOLO26-N-320 (removed, fallback MiDaS-256)
					4: host.ai_3d_model = 3 # YOLO26-N-384 (removed, fallback MiDaS-256)
					5: host.ai_3d_model = 3 # MiDaS-256
					6: host.ai_3d_model = 0 # MiDaS-256-GPU
					7: host.ai_3d_model = 4 # DA-V2-196 (removed, fallback DA-V2-252)
					8: host.ai_3d_model = 4 # DA-V2-252
					_: host.ai_3d_model = 3 # MiDaS-256 (fallback)
		elif config.has_section_key(section, "ai_3d_mode"):
			# Migrate the old flat 0-6 "3D AI" cycle (2026-08-18 split into
			# independent controls) - 0=Off, 1=Fast, 2=Standard, 3=Fastest,
			# 4-6=DMap/-Raw/-Input debug views (always at Standard quality,
			# since the old scheme had no independent quality selection for
			# them). Lands on MiDaS-192 (model index 1) same as the
			# 2026-08-18 migration always did.
			var old = clampi(config.get_value(section, "ai_3d_mode", 0), 0, 6)
			host.ai_3d_debug = 0 if old < 4 else old - 3
			if old == 0:
				host.ai_3d_speed = 0
				host.ai_3d_model = 0
			else:
				host.ai_3d_model = 2 # MiDaS-192
				match old:
					1: host.ai_3d_speed = 2 # Fast
					3: host.ai_3d_speed = 2 # Fastest -> Fast (removed 2026-08-25)
					_: host.ai_3d_speed = 3 # Standard (old modes 0, 2, 4-6)
	elif config.has_section_key(section, "stereo_mode"):
		var old = clampi(config.get_value(section, "stereo_mode", 0), 0, 4)
		if old <= 2:
			host.sbs_mode = old
			host.ai_3d_speed = 0
		else:
			host.sbs_mode = 0
			host.ai_3d_model = 2 # MiDaS-192
			host.ai_3d_speed = 1 # Auto

	host.sbs_last_mode = clampi(int(config.get_value(section, "sbs_last_mode", maxi(host.sbs_mode, 1))), 1, 2)
