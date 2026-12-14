extends SceneTree

## Screens and panels stay within the controller rays' reach.

func _init():
	var viewer := Vector3(0, 1.6, 0)
	# Within reach: unchanged.
	var near := Vector3(0, 1.6, -3)
	assert(ReachLimit.clamp_position(near, viewer) == near)
	# Too far: pulled straight back along the same direction.
	var far := Vector3(30, 1.6, -40)
	var clamped := ReachLimit.clamp_position(far, viewer)
	assert(is_equal_approx(clamped.distance_to(viewer), ReachLimit.MAX_DISTANCE))
	assert((clamped - viewer).normalized().is_equal_approx((far - viewer).normalized()))
	# Inside the rays' 10 m (main.tscn), with room for a screen's size.
	assert(ReachLimit.MAX_DISTANCE <= 5.0)
	assert(ScreenPlacementController.MAX_RADIUS <= ReachLimit.MAX_DISTANCE)

	# Reset (#121): the primary lands 2.16 m in front of the viewer, facing them,
	# and the other screens keep where they are to it.
	var camera := Transform3D(Basis(Vector3.UP, deg_to_rad(90.0)), Vector3(1, 1.6, 2))  # looking along -X
	var primary := Transform3D(Basis(Vector3.UP, deg_to_rad(30.0)), Vector3(20, 3, -15))
	var beside := primary * Transform3D(Basis(), Vector3(2, 0, 0))
	var delta := WorkspaceStability.reset_delta(primary, camera)
	var moved := delta * primary
	assert(moved.origin.is_equal_approx(Vector3(1 - WorkspaceStability.RESET_DISTANCE, 1.6, 2)))
	assert(is_equal_approx(moved.basis.get_euler().y, deg_to_rad(90.0)))
	assert(is_equal_approx((delta * beside).origin.distance_to(moved.origin), 2.0))
	# High up and tilted down towards the viewer: upright again after a reset.
	var tilted := Transform3D(Basis.from_euler(Vector3(deg_to_rad(50.0), deg_to_rad(30.0), deg_to_rad(5.0))).scaled(Vector3.ONE * 1.5), Vector3(0, 4, -2))
	var levelled := WorkspaceStability.reset_delta(tilted, camera) * tilted
	assert(levelled.origin.is_equal_approx(moved.origin))
	assert(levelled.basis.orthonormalized().is_equal_approx(Basis(Vector3.UP, deg_to_rad(90.0))))

	# A layout saved facing the other way, with a real launch's numbers: it comes
	# round to straight ahead, with its distance and height kept.
	var launch := Transform3D(Basis(Vector3.UP, deg_to_rad(165.0)), Vector3(1.650482, 1.249239, 0.121429))
	var saved := Transform3D(Basis.from_euler(Vector3(0.145816, 0.193272, 0.0)), Vector3(-0.32281, 1.307615, -1.790582))
	var seen := WorkspaceStability.restore_delta(saved, launch) * saved
	var away := seen.origin - launch.origin
	assert(is_equal_approx(seen.origin.y, saved.origin.y))
	assert(absf(wrapf(seen.basis.get_euler().y - deg_to_rad(165.0), -PI, PI)) < 0.001)
	assert(is_equal_approx(seen.basis.get_euler().x, 0.145816))
	assert(Vector2(away.x, away.z).angle_to(Vector2(-launch.basis.z.x, -launch.basis.z.z)) < 0.001)
	assert(is_equal_approx(Vector2(away.x, away.z).length(), Vector2(-0.32281 - 1.650482, -1.790582 - 0.121429).length()))
	# Roughly ahead, or overhead: left where it was saved.
	assert(WorkspaceStability.restore_delta(Transform3D(Basis(), Vector3(1.5, 1.6, -2)), Transform3D(Basis(), Vector3(0, 1.6, 0))) == Transform3D.IDENTITY)
	assert(WorkspaceStability.restore_delta(Transform3D(Basis(), Vector3(0, 3.5, 0.2)), Transform3D(Basis(), Vector3(0, 1.6, 0))) == Transform3D.IDENTITY)

	# An origin change is followed only if the head jumped with it. These are
	# the numbers from a headset woken in the same chair (#121).
	var jump := Transform3D(Basis(Vector3(-0.986274, 0.0, 0.165119), Vector3.UP, Vector3(-0.165119, 0.0, -0.986274)), Vector3(3.855288, 0.293345, -2.566745))
	var asleep := Transform3D(Basis(Vector3.UP, deg_to_rad(10.0)), Vector3(-0.4, 1.2, -0.2))
	var awake := Transform3D(Basis(Vector3.UP, deg_to_rad(21.6)), Vector3(-0.56, 0.6, -0.51))
	assert(not WorkspaceStability.origin_change_is_real(jump, asleep, awake))
	assert(WorkspaceStability.origin_change_is_real(jump, asleep, jump.affine_inverse() * awake))
	# Turning on the spot: the direction decides.
	var turn := Transform3D(Basis(Vector3.UP, PI), Vector3.ZERO)
	assert(not WorkspaceStability.origin_change_is_real(turn, Transform3D.IDENTITY, Transform3D.IDENTITY))
	assert(WorkspaceStability.origin_change_is_real(turn, Transform3D.IDENTITY, turn))
	# Small corrections are always followed.
	assert(WorkspaceStability.origin_change_is_real(Transform3D(Basis(), Vector3(0.1, 0, 0)), asleep, asleep))

	print("All reach limit tests passed")
	quit()
