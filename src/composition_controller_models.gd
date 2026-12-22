class_name CompositionControllerModels
extends RefCounted

## The Meta Quest Touch Plus controller models without a projection layer.
##
## Projectionless builds draw no 3D scene, so the controller meshes can't be
## drawn into it. Instead each eye gets one small composition layer: a square
## quad in front of that eye, fitted around whichever controllers are shown,
## and a camera at that eye looking through the quad at copies of the models
## in a world of their own. A camera at the eye whose image plane is the quad
## draws exactly what that eye would see there, so the models keep real depth.
## Only the runtime's reprojection between frames treats the quad as flat.
##
## Two layers in all, both controllers sharing each eye's: Quest submits at
## most 16 (docs/archive/plans/openxr-layer-consolidation.md). They sit above
## everything else, as a held controller is nearer than any screen or menu.
## A controller left still fades with its laser (main.gd _hand_alpha); with
## nothing to show the quads shrink to nothing and stop rendering, rather than
## hiding, which recreates swapchains (see composition_controller_markers.gd).

const SORT_ORDER := 1002
## Each eye's render. Fixed: resizing a layer's viewport recreates its swapchain.
const RENDER_PX := 1024
## Radius around each model's centre that its square must cover, in metres.
## The model is about 0.07 x 0.09 x 0.11 m.
const MODEL_RADIUS := 0.075
const MARGIN := 1.15
## A model this faded is not drawn.
const MIN_ALPHA := 0.03
const NEAR := 0.02
const FAR := 4.0
## The model's placement on the grip pose, as the old in-scene models had it.
const MODEL_LOCAL := Transform3D(Basis(Vector3.UP, PI), Vector3.ZERO)

var _eyes: Array = []  # [{layer, viewport, camera}] for views 0 and 1
## Light on the models. Together they used to reach about 1.45x the texture on
## surfaces facing the light, which clipped and looked washed out next to the
## stream; about two thirds of that keeps them solid but less bright.
const AMBIENT_ENERGY := 0.38
const LIGHT_ENERGY := 0.6
var _env: Environment
var _light: DirectionalLight3D
var _models := {}  # side -> {root: Node3D, materials: Array, center: Vector3, alpha: float}
var _world: World3D
var _active := false
var _enabled := false

## Scales the models' light (1 = the default), for tuning by eye in the headset.
func set_brightness(scale: float) -> void:
	if _env: _env.ambient_light_energy = AMBIENT_ENERGY * scale
	if _light: _light.light_energy = LIGHT_ENERGY * scale

func is_set_up() -> bool:
	return not _eyes.is_empty()

## Creates the layers, viewports and model copies, hidden. Quest models only.
func setup(scene_root: Node, xr_origin: Node3D) -> void:
	if is_set_up():
		return
	_world = World3D.new()
	var env := Environment.new()
	_env = env
	env.background_mode = Environment.BG_CLEAR_COLOR
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(1, 1, 1)
	env.ambient_light_energy = AMBIENT_ENERGY
	_world.environment = env
	for view in 2:
		var viewport := SubViewport.new()
		viewport.name = "CompControllerModels%s" % ("Left" if view == 0 else "Right")
		# Both eyes render the same small world, holding only the models and
		# their light, never the app's own scene.
		viewport.world_3d = _world
		viewport.transparent_bg = true
		viewport.msaa_3d = Viewport.MSAA_2X
		viewport.size = Vector2i(RENDER_PX, RENDER_PX)
		viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
		scene_root.add_child(viewport)
		var camera := Camera3D.new()
		camera.projection = Camera3D.PROJECTION_FRUSTUM
		camera.near = NEAR
		camera.far = FAR
		camera.current = true
		viewport.add_child(camera)
		var layer := OpenXRCompositionLayerQuad.new()
		layer.name = "CompControllerModelsLayer%s" % ("Left" if view == 0 else "Right")
		layer.set_sort_order(SORT_ORDER)
		layer.set_enable_hole_punch(false)
		layer.set_alpha_blend(true)
		layer.set_eye_visibility(OpenXRCompositionLayer.EYE_VISIBILITY_LEFT if view == 0
			else OpenXRCompositionLayer.EYE_VISIBILITY_RIGHT)
		layer.set_quad_size(Vector2(0.0001, 0.0001))
		layer.visible = false
		xr_origin.add_child(layer)
		layer.set_layer_viewport(viewport)
		_eyes.append({"layer": layer, "viewport": viewport, "camera": camera})
	# The light lives in the first viewport's tree but lights the shared world.
	var light := DirectionalLight3D.new()
	_light = light
	light.light_energy = LIGHT_ENERGY
	light.rotation = Vector3(deg_to_rad(-50.0), deg_to_rad(30.0), 0.0)
	_eyes[0].viewport.add_child(light)
	for side in [&"left", &"right"]:
		_models[side] = _make_model(side, _eyes[0].viewport)

func _make_model(side: StringName, parent: Node) -> Dictionary:
	var root := Node3D.new()
	root.name = "ControllerModel_%s" % side
	root.visible = false
	parent.add_child(root)
	var mesh: Mesh = load("res://models/controller_models/touch_plus_%s.res" % side)
	var texture: Texture2D = load("res://models/controller_models/touch_plus_%s.png" % side)
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.transform = MODEL_LOCAL
	root.add_child(instance)
	var materials: Array = []
	if mesh:
		for i in mesh.get_surface_count():
			var material := StandardMaterial3D.new()
			material.albedo_texture = texture
			material.roughness = 0.6
			instance.set_surface_override_material(i, material)
			materials.append(material)
	# The square is centred on the model's middle, not on the grip pose.
	var center := MODEL_LOCAL * mesh.get_aabb().get_center() if mesh else Vector3.ZERO
	return {"root": root, "materials": materials, "center": center, "alpha": -1.0}

## enabled: the Controller Models setting. active: the layers may show now
## (composition in use, XR running, controllers own the pointers).
func update(enabled: bool, active: bool, xr_origin: Node3D,
		right_hand: XRController3D, left_hand: XRController3D, alpha: Dictionary) -> void:
	if not is_set_up():
		return
	if enabled != _enabled:
		_enabled = enabled
		# Turning the setting off takes the two layers out of the frame, so they
		# don't count against the runtime's layer limit. Rare, so not churn.
		for eye in _eyes:
			eye.layer.visible = enabled
	if not enabled:
		_set_rendering(false)
		return
	var shown := {}
	if active:
		for side in [&"right", &"left"]:
			var hand: XRController3D = right_hand if side == &"right" else left_hand
			var a: float = alpha.get(String(side), 1.0)
			if hand and hand.get_has_tracking_data() and a >= MIN_ALPHA and is_touch_controller(side):
				shown[side] = hand
				_place_model(side, hand, a)
	for side in _models:
		var root: Node3D = _models[side].root
		if root.visible != shown.has(side):
			root.visible = shown.has(side)
	if shown.is_empty():
		_set_rendering(false)
		return
	var interface := XRServer.primary_interface
	if interface == null:
		_set_rendering(false)
		return
	_set_rendering(true)
	for view in 2:
		var eye_transform := interface.get_transform_for_view(view, xr_origin.global_transform)
		_fit_eye(_eyes[view], eye_transform, shown)

## The models are Meta's Touch Plus: shown for Meta Touch controllers only
## (oculus/touch_controller, meta/touch_controller_plus, meta/touch_pro...).
## Others, like the Steam Frame's, keep the plain markers.
static func is_touch_controller(side: StringName) -> bool:
	var tracker = XRServer.get_tracker(&"left_hand" if side == &"left" else &"right_hand")
	return tracker != null and not (tracker is XRHandTracker) and String(tracker.profile).contains("touch")

func _place_model(side: StringName, hand: XRController3D, a: float) -> void:
	var model: Dictionary = _models[side]
	model.root.global_transform = hand.global_transform
	a = clampf(a, 0.0, 1.0)
	if is_equal_approx(model.alpha, a):
		return
	model.alpha = a
	for material: StandardMaterial3D in model.materials:
		# Opaque while fully shown; a pre-pass keeps the faded model's own
		# surfaces ordered.
		material.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED if a >= 0.999 \
			else BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS
		material.albedo_color = Color(1, 1, 1, a)

## Fits one eye's quad around the shown models, as seen from that eye, and
## points its camera through the quad.
func _fit_eye(eye: Dictionary, eye_transform: Transform3D, shown: Dictionary) -> void:
	var origin := eye_transform.origin
	var centers: Array = []
	var forward := Vector3.ZERO
	for side in shown:
		var c: Vector3 = _models[side].root.global_transform * _models[side].center
		centers.append(c)
		forward += (c - origin).normalized()
	forward = forward.normalized()
	if forward.is_zero_approx():
		forward = -eye_transform.basis.z
	var up := eye_transform.basis.y
	if absf(up.dot(forward)) > 0.95:
		up = eye_transform.basis.z
	var basis := Basis.looking_at(forward, up)
	# The quad's plane: as far as the nearest shown model's centre.
	var distance := INF
	var bounds := Rect2()
	var first := true
	for c in centers:
		var local: Vector3 = basis.inverse() * (c - origin)
		distance = minf(distance, -local.z)
	distance = maxf(distance, NEAR * 2.0)
	for c in centers:
		var local: Vector3 = basis.inverse() * (c - origin)
		var depth := maxf(-local.z, NEAR * 2.0)
		var at := Vector2(local.x, local.y) * (distance / depth)
		var r := MODEL_RADIUS * MARGIN * distance / maxf(depth - MODEL_RADIUS, NEAR)
		var disc := Rect2(at - Vector2(r, r), Vector2(r, r) * 2.0)
		bounds = disc if first else bounds.merge(disc)
		first = false
	var half := maxf(bounds.size.x, bounds.size.y) * 0.5
	var mid := bounds.get_center()
	var layer: Node3D = eye.layer
	layer.global_transform = Transform3D(basis, origin + basis * Vector3(mid.x, mid.y, -distance))
	layer.set_quad_size(Vector2(half, half) * 2.0)
	var camera: Camera3D = eye.camera
	camera.global_transform = Transform3D(basis, origin)
	# The frustum at the near plane is the quad, scaled from its distance.
	var k := NEAR / distance
	camera.set_frustum(half * 2.0 * k, mid * k, NEAR, FAR)

func _set_rendering(on: bool) -> void:
	if on == _active:
		return
	_active = on
	for eye in _eyes:
		eye.viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS if on else SubViewport.UPDATE_DISABLED
		if not on:
			eye.layer.set_quad_size(Vector2(0.0001, 0.0001))
