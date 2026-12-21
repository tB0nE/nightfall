class_name ScreenShortcutBar
extends RefCounted

const ACTION_PIN: StringName = &"pcvr_pin"
const ACTION_SBS: StringName = &"sbs"
const ACTION_PAD: StringName = &"pad"
const ACTION_MENU: StringName = &"menu"
const ACTION_KEYBOARD: StringName = &"keyboard"
const ACTION_MIC: StringName = &"mic"
const ACTION_AI_3D: StringName = &"ai_3d"
const ACTION_BACKGROUND: StringName = &"background"

const ACTIONS: Array[StringName] = [ACTION_SBS, ACTION_PAD, ACTION_MENU, ACTION_KEYBOARD, ACTION_MIC, ACTION_AI_3D, ACTION_PIN, ACTION_BACKGROUND]
# Three each side of the grab bar, a pin on the left while streaming (the PC VR
# desktop pin in a game, otherwise the screens follow the viewer:
# WorkspaceFollow), and Background on the far right.
const VISIBLE_ACTIONS: Array[StringName] = [ACTION_PIN, ACTION_MIC, ACTION_PAD, ACTION_KEYBOARD, ACTION_SBS, ACTION_AI_3D, ACTION_MENU, ACTION_BACKGROUND]
const ICONS := {
	ACTION_PIN: preload("res://src/assets/screen_shortcuts/pin.svg"),
	ACTION_SBS: preload("res://src/assets/screen_shortcuts/sbs.svg"),
	ACTION_PAD: preload("res://src/assets/screen_shortcuts/pad.svg"),
	ACTION_MENU: preload("res://src/assets/screen_shortcuts/menu.svg"),
	ACTION_KEYBOARD: preload("res://src/assets/screen_shortcuts/keyboard.svg"),
	ACTION_MIC: preload("res://src/assets/screen_shortcuts/mic.svg"),
	ACTION_AI_3D: preload("res://src/assets/screen_shortcuts/ai3d.svg"),
	ACTION_BACKGROUND: preload("res://src/assets/screen_shortcuts/background.svg"),
}
# Shown at the microphone icon's top right while audio reaches Meteor.
const LIVE_DOT := preload("res://src/assets/screen_shortcuts/live_dot.svg")
const LIVE_DOT_COLOR := Color(0.32, 0.64, 1.0, 0.95)
const LIVE_DOT_SIZE := 0.32 # of the icon size
const LIVE_DOT_OFFSET := 0.4 # of the icon size, right and up from its centre

# The icons only show while the bar is revealed, over the dark backdrop, so
# idle is a plainly visible grey rather than a faint fade. Hover is near
# white, and active stays blue on hover so toggle state cannot be mistaken
# for a pointer-position effect.
const IDLE_COLOR := Color(1.0, 1.0, 1.0, 0.45)
const HOVER_COLOR := Color(1.0, 1.0, 1.0, 0.9)
const ACTIVE_COLOR := Color(0.32, 0.64, 1.0, 0.9)
const ACTIVE_HOVER_COLOR := ACTIVE_COLOR
# An action that can do nothing just now; pressing it says why.
const UNAVAILABLE_COLOR := Color(1.0, 1.0, 1.0, 0.13)
const PRIMARY_BAR_COLOR := Color(0.55, 0.78, 1.0)
# A dark rounded panel behind the revealed icons, so the faint white icons
# stay visible against a bright passthrough room (a white wall).
const BACKDROP_COLOR := Color(0.0, 0.0, 0.0, 0.55)
const BACKDROP_PAD_RATIO := 0.0045
const BACKDROP_CORNER := 0.4 # of the panel's height
const BACKDROP_SHADER := preload("res://src/shaders/rounded_rect.gdshader")

# All dimensions scale with screen width. The composition viewport uses the
# same normalized layout, so its visuals stay aligned with these hit targets.
const STRIP_WIDTH_RATIO := 0.56
const STRIP_HEIGHT_RATIO := 0.046
const BAR_WIDTH_RATIO := 0.134
const BAR_HEIGHT_RATIO := 0.009
const ICON_SIZE_RATIO := 0.036
const ICON_GAP_RATIO := 0.014
const HIT_SIZE_RATIO := 0.044
const COMP_VIEWPORT_SIZE := Vector2i(1193, 98)
const HIDE_DELAY_SECONDS := 0.5
const GRAB_REVEAL_SECONDS := 0.1
const BUTTON_REVEAL_SECONDS := 0.2
const BROWSER_REVEAL_SECONDS := 0.1

var main: Node3D
var hovered_action: StringName = &""
var revealed_screen: VRScreen = null
var _reveal_time_remaining := 0.0
var browser_screen: VRScreen = null
var _browser_time_remaining := 0.0
var _hover_clock := 0.0
var _hover_frame := 0
var _hover_candidates := {}

func _init(owner: Node3D):
	main = owner

func setup_screen(screen: VRScreen) -> void:
	if not screen or not screen.shortcut_buttons.is_empty():
		return
	for action in VISIBLE_ACTIONS:
		var icon = MeshInstance3D.new()
		icon.name = "ScreenShortcut_%s" % String(action)
		icon.set_meta(&"nf_role", &"screen_shortcut")
		icon.set_meta(&"nf_action", action)

		var quad = QuadMesh.new()
		quad.orientation = PlaneMesh.FACE_Z
		icon.mesh = quad
		var material = StandardMaterial3D.new()
		material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		material.albedo_texture = ICONS[action]
		material.albedo_color = IDLE_COLOR
		material.cull_mode = BaseMaterial3D.CULL_DISABLED
		material.no_depth_test = true
		material.render_priority = 127
		icon.material_override = material

		# Keep interaction geometry separate from the rendered icon. In
		# projectionless mode the icon users see belongs to an OpenXR layer;
		# this direct screen-local Area3D is the corresponding physics target.
		var area = Area3D.new()
		area.name = "ScreenShortcutArea_%s" % String(action)
		area.set_meta(&"nf_role", &"screen_shortcut")
		area.set_meta(&"nf_action", action)
		area.collision_layer = 2
		var collision = CollisionShape3D.new()
		collision.name = "CollisionShape3D"
		collision.shape = BoxShape3D.new()
		area.add_child(collision)
		if action == ACTION_MIC:
			icon.add_child(_make_live_dot())
		screen.add_child(icon)
		screen.add_child(area)
		screen.shortcut_buttons[action] = icon
		screen.shortcut_areas[action] = area
	screen.shortcut_backdrop = _make_backdrop_mesh()
	screen.add_child(screen.shortcut_backdrop)
	screen.update_shortcut_positions()
	refresh_visuals(screen)

func populate_composition_viewport(screen: VRScreen, viewport: SubViewport) -> void:
	var root = Control.new()
	root.name = "ShortcutStrip"
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	viewport.add_child(root)

	var world_width = STRIP_WIDTH_RATIO
	var world_height = STRIP_HEIGHT_RATIO
	var center_y = COMP_VIEWPORT_SIZE.y * 0.5
	var bar = PanelContainer.new()
	bar.name = "GrabBarPanel"
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var bar_w = BAR_WIDTH_RATIO / world_width * COMP_VIEWPORT_SIZE.x
	var bar_h = BAR_HEIGHT_RATIO / world_height * COMP_VIEWPORT_SIZE.y
	bar.position = Vector2((COMP_VIEWPORT_SIZE.x - bar_w) * 0.5, center_y - bar_h * 0.5)
	bar.size = Vector2(bar_w, bar_h)
	var bar_style = StyleBoxFlat.new()
	var bar_rgb = PRIMARY_BAR_COLOR if screen == main.primary_screen else Color.WHITE
	bar_style.bg_color = Color(bar_rgb.r, bar_rgb.g, bar_rgb.b, 0.05)
	bar_style.set_corner_radius_all(6)
	bar.add_theme_stylebox_override("panel", bar_style)

	var backdrop = Panel.new()
	backdrop.name = "ShortcutBackdrop"
	backdrop.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var backdrop_px = backdrop_size_ratio() / Vector2(world_width, world_height) * Vector2(COMP_VIEWPORT_SIZE)
	backdrop.position = Vector2((COMP_VIEWPORT_SIZE.x - backdrop_px.x) * 0.5, center_y - backdrop_px.y * 0.5)
	backdrop.size = backdrop_px
	var backdrop_style = StyleBoxFlat.new()
	backdrop_style.bg_color = BACKDROP_COLOR
	backdrop_style.set_corner_radius_all(int(backdrop_px.y * BACKDROP_CORNER))
	backdrop_style.anti_aliasing = true
	backdrop.add_theme_stylebox_override("panel", backdrop_style)
	backdrop.visible = false
	root.add_child(backdrop)
	root.add_child(bar)

	for action in VISIBLE_ACTIONS:
		var rect = TextureRect.new()
		rect.name = "ShortcutIcon_%s" % String(action)
		rect.texture = ICONS[action]
		rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var icon_px = ICON_SIZE_RATIO / world_height * COMP_VIEWPORT_SIZE.y
		var x_world = _action_x_ratio(action)
		var x_px = (x_world / world_width + 0.5) * COMP_VIEWPORT_SIZE.x
		rect.position = Vector2(x_px - icon_px * 0.5, center_y - icon_px * 0.5)
		rect.size = Vector2(icon_px, icon_px)
		rect.modulate = IDLE_COLOR
		root.add_child(rect)
		screen.comp_shortcut_icons[action] = rect
		if action == ACTION_MIC:
			var dot = TextureRect.new()
			dot.name = "LiveDot"
			dot.texture = LIVE_DOT
			dot.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			dot.mouse_filter = Control.MOUSE_FILTER_IGNORE
			var dot_px = icon_px * LIVE_DOT_SIZE
			dot.size = Vector2(dot_px, dot_px)
			dot.position = Vector2(x_px + icon_px * LIVE_DOT_OFFSET, center_y - icon_px * LIVE_DOT_OFFSET) - dot.size * 0.5
			dot.modulate = LIVE_DOT_COLOR
			dot.visible = false
			root.add_child(dot)
	refresh_visuals(screen)

# A child of the microphone icon; VRScreen.update_shortcut_positions() sizes it.
func _make_live_dot() -> MeshInstance3D:
	var dot = MeshInstance3D.new()
	dot.name = "LiveDot"
	var quad = QuadMesh.new()
	quad.orientation = PlaneMesh.FACE_Z
	dot.mesh = quad
	var material = StandardMaterial3D.new()
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_texture = LIVE_DOT
	material.albedo_color = LIVE_DOT_COLOR
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.no_depth_test = true
	material.render_priority = 127
	dot.material_override = material
	dot.visible = false
	return dot

func begin_pointer_frame(delta: float = 0.0) -> void:
	# A screen removed while its controls showed (closing the last monitor tab
	# ends the stream) leaves a freed reference. It tests false, so the timers
	# below never clear it, and passing it on as a VRScreen fails every frame:
	# no screen's controls updated again until restart.
	if not is_instance_valid(browser_screen): browser_screen = null
	if not is_instance_valid(revealed_screen): revealed_screen = null
	if not is_instance_valid(pointed_screen): pointed_screen = null
	_hover_clock += maxf(delta, 0.0)
	_hover_frame += 1
	if browser_screen:
		_browser_time_remaining = maxf(_browser_time_remaining - maxf(delta, 0.0), 0.0)
		if _browser_time_remaining <= 0.0: browser_screen = null
	hovered_action = &""
	if revealed_screen:
		_reveal_time_remaining = maxf(_reveal_time_remaining - maxf(delta, 0.0), 0.0)
		if _reveal_time_remaining <= 0.0:
			revealed_screen = null
	if pointed_screen:
		_point_time_remaining = maxf(_point_time_remaining - maxf(delta, 0.0), 0.0)
		if _point_time_remaining <= 0.0:
			pointed_screen = null

## The screen being pointed at (it or its controls). Only that screen submits its controls
## layer: the headset composites at most 16 layers a frame, and four screens each with an
## always-on controls layer went over it, so screens flashed out as they all came into view.
var pointed_screen: VRScreen = null
var _point_time_remaining := 0.0

func point_at(screen: VRScreen) -> void:
	if screen:
		pointed_screen = screen
		_point_time_remaining = HIDE_DELAY_SECONDS

func reveal_controls(screen: VRScreen) -> void:
	if screen:
		revealed_screen = screen
		_reveal_time_remaining = HIDE_DELAY_SECONDS
		point_at(screen)

# Each surface has its own dwell candidate and hide timer. Requests in the
# same pointer frame do not accrue time twice; leaving a region cancels dwell.
func _hover_ready(channel: StringName, screen: VRScreen, delay: float) -> bool:
	if screen == null: return false
	var previous: Dictionary = _hover_candidates.get(channel, {})
	if int(previous.get("id", 0)) != screen.get_instance_id() or int(previous.get("frame", -2)) < _hover_frame - 1:
		previous = {"id":screen.get_instance_id(), "since":_hover_clock}
	previous["frame"] = _hover_frame
	_hover_candidates[channel] = previous
	return _hover_clock - float(previous.since) + 0.000001 >= delay

func hover_grab(screen: VRScreen) -> void:
	if screen != null and (screen == pointed_screen or _hover_ready(&"grab", screen, GRAB_REVEAL_SECONDS)):
		point_at(screen)

func hover_controls(screen: VRScreen) -> void:
	hover_grab(screen)
	if screen != null and (controls_are_revealed(screen) or _hover_ready(&"buttons", screen, BUTTON_REVEAL_SECONDS)):
		reveal_controls(screen)

func reveal_browser(screen: VRScreen) -> void:
	if screen == null: return
	browser_screen = screen
	_browser_time_remaining = HIDE_DELAY_SECONDS

func hover_browser(screen: VRScreen) -> void:
	if screen != null and (screen == browser_screen or _hover_ready(&"browser", screen, BROWSER_REVEAL_SECONDS)):
		reveal_browser(screen)

func browser_is_revealed(screen: VRScreen) -> bool:
	return screen != null and screen == browser_screen

func controls_are_revealed(screen: VRScreen) -> bool:
	return screen != null and screen == revealed_screen

func set_hover(action: StringName) -> void:
	hovered_action = action

func action_available(action: StringName) -> bool:
	if action != ACTION_PIN: return true
	return _pcvr_pin_available() or _follow_pin_available()

## The PC VR pin: keep the desktop over the game.
func _pcvr_pin_available() -> bool:
	var handover = main.get("pcvr_handover")
	return handover != null and handover.state == PCVRWorkspaceHandover.State.ACTIVE and handover.desktop_visible

## The desktop pin: the screens follow the viewer as they walk (WorkspaceFollow).
func _follow_pin_available() -> bool:
	var handover = main.get("pcvr_handover")
	if handover != null and handover.state != PCVRWorkspaceHandover.State.IDLE: return false
	return main.get("workspace_follow") != null and main.is_streaming

func invoke(action: StringName) -> void:
	if not action_available(action): return
	match action:
		ACTION_PIN:
			if _pcvr_pin_available(): main.pcvr_handover.toggle_desktop_pin()
			else: main.workspace_follow.toggle()
		ACTION_SBS:
			# The grab-bar icon is a quick on/off switch. The menu control still
			# cycles Stretch/Crop when the user wants to choose a mode.
			main.auto_detect_enabled = false
			main.settings_controller.toggle_sbs_mode()
		ACTION_PAD:
			main.controller_mapper.check_toggle_ui()
		ACTION_MENU:
			main._toggle_ui()
		ACTION_KEYBOARD:
			main.virtual_keyboard.toggle()
		ACTION_MIC:
			main.settings_controller.toggle_microphone()
		ACTION_AI_3D:
			main.settings_controller.toggle_ai_3d_enabled()
		ACTION_BACKGROUND:
			if main.ui_controller.is_background_menu_open():
				main.ui_controller.close_settings_popup()
			else:
				if not main.ui_visible:
					main._toggle_ui()
				if main.ui_visible:
					main.ui_controller.open_background_menu()
		_:
			return
	main._log("[SHORTCUT] Activated %s from primary screen" % String(action))
	refresh_visuals(main.primary_screen)

func refresh_visuals(screen: VRScreen) -> void:
	if not screen:
		return
	var changed = false
	var show = screen == main.primary_screen and controls_are_revealed(screen)
	var bar_rgb = PRIMARY_BAR_COLOR if screen == main.primary_screen else Color.WHITE
	if screen.grab_bar and screen.grab_bar.material_override:
		var real_bar_color = screen.grab_bar.material_override.albedo_color
		var desired_real_bar = Color(bar_rgb.r, bar_rgb.g, bar_rgb.b, real_bar_color.a)
		if real_bar_color != desired_real_bar:
			screen.grab_bar.material_override.albedo_color = desired_real_bar
	if screen.comp_grab_bar_viewport:
		var bar = screen.comp_grab_bar_viewport.find_child("GrabBarPanel", true, false) as PanelContainer
		if bar:
			var style = bar.get_theme_stylebox("panel") as StyleBoxFlat
			if style:
				var desired_comp_bar = Color(bar_rgb.r, bar_rgb.g, bar_rgb.b, style.bg_color.a)
				if style.bg_color != desired_comp_bar:
					style = style.duplicate()
					style.bg_color = desired_comp_bar
					bar.add_theme_stylebox_override("panel", style)
					changed = true
	if screen.shortcut_backdrop:
		screen.shortcut_backdrop.visible = show
	if screen.comp_grab_bar_viewport:
		var backdrop = screen.comp_grab_bar_viewport.find_child("ShortcutBackdrop", true, false) as Panel
		if backdrop and backdrop.visible != show:
			backdrop.visible = show
			changed = true
	for action in VISIBLE_ACTIONS:
		var action_show = show and action_available(action)
		var area = screen.shortcut_areas.get(action) as Area3D
		if area and action == ACTION_PIN: area.collision_layer = 2 if action_show else 0
		var active = _is_active(action)
		var color: Color
		if not _is_usable(action):
			color = UNAVAILABLE_COLOR
		elif active:
			color = ACTIVE_HOVER_COLOR if action == hovered_action else ACTIVE_COLOR
		else:
			color = HOVER_COLOR if action == hovered_action else IDLE_COLOR
		var icon = screen.shortcut_buttons.get(action) as MeshInstance3D
		if icon and icon.material_override:
			icon.visible = action_show
			if icon.material_override.albedo_color != color:
				icon.material_override.albedo_color = color
		var comp_icon = screen.comp_shortcut_icons.get(action) as TextureRect
		if comp_icon:
			if comp_icon.visible != action_show:
				comp_icon.visible = action_show
				changed = true
			if comp_icon.modulate != color:
				comp_icon.modulate = color
				changed = true
	var live = show and _mic_live()
	var mic_icon = screen.shortcut_buttons.get(ACTION_MIC) as MeshInstance3D
	var dot = mic_icon.get_node_or_null("LiveDot") as MeshInstance3D if mic_icon else null
	if dot:
		dot.visible = live
	if screen.comp_grab_bar_viewport:
		var comp_dot = screen.comp_grab_bar_viewport.find_child("LiveDot", true, false) as TextureRect
		if comp_dot and comp_dot.visible != live:
			comp_dot.visible = live
			changed = true
	if changed and screen.comp_grab_bar_viewport:
		# UPDATE_ALWAYS is intentional while the layer is visible; see
		# CompositionLayerManager.setup_screen().
		screen.comp_grab_bar_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS

func log_hit(screen: VRScreen, action: StringName, world_hit: Vector3) -> void:
	var area = screen.shortcut_areas.get(action) as Area3D
	var shape_size = Vector3.ZERO
	if area:
		var collision = area.get_node_or_null("CollisionShape3D") as CollisionShape3D
		if collision and collision.shape is BoxShape3D:
			shape_size = collision.shape.size
	main._log("[SHORTCUT] Hit %s local=%s target=%s size=%s" % [
		String(action),
		str(screen.to_local(world_hit)),
		str(area.position if area else Vector3.ZERO),
		str(shape_size),
	])

func _is_active(action: StringName) -> bool:
	match action:
		ACTION_PIN:
			if _pcvr_pin_available(): return main.pcvr_handover.desktop_pinned
			return _follow_pin_available() and main.workspace_follow.pinned
		ACTION_SBS:
			return main.settings.host.sbs_mode > 0
		ACTION_PAD:
			return main.controller_mapper and main.controller_mapper.is_active()
		ACTION_MENU:
			return main.ui_visible
		ACTION_KEYBOARD:
			return main.virtual_keyboard and main.virtual_keyboard.visible
		ACTION_MIC:
			return main.settings.microphone_enabled
		ACTION_AI_3D:
			return main.settings.host.ai_3d_speed != 0
		ACTION_BACKGROUND:
			return main.ui_visible and main.ui_controller.is_background_menu_open()
	return false

func _is_usable(action: StringName) -> bool:
	if action != ACTION_MIC: return true
	var controller = main.get("settings_controller")
	return controller == null or not controller.has_method("microphone_available") or controller.microphone_available()

func _mic_live() -> bool:
	return main.meteor_microphone != null and main.meteor_microphone.is_live()

## The backdrop's size as fractions of the screen width: the icons plus
## padding. It fits inside the strip, so the composition viewport holds it.
static func backdrop_size_ratio() -> Vector2:
	var half_width = absf(_action_x_ratio(ACTION_PIN)) + ICON_SIZE_RATIO * 0.5 + BACKDROP_PAD_RATIO * 2.0
	return Vector2(half_width * 2.0, ICON_SIZE_RATIO + BACKDROP_PAD_RATIO * 2.0)

func _make_backdrop_mesh() -> MeshInstance3D:
	var backdrop = MeshInstance3D.new()
	backdrop.name = "ScreenShortcutBackdrop"
	var quad = QuadMesh.new()
	quad.orientation = PlaneMesh.FACE_Z
	backdrop.mesh = quad
	var material = ShaderMaterial.new()
	material.shader = BACKDROP_SHADER
	material.set_shader_parameter("color", BACKDROP_COLOR)
	material.set_shader_parameter("corner", BACKDROP_CORNER)
	# Drawn just before the icons (render_priority 127), which also skip depth.
	material.render_priority = 126
	backdrop.material_override = material
	backdrop.visible = false
	return backdrop

static func _action_x_ratio(action: StringName) -> float:
	var near = BAR_WIDTH_RATIO * 0.5 + ICON_GAP_RATIO + ICON_SIZE_RATIO * 0.5
	var step = ICON_SIZE_RATIO + ICON_GAP_RATIO
	match action:
		ACTION_PIN:
			return -near - step * 3.0
		ACTION_MIC:
			return -near - step * 2.0
		ACTION_PAD:
			return -near - step
		ACTION_KEYBOARD:
			return -near
		ACTION_SBS:
			return near
		ACTION_AI_3D:
			return near + step
		ACTION_MENU:
			return near + step * 2.0
		ACTION_BACKGROUND:
			return near + step * 3.0
	return 0.0
