class_name WorkspaceFollow
extends RefCounted

## Pin for desktop streams: the screens, menu and keyboard follow the viewer as
## they walk, as the PC VR pin keeps the desktop with them in a game. They keep
## their distance and direction from the viewer; turning the head only drags
## them round past a dead zone, so a glance aside leaves them in place.
## Pinning them into the room instead is planned for later.

## Head turns within this of the workspace's direction leave it where it is.
const YAW_DEAD_ZONE := deg_to_rad(35.0)
## Once turning, the workspace catches up until it is this close behind.
const YAW_SETTLE := deg_to_rad(5.0)
## How quickly the workspace catches up (1/s): position, then turning.
const POSITION_RATE := 10.0
const YAW_RATE := 4.0

var main
var pinned := false
## Where the workspace is anchored: the viewer's head position and the
## direction the workspace faces round it. Moving the anchor moves everything.
var _anchor := Transform3D()
var _yaw := 0.0
var _turning := false

func _init(owner) -> void:
	main = owner

func toggle() -> void:
	if pinned: unpin("pin button")
	else: pin()

func pin() -> void:
	if pinned or not main.is_xr_active or not is_instance_valid(main.xr_camera): return
	_yaw = head_yaw(main.xr_camera.global_transform)
	_anchor = anchor(main.xr_camera.global_position, _yaw)
	_turning = false
	pinned = true
	main._log("[PIN] Screens follow the viewer")
	main.composition_toast.show("Screens follow you", main.xr_camera, 1.5)

func unpin(reason: String) -> void:
	if not pinned: return
	pinned = false
	main._log("[PIN] Screens stay where they are (%s)" % reason)
	if main.state_manager: main.state_manager.save_state()
	if reason == "pin button": main.composition_toast.show("Screens stay here", main.xr_camera, 1.5)

func process(delta: float) -> void:
	if not pinned: return
	if not main.is_streaming:
		unpin("stream ended")
		return
	if not main.is_xr_active or not is_instance_valid(main.xr_camera): return
	# A 3D room holds its screens in place; following would fight it.
	if main.environment_manager and main.environment_manager.is_holding_screen():
		unpin("a room holds the screens")
		return
	var head: Transform3D = main.xr_camera.global_transform
	# While a screen is being moved by hand, follow without moving anything, so
	# the new place is kept relative to the viewer when it's let go.
	if main.grabbed_node != null or main.grabbed_corner_idx >= 0:
		_yaw = head_yaw(head)
		_anchor = anchor(head.origin, _yaw)
		return
	var step := follow_step(_anchor.origin, _yaw, _turning, head.origin, head_yaw(head), delta)
	_turning = step.turning
	_yaw = step.yaw
	var target := anchor(step.position, _yaw)
	var moved := target * _anchor.affine_inverse()
	_anchor = target
	if moved.is_equal_approx(Transform3D()): return
	_move(moved)

## Where the workspace's anchor goes this frame: towards the head, and round
## towards where the head faces once it turned past the dead zone.
static func follow_step(position: Vector3, yaw: float, turning: bool, head_position: Vector3,
		head_yaw_now: float, delta: float) -> Dictionary:
	var pos_t := 1.0 - exp(-POSITION_RATE * delta)
	var off := angle_difference(yaw, head_yaw_now)
	if absf(off) > YAW_DEAD_ZONE: turning = true
	elif absf(off) < YAW_SETTLE: turning = false
	if turning: yaw += off * (1.0 - exp(-YAW_RATE * delta))
	return {"position": position.lerp(head_position, pos_t), "yaw": wrapf(yaw, -PI, PI), "turning": turning}

static func head_yaw(head: Transform3D) -> float:
	var forward := -head.basis.z
	forward.y = 0.0
	if forward.length_squared() < 0.0001: forward = Vector3.FORWARD
	return atan2(-forward.x, -forward.z)

static func anchor(position: Vector3, yaw: float) -> Transform3D:
	return Transform3D(Basis(Vector3.UP, yaw), position)

## Moves the screens, menu and keyboard rigidly, as a grab does each frame:
## no saving and no cancelled pointer interactions, so it can run every frame.
func _move(moved: Transform3D) -> void:
	var nodes: Array = []
	nodes.append_array(main.screens)
	for panel in [main.ui_panel_3d, main.virtual_keyboard]:
		if is_instance_valid(panel): nodes.append(panel)
	for node in nodes:
		if not is_instance_valid(node): continue
		var inherited := false
		for other in nodes:
			if other != node and is_instance_valid(other) and other.is_ancestor_of(node):
				inherited = true
		if not inherited: node.global_transform = moved * node.global_transform
	if main.comp and main.comp.in_use: main.comp.update_cylinder_params()
	main._sync_composition_panels()
