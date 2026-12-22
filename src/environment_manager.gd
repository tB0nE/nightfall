class_name EnvironmentManager
extends RefCounted

# 3D rooms around the screen, chosen as a Background (passthrough off). The
# streamed screen stays an OpenXR composition layer at full sharpness; only
# the room goes through Godot's projection layer, at half resolution, so the
# GPU stays free for the video and the depth model. A room that knows where
# screens belong holds them there while it shows, and gives the user's own
# placement back afterwards.
# Ported from the 3d-environments experiment (6358933).

# Full resolution while rooms are being tuned; lower it once they look right.
const ROOM_RENDER_SCALE := 1.0
# The built-in Red Room: a room made to the guide, shipped with the app and
# set up exactly like an imported one.
const RED_ROOM := &"red_room"
const RED_ROOM_SCENE := "res://src/assets/environments/red_room.glb"
# The user's own room: a .glb downloaded or imported in the Background menu. How to make
# one is in docs/guides/environment-rooms.md. In short:
#   NF_Viewer (or Viewer_Eye...)       the viewer's eyes; the room is placed so
#                                      this point is at the head. Its custom
#                                      properties nf_ambient and nf_screen_light
#                                      set the room's base light and glow.
#   NF_Screen_1, NF_Screen_2, ...      screen slots, filled in order; a slot's
#   (or Screen_Centre / ...VIDEO_TARGET  mesh gives its facing, size and curve,
#    as screen 1)                        and shows while no screen fills it
#   a sun lamp                         lights the room's lit materials
#   NF_Glow...                         a point of light (fire, lamp), up to 4
#   material property nf_light         "baked", "lit" or "static"
#   material nf_scroll / nf_flicker    a scrolling texture, flickering emission
#   animations                         all play, looping
# A room without NF_Viewer is a backdrop: it stands on the floor centred on
# the user and the screens stay where the user put them.
const CUSTOM := &"custom"
# The imported room shown as CUSTOM (RoomLibrary keeps the list).
const CUSTOM_PATH := "user://rooms/custom.glb"
var custom_path := CUSTOM_PATH
# Rooms beyond this are refused; the room competes with depth for the GPU.
const CUSTOM_MAX_TRIANGLES := 300000
# Rooms are drawn at this size around the viewer: real-size seats and screens
# felt too big in the headset.
const CUSTOM_ROOM_SCALE := 0.8
# Materials that aren't baked (not KHR_materials_unlit) are lit by the screen
# (room_screen_light.gdshader): a near-black room plus the picture's colours.
# Tunable live through the dev bridge (tools/nf.py eval) while looking.
const DEFAULT_AMBIENT := Color(0.02, 0.02, 0.025)
var room_ambient := DEFAULT_AMBIENT
var light_gain := 3.3
# A room's own nf_screen_light, times light_gain.
var room_screen_light := 1.0
# The picture's colours are raised to this power for light: 2.2 is the
# physical (linear) value, 1.0 the colour as seen, which reads as a brighter
# screen glow. Physical values leave a dark room almost black.
var light_gamma := 1.6
# How often the picture is sampled, and how fast the light follows it.
const LIGHT_SAMPLE_INTERVAL := 1.0 / 15.0
const LIGHT_FOLLOW_RATE := 10.0
# Without a picture sample (not the native video path, or no stream yet): a
# dim grey glow.
const LIGHT_FALLBACK := Color(0.12, 0.12, 0.12)
const ROOM_SHADER := "res://src/shaders/room_screen_light.gdshader"

var main: Node3D
var room: StringName = &""
var room_root: Node3D = null
# VRScreen -> {transform, size}: the user's own placement of each held screen.
var _held := {}
# Where held screens go (slots), in room_root's space, in screen order:
# {position: Vector3, width: float, height: float (0 = any), facing: Vector3
# or null (null = turn to the viewer), radius: float (0 = flat), surfaces:
# [MeshInstance3D] shown while no screen fills the slot}.
var _placements: Array = []
# Where the viewer is in room_root's space; screens turn to face it.
var _viewer := Vector3.ZERO
var _room_anchor := Transform3D.IDENTITY
# A custom room with a viewer marker is placed at the eyes, not the floor.
var _eye_anchored := false
# Rooms are drawn with 4x MSAA: on the Quest's tiled GPU the extra samples stay
# in tile memory, so smooth edges (the Red Room's zigzag floor) cost little.
const ROOM_MSAA := Viewport.MSAA_4X
var _saved_msaa := -1
var _saved_subsampled_foveation := false
var _saved_subsampled_foveation_valid := false
# Screen-lit materials and what drives them; baked ones (their texture is
# their own light) are also in _baked_materials.
var _lit_materials: Array[ShaderMaterial] = []
var _baked_materials := {}
# The room's sun, in the room model's space: towards the sun, and colour times
# strength; zero for none.
var _sun_direction := Vector3.UP
var _sun_color := Vector3.ZERO
var _room_model: Node3D = null
# Materials shown as authored but with an effect (scroll, flicker).
var _static_materials := {}
# The room's glows: {node: Node3D, color: Vector3, range: float, flicker: float}.
var _glows: Array = []
const MAX_GLOWS := 4
var _light_colors := PackedVector3Array()
var _light_targets := PackedVector3Array()
var _light_sample_elapsed := 0.0
var _light_sample_revision := -1
# Pointer rays lengthened to reach a room's far screens: ray -> its own length.
var _ray_lengths := {}
const RAY_MARGIN := 3.0

func _init(owner: Node3D):
	main = owner

## The room a Background index selects: rooms follow Black and the particle
## backgrounds.
## Imported rooms (RoomLibrary) follow, one Background each.
static func room_for_background(bg_mode: int, particle_backgrounds: int) -> StringName:
	if bg_mode == particle_backgrounds + 1:
		return RED_ROOM
	if bg_mode >= particle_backgrounds + 2:
		return CUSTOM
	return &""

static func has_custom_room() -> bool:
	return not RoomLibrary.rooms().is_empty()

## Shows the imported room at `path`, reloading if another one is showing.
func set_custom_path(path: String) -> void:
	if path == custom_path:
		return
	custom_path = path
	if room == CUSTOM and room_root != null:
		apply(&"")
		apply(CUSTOM)

## True while a room has moved screens into it; that placement must not be
## saved as the user's own, or moved by the follow pin.
func is_holding_screen() -> bool:
	return not _held.is_empty()

## Shows `next` (&"" for none). The caller decides backgrounds and passthrough.
func apply(next: StringName) -> void:
	if not main.is_xr_active or (next == room and (next == &"") == (room_root == null)):
		return
	room = next
	if next == &"":
		_disable()
	else:
		_enable()
	if main.comp:
		main.comp.update_cylinder_params()

func _enable() -> void:
	var interface = XRServer.find_interface("OpenXR")
	if not _saved_subsampled_foveation_valid and interface and interface.has_method("get_foveation_with_subsampled_images"):
		_saved_subsampled_foveation = interface.get_foveation_with_subsampled_images()
		_saved_subsampled_foveation_valid = true
	_release_screens()
	if _saved_msaa < 0:
		_saved_msaa = main.get_viewport().msaa_3d
	main.get_viewport().msaa_3d = ROOM_MSAA
	main.get_viewport().transparent_bg = false
	main.world_env.environment.background_mode = Environment.BG_COLOR
	main.world_env.environment.background_color = Color(0.008, 0.008, 0.012, 1)
	if interface:
		interface.environment_blend_mode = XRInterface.XR_ENV_BLEND_MODE_OPAQUE
		if interface.has_method("set_submit_projection_layer"):
			interface.set_submit_projection_layer(true)
		if interface.has_method("set_render_target_size_multiplier"):
			interface.set_render_target_size_multiplier(ROOM_RENDER_SCALE)
		# Godot can't use subsampled foveation with the room's projection
		# viewport; regular fixed foveation stays available.
		if interface.has_method("set_foveation_with_subsampled_images"):
			interface.set_foveation_with_subsampled_images(false)
	_rebuild_room()
	_hold_screens()
	main._log("[ENV] %s on: projection layer at %.0f%% resolution, %d screen place(s)" % [room, ROOM_RENDER_SCALE * 100.0, _placements.size()])

func _disable() -> void:
	_destroy_room()
	var interface = XRServer.find_interface("OpenXR")
	if interface:
		if OS.get_name() == "Android" and RenderingServer.get_current_rendering_method() == "gl_compatibility" \
				and interface.has_method("set_submit_projection_layer"):
			interface.set_submit_projection_layer(false)
		if interface.has_method("set_render_target_size_multiplier"):
			interface.set_render_target_size_multiplier(main._xr_base_target_multiplier)
		if _saved_subsampled_foveation_valid and interface.has_method("set_foveation_with_subsampled_images"):
			interface.set_foveation_with_subsampled_images(_saved_subsampled_foveation)
	_saved_subsampled_foveation_valid = false
	main.get_viewport().scaling_3d_scale = main._xr_base_render_scale
	if _saved_msaa >= 0:
		main.get_viewport().msaa_3d = _saved_msaa
		_saved_msaa = -1
	_release_screens()
	main._log("[ENV] Room off; projectionless rendering restored")

## The centre button: turns the room to where the user is looking, and puts
## its screens back in their places there.
func recenter() -> void:
	if room == &"" or room_root == null:
		return
	_room_anchor = _anchor_for_room()
	room_root.global_transform = _room_anchor
	for screen in _held:
		_place(screen)
	if main.comp:
		main.comp.update_cylinder_params()

# The pointer normally reaches 10 m; a room's screen can be further (the
# a big room's can be further). Only while a room holds screens, every pointer ray
# reaches past the furthest one.
func _extend_rays() -> void:
	var furthest := 0.0
	for place in _placements:
		furthest = maxf(furthest, (place.position - _viewer).length() + place.width * 0.5)
	for ray in _pointer_rays():
		if not _ray_lengths.has(ray):
			_ray_lengths[ray] = ray.target_position
		var own: Vector3 = _ray_lengths[ray]
		var length := maxf(own.length(), furthest + RAY_MARGIN)
		ray.target_position = own.normalized() * length

func _restore_rays() -> void:
	for ray in _ray_lengths:
		if is_instance_valid(ray):
			ray.target_position = _ray_lengths[ray]
	_ray_lengths.clear()

func _pointer_rays() -> Array:
	var rays: Array = []
	var pending: Array = [main.xr_origin] if main.get("xr_origin") else []
	while not pending.is_empty():
		var node: Node = pending.pop_back()
		if node is RayCast3D:
			rays.append(node)
		pending.append_array(node.get_children())
	return rays

## Turns the room about the viewer so `screen` (one it holds) lies towards
## `target`, seen from above. Distance and height stay as the room set them.
func turn_to(screen, target: Vector3) -> void:
	if room_root == null or not _held.has(screen):
		return
	var pivot := _room_anchor.origin
	var current: Vector3 = screen.global_position - pivot
	var wanted: Vector3 = target - pivot
	if Vector2(current.x, current.z).length() < 0.01 or Vector2(wanted.x, wanted.z).length() < 0.01:
		return
	var turn := atan2(wanted.x, wanted.z) - atan2(current.x, current.z)
	_room_anchor = Transform3D(Basis(Vector3.UP, turn) * _room_anchor.basis, pivot)
	room_root.global_transform = _room_anchor
	for held in _held:
		_place(held)

## Turns the room by `angle` radians about the viewer (positive: the room
## turns left, as if the user turned right). Held screens go with it.
func turn_by(angle: float) -> void:
	if room_root == null or is_zero_approx(angle):
		return
	_room_anchor = Transform3D(Basis(Vector3.UP, angle) * _room_anchor.basis, _room_anchor.origin)
	room_root.global_transform = _room_anchor
	for held in _held:
		_place(held)
	if not _held.is_empty() and main.comp:
		main.comp.update_cylinder_params()

# The right thumbstick's left/right turns the room smoothly (its up/down
# scrolls), so one controller does everything. Fastest at full tilt, gentle
# near the middle; a push that's mostly up or down only scrolls.
const STICK_TURN_DEGREES_PER_SECOND := 60.0
const STICK_DEADZONE := 0.2

## Radians per second for a stick tilt (`x`, `y` from -1 to 1): right turns
## the user right. Nothing unless the push is mostly sideways.
static func stick_turn_speed(x: float, y: float = 0.0) -> float:
	var tilt := absf(x)
	if tilt <= STICK_DEADZONE or tilt <= absf(y):
		return 0.0
	var amount := (minf(tilt, 1.0) - STICK_DEADZONE) / (1.0 - STICK_DEADZONE)
	return signf(x) * amount * amount * deg_to_rad(STICK_TURN_DEGREES_PER_SECOND)

func _turn_with_stick(delta: float) -> void:
	var hand = main.get("right_hand")
	if hand == null or delta <= 0.0:
		return
	# Controller mode makes the stick a gamepad's; the keyboard's trackpad
	# may be on this hand.
	var mapper = main.get("controller_mapper")
	if mapper != null and mapper.is_active():
		return
	var keyboard = main.get("virtual_keyboard")
	if keyboard != null and keyboard.trackpad_active and keyboard._trackpad_hand == hand:
		return
	var stick: Vector2 = hand.get_vector2("primary")
	var speed := stick_turn_speed(stick.x, stick.y)
	if speed != 0.0:
		turn_by(speed * delta)

func _anchor_for_room() -> Transform3D:
	return _current_head_anchor() if _eye_anchored else _floor_anchor()

# Screens in the order rooms fill them: the primary first.
func _screen_order() -> Array:
	var ordered: Array = []
	if main.primary_screen:
		ordered.append(main.primary_screen)
	var all = main.get("screens")
	if all is Array:
		for screen in all:
			if is_instance_valid(screen) and not ordered.has(screen):
				ordered.append(screen)
	return ordered

func _hold_screens() -> void:
	var ordered := _screen_order()
	_extend_rays()
	for i in mini(ordered.size(), _placements.size()):
		var screen = ordered[i]
		if not _held.has(screen):
			_held[screen] = {"transform": screen.global_transform, "size": screen.mesh_size,
				"curvature": screen.curvature, "surface": screen.surface,
				"placement_radius": screen.placement_radius}
			# The slot's shape, whatever the screen's own shape or grid.
			screen.surface = ScreenPlacementGrid.Shape.ORIGINAL
			screen.room_held = true
		_place(screen)

# Gives the user's own screen placement back after the room held them.
func _release_screens() -> void:
	for screen in _held:
		if is_instance_valid(screen):
			screen.room_held = false
			screen.curvature = _held[screen].curvature
			screen.surface = _held[screen].surface
			screen.placement_radius = _held[screen].get("placement_radius", 0.0)
			screen.global_transform = _held[screen].transform
			# The user's width, in the picture's shape now (it may have
			# changed while held: a crop, a new resolution).
			var own: Vector2 = _held[screen].size
			screen.mesh_size = Vector2(own.x, own.x / held_aspect(_held[screen]))
			screen.apply_curvature()
	_held.clear()
	_restore_rays()

# Facing the way the user looks, on the floor beneath them.
func _floor_anchor() -> Transform3D:
	var head := _current_head_anchor()
	return Transform3D(head.basis, Vector3(head.origin.x, main.xr_origin.global_position.y, head.origin.z))

func _current_head_anchor() -> Transform3D:
	var yaw = main.xr_camera.global_rotation.y
	return Transform3D(Basis(Vector3.UP, yaw), main.xr_camera.global_position)

func process(delta: float = 0.0):
	if room != &"" and room_root != null:
		_update_lighting(delta)
		_turn_with_stick(delta)
	# Loading host state and the startup recenter both happen asynchronously
	# after the room can first be selected, and screens can be grabbed or
	# added: keep each held screen in its place, and hold new ones.
	if room == &"" or room_root == null or _placements.is_empty():
		return
	for screen in _held.keys():
		if not is_instance_valid(screen):
			_held.erase(screen)
	if _held.size() < mini(_screen_order().size(), _placements.size()):
		_hold_screens()
	var moved := false
	for screen in _held:
		_follow_picture_shape(screen)
	for screen in _held:
		var wanted := _placement_for(screen)
		if wanted.is_empty():
			continue
		if screen.global_position.distance_squared_to(wanted.transform.origin) > 0.000001 \
				or not screen.mesh_size.is_equal_approx(wanted.size) or screen.curvature != wanted.curvature \
				or (wanted.curvature > 0 and not is_equal_approx(screen.placement_radius, wanted.radius)):
			_place(screen)
			moved = true
	if moved and main.comp:
		main.comp.update_cylinder_params()
	_show_empty_slots()

# A slot's own surface (say a monitor's black glass) shows until a screen
# fills it.
func _show_empty_slots() -> void:
	var filled := mini(_screen_order().size(), _placements.size())
	for i in _placements.size():
		for surface in _placements[i].get("surfaces", []):
			if is_instance_valid(surface):
				surface.visible = i >= filled

func _destroy_room():
	if room_root:
		room_root.queue_free()
		room_root = null
	_lit_materials.clear()
	_baked_materials.clear()
	_static_materials.clear()
	_glows = []
	_room_model = null
	_sun_color = Vector3.ZERO
	room_ambient = DEFAULT_AMBIENT
	room_screen_light = 1.0

func _rebuild_room():
	_destroy_room()
	_placements = []
	_viewer = Vector3.ZERO
	_eye_anchored = false
	room_root = Node3D.new()
	room_root.name = "Environment3D"
	main.xr_origin.add_child(room_root)
	if room == CUSTOM:
		_create_custom_room()
	elif room == RED_ROOM:
		_create_red_room()
	else:
		_create_minimal_room()
	_room_anchor = _anchor_for_room()
	room_root.global_transform = _room_anchor

# The fallback: one BoxMesh, one unlit material, one draw per eye. Cull is
# disabled so the inward view is visible without duplicating geometry.
func _create_minimal_room():
	var box_room = MeshInstance3D.new()
	box_room.name = "MinimalRoom"
	var box = BoxMesh.new()
	box.size = Vector3(9.0, 4.4, 9.5)
	box_room.mesh = box
	box_room.position = Vector3(0, 0.8, -0.75)
	box_room.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var material = StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.albedo_color = Color(0.055, 0.058, 0.068, 1)
	box_room.material_override = material
	room_root.add_child(box_room)

func _create_custom_room():
	var scene := load_custom_room(custom_path)
	if scene.has("error"):
		main._log("[ENV] Your room not shown: %s" % scene.error)
		if main.ui_controller:
			main.ui_controller.set_status("Your room: %s" % scene.error)
		return
	var custom: Node3D = scene.node
	custom.name = "YourRoom"
	_set_up_room_model(custom, scene.bounds, scene.triangles)

func _create_red_room():
	var packed = load(RED_ROOM_SCENE) as PackedScene
	if not packed:
		main._log("[ENV] Red Room asset failed to load; using the minimal room")
		_create_minimal_room()
		return
	var model := packed.instantiate() as Node3D
	model.name = "RedRoom"
	var counted := _measure(model, Transform3D.IDENTITY)
	_set_up_room_model(model, counted.bounds if counted.bounds != null else AABB(), counted.triangles)

# Seats the viewer, finds the screen slots, glows and sun, starts animations
# and lights the materials: the same for a built-in room and an imported one.
func _set_up_room_model(custom: Node3D, bounds: AABB, triangles: int) -> void:
	var markers := find_room_markers(custom)
	for surface in markers.surfaces:
		surface.visible = false
	_take_sun(custom)
	room_root.add_child(custom)
	_glows = find_glows(custom)
	var playing := play_animations(custom)
	var sounds := play_sounds(custom, CUSTOM_ROOM_SCALE)
	_room_model = custom
	var settings: Dictionary = markers.settings
	if settings.has("ambient"):
		room_ambient = settings.ambient
	room_screen_light = settings.get("screen_light", 1.0)
	if markers.viewer != null:
		# Eyes at the viewer marker, facing the first screen.
		custom.transform = room_transform(markers.viewer, markers.screens[0].position if not markers.screens.is_empty() else null, CUSTOM_ROOM_SCALE)
		_eye_anchored = true
	else:
		# Stand it on the floor, centred on the user.
		var centre := Vector3(bounds.get_center().x, bounds.position.y, bounds.get_center().z)
		custom.transform = Transform3D(Basis().scaled(Vector3.ONE * CUSTOM_ROOM_SCALE), -centre * CUSTOM_ROOM_SCALE)
	for marker in markers.screens:
		var facing = marker.facing
		if facing != null:
			facing = (custom.transform.basis * (facing as Vector3)).normalized()
		_placements.append({"position": custom.transform * marker.position,
			"width": marker.width * CUSTOM_ROOM_SCALE, "height": marker.height * CUSTOM_ROOM_SCALE,
			"facing": facing, "radius": marker.radius * CUSTOM_ROOM_SCALE, "surfaces": marker.surfaces})
	_viewer = Vector3.ZERO if _eye_anchored else Vector3(0, 1.2, 0)
	_light_by_screen(custom)
	main._log("[ENV] %s: %d triangles, viewer marker %s, %d screen(s), %d glow(s), %d animation(s), %d sound(s)" % [
		custom.name, triangles, "yes" if _eye_anchored else "no", _placements.size(), _glows.size(), playing, sounds])

## Loads a .glb into {node, bounds, triangles}, or {error}.
static func load_custom_room(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {"error": "the room file is missing (Background > Custom > Import)"}
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	if document.append_from_file(path, state) != OK:
		return {"error": "the .glb couldn't be read"}
	var node = document.generate_scene(state)
	if not node is Node3D:
		if node:
			node.free()
		return {"error": "the .glb has no 3D scene"}
	attach_sounds(node, state)
	var counted := _measure(node, Transform3D.IDENTITY)
	if counted.triangles > CUSTOM_MAX_TRIANGLES:
		node.free()
		return {"error": "too detailed (%d triangles; the limit is %d)" % [counted.triangles, CUSTOM_MAX_TRIANGLES]}
	if counted.bounds == null:
		node.free()
		return {"error": "the .glb has no meshes"}
	return {"node": node, "bounds": counted.bounds, "triangles": counted.triangles}

## The markers in a room, in the room root's space (its own transform left
## out): {viewer: Vector3 or null, screens: [slot] in slot order, surfaces:
## [MeshInstance3D] standing for screens, settings: {ambient: Color,
## screen_light: float} from NF_Viewer's custom properties}. A slot is
## {position, width, height, facing, radius, surfaces}; without a mesh it has
## no size (the screen keeps its own), faces the viewer, and is flat unless
## its nf_curve property gives a radius.
static func find_room_markers(root: Node3D) -> Dictionary:
	var found := {"viewer": null, "viewer_extras": {}, "numbered": {}, "centre": null, "targets": []}
	for child in root.get_children():
		_collect_markers(child, Transform3D.IDENTITY, found)
	var marked: Array = []
	var numbers: Array = found.numbered.keys()
	numbers.sort()
	for number in numbers:
		marked.append(found.numbered[number])
	if marked.is_empty() and found.centre != null:
		var centre: Dictionary = found.centre
		# Screen_Centre with its surface named ...VIDEO_TARGET anywhere.
		if centre.meshes.is_empty():
			centre.meshes = found.targets
		marked.append(centre)
	var screens: Array = []
	var surfaces: Array = []
	for marker in marked:
		var slot := _screen_from(marker, found.viewer)
		screens.append(slot)
		surfaces.append_array(slot.surfaces)
	for target in found.targets:
		if not surfaces.has(target.node):
			surfaces.append(target.node)
	return {"viewer": found.viewer, "screens": screens, "surfaces": surfaces,
		"settings": room_settings(found.viewer_extras)}

## nf_ambient (a grey level, or [r, g, b]) and nf_screen_light (a multiplier)
## from a room's custom properties.
static func room_settings(extras: Dictionary) -> Dictionary:
	var settings := {}
	var ambient = extras.get("nf_ambient")
	if ambient is float or ambient is int:
		settings.ambient = Color(ambient, ambient, ambient)
	elif ambient is Array and ambient.size() >= 3:
		settings.ambient = Color(float(ambient[0]), float(ambient[1]), float(ambient[2]))
	var glow = extras.get("nf_screen_light")
	if glow is float or glow is int:
		settings.screen_light = maxf(float(glow), 0.0)
	return settings

static func _extras(node: Object) -> Dictionary:
	var extras = node.get_meta("extras", {}) if node != null else {}
	return extras if extras is Dictionary else {}

static func _collect_markers(node: Node, parent: Transform3D, found: Dictionary) -> void:
	var transform: Transform3D = parent * node.transform if node is Node3D else parent
	var name := String(node.name).to_lower()
	if name.begins_with("nf_viewer") or name.begins_with("viewer_eye"):
		if found.viewer == null:
			found.viewer = transform.origin
			found.viewer_extras = _extras(node)
	var number := _screen_number(name)
	if number > 0 and not found.numbered.has(number):
		found.numbered[number] = {"transform": transform, "meshes": _meshes_in(node, parent), "extras": _extras(node)}
	elif number == 0 and (name.begins_with("screen_centre") or name.begins_with("screen_center")) and found.centre == null:
		found.centre = {"transform": transform, "meshes": _meshes_in(node, parent), "extras": _extras(node)}
	if node is MeshInstance3D and name.contains("video_target"):
		found.targets.append({"node": node, "transform": transform})
	for child in node.get_children():
		_collect_markers(child, transform, found)

# NF_Screen_3 -> 3; anything else -> 0.
static func _screen_number(name: String) -> int:
	if not name.begins_with("nf_screen_"):
		return 0
	var digits := ""
	for c in name.substr(10):
		if c >= "0" and c <= "9":
			digits += c
		else:
			break
	return int(digits) if not digits.is_empty() else 0

static func _meshes_in(node: Node, parent: Transform3D) -> Array:
	var meshes: Array = []
	var transform: Transform3D = parent * node.transform if node is Node3D else parent
	if node is MeshInstance3D and (node as MeshInstance3D).mesh:
		meshes.append({"node": node, "transform": transform})
	for child in node.get_children():
		meshes.append_array(_meshes_in(child, transform))
	return meshes

## A slot from a screen marker's meshes. Its facing is the mesh's average
## normal, turned towards the viewer; width, height and depth are measured
## across that facing. A mesh deeper than a centimetre is a curved screen: the
## radius comes from its chord and depth, the width is the arc, and the slot's
## centre is the middle of the arc.
static func _screen_from(marker: Dictionary, viewer) -> Dictionary:
	var extras: Dictionary = marker.get("extras", {})
	var curve = extras.get("nf_curve")
	var slot := {"position": marker.transform.origin, "width": 0.0, "height": 0.0, "facing": null,
		"radius": maxf(float(curve), 0.0) if (curve is float or curve is int) else 0.0,
		"surfaces": marker.meshes.map(func(m): return m.node)}
	var points := PackedVector3Array()
	var normal_sum := Vector3.ZERO
	for mesh in marker.meshes:
		var node := mesh.node as MeshInstance3D
		var to_room: Transform3D = mesh.transform
		for surface in node.mesh.get_surface_count():
			var arrays := node.mesh.surface_get_arrays(surface)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var indices = arrays[Mesh.ARRAY_INDEX]
			var count: int = indices.size() if indices else vertices.size()
			for i in range(0, count - 2, 3):
				var a: Vector3 = to_room * vertices[indices[i] if indices else i]
				var b: Vector3 = to_room * vertices[indices[i + 1] if indices else i + 1]
				var c: Vector3 = to_room * vertices[indices[i + 2] if indices else i + 2]
				normal_sum += (b - a).cross(c - a)  # area-weighted; sign fixed below
			for v in vertices:
				points.append(to_room * v)
	if points.is_empty():
		return slot
	var centre := Vector3.ZERO
	for p in points:
		centre += p
	centre /= points.size()
	var facing := Vector3(normal_sum.x, 0.0, normal_sum.z)
	if facing.length() < 0.0001:
		facing = Vector3(0, 0, 1)
	facing = facing.normalized()
	if viewer != null and facing.dot((viewer as Vector3) - centre) < 0.0:
		facing = -facing
	var right := Vector3.UP.cross(facing).normalized()
	var lo := Vector3(INF, INF, INF)
	var hi := Vector3(-INF, -INF, -INF)
	for p in points:
		var q := Vector3(p.dot(right), p.y, p.dot(facing))
		lo = lo.min(q)
		hi = hi.max(q)
	var chord := hi.x - lo.x
	var middle_depth := (lo.z + hi.z) * 0.5
	var radius: float = slot.radius
	# Bow: how much nearer the viewer the outermost edges are than the middle.
	# Both take their furthest point, so a tilt or a thick panel moves them
	# alike and only a real curve counts.
	var mid_x := (lo.x + hi.x) * 0.5
	var middle_z := INF
	var edge_z := INF
	for p in points:
		var x := p.dot(right) - mid_x
		var z := p.dot(facing)
		if absf(x) < chord * 0.1:
			middle_z = minf(middle_z, z)
		elif absf(x) > chord * 0.49:
			edge_z = minf(edge_z, z)
	var depth := edge_z - middle_z if middle_z < INF and edge_z < INF else 0.0
	if radius <= 0.0 and depth > 0.01 and chord > 0.0:
		radius = (chord * chord * 0.25 + depth * depth) / (2.0 * depth)
	var width := chord
	if radius > 0.0:
		width = 2.0 * radius * asin(clampf(chord / (2.0 * radius), 0.0, 1.0))
		if middle_z < INF:
			middle_depth = middle_z  # the middle of the arc, furthest from the viewer
	slot.position = right * ((lo.x + hi.x) * 0.5) + Vector3.UP * ((lo.y + hi.y) * 0.5) + facing * middle_depth
	slot.width = width
	slot.height = hi.y - lo.y
	slot.facing = facing
	slot.radius = radius
	return slot

## Puts `viewer` at the origin, turned so `screen` (if any) is straight ahead
## (-Z); without a screen the room keeps its own facing.
static func room_transform(viewer: Vector3, screen, scale: float = 1.0) -> Transform3D:
	var yaw := 0.0
	if screen != null:
		var ahead: Vector3 = screen - viewer
		if Vector2(ahead.x, ahead.z).length() > 0.001:
			yaw = PI - atan2(ahead.x, ahead.z)
	var basis := Basis(Vector3.UP, yaw).scaled(Vector3.ONE * scale)
	return Transform3D(basis, -(basis * viewer))

## Where a held screen goes: {transform, size}, or {} if it has no place.
func _placement_for(screen) -> Dictionary:
	var index := _screen_order().find(screen)
	if index < 0 or index >= _placements.size() or room_root == null or not _held.has(screen):
		return {}
	var place: Dictionary = _placements[index]
	var origin: Vector3 = room_root.global_transform * place.position
	var facing: Vector3
	if place.get("facing") != null:
		facing = room_root.global_transform.basis * (place.facing as Vector3)
	else:
		facing = room_root.global_transform * _viewer - origin
	var yaw := atan2(facing.x, facing.z) if Vector2(facing.x, facing.z).length() > 0.001 else room_root.global_rotation.y
	var held: Dictionary = _held[screen]
	var own_width: float = held.size.x
	var size := fit_in_slot(Vector2(own_width, own_width / held_aspect(held)), place.width, place.height)
	var radius: float = place.get("radius", 0.0)
	return {"transform": Transform3D(Basis(Vector3.UP, yaw), origin), "size": size,
		"curvature": 2 if radius > 0.0 else 0, "radius": radius}

## The screen's size in a slot: its own shape (the stream's aspect), as large
## as fits the slot; 16:9 in a 4:3 slot is full width with bars above and
## below. A slot without a size keeps the screen's own.
static func fit_in_slot(own: Vector2, slot_width: float, slot_height: float) -> Vector2:
	var aspect := own.y / maxf(own.x, 0.001)
	var width := slot_width if slot_width > 0.0 else own.x
	if slot_height > 0.0 and width * aspect > slot_height:
		width = slot_height / aspect
	return Vector2(width, width * aspect)

## The held screen's picture shape (width / height): its own when the room
## took it, or the latest the app gave it since.
static func held_aspect(held: Dictionary) -> float:
	var size: Vector2 = held.size
	return float(held.get("aspect", size.x / maxf(size.y, 0.001)))

# The app reshapes a screen when its picture changes shape: Crop finding new
# bars (a film going between 21:9 and 16:9), a new resolution. The room keeps
# the new shape and fits it in the slot, rather than stretching it back.
func _follow_picture_shape(screen) -> void:
	var held: Dictionary = _held[screen]
	var placed = held.get("placed")
	if placed == null or screen.mesh_size.is_equal_approx(placed) or screen.mesh_size.y <= 0.0:
		return
	var aspect: float = screen.mesh_size.x / screen.mesh_size.y
	if absf(aspect / held_aspect(held) - 1.0) > 0.002:
		held.aspect = aspect
		main._log("[ENV] Held screen reshaped to %.3f:1; fitting it in its slot" % aspect)

func _place(screen) -> void:
	var wanted := _placement_for(screen)
	if wanted.is_empty():
		return
	_held[screen].placed = wanted.size
	screen.curvature = wanted.curvature
	screen.placement_radius = wanted.radius
	screen.mesh_size = wanted.size
	screen.global_transform = wanted.transform
	screen.apply_curvature()

# Triangle count and bounds (in the root's space) of every mesh under `node`.
static func _measure(node: Node, parent: Transform3D) -> Dictionary:
	var result := {"triangles": 0, "bounds": null}
	var transform: Transform3D = parent * node.transform if node is Node3D else parent
	if node is MeshInstance3D and (node as MeshInstance3D).mesh:
		var mesh: Mesh = (node as MeshInstance3D).mesh
		for surface in mesh.get_surface_count():
			var arrays := mesh.surface_get_arrays(surface)
			var indices = arrays[Mesh.ARRAY_INDEX]
			var vertices = arrays[Mesh.ARRAY_VERTEX]
			result.triangles += (indices.size() if indices else (vertices.size() if vertices else 0)) / 3
		result.bounds = transform * mesh.get_aabb()
	for child in node.get_children():
		var inner := _measure(child, transform)
		result.triangles += inner.triangles
		if inner.bounds != null:
			result.bounds = inner.bounds if result.bounds == null else (result.bounds as AABB).merge(inner.bounds)
	return result

func _make_room_unlit(node: Node):
	if node is MeshInstance3D:
		var mesh_instance := node as MeshInstance3D
		mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		if mesh_instance.mesh:
			for surface in range(mesh_instance.mesh.get_surface_count()):
				var source = mesh_instance.get_active_material(surface) as BaseMaterial3D
				if source:
					var material = source.duplicate() as BaseMaterial3D
					material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
					material.cull_mode = BaseMaterial3D.CULL_DISABLED
					mesh_instance.set_surface_override_material(surface, material)
	for child in node.get_children():
		_make_room_unlit(child)

## Lights a room's materials through room_screen_light.gdshader. Each takes
## its mode from its nf_light property, or else: unlit (KHR_materials_unlit)
## is "baked" (its texture is its own light; the screen adds to it), the rest
## "lit" (the room's base light, sun and screen). "static" is left as
## authored. `force` gives every material that mode.
func _light_by_screen(node: Node, force: StringName = &"") -> void:
	var shader := load(ROOM_SHADER) as Shader
	if shader == null:
		main._log("[ENV] Room light shader missing; the room shows unlit")
		_make_room_unlit(node)
		return
	var double_sided := Shader.new()
	double_sided.code = shader.code.replace("cull_back", "cull_disabled")
	var converted := {}
	_baked_materials.clear()
	_convert_materials(node, {false: shader, true: double_sided}, converted, force)
	_lit_materials.clear()
	for material in converted.values():
		_lit_materials.append(material)
	_light_colors = PackedVector3Array()
	_light_colors.resize(6)
	_light_colors.fill(Vector3.ZERO)
	_light_targets = _light_colors.duplicate()
	_light_sample_revision = -1
	_light_sample_elapsed = LIGHT_SAMPLE_INTERVAL

## "baked", "lit" or "static" for a material.
static func material_mode(source: Material, force: StringName = &"") -> StringName:
	if force != &"":
		return force
	var mode := String(_extras(source).get("nf_light", "")).to_lower()
	if mode in ["baked", "lit", "static"]:
		return StringName(mode)
	if source is BaseMaterial3D and source.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED:
		return &"baked"
	return &"lit"

func _convert_materials(node: Node, shaders: Dictionary, converted: Dictionary, force: StringName = &"") -> void:
	if node is MeshInstance3D:
		var mesh_instance := node as MeshInstance3D
		mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		# Always full detail: Godot's import makes simplified LOD meshes (the
		# project's *.import files aren't committed, so this can't be turned off
		# there), and they coarsened the Red Room's seats and floor.
		mesh_instance.lod_bias = 128.0
		if mesh_instance.mesh:
			for surface in range(mesh_instance.mesh.get_surface_count()):
				var source = mesh_instance.get_active_material(surface)
				if source != null and not source is BaseMaterial3D:
					continue  # a material we can't read; Godot draws it as it is
				var mode := material_mode(source, force)
				if mode == &"static" and not has_effects(source):
					continue
				var key = source if source != null else &"default"
				if not converted.has(key):
					converted[key] = screen_lit_material(source, shaders, force != &"")
					if mode == &"baked":
						_baked_materials[converted[key]] = true
					elif mode == &"static":
						_static_materials[converted[key]] = true
						converted[key].set_shader_parameter("receives_light", false)
				mesh_instance.set_surface_override_material(surface, converted[key])
	for child in node.get_children():
		_convert_materials(child, shaders, converted, force)

## Takes the room's first sun (a directional light) as its sun, and removes
## every light in the file: on Quest each real light costs a pass of the room.
func _take_sun(model: Node) -> void:
	_sun_color = Vector3.ZERO
	var lights: Array = []
	var pending: Array = [model]
	while not pending.is_empty():
		var node: Node = pending.pop_back()
		if node is Light3D:
			lights.append(node)
		pending.append_array(node.get_children())
	for light in lights:
		if String(light.name).to_lower().begins_with("nf_glow"):
			_glow_marker_from_light(light)
			continue
		if light is DirectionalLight3D and _sun_color == Vector3.ZERO:
			var sun := light as DirectionalLight3D
			# Towards the sun, in the model's space: a light shines along -Z.
			_sun_direction = (_transform_in(model, sun).basis.z).normalized()
			# Godot stores an imported light's (linear) glTF colour as sRGB.
			var c := sun.light_color.srgb_to_linear() * sun_strength(sun.light_energy)
			_sun_color = Vector3(c.r, c.g, c.b)
		light.get_parent().remove_child(light)
		light.free()

# A light named NF_Glow becomes a plain marker with the light's colour, so
# the glow is drawn by the room shader instead of a real light.
func _glow_marker_from_light(light: Light3D) -> void:
	var marker := Node3D.new()
	marker.name = light.name
	marker.transform = light.transform
	var extras := _extras(light).duplicate()
	if not extras.has("nf_color"):
		var color := light.light_color.srgb_to_linear()  # back to the glTF value
		extras["nf_color"] = [color.r, color.g, color.b]
	if not extras.has("nf_range") and light is OmniLight3D and light.omni_range < 1000.0:
		extras["nf_range"] = light.omni_range
	marker.set_meta("extras", extras)
	var parent := light.get_parent()
	var index := light.get_index()
	parent.remove_child(light)
	parent.add_child(marker)
	parent.move_child(marker, index)
	for child in light.get_children():
		child.reparent(marker, false)
	light.free()

## The room's glows: nodes named NF_Glow..., with nf_color ([r, g, b], warm
## white by default), nf_strength (1), nf_range (metres at real size, 3) and
## nf_flicker (0-1). At most MAX_GLOWS.
static func find_glows(root: Node) -> Array:
	var glows: Array = []
	var pending: Array = [root]
	while not pending.is_empty() and glows.size() < MAX_GLOWS:
		var node: Node = pending.pop_front()
		pending.append_array(node.get_children())
		if node is Node3D and String(node.name).to_lower().begins_with("nf_glow"):
			var extras := _extras(node)
			var color := Vector3(1.0, 0.75, 0.5)
			var c = extras.get("nf_color")
			if c is Array and c.size() >= 3:
				color = Vector3(float(c[0]), float(c[1]), float(c[2]))
			var strength = extras.get("nf_strength", 1.0)
			var reach = extras.get("nf_range", 3.0)
			var amount = extras.get("nf_flicker", 0.0)
			glows.append({"node": node,
				"color": color * (float(strength) if (strength is float or strength is int) else 1.0),
				"range": float(reach) if (reach is float or reach is int) else 3.0,
				"flicker": clampf(float(amount), 0.0, 1.0) if (amount is float or amount is int) else 0.0})
	return glows

## Decodes the sounds packed into a room (tools/pack_room_sounds.py) and keeps
## each on its NF_Sound node as meta "nf_sound_stream". Returns how many.
static func attach_sounds(root: Node, state: GLTFState) -> int:
	var views := state.get_buffer_views()
	var count := 0
	var pending: Array = [root]
	while not pending.is_empty():
		var node: Node = pending.pop_back()
		pending.append_array(node.get_children())
		if not String(node.name).to_lower().begins_with("nf_sound"):
			continue
		var extras := _extras(node)
		var view = extras.get("nf_sound_view")
		if not (view is float or view is int) or int(view) < 0 or int(view) >= views.size():
			continue
		var stream := sound_stream(views[int(view)].load_buffer_view_data(state), str(extras.get("nf_sound_mime", "audio/ogg")))
		if stream:
			node.set_meta("nf_sound_stream", stream)
			count += 1
	return count

## A looping stream from a packed sound's bytes, or null.
static func sound_stream(bytes: PackedByteArray, mime: String) -> AudioStream:
	if bytes.is_empty():
		return null
	match mime:
		"audio/ogg":
			var ogg := AudioStreamOggVorbis.load_from_buffer(bytes)
			if ogg:
				ogg.loop = true
			return ogg
		"audio/mpeg":
			var mp3 := AudioStreamMP3.new()
			mp3.data = bytes
			mp3.loop = true
			return mp3 if mp3.get_length() > 0.0 else null
		"audio/wav":
			var wav := AudioStreamWAV.load_from_buffer(bytes)
			if wav:
				wav.loop_mode = AudioStreamWAV.LOOP_FORWARD
				wav.loop_begin = 0
				wav.loop_end = int(wav.get_length() * wav.mix_rate)
			return wav
	return null

## Starts the room's sounds: NF_Sound nodes with a decoded stream. nf_volume
## is in dB (0); nf_spatial makes it come from the node, carrying nf_range
## metres at real size (10), instead of playing everywhere in stereo.
## Returns how many play.
static func play_sounds(root: Node, scale: float = 1.0) -> int:
	var count := 0
	var pending: Array = [root]
	while not pending.is_empty():
		var node: Node = pending.pop_back()
		pending.append_array(node.get_children())
		if not node.has_meta("nf_sound_stream"):
			continue
		var stream = node.get_meta("nf_sound_stream")
		if not stream is AudioStream:
			continue
		var extras := _extras(node)
		var volume = extras.get("nf_volume", 0.0)
		var db := clampf(float(volume), -60.0, 12.0) if (volume is float or volume is int) else 0.0
		var player: Node
		if extras.get("nf_spatial", false) == true and node is Node3D:
			var placed := AudioStreamPlayer3D.new()
			var reach = extras.get("nf_range", 10.0)
			placed.max_distance = (float(reach) if (reach is float or reach is int) and reach > 0 else 10.0) * scale
			placed.unit_size = placed.max_distance / 4.0
			placed.volume_db = db
			placed.stream = stream
			placed.autoplay = true
			player = placed
		else:
			var everywhere := AudioStreamPlayer.new()
			everywhere.volume_db = db
			everywhere.stream = stream
			everywhere.autoplay = true
			player = everywhere
		player.name = "Sound"
		node.add_child(player)
		count += 1
	return count

## Plays every animation in the room, looping, each on its own so they run
## together. Returns how many play.
static func play_animations(root: Node) -> int:
	var players: Array = []
	var pending: Array = [root]
	while not pending.is_empty():
		var node: Node = pending.pop_back()
		pending.append_array(node.get_children())
		if node is AnimationPlayer:
			players.append(node)
	var count := 0
	for player in players:
		var parent: Node = player.get_parent()
		for name in player.get_animation_list():
			var animation: Animation = player.get_animation(name).duplicate()
			animation.loop_mode = Animation.LOOP_LINEAR
			var library := AnimationLibrary.new()
			library.add_animation(&"loop", animation)
			var own := AnimationPlayer.new()
			own.name = "Play_%d" % count
			own.add_animation_library(&"", library)
			parent.add_child(own)
			own.root_node = own.get_path_to(player.get_node(player.root_node))
			own.play(&"loop")
			count += 1
		player.stop()
	return count

## A sun's strength as the shader uses it (Blender's 1-3). Blender's glTF
## exporter writes suns in lux, strength x 683 (its default "Standard"
## lighting mode); a plain value is kept.
static func sun_strength(energy: float) -> float:
	return energy / 683.0 if energy > 50.0 else energy

static func _transform_in(root: Node, node: Node3D) -> Transform3D:
	var transform := Transform3D.IDENTITY
	var current: Node = node
	while current != null and current != root:
		if current is Node3D:
			transform = (current as Node3D).transform * transform
		current = current.get_parent()
	return transform

## True if a material asks for a scrolling texture or flickering emission.
static func has_effects(source: Material) -> bool:
	var extras := _extras(source)
	return extras.has("nf_scroll") or extras.has("nf_flicker")

## nf_scroll ([u, v] per second) and nf_flicker (0-1) from a material.
static func material_effects(source: Material) -> Dictionary:
	var extras := _extras(source)
	var effects := {"scroll": Vector2.ZERO, "flicker": 0.0}
	var scroll = extras.get("nf_scroll")
	if scroll is Array and scroll.size() >= 2:
		effects.scroll = Vector2(float(scroll[0]), float(scroll[1]))
	var amount = extras.get("nf_flicker")
	if amount is float or amount is int:
		effects.flicker = clampf(float(amount), 0.0, 1.0)
	return effects

## The screen-lit copy of a glTF material: its colour, texture, UV transform,
## emission and effects. Normal maps, roughness and clearcoat aren't used.
static func screen_lit_material(source: BaseMaterial3D, shaders: Dictionary, double_sided_always: bool = false) -> ShaderMaterial:
	var double_sided := double_sided_always or source == null or source.cull_mode == BaseMaterial3D.CULL_DISABLED
	var material := ShaderMaterial.new()
	material.shader = shaders[double_sided]
	if source == null:
		return material
	material.set_shader_parameter("albedo_color", source.albedo_color)
	if source.albedo_texture:
		material.set_shader_parameter("albedo_texture", with_mipmaps(source.albedo_texture))
		material.set_shader_parameter("use_albedo_texture", true)
	var effects := material_effects(source)
	material.set_shader_parameter("uv_scroll", effects.scroll)
	material.set_shader_parameter("emission_flicker", effects.flicker)
	material.set_shader_parameter("uv1_scale", source.uv1_scale)
	material.set_shader_parameter("uv1_offset", source.uv1_offset)
	if source.emission_enabled:
		material.set_shader_parameter("emission_color", source.emission)
		material.set_shader_parameter("emission_energy", source.emission_energy_multiplier)
		if source.emission_texture:
			material.set_shader_parameter("emission_texture", with_mipmaps(source.emission_texture))
			material.set_shader_parameter("use_emission_texture", true)
	return material

## A texture with mipmaps. A .glb imported at runtime has none, nor do
## built-in textures imported without them, and fine detail then shimmers in
## the distance.
static func with_mipmaps(texture: Texture2D) -> Texture2D:
	if texture == null:
		return texture
	var image := texture.get_image()
	if image == null or image.has_mipmaps() or image.is_compressed():
		return texture
	image = image.duplicate()
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)

## Six colours, linear, from a 32x32 RGBA sample with the bottom row first:
## the top half left to right, then the bottom half.
static func screen_patch_colors(pixels: PackedByteArray, width: int, height: int, gamma: float = 2.2) -> PackedVector3Array:
	var sums: Array[Vector3] = [Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO]
	var counts := [0, 0, 0, 0, 0, 0]
	for y in height:
		var row := 0 if y >= height / 2 else 3
		for x in width:
			var i := (y * width + x) * 4
			var cell := row + mini(x * 3 / width, 2)
			sums[cell] += Vector3(pixels[i], pixels[i + 1], pixels[i + 2])
			counts[cell] += 1
	var colors := PackedVector3Array()
	for cell in 6:
		var average: Vector3 = sums[cell] / maxf(counts[cell], 1.0) / 255.0
		colors.append(Vector3(pow(average.x, gamma), pow(average.y, gamma), pow(average.z, gamma)))
	return colors

func _update_lighting(delta: float) -> void:
	if _lit_materials.is_empty():
		return
	var comp = main.get("comp")
	var native: bool = main.get("video_presentation") != null and main.video_presentation.is_native_active()
	if native and comp != null:
		_light_sample_elapsed += delta
		if _light_sample_elapsed >= LIGHT_SAMPLE_INTERVAL:
			_light_sample_elapsed = 0.0
			main.video_presentation.request_ambient_sample()
		if comp.native_sample_revision != _light_sample_revision and comp.native_sample_pixels.size() == 32 * 32 * 4:
			_light_sample_revision = comp.native_sample_revision
			_light_targets = screen_patch_colors(comp.native_sample_pixels, 32, 32, light_gamma)
	else:
		var glow := Vector3(LIGHT_FALLBACK.r, LIGHT_FALLBACK.g, LIGHT_FALLBACK.b)
		for i in 6:
			_light_targets[i] = glow
	var follow := 1.0 - exp(-LIGHT_FOLLOW_RATE * delta) if delta > 0.0 else 1.0
	for i in 6:
		_light_colors[i] = _light_colors[i].lerp(_light_targets[i], follow)
	var screen = main.primary_screen
	if screen == null or not is_instance_valid(screen):
		return
	var basis: Basis = screen.global_transform.basis.orthonormalized()
	var size: Vector2 = screen.mesh_size
	var ambient := Vector3(room_ambient.r, room_ambient.g, room_ambient.b)
	var sun_direction := Vector3.UP
	if _room_model != null and is_instance_valid(_room_model):
		sun_direction = (_room_model.global_transform.basis * _sun_direction).normalized()
	var glow_positions := PackedVector4Array()
	var glow_colors := PackedVector4Array()
	var scale := CUSTOM_ROOM_SCALE if room in [CUSTOM, RED_ROOM] else 1.0
	for glow in _glows:
		if not is_instance_valid(glow.node) or not glow.node.is_inside_tree():
			continue
		var at: Vector3 = glow.node.global_position
		glow_positions.append(Vector4(at.x, at.y, at.z, glow.range * scale))
		glow_colors.append(Vector4(glow.color.x, glow.color.y, glow.color.z, glow.flicker))
	var glow_count := glow_positions.size()
	glow_positions.resize(MAX_GLOWS)
	glow_colors.resize(MAX_GLOWS)
	for material in _lit_materials:
		if _static_materials.has(material):
			continue  # shown as authored; only its own effects move
		material.set_shader_parameter("glow_count", glow_count)
		material.set_shader_parameter("glow_position_range", glow_positions)
		material.set_shader_parameter("glow_color_flicker", glow_colors)
		var baked := _baked_materials.has(material)
		material.set_shader_parameter("ambient_light", Vector3.ONE if baked else ambient)
		material.set_shader_parameter("sun_direction", sun_direction)
		material.set_shader_parameter("sun_color", Vector3.ZERO if baked else _sun_color)
		material.set_shader_parameter("screen_center", screen.global_position)
		material.set_shader_parameter("screen_right", basis.x * size.x * 0.5)
		material.set_shader_parameter("screen_up", basis.y * size.y * 0.5)
		material.set_shader_parameter("screen_normal", basis.z)
		material.set_shader_parameter("screen_colors", _light_colors)
		material.set_shader_parameter("light_gain", light_gain * room_screen_light)
