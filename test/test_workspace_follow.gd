extends SceneTree

## Pin on a desktop stream: the workspace follows the viewer as they walk.

class Toast extends RefCounted:
	var last := ""
	func show(text: String, _camera, _seconds := 4.0) -> void: last = text

class FollowOwner extends Node3D:
	var is_streaming := true
	var is_xr_active := true
	var xr_camera := Node3D.new()
	var screens: Array = []
	var ui_panel_3d: Node3D = null
	var virtual_keyboard: Node3D = null
	var grabbed_node: Node3D = null
	var grabbed_corner_idx := -1
	var comp = null
	var state_manager = null
	var environment_manager = null
	var pcvr_handover = null
	var primary_screen: VRScreen = null
	var workspace_follow: WorkspaceFollow
	var composition_toast := Toast.new()
	func _log(_text: String) -> void: pass
	func _sync_composition_panels() -> void: pass

func _initialize():
	# The root joins the tree after _initialize starts; the tests need global transforms.
	await process_frame
	_test_dead_zone()
	_test_walking_carries_the_screen()
	_test_pin_button()
	print("Workspace follow tests passed")
	quit()

## Glancing aside leaves the workspace; turning further brings it round, and it
## settles just behind where the head faces.
func _test_dead_zone() -> void:
	var step := WorkspaceFollow.follow_step(Vector3.ZERO, 0.0, false, Vector3.ZERO, deg_to_rad(30.0), 0.1)
	assert(not step.turning and is_zero_approx(step.yaw))
	var yaw := 0.0
	var turning := false
	for i in 200:
		step = WorkspaceFollow.follow_step(Vector3.ZERO, yaw, turning, Vector3.ZERO, deg_to_rad(90.0), 1.0 / 72.0)
		yaw = step.yaw
		turning = step.turning
	assert(absf(yaw - deg_to_rad(90.0)) < WorkspaceFollow.YAW_SETTLE and not turning)
	# Across the ±180° seam it turns the short way.
	step = WorkspaceFollow.follow_step(Vector3.ZERO, deg_to_rad(170.0), true, Vector3.ZERO, deg_to_rad(-170.0), 0.1)
	assert(step.yaw > deg_to_rad(170.0) or step.yaw < deg_to_rad(-170.0))

## Walking two metres forward brings the screen along at the same distance.
func _test_walking_carries_the_screen() -> void:
	var owner := FollowOwner.new()
	root.add_child(owner)
	var screen := Node3D.new()
	owner.add_child(screen)
	owner.add_child(owner.xr_camera)
	screen.position = Vector3(0, 1.5, -2)
	owner.xr_camera.position = Vector3(0, 1.6, 0)
	owner.screens = [screen]
	var follow := WorkspaceFollow.new(owner)
	follow.pin()
	assert(follow.pinned)
	for i in 144:
		owner.xr_camera.position = Vector3(0, 1.6, -2.0 * minf(1.0, i / 72.0))
		follow.process(1.0 / 72.0)
	var offset := screen.global_position - owner.xr_camera.global_position
	assert(offset.distance_to(Vector3(0, -0.1, -2)) < 0.02)
	# Held by hand: it stays put, and keeps its new place relative to the viewer.
	owner.grabbed_node = screen
	owner.xr_camera.position.x = 1.0
	follow.process(1.0 / 72.0)
	assert(is_equal_approx(screen.global_position.x, 0.0))
	owner.grabbed_node = null
	owner.xr_camera.position.x = 2.0
	for i in 144: follow.process(1.0 / 72.0)
	assert(absf(screen.global_position.x - 1.0) < 0.02)
	# The stream ending unpins.
	owner.is_streaming = false
	follow.process(1.0 / 72.0)
	assert(not follow.pinned)
	owner.free()

## The pin button pins the screens on a desktop stream, and shows as on.
func _test_pin_button() -> void:
	var owner := FollowOwner.new()
	root.add_child(owner)
	owner.add_child(owner.xr_camera)
	owner.workspace_follow = WorkspaceFollow.new(owner)
	var bar := ScreenShortcutBar.new(owner)
	assert(bar.action_available(ScreenShortcutBar.ACTION_PIN))
	assert(not bar._is_active(ScreenShortcutBar.ACTION_PIN))
	bar.invoke(ScreenShortcutBar.ACTION_PIN)
	assert(owner.workspace_follow.pinned and bar._is_active(ScreenShortcutBar.ACTION_PIN))
	assert(owner.composition_toast.last == "Screens follow you")
	bar.invoke(ScreenShortcutBar.ACTION_PIN)
	assert(not owner.workspace_follow.pinned)
	owner.is_streaming = false
	assert(not bar.action_available(ScreenShortcutBar.ACTION_PIN))
	owner.free()
