class_name MenuSchema
extends RefCounted

const TARGET_UI := &"ui"
const TARGET_SETTINGS := &"settings"
const TARGET_SCREEN := &"screen"
const TARGET_CONTROLLER := &"controller"

const CHOICE_ACTIONS := {
	&"on_sbs_toggled": &"sbs",
	&"toggle_hand_tracking": &"tracking",
	&"on_ai_3d_cursor_position_toggled": &"cursor_position",
	&"on_language_pressed": &"language",
	&"cycle_background": &"background",
	&"cycle_cursor_mode": &"cursor",
	&"cycle_steady": &"steady",
	&"cycle_double_click_mode": &"double_click",
	&"cycle_ambient_mode": &"ambient",
	&"cycle_ambient_color": &"ambient_colour",
	&"cycle_brightness": &"brightness",
	&"cycle_contrast": &"contrast",
	&"cycle_gamma": &"gamma",
	&"cycle_sharpen_mode": &"sharpen",
	&"cycle_audio_boost": &"volume",
	&"cycle_audio_output": &"audio_output",
	&"cycle_surround": &"surround",
	&"cycle_idle_timeout": &"idle",
	&"cycle_passthrough_fade": &"pt_fade",
	&"cycle_curvature": &"curve",
	&"cycle_type": &"device_mode",
	&"cycle_btn_toggle": &"alternate",
	&"cycle_primary_hand": &"primary",
	&"cycle_screen_crop": &"crop",
	&"cycle_screen_key": &"key",
	&"cycle_screen_key_tolerance": &"key_tolerance",
	&"cycle_screen_crt": &"crt",
}

static func get_tab_buttons() -> Array:
	return [
		_tab_button(&"_tab_btn_display", "Display", 0, "Configure the screen and its surrounding environment."),
		_tab_button(&"_tab_btn_stream", "Stream", 1, "Configure stream quality, frame rate, and encoding."),
		_tab_button(&"_tab_btn_control", "Control", 2, "Configure pointers, hand tracking, and controller mapping."),
		_tab_button(&"_tab_btn_ai3d", "AI 3D", 3, "Configure local AI stereoscopic depth conversion."),
		_tab_button(&"_tab_btn_picture", "Picture", 4, "Adjust the streamed image."),
		_tab_button(&"_tab_btn_monitors", "Screens", 5, "Choose screen content: PC or browser.", true, not SettingsPlatformPolicy.multi_screen_available(), 1.0 if SettingsPlatformPolicy.multi_screen_available() else 0.3),
		# Settings has no tab button: the gear in the top bar opens it.
		_tab_button(&"_tab_btn_settings", "Settings", 6, "Configure language, diagnostics, and connection options.", false, true),
	]

static func get_tabs() -> Array:
	var tabs: Array = [
	{
		"id": &"display",
		"node_name": &"TabDisplay",
		"rows": [
			{
				"node_name": &"DispRow1",
				"options": [
					_option(&"_ui_pt_btn", "Passthrough", "On", "Show your physical surroundings behind the screen.", TARGET_SETTINGS, &"toggle_passthrough"),
					_option(&"_ui_sbs_btn", "SBS", "Off", "Display side-by-side 3D content using Stretch or Crop.", TARGET_UI, &"on_sbs_toggled"),
					_option(&"_ui_3d_speed_btn", "AI 3D", "On", "Convert normal video into stereoscopic 3D using local depth inference.", TARGET_UI, &"on_ai_3d_speed_toggled"),
					_option(&"_ui_curve_btn", "Curve", "Flat", "Change the physical curvature of the virtual screen.", TARGET_SCREEN, &"cycle_curvature"),
				],
			},
			{
				"node_name": &"DispRow2",
				"options": [
					_option(&"_ui_bg_btn", "Background", "Black", "Choose the virtual background used when passthrough is off.", TARGET_SETTINGS, &"cycle_background"),
					_option(&"_ui_ambient_btn", "Ambient", "Off", "Add screen lighting using a fixed, slowly sampled, or live sampled colour.", TARGET_SETTINGS, &"cycle_ambient_mode"),
					_option(&"_ui_ambient_color_btn", "Colour", "White", "Choose the fixed ambient colour. Available in Static mode only.", TARGET_SETTINGS, &"cycle_ambient_color"),
					_option(&"_ui_pt_fade_btn", "PT Fade", "Off", "Darken your surroundings in passthrough so the screen stands out.", TARGET_SETTINGS, &"cycle_passthrough_fade"),
				],
			},
		],
	},
	{
		"id": &"stream",
		"node_name": &"TabStream",
		"rows": [
			{
				"node_name": &"StreamRow1",
				"options": [
					_option(&"_ui_res_btn", "Default Res", "100%", "Choose the resolution requested from the host.", TARGET_SETTINGS, &"cycle_resolution"),
					_option(&"_ui_fps_btn", "FPS", "72", "Choose the stream frame rate and matching headset refresh rate.", TARGET_SETTINGS, &"cycle_fps"),
					_option(&"_ui_bitrate_btn", "Bitrate", "Auto", "Control stream bandwidth and image quality.", TARGET_SETTINGS, &"cycle_bitrate"),
					_option(&"_ui_pacing_btn", "Frame Pacing", "Off", "Smooths out judder. Low Latency adds little delay; Balanced adds more.", TARGET_SETTINGS, &"cycle_frame_pacing", OS.get_name() == "Android"),
				],
			},
			{
				"node_name": &"StreamRow2",
				"options": [
					_option(&"_ui_codec_btn", "Codec", "HEVC", "Choose the video codec. H.264+ enables a higher bitrate range.", TARGET_SETTINGS, &"cycle_codec"),
					_option(&"_ui_hdr_btn", "HDR", "Off", "Request HDR when the host display uses it; tone-mapped for the headset.", TARGET_SETTINGS, &"toggle_hdr", OS.get_name() == "Android"),
					_option(&"_ui_audio_boost_btn", "Volume", "Normal", "Boost quiet stream audio. Loud peaks are softly limited to avoid clipping.", TARGET_SETTINGS, &"cycle_audio_boost"),
					# One network slot: USB Link exists on Android; Multipath where a
					# second network is configured (NF_MULTIPATH_REMOTE, Linux headsets).
					_option(&"_ui_usb_link_btn", "USB Link", "Off", "Stream over a USB-C cable instead of Wi-Fi, once the host is reachable over it.", TARGET_SETTINGS, &"toggle_usb_link", true) if OS.get_name() == "Android"
						else _option(&"_ui_multipath_btn", "Multipath", "Auto", "Use a second network via Meteor; a slow one is paused.", TARGET_SETTINGS, &"toggle_multipath", not OS.get_environment("NF_MULTIPATH_REMOTE").strip_edges().is_empty()),
				],
			},
		],
	},
	{
		"id": &"control",
		"node_name": &"TabControl",
		"rows": [
			{
				"node_name": &"ControlRow1",
				"options": [
					_option(&"_ui_cursor_btn", "Cursor Type", "Circle", "Choose the appearance of the VR pointer, or hide it on the screen.", TARGET_SETTINGS, &"cycle_cursor_mode"),
					_option(&"_ui_steady_btn", "Cursor Steady", "Low", "Adjust pointer-motion smoothing.", TARGET_SETTINGS, &"cycle_steady"),
					_option(&"_ui_hand_tracking_btn", "Tracking", "Off", "Enable or disable hand tracking.", TARGET_SETTINGS, &"toggle_hand_tracking"),
					_option(&"_ui_mouse_follows_btn", "Follows Pointer", "Off", "Move the PC cursor wherever you point, without clicking.", TARGET_SETTINGS, &"toggle_mouse_follows_pointer"),
				],
			},
			{
				"node_name": &"ControlRow2",
				"options": [
					_option(&"_ui_ctrl_mode_btn", "Mapping", "Off", "Enable controller or keyboard-and-mouse mapping.", TARGET_CONTROLLER, &"check_toggle_ui"),
					_option(&"_ui_ctrl_type_btn", "Device Mode", "PAD-HAND", "Choose the input layout sent to the host.", TARGET_CONTROLLER, &"cycle_type"),
					_option(&"_ui_btn_toggle_btn", "Alternate Mode", "Head", "Choose how the secondary button mapping is activated.", TARGET_CONTROLLER, &"cycle_btn_toggle"),
					_option(&"_ui_primary_btn", "Primary Hand", "Right", "Choose which hand provides primary pointer input.", TARGET_CONTROLLER, &"cycle_primary_hand"),
				],
			},
		],
	},
	{
		"id": &"picture",
		"node_name": &"TabPicture",
		"rows": [
			{
				"node_name": &"PictureRow1",
				"options": [
					_option(&"_ui_brightness_btn", "Brightness", "+0%", "Adjust the overall image brightness.", TARGET_SETTINGS, &"cycle_brightness"),
					_option(&"_ui_contrast_btn", "Contrast", "100%", "Adjust the difference between light and dark areas.", TARGET_SETTINGS, &"cycle_contrast"),
					_option(&"_ui_gamma_btn", "Gamma", "100%", "Adjust midtone brightness without equally changing highlights.", TARGET_SETTINGS, &"cycle_gamma"),
					_option(&"_ui_crop_btn", "Crop", "Auto", "Auto-detect black bars on the primary screen.", TARGET_SETTINGS, &"cycle_screen_crop"),
				],
			},
			{
				"node_name": &"PictureRow2",
				"options": [
					_option(&"_ui_crt_btn", "CRT Filter", "Off", "Old CRT look for the main screen. Fine uses smaller lines, like a PC monitor.", TARGET_SETTINGS, &"cycle_screen_crt"),
					_option(&"_ui_key_btn", "Colour Key", "Off", "Show your room through a solid background colour.", TARGET_SETTINGS, &"cycle_screen_key"),
					_option(&"_ui_key_tolerance_btn", "Key Tolerance", "Medium", "Remove similar colours and compression fringes.", TARGET_SETTINGS, &"cycle_screen_key_tolerance"),
					_option(&"_ui_host_background_btn", "Set Host Background", "Off", "Temporarily match the host wallpaper to Colour Key.", TARGET_SETTINGS, &"toggle_host_background"),
				],
			},
		],
	},
	{
		# Unlike the other tabs, Settings scrolls, so it can grow past the
		# two rows that fit the menu. Each row may carry a section title.
		"id": &"settings",
		"node_name": &"TabSettings",
		"scrollable": true,
		"rows": [
			{
				"node_name": &"SettingsDiagnosticsRow",
				"title": "Diagnostics",
				"options": [
					_option(&"_ui_log_btn", "Save Log", "", "Save diagnostic logs to Download/Nightfall.", TARGET_UI, &"on_export_logs_pressed", OS.get_name() == "Android"),
					_option(&"_ui_stats_btn", "Stats", "Off", "Show or hide live stream performance statistics.", TARGET_UI, &"on_stats_toggled"),
				] + ([] if OS.get_name() == "Android" else [
					# Android exposes this diagnostic on the AI 3D tab. The
					# desktop copy stays hidden, as it was on Advanced.
					_option(&"_ui_3d_debug_btn", "3D Debug", "Off", "Display intermediate AI depth data for troubleshooting.", TARGET_UI, &"on_ai_3d_debug_toggled", false, true),
				]),
			},
			{
				"node_name": &"SettingsAi3dRow",
				"title": "AI 3D",
				"options": [
					_option(&"_ui_3d_cursor_position_btn", "Cursor Position", "Default", "Choose how the cursor is positioned relative to AI-generated depth.", TARGET_UI, &"on_ai_3d_cursor_position_toggled"),
					_option(&"_ui_3d_depth_sync_btn", "Depth Sync", "Off", "Delay video slightly so it matches the frame used by AI depth inference.", TARGET_UI, &"on_ai_3d_depth_sync_toggled", OS.get_name() == "Android"),
					_option(&"_ui_3d_edge_alignment_btn", "Edge Alignment", "On", "Align on-headset depth edges to colour. Meteor uses server controls.", TARGET_SETTINGS, &"toggle_ai_3d_edge_alignment", OS.get_name() == "Android"),
					_option(&"_ui_3d_contour_cleanup_btn", "Contour Cleanup", "On", "Smooth depth contours. Requires Edge Alignment.", TARGET_SETTINGS, &"toggle_ai_3d_contour_cleanup", OS.get_name() == "Android"),
				],
			},
			{
				"node_name": &"SettingsGeneralRow",
				"title": "General",
				"options": [
					_option(&"_ui_language_btn", "Language", "English", "Choose the language used by Nightfall's menus.", TARGET_UI, &"on_language_pressed"),
					_option(&"_ui_extended_bitrate_btn", "Extended Bitrate", "Off", "Double desktop and PCVR bitrate limits. Needs fast network and decoding.", TARGET_SETTINGS, &"toggle_extended_bitrate_limits"),
				],
			},
			{
				"node_name": &"SettingsInputRow",
				"title": "Input",
				"options": [
					_option(&"_ui_grip_scroll_btn", "Grip Scroll", "Off", "Grip-drag to scroll, replacing right-click. Mapping must be off.", TARGET_SETTINGS, &"toggle_grip_scroll"),
					_option(&"_ui_double_click_btn", "Double Click", "Standard", "Choose how double-click input is triggered.", TARGET_SETTINGS, &"cycle_double_click_mode"),
					_option(&"_ui_button_guide_btn", "Button Guide", "On", "Show what the controller buttons do, beside the screen.", TARGET_SETTINGS, &"toggle_button_guide"),
					_option(&"_ui_controller_models_btn", "Controller Models", "On", "Show the controllers in your hands, not only their pointers.", TARGET_SETTINGS, &"toggle_controller_models"),
				],
			},
			{
				"node_name": &"SettingsScreensRow",
				"title": "Screens",
				"options": [
					_option(&"_ui_grid_spacing_btn", "Grid Spacing", "10 cm", "Grid point spacing. Slow drags and resizes snap to it.", TARGET_UI, &"open_grid_spacing_popup"),
				],
			},
			{
				"node_name": &"SettingsDisplayRow",
				"title": "Display",
				"options": [
					_option(&"_ui_ambient_gain_btn", "Ambient Intensity", "100%", "Adjust ambient lighting strength.", TARGET_UI, &"open_ambient_gain_popup"),
					_option(&"_ui_high_refresh_btn", "High Refresh Rates", "Off", "Offer 200 and 207 Hz. They can glitch the headset.", TARGET_SETTINGS, &"toggle_high_refresh_rates"),
					_option(&"_ui_host_cursor_btn", "Host Cursor", "Off", "Show or hide the host operating system cursor when supported.", TARGET_SETTINGS, &"toggle_host_cursor"),
					_option(&"_ui_sharpen_btn", "Sharpen", "Off", "Apply native runtime sharpening to the streamed image.", TARGET_SETTINGS, &"cycle_sharpen_mode"),
				],
			},
			{
				"node_name": &"SettingsBackgroundRow",
				"title": "Background",
				"options": [
					_option(&"_ui_import_room_btn", "Import Room", "", "Add a .glb 3D room from the headset to Background.", TARGET_SETTINGS, &"import_room", OS.get_name() == "Android"),
					_option(&"_ui_rename_room_btn", "Rename Room", "", "Rename the imported room Background shows.", TARGET_SETTINGS, &"rename_room"),
					_option(&"_ui_remove_room_btn", "Remove Room", "", "Delete the imported room Background shows.", TARGET_SETTINGS, &"remove_room"),
				],
			},
			{
				"node_name": &"SettingsConnectionRow",
				"title": "Connection",
				"options": [
					_option(&"_ui_reconnect_btn", "Auto-Reconnect", "On", "Automatically attempt to restore an interrupted stream.", TARGET_SETTINGS, &"cycle_auto_reconnect"),
					_option(&"_ui_idle_btn", "Idle Disconnect", "Off", "Disconnect after the selected period without input.", TARGET_SETTINGS, &"cycle_idle_timeout"),
					_option(&"_ui_quick_start_btn", "Quick Start", "Off", "Automatically reconnect to the most recently used host and application.", TARGET_SETTINGS, &"cycle_quick_start"),
					_option(&"_ui_forget_meteor_btn", "Forget Meteor Keys", "", "Trust the next key Nightfall Meteor sends, after reinstalling it.", TARGET_SETTINGS, &"forget_meteor_keys"),
				],
			},
			{
				"node_name": &"SettingsMicrophoneRow",
				"title": "Audio",
				"options": [
					_option(&"_ui_microphone_btn", "Microphone", "Off", "Send the headset microphone to the PC through Nightfall Meteor.", TARGET_SETTINGS, &"toggle_microphone"),
					_option(&"_ui_surround_btn", "Surround", "Off", "Hear 5.1 or 7.1 sound as speakers around the screen; reconnects.", TARGET_SETTINGS, &"cycle_surround"),
					_option(&"_ui_audio_output_btn", "Audio Output", "Native", "Compare Native / AudioTrack playback; reconnects. Test with Volume: Normal.", TARGET_SETTINGS, &"cycle_audio_output", OS.get_name() == "Android"),
				],
			},
			{
				"node_name": &"SettingsAboutRow",
				"title": "About",
				"options": [
					_option(&"_ui_licences_btn", "Licences", "", "Show the licences of Nightfall and the software it includes.", TARGET_UI, &"on_licences_pressed"),
					_option(&"_ui_source_btn", "Source Code", "GitHub", "Free software (GPLv3). Source code: github.com/tB0nE/nightfall", TARGET_UI, &"on_source_pressed"),
				],
			},
		],
	},
	]
	# Linux only (EyeResolution): one control, Full or Auto 1-6 (strength), in
	# Settings > Display (the main tabs' fixed-size rows are full).
	if EyeResolution.wanted():
		for tab in tabs:
			if tab["id"] != &"settings":
				continue
			for row in tab["rows"]:
				if row.get("title", "") == "Display" and row["options"].size() < 4:
					row["options"].append(_option(&"_ui_eye_res_btn", "Screen Res", "Full",
						"Match screen sharpness to the headset to save GPU time.", TARGET_SETTINGS, &"cycle_eye_resolution"))
	return tabs

static func _option(
	field: StringName,
	label: String,
	value: String,
	tooltip: String,
	target: StringName,
	action: StringName,
	visible: bool = true,
	disabled: bool = false
) -> Dictionary:
	return {
		"field": field,
		"label": label,
		"value": value,
		"tooltip": tooltip,
		"target": target,
		"action": action,
		"choice": CHOICE_ACTIONS.get(action, &""),
		"visible": visible,
		"disabled": disabled,
	}

static func _tab_button(
	field: StringName,
	label: String,
	index: int,
	tooltip: String,
	visible: bool = true,
	disabled: bool = false,
	alpha: float = 1.0
) -> Dictionary:
	return {
		"field": field,
		"label": label,
		"index": index,
		"tooltip": tooltip,
		"visible": visible,
		"disabled": disabled,
		"alpha": alpha,
	}

static func get_tab(id: StringName) -> Dictionary:
	for tab in get_tabs():
		if tab["id"] == id:
			return tab
	return {}

static func validate() -> PackedStringArray:
	var errors := PackedStringArray()
	var tab_ids := {}
	var fields := {}
	var valid_targets := {
		TARGET_UI: true,
		TARGET_SETTINGS: true,
		TARGET_SCREEN: true,
		TARGET_CONTROLLER: true,
	}
	var tab_indexes := {}
	for button in get_tab_buttons():
		var tab_index: int = button.get("index", -1)
		if tab_index < 0 or tab_indexes.has(tab_index):
			errors.append("Menu tab indexes must be non-negative and unique: %d" % tab_index)
		tab_indexes[tab_index] = true
		if button.get("field", &"") == &"" or button.get("label", "") == "" or button.get("tooltip", "") == "":
			errors.append("Menu tab buttons require a field, label, and tooltip")
	for tab in get_tabs():
		var tab_id: StringName = tab.get("id", &"")
		if tab_id == &"" or tab_ids.has(tab_id):
			errors.append("Menu tab IDs must be non-empty and unique: %s" % tab_id)
		tab_ids[tab_id] = true
		for row in tab.get("rows", []):
			var options: Array = row.get("options", [])
			if options.is_empty() or options.size() > 4:
				errors.append("Menu row %s must contain one to four options" % row.get("node_name", &""))
			for option in options:
				var field: StringName = option.get("field", &"")
				if field == &"" or fields.has(field):
					errors.append("Menu option fields must be non-empty and unique: %s" % field)
				fields[field] = true
				if not valid_targets.has(option.get("target", &"")):
					errors.append("Menu option %s has an unknown command target" % field)
				if option.get("action", &"") == &"":
					errors.append("Menu option %s has no command" % field)
				if option.get("tooltip", "") == "":
					errors.append("Menu option %s has no tooltip" % field)
	return errors
