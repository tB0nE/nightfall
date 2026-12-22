class_name ReachLimit
extends RefCounted

## How far a screen or panel may be from the viewer. The controller rays reach
## 10 m (main.tscn), so anything within this can always be grabbed and pulled
## back; 5 m also keeps it comfortable to aim at.

const MAX_DISTANCE := 5.0

## `position`, moved straight towards `viewer` if it's further than `max_distance`.
static func clamp_position(position: Vector3, viewer: Vector3, max_distance: float = MAX_DISTANCE) -> Vector3:
	var offset := position - viewer
	if offset.length() <= max_distance:
		return position
	return viewer + offset.normalized() * max_distance

## Pulls `node` back within reach of `viewer`. True when it had to move.
static func pull_in(node: Node3D, viewer: Vector3, max_distance: float = MAX_DISTANCE) -> bool:
	var clamped := clamp_position(node.global_position, viewer, max_distance)
	if clamped.is_equal_approx(node.global_position):
		return false
	node.global_position = clamped
	return true
