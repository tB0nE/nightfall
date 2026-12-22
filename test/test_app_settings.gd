extends SceneTree

func _init():
	_test_display_defaults()
	_test_display_reset()
	_test_general_defaults_and_reset()
	_test_host_defaults()
	_test_platform_policy()
	_test_app_persistence_round_trip()
	_test_legacy_app_migrations()
	_test_host_persistence_round_trip()
	_test_legacy_host_migrations()
	_test_controller_settings_persistence()
	_test_browser_resolution()
	print("All app_settings tests passed")
	quit()

func _test_browser_resolution() -> void:
	var settings := AppSettings.new()
	assert(settings.browser_resolution == 0)
	var config := ConfigFile.new()
	for invalid in [-1, 2, "1440p", true]:
		config.set_value("browser", "resolution", invalid)
		SettingsPersistence.read_app(config, settings, false, [0])
		assert(settings.browser_resolution == 0)
	settings.browser_resolution = 1
	settings.reset_general()
	assert(settings.browser_resolution == 0)

func _test_display_defaults() -> void:
	var settings := AppSettings.new()
	assert(settings.bezel_enabled)
	assert(settings.passthrough_enabled)
	assert(settings.background_mode == 0)
	assert(settings.sharpen_mode == 0)
	assert(settings.brightness_pct == 0)
	assert(settings.contrast_pct == 100)
	assert(settings.gamma_pct == 100)
	assert(settings.ambient_mode == 0)
	assert(settings.ambient_color == 0)

func _test_host_defaults() -> void:
	var host := AppSettings.new().host
	assert(host.stream_fps == 72)
	assert(host.ai_3d_speed == 1)
	assert(host.resolution_scale_pct == 100)
	assert(host.native_resolution == Vector2i(1920, 1080))
	assert(not host.is_polaris_host)
	assert(host.resolution_idx == 1)
	assert(host.bitrate_idx == -1)
	assert(not host.double_h)
	assert(host.sbs_mode == 0)
	assert(host.ai_3d_model == 0)
	assert(host.ai_3d_debug == 0)
	assert(not host.ai_3d_depth_view)
	assert(host.ai_3d_last_mode == 1)
	assert(host.ai_3d_backend_pref == 2)
	assert(host.ai_3d_hz_cap == 20)
	assert(not host.ai_3d_depth_sync)
	assert(host.ai_3d_edge_alignment)
	assert(host.ai_3d_contour_cleanup)
	assert(host.ai_3d_process_debug == 5)
	assert(host.ai_3d_separation_pct == 75)
	assert(host.ai_3d_convergence_pct == 50)
	assert(host.ai_3d_cursor_position == 0)

func _test_platform_policy() -> void:
	assert(SettingsPlatformPolicy.ai3d_options_locked("Android"))
	assert(not SettingsPlatformPolicy.ai3d_options_locked("Linux"))
	assert(SettingsPlatformPolicy.depth_gpu_priority_available("Android"))
	assert(not SettingsPlatformPolicy.depth_gpu_priority_available("Linux"))
	var labels := ["0%", "10%", "20%", "30%", "40%", "50%", "Runtime", "Runtime Quality"]
	assert(SettingsPlatformPolicy.sharpen_choices("Android", 6, 7, labels.size()) == [0, 6, 7])
	assert(SettingsPlatformPolicy.sharpen_choices("Linux", 6, 7, labels.size()) == range(8))
	assert(SettingsPlatformPolicy.sharpen_label("Android", 6, 6, 7, labels) == "Runtime")
	assert(SettingsPlatformPolicy.sharpen_label("Android", 7, 6, 7, labels) == "Runtime Quality")
	assert(SettingsPlatformPolicy.sharpen_label("Android", 4, 6, 7, labels) == "Off")
	assert(SettingsPlatformPolicy.sharpen_label("Linux", 4, 6, 7, labels) == "40%")

func _test_app_persistence_round_trip() -> void:
	var source := AppSettings.new()
	source.bezel_enabled = false
	source.browser_resolution = 1
	source.passthrough_enabled = true
	source.background_mode = 2
	source.sharpen_mode = 7
	source.brightness_pct = 20
	source.contrast_pct = 150
	source.gamma_pct = 75
	source.ambient_mode = 3
	source.ambient_color = 5
	source.cursor_mode = 0
	source.pointer_steady = 3
	source.double_click_mode = 1
	source.mouse_follows_pointer = true
	source.high_refresh_rates = true
	source.passthrough_fade_pct = 50
	source.codec_preference = 3
	source.grid_mode_enabled = false
	source.performance_overlay_enabled = true
	source.ai_3d_gpu_priority = 1
	source.tracking_mode = 1
	source.auto_reconnect_enabled = false
	source.quick_start_enabled = true
	source.audio_boost_db = 24
	source.android_audio_output = 1
	source.microphone_enabled = true
	source.hdr_enabled = true
	source.idle_timeout_min = 60
	source.pipewire_restore_token = "restore"
	var config := ConfigFile.new()
	source.balanced_pacing = true
	SettingsPersistence.write_app(config, source)
	assert(config.get_value("meta", "settings_version") == AppSettings.APP_STATE_VERSION)

	var loaded := AppSettings.new()
	SettingsPersistence.read_app(config, loaded, true, [0, 6, 7])
	assert(loaded.balanced_pacing and loaded.frame_pacing == AppSettings.PACING_BALANCED)
	# Low Latency is saved as such.
	source.frame_pacing = AppSettings.PACING_LOW_LATENCY
	var config_latch := ConfigFile.new()
	SettingsPersistence.write_app(config_latch, source)
	var loaded_latch := AppSettings.new()
	SettingsPersistence.read_app(config_latch, loaded_latch, true, [0, 6, 7])
	assert(loaded_latch.frame_pacing == AppSettings.PACING_LOW_LATENCY)
	# Saved before 0.9.3 as balanced_pacing = true: Balanced.
	var old := ConfigFile.new()
	old.set_value("stream", "balanced_pacing", true)
	var loaded_old := AppSettings.new()
	SettingsPersistence.read_app(old, loaded_old, true, [0, 6, 7])
	assert(loaded_old.frame_pacing == AppSettings.PACING_BALANCED)
	# Off before 0.9.3 was the old default, and nothing saved is a new
	# install: both get Low Latency. Off chosen in 0.9.3 stays Off.
	var old_off := ConfigFile.new()
	old_off.set_value("stream", "balanced_pacing", false)
	var loaded_old_off := AppSettings.new()
	SettingsPersistence.read_app(old_off, loaded_old_off, true, [0, 6, 7])
	assert(loaded_old_off.frame_pacing == AppSettings.PACING_LOW_LATENCY)
	var fresh := AppSettings.new()
	SettingsPersistence.read_app(ConfigFile.new(), fresh, true, [0, 6, 7])
	assert(fresh.frame_pacing == AppSettings.PACING_LOW_LATENCY)
	assert(AppSettings.new().frame_pacing == AppSettings.PACING_LOW_LATENCY)
	source.frame_pacing = AppSettings.PACING_OFF
	var config_off := ConfigFile.new()
	SettingsPersistence.write_app(config_off, source)
	var loaded_off := AppSettings.new()
	SettingsPersistence.read_app(config_off, loaded_off, true, [0, 6, 7])
	assert(loaded_off.frame_pacing == AppSettings.PACING_OFF)
	assert(loaded.android_audio_output == 1)
	assert(loaded.browser_resolution == 1)
	assert(not loaded.bezel_enabled)
	assert(loaded.passthrough_enabled)
	assert(loaded.background_mode == 2)
	assert(loaded.sharpen_mode == 7)
	assert(loaded.brightness_pct == 20)
	assert(loaded.contrast_pct == 150)
	assert(loaded.gamma_pct == 75)
	assert(loaded.ambient_mode == 3)
	assert(loaded.ambient_color == 5)
	assert(loaded.cursor_mode == 0)
	assert(loaded.pointer_steady == 3)
	assert(loaded.double_click_mode == 1)
	assert(loaded.mouse_follows_pointer)
	assert(loaded.high_refresh_rates)
	assert(loaded.passthrough_fade_pct == 50)
	assert(loaded.codec_preference == 3)
	assert(not loaded.grid_mode_enabled)
	assert(loaded.performance_overlay_enabled)
	assert(loaded.ai_3d_gpu_priority == 1)
	assert(loaded.tracking_mode == 1)
	assert(not loaded.auto_reconnect_enabled)
	assert(loaded.quick_start_enabled)
	assert(loaded.audio_boost_db == 24)
	assert(loaded.microphone_enabled)
	assert(loaded.hdr_enabled)
	assert(loaded.idle_timeout_min == 60)
	assert(loaded.pipewire_restore_token == "restore")

func _test_legacy_app_migrations() -> void:
	var config := ConfigFile.new()
	config.set_value("screen", "passthrough", 3)
	config.set_value("screen", "pointer_steady", true)
	config.set_value("screen", "brightness_pct", 13)
	config.set_value("screen", "contrast_pct", 13)
	config.set_value("screen", "gamma_pct", 13)
	config.set_value("screen", "sharpen_mode", 4)
	config.set_value("stream", "audio_boost_db", 7)
	var settings := AppSettings.new()
	SettingsPersistence.read_app(config, settings, true, [0, 6, 7])
	assert(not settings.passthrough_enabled)
	assert(settings.background_mode == 2)
	assert(settings.pointer_steady == 1)
	assert(settings.brightness_pct == 13)
	assert(settings.contrast_pct == 100)
	assert(settings.gamma_pct == 100)
	assert(settings.sharpen_mode == 0)
	assert(settings.audio_boost_db == 7)

	# Old saves stored 0 Stream / 1 AI 3D under "gpu_priority"; AI 3D is now 2.
	var legacy_ai_3d := ConfigFile.new()
	legacy_ai_3d.set_value("ai_3d", "gpu_priority", 1)
	var migrated := AppSettings.new()
	SettingsPersistence.read_app(legacy_ai_3d, migrated, true, [0, 6, 7])
	assert(migrated.ai_3d_gpu_priority == 2)
	var legacy_stream := ConfigFile.new()
	legacy_stream.set_value("ai_3d", "gpu_priority", 0)
	SettingsPersistence.read_app(legacy_stream, migrated, true, [0, 6, 7])
	assert(migrated.ai_3d_gpu_priority == 0)

func _test_host_persistence_round_trip() -> void:
	var source := HostSettings.new()
	source.stream_fps = 120
	source.resolution_scale_pct = 70
	source.native_resolution = Vector2i(3840, 2160)
	source.is_polaris_host = true
	source.resolution_idx = 3
	source.bitrate_idx = 7
	source.double_h = true
	source.sbs_mode = 2
	source.ai_3d_model = 4
	source.ai_3d_gpu_api = 1
	source.ai_3d_speed = 3
	source.ai_3d_debug = 2
	source.ai_3d_last_mode = 3
	source.ai_3d_backend_pref = 1
	source.ai_3d_hz_cap = 60
	source.ai_3d_separation_pct = 100
	source.ai_3d_convergence_pct = 60
	source.ai_3d_cursor_position = -1
	source.ai_3d_depth_sync = true
	source.ai_3d_edge_alignment = false
	source.ai_3d_contour_cleanup = false
	source.ai_3d_process_debug = 2
	var config := ConfigFile.new()
	SettingsPersistence.write_host(config, "host", source)
	assert(config.get_value("host", "host_settings_version") == HostSettings.HOST_STATE_VERSION)

	var loaded := HostSettings.new()
	SettingsPersistence.read_host(
		config, "host", loaded, [30, 60, 120], [100, 70, 50], 7, 5)
	assert(loaded.stream_fps == 120)
	assert(loaded.resolution_scale_pct == 70)
	assert(loaded.native_resolution == Vector2i(3840, 2160))
	assert(loaded.is_polaris_host)
	assert(loaded.resolution_idx == 3)
	assert(loaded.bitrate_idx == 7)
	assert(loaded.double_h)
	assert(loaded.sbs_mode == 2)
	assert(loaded.ai_3d_model == 4)
	assert(loaded.ai_3d_gpu_api == 1)
	assert(loaded.ai_3d_speed == 3)
	assert(loaded.ai_3d_debug == 2)
	assert(loaded.ai_3d_last_mode == 3)
	assert(loaded.ai_3d_backend_pref == 1)
	assert(loaded.ai_3d_hz_cap == 60)
	assert(loaded.ai_3d_separation_pct == 100)
	assert(loaded.ai_3d_convergence_pct == 60)
	assert(loaded.ai_3d_cursor_position == -1)
	assert(loaded.ai_3d_depth_sync)
	assert(not loaded.ai_3d_edge_alignment)
	assert(not loaded.ai_3d_contour_cleanup)
	assert(loaded.ai_3d_process_debug == 2)

func _test_legacy_host_migrations() -> void:
	var config := ConfigFile.new()
	config.set_value("old-speed", "sbs_mode", 0)
	config.set_value("old-speed", "ai_3d_model", 2)
	config.set_value("old-speed", "ai_3d_speed", 4)
	config.set_value("old-speed", "ai_3d_cursor_position", 2)
	config.set_value("old-speed", "ai_3d_hz_cap", 99)
	var old_speed := HostSettings.new()
	SettingsPersistence.read_host(
		config, "old-speed", old_speed, [30, 60], [100], 7, 5)
	assert(old_speed.ai_3d_edge_alignment)
	assert(old_speed.ai_3d_contour_cleanup)
	assert(old_speed.ai_3d_speed == 3)
	assert(old_speed.ai_3d_cursor_position == 1)
	assert(old_speed.ai_3d_hz_cap == 20)

	config.set_value("flat", "stereo_mode", 4)
	var flat := HostSettings.new()
	SettingsPersistence.read_host(config, "flat", flat, [30, 60], [100], 7, 5)
	assert(flat.sbs_mode == 0)
	assert(flat.ai_3d_model == 2)
	assert(flat.ai_3d_speed == 1)

func _test_controller_settings_persistence() -> void:
	var owner := Node3D.new()
	var source := ControllerMapper.new(owner)
	source.active = true
	source.ctrl_type = ControllerMapper.CtrlType.PAD_ABXY
	source.btn_toggle = ControllerMapper.BtnToggle.NONE
	source.primary_hand = ControllerMapper.PrimaryHand.AUTO
	var config := ConfigFile.new()
	source.write_settings(config)
	var loaded := ControllerMapper.new(owner)
	loaded.read_settings(config)
	assert(loaded.active)
	assert(loaded.ctrl_type == ControllerMapper.CtrlType.PAD_ABXY)
	assert(loaded.btn_toggle == ControllerMapper.BtnToggle.NONE)
	assert(loaded.primary_hand == ControllerMapper.PrimaryHand.AUTO)

	var legacy := ConfigFile.new()
	legacy.set_value("controller", "mode", 1)
	loaded.read_settings(legacy)
	assert(loaded.active)
	assert(loaded.ctrl_type == ControllerMapper.CtrlType.PAD_ABXY)
	# A stream that starts with the saved mode on says how to get the pointer back (#125).
	var notice := loaded.stream_start_text()
	assert(notice.contains("Controller mode is on"))
	assert(notice.contains(loaded.toggle_hint()))
	source.free()
	loaded.free()
	owner.free()

func _test_general_defaults_and_reset() -> void:
	var settings := AppSettings.new()
	settings.cursor_mode = 0
	settings.pointer_steady = 3
	settings.double_click_mode = 1
	settings.mouse_follows_pointer = true
	settings.high_refresh_rates = true
	settings.passthrough_fade_pct = 75
	settings.tracking_mode = 1
	settings.codec_preference = 3
	settings.grid_mode_enabled = false
	settings.performance_overlay_enabled = true
	settings.ai_3d_gpu_priority = 1
	settings.auto_reconnect_enabled = false
	settings.quick_start_enabled = true
	settings.audio_boost_db = 12
	settings.microphone_enabled = true
	settings.hdr_enabled = true
	settings.idle_timeout_min = 60
	settings.pipewire_restore_token = "token"

	settings.reset_general()
	assert(settings.cursor_mode == 1)
	assert(settings.pointer_steady == 1)
	assert(settings.double_click_mode == 0)
	assert(not settings.mouse_follows_pointer)
	assert(not settings.high_refresh_rates)
	assert(settings.passthrough_fade_pct == 0)
	assert(settings.tracking_mode == 0)
	assert(settings.codec_preference == 1)
	assert(settings.grid_mode_enabled)
	assert(not settings.performance_overlay_enabled)
	assert(settings.ai_3d_gpu_priority == 0)
	assert(settings.auto_reconnect_enabled)
	assert(not settings.quick_start_enabled)
	assert(settings.audio_boost_db == 0)
	assert(not settings.microphone_enabled)
	assert(not settings.hdr_enabled)
	assert(settings.idle_timeout_min == 0)
	assert(settings.pipewire_restore_token.is_empty())

func _test_display_reset() -> void:
	var settings := AppSettings.new()
	settings.bezel_enabled = false
	settings.passthrough_enabled = false
	settings.background_mode = 3
	settings.sharpen_mode = 7
	settings.brightness_pct = 20
	settings.contrast_pct = 150
	settings.gamma_pct = 50
	settings.ambient_mode = 3
	settings.ambient_color = 5

	settings.reset_display()
	assert(settings.bezel_enabled)
	assert(settings.passthrough_enabled)
	assert(settings.background_mode == 0)
	assert(settings.sharpen_mode == 0)
	assert(settings.brightness_pct == 0)
	assert(settings.contrast_pct == 100)
	assert(settings.gamma_pct == 100)
	assert(settings.ambient_mode == 0)
	assert(settings.ambient_color == 0)
