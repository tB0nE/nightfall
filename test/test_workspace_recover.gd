extends SceneTree

# After waking or the headset relocating, the primary screen comes back in
# front of the viewer if it ended up out of view, far off or turned away.

## A screen at `pos` facing the point `toward` (its +Z faces the viewer).
func _screen(pos: Vector3, toward: Vector3) -> Transform3D:
	var back := toward - pos
	return Transform3D(Basis(Vector3.UP, atan2(back.x, back.z)), pos)

func _init():
	var camera := Transform3D(Basis.IDENTITY, Vector3(0, 1.6, 0))  # looking down -Z
	var ahead := _screen(Vector3(0, 1.5, -2), camera.origin)
	# In view, facing, at its usual distance: left alone.
	assert(WorkspaceStability.restore_delta(ahead, camera, 2.0, true) == Transform3D.IDENTITY)
	# Without a usual distance, distance alone doesn't move it.
	var far := _screen(Vector3(0, 1.5, -5), camera.origin)
	assert(WorkspaceStability.restore_delta(far, camera, 0.0, true) == Transform3D.IDENTITY)
	# 5 m away when it was 2 m: back to 2 m, straight ahead, height kept.
	var moved := WorkspaceStability.restore_delta(far, camera, 2.0, true) * far
	assert(moved.origin.is_equal_approx(Vector3(0, 1.5, -2)))
	# A little further than usual is left alone.
	assert(not WorkspaceStability.too_far(2.8, 2.0))
	assert(WorkspaceStability.too_far(3.1, 2.0))
	assert(WorkspaceStability.too_far(4.6, 3.0) and not WorkspaceStability.too_far(4.4, 3.0))
	# Ahead but turned to face sideways: turned back only when facing is checked.
	var sideways := Transform3D(Basis(Vector3.UP, PI / 2), Vector3(0, 1.5, -2))
	assert(WorkspaceStability.restore_delta(sideways, camera) == Transform3D.IDENTITY)
	var fixed := WorkspaceStability.restore_delta(sideways, camera, 2.0, true) * sideways
	assert(fixed.origin.is_equal_approx(Vector3(0, 1.5, -2)))
	assert(fixed.basis.z.is_equal_approx(Vector3(0, 0, 1)))
	# Behind the viewer: brought round in front, keeping its distance.
	var behind := _screen(Vector3(0, 1.5, 2), camera.origin)
	var round := WorkspaceStability.restore_delta(behind, camera) * behind
	assert(round.origin.is_equal_approx(Vector3(0, 1.5, -2)))
	assert(round.basis.z.is_equal_approx(Vector3(0, 0, 1)))
	print("All workspace_recover tests passed")
	quit()
