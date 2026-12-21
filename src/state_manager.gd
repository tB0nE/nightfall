class_name StateManager
extends RefCounted

var main: Node3D
## Each screen's last placement on this host, by monitor id, kept while a screen is gone (the
## welcome screen shows only one, and a reconnect makes the others again).
var remembered_placements := {}

func _init(owner: Node3D):
	main = owner

func save_state():
	var save = ConfigFile.new()
	SettingsPersistence.write_app(save, main.settings)
	save.set_value("screen", "curvature", main.curvature)
	main.controller_mapper.write_settings(save)
	save.save("user://app_state.cfg")
	save_host_state()

## Only this PC's settings, not its screen layout: for the welcome screens,
## where main.layout is the welcome screen's own.
func save_host_settings() -> void:
	var ip = main.get_node("%IPInput").text
	if ip.is_empty():
		return
	var save = ConfigFile.new()
	save.load("user://host_state.cfg")
	SettingsPersistence.write_host(save, ip, main.settings.host)
	save.save("user://host_state.cfg")

func save_host_state():
	# A 3D room moves the screen onto its wall; never save that over the
	# user's own placement.
	if main.environment_manager and main.environment_manager.is_holding_screen():
		return
	var ip = main.get_node("%IPInput").text
	if ip.is_empty():
		return
	var save = ConfigFile.new()
	save.load("user://host_state.cfg")
	var host: HostSettings = main.settings.host
	SettingsPersistence.write_host(save, ip, host)
	save.set_value(ip, "screen_layout", JSON.stringify(main.layout.to_dict()))
	# Screens that exist now update their entry; the others keep theirs, so a moment with
	# fewer screens (the welcome screen) doesn't forget where the rest go.
	for s in main.screens:
		remembered_placements[String(s.monitor_id)] = {
			"id": String(s.monitor_id),
			"pos": [s.position.x, s.position.y, s.position.z],
			"rot": [s.rotation.x, s.rotation.y, s.rotation.z],
			"size": [s.mesh_size.x, s.mesh_size.y],
			"curvature": s.curvature,
			"grid_mode": s.grid_mode,
			"placement_grid_owned": s.has_meta(&"placement_grid_owned"),
			"placement_radius": s.placement_radius,
			"surface": s.surface,
			"surface_lat": s.surface_lat,
			"surface_y": s.surface_y,
			"surface_straight": s.surface_straight,
			"surface_on_cap": s.surface_on_cap,
			"surface_inset": s.surface_inset,
			"grid_pos": [s.grid_pos.x, s.grid_pos.y],
		}
	save.set_value(ip, "screen_placements", JSON.stringify(remembered_placements.values()))
	save.save("user://host_state.cfg")

func load_host_state(ip: String):
	# The settings object is reused across hosts; dismiss callbacks captured for
	# the previous host before replacing its values.
	if main.get("ui_controller") != null and main.ui_controller.has_method("close_settings_popup"):
		main.ui_controller.close_settings_popup()
	if ip.is_empty():
		return
	var save = ConfigFile.new()
	if save.load("user://host_state.cfg") != OK:
		return
	if not save.has_section(ip):
		return
	var host: HostSettings = main.settings.host
	SettingsPersistence.read_host(
		save,
		ip,
		host,
		main.settings_controller.STREAM_FPS_RATES,
		main.resolution_scale_options,
		main.resolutions.size(),
		main.settings_controller.ai_3d_models.size())
	# Model may not actually belong to the loaded Type (main.settings.host.ai_3d_backend_pref) -
	# persistence-codec migrations (including pre-Type legacy formats) can land here with
	# them disagreeing. Snaps Model to Type's first matching entry if so;
	# a no-op otherwise. Covers every branch above in one place rather than
	# repeating it in each.
	main.settings_controller.normalize_ai_3d_model_for_type()
	# Same "covers every branch above in one place" reasoning as
	# normalize_ai_3d_model_for_type() just above - Android locks Type/Model/
	# 3D Mode to GPU/ZipDepth-384-GPU/Standard regardless of what any branch
	# in the typed host settings. No-op on Linux.
	main.settings_controller.enforce_ai3d_platform_lock()
	# update_stereo_shader() (2026-08-28 - replaces a hand-duplicated copy of
	# its own logic that lived here, "since this doesn't call that function
	# directly" per its own old comment) already sets the stereo_mode
	# uniform, every AI-3D button label (including the new AI 3D tab's
	# controls, which that duplicate never knew about), and
	# update_3d_btn_state() - no reason to keep two copies of this in sync.
	main.ui_controller.update_stereo_shader()
	main.ui_controller.update_option_btn(main._ui_fps_btn, "%d" % main.settings.host.stream_fps)
	main.settings_controller.refresh_pcvr_timing_ui()
	main.host_resolution = main.compute_requested_resolution()
	main.settings_controller.refresh_resolution_btn_label()
	main.ui_controller.update_monitor_tab()
	main.ui_controller.update_option_btn(main._ui_grip_scroll_btn, "On" if main.settings.grip_scroll_enabled else "Off")
	main.ui_controller.update_option_btn(main._ui_button_guide_btn, "On" if main.settings.button_guide_enabled else "Off")
	main.ui_controller.update_option_btn(main._ui_controller_models_btn, "On" if main.settings.controller_models_enabled else "Off")
	main.ui_controller.update_option_btn(main._ui_extended_bitrate_btn, "On" if main.settings.extended_bitrate_limits else "Off")
	main.settings_controller.normalize_desktop_encoding()
	main.ui_controller.update_codec_btn()
	var bitrate_label = main.settings_controller.bitrate_label()
	main.ui_controller.update_option_btn(main._ui_bitrate_btn, bitrate_label)
	main.settings_controller.apply_stereo()
	if main.depth_estimator:
		main.depth_estimator.set_enabled(main.settings_controller.get_stereo_mode() >= 3)
	main.settings_controller.apply_stereo()

	var layout_json = save.get_value(ip, "screen_layout", "")
	var loaded_layout: ScreenLayout = null
	if not layout_json.is_empty():
		var parsed = JSON.parse_string(layout_json)
		if parsed is Dictionary:
			var candidate = ScreenLayout.from_dict(parsed)
			if candidate.validate(candidate.frame_size) == "":
				loaded_layout = candidate
			else:
				main._log("[LAYOUT] Saved layout failed validation, using single()")
	if loaded_layout == null:
		loaded_layout = ScreenLayout.single(main.layout.frame_size if main.layout else Vector2i(1920, 1080))
	main.settings_controller.apply_screen_layout(loaded_layout)

	var placements_json = save.get_value(ip, "screen_placements", "")
	remembered_placements.clear()
	if not placements_json.is_empty():
		var placements = JSON.parse_string(placements_json)
		if placements is Array:
			for entry in placements:
				if entry is Dictionary and not String(entry.get("id", "")).is_empty():
					remembered_placements[String(entry["id"])] = entry
			for entry in placements:
				var mid = StringName(entry.get("id", ""))
				for s in main.screens:
					if s.monitor_id == mid:
						var pos = entry.get("pos", [0, 0, 0])
						var rot = entry.get("rot", [0, 0, 0])
						var size = entry.get("size", [s.mesh_size.x, s.mesh_size.y])
						s.position = Vector3(pos[0], pos[1], pos[2])
						s.rotation = Vector3(rot[0], rot[1], rot[2])
						s.mesh_size = Vector2(size[0], size[1])
						s.curvature = entry.get("curvature", s.curvature)
						s.placement_radius = maxf(float(entry.get("placement_radius", 0.0)), 0.0)
						s.surface = int(entry.get("surface", 0))
						s.surface_lat = float(entry.get("surface_lat", 0.0))
						_restore_band(s, entry)
						if entry.get("placement_grid_owned", false): s.set_meta(&"placement_grid_owned", true)
						s.grid_mode = entry.get("grid_mode", s.grid_mode)
						var gp = entry.get("grid_pos", [s.grid_pos.x, s.grid_pos.y])
						s.grid_pos = Vector2i(gp[0], gp[1])
						keep_in_reach(s)
						s.apply_curvature()
						break
		if main.workspace_stability:
			main.workspace_stability.bring_restored_into_view()
		# The composition layer cylinder (the surface actually visible in the
		# headset) is a separate node with its own world position/radius, only
		# ever synced by an explicit update_cylinder_params() call - it does NOT
		# follow along automatically just because a screen's mesh transform above
		# was restored. Without this, the flat mesh (and its grab_bar child) jump
		# to the saved position/rotation while the cylinder stays wherever the
		# generic startup pass left it, until a manual grab forces a resync.
		if main.comp:
			main.comp.update_cylinder_params()
		# These placements describe how screens should look while actively
		# streaming to this host, not the pre-connect welcome UI - but this runs
		# during boot (_init_textures_and_ui(), called after _init_ui() already
		# reset the welcome screen to a fixed 16:9), so a saved non-16:9 layout
		# would otherwise squish the welcome screen the user sees before they've
		# even connected. Re-assert the welcome layout now if we're not
		# streaming; it'll be replaced by the host's real manifest/layout once a
		# connection actually starts.
		if not main.is_streaming and main.welcome_screen:
			main.welcome_screen.show_welcome_screen(main._welcome_screen)

func sync_ui_to_settings(apply_runtime: bool = true):
	if main.ui_controller:
		main.ui_controller.update_option_btn(main._ui_pacing_btn, AppSettings.PACING_LABELS[main.settings.frame_pacing])
	if main.ui_controller:
		main.ui_controller.update_option_btn(main._ui_grip_scroll_btn, "On" if main.settings.grip_scroll_enabled else "Off")
		main.ui_controller.update_option_btn(main._ui_button_guide_btn, "On" if main.settings.button_guide_enabled else "Off")
		main.ui_controller.update_option_btn(main._ui_controller_models_btn, "On" if main.settings.controller_models_enabled else "Off")
		main.ui_controller.update_option_btn(main._ui_extended_bitrate_btn, "On" if main.settings.extended_bitrate_limits else "Off")
	# Opening the menu only needs fresh labels. Reapplying shaders, ambient
	# sources, and bezel geometry while a native/legacy viewport is live can
	# disturb the GLES render targets without any setting having changed.
	if apply_runtime and main.bezel_mesh:
		main.bezel_mesh.visible = main.settings.bezel_enabled and not main.comp.in_use
	if main.ui_controller:
		main.ui_controller.update_option_btn(main._ui_bezel_btn, "On" if main.settings.bezel_enabled else "Off")
		main.ui_controller.update_option_btn(main._ui_hand_tracking_btn, main.tracking_mode_label())
		main.ui_controller.update_option_btn(main._ui_curve_btn, main.curvature_labels[clampi(main.curvature, 0, main.curvature_labels.size() - 1)])
		main.ui_controller.update_option_btn(main._ui_pt_btn, "On" if main.settings.passthrough_enabled else "Off")
		if main.settings_controller:
			main.settings_controller.sync_room_backgrounds()
		main.ui_controller.update_option_btn(main._ui_bg_btn, main.background_labels[clampi(main.settings.background_mode, 0, main.background_labels.size() - 1)])
		main.ui_controller.update_option_btn(main._ui_sharpen_btn, main.settings_controller.get_sharpen_label(main.settings.sharpen_mode))
		main.ui_controller.update_option_btn(main._ui_brightness_btn, "%+d%%" % main.settings.brightness_pct)
		main.ui_controller.update_option_btn(main._ui_contrast_btn, "%d%%" % main.settings.contrast_pct)
		main.ui_controller.update_option_btn(main._ui_gamma_btn, "%d%%" % main.settings.gamma_pct)
		main.ui_controller.update_ambient_btn_state()
		main.ui_controller.update_option_btn(main._ui_3d_cursor_position_btn, main.settings_controller.get_ai_3d_cursor_position_label())
		main.ui_controller.update_option_btn(main._ui_cursor_btn, main.cursor_labels[clampi(main.settings.cursor_mode, 0, main.cursor_labels.size() - 1)])
		main.ui_controller.update_option_btn(main._ui_steady_btn, main.pointer_steady_labels[clampi(main.settings.pointer_steady, 0, main.pointer_steady_labels.size() - 1)])
		main.ui_controller.update_option_btn(main._ui_3d_priority_btn, main.settings_controller.ai_3d_gpu_priority_labels[main.settings.ai_3d_gpu_priority])
		main.ui_controller.update_option_btn(main._ui_double_click_btn, main.double_click_mode_labels[clampi(main.settings.double_click_mode, 0, main.double_click_mode_labels.size() - 1)])
		main.ui_controller.update_codec_btn()
		main.ui_controller.update_option_btn(main._ui_reconnect_btn, "On" if main.settings.auto_reconnect_enabled else "Off")
		main.ui_controller.update_option_btn(main._ui_mouse_follows_btn, "On" if main.settings.mouse_follows_pointer else "Off")
		main.ui_controller.update_option_btn(main._ui_crop_btn, ScreenImageOptions.CROP_LABELS[main.settings.screen_crop_mode])
		main.ui_controller.update_option_btn(main._ui_host_background_btn, "On" if main.settings.screen_host_background else "Off")
		main.ui_controller.update_option_btn(main._ui_key_btn, ScreenImageOptions.KEY_LABELS[main.settings.screen_key_mode])
		main.ui_controller.update_option_btn(main._ui_key_tolerance_btn, ScreenImageOptions.TOLERANCE_LABELS[main.settings.screen_key_tolerance])
		main.ui_controller.update_option_btn(main._ui_crt_btn, ScreenImageOptions.CRT_LABELS[main.settings.screen_crt_mode])
		main.ui_controller.update_option_btn(main._ui_high_refresh_btn, "On" if main.settings.high_refresh_rates else "Off")
		main.ui_controller.update_option_btn(main._ui_pt_fade_btn, PassthroughFade.label(main.settings.passthrough_fade_pct))
		if main._ui_quick_start_btn:
			main.ui_controller.update_option_btn(main._ui_quick_start_btn, "On" if main.settings.quick_start_enabled else "Off")
		if main._ui_audio_boost_btn:
			main.ui_controller.update_option_btn(main._ui_audio_boost_btn, main.settings_controller.get_audio_boost_label())
		if main._ui_audio_output_btn:
			main.ui_controller.update_option_btn(main._ui_audio_output_btn, main.settings_controller.get_audio_output_label())
		if main._ui_surround_btn:
			main.ui_controller.update_option_btn(main._ui_surround_btn, main.settings_controller.get_surround_label())
		if main._ui_hdr_btn:
			main.ui_controller.update_option_btn(main._ui_hdr_btn, "On" if main.settings.hdr_enabled else "Off")
		if main._ui_microphone_btn:
			main.ui_controller.update_option_btn(main._ui_microphone_btn, "On" if main.settings.microphone_enabled else "Off")
		if main._ui_usb_link_btn:
			main.ui_controller.update_option_btn(main._ui_usb_link_btn, "On" if main.settings.usb_link_enabled else "Off")
		if main._ui_multipath_btn:
			main.ui_controller.update_option_btn(main._ui_multipath_btn, "Auto" if main.settings.multipath_enabled else "Off")
		var idle_idx = main.settings_controller.idle_values.find(main.settings.idle_timeout_min)
		if idle_idx < 0: idle_idx = 0
		main.ui_controller.update_option_btn(main._ui_idle_btn, main.settings_controller.idle_labels[idle_idx])
		main.ui_controller.update_stats_btn_state()
		main.ui_controller.update_language_btn()
		if main.controller_mapper:
			main.ui_controller.update_btn_toggle_btn()
			main.ui_controller.update_primary_btn()
		main.ui_controller.update_monitor_tab()
	if apply_runtime and main.screen_manager:
		main.screen_manager.update_bezel_size()
	if apply_runtime and main.settings_controller:
		main.settings_controller.apply_filter()
	if apply_runtime and main.comp:
		main.comp.apply_ambient_settings()

func load_state():
	MonitorPresets.write_default_presets_snapshot()
	var save = ConfigFile.new()
	var err = save.load("user://app_state.cfg")
	main._log("[STATE] load_state called. Load result: %d" % err)
	if err != OK:
		main._log("[STATE] load failed or not found, applying default curvature and syncing...")
		main.settings_controller.apply_language()
		main.screen_manager.apply_curvature()
		sync_ui_to_settings()
		main.settings_controller.apply_depth_gpu_priority(false)
		main.settings_controller.apply_usb_link()
		return

	var load_info := SettingsPersistence.read_app(
		save,
		main.settings,
		main.passthrough_supported,
		main.settings_controller.get_sharpen_choices())
	main.curvature = save.get_value("screen", "curvature", 2)
	main.settings_controller.apply_language()
	# Keep the existing diagnostic while migration details stay in the codec.
	if load_info.current_passthrough_value != null:
		var raw_saved = load_info.current_passthrough_value
		main._log("[PASSTHROUGH] load_state: raw_saved=%s passthrough_supported=%s -> passthrough_enabled=%s" % [str(raw_saved), str(main.passthrough_supported), str(main.settings.passthrough_enabled)])
	if main.controller_mapper:
		main.controller_mapper.read_settings(save)
		if main.ui_controller:
			main.ui_controller.update_ctrl_mode_btn()
			main.ui_controller.update_ctrl_type_btn()
		if main.ui_controller:
			main.ui_controller.update_btn_toggle_btn()
			main.ui_controller.update_primary_btn()
	main.screen_manager.apply_curvature()
	if main.stream_backend and main.stream_backend._v2:
		main.stream_backend._v2.set_auto_reconnect(main.settings.auto_reconnect_enabled)
	main.settings_controller.apply_audio_boost()

	sync_ui_to_settings()
	main.settings_controller.apply_depth_gpu_priority(false)
	main.settings_controller.apply_usb_link()

## Puts a screen the host layout just created back where it was last time on this host:
## its grid cell (if no other screen holds it) or its free position. False when there's
## nothing remembered or its cell is taken, so the caller's default placement applies.
func restore_placement(s: VRScreen) -> bool:
	var entry = remembered_placements.get(String(s.monitor_id))
	var primary: VRScreen = main.primary_screen
	if not entry is Dictionary or primary == null or s == primary:
		return false
	var size = entry.get("size", [s.mesh_size.x, s.mesh_size.y])
	if entry.get("grid_mode", true) and not entry.get("placement_grid_owned", false):
		var gp = entry.get("grid_pos", [-1, -1])
		var cell := Vector2i(int(gp[0]), int(gp[1]))
		if cell.x < 0 or cell.y < 0 or not MonitorGrid.cell_in_bounds(cell.x, cell.y):
			return false
		if primary.grid_pos == Vector2i(-1, -1):
			primary.grid_pos = Vector2i(3, 1)
		for other in main.screens:
			if other != s and other.grid_mode and other.grid_pos == cell:
				return false
		s.mesh_size = Vector2(size[0], size[1])
		s.grid_mode = true
		s.grid_pos = cell
		s.global_transform = main.grid_cell_transform(cell.x, cell.y, primary.grid_pos.x, primary.grid_pos.y)
	else:
		var pos = entry.get("pos", [s.position.x, s.position.y, s.position.z])
		var rot = entry.get("rot", [s.rotation.x, s.rotation.y, s.rotation.z])
		s.mesh_size = Vector2(size[0], size[1])
		s.grid_mode = entry.get("grid_mode", false)
		if entry.get("placement_grid_owned", false): s.set_meta(&"placement_grid_owned", true)
		s.position = Vector3(pos[0], pos[1], pos[2])
		s.rotation = Vector3(rot[0], rot[1], rot[2])
	s.curvature = entry.get("curvature", s.curvature)
	s.placement_radius = maxf(float(entry.get("placement_radius", 0.0)), 0.0)
	s.surface = int(entry.get("surface", 0))
	s.surface_lat = float(entry.get("surface_lat", 0.0))
	_restore_band(s, entry)
	keep_in_reach(s)
	s.apply_curvature()
	if s.grid_mode and not entry.get("placement_grid_owned", false) and main.get("placement_grid") != null:
		main.placement_grid.adhere(s) # A legacy grid cell: lay it on the current surface.
	return true

## A placement saved further away than the rays reach (older versions had no
## limit) comes back within ReachLimit.MAX_DISTANCE, so it can be grabbed again.
func keep_in_reach(s: VRScreen) -> void:
	s.placement_radius = minf(s.placement_radius, ReachLimit.MAX_DISTANCE)
	var viewer := Vector3.ZERO
	if is_instance_valid(main.xr_camera) and main.xr_camera.is_inside_tree():
		viewer = main.xr_camera.global_position
	if s.is_inside_tree():
		ReachLimit.pull_in(s, viewer)
	else:
		s.position = ReachLimit.clamp_position(s.position, viewer)

## Placements saved before the capsule grid: a sphere screen's latitude was
## its height over the radius.
static func _restore_band(s: VRScreen, entry: Dictionary) -> void:
	var legacy_sphere := s.surface == ScreenPlacementGrid.Shape.SPHERE and not entry.has("surface_on_cap")
	s.surface_on_cap = bool(entry.get("surface_on_cap", legacy_sphere))
	s.surface_straight = maxf(float(entry.get("surface_straight", 0.0)), 0.0)
	var legacy_y := tan(s.surface_lat) * s.placement_radius if legacy_sphere else 0.0
	s.surface_y = float(entry.get("surface_y", legacy_y))
	if entry.has("surface_inset"):
		s.surface_inset = float(entry.surface_inset)
	else:
		# Saved before Flat and Slight Curve screens became panels in front of
		# the surface: the screen was saved at its place on the surface.
		s.surface_inset = s.panel_inset_now()
		if s.surface_inset != 0.0: s.transform = s.transform * Transform3D(Basis.IDENTITY, Vector3(0, 0, s.surface_inset))
