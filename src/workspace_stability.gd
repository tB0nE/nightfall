class_name WorkspaceStability
extends RefCounted

var main: Node3D

## Origin changes waiting to be checked against where the head turns out to be,
## combined into one (previous-from-new, tracking space, unscaled).
var _pending := Transform3D.IDENTITY
var _has_pending := false
var _pending_since := 0
## The head's last tracked pose before the pending change.
var _head_before := Transform3D.IDENTITY
var _has_head_before := false
## Time for the runtime to give poses in its new origin.
const SETTLE_MSEC := 250
## How much better "nothing moved" must fit before a change is ignored, metres.
const FALSE_CHANGE_MARGIN := 0.5
## Waking can also move the origin with no event at all: the Quest re-centres
## its boundary on the headset as it's put back on (#121). Tracking resumes
## about two seconds after the app does, so look then.
const WAKE_CHECK_MSEC := 3000
var _wake_check_at := 0

func _init(owner: Node3D):
	main = owner

## OpenXR gives the NEW natural origin in the OLD coordinate system.
## Convert scene poses in the opposite direction, preserving their physical location.
static func correction(previous_from_new: Transform3D, world_from_tracking: Transform3D) -> Transform3D:
	return world_from_tracking * previous_from_new.affine_inverse() * world_from_tracking.affine_inverse()

## Whether the runtime's origin really moved. Waking the headset can report a
## jump of metres after which tracking carries on in the old origin (#121);
## following it throws the screens away. A real change makes the head jump by
## the same amount, so compare where each case puts the head with where it is.
static func origin_change_is_real(previous_from_new: Transform3D, before: Transform3D, after: Transform3D) -> bool:
	var if_moved := _pose_gap(previous_from_new.affine_inverse() * before, after)
	var if_not := _pose_gap(before, after)
	return if_not + FALSE_CHANGE_MARGIN >= if_moved

## Distance plus half a metre per radian of turn.
static func _pose_gap(a: Transform3D, b: Transform3D) -> float:
	var turn := absf(wrapf(a.basis.get_euler().y - b.basis.get_euler().y, -PI, PI))
	return a.origin.distance_to(b.origin) + 0.5 * turn

## The head's raw pose in tracking space, or null while it isn't tracked.
func _head_pose() -> Variant:
	var head := XRServer.get_tracker(&"head") as XRPositionalTracker
	var pose: XRPose = head.get_pose(&"default") if head else null
	if pose == null or not pose.has_tracking_data:
		return null
	return pose.transform

func process() -> void:
	if not main.is_xr_active or not main.native_xr_renderer:
		return
	var renderer = main.native_xr_renderer.renderer
	if renderer == null or not renderer.has_method("consume_reference_space_changes"):
		return
	var interface = XRServer.find_interface("OpenXR")
	var mode: int = interface.get_play_area_mode() if interface else -1
	var space := "stage" if mode == XRInterface.XR_PLAY_AREA_STAGE else "local" if mode == XRInterface.XR_PLAY_AREA_SITTING else "local_floor"
	for change in renderer.consume_reference_space_changes():
		if main._startup_reposition >= 0: continue
		if change.get("space", "") != space:
			continue
		if not change.get("valid", false):
			main._log("[PLACEMENT] Runtime lost the old tracking origin; exact room placement cannot be restored (space=%s)" % space)
			continue
		var previous_from_new: Transform3D = change["previous_from_new"]
		if not previous_from_new.is_finite():
			main._log("[PLACEMENT] Ignored non-finite runtime origin change")
			continue
		_pending = _pending * previous_from_new
		_has_pending = true
		_pending_since = Time.get_ticks_msec()
		main._log("[PLACEMENT] Runtime reports a tracking-origin change: %s" % previous_from_new)
	var head = _head_pose()
	if _wake_check_at > 0 and Time.get_ticks_msec() >= _wake_check_at and head != null \
			and not _has_pending and main.get("grabbed_node") == null:
		_wake_check_at = 0
		bring_into_view("woke", "The screens were out of view after waking; turned them to face the viewer")
	if _has_pending:
		# Until the pose updates it's the one from before the headset slept.
		if head != null and Time.get_ticks_msec() - _pending_since >= SETTLE_MSEC \
				and not (_has_head_before and head == _head_before):
			_settle_pending(head)
	elif head != null:
		_head_before = head
		_has_head_before = true

func _settle_pending(head: Transform3D) -> void:
	var change := _pending
	_pending = Transform3D.IDENTITY
	_has_pending = false
	var before := _head_before
	var known := _has_head_before
	_head_before = head
	_has_head_before = true
	if known and not origin_change_is_real(change, before, head):
		main._log("[PLACEMENT] Ignored the origin change: the head went from %s to %s" % [before, head])
		return
	change.origin *= XRServer.world_scale
	var frame: Transform3D = main.xr_origin.global_transform * XRServer.get_reference_frame()
	move_workspace(correction(change, frame), "tracking origin changed")
	main._log("[PLACEMENT] Preserved workspace across the origin change: the head went from %s to %s" % [before, head])

## Where Reset puts the primary screen: straight ahead, as at startup.
const RESET_DISTANCE := 2.16

## The move that puts `primary` RESET_DISTANCE in front of `camera`, facing it
## and upright. The other screens turn with it, so the arrangement is kept.
static func reset_delta(primary: Transform3D, camera: Transform3D) -> Transform3D:
	var forward := -camera.basis.z
	forward.y = 0.0
	if forward.length_squared() < 0.0001:
		forward = Vector3.FORWARD
	forward = forward.normalized()
	var target := Transform3D(Basis(Vector3.UP, atan2(-forward.x, -forward.z)), camera.origin + forward * RESET_DISTANCE)
	return target * primary.orthonormalized().affine_inverse()

## A restored layout further round than this from where the viewer looks is
## turned to face them.
const RESTORE_MAX_ANGLE := deg_to_rad(70.0)

## The move that brings a restored `primary` round to straight ahead of
## `camera`, facing it, keeping its distance, height and tilt. Identity when it
## already is roughly ahead, or is overhead or underfoot.
static func restore_delta(primary: Transform3D, camera: Transform3D) -> Transform3D:
	var forward := -camera.basis.z
	forward.y = 0.0
	var flat := primary.origin - camera.origin
	flat.y = 0.0
	if forward.length_squared() < 0.0001 or flat.length() < 0.5:
		return Transform3D.IDENTITY
	forward = forward.normalized()
	if forward.angle_to(flat) <= RESTORE_MAX_ANGLE:
		return Transform3D.IDENTITY
	var ahead := camera.origin + forward * maxf(flat.length(), 1.0)
	ahead.y = primary.origin.y
	var target := Transform3D(Basis(Vector3.UP, atan2(-forward.x, -forward.z)), ahead)
	var current := Transform3D(Basis(Vector3.UP, primary.basis.get_euler().y), primary.origin)
	return target * current.affine_inverse()

## Saved placements are in room coordinates, so starting the app while facing
## another way put the screens behind the viewer (#121).
## Called when the app resumes.
func note_resumed() -> void:
	_wake_check_at = Time.get_ticks_msec() + WAKE_CHECK_MSEC

func bring_restored_into_view() -> void:
	# Not saved: the rest of the layout is still loading.
	bring_into_view("layout restored", "The saved layout was out of view; turned it to face the viewer", false)

func bring_into_view(reason: String, message: String, save := true) -> void:
	if not main.is_xr_active or main._startup_reposition >= 0 or not is_instance_valid(main.xr_camera):
		return
	var primary: VRScreen = main.primary_screen if main.primary_screen else main.screen_mesh
	if primary == null:
		return
	var delta := restore_delta(primary.global_transform, main.xr_camera.global_transform)
	if delta == Transform3D.IDENTITY:
		return
	move_workspace(delta, reason, save)
	main._log("[PLACEMENT] " + message)

## Hold left ☰ (#121): the screens back in front of the viewer, as arranged and
## within reach, with the menu and keyboard at their usual places by them.
func reset_to_viewer() -> void:
	if not main.is_xr_active or not is_instance_valid(main.xr_camera):
		return
	var primary: VRScreen = main.primary_screen if main.primary_screen else main.screen_mesh
	if primary == null:
		return
	move_workspace(reset_delta(primary.global_transform, main.xr_camera.global_transform), "workspace reset")
	if main.state_manager:
		for screen in main.screens:
			main.state_manager.keep_in_reach(screen)
			screen.apply_curvature()
		main.state_manager.save_state()
	main._ui_has_saved_offset = false
	main._set_ui_position()
	if is_instance_valid(main.virtual_keyboard):
		main.virtual_keyboard.reset_position()
		if main.virtual_keyboard.visible:
			main.virtual_keyboard._place_default()
			main.virtual_keyboard._save_offset()
	main._sync_composition_panels()
	main._log("[PLACEMENT] Workspace reset in front of the viewer")
	main.composition_toast.show("Screens reset", main.xr_camera, 1.5)

## Where the primary screen is from the viewer, for logs: on waking, so a
## screen that moved while the headset slept shows up (#121).
func log_primary(reason: String) -> void:
	var primary: VRScreen = main.primary_screen if main.primary_screen else main.screen_mesh
	if primary == null or not is_instance_valid(main.xr_camera):
		return
	var offset: Vector3 = primary.global_position - main.xr_camera.global_position
	main._log("[PLACEMENT] %s: primary %.2f m from the viewer at %s, yaw %.0f deg" % [
		reason, offset.length(), str(primary.global_position), rad_to_deg(primary.global_rotation.y)])

## Moves every screen, the menu, the keyboard and the remembered placements of
## absent monitors by `delta` (world space), keeping them where they are to each
## other.
func move_workspace(delta: Transform3D, reason: String, save := true) -> void:
	# Not main.screens.duplicate(): that array is typed, and refuses the panels.
	var nodes: Array = []
	nodes.append_array(main.screens)
	for panel in [main.ui_panel_3d, main.virtual_keyboard]:
		if is_instance_valid(panel): nodes.append(panel)
	# Skip descendants of moved nodes: they inherit the same correction.
	for node in nodes:
		if not is_instance_valid(node): continue
		var inherited := false
		for other in nodes:
			if other != node and is_instance_valid(other) and other.is_ancestor_of(node):
				inherited = true
		if not inherited: node.global_transform = delta * node.global_transform
	for screen in main.screens:
		screen.apply_curvature()
	if main.comp.in_use: main.comp.update_cylinder_params()
	# Placements for temporarily absent monitors use the same scene frame.
	if main.state_manager:
		var local_delta: Transform3D = main.global_transform.affine_inverse() * delta * main.global_transform
		for placement in main.state_manager.remembered_placements.values():
			var p: Array = placement.get("pos", [0, 0, 0])
			var r: Array = placement.get("rot", [0, 0, 0])
			var t := local_delta * Transform3D(Basis.from_euler(Vector3(r[0], r[1], r[2])), Vector3(p[0], p[1], p[2]))
			placement["pos"] = [t.origin.x, t.origin.y, t.origin.z]
			var angles := t.basis.get_euler()
			placement["rot"] = [angles.x, angles.y, angles.z]
		if save: main.state_manager.save_state()
	if main.xr_interaction: main.xr_interaction.cancel_transient_interactions(reason)
	main._sync_composition_panels()
