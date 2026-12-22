extends SceneTree

## Writes the compact controller models the Quest build ships
## (models/controller_models/), from the full Meta Quest Touch Plus FBX
## models in models/controllers/, which the Android export leaves out.
##
## Each side keeps only its controller mesh, without the skeleton (the models
## are drawn still), and its base colour at 1024 px.
##
##   $NIGHTFALL_GODOT_EDITOR --headless --path . -s tools/export_controller_models.gd

const OUT := "res://models/controller_models"
const UNIT_SCALE := 0.01

func _init() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(OUT))
	for side in ["left", "right"]:
		var cap := "Left" if side == "left" else "Right"
		var scene: PackedScene = load("res://models/controllers/MetaQuestTouchPlus_%s.fbx" % cap)
		var root := scene.instantiate()
		var source := _find_controller_mesh(root)
		if source == null:
			push_error("No controller mesh in the %s model" % side)
			quit(1)
			return
		var mesh := ArrayMesh.new()
		for i in source.mesh.get_surface_count():
			var arrays: Array = source.mesh.surface_get_arrays(i)
			arrays[Mesh.ARRAY_BONES] = null
			arrays[Mesh.ARRAY_WEIGHTS] = null
			# The FBX is in centimetres, scaled by its RootNode2. Its skin is
			# the identity at rest, so only that scale is baked in.
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			for v in vertices.size():
				vertices[v] *= UNIT_SCALE
			arrays[Mesh.ARRAY_VERTEX] = vertices
			mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		var path := "%s/touch_plus_%s.res" % [OUT, side]
		var err := ResourceSaver.save(mesh, path, ResourceSaver.FLAG_COMPRESS)
		print("%s: %d vertices, %s" % [path, mesh.surface_get_array_len(0), error_string(err)])
		root.free()
		var texture_name := "Left" if side == "left" else "right"
		var image := Image.load_from_file(ProjectSettings.globalize_path(
			"res://models/controllers/textures/MetaQuestTouchPlus_%s_BaseColor.png" % texture_name))
		image.resize(1024, 1024, Image.INTERPOLATE_LANCZOS)
		var png := "%s/touch_plus_%s.png" % [OUT, side]
		print("%s: %s" % [png, error_string(image.save_png(ProjectSettings.globalize_path(png)))])
	quit()

func _find_controller_mesh(node: Node) -> MeshInstance3D:
	if node is MeshInstance3D and String(node.name).begins_with("oculus_controller"):
		return node
	for child in node.get_children():
		var found := _find_controller_mesh(child)
		if found:
			return found
	return null
