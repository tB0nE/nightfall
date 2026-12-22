extends SceneTree

func _init():
	# Black, three particle backgrounds, the Red Room, then the user's own rooms.
	var particles := 3
	assert(EnvironmentManager.room_for_background(0, particles) == &"")
	assert(EnvironmentManager.room_for_background(3, particles) == &"")
	assert(EnvironmentManager.room_for_background(4, particles) == EnvironmentManager.RED_ROOM)
	assert(EnvironmentManager.room_for_background(5, particles) == EnvironmentManager.CUSTOM)
	assert(EnvironmentManager.room_for_background(7, particles) == EnvironmentManager.CUSTOM)
	var main_node = load("res://main.gd").new()
	var labels: Array = main_node.background_labels
	main_node.free()
	# Imported rooms are added by name after these.
	assert(labels.size() == particles + 2 and labels[4] == "Red Room")
	assert(ResourceLoader.exists(EnvironmentManager.RED_ROOM_SCENE), "the Red Room is bundled")
	assert(SettingsController.next_background(4, 5) == 0)
	assert(SettingsController.next_background(5, 7) == 6)

	_test_room_library()
	_test_room_name_keys()
	_test_stick_turn()

	# Without an XR session nothing changes, and the screen isn't held.
	var manager := EnvironmentManager.new(Node3D.new())
	manager.main.set("is_xr_active", false)
	assert(not manager.is_holding_screen())
	manager.main.free()

	_test_custom_room()
	_test_room_markers()
	_test_room_template()
	_test_red_room_asset()
	_test_patch_colors()

# Nodes are only inside the tree once the main loop has run a frame.
func _initialize() -> void:
	await process_frame
	_test_recenter()
	_test_room_motion()
	_test_room_sounds()
	print("All environments tests passed")
	quit()

# A .glb written by Godot loads back with its triangles counted and bounds
# measured, so it can be stood on the floor.
func _test_custom_room() -> void:
	assert(EnvironmentManager.load_custom_room("user://no_such_room.glb").has("error"))
	var root := Node3D.new()
	root.name = "Room"
	var floor := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3(4, 2, 6)
	floor.mesh = box
	floor.position = Vector3(1, 3, 0)
	root.add_child(floor)
	floor.owner = root
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	assert(document.append_from_scene(root, state) == OK)
	var path := "user://test_room.glb"
	assert(document.write_to_filesystem(state, path) == OK)
	root.free()

	var loaded := EnvironmentManager.load_custom_room(path)
	assert(not loaded.has("error"), str(loaded.get("error", "")))
	assert(loaded.triangles == 12, "a box has 12 triangles, got %d" % loaded.triangles)
	var bounds: AABB = loaded.bounds
	assert(bounds.position.is_equal_approx(Vector3(-1, 2, -3)) and bounds.size.is_equal_approx(Vector3(4, 2, 6)))
	loaded.node.free()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

	var not_glb := FileAccess.open("user://not_a_room.glb", FileAccess.WRITE)
	not_glb.store_string("hello")
	not_glb.close()
	assert(EnvironmentManager.load_custom_room("user://not_a_room.glb").has("error"))
	DirAccess.remove_absolute(ProjectSettings.globalize_path("user://not_a_room.glb"))

func _stub(source: String) -> Object:
	var script := GDScript.new()
	script.source_code = source
	assert(script.reload() == OK)
	return script.new()

# The centre button turns a room with a seat, and its wall screen, to the new view.
func _test_recenter() -> void:
	var main_node: Node3D = _stub("extends Node3D\nvar xr_origin: Node3D\nvar xr_camera: Node3D\nvar primary_screen: Node3D\nvar comp = null\nvar is_xr_active := true\nfunc _log(_m): pass\n")
	get_root().add_child(main_node)
	main_node.xr_origin = Node3D.new()
	main_node.add_child(main_node.xr_origin)
	main_node.xr_camera = Node3D.new()
	main_node.xr_origin.add_child(main_node.xr_camera)
	main_node.primary_screen = _stub("extends Node3D\nvar mesh_size := Vector2(2.24, 1.26)\nvar curvature := 2\nvar surface := 1\nvar room_held := true\nvar placement_radius := 0.0\nfunc apply_curvature(): pass\n")
	main_node.add_child(main_node.primary_screen)
	var manager := EnvironmentManager.new(main_node)
	manager.room = EnvironmentManager.RED_ROOM
	manager._eye_anchored = true
	manager.room_root = Node3D.new()
	main_node.xr_origin.add_child(manager.room_root)
	var ahead := 5.0
	var wide := 6.0
	manager._placements = [{"position": Vector3(0, 0.3, -ahead), "width": wide, "height": 0.0,
		"facing": null, "radius": 0.0, "surfaces": []}]
	manager._held[main_node.primary_screen] = {"transform": Transform3D(), "size": Vector2(2.24, 1.26), "curvature": 2, "surface": 1}

	main_node.xr_camera.global_position = Vector3(1, 1.6, 0)
	main_node.xr_camera.rotation.y = PI / 2  # looking along -X
	manager.recenter()
	assert(manager.room_root.global_transform.origin.is_equal_approx(Vector3(1, 1.6, 0)))
	# The wall screen is ahead of the new view, facing it, at eye level or so.
	var screen: Vector3 = main_node.primary_screen.global_position
	assert(is_equal_approx(screen.x, 1 - ahead) and is_equal_approx(screen.z, 0.0), str(screen))
	assert(manager.is_holding_screen())
	assert(main_node.primary_screen.curvature == 0, "held screens are flat")
	# It faces the viewer and keeps the stream's shape at the wall's width.
	assert(main_node.primary_screen.mesh_size.is_equal_approx(Vector2(wide, wide * 1.26 / 2.24)))
	var facing: Vector3 = main_node.primary_screen.global_transform.basis.z
	assert(facing.is_equal_approx(Vector3(1, 0, 0)), str(facing))
	# The picture changes shape (Crop finds 21:9 bars): the app reshapes the
	# screen, and the room keeps that shape in the slot instead of stretching
	# it back.
	main_node.primary_screen.mesh_size = Vector2(wide, wide / 2.4)
	manager._placements[0].height = 3.0
	manager.process(0.0)
	assert(main_node.primary_screen.mesh_size.is_equal_approx(Vector2(wide, wide / 2.4)), str(main_node.primary_screen.mesh_size))
	# Back to 16:9, now taller than the 3 m slot: as large as fits, still 16:9.
	main_node.primary_screen.mesh_size = Vector2(4.0, 2.25)
	manager.process(0.0)
	var fitted: Vector2 = main_node.primary_screen.mesh_size
	assert(is_equal_approx(fitted.y, 3.0) and is_equal_approx(fitted.x / fitted.y, 16.0 / 9.0), str(fitted))
	manager._placements[0].height = 0.0
	manager.process(0.0)
	# Dragging the held screen turns the room about the eyes: same distance
	# and height, new bearing.
	var before: Vector3 = main_node.primary_screen.global_position
	var pivot: Vector3 = manager.room_root.global_position
	var aside := pivot + Vector3(0, 5, -ahead)  # straight ahead along -Z, any height
	manager.turn_to(main_node.primary_screen, aside)
	var after: Vector3 = main_node.primary_screen.global_position
	assert(is_equal_approx(after.y, before.y), "height kept")
	assert(is_equal_approx((after - pivot).length(), (before - pivot).length()), "distance kept")
	assert(is_equal_approx(after.x, pivot.x) and after.z < pivot.z, str(after))
	# Only while the room holds screens, the pointer reaches past the far one.
	var ray := RayCast3D.new()
	ray.target_position = Vector3(0, 0, -10)
	main_node.xr_origin.add_child(ray)
	manager._extend_rays()
	assert(ray.target_position.z < -(ahead + wide * 0.5), str(ray.target_position))
	# Leaving gives the user's own placement back.
	manager._release_screens()
	assert(ray.target_position.is_equal_approx(Vector3(0, 0, -10)), "rays back to 10 m")
	assert(not manager.is_holding_screen())
	assert(main_node.primary_screen.global_transform.is_equal_approx(Transform3D()))
	# The user's own width, in the picture's shape now.
	assert(main_node.primary_screen.mesh_size.is_equal_approx(Vector2(2.24, 2.24 * 9.0 / 16.0)), str(main_node.primary_screen.mesh_size))
	# Flat while held; its own curve, grid surface and grab bar come back.
	assert(main_node.primary_screen.curvature == 2 and main_node.primary_screen.surface == 1)
	assert(not main_node.primary_screen.room_held)
	main_node.free()

# Viewer and screen markers survive a .glb round trip and place the room so
# the eyes are at the viewer and the first screen is straight ahead.
func _test_room_markers() -> void:
	var root := Node3D.new()
	root.name = "Room"
	var walls := MeshInstance3D.new()
	walls.name = "Walls"
	walls.mesh = BoxMesh.new()
	root.add_child(walls)
	var viewer := Node3D.new()
	viewer.name = "NF_Viewer"
	viewer.position = Vector3(0, 1.2, 0.45)
	root.add_child(viewer)
	# Screen 2 first in the file: order comes from the number.
	var second := Node3D.new()
	second.name = "NF_Screen_2"
	second.position = Vector3(3, 2, 3)
	root.add_child(second)
	var first := MeshInstance3D.new()
	first.name = "NF_Screen_1"
	var quad := QuadMesh.new()
	quad.size = Vector2(5.0, 2.8)
	first.mesh = quad
	first.position = Vector3(0, 2.2, 5.0)
	root.add_child(first)
	for node in root.get_children():
		node.owner = root
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	assert(document.append_from_scene(root, state) == OK)
	var path := "user://test_marker_room.glb"
	assert(document.write_to_filesystem(state, path) == OK)
	root.free()

	var loaded := EnvironmentManager.load_custom_room(path)
	assert(not loaded.has("error"), str(loaded.get("error", "")))
	var markers := EnvironmentManager.find_room_markers(loaded.node)
	assert(markers.viewer != null and (markers.viewer as Vector3).is_equal_approx(Vector3(0, 1.2, 0.45)))
	assert(markers.screens.size() == 2, str(markers.screens))
	var one: Dictionary = markers.screens[0]
	assert(one.position.is_equal_approx(Vector3(0, 2.2, 5.0)), str(one))
	assert(is_equal_approx(one.width, 5.0) and is_equal_approx(one.height, 2.8), str(one))
	var two: Dictionary = markers.screens[1]
	assert(two.position.is_equal_approx(Vector3(3, 2, 3)) and two.width == 0.0)
	assert(markers.surfaces.size() == 1 and String(markers.surfaces[0].name) == "NF_Screen_1")

	# At 0.8 the eyes stay put and the room shrinks around them.
	var small := EnvironmentManager.room_transform(markers.viewer, one.position, 0.8)
	assert((small * (markers.viewer as Vector3)).is_equal_approx(Vector3.ZERO))
	assert(is_equal_approx((small * one.position).length(), 0.8 * (one.position - markers.viewer).length()))
	var placed := EnvironmentManager.room_transform(markers.viewer, one.position)
	assert((placed * (markers.viewer as Vector3)).is_equal_approx(Vector3.ZERO))
	var ahead: Vector3 = placed * one.position
	assert(is_equal_approx(ahead.x, 0.0) and ahead.z < -4.5 and is_equal_approx(ahead.y, 1.0), str(ahead))
	loaded.node.free()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

	# Your Room's old markers: Screen_Centre with a ...VIDEO_TARGET surface.
	var legacy := Node3D.new()
	var centre := Node3D.new()
	centre.name = "Screen_Centre"
	centre.position = Vector3(0, 2, 4)
	legacy.add_child(centre)
	var surface := MeshInstance3D.new()
	surface.name = "Screen_Surface | VIDEO_TARGET"
	var plane := QuadMesh.new()
	plane.size = Vector2(4.0, 2.25)
	surface.mesh = plane
	centre.add_child(surface)
	var eye := Node3D.new()
	eye.name = "Viewer_Eye | front centre"
	legacy.add_child(eye)
	var old := EnvironmentManager.find_room_markers(legacy)
	assert(old.viewer != null and old.screens.size() == 1)
	assert(old.screens[0].position.is_equal_approx(Vector3(0, 2, 4)) and is_equal_approx(old.screens[0].width, 4.0))
	assert(old.surfaces == [surface])
	legacy.free()

# What a room can say about itself (docs/guides/environment-rooms.md): curved
# and angled slots, an empty slot's own size, room light settings, material
# light modes and the sun.
func _test_room_template() -> void:
	var root := Node3D.new()
	var viewer := Node3D.new()
	viewer.name = "NF_Viewer"
	viewer.set_meta("extras", {"nf_ambient": [0.3, 0.25, 0.2], "nf_screen_light": 0.5})
	root.add_child(viewer)
	# Screen 1: an arc of radius 3 m, 1 radian wide, centred straight ahead.
	var arc := PackedVector3Array()
	var indices := PackedInt32Array()
	for j in 9:
		var a := -0.5 + j / 8.0
		arc.append(Vector3(3.0 * sin(a), -0.6, -3.0 * cos(a)))
		arc.append(Vector3(3.0 * sin(a), 0.6, -3.0 * cos(a)))
	for j in 8:
		indices.append_array([j * 2, j * 2 + 2, j * 2 + 1, j * 2 + 1, j * 2 + 2, j * 2 + 3])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = arc
	arrays[Mesh.ARRAY_INDEX] = indices
	var curved_mesh := ArrayMesh.new()
	curved_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var curved := MeshInstance3D.new()
	curved.name = "NF_Screen_1"
	curved.mesh = curved_mesh
	root.add_child(curved)
	# Screen 2: a 4:3 monitor to the right, turned 45 degrees towards the viewer.
	var monitor := MeshInstance3D.new()
	monitor.name = "NF_Screen_2_Right"
	var quad := QuadMesh.new()
	quad.size = Vector2(0.8, 0.6)
	monitor.mesh = quad
	monitor.position = Vector3(1.5, 0, -1.5)
	monitor.rotation.y = -PI / 4.0
	root.add_child(monitor)
	# Screen 3: no mesh, but a curve of its own.
	var bare := Node3D.new()
	bare.name = "NF_Screen_3"
	bare.position = Vector3(-2, 0, -2)
	bare.set_meta("extras", {"nf_curve": 2.0})
	root.add_child(bare)

	var markers := EnvironmentManager.find_room_markers(root)
	assert(markers.settings.ambient.is_equal_approx(Color(0.3, 0.25, 0.2)), str(markers.settings))
	assert(is_equal_approx(markers.settings.screen_light, 0.5))
	assert(markers.screens.size() == 3)
	var one: Dictionary = markers.screens[0]
	assert(absf(one.radius - 3.0) < 0.01, "radius from chord and depth: %s" % one.radius)
	assert(absf(one.width - 3.0) < 0.02, "width is the arc: %s" % one.width)
	assert(one.position.is_equal_approx(Vector3(0, 0, -3)), "centre is the arc's middle: %s" % one.position)
	assert(one.facing.is_equal_approx(Vector3(0, 0, 1)))
	var two: Dictionary = markers.screens[1]
	assert(two.radius == 0.0 and is_equal_approx(two.width, 0.8) and is_equal_approx(two.height, 0.6), str(two))
	assert(two.facing.is_equal_approx(Vector3(-1, 0, 1).normalized()), "faces as modelled: %s" % two.facing)
	var three: Dictionary = markers.screens[2]
	assert(three.facing == null and three.width == 0.0 and is_equal_approx(three.radius, 2.0))
	assert(markers.surfaces.has(curved) and markers.surfaces.has(monitor))

	# 16:9 in a 4:3 slot: full width, bars above and below. 4:3 in a wide slot:
	# full height.
	assert(EnvironmentManager.fit_in_slot(Vector2(1.6, 0.9), 0.8, 0.6).is_equal_approx(Vector2(0.8, 0.45)))
	assert(EnvironmentManager.fit_in_slot(Vector2(1.2, 0.9), 3.2, 1.8).is_equal_approx(Vector2(2.4, 1.8)))
	assert(EnvironmentManager.fit_in_slot(Vector2(1.6, 0.9), 0.0, 0.0).is_equal_approx(Vector2(1.6, 0.9)))

	# Light modes: unlit is baked, nf_light wins, the rest is lit.
	var unlit := StandardMaterial3D.new()
	unlit.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	var tagged := StandardMaterial3D.new()
	tagged.set_meta("extras", {"nf_light": "Static"})
	assert(EnvironmentManager.material_mode(unlit) == &"baked")
	assert(EnvironmentManager.material_mode(tagged) == &"static")
	assert(EnvironmentManager.material_mode(StandardMaterial3D.new()) == &"lit")
	assert(EnvironmentManager.material_mode(unlit, &"lit") == &"lit")
	assert(EnvironmentManager.room_settings({"nf_ambient": 0.1}).ambient.is_equal_approx(Color(0.1, 0.1, 0.1)))
	assert(EnvironmentManager.room_settings({"nf_ambient": "bright"}).is_empty())

	# The first sun becomes the room's sun; every light is removed.
	var sun := DirectionalLight3D.new()
	sun.light_color = Color(1, 0.5, 0.25).linear_to_srgb()
	sun.light_energy = 2.0
	sun.rotation.x = -PI / 2.0  # shining straight down
	root.add_child(sun)
	var lamp := OmniLight3D.new()
	root.add_child(lamp)
	var manager := EnvironmentManager.new(Node3D.new())
	manager._take_sun(root)
	assert(manager._sun_color.is_equal_approx(Vector3(2, 1, 0.5)), str(manager._sun_color))
	assert(manager._sun_direction.is_equal_approx(Vector3.UP), str(manager._sun_direction))
	# Blender writes suns in lux (strength x 683).
	assert(is_equal_approx(EnvironmentManager.sun_strength(1366.0), 2.0))
	assert(is_equal_approx(EnvironmentManager.sun_strength(2.0), 2.0))
	for child in root.get_children():
		assert(not child is Light3D)
	manager.main.free()
	root.free()

# Glows, material effects and animations (docs/guides/environment-rooms.md).
# The built-in Red Room is a room made to the guide: its seat, screen and
# light settings survive Godot's import.
func _test_red_room_asset() -> void:
	var packed := load(EnvironmentManager.RED_ROOM_SCENE) as PackedScene
	assert(packed != null)
	var model := packed.instantiate() as Node3D
	var markers := EnvironmentManager.find_room_markers(model)
	assert(markers.viewer != null and markers.screens.size() == 1, str(markers))
	assert(markers.screens[0].width > 4.0 and markers.screens[0].facing != null)
	assert(markers.settings.has("ambient"))
	model.free()
	# A runtime .glb's textures get mipmaps; imported ones are left alone.
	var image := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	var plain := ImageTexture.create_from_image(image)
	assert(EnvironmentManager.with_mipmaps(plain).get_image().has_mipmaps())

func _test_room_motion() -> void:
	var root := Node3D.new()
	var fire := Node3D.new()
	fire.name = "NF_Glow_Fire"
	fire.position = Vector3(0, 0.3, -2)
	fire.set_meta("extras", {"nf_color": [1.0, 0.5, 0.2], "nf_strength": 2, "nf_range": 4.0, "nf_flicker": 0.6})
	root.add_child(fire)
	# A Blender point light named NF_Glow becomes a glow, not a real light.
	var lamp := OmniLight3D.new()
	lamp.name = "NF_Glow_Lamp"
	lamp.light_color = Color(0.2, 0.4, 1.0).linear_to_srgb()
	lamp.omni_range = 2.5
	root.add_child(lamp)
	var manager := EnvironmentManager.new(Node3D.new())
	manager._take_sun(root)
	var glows := EnvironmentManager.find_glows(root)
	assert(glows.size() == 2, str(glows))
	assert(glows[0].color.is_equal_approx(Vector3(2.0, 1.0, 0.4)) and glows[0].range == 4.0 and is_equal_approx(glows[0].flicker, 0.6))
	assert(not glows[1].node is Light3D and glows[1].color.is_equal_approx(Vector3(0.2, 0.4, 1.0)) and is_equal_approx(glows[1].range, 2.5), str(glows[1]))
	manager.main.free()
	for i in 4:
		root.add_child(Node3D.new())
		root.get_child(-1).name = "NF_Glow_%d" % i
	assert(EnvironmentManager.find_glows(root).size() == EnvironmentManager.MAX_GLOWS)

	# Scrolling and flicker.
	var stars := StandardMaterial3D.new()
	stars.set_meta("extras", {"nf_light": "static", "nf_scroll": [0.0, -0.25]})
	var flame := StandardMaterial3D.new()
	flame.set_meta("extras", {"nf_flicker": 2})
	assert(EnvironmentManager.has_effects(stars) and not EnvironmentManager.has_effects(StandardMaterial3D.new()))
	assert(EnvironmentManager.material_effects(stars).scroll == Vector2(0, -0.25))
	assert(EnvironmentManager.material_effects(flame).flicker == 1.0, "clamped")
	var shaders := {false: load(EnvironmentManager.ROOM_SHADER), true: load(EnvironmentManager.ROOM_SHADER)}
	var lit := EnvironmentManager.screen_lit_material(stars, shaders)
	assert(lit.get_shader_parameter("uv_scroll") == Vector2(0, -0.25))

	# Every animation plays, looping, at the same time.
	var spinner := Node3D.new()
	spinner.name = "Spinner"
	root.add_child(spinner)
	var player := AnimationPlayer.new()
	root.add_child(player)
	var library := AnimationLibrary.new()
	for name in ["spin", "bob"]:
		var animation := Animation.new()
		var track := animation.add_track(Animation.TYPE_VALUE)
		animation.track_set_path(track, "Spinner:rotation:y" if name == "spin" else "Spinner:position:y")
		animation.track_insert_key(track, 0.0, 0.0)
		animation.track_insert_key(track, 1.0, 1.0)
		animation.length = 1.0
		library.add_animation(name, animation)
	player.add_animation_library(&"", library)
	get_root().add_child(root)
	assert(EnvironmentManager.play_animations(root) == 2)
	var playing := root.get_children().filter(func(n): return n is AnimationPlayer and n.is_playing())
	assert(playing.size() == 2, str(playing))
	for each in playing:
		assert(each.get_animation(&"loop").loop_mode == Animation.LOOP_LINEAR)
		each.advance(0.5)
	assert(spinner.rotation.y > 0.4 and spinner.position.y > 0.4, "both run: %s %s" % [spinner.rotation, spinner.position])
	root.free()

# The picture's six light patches: top row first, left to right, linear.
func _test_patch_colors() -> void:
	var pixels := PackedByteArray()
	pixels.resize(32 * 32 * 4)
	for y in 32:
		for x in 32:
			var i := (y * 32 + x) * 4
			# Readback rows start at the bottom: rows 16+ are the top half.
			var top := y >= 16
			pixels[i] = 255 if top and x <= 10 else 0         # top-left red (x 0-10)
			pixels[i + 2] = 255 if not top and x >= 22 else 0  # bottom-right blue
			pixels[i + 3] = 255
	var colors := EnvironmentManager.screen_patch_colors(pixels, 32, 32)
	assert(colors.size() == 6)
	assert(colors[0].x > 0.9 and colors[0].z == 0.0, str(colors[0]))
	assert(colors[5].z > 0.9 and colors[5].x == 0.0, str(colors[5]))
	assert(colors[1].is_zero_approx() and colors[3].is_zero_approx())
	# The shader the room uses compiles.
	var shader := load(EnvironmentManager.ROOM_SHADER) as Shader
	assert(shader != null and shader.code.contains("screen_colors"))

# Imported rooms keep their names and order; a 0.9.3 preview's single room
# shows up as "Your Room"; removing one deletes its file.
func _test_room_library() -> void:
	var dir := ProjectSettings.globalize_path(RoomLibrary.DIR)
	var backup := dir + ".test-backup"
	var had_rooms := DirAccess.dir_exists_absolute(dir)
	if had_rooms:
		DirAccess.rename_absolute(dir, backup)
	DirAccess.make_dir_recursive_absolute(dir)
	FileAccess.open(RoomLibrary.DIR.path_join(RoomLibrary.LEGACY_FILE), FileAccess.WRITE).store_string("glTF")
	var listed := RoomLibrary.rooms()
	assert(listed.size() == 1 and listed[0].name == "Your Room")
	var room := RoomLibrary.new_room()
	FileAccess.open(RoomLibrary.DIR.path_join(room.file), FileAccess.WRITE).store_string("glTF")
	RoomLibrary.add(room.id, room.file, RoomLibrary.name_from_file("nightfall_red-room.glb"))
	listed = RoomLibrary.rooms()
	assert(listed.size() == 2 and listed[1].name == "Nightfall Red Room", str(listed))
	assert(RoomLibrary.find(room.id) == 1)
	RoomLibrary.rename(room.id, "  Red Room  ")
	assert(RoomLibrary.rooms()[1].name == "Red Room")
	RoomLibrary.rename(room.id, "   ")
	assert(RoomLibrary.rooms()[1].name == "Room", "an empty name falls back")
	RoomLibrary.remove("custom")
	assert(RoomLibrary.rooms().size() == 1 and not FileAccess.file_exists(RoomLibrary.DIR.path_join(RoomLibrary.LEGACY_FILE)))
	RoomLibrary.remove(room.id)
	assert(RoomLibrary.rooms().is_empty())
	_remove_tree(dir)
	if had_rooms:
		DirAccess.rename_absolute(backup, dir)

func _remove_tree(path: String) -> void:
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)

# The name prompt types letters, digits and a few marks; Shift or Caps Lock
# makes capitals.
func _test_room_name_keys() -> void:
	assert(RoomNamePrompt.character_for(KEY_R, false) == "r")
	assert(RoomNamePrompt.character_for(KEY_R, true) == "R")
	assert(RoomNamePrompt.character_for(KEY_7, false) == "7")
	assert(RoomNamePrompt.character_for(KEY_SPACE, false) == " ")
	assert(RoomNamePrompt.character_for(KEY_F1, false) == "")
	var saved := []
	var owner := Node3D.new()
	var prompt := RoomNamePrompt.new(owner, "Room", func(name): saved.append(name))
	prompt.text = ""
	for code in [KEY_SHIFT]:
		prompt.key(code, 3)
	prompt.key(KEY_R, 3)
	prompt.key(KEY_SHIFT, 4)
	for code in [KEY_E, KEY_D, KEY_SPACE, KEY_X, KEY_BACKSPACE]:
		prompt.key(code, 3)
	assert(prompt.text == "Red ", prompt.text)
	prompt.key(KEY_ENTER, 3)
	assert(saved == ["Red"], str(saved))
	owner.free()

# A sound packed by tools/pack_room_sounds.py loads with the room, loops and
# plays: in stereo everywhere, or from its node when placed.
func _test_room_sounds() -> void:
	var dir := "user://test_room_sounds"
	DirAccess.make_dir_recursive_absolute(dir)
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 8000
	var samples := PackedByteArray()
	samples.resize(16000)
	wav.data = samples
	wav.save_to_wav(dir + "/hum.wav")
	var looping := EnvironmentManager.sound_stream(FileAccess.get_file_as_bytes(dir + "/hum.wav"), "audio/wav") as AudioStreamWAV
	assert(looping != null and looping.loop_mode == AudioStreamWAV.LOOP_FORWARD and looping.loop_end == 8000)
	assert(EnvironmentManager.sound_stream(PackedByteArray(), "audio/ogg") == null)
	assert(EnvironmentManager.sound_stream(PackedByteArray([1, 2, 3]), "audio/flac") == null)

	# A room with one triangle, laid out as Blender writes it (each object a
	# root node), then packed by the tool.
	var glb := ProjectSettings.globalize_path(dir + "/room.glb")
	_write_triangle_glb(glb)
	var tool := ProjectSettings.globalize_path("res://tools/pack_room_sounds.py")
	var wav_path := ProjectSettings.globalize_path(dir + "/hum.wav")
	var output := []
	var code := OS.execute("/usr/bin/python3", [tool, glb, "--add", wav_path, "--volume", "-6"], output, true)
	assert(code == 0, "pack_room_sounds.py: %s" % [output])
	code = OS.execute("/usr/bin/python3", [tool, glb, "--add", wav_path, "--at", "1", "0.5", "-2", "--range", "5"], output, true)
	assert(code == 0, "pack_room_sounds.py: %s" % [output])

	var room := EnvironmentManager.load_custom_room(glb)
	assert(not room.has("error"), str(room.get("error")))
	var model: Node3D = room.node
	root.add_child(model)
	assert(EnvironmentManager.play_sounds(model, 0.8) == 2)
	var stereo: AudioStreamPlayer = null
	var placed: AudioStreamPlayer3D = null
	var pending: Array = [model]
	while not pending.is_empty():
		var node: Node = pending.pop_back()
		pending.append_array(node.get_children())
		if node is AudioStreamPlayer:
			stereo = node
		elif node is AudioStreamPlayer3D:
			placed = node
	assert(stereo != null and is_equal_approx(stereo.volume_db, -6.0) and stereo.autoplay)
	assert((stereo.stream as AudioStreamWAV).loop_mode == AudioStreamWAV.LOOP_FORWARD)
	assert(placed != null and is_equal_approx(placed.max_distance, 4.0) and placed.autoplay)
	assert((placed.get_parent() as Node3D).position.is_equal_approx(Vector3(1, 0.5, -2)))
	model.free()
	_remove_tree(dir)
	print("Room sounds tests passed")

# A .glb with one root node holding one triangle.
func _write_triangle_glb(path: String) -> void:
	var points := PackedFloat32Array([0, 0, 0, 1, 0, 0, 0, 1, 0]).to_byte_array()
	var gltf := {"asset": {"version": "2.0", "generator": "test"}, "scene": 0,
		"scenes": [{"nodes": [0]}], "nodes": [{"name": "Floor", "mesh": 0}],
		"meshes": [{"primitives": [{"attributes": {"POSITION": 0}}]}],
		"accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
			"min": [0, 0, 0], "max": [1, 1, 0]}],
		"bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": points.size()}],
		"buffers": [{"byteLength": points.size()}]}
	var text := JSON.stringify(gltf).to_utf8_buffer()
	while text.size() % 4 != 0:
		text.append(32)
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_32(0x46546C67)
	file.store_32(2)
	file.store_32(12 + 8 + text.size() + 8 + points.size())
	file.store_32(text.size())
	file.store_32(0x4E4F534A)
	file.store_buffer(text)
	file.store_32(points.size())
	file.store_32(0x004E4942)
	file.store_buffer(points)
	file.close()

# The right stick's left/right turns the room smoothly about the viewer:
# nothing inside the deadzone or for a mostly up/down push (that scrolls),
# gently near it, fastest at full tilt; right turns the user right.
func _test_stick_turn() -> void:
	var full := deg_to_rad(EnvironmentManager.STICK_TURN_DEGREES_PER_SECOND)
	assert(EnvironmentManager.stick_turn_speed(0.0) == 0.0)
	assert(EnvironmentManager.stick_turn_speed(EnvironmentManager.STICK_DEADZONE) == 0.0)
	assert(is_equal_approx(EnvironmentManager.stick_turn_speed(1.0), full))
	assert(is_equal_approx(EnvironmentManager.stick_turn_speed(-1.0), -full))
	assert(is_equal_approx(EnvironmentManager.stick_turn_speed(1.5), full), "clamped")
	assert(EnvironmentManager.stick_turn_speed(0.6, 0.7) == 0.0, "mostly up: a scroll")
	assert(EnvironmentManager.stick_turn_speed(-0.9, 0.3) < 0.0)
	var half := EnvironmentManager.stick_turn_speed(0.6)
	assert(half > 0.0 and half < full * 0.5, "gentle part way")
	var owner := Node3D.new()
	var manager := EnvironmentManager.new(owner)
	manager.room_root = Node3D.new()
	owner.add_child(manager.room_root)
	manager._room_anchor = Transform3D(Basis(), Vector3(1, 1.5, 0))
	manager.turn_by(PI / 2.0)
	assert(manager._room_anchor.origin.is_equal_approx(Vector3(1, 1.5, 0)), "turns about the viewer")
	# What was ahead (-Z) is now to the left (-X): the user turned right.
	assert((manager._room_anchor.basis * Vector3.FORWARD).is_equal_approx(Vector3.LEFT))
	assert(manager.room_root.transform.is_equal_approx(manager._room_anchor))
	owner.free()
