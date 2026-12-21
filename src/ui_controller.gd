class_name UIController
extends RefCounted
const PCVRVideoSettings = preload("res://src/pcvr_stream_settings.gd")
const PCVRTelemetry = preload("res://src/pcvr_stream_telemetry.gd")

var main: Node3D
var _virtual_tab_target: VRScreen
var _creating_virtual_tab := false
var _tab_display: Control
var _tab_stream: Control
var _tab_control: Control
var _tab_monitors: Control
var _tab_ai3d: Control
var _tab_picture: Control
var _tab_settings: Control
var _tab_btn_display: Button
var _tab_btn_stream: Button
var _tab_btn_control: Button
var _tab_btn_monitors: Button
var _tab_btn_ai3d: Button
var _tab_btn_picture: Button
var _tab_btn_settings: Button
var _settings_gear_btn: Button
var _pcvr_link: Button
var _pcvr_refresh_elapsed := 0.0
var _vr_library: VBoxContainer
var _vr_library_open := false
var _pcvr_tabs: HBoxContainer
var _pcvr_stream_tab: Button
var _pcvr_apps_tab: Button
var _grid_spacing_btn: Button
var _grid_curve_btn: Button
var _layout_btn: Button
var _lock_btn: Button
var _settings_popup: SettingsOptionPopup
var background_menu: BackgroundMenu
var _ambient_gain_btn: Button
var _layout_popup: PanelContainer
var _pcvr_page: VBoxContainer
var _pcvr_info: Label
var _pcvr_resolution_btn: Button
var _pcvr_resolution_range_btn: Button
var _pcvr_codec_btn: Button
var _pcvr_bitrate_btn: Button
var _pcvr_sharpen_btn: Button
var _pcvr_sampling_btn: Button
var _pcvr_foveation_btn: Button
var _pcvr_status: Label
var _pcvr_exit_btn: Button
var _pcvr_telemetry := PCVRTelemetry.new()
var _pcvr_video := PCVRVideoSettings.new()
var _desktop_tab_before_pcvr := 0
var _settings_scroll: ScrollContainer
var _brand_label: Label
# Hidden while Advanced Settings is open, so its page can use the whole menu
# below the top row: the tab bar, the status line and the grab bar.
var _settings_hidden_chrome: Array[Control] = []
var _tab_before_settings: int = 0
var _bottom_margin: Control
var _language_grid: GridContainer
var _licences: VBoxContainer
var _licence_index := 0
var _licence_lines := PackedStringArray()
var _licence_page := 0
const LICENCE_PAGE_LINES := 80
# Drag-to-scroll state for the Settings page (see _on_scroll_drag_input()).
var _scroll_drag_start_y: float = 0.0
var _scroll_drag_last_y: float = 0.0
var _scroll_drag_pending_travel: float = 0.0
var _scroll_dragged: bool = false
var _preset_row: HBoxContainer
var _current_tab: int = 0
var _temporary_status_generation: int = 0
var _temporary_status_active: bool = false
var _status_before_temporary := ""
var _tooltip_panel: PanelContainer
var _tooltip_label: Label
var _tooltip_candidate: Button
var _tooltip_visible_target: Button
var _tooltip_generation: int = 0

const PRESET_CARD_SIZE := Vector2(96, 62)
const PRESET_DIAGRAM_SIZE := Vector2(84, 42)
const PRESET_PRIMARY_COLOR := Color(0.55, 0.78, 1.0, 0.9)
const PRESET_SECONDARY_COLOR := Color(1, 1, 1, 0.35)
const TOOLTIP_META := &"nightfall_tooltip"
const TOOLTIP_DELAY_SEC := 0.55
const TOOLTIP_VIEWPORT_SIZE := Vector2i(1000, 64)
const SETTINGS_TAB := 6
const PCVR_PAGE := 7 # Replacement page, deliberately not an ordinary tab.
# Space under the menu's last row; the Settings page only needs to clear the
# rounded corners, since it is already inset 24px from the sides.
const MENU_BOTTOM_MARGIN_PX := 32
const SETTINGS_BOTTOM_MARGIN_PX := 12
# Pointer travel (UI pixels, about 1 mm each) before a press on the Settings
# page becomes a scroll instead of a click.
const SCROLL_DRAG_THRESHOLD_PX := 16.0
const OPTION_LABEL_META := &"nightfall_option_label"
const OPTION_VALUE_META := &"nightfall_option_value"
# Keep the AI depth inspection controls available for future troubleshooting
# without exposing them in release UI.
# Temporary model-validation build: expose the raw depth-map selector while
# keeping the separate post-processing-stage control hidden. The standard-head
# ZipDepth experiment needs direct visual confirmation of its OpenCL output.
const SHOW_AI3D_DEPTH_DEBUG := false
const SHOW_AI3D_PROCESS_DEBUG := false

func _init(owner: Node3D):
	main = owner

func set_hovered_tooltip(button: Button) -> void:
	if button != null and (not is_instance_valid(button) or not button.is_visible_in_tree()):
		button = null
	if button != null and String(button.get_meta(TOOLTIP_META, "")).is_empty():
		button = null
	if button == _tooltip_candidate:
		return
	_tooltip_candidate = button
	_tooltip_generation += 1
	var generation := _tooltip_generation
	if button == null:
		_hide_tooltip()
		return
	if _tooltip_visible_target != null:
		_show_tooltip(button)
		return
	await main.get_tree().create_timer(TOOLTIP_DELAY_SEC).timeout
	if generation != _tooltip_generation or button != _tooltip_candidate:
		return
	if not is_instance_valid(button) or not button.is_visible_in_tree() or not main.ui_visible:
		return
	_show_tooltip(button)

func clear_tooltip() -> void:
	_tooltip_candidate = null
	_tooltip_generation += 1
	_hide_tooltip()

func _show_tooltip(button: Button) -> void:
	if not _tooltip_panel or not _tooltip_label:
		return
	var tooltip := String(button.get_meta(TOOLTIP_META, ""))
	if tooltip.is_empty():
		_hide_tooltip()
		return
	_tooltip_visible_target = button
	_tooltip_label.text = Localization.t(tooltip)
	_tooltip_panel.visible = true

func _hide_tooltip() -> void:
	_tooltip_visible_target = null
	if _tooltip_panel:
		_tooltip_panel.visible = false

func _set_button_tooltip(button: Button, tooltip: String) -> Button:
	button.set_meta(TOOLTIP_META, tooltip)
	# Suppress Godot's separate desktop tooltip; Nightfall renders one shared
	# bar for both mouse and projected XR pointers.
	button.tooltip_text = ""
	return button

func _build_tooltip_surface() -> void:
	_tooltip_panel = PanelContainer.new()
	_tooltip_panel.name = "TooltipBar"
	_tooltip_panel.position = Vector2((main._ui_viewport_size.x - TOOLTIP_VIEWPORT_SIZE.x) / 2.0, 0)
	_tooltip_panel.size = TOOLTIP_VIEWPORT_SIZE
	_tooltip_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var tooltip_style := StyleBoxFlat.new()
	tooltip_style.bg_color = Color(0.06, 0.06, 0.10, 0.45)
	tooltip_style.set_corner_radius_all(30)
	tooltip_style.content_margin_left = 24
	tooltip_style.content_margin_right = 24
	tooltip_style.content_margin_top = 8
	tooltip_style.content_margin_bottom = 8
	_tooltip_panel.add_theme_stylebox_override("panel", tooltip_style)
	_tooltip_label = Label.new()
	_tooltip_label.add_theme_font_size_override("font_size", 24)
	_tooltip_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.45))
	_tooltip_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_tooltip_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_tooltip_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_tooltip_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tooltip_panel.add_child(_tooltip_label)
	_tooltip_panel.visible = false
	# The first 102 pixels extend above the unchanged 580px menu body. This
	# control ignores pointer events; only the original menu body has a hitbox.
	main.ui_viewport.add_child(_tooltip_panel)

# ":" added (2026-08-26) so an optional custom port can be typed directly
# into %IPInput as "ip:port" - see main.gd's parse_ip_port().
func setup_numpad():
	var keys = ["7","8","9","4","5","6","1","2","3",".","0",":","DEL"]
	for key in keys:
		var btn = Button.new()
		btn.text = key
		btn.custom_minimum_size = Vector2(120, 70)
		btn.size_flags_stretch_ratio = 1.0
		btn.pressed.connect(on_numpad_key.bind(key))
		main.get_node("%Numpad").add_child(btn)

# Max length raised from 15 (bare "255.255.255.255") to 21
# ("255.255.255.255:65535", the longest possible ip:port string) to fit an
# optional port suffix.
func on_numpad_key(key: String):
	if key == "DEL":
		var text = main.get_node("%IPInput").text
		if text.length() > 0:
			main.get_node("%IPInput").text = text.substr(0, text.length() - 1)
	elif main.get_node("%IPInput").text.length() < 21:
		main.get_node("%IPInput").text += key

func on_ipinput_gui_input(event: InputEvent):
	if event is InputEventMouseButton and event.pressed:
		main.get_node("%Numpad").visible = true

func on_sbs_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_sbs_mode()

func on_ai_3d_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_model()

func on_ai_3d_gpu_api_toggled():
	main.settings_controller.cycle_ai_3d_gpu_api()

# Main-page On/Off toggle (2026-08-28) - was the old Off/Auto/Fast/Standard
# cycle; that tier selection moved to on_ai_3d_mode_toggled() below.
func on_ai_3d_speed_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.toggle_ai_3d_enabled()

func on_ai_3d_mode_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_mode()

func on_ai_3d_type_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_type()

func on_ai_3d_hz_cap_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_hz_cap()

func on_ai_3d_separation_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_separation()

func on_ai_3d_convergence_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_convergence()

func on_ai_3d_cursor_position_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_cursor_position()

func on_ai_3d_depth_sync_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.toggle_ai_3d_depth_sync()

func on_ai_3d_depth_view_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.toggle_ai_3d_depth_view()

func on_ai_3d_reset_pressed():
	main.settings_controller.reset_ai_3d_effect_settings()

func on_ai_3d_debug_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_debug()

func on_ai_3d_process_debug_toggled():
	main.auto_detect_enabled = false
	main.settings_controller.cycle_ai_3d_process_debug()

func on_ai_3d_priority_toggled():
	main.settings_controller.cycle_ai_3d_gpu_priority()

func update_stereo_shader():
	if main.screen_mesh.material_override is ShaderMaterial:
		main.screen_mesh.material_override.set_shader_parameter("stereo_mode",
			main.settings_controller.get_stereo_mode() if main.primary_media_active() else 0)
	update_option_btn(main._ui_sbs_btn, main.settings_controller.sbs_labels[main.settings.host.sbs_mode])
	# Main-page control is a plain On/Off toggle now (2026-08-28) - tier
	# selection moved to the AI 3D tab's own "3D Mode" control below.
	update_option_btn(main._ui_3d_speed_btn, "On" if main.settings.host.ai_3d_speed != 0 else "Off")
	update_option_btn(main._ui_3d_enable_btn, "On" if main.settings.host.ai_3d_speed != 0 else "Off")
	# Shows main.settings.host.ai_3d_last_mode while Off (disabled/greyed, but still
	# reflects what the main-page toggle will restore to when turned back on).
	update_option_btn(main._ui_3d_mode_btn, main.settings_controller.ai_3d_speed_labels[main.settings.host.ai_3d_speed if main.settings.host.ai_3d_speed != 0 else main.settings.host.ai_3d_last_mode])
	# get_depth_backend_label() already resolves Auto/no-GPU-variant
	# fallback correctly (see settings_controller.gd's get_depth_backend_index()) -
	# no separate Auto-display special-casing needed here.
	update_option_btn(main._ui_3d_type_btn, main.settings_controller.get_depth_backend_label())
	# Auto's model is policy-driven rather than the persisted manual slot. Ask
	# SettingsController for the effective label so Linux displays its real
	# ZipDepth-384/Vulkan default (or MiDaS-256 after an explicit CPU choice).
	update_option_btn(main._ui_3d_btn, main.settings_controller.get_depth_model_label())
	if main._ui_3d_gpu_api_btn:
		update_option_btn(main._ui_3d_gpu_api_btn, main.settings_controller.get_ai_3d_gpu_api_label())
	update_option_btn(main._ui_3d_hz_cap_btn, "%dhz" % main.settings_controller.get_effective_hz_cap())
	update_eye_resolution_btn_state()
	# Separation/Convergence are never Auto-overridden (they stay live under
	# Auto - see update_3d_btn_state()), so no Auto-aware branching needed.
	update_option_btn(main._ui_3d_separation_btn, main.settings_controller.get_ai_3d_separation_label())
	update_option_btn(main._ui_3d_convergence_btn, main.settings_controller.get_ai_3d_convergence_label())
	update_option_btn(main._ui_3d_cursor_position_btn, main.settings_controller.get_ai_3d_cursor_position_label())
	update_option_btn(main._ui_3d_depth_sync_btn, "On" if main.settings.host.ai_3d_depth_sync else "Off")
	update_option_btn(main._ui_3d_edge_alignment_btn, "On" if main.settings.host.ai_3d_edge_alignment else "Off")
	update_option_btn(main._ui_3d_contour_cleanup_btn, "On" if main.settings.host.ai_3d_contour_cleanup else "Off")
	update_option_btn(main._ui_3d_depth_view_btn, "On" if main.settings.host.ai_3d_depth_view else "Off")
	update_option_btn(main._ui_3d_debug_btn, main.settings_controller.ai_3d_debug_labels[main.settings.host.ai_3d_debug])
	if main._ui_3d_process_debug_btn:
		update_option_btn(main._ui_3d_process_debug_btn,
			main.settings_controller.ai_3d_process_debug_labels[main.settings.host.ai_3d_process_debug])
	update_3d_btn_state()

func update_3d_btn_state():
	# With several screens AI-3D still runs, on the primary only (see
	# SettingsController.toggle_ai_3d_enabled()), so it stays adjustable.
	var disabled = main.settings.host.sbs_mode > 0
	for enable_btn in [main._ui_3d_speed_btn, main._ui_3d_enable_btn]:
		if enable_btn:
			enable_btn.disabled = disabled
			enable_btn.modulate.a = 0.3 if disabled else 1.0
	# Android retains the Standard/GPU locks, but exposes its production
	# ZipDepth Model and GPU API selectors.
	var locked = main.settings_controller.ai3d_options_locked()
	if _tab_ai3d:
		var ai3d_row1 = _tab_ai3d.get_node_or_null("Ai3dRow1")
		var ai3d_gap1 = _tab_ai3d.get_node_or_null("Ai3dGap1")
		if ai3d_row1:
			ai3d_row1.visible = true
		if ai3d_gap1:
			ai3d_gap1.visible = true
	# 3D Mode: greyed whenever AI-3D itself is off - unlike Type/Model/Hz
	# Cap below, NOT additionally greyed under Auto, since it's the only
	# control that can switch OUT of Auto.
	var mode_disabled = disabled or main.settings.host.ai_3d_speed == 0 or locked
	if main._ui_3d_mode_btn:
		main._ui_3d_mode_btn.visible = not locked
		main._ui_3d_mode_btn.disabled = mode_disabled
		main._ui_3d_mode_btn.modulate.a = 0.3 if mode_disabled else 1.0
	# Model and Hz Cap are meaningless whenever AI-3D is off or Auto is
	# choosing them. Android's platform lock applies only to Model: Standard is
	# enforced there, but its explicit Hz Cap remains user-adjustable.
	var model_disabled = disabled or main.settings.host.ai_3d_speed == 0 or (OS.get_name() != "Android" and main.settings.host.ai_3d_speed == 1)
	var hz_disabled = disabled or main.settings.host.ai_3d_speed == 0 or main.settings.host.ai_3d_speed == 1
	# Type is NOT included above (2026-08-30) - Auto was always meant to let
	# you pick GPU or CPU yourself (GPU as the default), not force GPU
	# unconditionally - only tier+model are the table's job. Only greys with
	# the same base conditions Mode itself uses (AI-3D off / sbs conflict),
	# same as effect_disabled below. See get_depth_backend_index()'s Auto
	# branch, which now reads main.settings.host.ai_3d_backend_pref instead of hardcoding
	# GPU.
	var type_disabled = disabled or main.settings.host.ai_3d_speed == 0 or locked
	if main._ui_3d_type_btn:
		main._ui_3d_type_btn.visible = not locked
		main._ui_3d_type_btn.disabled = type_disabled
		main._ui_3d_type_btn.modulate.a = 0.3 if type_disabled else 1.0
	if main._ui_3d_btn:
		main._ui_3d_btn.visible = not locked or OS.get_name() == "Android"
		main._ui_3d_btn.disabled = model_disabled
		main._ui_3d_btn.modulate.a = 0.3 if model_disabled else 1.0
	if main._ui_3d_gpu_api_btn:
		var api_disabled = disabled or main.settings.host.ai_3d_speed == 0 or main.settings_controller.is_android_ai3d_auto()
		main._ui_3d_gpu_api_btn.disabled = api_disabled
		main._ui_3d_gpu_api_btn.modulate.a = 0.3 if api_disabled else 1.0
	if main._ui_3d_priority_btn:
		var priority_disabled = disabled or main.settings.host.ai_3d_speed == 0 or main.settings_controller.get_depth_backend_index() != 2 or not main.settings_controller.depth_gpu_priority_available() or (OS.get_name() == "Android" and main.settings_controller.get_ai_3d_gpu_api_effective() != 0)
		main._ui_3d_priority_btn.disabled = priority_disabled
		main._ui_3d_priority_btn.modulate.a = 0.3 if priority_disabled else 1.0
	if main._ui_3d_hz_cap_btn:
		main._ui_3d_hz_cap_btn.disabled = hz_disabled
		main._ui_3d_hz_cap_btn.modulate.a = 0.3 if hz_disabled else 1.0
	# Separation/Convergence/Cursor Position stay live under Auto - they're
	# visual tuning controls, not something the Auto table decides. They grey
	# out whenever AI-3D itself is off; Cursor Position also has no rendering
	# effect outside the AI stereo modes (see main.gd's cursor update).
	var effect_disabled = disabled or main.settings.host.ai_3d_speed == 0
	if main._ui_3d_separation_btn:
		main._ui_3d_separation_btn.disabled = effect_disabled
		main._ui_3d_separation_btn.modulate.a = 0.3 if effect_disabled else 1.0
	if main._ui_3d_convergence_btn:
		main._ui_3d_convergence_btn.disabled = effect_disabled
		main._ui_3d_convergence_btn.modulate.a = 0.3 if effect_disabled else 1.0
	if main._ui_3d_cursor_position_btn:
		main._ui_3d_cursor_position_btn.disabled = effect_disabled
		main._ui_3d_cursor_position_btn.modulate.a = 0.3 if effect_disabled else 1.0
	if main._ui_3d_depth_sync_btn:
		main._ui_3d_depth_sync_btn.disabled = effect_disabled
		main._ui_3d_depth_sync_btn.modulate.a = 0.3 if effect_disabled else 1.0
	var refinement_disabled: bool = effect_disabled or OS.get_name() != "Android" \
		or (main.depth_estimator != null and main.depth_estimator.meteor_in_use())
	if main._ui_3d_edge_alignment_btn:
		main._ui_3d_edge_alignment_btn.disabled = refinement_disabled
		main._ui_3d_edge_alignment_btn.modulate.a = 0.3 if refinement_disabled else 1.0
	if main._ui_3d_contour_cleanup_btn:
		var cleanup_disabled: bool = refinement_disabled or not main.settings.host.ai_3d_edge_alignment
		main._ui_3d_contour_cleanup_btn.disabled = cleanup_disabled
		main._ui_3d_contour_cleanup_btn.modulate.a = 0.3 if cleanup_disabled else 1.0
	if main._ui_3d_depth_view_btn:
		main._ui_3d_depth_view_btn.disabled = effect_disabled
		main._ui_3d_depth_view_btn.modulate.a = 0.3 if effect_disabled else 1.0
	# Debug views depend on AI-3D producing depth, but are independent of the
	# Android model/type/mode lock. The lock hides selectors that cannot be
	# changed on Android; it must not disable this diagnostic control too.
	# Visibility is fixed at build time: shown on Android's AI 3D tab when
	# SHOW_AI3D_DEPTH_DEBUG is set, hidden on the desktop Settings page.
	if main._ui_3d_debug_btn:
		main._ui_3d_debug_btn.disabled = effect_disabled
		main._ui_3d_debug_btn.modulate.a = 0.3 if effect_disabled else 1.0
	if main._ui_3d_process_debug_btn:
		main._ui_3d_process_debug_btn.disabled = effect_disabled
		main._ui_3d_process_debug_btn.modulate.a = 0.3 if effect_disabled else 1.0

func update_stats_btn_state():
	update_option_btn(main._ui_stats_btn, "On" if main.settings.performance_overlay_enabled else "Off")

func update_language_btn():
	update_option_btn(main._ui_language_btn, Localization.language_name(Localization.current()))
	if _language_grid:
		for button in _language_grid.get_children():
			var selected: bool = button.get_meta(&"language_code", "") == Localization.current()
			button.add_theme_color_override("font_color",
				Color(0.35, 0.65, 1.0, 1.0) if selected else Color(1, 1, 1, 0.85))

func on_stats_toggled():
	main.toggle_performance_overlay()

func on_export_logs_pressed():
	main.export_diagnostics()

# The Language option opens a grid of languages beneath it on the Settings
# page; with this many languages, cycling through them would be tedious.
func on_language_pressed():
	if not _language_grid:
		return
	_language_grid.get_parent().visible = not _language_grid.get_parent().visible
	if _language_grid.get_parent().visible:
		_reveal_language_grid.call_deferred()
	_cull_settings_page.call_deferred()

# Hides the Settings page's buttons and labels only once they are completely
# outside the scroll area (it doesn't clip; see _build_scroll_page()). Keeping
# partially visible rows gives the page natural document-style scrolling
# instead of making whole two-row sections pop in and out. Alpha, not
# visibility, keeps the page's layout stable.
func _cull_settings_page():
	if not _settings_scroll or not is_instance_valid(_settings_scroll):
		return
	_cull_outside(_settings_scroll.get_child(0), _settings_scroll.get_global_rect())

func _cull_outside(node: Node, view: Rect2) -> void:
	for child in node.get_children():
		if child is Button or child is Label:
			var shown := 0.3 if child is Button and child.disabled else 1.0
			child.modulate.a = shown if view.intersects(child.get_global_rect()) else 0.0
		elif child is Control:
			_cull_outside(child, view)

## Settings > About > Source Code: where the source is.
## Advanced Settings hides the status line, so this shows as a toast too.
func on_source_pressed():
	var address := AppInfo.source_url().trim_prefix("https://")
	show_temporary_status(address, 8.0)
	if main.get("composition_toast"):
		main.composition_toast.show(address, main.get("xr_camera"), 8.0)

# Licences opens a grid of components beneath it, built on first use; the
# chosen component's licence shows below the grid, a page at a time.
func on_licences_pressed():
	if not _settings_scroll:
		return
	if not _licences:
		_build_licences(_settings_scroll.get_child(0))
	_licences.visible = not _licences.visible
	if _licences.visible:
		_reveal_licences.call_deferred()
	_cull_settings_page.call_deferred()

func _reveal_licences():
	if _settings_scroll and _licences:
		_settings_scroll.ensure_control_visible(_licences.get_child(1))

func _build_licences(content: Control) -> void:
	var about_row := content.find_child("SettingsAboutRow", false, false)
	_licences = VBoxContainer.new()
	_licences.name = "Licences"
	_licences.add_theme_constant_override("separation", 8)
	_licences.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_licences.visible = false
	var gap := Control.new()
	gap.custom_minimum_size = Vector2(0, 4)
	gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_licences.add_child(gap)
	var grid := GridContainer.new()
	grid.name = "LicenceGrid"
	grid.columns = 4
	grid.add_theme_constant_override("h_separation", 12)
	grid.add_theme_constant_override("v_separation", 8)
	grid.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	grid.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_licences.add_child(grid)
	var names := Licences.names()
	for i in names.size():
		var button := make_action_btn(names[i])
		button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		button.custom_minimum_size = Vector2(230, 56)
		grid.add_child(button)
		_make_scroll_friendly(button)
		var entry_index: int = i
		button.pressed.connect(_on_scroll_friendly_pressed.bind(func(): _show_licence(entry_index)))

	var nav := HBoxContainer.new()
	nav.name = "LicencePager"
	nav.alignment = BoxContainer.ALIGNMENT_CENTER
	nav.add_theme_constant_override("separation", 12)
	nav.mouse_filter = Control.MOUSE_FILTER_IGNORE
	nav.visible = false
	for step in [-1, 1]:
		var button := make_action_btn("<" if step < 0 else ">")
		button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		button.custom_minimum_size = Vector2(120, 56)
		_make_scroll_friendly(button)
		var direction: int = step
		button.pressed.connect(_on_scroll_friendly_pressed.bind(func(): _turn_licence_page(direction)))
		nav.add_child(button)
	var page_label := Label.new()
	page_label.name = "Page"
	page_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	page_label.add_theme_font_size_override("font_size", 20)
	page_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
	page_label.custom_minimum_size = Vector2(360, 0)
	page_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	page_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	nav.add_child(page_label)
	nav.move_child(page_label, 1)
	_licences.add_child(nav)

	# One Label per line, so _cull_settings_page() hides the text line by line.
	var text := VBoxContainer.new()
	text.name = "LicenceText"
	text.add_theme_constant_override("separation", 0)
	text.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for i in LICENCE_PAGE_LINES:
		var label := Label.new()
		label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		label.add_theme_font_size_override("font_size", 17)
		label.add_theme_color_override("font_color", Color(1, 1, 1, 0.6))
		label.custom_minimum_size = Vector2(0, 24)
		label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		label.visible = false
		text.add_child(label)
	_licences.add_child(text)
	content.add_child(_licences)
	if about_row:
		content.move_child(_licences, about_row.get_index() + 1)

func _show_licence(index: int) -> void:
	_licence_index = index
	_licence_lines = Licences.lines(index)
	_licence_page = 0
	var grid := _licences.get_node("LicenceGrid")
	for i in grid.get_child_count():
		grid.get_child(i).add_theme_color_override("font_color",
			Color(0.35, 0.65, 1.0, 1.0) if i == index else Color(1, 1, 1, 0.85))
	_render_licence_page()
	_settings_scroll.ensure_control_visible.call_deferred(_licences.get_node("LicencePager"))

func _turn_licence_page(step: int) -> void:
	var pages := ceili(_licence_lines.size() / float(LICENCE_PAGE_LINES))
	_licence_page = clampi(_licence_page + step, 0, maxi(pages - 1, 0))
	_render_licence_page()
	_settings_scroll.ensure_control_visible.call_deferred(_licences.get_node("LicencePager"))

func _render_licence_page() -> void:
	var pages := maxi(ceili(_licence_lines.size() / float(LICENCE_PAGE_LINES)), 1)
	var nav := _licences.get_node("LicencePager")
	nav.visible = true
	nav.get_node("Page").text = "%s  %d / %d" % [Licences.names()[_licence_index], _licence_page + 1, pages]
	nav.get_child(0).disabled = _licence_page == 0
	nav.get_child(2).disabled = _licence_page >= pages - 1
	var text := _licences.get_node("LicenceText")
	var first := _licence_page * LICENCE_PAGE_LINES
	for i in LICENCE_PAGE_LINES:
		var label: Label = text.get_child(i)
		var line := first + i
		label.visible = line < _licence_lines.size()
		label.text = _licence_lines[line] if label.visible else ""
	_cull_settings_page.call_deferred()

func _reveal_language_grid():
	if _settings_scroll and _language_grid:
		_settings_scroll.ensure_control_visible(_language_grid)

func _build_language_grid(content: Control) -> void:
	var general_row := content.find_child("SettingsGeneralRow", false, false)
	if general_row == null:
		return
	var holder := VBoxContainer.new()
	holder.name = "LanguageGridHolder"
	holder.add_theme_constant_override("separation", 0)
	holder.mouse_filter = Control.MOUSE_FILTER_IGNORE
	holder.visible = false
	var gap := Control.new()
	gap.custom_minimum_size = Vector2(0, 12)
	gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	holder.add_child(gap)
	_language_grid = GridContainer.new()
	_language_grid.name = "LanguageGrid"
	_language_grid.columns = 4
	_language_grid.add_theme_constant_override("h_separation", 12)
	_language_grid.add_theme_constant_override("v_separation", 8)
	_language_grid.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_language_grid.mouse_filter = Control.MOUSE_FILTER_IGNORE
	holder.add_child(_language_grid)
	content.add_child(holder)
	content.move_child(holder, general_row.get_index() + 1)
	for language in Localization.LANGUAGES:
		var button := make_action_btn(language["name"])
		button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		button.custom_minimum_size = Vector2(230, 56)
		button.set_meta(&"language_code", language["code"])
		_language_grid.add_child(button)
		_make_scroll_friendly(button)
		var code: String = language["code"]
		button.pressed.connect(_on_scroll_friendly_pressed.bind(func():
			holder.visible = false
			main.settings_controller.set_language(code)))

## Re-applies the current language to text composed at runtime. Plain Labels
## and Buttons hold their English key and translate themselves.
func retranslate():
	var buttons := []
	_collect_option_buttons(main.get_node("%UIRoot"), buttons)
	for button in buttons:
		_compose_option_text(button)
	update_language_btn()
	if _tooltip_visible_target != null and is_instance_valid(_tooltip_visible_target):
		_show_tooltip(_tooltip_visible_target)

func _collect_option_buttons(node: Node, result: Array) -> void:
	if node is Button and node.has_meta(OPTION_LABEL_META):
		result.append(node)
	for child in node.get_children():
		_collect_option_buttons(child, result)

## Greys out the Microphone setting while the PC offers none, unless it's on
## (so it can still be turned off).
func update_microphone_available() -> void:
	var button: Button = main._ui_microphone_btn
	if button == null: return
	var off: bool = not main.settings_controller.microphone_available() and not main.settings.microphone_enabled
	if button.disabled != off:
		button.disabled = off
		_cull_settings_page.call_deferred()

func update_ambient_btn_state():
	if _ambient_gain_btn:
		update_option_btn(_ambient_gain_btn, "%d%%" % roundi(main.settings.ambient_gain * 100.0))
	var supported = main.comp != null and main.comp.ambient_supported()
	update_option_btn(main._ui_ambient_btn, main.ambient_mode_labels[clampi(main.settings.ambient_mode, 0, main.ambient_mode_labels.size() - 1)])
	update_option_btn(main._ui_ambient_color_btn, main.ambient_color_labels[clampi(main.settings.ambient_color, 0, main.ambient_color_labels.size() - 1)])

	if main._ui_ambient_btn:
		main._ui_ambient_btn.disabled = not supported
		main._ui_ambient_btn.modulate.a = 1.0 if supported else 0.3
	var tuning_disabled = not supported or main.settings.ambient_mode == 0
	# Static uses the selected colour; Slow/Live derive their colour from the
	# rendered screen edges, so allowing this control there would be misleading.
	var color_disabled = not supported or main.settings.ambient_mode != 1
	if main._ui_ambient_color_btn:
		main._ui_ambient_color_btn.disabled = color_disabled
		main._ui_ambient_color_btn.modulate.a = 0.3 if color_disabled else 1.0

func update_screen_sources() -> void:
	# Browsers use the same layout/preset slots as captured monitors.
	if main.screen_sources != null:
		main.settings_controller._clear_staged_preset_if_mismatched()
		update_monitor_tab()

func update_monitor_tab():
	if not main._ui_apply_preset_btn:
		return
	update_option_btn(main._ui_grid_mode_btn, "On" if main.settings.grid_mode_enabled else "Off")
	update_option_btn(_layout_btn, ScreenPlacementGrid.LABELS[main.settings.placement_grid_shape])
	update_option_btn(_grid_spacing_btn, "%d cm" % roundi(main.settings.placement_grid_spacing * 100))
	update_option_btn(_grid_curve_btn, "%d%%" % main.settings.placement_grid_curve)
	# Only the cylinder and sphere surfaces curve.
	if _grid_curve_btn: _grid_curve_btn.disabled = not main.settings.grid_mode_enabled \
		or not ScreenPlacementGrid.single_surface(main.settings.placement_grid_shape)
	update_option_btn(_lock_btn, "On" if main.settings.secondary_screens_locked else "Off")
	_refresh_preset_row()
	var selected = main._staged_preset_id != &""
	var selected_preset = MonitorPresets.find_preset(String(main._staged_preset_id)) if selected else {}
	# Host monitor controls require a manifest. Placement controls also work
	# for standalone browsers and therefore remain available without a host.
	var polaris = main.settings.host.is_polaris_host
	if _layout_btn: _layout_btn.disabled = false
	main._ui_apply_preset_btn.disabled = not polaris
	main._ui_save_preset_btn.disabled = not polaris
	main._ui_grid_mode_btn.disabled = false
	main._ui_remove_preset_btn.disabled = not polaris or not selected or selected_preset.get("built_in", true)
	for card in _preset_row.get_children():
		if card is Button:
			card.disabled = not polaris

func _cycle_monitors_btn():
	var real_total = maxi(1, mini(main.settings_controller._real_monitor_count(), main.settings_controller.monitor_screen_capacity()))
	var n = main._staged_physical_count + 1
	if n > real_total:
		n = main.settings_controller.min_physical_count()
	main.settings_controller.stage_monitor_count(n)
	update_monitor_tab()

func _cycle_virtual_btn():
	# The client allows up to 4 in total, but never more than the host reports it can make.
	var host_max: int = main.settings.host.virtual_display_max_count
	var max_virtual = maxi(0, mini(host_max, main.settings_controller.monitor_screen_capacity() - main._staged_physical_count))
	var n = main._staged_virtual_count + 1
	if n > max_virtual:
		n = 0
	main.settings_controller.stage_virtual_count(n)
	update_monitor_tab()

func _on_apply_preset_pressed():
	main.settings_controller.apply_staged_monitor_config()
	update_monitor_tab()

func _on_save_preset_pressed():
	main.settings_controller.save_current_as_preset()
	update_monitor_tab()

func _on_remove_preset_pressed():
	main.settings_controller.remove_selected_preset()
	update_monitor_tab()

# Rebuilds Row 2 with one card per preset whose screen_count matches what's
# currently staged (Row 1) - a screen-count mismatch between a picked preset
# and the staged Monitors/Virtual total can then never happen through the UI,
# which is what lets apply_staged_monitor_config() apply a preset's positions
# directly without needing to reconcile a mismatch at Apply time.
func _refresh_preset_row():
	# Legacy cards remain readable for migration, but placement no longer uses them.
	if not _preset_row:
		return
	for c in _preset_row.get_children():
		_preset_row.remove_child(c)
		c.queue_free()

	refresh_ui_buttons()

# Presets have no display name (per spec, identified purely by their layout
# picture) - each card is just a small grid diagram: one block per screen,
# light blue for primary (matching the primary grab bar color), dim white for
# secondaries.
func _build_preset_card(preset: Dictionary, is_selected: bool) -> Button:
	var card = Button.new()
	_set_button_tooltip(card, "Select this monitor layout preset.")
	card.focus_mode = Control.FOCUS_NONE
	card.text = ""
	card.custom_minimum_size = PRESET_CARD_SIZE
	card.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var style = StyleBoxFlat.new()
	style.bg_color = Color(1, 1, 1, 0.16) if is_selected else Color(1, 1, 1, 0.04)
	style.set_corner_radius_all(10)
	if is_selected:
		style.set_border_width_all(2)
		style.border_color = PRESET_PRIMARY_COLOR
	card.add_theme_stylebox_override("normal", style)
	var hover = style.duplicate()
	hover.bg_color = Color(1, 1, 1, 0.22)
	card.add_theme_stylebox_override("hover", hover)
	card.add_theme_stylebox_override("pressed", hover)

	var diagram = Control.new()
	diagram.custom_minimum_size = PRESET_DIAGRAM_SIZE
	diagram.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	diagram.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	diagram.mouse_filter = Control.MOUSE_FILTER_IGNORE
	diagram.position = (PRESET_CARD_SIZE - PRESET_DIAGRAM_SIZE) * 0.5
	_draw_preset_blocks(diagram, preset)
	card.add_child(diagram)

	var id = preset.get("id", "")
	card.button_down.connect(func():
		if _layout_popup: _layout_popup.hide()
		main.settings_controller.select_monitor_preset(StringName(id))
		_refresh_preset_row()
	)
	return card

func _draw_preset_blocks(diagram: Control, preset: Dictionary):
	var cols = float(MonitorGrid.COLS)
	var rows = float(MonitorGrid.ROWS)
	var span = float(MonitorGrid.SPAN)
	var size = PRESET_DIAGRAM_SIZE
	var margin = 1.5
	for entry in preset.get("screens", []):
		var is_grid = entry.get("grid_mode", true)
		var gx = 3
		var gy = 1
		if is_grid and entry.get("grid_pos") != null:
			var gp: Array = entry["grid_pos"]
			gx = gp[0]
			gy = gp[1]
		# Free-mode entries have no grid cell - approximated at the grid
		# center purely for the picker's diagram (dimmed to signal it's not
		# exact); this never affects actual placement.
		var rect = ColorRect.new()
		rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var x0 = (gx / cols) * size.x
		var y0 = (gy / rows) * size.y
		var w = (span / cols) * size.x
		var h = (span / rows) * size.y
		rect.position = Vector2(x0 + margin, y0 + margin)
		rect.size = Vector2(w - margin * 2, h - margin * 2)
		rect.color = PRESET_PRIMARY_COLOR if entry.get("is_primary", false) else PRESET_SECONDARY_COLOR
		if not is_grid:
			rect.color.a *= 0.5
		diagram.add_child(rect)

## The gear opens Advanced Settings; pressed again, it returns to the tab that
## was open before.
func toggle_settings_page():
	if _current_tab == SETTINGS_TAB:
		switch_tab(_tab_before_settings)
	else:
		_tab_before_settings = _current_tab
		switch_tab(SETTINGS_TAB)

func update_ui():
	main.get_node("%Crosshair").visible = (not main.is_xr_active and not main.mouse_captured_by_stream)
	main.get_node("%Laser").visible = main.is_xr_active
	refresh_pcvr_menu()

func pcvr_settings_available() -> bool:
	return main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE or (main.get("welcome_screen") != null and main.welcome_screen.xr_settings_available())

func process_pcvr_menu(delta: float) -> void:
	_pcvr_refresh_elapsed += delta
	if _pcvr_refresh_elapsed < 0.25: return
	_pcvr_refresh_elapsed = 0.0
	refresh_pcvr_menu()

func refresh_pcvr_menu() -> void:
	if not is_instance_valid(_pcvr_link): return
	if _pcvr_resolution_range_btn:
		update_option_btn(_pcvr_resolution_range_btn, "On" if _pcvr_video.extended_resolution_range else "Off")
	if main.get("settings_controller") != null:
		main.settings_controller.refresh_pcvr_timing_ui()
	var active: bool = main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE
	if not pcvr_settings_available() and _current_tab == PCVR_PAGE:
		switch_tab(_desktop_tab_before_pcvr)
	_pcvr_link.visible = pcvr_settings_available() or _current_tab == PCVR_PAGE
	_pcvr_link.text = "Desktop" if _current_tab == PCVR_PAGE else "PCVR"
	var link_color := Color(0.35, 1.0, 0.5) if active else Color(1, 1, 1, 0.6)
	if not _pcvr_link.has_theme_color_override("font_color") or _pcvr_link.get_theme_color("font_color") != link_color:
		_pcvr_link.add_theme_color_override("font_color", link_color)
	if _pcvr_exit_btn: _pcvr_exit_btn.visible = active
	if _current_tab == PCVR_PAGE and is_instance_valid(_pcvr_info):
		var backend = main.pcvr_test.backend
		var status: Dictionary = backend.get_test_status() if backend else {}
		_pcvr_info.text = "Resolution / Codec: next session • Bitrate / foveation / filters: live" if active else "Ready for XR • Preferences apply to your next session."
		var xr_control = main.welcome_screen.get_xr_control()
		if not active and xr_control.state not in ["watching", "prepared"]:
			_pcvr_info.text = "PCVR setup • Connect and approve this headset in Meteor on your PC."
		if _pcvr_resolution_btn:
			var recommended := PCVRVideoSettings.reference_eye_dimensions(backend, main.get("stream_backend"))
			var max_frame: Vector2i = xr_control.encoder_max_frame() if xr_control.has_method("encoder_max_frame") else Vector2i.ZERO
			var codec := VideoEncodingOptions.wire_name(_resolved_pcvr_codec(_pcvr_video)) if xr_control.has_method("preferred_codec") else ""
			var size := _pcvr_video.session_eye_dimensions(512, recommended, max_frame, codec, PCVRVideoSettings.STREAM_FPS)
			var label := "%d%%" % _pcvr_video.resolution_percent if _pcvr_video.resolution_percent > 0 else "Custom"
			var running := Vector2i(int(status.get("projection_eye_size", 0)), int(status.get("projection_eye_height", status.get("projection_eye_size", 0))))
			if active and running.x > 0 and running.y > 0 and size != running:
				label += " (restart)"
				_pcvr_info.text += "\nNext session: %d × %d / eye (restart required)" % [size.x, size.y]
			update_option_btn(_pcvr_resolution_btn, label)
			if not active and recommended.x > 0: _pcvr_info.text += "\nNext session: %d × %d / eye" % [size.x, size.y]
		if _pcvr_foveation_btn:
			var foveation_supported: bool = main.welcome_screen.xr_foveation_available()
			update_option_btn(_pcvr_foveation_btn, "On" if _pcvr_video.foveated_encoding and foveation_supported else "Off")
			_pcvr_foveation_btn.disabled = not foveation_supported
			_set_button_tooltip(_pcvr_foveation_btn, "Fixed-centre encoding preserves centre quality and compresses the edges more. Not eye-tracked. Applies live. Default Off." if foveation_supported else "Foveated encoding is unavailable with this host encoder. Your preference is retained for supported encoders.")
			var encoder_caps: Dictionary = main.welcome_screen.xr_encoder_capabilities()
			if active and not foveation_supported:
				_pcvr_info.text = _pcvr_info.text.replace("Bitrate / foveation / filters: live", "Filters: live • Foveated encoding: unavailable")
				if encoder_caps.get("live_bitrate", true) == false: _pcvr_info.text += " • Bitrate: next session"
		if _pcvr_codec_btn:
			var label := VideoEncodingOptions.label(_resolved_pcvr_codec(_pcvr_video))
			if active and not _pcvr_codec_matches_session(_pcvr_video): label += " (restart)"
			update_option_btn(_pcvr_codec_btn, label)
		if _pcvr_bitrate_btn:
			var label := "%d Mbps" % _pcvr_video.bitrate_mbps if _pcvr_video.bitrate_mbps else "Auto"
			if active and not _pcvr_codec_matches_session(_pcvr_video):
				label += " (restart)"
				_pcvr_info.text = _pcvr_info.text.replace("Bitrate / foveation / filters: live", "Bitrate: next session • Foveation / filters: live")
			update_option_btn(_pcvr_bitrate_btn, label)
		if _pcvr_status:
			if active:
				_pcvr_telemetry.sample(status, Time.get_ticks_msec())
				_pcvr_status.text = _pcvr_telemetry.describe(status, main.display_refresh_rate, Engine.get_frames_per_second())
				if main.get("welcome_screen") != null:
					var bitrate_text: String = main.welcome_screen.xr_bitrate_message()
					if not bitrate_text.is_empty(): _pcvr_status.text += "\n" + bitrate_text
			else:
				_pcvr_telemetry = PCVRTelemetry.new()
				_pcvr_status.text = "No XR session running"
				if not xr_control.message.is_empty(): _pcvr_status.text = xr_control.message
		var supported := bool(status.get("pcvr_post_processing_supported", false))
		for button in [_pcvr_sharpen_btn, _pcvr_sampling_btn]:
			if button: button.disabled = not supported
		if _pcvr_sharpen_btn: update_option_btn(_pcvr_sharpen_btn, ["Off", "Normal", "Quality"][_pcvr_video.sharpen] if supported else "Unavailable")
		if _pcvr_sampling_btn: update_option_btn(_pcvr_sampling_btn, ["Off", "Normal", "Quality"][_pcvr_video.sampling] if supported else "Unavailable")
		if backend and backend.has_method("set_pcvr_post_processing"):
			backend.set_pcvr_post_processing(_pcvr_video.sharpen, _pcvr_video.sampling)

func _cycle_pcvr_post(sharpen: bool, selected: int = -1) -> void:
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	if selected < -1 or selected > 2: return
	if sharpen: pending.sharpen = selected if selected >= 0 else (pending.sharpen + 1) % 3
	else: pending.sampling = selected if selected >= 0 else (pending.sampling + 1) % 3
	if pending.save_to() != OK:
		main._log("[PCVR] Could not save post-processing preferences")
		return
	_pcvr_video = pending
	refresh_pcvr_menu()

static func square_toolbar_button(button: Button) -> void:
	button.size_flags_vertical = Control.SIZE_FILL
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		var style = button.get_theme_stylebox(state)
		if style is StyleBoxFlat:
			style = style.duplicate()
			style.set_corner_radius_all(0)
			button.add_theme_stylebox_override(state, style)

func _cycle_pcvr_video(resolution: bool, selected: int = -1) -> void:
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	if not resolution and pending.codec_choice == -1: pending.codec_choice = _resolved_pcvr_codec(pending)
	if resolution:
		if selected < 0:
			pending.cycle_resolution()
		else:
			var values: Array = pending.EXTENDED_RESOLUTION_PERCENTAGES if pending.extended_resolution_range else pending.RESOLUTION_PERCENTAGES
			if selected < values[0] or selected > values[-1] or selected == pending.resolution_percent: return
			pending.resolution_percent = selected
	else:
		if selected < 0:
			pending.cycle_bitrate()
		else:
			if selected != 0 and (selected < 8 or selected > VideoEncodingOptions.maximum_bitrate(pending.effective_codec_choice())): return
			if selected == pending.bitrate_mbps: return
			pending.set_bitrate(selected)
	if pending.save_to() != OK:
		main._log("[PCVR] Could not save video preferences")
		return
	_pcvr_video = pending
	if resolution and main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE:
		var running: Dictionary = main.pcvr_test.backend.get_test_status()
		main._log("[PCVR] Resolution %d%% saved for next XR session; active %dx%d unchanged" % [pending.resolution_percent, int(running.get("projection_eye_size", 0)), int(running.get("projection_eye_height", running.get("projection_eye_size", 0)))])
	if not resolution and main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE and _pcvr_codec_matches_session(pending):
		if not main.welcome_screen.update_xr_bitrate(pending.bitrate_mbps):
			main._log("[PCVR] Live bitrate unavailable; preference saved for next session")
	refresh_pcvr_menu()

func _resolved_pcvr_codec(pending: PCVRVideoSettings) -> int:
	if pending.codec_choice in VideoEncodingOptions.CHOICES: return pending.codec_choice
	var preferred: String = main.welcome_screen.get_xr_control().preferred_codec(main.get("device_is_quest3") == true)
	return VideoEncodingOptions.HEVC if preferred == "h265" else VideoEncodingOptions.H264

func refresh_bitrate_limits() -> void:
	close_settings_popup()
	update_option_btn(main._ui_extended_bitrate_btn, "On" if main.settings.extended_bitrate_limits else "Off")
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	pending.save_to()
	_pcvr_video = pending
	if main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE and _pcvr_codec_matches_session(pending):
		main.welcome_screen.update_xr_bitrate(pending.bitrate_mbps)
	refresh_pcvr_menu()
	refresh_ui_buttons()

func _pcvr_codec_matches_session(pending: PCVRVideoSettings) -> bool:
	var status: Dictionary = main.pcvr_test.backend.get_test_status() if main.pcvr_test.backend else {}
	var running := "h265" if int(status.get("video_codec", 1)) == 2 else "h264"
	return running == VideoEncodingOptions.wire_name(_resolved_pcvr_codec(pending))

func _set_pcvr_codec(value: int) -> void:
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	var wire := VideoEncodingOptions.wire_name(value)
	var caps: Dictionary = main.welcome_screen.xr_encoder_capabilities()
	if wire not in ["h264", "h265"] or wire not in caps.get("codecs", ["h264", "h265"]): return
	if pending.codec_choice == -1: pending.codec_choice = _resolved_pcvr_codec(pending)
	if not pending.select_codec(value): return
	if pending.save_to() != OK: return
	_pcvr_video = pending
	if main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE and _pcvr_codec_matches_session(pending):
		main.welcome_screen.update_xr_bitrate(pending.bitrate_mbps)
	refresh_pcvr_menu()

func _open_pcvr_choices(setting: StringName) -> void:
	clear_tooltip()
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	var title := ""
	var current: int
	var choices: Array = []
	var commit := Callable()
	if setting == &"resolution":
		var values: Array = pending.EXTENDED_RESOLUTION_PERCENTAGES if pending.extended_resolution_range else pending.RESOLUTION_PERCENTAGES
		_settings_popup.open_slider("Resolution", pending.resolution_percent if pending.resolution_percent > 0 else 100, values[0], values[-1], 1, "%", Callable(),
			func(value): _cycle_pcvr_video(true, int(value)), Callable(), "100% (Default)", func(): _cycle_pcvr_video(true, 100))
		refresh_ui_buttons()
		return
	if setting == &"bitrate":
		_settings_popup.open_slider("Bitrate", pending.bitrate_mbps if pending.bitrate_mbps > 0 else 80, 8, VideoEncodingOptions.maximum_bitrate(_resolved_pcvr_codec(pending)), 1, " Mbps", Callable(),
			func(value): _cycle_pcvr_video(false, int(value)), Callable(), "Auto", func(): _cycle_pcvr_video(false, 0))
		refresh_ui_buttons()
		return
	match setting:
		&"codec":
			title = "Codec"
			current = _resolved_pcvr_codec(pending)
			var caps: Dictionary = main.welcome_screen.xr_encoder_capabilities()
			for value in [VideoEncodingOptions.H264, VideoEncodingOptions.H264_PLUS, VideoEncodingOptions.HEVC]:
				if VideoEncodingOptions.wire_name(value) in caps.get("codecs", ["h264", "h265"]):
					choices.append({"id": value, "label": VideoEncodingOptions.label(value)})
			commit = _set_pcvr_codec
		&"sharpen", &"sampling":
			var sharpen := setting == &"sharpen"
			title = "Sharpen" if sharpen else "Supersampling"
			current = pending.sharpen if sharpen else pending.sampling
			for value in 3: choices.append({"id": value, "label": ["Off", "Normal", "Quality"][value]})
			commit = func(value): _cycle_pcvr_post(sharpen, int(value))
	if choices.is_empty(): return
	_settings_popup.open_choices(title, choices, current, commit)
	refresh_ui_buttons()

func toggle_pcvr_resolution_range() -> void:
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	pending.extended_resolution_range = not pending.extended_resolution_range
	if pending.save_to() != OK:
		main._log("[PCVR] Could not save resolution range")
		return
	_pcvr_video = pending
	refresh_pcvr_menu()

func toggle_pcvr_foveation() -> void:
	if not main.welcome_screen.xr_foveation_available(): return
	var pending := PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	pending.load_from()
	pending.foveated_encoding = not pending.foveated_encoding
	if pending.save_to() != OK:
		main._log("[PCVR] Could not save foveated encoding")
		return
	_pcvr_video = pending
	if main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE:
		if not main.welcome_screen.update_xr_foveation(pending.foveated_encoding):
			main._log("[PCVR] Live foveation unavailable; saved for next session")
	refresh_pcvr_menu()

func toggle_pcvr_page() -> void:
	if _current_tab != PCVR_PAGE and not pcvr_settings_available(): return
	if _current_tab == PCVR_PAGE:
		switch_tab(_desktop_tab_before_pcvr)
	else:
		_desktop_tab_before_pcvr = _current_tab
		switch_tab(PCVR_PAGE)
	refresh_pcvr_menu()

func is_pcvr_page_open() -> bool:
	return _current_tab == PCVR_PAGE

func open_pcvr_page() -> void:
	if _settings_popup: _settings_popup.close()
	_vr_library_open = false
	if _vr_library: _vr_library.visible = false
	if _current_tab != PCVR_PAGE:
		_desktop_tab_before_pcvr = _current_tab
	switch_tab(PCVR_PAGE)
	refresh_pcvr_menu()

func open_vr_apps() -> void:
	if not pcvr_settings_available(): return
	if main.pcvr_handover.state == main.pcvr_handover.State.ACTIVE:
		main.pcvr_handover.open_pcvr_menu()
	else:
		open_pcvr_page()
		if not main.ui_visible: main._toggle_ui()
	_vr_library_open = true
	_pcvr_page.visible = false
	_vr_library.visible = true
	_update_pcvr_tabs()
	_vr_library.open_library()
	refresh_ui_buttons()

func _update_pcvr_tabs() -> void:
	for button in [_pcvr_stream_tab, _pcvr_apps_tab]:
		if not button: continue
		var selected: bool = _vr_library_open if button == _pcvr_apps_tab else not _vr_library_open
		var style := StyleBoxFlat.new()
		style.bg_color = Color(1, 1, 1, 0.12 if selected else 0.04)
		style.set_corner_radius_all(16)
		style.set_content_margin_all(12)
		button.add_theme_stylebox_override("normal", style)
		button.add_theme_color_override("font_color", Color(1, 1, 1, 1.0 if selected else 0.5))

func close_vr_apps() -> void:
	_vr_library_open = false
	if _vr_library: _vr_library.visible = false
	_pcvr_page.visible = _current_tab == PCVR_PAGE
	_update_pcvr_tabs()
	refresh_ui_buttons()

func switch_tab(tab: int):
	if _settings_popup: _settings_popup.close()
	clear_tooltip()
	if _layout_popup: _layout_popup.hide()
	_current_tab = tab
	_tab_display.visible = (tab == 0)
	_tab_stream.visible = (tab == 1)
	if _tab_control: _tab_control.visible = (tab == 2)
	if _tab_monitors: _tab_monitors.visible = (tab == 5)
	if _tab_ai3d: _tab_ai3d.visible = (tab == 3)
	if _tab_picture: _tab_picture.visible = (tab == 4)
	if _tab_settings: _tab_settings.visible = (tab == SETTINGS_TAB)
	if tab != PCVR_PAGE: _vr_library_open = false
	if _vr_library: _vr_library.visible = tab == PCVR_PAGE and _vr_library_open
	if _pcvr_page: _pcvr_page.visible = (tab == PCVR_PAGE and not _vr_library_open)
	if _pcvr_tabs: _pcvr_tabs.visible = tab == PCVR_PAGE
	_update_pcvr_tabs()
	if _settings_gear_btn: _settings_gear_btn.visible = true
	if main._ui_exit_btn: main._ui_exit_btn.visible = true
	if main._ui_disconnect_btn:
		main._ui_disconnect_btn.visible = main.is_streaming or tab == PCVR_PAGE
		main._ui_disconnect_btn.disabled = not main.is_streaming
	var tab_active_style = StyleBoxFlat.new()
	tab_active_style.bg_color = Color(1, 1, 1, 0.12)
	tab_active_style.set_corner_radius_all(16)
	tab_active_style.set_content_margin_all(12)
	var tab_inactive_style = StyleBoxFlat.new()
	tab_inactive_style.bg_color = Color(1, 1, 1, 0.04)
	tab_inactive_style.set_corner_radius_all(16)
	tab_inactive_style.set_content_margin_all(12)
	_tab_btn_display.add_theme_stylebox_override("normal", tab_active_style if tab == 0 else tab_inactive_style)
	_tab_btn_display.add_theme_stylebox_override("hover", tab_active_style)
	_tab_btn_stream.add_theme_stylebox_override("normal", tab_active_style if tab == 1 else tab_inactive_style)
	_tab_btn_stream.add_theme_stylebox_override("hover", tab_active_style)
	if _tab_btn_control:
		_tab_btn_control.add_theme_stylebox_override("normal", tab_active_style if tab == 2 else tab_inactive_style)
		_tab_btn_control.add_theme_stylebox_override("hover", tab_active_style)
		_tab_btn_control.add_theme_color_override("font_color", Color(1, 1, 1, 1.0) if tab == 2 else Color(1, 1, 1, 0.5))
	if _tab_btn_monitors:
		_tab_btn_monitors.add_theme_stylebox_override("normal", tab_active_style if tab == 5 else tab_inactive_style)
		_tab_btn_monitors.add_theme_stylebox_override("hover", tab_active_style)
		_tab_btn_monitors.add_theme_color_override("font_color", Color(1, 1, 1, 1.0) if tab == 5 else Color(1, 1, 1, 0.5))
	if _tab_btn_ai3d:
		_tab_btn_ai3d.add_theme_stylebox_override("normal", tab_active_style if tab == 3 else tab_inactive_style)
		_tab_btn_ai3d.add_theme_stylebox_override("hover", tab_active_style)
		_tab_btn_ai3d.add_theme_color_override("font_color", Color(1, 1, 1, 1.0) if tab == 3 else Color(1, 1, 1, 0.5))
	if _tab_btn_picture:
		_tab_btn_picture.add_theme_stylebox_override("normal", tab_active_style if tab == 4 else tab_inactive_style)
		_tab_btn_picture.add_theme_stylebox_override("hover", tab_active_style)
		_tab_btn_picture.add_theme_color_override("font_color", Color(1, 1, 1, 1.0) if tab == 4 else Color(1, 1, 1, 0.5))
	if _settings_gear_btn:
		# The gear stands in for the Settings tab button, so it carries the
		# active-tab highlight instead.
		_settings_gear_btn.add_theme_color_override("icon_normal_color",
			Color(0.35, 0.65, 1.0, 1.0) if tab == SETTINGS_TAB else Color(1, 1, 1, 0.5))
	if tab == SETTINGS_TAB and _settings_scroll:
		_settings_scroll.scroll_vertical = 0
		_cull_settings_page.call_deferred()
	for node in _settings_hidden_chrome:
		if is_instance_valid(node):
			node.visible = tab not in [SETTINGS_TAB, PCVR_PAGE]
	if _brand_label:
		_brand_label.text = "PCVR Settings" if tab == PCVR_PAGE else ("Advanced Settings" if tab == SETTINGS_TAB else "Nightfall")
	if _bottom_margin:
		_bottom_margin.custom_minimum_size.y = SETTINGS_BOTTOM_MARGIN_PX if tab == SETTINGS_TAB else MENU_BOTTOM_MARGIN_PX
	_tab_btn_display.add_theme_color_override("font_color", Color(1, 1, 1, 1.0) if tab == 0 else Color(1, 1, 1, 0.5))
	_tab_btn_stream.add_theme_color_override("font_color", Color(1, 1, 1, 1.0) if tab == 1 else Color(1, 1, 1, 0.5))

	if tab == 5:
		update_screen_sources()
		update_monitor_tab()

	var ui_buttons = []
	_collect_buttons(main.get_node("%UIRoot"), ui_buttons)
	main.xr_interaction.populate_ui_buttons(ui_buttons)

func build_ui():
	clear_tooltip()
	main.ui_panel_3d.mesh.size = main._ui_mesh_size + Vector2(0, main.UI_TOOLTIP_STRIP_METERS)
	main.ui_panel_3d.mesh.center_offset = Vector3(0, main.UI_TOOLTIP_STRIP_METERS * 0.5, 0)
	main.ui_viewport.size = main._ui_viewport_size + Vector2i(0, main.UI_TOOLTIP_STRIP_PX)
	var col_shape = main.ui_panel_3d.get_node("Area3D/CollisionShape3D")
	if col_shape and col_shape.shape:
		# Increase the hitbox size by 0.2m on width and height to make clicking much easier
		col_shape.shape.size = Vector3(main._ui_mesh_size.x + 0.20, main._ui_mesh_size.y + 0.20, 0.05)
	var root = main.get_node("%UIRoot")
	root.set_anchors_and_offsets_preset(Control.PRESET_TOP_LEFT)
	root.position = Vector2(0, main.UI_TOOLTIP_STRIP_PX)
	root.size = main._ui_viewport_size
	for child in root.get_children():
		if child.name != "IPInput" and child.name != "Numpad":
			child.queue_free()
	_build_tooltip_surface()

	main._btn_style = StyleBoxFlat.new()
	main._btn_style.bg_color = Color(1, 1, 1, 0.06)
	main._btn_style.set_corner_radius_all(20)
	main._btn_style.set_content_margin_all(16)

	main._btn_hover = StyleBoxFlat.new()
	main._btn_hover.bg_color = Color(1, 1, 1, 0.12)
	main._btn_hover.set_corner_radius_all(20)
	main._btn_hover.set_content_margin_all(16)

	var panel_bg = StyleBoxFlat.new()
	panel_bg.bg_color = Color(0.06, 0.06, 0.1, 0.92)
	panel_bg.set_corner_radius_all(32)
	panel_bg.set_content_margin_all(0)

	var panel = PanelContainer.new()
	panel.name = "Panel"
	panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	panel.add_theme_stylebox_override("panel", panel_bg)
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(panel)

	var brand = Label.new()
	_brand_label = brand
	brand.name = "Brand"
	brand.text = "Nightfall"
	brand.add_theme_font_size_override("font_size", 30)
	brand.add_theme_color_override("font_color", Color(1, 1, 1, 1))
	brand.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	brand.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	brand.anchor_left = 0.0
	brand.anchor_right = 1.0
	brand.anchor_top = 0.0
	brand.anchor_bottom = 0.0
	brand.offset_top = 0.0
	brand.offset_bottom = 30.0
	brand.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(brand)

	var vbox = VBoxContainer.new()
	vbox.name = "VBox"
	vbox.add_theme_constant_override("separation", 0)
	vbox.size_flags_vertical = Control.SIZE_FILL
	vbox.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.add_child(vbox)

	# PanelContainer always stretches each direct child across its full content
	# rectangle. Use one full-size plain Control as the overlay root so the
	# toolbar and Advanced page can have independent, respected bounds inside
	# it instead of both being expanded to the entire menu height.
	var overlay = Control.new()
	overlay.name = "MenuOverlay"
	overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.add_child(overlay)
	_settings_popup = SettingsOptionPopup.new()
	_settings_popup.name = "SettingsOptionPopup"
	overlay.add_child(_settings_popup)
	background_menu = BackgroundMenu.new(main, main.room_catalogue)
	overlay.add_child(background_menu)

	# Reserve the toolbar's place in the VBox, but host the real toolbar as a
	# later sibling of the VBox. Advanced Settings cannot use normal clipping
	# under GLES, so this makes the toolbar a genuine overlay above the entire
	# scrolling subtree for both drawing and GUI hit testing.
	var top_row_space = Control.new()
	top_row_space.name = "TopRowSpace"
	top_row_space.custom_minimum_size = Vector2(0, 60)
	top_row_space.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vbox.add_child(top_row_space)

	var top_row = HBoxContainer.new()
	top_row.name = "TopRow"
	top_row.set_anchors_preset(Control.PRESET_TOP_WIDE)
	top_row.offset_bottom = 60
	# The removed host label used to contribute a 60px minimum height, which
	# implicitly kept every toolbar button at this height. Preserve that layout
	# explicitly now that the duplicate host text is gone.
	top_row.custom_minimum_size = Vector2(0, 60)
	top_row.add_theme_constant_override("separation", 0)
	top_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.add_child(top_row)

	main._ui_center_btn = Button.new()
	main._ui_center_btn.text = "\u25C9"
	_set_button_tooltip(main._ui_center_btn, "Return the menu and screens to their default positions.")
	main._ui_center_btn.focus_mode = Control.FOCUS_NONE
	main._ui_center_btn.custom_minimum_size = Vector2(60, 36)
	main._ui_center_btn.add_theme_font_size_override("font_size", 22)
	main._ui_center_btn.add_theme_color_override("font_color", Color(0.5, 0.7, 1.0, 0.6))
	main._ui_center_btn.add_theme_color_override("font_hover_color", Color(0.6, 0.8, 1.0, 1.0))
	var center_style = main._btn_style.duplicate()
	center_style.content_margin_left = 10
	center_style.content_margin_right = 10
	center_style.content_margin_top = 2
	center_style.content_margin_bottom = 2
	center_style.set_corner_radius_all(0)
	center_style.set_corner_radius(CORNER_TOP_LEFT, 32)
	var center_hover = main._btn_hover.duplicate()
	center_hover.content_margin_left = 10
	center_hover.content_margin_right = 10
	center_hover.content_margin_top = 2
	center_hover.content_margin_bottom = 2
	center_hover.bg_color = Color(0.2, 0.5, 0.86, 0.3)
	center_hover.set_corner_radius_all(0)
	center_hover.set_corner_radius(CORNER_TOP_LEFT, 32)
	main._ui_center_btn.add_theme_stylebox_override("normal", center_style)
	main._ui_center_btn.add_theme_stylebox_override("hover", center_hover)
	main._ui_center_btn.add_theme_stylebox_override("pressed", center_hover)
	top_row.add_child(main._ui_center_btn)
	_pcvr_link = make_action_btn("PCVR")
	_pcvr_link.name = "PCVRMenuLink"
	square_toolbar_button(_pcvr_link)
	_pcvr_link.custom_minimum_size = Vector2(110, 36)
	_pcvr_link.add_theme_color_override("font_color", Color(0.35, 1.0, 0.5))
	_pcvr_link.visible = false
	_set_button_tooltip(_pcvr_link, "Switch between PCVR and desktop settings without changing screen visibility.")
	_pcvr_link.pressed.connect(toggle_pcvr_page)
	top_row.add_child(_pcvr_link)

	# Logs and Stats used to sit here; they moved onto the Settings page,
	# which this gear opens in place of a seventh tab button.
	_settings_gear_btn = Button.new()
	_settings_gear_btn.name = "SettingsGear"
	_settings_gear_btn.icon = load("res://src/assets/gear_icon.svg")
	_settings_gear_btn.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_set_button_tooltip(_settings_gear_btn, "Open settings: language, logs, stats, and connection options.")
	_settings_gear_btn.focus_mode = Control.FOCUS_NONE
	_settings_gear_btn.custom_minimum_size = Vector2(60, 36)
	_settings_gear_btn.add_theme_color_override("icon_normal_color", Color(1, 1, 1, 0.5))
	_settings_gear_btn.add_theme_color_override("icon_hover_color", Color(1, 1, 1, 1))
	_settings_gear_btn.add_theme_color_override("icon_pressed_color", Color(1, 1, 1, 1))
	var gear_style = main._btn_style.duplicate()
	gear_style.content_margin_left = 10
	gear_style.content_margin_right = 10
	gear_style.content_margin_top = 2
	gear_style.content_margin_bottom = 2
	gear_style.set_corner_radius_all(0)
	gear_style.set_corner_radius(CORNER_BOTTOM_RIGHT, 32)
	var gear_hover = main._btn_hover.duplicate()
	gear_hover.content_margin_left = 10
	gear_hover.content_margin_right = 10
	gear_hover.content_margin_top = 2
	gear_hover.content_margin_bottom = 2
	gear_hover.set_corner_radius_all(0)
	gear_hover.set_corner_radius(CORNER_BOTTOM_RIGHT, 32)
	_settings_gear_btn.add_theme_stylebox_override("normal", gear_style)
	_settings_gear_btn.add_theme_stylebox_override("hover", gear_hover)
	_settings_gear_btn.add_theme_stylebox_override("pressed", gear_hover)
	top_row.add_child(_settings_gear_btn)

	var left_spacer = Control.new()
	left_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	left_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	top_row.add_child(left_spacer)

	var right_spacer = Control.new()
	right_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	top_row.add_child(right_spacer)

	main._ui_exit_btn = Button.new()
	main._ui_exit_btn.text = "Exit"
	_set_button_tooltip(main._ui_exit_btn, "Close Nightfall.")
	main._ui_exit_btn.focus_mode = Control.FOCUS_NONE
	main._ui_exit_btn.custom_minimum_size = Vector2(100, 36)
	main._ui_exit_btn.add_theme_font_size_override("font_size", 22)
	main._ui_exit_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.5))
	main._ui_exit_btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	var exit_style = main._btn_style.duplicate()
	exit_style.content_margin_left = 14
	exit_style.content_margin_right = 14
	exit_style.content_margin_top = 2
	exit_style.content_margin_bottom = 2
	exit_style.set_corner_radius_all(0)
	exit_style.set_corner_radius(CORNER_BOTTOM_LEFT, 32)
	var exit_hover = main._btn_hover.duplicate()
	exit_hover.content_margin_left = 14
	exit_hover.content_margin_right = 14
	exit_hover.content_margin_top = 2
	exit_hover.content_margin_bottom = 2
	exit_hover.set_corner_radius_all(0)
	exit_hover.set_corner_radius(CORNER_BOTTOM_LEFT, 32)
	main._ui_exit_btn.add_theme_stylebox_override("normal", exit_style)
	main._ui_exit_btn.add_theme_stylebox_override("hover", exit_hover)
	main._ui_exit_btn.add_theme_stylebox_override("pressed", exit_hover)
	top_row.add_child(main._ui_exit_btn)

	main._ui_disconnect_btn = Button.new()
	main._ui_disconnect_btn.text = "Disconnect"
	_set_button_tooltip(main._ui_disconnect_btn, "End the current stream and return to server selection.")
	main._ui_disconnect_btn.focus_mode = Control.FOCUS_NONE
	main._ui_disconnect_btn.custom_minimum_size = Vector2(140, 36)
	main._ui_disconnect_btn.add_theme_font_size_override("font_size", 22)
	main._ui_disconnect_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.5))
	main._ui_disconnect_btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	var disc_style = main._btn_style.duplicate()
	disc_style.content_margin_left = 10
	disc_style.content_margin_right = 10
	disc_style.content_margin_top = 2
	disc_style.content_margin_bottom = 2
	disc_style.set_corner_radius_all(0)
	var disc_hover = main._btn_hover.duplicate()
	disc_hover.content_margin_left = 10
	disc_hover.content_margin_right = 10
	disc_hover.content_margin_top = 2
	disc_hover.content_margin_bottom = 2
	disc_hover.set_corner_radius_all(0)
	main._ui_disconnect_btn.add_theme_stylebox_override("normal", disc_style)
	main._ui_disconnect_btn.add_theme_stylebox_override("hover", disc_hover)
	main._ui_disconnect_btn.add_theme_stylebox_override("pressed", disc_hover)
	main._ui_disconnect_btn.visible = false
	top_row.add_child(main._ui_disconnect_btn)

	main._ui_close_btn = Button.new()
	main._ui_close_btn.text = "\u2715"
	_set_button_tooltip(main._ui_close_btn, "Close the settings menu.")
	main._ui_close_btn.focus_mode = Control.FOCUS_NONE
	main._ui_close_btn.custom_minimum_size = Vector2(60, 36)
	main._ui_close_btn.add_theme_font_size_override("font_size", 22)
	main._ui_close_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.5))
	main._ui_close_btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	var close_style = main._btn_style.duplicate()
	close_style.content_margin_left = 10
	close_style.content_margin_right = 10
	close_style.content_margin_top = 2
	close_style.content_margin_bottom = 2
	close_style.set_corner_radius_all(0)
	close_style.set_corner_radius(CORNER_TOP_RIGHT, 32)
	var close_hover = main._btn_hover.duplicate()
	close_hover.content_margin_left = 10
	close_hover.content_margin_right = 10
	close_hover.content_margin_top = 2
	close_hover.content_margin_bottom = 2
	close_hover.bg_color = Color(0.86, 0.2, 0.2, 0.3)
	close_hover.set_corner_radius_all(0)
	close_hover.set_corner_radius(CORNER_TOP_RIGHT, 32)
	main._ui_close_btn.add_theme_stylebox_override("normal", close_style)
	main._ui_close_btn.add_theme_stylebox_override("hover", close_hover)
	main._ui_close_btn.add_theme_stylebox_override("pressed", close_hover)
	top_row.add_child(main._ui_close_btn)

	var top_margin = Control.new()
	top_margin.custom_minimum_size = Vector2(0, 44)
	top_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vbox.add_child(top_margin)

	var tab_bar = HBoxContainer.new()
	tab_bar.name = "TabBar"
	tab_bar.add_theme_constant_override("separation", 8)
	tab_bar.alignment = BoxContainer.ALIGNMENT_CENTER
	tab_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vbox.add_child(tab_bar)

	_build_tab_buttons(tab_bar)

	var tab_margin = Control.new()
	tab_margin.custom_minimum_size = Vector2(0, 12)
	tab_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vbox.add_child(tab_margin)

	# Uniform option grids are data-driven. AI 3D and Monitors remain custom
	# below because their rows are rearranged dynamically or contain non-option
	# controls.
	_tab_display = _build_menu_tab(vbox, MenuSchema.get_tab(&"display"))
	_tab_stream = _build_menu_tab(vbox, MenuSchema.get_tab(&"stream"))
	_tab_control = _build_menu_tab(vbox, MenuSchema.get_tab(&"control"))

	_tab_ai3d = VBoxContainer.new()
	_tab_ai3d.name = "TabAi3d"
	_tab_ai3d.add_theme_constant_override("separation", 0)
	_tab_ai3d.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tab_ai3d.visible = false
	vbox.add_child(_tab_ai3d)

	var ai3d_row1 = HBoxContainer.new()
	ai3d_row1.name = "Ai3dRow1"
	ai3d_row1.add_theme_constant_override("separation", 12)
	ai3d_row1.alignment = BoxContainer.ALIGNMENT_CENTER
	ai3d_row1.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	ai3d_row1.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ai3d_row1.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tab_ai3d.add_child(ai3d_row1)

	main._ui_3d_mode_btn = make_option_btn("3D Mode", "Auto")
	_set_button_tooltip(main._ui_3d_mode_btn, "Choose the AI 3D performance mode.")
	# Hidden on Android (updated for real by update_3d_btn_state(), which
	# also runs during this same init - set here too so there's no
	# one-frame flash before that first fires, matching 3D Debug's own
	# construction-time pattern below).
	var ai3d_options_locked = main.settings_controller.ai3d_options_locked()
	ai3d_row1.visible = not ai3d_options_locked
	main._ui_3d_mode_btn.visible = not ai3d_options_locked
	ai3d_row1.add_child(main._ui_3d_mode_btn)
	main._ui_3d_type_btn = make_option_btn("Type", "GPU")
	_set_button_tooltip(main._ui_3d_type_btn, "Choose whether depth inference runs on the CPU or GPU.")
	main._ui_3d_type_btn.visible = not ai3d_options_locked
	ai3d_row1.add_child(main._ui_3d_type_btn)
	main._ui_3d_btn = make_option_btn("Quality", main.settings_controller.ai_3d_models[0].label)
	_set_button_tooltip(main._ui_3d_btn, "Choose an automatic, production, or experimental AI depth quality.")
	main._ui_3d_btn.visible = not ai3d_options_locked
	ai3d_row1.add_child(main._ui_3d_btn)
	if OS.get_name() == "Android":
		main._ui_3d_gpu_api_btn = make_option_btn("Backend", "OpenCL")
		_set_button_tooltip(main._ui_3d_gpu_api_btn, "Choose OpenCL, OpenGL, or CPU (frees the GPU entirely). Auto selects the backend for you.")
		ai3d_row1.add_child(main._ui_3d_gpu_api_btn)
	main._ui_3d_priority_btn = make_option_btn("GPU Priority", main.settings_controller.ai_3d_gpu_priority_labels[main.settings.ai_3d_gpu_priority])
	_set_button_tooltip(main._ui_3d_priority_btn, "Choose whether streaming or depth inference receives GPU priority.")
	if not ai3d_options_locked:
		ai3d_row1.add_child(main._ui_3d_priority_btn)
	var ai3d_gap1 = Control.new()
	ai3d_gap1.name = "Ai3dGap1"
	ai3d_gap1.custom_minimum_size = Vector2(0, 20)
	ai3d_gap1.visible = not ai3d_options_locked
	ai3d_gap1.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tab_ai3d.add_child(ai3d_gap1)

	var ai3d_row2 = HBoxContainer.new()
	ai3d_row2.name = "Ai3dRow2"
	ai3d_row2.add_theme_constant_override("separation", 12)
	ai3d_row2.alignment = BoxContainer.ALIGNMENT_CENTER
	ai3d_row2.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	ai3d_row2.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	ai3d_row2.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tab_ai3d.add_child(ai3d_row2)

	# The same On/Off as the Display tab's AI 3D button, where people looking
	# for it in this tab didn't find it.
	main._ui_3d_enable_btn = make_option_btn("AI 3D", "Off")
	_set_button_tooltip(main._ui_3d_enable_btn, "Convert normal video into stereoscopic 3D using local depth inference.")
	ai3d_row2.add_child(main._ui_3d_enable_btn)
	main._ui_3d_hz_cap_btn = make_option_btn("Hz Cap", "20hz")
	_set_button_tooltip(main._ui_3d_hz_cap_btn, "Limit how often the depth model runs each second.")
	ai3d_row2.add_child(main._ui_3d_hz_cap_btn)
	main._ui_3d_separation_btn = make_option_btn("Separation", "75% (Default)")
	_set_button_tooltip(main._ui_3d_separation_btn, "Adjust the perceived strength of the stereoscopic depth.")
	ai3d_row2.add_child(main._ui_3d_separation_btn)
	main._ui_3d_convergence_btn = make_option_btn("Convergence", "50% (Default)")
	_set_button_tooltip(main._ui_3d_convergence_btn, "Adjust the depth plane where the left and right views meet.")
	ai3d_row2.add_child(main._ui_3d_convergence_btn)
	if OS.get_name() == "Android":
		main._ui_3d_depth_view_btn = make_option_btn("Depth View", "Off")
		_set_button_tooltip(main._ui_3d_depth_view_btn,
			"Show the final depth map used by AI 3D.")
		ai3d_row2.add_child(main._ui_3d_depth_view_btn)
	if OS.get_name() == "Android" and SHOW_AI3D_DEPTH_DEBUG:
		main._ui_3d_debug_btn = make_option_btn("3D Debug", "Off")
		_set_button_tooltip(main._ui_3d_debug_btn,
			"Inspect the processed depth map, raw model output, or model input.")
		ai3d_row2.add_child(main._ui_3d_debug_btn)
	if OS.get_name() == "Android" and SHOW_AI3D_PROCESS_DEBUG:
		main._ui_3d_process_debug_btn = make_option_btn("3D Process", "Full")
		_set_button_tooltip(main._ui_3d_process_debug_btn,
			"Progressively enable the AI 3D warp stages for troubleshooting.")
		ai3d_row2.add_child(main._ui_3d_process_debug_btn)
	if ai3d_options_locked:
		# Android: Model, Backend, GPU Priority, Hz Cap / four controls below.
		ai3d_row2.remove_child(main._ui_3d_hz_cap_btn)
		ai3d_row1.add_child(main._ui_3d_priority_btn)
		ai3d_row1.add_child(main._ui_3d_hz_cap_btn)

	_tab_picture = _build_menu_tab(
		vbox,
		MenuSchema.get_tab(&"picture"),
		{&"_ui_sharpen_btn": main.settings_controller.get_sharpen_label(main.settings.sharpen_mode)}
	)

	_tab_monitors = VBoxContainer.new()
	_tab_monitors.name = "TabMonitors"
	_tab_monitors.add_theme_constant_override("separation", 0)
	_tab_monitors.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tab_monitors.visible = false
	vbox.add_child(_tab_monitors)
	# Screens extends the existing monitor UI; keep its layout controls visible.
	# Host-specific capability checks still apply to PC monitor creation.
	var legacy_monitors := VBoxContainer.new()
	legacy_monitors.name = "LegacyMonitorControls"
	legacy_monitors.add_theme_constant_override("separation", 0)
	legacy_monitors.visible = true
	legacy_monitors.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_tab_monitors.add_child(legacy_monitors)

	var mon_row1 = HBoxContainer.new()
	mon_row1.name = "MonRow1"
	mon_row1.add_theme_constant_override("separation", 12)
	mon_row1.alignment = BoxContainer.ALIGNMENT_CENTER
	mon_row1.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	mon_row1.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	mon_row1.mouse_filter = Control.MOUSE_FILTER_IGNORE
	legacy_monitors.add_child(mon_row1)

	var mon_gap1 = Control.new()
	mon_gap1.custom_minimum_size = Vector2(0, 20)
	mon_gap1.mouse_filter = Control.MOUSE_FILTER_IGNORE
	legacy_monitors.add_child(mon_gap1)

	var mon_actions_row1 = HBoxContainer.new()
	mon_actions_row1.name = "MonActionsRow1"
	mon_actions_row1.add_theme_constant_override("separation", 12)
	mon_actions_row1.alignment = BoxContainer.ALIGNMENT_CENTER
	mon_actions_row1.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	mon_actions_row1.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	mon_actions_row1.mouse_filter = Control.MOUSE_FILTER_IGNORE
	legacy_monitors.add_child(mon_actions_row1)

	# Screen counts are set from the bars above each screen. Top row: how
	# screens are arranged. Bottom row: Lock Screen.
	main._ui_grid_mode_btn = make_option_btn("Grid Mode", "On")
	_set_button_tooltip(main._ui_grid_mode_btn, "Arrange screens using the monitor grid.")
	mon_row1.add_child(main._ui_grid_mode_btn)
	_layout_btn = make_option_btn("Grid Shape", "Cylinder")
	_layout_btn.name = "ScreenGridShape"
	_layout_btn.pressed.connect(func(): open_placement_grid_popup(false))
	_set_button_tooltip(_layout_btn, "Original keeps the classic layout. Cylinder and Sphere lay screens edge to edge on one surface around you.")
	mon_row1.add_child(_layout_btn)
	_grid_curve_btn = make_option_btn("Grid Curve", "0%")
	_grid_curve_btn.name = "ScreenGridCurve"
	_grid_curve_btn.pressed.connect(open_grid_curve_slider)
	_set_button_tooltip(_grid_curve_btn, "How tightly the cylinder or sphere wraps around you. 0% curves gently, like a Slightly Curved screen; higher bends the screens in more.")
	mon_row1.add_child(_grid_curve_btn)
	_lock_btn = make_option_btn("Lock Screen", "Off")
	_lock_btn.name = "ScreenLock"
	_set_button_tooltip(_lock_btn, "Hide the grab bars on secondary screens so they can't be moved by accident. The primary still moves the whole layout.")
	_lock_btn.pressed.connect(func(): main.settings_controller.toggle_screen_lock())
	mon_actions_row1.add_child(_lock_btn)
	main._ui_bezel_btn = make_option_btn("Bezel", "On" if main.settings.bezel_enabled else "Off")
	_set_button_tooltip(main._ui_bezel_btn, "Show or hide the frame around the screen.")
	main._ui_bezel_btn.pressed.connect(main.screen_manager.toggle_bezel)
	mon_actions_row1.add_child(main._ui_bezel_btn)
	main._ui_apply_preset_btn = make_action_btn("Apply")
	_set_button_tooltip(main._ui_apply_preset_btn, "Apply the selected monitor layout.")
	mon_actions_row1.add_child(main._ui_apply_preset_btn)
	main._ui_save_preset_btn = make_action_btn("Save")
	_set_button_tooltip(main._ui_save_preset_btn, "Save the current layout as a preset.")
	mon_actions_row1.add_child(main._ui_save_preset_btn)
	main._ui_remove_preset_btn = make_action_btn("Remove")
	_set_button_tooltip(main._ui_remove_preset_btn, "Delete the selected custom preset.")
	mon_actions_row1.add_child(main._ui_remove_preset_btn)
	for button in [main._ui_apply_preset_btn, main._ui_save_preset_btn, main._ui_remove_preset_btn]:
		# Hidden: the bars above each screen apply counts directly. Kept for
		# the planned named presets.
		button.hide()
		button.custom_minimum_size = Vector2(250, 132)
		button.add_theme_font_size_override("font_size", 26)
		button.add_theme_stylebox_override("normal", main._btn_style)
		button.add_theme_stylebox_override("hover", main._btn_hover)
	_layout_popup = PanelContainer.new()
	_layout_popup.name = "ScreenLayoutPopup"
	_layout_popup.position = Vector2(24, 340)
	_layout_popup.custom_minimum_size = Vector2(1000, 88)
	_layout_popup.add_theme_stylebox_override("panel", panel_bg)
	_layout_popup.hide()
	overlay.add_child(_layout_popup)
	_preset_row = HBoxContainer.new()
	_preset_row.name = "PresetRow"
	_preset_row.add_theme_constant_override("separation", 10)
	_preset_row.alignment = BoxContainer.ALIGNMENT_CENTER
	_preset_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_layout_popup.add_child(_preset_row)

	_tab_settings = _build_menu_tab(vbox, MenuSchema.get_tab(&"settings"))
	_build_pcvr_advanced(_settings_scroll.get_child(0))
	_build_xr_workspace_probe(_settings_scroll.get_child(0))
	_build_language_grid(_settings_scroll.get_child(0))
	var settings_end_space := Control.new()
	settings_end_space.name = "SettingsEndSpace"
	settings_end_space.custom_minimum_size = Vector2(0, 24)
	settings_end_space.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_settings_scroll.get_child(0).add_child(settings_end_space)
	# Advanced Settings is an overlay page rather than part of the normal menu
	# stack. Give it an explicit viewport below the fixed toolbar: when it lived
	# in the VBox, the unclipped GLES scroll workaround could let its scrollbar
	# occupy the toolbar's full-height region after the other chrome was hidden.
	vbox.remove_child(_tab_settings)
	overlay.add_child(_tab_settings)
	_tab_settings.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_tab_settings.offset_top = 60.0
	_tab_settings.offset_bottom = -SETTINGS_BOTTOM_MARGIN_PX
	_pcvr_tabs = HBoxContainer.new()
	_pcvr_tabs.name = "PCVRTabs"
	_pcvr_tabs.position = Vector2(24, 80)
	_pcvr_tabs.size = Vector2(main._ui_viewport_size.x - 48, 68)
	_pcvr_tabs.alignment = BoxContainer.ALIGNMENT_CENTER
	_pcvr_tabs.add_theme_constant_override("separation", 8)
	_pcvr_tabs.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pcvr_tabs.hide()
	overlay.add_child(_pcvr_tabs)
	for title in ["Stream", "VR Apps"]:
		var button := make_action_btn(title)
		button.custom_minimum_size = Vector2(160, 44)
		button.add_theme_font_size_override("font_size", 22)
		_set_button_tooltip(button, "Configure XR stream quality." if title == "Stream" else "Browse installed Steam VR apps.")
		_pcvr_tabs.add_child(button)
		if title == "Stream":
			_pcvr_stream_tab = button
			button.pressed.connect(close_vr_apps)
		else:
			_pcvr_apps_tab = button
			button.pressed.connect(open_vr_apps)
	_pcvr_page = VBoxContainer.new()
	_pcvr_page.name = "PCVRSettings"
	_pcvr_page.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_pcvr_page.offset_top = 148
	_pcvr_page.offset_left = 24
	_pcvr_page.offset_right = -24
	_pcvr_page.offset_bottom = -16
	_pcvr_page.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pcvr_page.add_theme_constant_override("separation", 4)
	_pcvr_page.visible = false
	overlay.add_child(_pcvr_page)
	_pcvr_info = Label.new()
	_pcvr_info.add_theme_font_size_override("font_size", 18)
	_pcvr_info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_pcvr_info.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pcvr_info.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_vr_library = preload("res://src/pcvr_app_library.gd").new()
	_vr_library.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_vr_library.offset_top = 148
	_vr_library.offset_left = 24; _vr_library.offset_right = -24; _vr_library.offset_bottom = -24
	_vr_library.visible = false
	_vr_library.setup(self)
	overlay.add_child(_vr_library)
	_pcvr_video = PCVRVideoSettings.new(main.get("device_is_quest3") == true)
	_pcvr_video.load_from()
	var video_row := HBoxContainer.new()
	video_row.add_theme_constant_override("separation", 12)
	video_row.alignment = BoxContainer.ALIGNMENT_CENTER
	_pcvr_page.add_child(video_row)
	_pcvr_resolution_btn = make_option_btn("Resolution", "Host profile")
	_pcvr_resolution_btn.pressed.connect(_open_pcvr_choices.bind(&"resolution"))
	_set_button_tooltip(_pcvr_resolution_btn, "100% uses the native panel resolution on Quest 2/3/3S; other headsets use OpenXR's recommendation. 75–135% in 5% steps; Advanced Settings offers 50–150% in 10% steps. Rounded up to 16 pixels for encoding. Applies next XR session; actual dimensions appear in status.")
	video_row.add_child(_pcvr_resolution_btn)
	_pcvr_bitrate_btn = make_option_btn("Bitrate", "Auto")
	_pcvr_bitrate_btn.pressed.connect(_open_pcvr_choices.bind(&"bitrate"))
	_set_button_tooltip(_pcvr_bitrate_btn, "PCVR video target bitrate. Updates live during XR; status confirms when applied. Auto uses the current session resolution's default.")
	video_row.add_child(_pcvr_bitrate_btn)
	_pcvr_codec_btn = make_option_btn("Codec", "HEVC")
	_pcvr_codec_btn.pressed.connect(_open_pcvr_choices.bind(&"codec"))
	_set_button_tooltip(_pcvr_codec_btn, "XR codec; independent of desktop. Applies next session.")
	video_row.add_child(_pcvr_codec_btn)
	var post_row := HBoxContainer.new()
	post_row.add_theme_constant_override("separation", 12)
	post_row.alignment = BoxContainer.ALIGNMENT_CENTER
	_pcvr_page.add_child(post_row)
	_pcvr_sharpen_btn = make_option_btn("Sharpen", "Off")
	_set_button_tooltip(_pcvr_sharpen_btn, "Live OpenXR compositor sharpening, as used by WiVRn. Not an AI upscaler; may add halos. Requires runtime support.")
	_pcvr_sharpen_btn.pressed.connect(_open_pcvr_choices.bind(&"sharpen"))
	post_row.add_child(_pcvr_sharpen_btn)
	_pcvr_sampling_btn = make_option_btn("Supersampling", "Off")
	_set_button_tooltip(_pcvr_sampling_btn, "Live compositor anti-aliasing, as used by WiVRn and ALVR. Reduces edge shimmer when downsampling high-resolution video. Does not increase game resolution or recover missing detail; the runtime may ignore this hint.")
	_pcvr_sampling_btn.pressed.connect(_open_pcvr_choices.bind(&"sampling"))
	post_row.add_child(_pcvr_sampling_btn)
	_pcvr_foveation_btn = make_option_btn("Foveated Encode", "Off")
	_set_button_tooltip(_pcvr_foveation_btn, "Fixed-centre NVENC encoding: preserves centre quality and compresses the edges more. Not eye-tracked. Keeps the same render/decoder resolution; does not reduce game rendering cost. Applies live during XR streaming. Default Off.")
	_pcvr_foveation_btn.pressed.connect(toggle_pcvr_foveation)
	post_row.add_child(_pcvr_foveation_btn)
	_pcvr_exit_btn = make_action_btn("Exit PCVR")
	_set_button_tooltip(_pcvr_exit_btn, "Stop the XR session and restore your desktop or welcome screen.")
	_pcvr_exit_btn.pressed.connect(func(): main.pcvr_handover.request_stop("PCVR menu exit"))
	_pcvr_exit_btn.custom_minimum_size = Vector2(250, 132)
	_pcvr_exit_btn.add_theme_font_size_override("font_size", 26)
	_pcvr_exit_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	video_row.add_child(_pcvr_exit_btn)
	_pcvr_page.add_child(_pcvr_info)
	var pcvr_space := Control.new()
	pcvr_space.size_flags_vertical = Control.SIZE_EXPAND_FILL
	pcvr_space.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pcvr_page.add_child(pcvr_space)
	_pcvr_status = Label.new()
	_pcvr_status.name = "PCVRStatusBar"
	_pcvr_status.add_theme_font_size_override("font_size", 18)
	_pcvr_status.add_theme_color_override("font_color", Color(1,1,1,0.6))
	_pcvr_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_pcvr_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_pcvr_status.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pcvr_page.add_child(_pcvr_status)
	# Keep the real toolbar last among the panel's children so its drawing and
	# hit testing stay above the scroll page.
	overlay.move_child(_pcvr_tabs, overlay.get_child_count() - 1)
	overlay.move_child(top_row, overlay.get_child_count() - 1)

	main._ui_status_label = Label.new()
	main._ui_status_label.name = "StatusLabel"
	main._ui_status_label.text = "Ready"
	main._ui_status_label.add_theme_font_size_override("font_size", 22)
	main._ui_status_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.35))
	main._ui_status_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	main._ui_status_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	main._ui_status_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	main._ui_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	main._ui_status_label.clip_text = false
	# clip_contents was true here - a leaf Label has no children to clip, so
	# this only risked the compatibility renderer computing a bad/zero clip
	# rect for its own text draw call (2026-08-24: this label was invisible
	# under GLES despite fully correct layout/visibility/alpha - every other
	# Label in the menu, e.g. the host-address label, works fine and none of
	# them set clip_contents). Removed as the prime suspect.
	main._ui_status_label.custom_minimum_size = Vector2(0, 56)
	main._ui_status_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vbox.add_child(main._ui_status_label)

	var grab_gap = Control.new()
	grab_gap.custom_minimum_size = Vector2(0, 16)
	grab_gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vbox.add_child(grab_gap)

	var grab_bar_center = HBoxContainer.new()
	grab_bar_center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	grab_bar_center.add_theme_constant_override("separation", 0)
	vbox.add_child(grab_bar_center)

	var grab_left_spacer = Control.new()
	grab_left_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grab_left_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	grab_bar_center.add_child(grab_left_spacer)

	var grab_bar = PanelContainer.new()
	grab_bar.name = "CompGrabBar"
	grab_bar.custom_minimum_size = Vector2(0, 24)
	grab_bar.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grab_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var grab_style = StyleBoxFlat.new()
	grab_style.bg_color = Color(1, 1, 1, 0.08)
	grab_style.set_corner_radius_all(14)
	grab_bar.add_theme_stylebox_override("panel", grab_style)
	grab_bar_center.add_child(grab_bar)

	var grab_right_spacer = Control.new()
	grab_right_spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grab_right_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	grab_bar_center.add_child(grab_right_spacer)

	_settings_hidden_chrome = [top_margin, tab_bar, tab_margin, main._ui_status_label, grab_gap, grab_bar_center]

	var bottom_margin = Control.new()
	_bottom_margin = bottom_margin
	bottom_margin.custom_minimum_size = Vector2(0, MENU_BOTTOM_MARGIN_PX)
	bottom_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vbox.add_child(bottom_margin)

	main._ui_exit_btn.button_down.connect(func(): main.exit_app())
	main._ui_disconnect_btn.button_down.connect(func(): main.disconnect_stream())
	main._ui_close_btn.button_down.connect(func(): main._toggle_ui())
	main._ui_center_btn.button_down.connect(func(): main._reset_positions())
	_settings_gear_btn.button_down.connect(toggle_settings_page)
	main._ui_disconnect_btn.visible = main.is_streaming
	update_stats_btn_state()
	update_language_btn()
	main._ui_3d_mode_btn.pressed.connect(open_setting_choices.bind(&"mode"))
	main._ui_3d_type_btn.pressed.connect(open_setting_choices.bind(&"type"))
	main._ui_3d_btn.pressed.connect(open_setting_choices.bind(&"model"))
	if main._ui_3d_gpu_api_btn:
		main._ui_3d_gpu_api_btn.pressed.connect(open_setting_choices.bind(&"backend"))
	main._ui_3d_enable_btn.button_down.connect(func(): on_ai_3d_speed_toggled())
	main._ui_3d_hz_cap_btn.pressed.connect(open_setting_choices.bind(&"hz_cap"))
	main._ui_3d_separation_btn.pressed.connect(open_setting_choices.bind(&"separation"))
	main._ui_3d_convergence_btn.pressed.connect(open_setting_choices.bind(&"convergence"))
	if main._ui_3d_depth_view_btn:
		main._ui_3d_depth_view_btn.button_down.connect(func(): on_ai_3d_depth_view_toggled())
	if main._ui_3d_debug_btn and OS.get_name() == "Android":
		main._ui_3d_debug_btn.pressed.connect(open_setting_choices.bind(&"depth_debug"))
	if main._ui_3d_process_debug_btn:
		main._ui_3d_process_debug_btn.pressed.connect(open_setting_choices.bind(&"process_debug"))
	main._ui_3d_priority_btn.pressed.connect(open_setting_choices.bind(&"priority"))
	main._ui_apply_preset_btn.button_down.connect(func(): _on_apply_preset_pressed())
	main._ui_save_preset_btn.button_down.connect(func(): _on_save_preset_pressed())
	main._ui_remove_preset_btn.button_down.connect(func(): _on_remove_preset_pressed())
	main._ui_grid_mode_btn.button_down.connect(func(): main.settings_controller.toggle_grid_mode())
	switch_tab(0)
	update_ctrl_mode_btn()
	update_ctrl_type_btn()
	update_host_cursor_btn_state()

	var ui_buttons = []
	_collect_buttons(root, ui_buttons)
	main.xr_interaction.populate_ui_buttons(ui_buttons)

func _build_pcvr_advanced(content: VBoxContainer) -> void:
	var section := VBoxContainer.new()
	section.name = "PCVRAdvancedSettings"
	section.mouse_filter = Control.MOUSE_FILTER_IGNORE
	content.add_child(section)
	section.add_child(_make_section_title("PCVR"))
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	section.add_child(row)
	_pcvr_resolution_range_btn = make_option_btn("Extended Resolution", "Off")
	_set_button_tooltip(_pcvr_resolution_range_btn, "Off: 75–135% in 5% steps. On: 50–150% in 10% steps. Changes the resolution choices only; keeps your current resolution until you select another value.")
	row.add_child(_pcvr_resolution_range_btn)
	_make_scroll_friendly(_pcvr_resolution_range_btn)
	_pcvr_resolution_range_btn.pressed.connect(_on_scroll_friendly_pressed.bind(toggle_pcvr_resolution_range))

func _build_xr_workspace_probe(content: VBoxContainer) -> void:
	# Explicitly provisioned DEV builds only; no new XR composition layers.
	var control_script = preload("res://src/meteor_xr_control.gd")
	if not main.pcvr_test.entry_visible() or not FileAccess.file_exists(control_script.config_path()): return
	var control = main.welcome_screen.get_xr_control()
	var section := VBoxContainer.new()
	section.name = "DevXRHandover"
	section.mouse_filter = Control.MOUSE_FILTER_IGNORE
	content.add_child(section)
	content.move_child(section, 0)
	section.add_child(_make_section_title("DEV: Meteor XR handover"))
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	section.add_child(row)
	var start := make_action_btn("Connect XR")
	var cancel := make_action_btn("Cancel XR")
	_set_button_tooltip(start, "Prepare the fixed XR demo, then accept to hand over this desktop. Hold B/Y for one second to return.")
	_set_button_tooltip(cancel, "Cancel XR preparation without disconnecting the desktop stream.")
	for button in [start, cancel]:
		row.add_child(button)
		_make_scroll_friendly(button)
	start.pressed.connect(_on_scroll_friendly_pressed.bind(main.welcome_screen.request_xr_control))
	cancel.pressed.connect(_on_scroll_friendly_pressed.bind(main.welcome_screen.cancel_xr_control))
	var status := Label.new()
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	status.mouse_filter = Control.MOUSE_FILTER_IGNORE
	section.add_child(status)
	var update := func():
		if not is_instance_valid(start): return
		start.text = "Accept XR" if control.state == "offered" else "Connect XR"
		start.disabled = control.state not in ["idle", "failed", "offered"] or not control_script.supported()
		cancel.disabled = control.state == "idle"
		status.text = control.message if not control.message.is_empty() else "Fixed demo; desktop returns on exit"
	control.changed.connect(update)
	update.call()

func _build_tab_buttons(parent: HBoxContainer) -> void:
	for definition in MenuSchema.get_tab_buttons():
		var button := Button.new()
		button.text = definition["label"]
		_set_button_tooltip(button, definition["tooltip"])
		button.focus_mode = Control.FOCUS_NONE
		button.custom_minimum_size = Vector2(160, 44)
		button.add_theme_font_size_override("font_size", 22)
		button.add_theme_color_override(
			"font_color",
			Color(1, 1, 1, 1.0) if definition["index"] == 0 else Color(1, 1, 1, 0.5)
		)
		button.visible = definition["visible"]
		button.disabled = definition["disabled"]
		button.modulate.a = definition["alpha"]
		set(definition["field"], button)
		parent.add_child(button)
		button.button_down.connect(switch_tab.bind(definition["index"]))

func _build_menu_tab(
	parent: VBoxContainer,
	schema: Dictionary,
	value_overrides: Dictionary = {}
) -> VBoxContainer:
	var tab := VBoxContainer.new()
	tab.name = schema["node_name"]
	tab.add_theme_constant_override("separation", 0)
	tab.mouse_filter = Control.MOUSE_FILTER_IGNORE
	tab.visible = schema["id"] == &"display"
	parent.add_child(tab)

	var scrollable: bool = schema.get("scrollable", false)
	var content: VBoxContainer = _build_scroll_page(tab) if scrollable else tab
	if scrollable:
		content.add_child(_make_app_title())
	var rows: Array = schema["rows"]
	for row_index in rows.size():
		var row_schema: Dictionary = rows[row_index]
		if row_index > 0:
			var gap := Control.new()
			gap.custom_minimum_size = Vector2(0, 20)
			gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
			content.add_child(gap)
		if row_schema.has("title"):
			content.add_child(_make_section_title(row_schema["title"]))
		var row := HBoxContainer.new()
		row.name = row_schema["node_name"]
		row.add_theme_constant_override("separation", 12)
		row.alignment = BoxContainer.ALIGNMENT_CENTER
		row.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		row.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		row.mouse_filter = Control.MOUSE_FILTER_IGNORE
		content.add_child(row)
		for option in row_schema["options"]:
			var field: StringName = option["field"]
			var value: String = value_overrides.get(field, option["value"])
			if field == &"_ui_button_guide_btn": value = "On" if main.settings.button_guide_enabled else "Off"
			if field == &"_ui_controller_models_btn": value = "On" if main.settings.controller_models_enabled else "Off"
			if field == &"_ui_grip_scroll_btn": value = "On" if main.settings.grip_scroll_enabled else "Off"
			if field == &"_ui_extended_bitrate_btn": value = "On" if main.settings.extended_bitrate_limits else "Off"
			var button := make_option_btn(option["label"], value)
			_set_button_tooltip(button, option["tooltip"])
			button.visible = option["visible"]
			button.disabled = option["disabled"]
			if field == &"_ui_grid_spacing_btn": value = "%d cm" % roundi(main.settings.placement_grid_spacing * 100)
			if field not in [&"_ui_ambient_gain_btn", &"_ui_grid_spacing_btn"]:
				main.set(field, button)
			row.add_child(button)
			if scrollable:
				_make_scroll_friendly(button)
			_connect_menu_action(button, option, scrollable)
	return tab

# Settings page body: fills the menu below the top row (switch_tab() hides
# the tab bar, status line and grab bar) and scrolls content of any height.
# Scrolling works by pressing and dragging anywhere on the page (as on the
# Quest home screen) or with the scrollbar.
func _build_scroll_page(tab: VBoxContainer) -> VBoxContainer:
	tab.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 24)
	margin.add_theme_constant_override("margin_right", 24)
	margin.add_theme_constant_override("margin_top", 12)
	margin.size_flags_vertical = Control.SIZE_EXPAND_FILL
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	tab.add_child(margin)

	_settings_scroll = ScrollContainer.new()
	_settings_scroll.name = "SettingsScroll"
	_settings_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_settings_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_settings_scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	# Godot's automatic wheel step is derived from the page size and feels like
	# section paging in this compact menu. A small fixed step behaves like a
	# webpage/document while pointer dragging remains pixel-continuous.
	_settings_scroll.scroll_vertical_custom_step = 24.0
	# Pointer dragging is implemented below so it also works with the XR ray's
	# synthesized mouse events. Prevent ScrollContainer's own touch drag from
	# simultaneously changing the same value and rebasing the next gesture.
	_settings_scroll.scroll_deadzone = 1000000
	_settings_scroll.follow_focus = false
	# Under GLES this container's clip rect comes out flipped vertically inside
	# the menu's SubViewport, cutting off the bottom of the page, so it doesn't
	# clip; _cull_settings_page() hides whatever is scrolled out of view.
	_settings_scroll.clip_contents = false
	var bar := _settings_scroll.get_v_scroll_bar()
	bar.value_changed.connect(func(_value): _cull_settings_page.call_deferred())
	bar.changed.connect(func(): _cull_settings_page.call_deferred())
	margin.add_child(_settings_scroll)
	_style_scroll_bar(_settings_scroll.get_v_scroll_bar())

	var content := VBoxContainer.new()
	content.name = "SettingsContent"
	content.add_theme_constant_override("separation", 0)
	content.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	# Stops presses on empty space here, so this page (not the
	# ScrollContainer's own touch handling) owns drag scrolling.
	content.mouse_filter = Control.MOUSE_FILTER_STOP
	content.gui_input.connect(_on_scroll_drag_input)
	_settings_scroll.add_child(content)
	return content

func _style_scroll_bar(bar: VScrollBar) -> void:
	bar.custom_minimum_size = Vector2(14, 0)
	var track := StyleBoxFlat.new()
	track.bg_color = Color(1, 1, 1, 0.04)
	track.set_corner_radius_all(7)
	bar.add_theme_stylebox_override("scroll", track)
	bar.add_theme_stylebox_override("scroll_focus", track)
	for state in [["grabber", 0.22], ["grabber_highlight", 0.4], ["grabber_pressed", 0.55]]:
		var grabber := StyleBoxFlat.new()
		grabber.bg_color = Color(1, 1, 1, state[1])
		grabber.set_corner_radius_all(7)
		bar.add_theme_stylebox_override(state[0], grabber)

# The app's name and version at the top of the settings page.
func _make_app_title() -> Label:
	var title := Label.new()
	title.name = "SettingsAppTitle"
	title.text = AppInfo.title()
	title.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	title.add_theme_font_size_override("font_size", 26)
	title.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.custom_minimum_size = Vector2(0, 44)
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return title

func _make_section_title(text: String) -> Label:
	var title := Label.new()
	title.text = text
	title.add_theme_font_size_override("font_size", 20)
	title.add_theme_color_override("font_color", Color(1, 1, 1, 0.45))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.custom_minimum_size = Vector2(0, 36)
	title.vertical_alignment = VERTICAL_ALIGNMENT_TOP
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return title

# A button on a scrolling page acts on release rather than press, so a press
# that turns into a drag can scroll the page without changing the setting.
func _make_scroll_friendly(button: Button, scroll: ScrollContainer = null) -> void:
	if scroll == null: scroll = _settings_scroll
	button.action_mode = BaseButton.ACTION_MODE_BUTTON_RELEASE
	button.gui_input.connect(_on_scroll_drag_input.bind(scroll))
	# The pointer hover pass draws hover by rectangle; this keeps buttons
	# scrolled out of view from lighting up or showing tooltips.
	button.set_meta(&"nightfall_clip", scroll)

# gui_input runs before the button's own handling, so on release the drag flag
# is still set when _on_scroll_friendly_pressed() checks it.
func _on_scroll_drag_input(event: InputEvent, scroll: ScrollContainer = null) -> void:
	if scroll == null: scroll = _settings_scroll
	if not scroll:
		return
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		if event.pressed:
			_scroll_drag_start_y = event.global_position.y
			_scroll_drag_last_y = event.global_position.y
			_scroll_drag_pending_travel = 0.0
			_scroll_dragged = false
	elif event is InputEventMouseMotion and (event.button_mask & MOUSE_BUTTON_MASK_LEFT):
		var step: float = event.global_position.y - _scroll_drag_last_y
		_scroll_drag_last_y = event.global_position.y
		if not _scroll_dragged:
			_scroll_drag_pending_travel = event.global_position.y - _scroll_drag_start_y
		if not _scroll_dragged and absf(_scroll_drag_pending_travel) >= SCROLL_DRAG_THRESHOLD_PX:
			_scroll_dragged = true
			clear_tooltip()
		if _scroll_dragged:
			# Apply the threshold-crossing motion once, then use relative steps.
			# Relative motion makes repeated swipes continue exactly where the
			# previous one stopped instead of jumping to an old absolute baseline.
			var movement := _scroll_drag_pending_travel if _scroll_drag_pending_travel != 0.0 else step
			_scroll_drag_pending_travel = 0.0
			var bar := scroll.get_v_scroll_bar()
			var maximum := maxi(int(ceil(bar.max_value - bar.page)), 0)
			scroll.scroll_vertical = clampi(
				scroll.scroll_vertical - int(movement), 0, maximum)
			scroll.accept_event()

func _on_scroll_friendly_pressed(callable: Callable) -> void:
	if _scroll_dragged:
		return
	callable.call()

func _connect_menu_action(button: Button, option: Dictionary, on_release: bool = false) -> void:
	var choice: StringName = option.get("choice", &"")
	if choice != &"":
		var open := open_setting_choices.bind(choice)
		button.pressed.connect(_on_scroll_friendly_pressed.bind(open) if on_release else open)
		return
	var popup_actions := {&"_ui_res_btn": &"resolution", &"_ui_codec_btn": &"codec"}
	if popup_actions.has(option["field"]):
		button.pressed.connect(open_setting_choices.bind(popup_actions[option["field"]]))
		return
	if option["field"] == &"_ui_fps_btn":
		button.pressed.connect(open_fps_popup)
		return
	if option["field"] == &"_ui_bitrate_btn":
		button.pressed.connect(open_bitrate_popup)
		return
	if option["field"] == &"_ui_grid_spacing_btn":
		_grid_spacing_btn = button
		button.name = "ScreenGridSpacing"
		button.pressed.connect(_on_scroll_friendly_pressed.bind(open_grid_spacing_popup) if on_release else open_grid_spacing_popup)
		return
	if option["field"] == &"_ui_ambient_gain_btn":
		_ambient_gain_btn = button
		button.pressed.connect(open_ambient_gain_popup)
		return
	var target := _menu_action_target(option["target"])
	var action: StringName = option["action"]
	if target == null or not target.has_method(action):
		push_error("Invalid menu action %s.%s" % [option["target"], action])
		return
	if on_release:
		button.pressed.connect(_on_scroll_friendly_pressed.bind(Callable(target, action)))
	else:
		button.button_down.connect(Callable(target, action))

func _menu_action_target(target: StringName) -> Object:
	match target:
		MenuSchema.TARGET_UI:
			return self
		MenuSchema.TARGET_SETTINGS:
			return main.settings_controller
		MenuSchema.TARGET_SCREEN:
			return main.screen_manager
		MenuSchema.TARGET_CONTROLLER:
			return main.controller_mapper
	return null

func close_settings_popup() -> void:
	if _settings_popup: _settings_popup.close()
	if background_menu: background_menu.close()

## The Background menu (Basic, Environments, Custom), from the Display tab
## and the grab bar.
func open_background_menu() -> void:
	if _settings_popup: _settings_popup.close()
	if background_menu: background_menu.open()

func is_background_menu_open() -> bool:
	return background_menu != null and background_menu.is_open()

func open_virtual_screen_popup(target: VRScreen = null) -> void:
	if target != null:
		if not main.screen_sources.can_add_monitor_tab(target, true): return
	elif not main.screen_sources.can_add_monitor_screen(true): return
	_virtual_tab_target = target
	_creating_virtual_tab = target != null
	if not main.ui_visible: main._toggle_ui()
	var supported: bool = main.layout.virtual_modes_supported
	var choices: Array = [{"id": Vector2i.ZERO, "label": "Match host monitor"}]
	for size in [Vector2i(1920,1080), Vector2i(2560,1440), Vector2i(3840,2160), Vector2i(2560,1080), Vector2i(1920,1440)]:
		choices.append({"id": size, "label": "%d × %d" % [size.x,size.y], "enabled": supported})
	choices.append({"id": "custom", "label": "Custom resolution", "enabled": supported})
	_settings_popup.open_choices("New virtual screen", choices, null, func(value):
		if value is String: _open_virtual_width.call_deferred()
		else: _create_virtual_screen(value))

func _open_virtual_width() -> void:
	_settings_popup.open_slider("Virtual screen width", 2560, 320, 8192, 2, " px", Callable(),
		func(value): _open_virtual_height.call_deferred(int(value)), Callable(), "", Callable())

func _open_virtual_height(width: int) -> void:
	_settings_popup.open_slider("Virtual screen height", 1440, 240, 8192, 2, " px", Callable(),
		func(value): _confirm_virtual_size.call_deferred(Vector2i(width,int(value))), Callable(), "", Callable())

func _confirm_virtual_size(size: Vector2i) -> void:
	var valid := ScreenSources.valid_virtual_size(size)
	_settings_popup.open_choices("New virtual screen: %d × %d" % [size.x,size.y],
		[{"id": size, "label": "Create screen" if valid else "Exceeds capture limit", "enabled": valid}], null, _create_virtual_screen)

func _create_virtual_screen(size: Vector2i) -> void:
	var created: bool
	if _creating_virtual_tab:
		created = is_instance_valid(_virtual_tab_target) and await main.screen_sources.add_monitor_tab(_virtual_tab_target, true, size)
	else:
		created = await main.screen_sources.add_monitor_screen(true, size)
	if not created:
		set_status("Virtual screen could not be created; check host support and screen limits")
	if _layout_popup: _layout_popup.hide()

func settings_popup_open() -> bool:
	return _settings_popup != null and _settings_popup.is_visible_in_tree()

func _open_value_slider(setting: StringName) -> void:
	clear_tooltip()
	var c = main.settings_controller
	var host = main.settings.host
	var primary = main.primary_screen
	# title, store, property, minimum, maximum, suffix, setter, default
	var specs := {
		&"pt_fade": ["PT Fade", main.settings, "passthrough_fade_pct", 0, 100, "%", c.set_passthrough_fade, 0],
		&"volume": ["Volume", main.settings, "audio_boost_db", 0, 24, " dB", c.set_audio_boost, 0],
		&"separation": ["Separation", host, "ai_3d_separation_pct", 50, 100, "%", c.set_ai_3d_separation, 75],
		&"convergence": ["Convergence", host, "ai_3d_convergence_pct", 30, 70, "%", c.set_ai_3d_convergence, 50],
		&"brightness": ["Brightness", main.settings, "brightness_pct", -20, 20, "%", c.set_brightness, 0],
		&"contrast": ["Contrast", main.settings, "contrast_pct", 50, 150, "%", c.set_contrast, 100],
		&"gamma": ["Gamma", main.settings, "gamma_pct", 50, 150, "%", c.set_gamma, 100],
	}
	var spec: Array = specs[setting]
	var apply := func(value):
		if main.settings.host == host and main.primary_screen == primary: spec[6].call(int(value))
	# These all apply as the slider moves; closing without Done puts the value back.
	var start := int(spec[1].get(spec[2]))
	_settings_popup.open_slider(spec[0], start, spec[3], spec[4], 1, spec[5],
		apply, apply, func(): apply.call(start), "Default", func(): apply.call(spec[7]), setting in [&"brightness", &"volume"])
	refresh_ui_buttons()

## Ordinary descriptors share one builder; controllers retain their side effects.
func _ordinary_choice(setting: StringName) -> Dictionary:
	var controller = main.settings_controller
	var spec: Array = []
	match setting:
		&"background": spec = ["Background", main.settings, "background_mode", range(main.background_labels.size()), main.background_labels, controller.set_background]
		&"cursor": spec = ["Cursor Type", main.settings, "cursor_mode", range(main.cursor_labels.size()), main.cursor_labels, controller.set_cursor_mode]
		&"steady": spec = ["Cursor Steady", main.settings, "pointer_steady", range(main.pointer_steady_labels.size()), main.pointer_steady_labels, controller.set_steady]
		&"double_click": spec = ["Double Click", main.settings, "double_click_mode", range(main.double_click_mode_labels.size()), main.double_click_mode_labels, controller.set_double_click_mode]
		&"ambient": spec = ["Ambient", main.settings, "ambient_mode", range(main.ambient_mode_labels.size()), main.ambient_mode_labels, controller.set_ambient_mode]
		&"ambient_colour": spec = ["Colour", main.settings, "ambient_color", range(main.ambient_color_labels.size()), main.ambient_color_labels, controller.set_ambient_color]
		&"brightness": spec = ["Brightness", main.settings, "brightness_pct", controller.PICTURE_BRIGHTNESS_VALUES, [], controller.set_brightness]
		&"contrast": spec = ["Contrast", main.settings, "contrast_pct", controller.PICTURE_CONTRAST_VALUES, [], controller.set_contrast]
		&"gamma": spec = ["Gamma", main.settings, "gamma_pct", controller.PICTURE_GAMMA_VALUES, [], controller.set_gamma]
		&"sharpen": spec = ["Sharpen", main.settings, "sharpen_mode", controller.get_sharpen_choices(), [], controller.set_sharpen_mode]
		&"volume": spec = ["Volume", main.settings, "audio_boost_db", SettingsPersistence.AUDIO_BOOST_VALUES, [], controller.set_audio_boost]
		&"surround": spec = ["Surround", main.settings, "surround_channels", SettingsPersistence.SURROUND_CHANNELS, SettingsPersistence.SURROUND_LABELS, controller.set_surround]
		&"audio_output": spec = ["Audio Output", main.settings, "android_audio_output", [0, 1], ["Native", "AudioTrack"], controller.set_audio_output]
		&"idle": spec = ["Idle Disconnect", main.settings, "idle_timeout_min", controller.idle_values, controller.idle_labels, controller.set_idle_timeout]
		&"pt_fade": spec = ["PT Fade", main.settings, "passthrough_fade_pct", PassthroughFade.FADE_VALUES, [], controller.set_passthrough_fade]
		&"curve": spec = ["Curve", main, "curvature", range(main.curvature_labels.size()), main.curvature_labels, main.screen_manager.set_curvature]
		&"device_mode": spec = ["Device Mode", main.controller_mapper, "ctrl_type", range(main.controller_mapper.type_labels.size()), main.controller_mapper.type_labels, main.controller_mapper.set_type]
		&"alternate": spec = ["Alternate Mode", main.controller_mapper, "btn_toggle", range(main.controller_mapper.btn_toggle_labels.size()), main.controller_mapper.btn_toggle_labels, main.controller_mapper.set_btn_toggle]
		&"primary": spec = ["Primary Hand", main.controller_mapper, "primary_hand", range(main.controller_mapper.primary_labels.size()), main.controller_mapper.primary_labels, main.controller_mapper.set_primary_hand]
		&"crop": spec = ["Crop", main.screen_image_options, "selected_crop_mode", range(ScreenImageOptions.CROP_LABELS.size()), ScreenImageOptions.CROP_LABELS, main.screen_image_options.set_crop]
		&"key": spec = ["Colour Key", main.settings, "screen_key_mode", range(ScreenImageOptions.KEY_LABELS.size()), ScreenImageOptions.KEY_LABELS, main.screen_image_options.set_key]
		&"crt": spec = ["CRT Filter", main.settings, "screen_crt_mode", range(ScreenImageOptions.CRT_LABELS.size()), ScreenImageOptions.CRT_LABELS, main.screen_image_options.set_crt]
		&"key_tolerance": spec = ["Key Tolerance", main.settings, "screen_key_tolerance", range(ScreenImageOptions.TOLERANCE_LABELS.size()), ScreenImageOptions.TOLERANCE_LABELS, main.screen_image_options.set_key_tolerance]
	if spec.is_empty(): return {}
	var values: Array = spec[3]
	var labels: Array = spec[4]
	var choices: Array = []
	for index in values.size():
		var value: int = values[index]
		var label: String = String(labels[index]) if not labels.is_empty() else "%d%%" % value
		match setting:
			&"brightness": label = "%+d%%" % value
			&"volume": label = "Normal" if value == 0 else "+%d dB" % value
			&"sharpen": label = controller.get_sharpen_label(value)
			&"pt_fade": label = PassthroughFade.label(value)
		choices.append({"id": value, "label": label})
	return {"title": spec[0], "current": spec[1].get(spec[2]), "choices": choices, "setter": spec[5]}

## Build choices from the same runtime capability lists used by cycling.
func open_setting_choices(setting: StringName) -> void:
	if setting in [&"pt_fade", &"volume", &"separation", &"convergence", &"brightness", &"contrast", &"gamma"]:
		_open_value_slider(setting)
		return
	clear_tooltip()
	if _layout_popup: _layout_popup.hide()
	var controller = main.settings_controller
	var host = main.settings.host
	var primary = main.primary_screen
	var title := ""
	var current: Variant
	var choices: Array = []
	var setter := Callable()
	match setting:
		&"depth_debug", &"process_debug":
			var depth_debug := setting == &"depth_debug"
			title = "3D Debug" if depth_debug else "3D Process"
			current = host.ai_3d_debug if depth_debug else host.ai_3d_process_debug
			var labels: Array = controller.ai_3d_debug_labels if depth_debug else controller.ai_3d_process_debug_labels
			for value in labels.size(): choices.append({"id": value, "label": labels[value]})
			setter = controller.set_ai_3d_debug if depth_debug else controller.set_ai_3d_process_debug
		&"sbs":
			title = "SBS"
			current = host.sbs_mode
			for value in controller.sbs_labels.size():
				choices.append({"id": value, "label": controller.sbs_labels[value]})
			setter = func(value):
				if int(value) != host.sbs_mode: controller.set_sbs_mode(int(value))
		&"tracking":
			title = "Tracking"
			current = main.effective_tracking_mode()
			for value in [0, 3, 1]:
				choices.append({"id": value, "label": main.tracking_labels[value]})
			setter = controller.set_tracking_mode
		&"cursor_position":
			title = "Cursor Position"
			current = host.ai_3d_cursor_position
			for value in [-1, 0, 1]:
				choices.append({"id": value, "label": controller.AI3D_CURSOR_POSITION_LABELS[value + 1]})
			setter = controller.set_ai_3d_cursor_position
		&"language":
			title = "Language"
			current = Localization.resolve_language(main.settings.language)
			for language in Localization.LANGUAGES:
				choices.append({"id": language.code, "label": language.name})
			setter = controller.set_language
		&"resolution":
			title = "Default Res"
			current = host.resolution_idx if host.default_resolution_selected or not host.is_polaris_host else main.resolutions.find(main.compute_requested_resolution(false))
			for index in main.resolutions.size():
				var dimensions: Vector2i = main.resolutions[index]
				choices.append({"id": index, "label": "%d × %d" % [dimensions.x, dimensions.y]})
			setter = controller.set_default_resolution
		&"codec":
			title = "Codec"
			current = controller.desktop_codec_choice()
			for value in VideoEncodingOptions.CHOICES:
				if controller.is_codec_available(VideoEncodingOptions.wire_index(value)):
					choices.append({"id": value, "label": VideoEncodingOptions.label(value)})
			setter = controller.set_desktop_codec_choice
		&"mode":
			title = "3D Mode"
			current = host.ai_3d_speed
			for value in range(1, controller.ai_3d_speed_labels.size()):
				choices.append({"id": value, "label": controller.ai_3d_speed_labels[value]})
			setter = controller.set_ai_3d_mode
		&"type":
			title = "Type"
			current = host.ai_3d_backend_pref
			choices = [{"id": controller.AI3D_BACKEND_GPU, "label": "GPU"}, {"id": controller.AI3D_BACKEND_CPU, "label": "CPU"}]
			setter = controller.set_ai_3d_type
		&"model":
			title = "Quality"
			current = controller.MODEL_METEOR if controller.meteor_depth_selected() else controller.selected_depth_model_index()
			for value in controller.get_ai_3d_model_choices():
				choices.append({"id": value, "label": "Meteor" if value == controller.MODEL_METEOR else controller.ai_3d_models[value].label})
			setter = controller.set_ai_3d_model
		&"backend":
			title = "Backend"
			current = 2 if controller.get_depth_backend_index() == controller.AI3D_BACKEND_CPU else controller.get_ai_3d_gpu_api_effective()
			choices = [{"id": 0, "label": "OpenCL"}, {"id": 1, "label": "OpenGL"}, {"id": 2, "label": "CPU"}]
			setter = controller.set_ai_3d_gpu_api
		&"hz_cap":
			title = "Hz Cap"
			current = host.ai_3d_hz_cap
			for value in controller.AI3D_HZ_CAP_VALUES:
				choices.append({"id": value, "label": "%d Hz" % value})
			setter = controller.set_ai_3d_hz_cap
		&"separation", &"convergence":
			var separation := setting == &"separation"
			title = "Separation" if separation else "Convergence"
			current = host.ai_3d_separation_pct if separation else host.ai_3d_convergence_pct
			var values: Array = controller.AI3D_SEPARATION_VALUES if separation else controller.AI3D_CONVERGENCE_VALUES
			for value in values:
				choices.append({"id": value, "label": "%d%%%s" % [value, " (Default)" if value == (75 if separation else 50) else ""]})
			setter = controller.set_ai_3d_separation if separation else controller.set_ai_3d_convergence
		&"priority":
			title = "GPU Priority"
			current = main.settings.ai_3d_gpu_priority
			for value in controller.ai_3d_gpu_priority_labels.size():
				choices.append({"id": value, "label": controller.ai_3d_gpu_priority_labels[value]})
			setter = controller.set_ai_3d_gpu_priority
	if choices.is_empty():
		var ordinary := _ordinary_choice(setting)
		if not ordinary.is_empty():
			title = ordinary.title
			current = ordinary.current
			choices = ordinary.choices
			setter = ordinary.setter
	if choices.is_empty() or not setter.is_valid(): return
	_settings_popup.open_choices(title, choices, current, func(value):
		# Ignore selections made against a different host/primary screen.
		if main.settings.host != host or main.primary_screen != primary: return
		if setting in [&"sbs", &"mode", &"type", &"model", &"backend", &"hz_cap", &"separation", &"convergence"]:
			main.auto_detect_enabled = false
		setter.call(value), "H.264 / H.264+: the combined monitor stream is limited to 4032 pixels in width or height. Use HEVC or AV1 (where supported) for more or higher-resolution monitors. Headset and host limits still apply." if setting == &"codec" else "")
	refresh_ui_buttons()

func open_fps_popup() -> void:
	clear_tooltip()
	if _layout_popup: _layout_popup.hide()
	var host = main.settings.host
	var choices: Array = []
	for rate in main.settings_controller.STREAM_FPS_RATES:
		if rate < main.settings_controller.HIGH_REFRESH_MIN or main.settings.high_refresh_rates:
			choices.append({"id": rate, "label": "%d Hz" % rate})
	_settings_popup.open_choices("FPS", choices, host.stream_fps, func(value):
		if main.settings.host == host: main.settings_controller.set_stream_fps(int(value)))
	refresh_ui_buttons()

func open_bitrate_popup() -> void:
	clear_tooltip()
	if _layout_popup: _layout_popup.hide()
	var host = main.settings.host
	var value: int = host.bitrate_mbps
	if value == 0:
		value = int(main.bitrates[host.bitrate_idx]) if host.bitrate_idx >= 0 else 40
	_settings_popup.open_slider("Bitrate", value, HostSettings.MIN_MANUAL_BITRATE_MBPS, VideoEncodingOptions.maximum_bitrate(main.settings_controller.desktop_codec_choice()), 1, " Mbps", Callable(),
		func(selected):
			if main.settings.host == host:
				main.settings_controller.set_bitrate_mbps(int(selected)),
		Callable(), "Auto", func():
			if main.settings.host == host:
				main.settings_controller.set_bitrate_mbps(0))

	refresh_ui_buttons()

func open_ambient_gain_popup() -> void:
	clear_tooltip()
	if _layout_popup: _layout_popup.hide()
	var original: float = main.settings.ambient_gain
	_settings_popup.open_slider("Ambient Intensity", original * 100.0, 0, 200, 5, "%",
		func(value):
			main.settings.ambient_gain = value / 100.0
			main.comp.apply_ambient_settings(),
		func(_value):
			main.state_manager.save_state()
			update_option_btn(_ambient_gain_btn, "%d%%" % roundi(main.settings.ambient_gain * 100.0)),
		func():
			main.settings.ambient_gain = original
			main.comp.apply_ambient_settings(),
		"100% (Default)", func():
			main.settings.ambient_gain = 1.0
			main.comp.apply_ambient_settings()
			main.state_manager.save_state()
			update_option_btn(_ambient_gain_btn, "100%"))

	refresh_ui_buttons()

func make_option_btn(label_text: String, value_text: String) -> Button:
	var btn = Button.new()
	btn.focus_mode = Control.FOCUS_NONE
	_init_option_text(btn, label_text, value_text)
	btn.add_theme_font_size_override("font_size", 26)
	btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
	btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	btn.add_theme_stylebox_override("normal", main._btn_style)
	btn.add_theme_stylebox_override("hover", main._btn_hover)
	var pressed_style = main._btn_hover.duplicate()
	pressed_style.bg_color = Color(1, 1, 1, 0.18)
	btn.add_theme_stylebox_override("pressed", pressed_style)
	btn.custom_minimum_size = Vector2(250, 132)
	btn.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return btn

# Shorter variant of make_option_btn() for the Monitors tab, which packs 3
# rows into the same vertical budget every other tab spends on 2 (132px each)
# - smaller font/margins so a "Label\nValue" pair still fits legibly at ~64px.
func make_compact_option_btn(label_text: String, value_text: String) -> Button:
	var btn = Button.new()
	btn.focus_mode = Control.FOCUS_NONE
	_init_option_text(btn, label_text, value_text)
	btn.add_theme_font_size_override("font_size", 18)
	btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
	btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	var style = main._btn_style.duplicate()
	style.set_content_margin_all(8)
	btn.add_theme_stylebox_override("normal", style)
	var hover = main._btn_hover.duplicate()
	hover.set_content_margin_all(8)
	btn.add_theme_stylebox_override("hover", hover)
	var pressed_style = hover.duplicate()
	pressed_style.bg_color = Color(1, 1, 1, 0.18)
	btn.add_theme_stylebox_override("pressed", pressed_style)
	btn.custom_minimum_size = Vector2(150, 64)
	btn.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return btn

# Single-line pure-action button (Apply/Save/Remove) - unlike make_option_btn's
# buttons, these have no persistent value to show, so "Label\nLabel" would
# just be redundant text.
func make_action_btn(text: String) -> Button:
	var btn = Button.new()
	btn.focus_mode = Control.FOCUS_NONE
	btn.text = text
	btn.add_theme_font_size_override("font_size", 20)
	btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
	btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 1))
	var style = main._btn_style.duplicate()
	style.set_content_margin_all(8)
	btn.add_theme_stylebox_override("normal", style)
	var hover = main._btn_hover.duplicate()
	hover.set_content_margin_all(8)
	btn.add_theme_stylebox_override("hover", hover)
	var pressed_style = hover.duplicate()
	pressed_style.bg_color = Color(1, 1, 1, 0.18)
	btn.add_theme_stylebox_override("pressed", pressed_style)
	btn.custom_minimum_size = Vector2(110, 64)
	btn.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return btn

func _collect_buttons(node: Control, result: Array):
	if node is Button:
		var btn: Button = node
		var norm = btn.get_meta("dual_hover_norm") if btn.has_meta("dual_hover_norm") else null
		if norm == null:
			norm = btn.get_theme_stylebox("normal")
			btn.set_meta("dual_hover_norm", norm)
		var hover = btn.get_theme_stylebox("hover")
		btn.set_meta("dual_hover_hover", hover)
		result.append({"btn": btn, "norm": norm, "hover": hover})
	for i in range(node.get_child_count()):
		var ch = node.get_child(i)
		if ch is Control:
			_collect_buttons(ch, result)

func refresh_ui_buttons():
	var root = main.get_node("%UIRoot")
	var btns = []
	_collect_buttons(root, btns)
	main.xr_interaction.populate_ui_buttons(btns)

# Option buttons show "Label\nValue". Both halves are kept in English as
# metadata and translated whenever the text is composed, so a language change
# only has to recompose (see retranslate()).
func _init_option_text(btn: Button, label_text: String, value_text: String) -> void:
	btn.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	btn.set_meta(OPTION_LABEL_META, label_text)
	btn.set_meta(OPTION_VALUE_META, value_text)
	_compose_option_text(btn)

# An option with no value (an action such as Save Log) shows its label alone.
func _compose_option_text(btn: Button) -> void:
	var label := Localization.t(btn.get_meta(OPTION_LABEL_META, ""))
	var value: String = btn.get_meta(OPTION_VALUE_META, "")
	btn.text = label if value.is_empty() else label + "\n" + Localization.t(value)

func update_option_btn(btn: Button, value: String):
	if btn == null or not btn.has_meta(OPTION_LABEL_META):
		return
	if btn.get_meta(OPTION_VALUE_META, null) == value: return
	btn.set_meta(OPTION_VALUE_META, value)
	_compose_option_text(btn)

func update_codec_btn():
	main.ui_controller.update_option_btn(main._ui_codec_btn, VideoEncodingOptions.label(main.settings_controller.desktop_codec_choice()) if main.settings.codec_preference in [0, 1, 2] else main.codec_labels[main.settings.codec_preference])

func update_ctrl_mode_btn():
	if main._ui_ctrl_mode_btn and main.controller_mapper:
		update_option_btn(main._ui_ctrl_mode_btn, main.controller_mapper.get_mode_label())

func update_ctrl_type_btn():
	if main._ui_ctrl_type_btn and main.controller_mapper:
		update_option_btn(main._ui_ctrl_type_btn, main.controller_mapper.type_labels[main.controller_mapper.ctrl_type])
		if main._ui_btn_toggle_btn:
			var is_kbm = (main.controller_mapper.ctrl_type == 2)
			main._ui_btn_toggle_btn.disabled = is_kbm
			main._ui_btn_toggle_btn.modulate = Color(1, 1, 1, 0.3) if is_kbm else Color(1, 1, 1, 1)

func update_host_cursor_btn_state():
	if not main._ui_host_cursor_btn:
		return
	var supported = main._host_cursor_toggle_supported
	main._ui_host_cursor_btn.disabled = not supported
	main._ui_host_cursor_btn.modulate = Color(1, 1, 1, 0.3) if not supported else Color(1, 1, 1, 1)
	update_option_btn(main._ui_host_cursor_btn, "On" if main.host_cursor_visible else "Off")

func update_btn_toggle_btn():
	if main._ui_btn_toggle_btn and main.controller_mapper:
		update_option_btn(main._ui_btn_toggle_btn, main.controller_mapper.btn_toggle_labels[main.controller_mapper.btn_toggle])

func update_primary_btn():
	if main._ui_primary_btn and main.controller_mapper:
		var mapper = main.controller_mapper
		var automatic: bool = not main._is_using_hands and mapper.hand_policy.single_hand >= 0
		update_option_btn(main._ui_primary_btn, mapper.primary_labels[mapper.effective_primary_hand()] + (" (Auto)" if automatic else ""))

func make_indicator_btn(label_text: String, value_text: String) -> Button:
	var btn = Button.new()
	btn.focus_mode = Control.FOCUS_NONE
	btn.text = label_text + ": " + value_text
	btn.add_theme_font_size_override("font_size", 20)
	btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.4))
	btn.add_theme_color_override("font_hover_color", Color(1, 1, 1, 0.7))
	var ind_style = StyleBoxFlat.new()
	ind_style.bg_color = Color(1, 1, 1, 0.0)
	ind_style.set_corner_radius_all(12)
	ind_style.set_content_margin_all(8)
	btn.add_theme_stylebox_override("normal", ind_style)
	var ind_hover = StyleBoxFlat.new()
	ind_hover.bg_color = Color(1, 1, 1, 0.06)
	ind_hover.set_corner_radius_all(12)
	ind_hover.set_content_margin_all(8)
	btn.add_theme_stylebox_override("hover", ind_hover)
	btn.add_theme_stylebox_override("pressed", ind_hover)
	btn.custom_minimum_size = Vector2(140, 36)
	btn.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return btn

func update_indicator_btn(btn: Button, label: String, value: String):
	btn.text = label + ": " + value

const STATUS_TEXT_MAX_LEN = 160

func refresh_app_fps() -> void:
	refresh_pcvr_menu()
	if main._ui_status_label and not is_temporary_status_active():
		main._ui_status_label.text = PerformanceTelemetry.status_with_app_fps(
			main._ui_status_label.text, main.telemetry.app_fps)
		if main.stream_manager:
			main._ui_status_label.text += main.stream_manager._depth_status_text()

func set_status(text: String):
	if main._ui_status_label:
		if text.length() > STATUS_TEXT_MAX_LEN:
			text = text.substr(0, STATUS_TEXT_MAX_LEN - 1) + "…"
		main._ui_status_label.text = text

func show_temporary_status(text: String, duration: float = 1.0) -> void:
	if not main._ui_status_label:
		return
	if not _temporary_status_active: # Repeated presses must not "restore" the message itself.
		_status_before_temporary = str(main._ui_status_label.text)
	_temporary_status_generation += 1
	var generation := _temporary_status_generation
	_temporary_status_active = true
	set_status(text)
	var displayed_text: String = str(main._ui_status_label.text)
	await main.get_tree().create_timer(duration).timeout
	# Preserve any connection/error update that arrived during the confirmation.
	if generation == _temporary_status_generation \
			and main._ui_status_label and main._ui_status_label.text == displayed_text:
		main._ui_status_label.text = _status_before_temporary
	if generation == _temporary_status_generation:
		_temporary_status_active = false

func is_temporary_status_active() -> bool:
	return _temporary_status_active

func set_disconnect_visible(vis: bool):
	if main._ui_disconnect_btn:
		main._ui_disconnect_btn.visible = vis or _current_tab == PCVR_PAGE
		main._ui_disconnect_btn.disabled = not vis

func open_grid_spacing_popup() -> void:
	open_placement_grid_popup(true)

func open_grid_curve_slider() -> void:
	clear_tooltip()
	var start: int = main.settings.placement_grid_curve
	var apply := func(value): main.placement_grid.set_curve(int(value))
	var commit := func(value):
		apply.call(value)
		main.state_manager.save_state()
		update_monitor_tab()
	_settings_popup.open_slider("Grid Curve", start, 0, 100, 1, "%", apply, commit,
		func(): apply.call(start), "Default", func(): commit.call(0))
	refresh_ui_buttons()

func open_placement_grid_popup(spacing: bool) -> void:
	var choices: Array = []
	if spacing:
		for step in ScreenPlacementGrid.SPACINGS:
			choices.append({"id": step, "label": "%d cm" % roundi(step * 100)})
	else:
		for index in range(ScreenPlacementGrid.LABELS.size()):
			choices.append({"id": index, "label": ScreenPlacementGrid.LABELS[index]})
	var current = main.settings.placement_grid_spacing if spacing else main.settings.placement_grid_shape
	_settings_popup.open_choices("Grid Spacing" if spacing else "Grid Shape", choices, current, func(value):
		if spacing: main.settings.placement_grid_spacing = float(value)
		else: main.settings.placement_grid_shape = int(value)
		# Changing the shape lays the arrangement onto the new surface where it is;
		# it never teleports it.
		if spacing: main.placement_grid.finish()
		else: main.placement_grid.reshape()
		main.state_manager.save_state()
		update_monitor_tab())
	refresh_ui_buttons()

func update_eye_resolution_btn_state() -> void:
	if main._ui_eye_res_btn:
		update_option_btn(main._ui_eye_res_btn, main.settings_controller.get_eye_resolution_label())
