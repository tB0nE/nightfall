class_name ControllerKeyGuide
extends RefCounted

## In controller mode, shows what each Quest controller's face buttons send
## right now, on either side of the primary screen: X, Y and ☰ on the left, A
## and B on the right, placed as on the controller. Tilting (or the head
## gesture) changes them as it happens, and a held button lights up.
##
## It has no composition layer of its own (the headset shows at most 16): it's
## drawn on the primary's screen-controls layer, which controller mode leaves
## unused because nothing points at the screen (CompositionScreenControls).

const VIEW_SIZE := 256
const PX_PER_UNIT := 64.0
const BUTTON_RADIUS := 33.0
## Each side's size as a share of the screen's width (16:9 equivalent), and the
## gap to the screen.
const SIZE_RATIO := 0.12
const GAP_RATIO := 0.02
const ATLAS_WIDTH := 2048
## Button centres from the controller models' bones (x right, y away from the
## user), so each side has the controllers' own shape.
const SHAPE := {
	&"left": {"ax": Vector2(0.54, -0.96), "by": Vector2(1.56, 0.32), "menu": Vector2(-1.05, -1.12)},
	&"right": {"ax": Vector2(-0.49, -0.97), "by": Vector2(-1.54, 0.28)},
}
const CENTRE := {&"left": Vector2(0.255, -0.4), &"right": Vector2(-1.015, -0.345)}

class Face extends Control:
	var keys: Array = [] # {at: Vector2, flag: int, held: bool}

	func set_keys(value: Array) -> void:
		if value == keys:
			return
		keys = value
		queue_redraw()

	func _draw() -> void:
		for key in keys:
			_draw_key(key["at"], key["flag"], key["held"])

	func _draw_key(at: Vector2, flag: int, held: bool) -> void:
		var colour := ControllerKeyGuide.key_colour(flag)
		draw_circle(at, BUTTON_RADIUS, colour if held else Color(0.04, 0.05, 0.07, 0.8), true, -1.0, true)
		draw_arc(at, BUTTON_RADIUS - 2.0, 0.0, TAU, 48, colour, 4.0, true)
		var ink := Color(0.04, 0.05, 0.07) if held else colour
		var turn: float = {ControllerMapper.PAD_UP: 0.0, ControllerMapper.PAD_RIGHT: PI * 0.5,
			ControllerMapper.PAD_DOWN: PI, ControllerMapper.PAD_LEFT: -PI * 0.5}.get(flag, NAN)
		if not is_nan(turn):
			var points := PackedVector2Array()
			for p in [Vector2(0, -19), Vector2(17, 11), Vector2(-17, 11)]:
				points.append(at + p.rotated(turn))
			draw_colored_polygon(points, ink)
			return
		var text := ControllerKeyGuide.key_text(flag)
		var font := ThemeDB.fallback_font
		var font_size := 42 if text.length() == 1 else 19
		var width := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x
		var baseline := (font.get_ascent(font_size) - font.get_descent(font_size)) * 0.5
		draw_string(font, at + Vector2(-width * 0.5, baseline), text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, ink)

static func key_text(flag: int) -> String:
	return {ControllerMapper.PAD_A: "A", ControllerMapper.PAD_B: "B", ControllerMapper.PAD_X: "X",
		ControllerMapper.PAD_Y: "Y", ControllerMapper.PAD_BACK: "BACK", ControllerMapper.PAD_START: "START"}.get(flag, "")

static func key_colour(flag: int) -> Color:
	return {ControllerMapper.PAD_A: Color("6fcf5f"), ControllerMapper.PAD_B: Color("ff5f56"),
		ControllerMapper.PAD_X: Color("55a8ff"), ControllerMapper.PAD_Y: Color("ffc83d")}.get(flag, Color("e8ecf2"))

## Where a button is drawn in the panel, in pixels.
static func key_position(side: StringName, button: String) -> Vector2:
	var at: Vector2 = SHAPE[side][button] - CENTRE[side]
	return Vector2(VIEW_SIZE, VIEW_SIZE) * 0.5 + Vector2(at.x, -at.y) * PX_PER_UNIT

## What to show on each side ({left: [keys], right: [keys]}), or empty when the
## guide is off. Never while anything can be pointed at: that needs the layer.
static func current_keys(main: Node3D) -> Dictionary:
	var mapper: ControllerMapper = main.controller_mapper
	if not main.settings.button_guide_enabled or not main.is_xr_active or main._is_using_hands \
			or not main.pad_hides_pointer() or mapper.frame_controllers():
		return {} # Frame controllers have a gamepad's own buttons: nothing to explain.
	var alternates := mapper.alternates()
	var actions := {"ax": "ax_button", "by": "by_button", "menu": "menu_button"}
	var out := {}
	for side in SHAPE:
		var hand: XRController3D = main.left_hand if side == &"left" else main.right_hand
		var flags := ControllerMapper.face_flags(side, alternates[side], mapper.ctrl_type)
		out[side] = []
		for button in SHAPE[side]:
			out[side].append({"at": key_position(side, button), "flag": flags[button],
				"held": hand != null and hand.is_button_pressed(actions[button])})
	return out

## The strip across the screen's middle that holds both sides, in metres.
static func strip_size(screen_size: Vector2) -> Vector2:
	var width := minf(screen_size.x, screen_size.y * 16.0 / 9.0)
	return Vector2(screen_size.x + 2.0 * width * (SIZE_RATIO + 2.0 * GAP_RATIO), width * SIZE_RATIO)

static func viewport_size(surface: Vector2) -> Vector2i:
	return Vector2i(ATLAS_WIDTH, maxi(1, roundi(ATLAS_WIDTH * surface.y / surface.x)))

## Draws the keys in the layer's viewport, or hides them when there are none.
static func draw(viewport: SubViewport, screen_size: Vector2, keys: Dictionary) -> void:
	for side in SHAPE:
		var node := "ButtonGuide" + String(side).capitalize()
		var face := viewport.get_node_or_null(node) as Face
		if keys.is_empty():
			if face: face.visible = false
			continue
		if face == null:
			face = Face.new()
			face.name = node
			face.size = Vector2(VIEW_SIZE, VIEW_SIZE)
			face.mouse_filter = Control.MOUSE_FILTER_IGNORE
			viewport.add_child(face)
		face.position = face_rect(side, screen_size).position
		face.scale = face_rect(side, screen_size).size / VIEW_SIZE
		face.visible = true
		face.set_keys(keys[side])

## Where one side goes in the viewport, in pixels.
static func face_rect(side: StringName, screen_size: Vector2) -> Rect2:
	var surface := strip_size(screen_size)
	var px := ATLAS_WIDTH / surface.x
	var size := surface.y * px
	var gap := size * GAP_RATIO / SIZE_RATIO
	return Rect2(gap if side == &"left" else ATLAS_WIDTH - gap - size, 0.0, size, size)
