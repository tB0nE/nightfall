extends SceneTree
class Toast extends RefCounted:
	var hidden := false
	func hide(): hidden = true
class Owner extends Node3D:
	var composition_toast := Toast.new()
	func _log(_text): pass
class Mapper extends ControllerMapper:
	var frame := false
	func frame_controllers() -> bool: return frame
func _init():
	assert(ControllerMapper.quest_menu_flags(false,true) == ControllerMapper.PAD_BACK)
	assert(ControllerMapper.quest_menu_flags(true,true) == ControllerMapper.PAD_START)
	assert(ControllerMapper.quest_menu_flags(true,false) == 0)
	assert(ControllerMapper.quest_menu_flags(false,false) == 0)
	var c := ControllerMapper
	# What each controller's buttons send: PAD-HAND, then PAD-ABXY.
	assert(c.face_flags(&"left", false, 0) == {"ax": c.PAD_LEFT, "by": c.PAD_RIGHT, "menu": c.PAD_BACK})
	assert(c.face_flags(&"left", true, 0) == {"ax": c.PAD_DOWN, "by": c.PAD_UP, "menu": c.PAD_START})
	assert(c.face_flags(&"right", false, 0) == {"ax": c.PAD_A, "by": c.PAD_B})
	assert(c.face_flags(&"right", true, 0) == {"ax": c.PAD_X, "by": c.PAD_Y})
	assert(c.face_flags(&"left", false, 1) == {"ax": c.PAD_X, "by": c.PAD_Y, "menu": c.PAD_BACK})
	assert(c.face_flags(&"left", true, 1) == {"ax": c.PAD_DOWN, "by": c.PAD_UP, "menu": c.PAD_START})
	assert(c.face_flags(&"right", false, 1) == {"ax": c.PAD_A, "by": c.PAD_B})
	assert(c.face_flags(&"right", true, 1) == {"ax": c.PAD_RIGHT, "by": c.PAD_LEFT})
	# The guide's buttons fit its panel without touching.
	for side in ControllerKeyGuide.SHAPE:
		var placed := []
		for button in ControllerKeyGuide.SHAPE[side]:
			var at := ControllerKeyGuide.key_position(side, button)
			assert(Rect2(0, 0, 256, 256).grow(-ControllerKeyGuide.BUTTON_RADIUS).has_point(at))
			for other in placed: assert(at.distance_to(other) > ControllerKeyGuide.BUTTON_RADIUS * 2.0)
			placed.append(at)
	# One strip for both sides, each clear of the screen and inside the strip.
	for screen_size in [Vector2(2.24, 1.26), Vector2(1.0, 1.8), Vector2(4.0, 1.0)]:
		var strip := ControllerKeyGuide.strip_size(screen_size)
		var px := ControllerKeyGuide.ATLAS_WIDTH / strip.x
		var edge: float = (strip.x - screen_size.x) * 0.5 * px
		var l := ControllerKeyGuide.face_rect(&"left", screen_size)
		var r := ControllerKeyGuide.face_rect(&"right", screen_size)
		assert(l.position.x > 0.0 and l.end.x < edge)
		assert(r.position.x > ControllerKeyGuide.ATLAS_WIDTH - edge and r.end.x < ControllerKeyGuide.ATLAS_WIDTH)
		assert(absi(ControllerKeyGuide.viewport_size(strip).y - roundi(l.size.y)) <= 1)
	var owner := Owner.new()
	var mapper := Mapper.new(owner)
	mapper.btn_toggle = ControllerMapper.BtnToggle.TILT
	var hint := mapper.gamepad_help_text()
	assert(hint.contains("Tilt") and hint.contains("Left Menu: Select") and hint.contains("Select (Back)"))
	assert(hint.contains("Left X/Y: Left/Right") and hint.contains("alternate: X/Y"))
	mapper.ctrl_type = ControllerMapper.CtrlType.PAD_ABXY
	assert(mapper.gamepad_help_text().contains("alternate: Right/Left"))
	mapper.btn_toggle = ControllerMapper.BtnToggle.HEAD
	assert(mapper.gamepad_help_text().contains("near your head"))
	mapper.btn_toggle = ControllerMapper.BtnToggle.NONE
	assert(not mapper.gamepad_help_text().contains("alternate:"))
	mapper.frame = true
	hint = mapper.gamepad_help_text()
	assert(hint.contains("Left View: Select (Back)") and hint.contains("Right Menu: Start"))
	assert(hint.contains("Squeeze both grips") and not hint.contains("Tilt"))
	mapper._guide_waiting = true
	assert(mapper._advance_gamepad_guide(true)) # Opening button held: do not dismiss.
	assert(mapper._guide_waiting and not owner.composition_toast.hidden)
	assert(mapper._advance_gamepad_guide(false)) # Arm after release.
	assert(mapper._advance_gamepad_guide(true))
	assert(owner.composition_toast.hidden and not mapper._guide_waiting)
	assert(mapper._advance_gamepad_guide(true)) # Consume held dismissal.
	assert(mapper._advance_gamepad_guide(false))
	assert(not mapper._advance_gamepad_guide(false))
	mapper.free()
	owner.free()
	print("Gamepad alternate menu and mode-specific help passed")
	quit()
