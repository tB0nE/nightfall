extends SceneTree

func _init():
	_test_layout_order()
	_test_visible_actions()
	_test_contextual_reveal_state()
	_test_independent_hover_delays()
	_test_pointer_target_metadata()
	_test_microphone_availability()
	_test_freed_screen_forgotten()
	print("All screen_shortcut_bar tests passed")
	quit()

func _test_layout_order() -> void:
	var x := func(action: StringName) -> float: return ScreenShortcutBar._action_x_ratio(action)
	var order := ScreenShortcutBar.VISIBLE_ACTIONS
	for i in order.size() - 1:
		assert(x.call(order[i]) < x.call(order[i + 1]), "%s left of %s" % [order[i], order[i + 1]])
	# Four each side, mirrored: the pin on the far left, Background on the far right.
	for i in 4:
		assert(x.call(order[i]) < 0.0 and x.call(order[7 - i]) > 0.0)
		assert(is_equal_approx(-x.call(order[i]), x.call(order[7 - i])))
	var half_hit = ScreenShortcutBar.HIT_SIZE_RATIO * 0.5
	var half_bar = ScreenShortcutBar.BAR_WIDTH_RATIO * 0.5
	assert(x.call(ScreenShortcutBar.ACTION_KEYBOARD) + half_hit < -half_bar)
	assert(x.call(ScreenShortcutBar.ACTION_SBS) - half_hit > half_bar)
	for i in order.size() - 1:
		assert(x.call(order[i]) + half_hit < x.call(order[i + 1]) - half_hit)
	# The strip (and its composition viewport) holds the outermost icons.
	assert(x.call(ScreenShortcutBar.ACTION_BACKGROUND) + half_hit <= ScreenShortcutBar.STRIP_WIDTH_RATIO * 0.5)
	var px_per_width := ScreenShortcutBar.COMP_VIEWPORT_SIZE.x / ScreenShortcutBar.STRIP_WIDTH_RATIO
	var px_per_height := ScreenShortcutBar.COMP_VIEWPORT_SIZE.y / ScreenShortcutBar.STRIP_HEIGHT_RATIO
	assert(absf(px_per_width - px_per_height) / px_per_height < 0.01, "the viewport keeps the strip's aspect")
	# The dark backdrop covers every icon and fits the strip's viewport.
	var backdrop := ScreenShortcutBar.backdrop_size_ratio()
	assert(backdrop.x <= ScreenShortcutBar.STRIP_WIDTH_RATIO and backdrop.y <= ScreenShortcutBar.STRIP_HEIGHT_RATIO)
	assert(backdrop.x * 0.5 > x.call(ScreenShortcutBar.ACTION_BACKGROUND) + ScreenShortcutBar.ICON_SIZE_RATIO * 0.5)
	assert(backdrop.y > ScreenShortcutBar.ICON_SIZE_RATIO)

func _test_visible_actions() -> void:
	assert(ScreenShortcutBar.VISIBLE_ACTIONS == [
		ScreenShortcutBar.ACTION_PIN,
		ScreenShortcutBar.ACTION_MIC,
		ScreenShortcutBar.ACTION_PAD,
		ScreenShortcutBar.ACTION_KEYBOARD,
		ScreenShortcutBar.ACTION_SBS,
		ScreenShortcutBar.ACTION_AI_3D,
		ScreenShortcutBar.ACTION_MENU,
		ScreenShortcutBar.ACTION_BACKGROUND,
	])

func _test_contextual_reveal_state() -> void:
	var shortcuts := ScreenShortcutBar.new(Node3D.new())
	var first := VRScreen.new()
	var second := VRScreen.new()
	assert(not shortcuts.controls_are_revealed(first))
	shortcuts.reveal_controls(first)
	assert(shortcuts.controls_are_revealed(first))
	assert(not shortcuts.controls_are_revealed(second))
	shortcuts.begin_pointer_frame(0.25)
	assert(shortcuts.controls_are_revealed(first))
	shortcuts.begin_pointer_frame(0.24)
	assert(shortcuts.controls_are_revealed(first))
	shortcuts.begin_pointer_frame(0.02)
	assert(not shortcuts.controls_are_revealed(first))
	shortcuts.main.free()
	first.free()
	second.free()

func _test_pointer_target_metadata() -> void:
	var screen := VRScreen.new()
	var icon := MeshInstance3D.new()
	icon.set_meta(&"nf_role", &"screen_shortcut")
	icon.set_meta(&"nf_action", ScreenShortcutBar.ACTION_KEYBOARD)
	var area := Area3D.new()
	icon.add_child(area)
	screen.add_child(icon)
	var target := PointerTarget.resolve(area)
	assert(target.role == &"screen_shortcut")
	assert(target.action == ScreenShortcutBar.ACTION_KEYBOARD)
	assert(target.screen == screen)
	var direct_area := Area3D.new()
	direct_area.set_meta(&"nf_role", &"screen_shortcut")
	direct_area.set_meta(&"nf_action", ScreenShortcutBar.ACTION_MENU)
	screen.add_child(direct_area)
	var direct_target := PointerTarget.resolve(direct_area)
	assert(direct_target.role == &"screen_shortcut")
	assert(direct_target.action == ScreenShortcutBar.ACTION_MENU)
	assert(direct_target.screen == screen)
	screen.free()

func _test_independent_hover_delays() -> void:
	var owner := Node3D.new()
	var bar := ScreenShortcutBar.new(owner)
	var screen := VRScreen.new()
	bar.begin_pointer_frame()
	bar.hover_controls(screen)
	bar.begin_pointer_frame(.099)
	bar.hover_controls(screen)
	assert(bar.pointed_screen == null and not bar.controls_are_revealed(screen))
	bar.begin_pointer_frame(.001)
	bar.hover_controls(screen)
	assert(bar.pointed_screen == screen and not bar.controls_are_revealed(screen))
	bar.begin_pointer_frame(.1)
	bar.hover_controls(screen)
	assert(bar.controls_are_revealed(screen))
	assert(not bar.browser_is_revealed(screen), "Bottom hover never opens the browser menu")
	bar.begin_pointer_frame(.51)
	assert(bar.pointed_screen == null and not bar.controls_are_revealed(screen))
	bar.hover_browser(screen)
	bar.begin_pointer_frame(.099)
	bar.hover_browser(screen)
	assert(not bar.browser_is_revealed(screen))
	bar.begin_pointer_frame(.001)
	bar.hover_browser(screen)
	assert(bar.browser_is_revealed(screen))
	assert(bar.pointed_screen == null and not bar.controls_are_revealed(screen), "Top hover never opens the bottom controls")
	bar.begin_pointer_frame(.51)
	bar.hover_controls(screen)
	bar.begin_pointer_frame(.15)
	bar.hover_controls(screen)
	assert(not bar.controls_are_revealed(screen))
	bar.begin_pointer_frame(.01) # Leave the bottom for one pointer frame.
	bar.hover_browser(screen)
	bar.begin_pointer_frame(.1)
	bar.hover_controls(screen)
	assert(not bar.controls_are_revealed(screen), "Interrupted dwell cannot reveal buttons")
	bar.begin_pointer_frame(.2)
	bar.hover_controls(screen)
	assert(bar.controls_are_revealed(screen))
	bar.begin_pointer_frame(.51)
	bar.reveal_browser(screen) # Address-bar editing pins only the top menu.
	assert(bar.browser_is_revealed(screen) and bar.pointed_screen == null)
	screen.free()
	owner.free()

class MicStream extends RefCounted:
	var offer := {}
	func meteor_mic_info() -> Dictionary: return offer

class MicOwner extends Node3D:
	var is_streaming := false
	var stream_manager := MicStream.new()
	var settings_controller: SettingsController

## The microphone is greyed out only while streaming from a PC without one.
func _test_microphone_availability() -> void:
	var owner := MicOwner.new()
	owner.settings_controller = SettingsController.new(owner)
	var bar := ScreenShortcutBar.new(owner)
	assert(bar._is_usable(ScreenShortcutBar.ACTION_MIC))
	owner.is_streaming = true
	assert(not bar._is_usable(ScreenShortcutBar.ACTION_MIC))
	assert(bar._is_usable(ScreenShortcutBar.ACTION_MENU))
	owner.stream_manager.offer = {"port": 1}
	assert(bar._is_usable(ScreenShortcutBar.ACTION_MIC))
	owner.free()
## A screen freed while its controls showed is forgotten at the next frame.
func _test_freed_screen_forgotten() -> void:
	var shortcuts := ScreenShortcutBar.new(Node3D.new())
	var screen := VRScreen.new()
	shortcuts.reveal_controls(screen)
	shortcuts.reveal_browser(screen)
	screen.free()
	shortcuts.begin_pointer_frame(0.01)
	assert(shortcuts.revealed_screen == null and shortcuts.pointed_screen == null and shortcuts.browser_screen == null)
	assert(not shortcuts.controls_are_revealed(null))
