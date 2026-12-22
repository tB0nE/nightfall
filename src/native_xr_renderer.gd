class_name NativeXrRendererManager
extends RefCounted

# Local development override: -1 uses the production policy, 0 gates on the
# early new-frame flag, 1 redraws each render tick. Never persisted.
var diagnostic_redraw_override := -1
var pacing_policy = preload("res://src/stream_pacing_policy.gd").new()

static func continuous_redraw_allowed(streaming: bool, browser: bool, retained_depth_sync: bool, ai_3d: bool) -> bool:
	return streaming and not browser and not retained_depth_sync and not ai_3d

func continuous_video_redraw() -> bool:
	if diagnostic_redraw_override >= 0:
		return diagnostic_redraw_override == 1
	# A display-paced AI/HDR stream owns texture latching at each XR copy.
	# Do not gate that copy on the earlier main-thread new-frame snapshot.
	var backend = main.get("stream_backend")
	if backend != null and backend.has_method("get_xr_owned_latch") and backend.get_xr_owned_latch():
		return main.is_streaming and not main.browser_content_active() and not main.settings.host.ai_3d_depth_sync
	return continuous_redraw_allowed(main.is_streaming, main.browser_content_active(),
		main.settings.host.ai_3d_depth_sync, main.settings.host.ai_3d_speed != 0)

# Production bridge for the Android/GLES composition-layer renderer. The
# legacy Godot viewport path remains live as a fallback (independent browser
# screens, PyroWave, raw/input depth diagnostics). Further stream screens are
# drawn natively too, each from its own part of the decoded frame. DMap-Final and DMap-Warp stay native so
# they inspect the exact production textures rather than legacy approximations.

var main: Node3D
var renderer = null
var provider_registered := false
var active := false
var stream_started := false
var presentation_suspended := false
var legacy_disabled := false
var failure_reason := ""
var _last_size := Vector2i.ZERO
var _last_mode := -1
var _last_eligible := false
var _stats_upload_delay := -1
## Whether Godot's viewport texture holds its rows top first.
const OVERLAY_SOURCE_TOP_DOWN := true
var _stale_recovery_until_msec := 0
var _force_redraw := false

const STALE_EYE_RECOVERY_MSEC := 2000

static func depth_sync_delay_frames(depth_age_ms: float, stream_fps: int,
		native_capture_active: bool) -> int:
	var frame_ms := 1000.0 / maxf(float(stream_fps), 1.0)
	var capture_frames := 1 if native_capture_active else 0
	return clampi(roundi(maxf(depth_age_ms, 0.0) / frame_ms) + capture_frames, 1, 2)

func _init(owner: Node3D) -> void:
	main = owner

func setup() -> void:
	if OS.get_name() != "Android":
		failure_reason = "non-Android platform"
		return
	if RenderingServer.get_current_rendering_method() != "gl_compatibility":
		failure_reason = "renderer is not GLES"
		return
	if "--nf-legacy-video" in OS.get_cmdline_user_args():
		failure_reason = "legacy override"
		return
	if not ClassDB.class_exists("NightfallXrRenderer"):
		failure_reason = "native extension unavailable"
		return
	renderer = ClassDB.instantiate("NightfallXrRenderer")
	if renderer == null or not renderer.register_provider():
		renderer = null
		failure_reason = "composition provider registration failed"
		return
	provider_registered = true
	main._log("[NATIVE-XR] Composition provider registered")

func _mode() -> int:
	return main.settings_controller.get_stereo_mode() if main.settings_controller else 0

func _native_compositor_sharpening() -> int:
	if main.settings.sharpen_mode == main.SHARPEN_RUNTIME_NORMAL:
		return 1
	if main.settings.sharpen_mode == main.SHARPEN_RUNTIME_QUALITY:
		return 2
	return 0

## Whether this build of the renderer draws stream screens beside the primary.
func draws_secondary_screens() -> bool:
	return renderer != null and renderer.has_method("set_secondary_screens")

## The part of the decoded frame a screen shows: "pixels" (its size in the decoded frame) and
## "crop" ((x, y, w, h) in [0, 1], top-left origin, half a texel clear of the neighbouring
## screen; empty when it fills the frame). {} when it can't be told.
func screen_part(screen: VRScreen) -> Dictionary:
	var media: Vector2i = main.primary_media_size()
	# Retained monitor metadata describes the packed desktop, never the
	# independent browser texture currently selected on the same surface.
	var selected: ScreenContentTab = screen.content_tabs.selected() if screen != null else null
	if selected != null and selected.kind == ScreenContentTab.BROWSER:
		return {"pixels": media, "crop": PackedFloat32Array()}
	var frame: Vector2i = main.layout.frame_size if main.layout else Vector2i.ZERO
	if screen == null or screen.monitor == null or media.x <= 0 or media.y <= 0 or frame.x <= 0 or frame.y <= 0:
		return {"pixels": media, "crop": PackedFloat32Array()} if screen != null and media.x > 0 else {}
	var rect: Rect2i = screen.monitor.frame_rect
	if rect.size.x <= 0 or rect.size.y <= 0 or rect == Rect2i(Vector2i.ZERO, frame):
		return {"pixels": media, "crop": PackedFloat32Array()}
	var pixels := Vector2i(maxi(1, roundi(rect.size.x * float(media.x) / frame.x)), maxi(1, roundi(rect.size.y * float(media.y) / frame.y)))
	var hx := 0.5 / media.x
	var hy := 0.5 / media.y
	var crop := PackedFloat32Array([
		float(rect.position.x) / frame.x + hx, float(rect.position.y) / frame.y + hy,
		float(rect.size.x) / frame.x - 2.0 * hx, float(rect.size.y) / frame.y - 2.0 * hy])
	return {"pixels": pixels, "crop": crop}

# A retained/idle browser provider is not a browser output. Once a monitor
# tab owns this surface it must join the decoder's native secondary layers.
func _browser_output(screen: VRScreen) -> bool:
	var provider = main.screen_sources.browser_for_screen(screen)
	if provider == null: return false
	var tab := screen.content_tabs.selected()
	return provider.active or provider.closing or screen.monitor == null or (tab != null and tab.kind == ScreenContentTab.BROWSER)

func can_render_current_config() -> bool:
	if "pcvr_test" in main and main.pcvr_test.is_exclusive():
		return false
	if not provider_registered or not main.primary_screen:
		return false
	# Independent browser outputs do not share the primary decoder or eyes.
	for screen in main.screens:
		if screen != main.primary_screen and not _browser_output(screen):
			# One native renderer samples one producer. A browser primary and
			# visible desktop secondary need the independent legacy surfaces.
			if main.has_method("browser_content_active") and main.browser_content_active(): return false
			if main.screen_sources.has_method("stream_screen") and main.screen_sources.stream_screen() == screen and not main.is_streaming:
				continue # A secondary welcome surface has its own mono layer.
			# Further stream screens are mono layers drawn from their own part of the frame.
			if draws_secondary_screens() and main.is_streaming and screen.monitor != null:
				continue
			return false
	# PyroWave decodes to plain CPU YUV420p planes uploaded through the
	# legacy ShaderMaterial/RenderingDevice texture path (see
	# TextureUploader::update_from_frame()) - unlike MediaCodec, it never
	# creates a MediaCodec Surface/OES texture, which is the only thing this
	# native renderer samples. Without this check it stays "eligible" and
	# keeps presenting a stale/empty OES texture while PyroWave decode
	# succeeds invisibly on the legacy path underneath it.
	if main.settings.codec_preference == 4:
		return false
	# Auto-detection and shader-based sharpening consume the legacy RGB
	# viewport. Runtime compositor sharpening is attached directly to our own
	# OpenXR layers and therefore remains eligible for the fast path.
	if main.auto_detect_enabled:
		return false
	var native_sharpening := _native_compositor_sharpening()
	if main.settings.sharpen_mode != 0 and native_sharpening == 0:
		return false
	if native_sharpening > 0 and not renderer.supports_compositor_sharpening():
		return false
	var mode := _mode()
	if mode >= 8 and mode <= 9:
		return false
	if main.primary_screen and not main.primary_screen.is_flat() and not renderer.supports_cylinder():
		return false
	if main.primary_screen and main.primary_screen.on_sphere() and not supports_sphere():
		return false
	return true

func _eligible() -> bool:
	if main.get("primary_screen") != null and main.primary_screen.monitor != null \
		and main.primary_screen.monitor_id != main.primary_screen.monitor.id \
		and main.has_method("browser_content_active") and not main.browser_content_active():
		return false # New monitor tab awaits its actual captured manifest.
	# A resumed browser may need a frame before its RGBA handle is ready.
	# Never reactivate the desktop renderer into that browser-owned surface.
	if main.has_method("browser_content_active") and main.browser_prototype.active and not main.browser_content_active():
		return false
	if not main.primary_media_active() or not can_render_current_config():
		return false
	# _schedule_stream_restart() deactivates this renderer, then awaits a
	# couple of frame boundaries before actually freeing the decoder/texture
	# state via stop_play_stream(). process_frame() -> refresh() runs every
	# frame regardless, so without this guard _eligible() keeps returning
	# true through those awaits and re-activates the renderer (renderer.start())
	# right as the decoder/OES state it reads is about to be torn down -
	# a null-pointer GLThread crash inside NightfallStream::stop_stream()'s
	# call chain, confirmed via adb logcat crash buffer (SIGSEGV, fault
	# addr 0xe0, repeated across a test session with heavy setting toggling).
	if main.session_lifecycle.is_restarting():
		return false
	# A per-eye freeze -- stale pose/subImage resubmitted at the OpenXR
	# layer-collection level while the other eye keeps updating normally --
	# has been observed on-device, triggered by head rotation and unrelated
	# to any setting change (see has_stale_eye_layer()'s C++ comment for the
	# detection mechanism). The legacy renderer doesn't submit per-eye
	# composition layers, so it isn't subject to this. Rather than leave the
	# affected eye stuck indefinitely, fall back to legacy for a cooldown
	# window and then let this renderer resume automatically -- a transient
	# outage instead of a stuck frame.
	if active and renderer.has_stale_eye_layer():
		_stale_recovery_until_msec = Time.get_ticks_msec() + STALE_EYE_RECOVERY_MSEC
		main._log("[NATIVE-XR] Stale eye layer detected; falling back to legacy renderer for %dms" % STALE_EYE_RECOVERY_MSEC)
		return false
	if Time.get_ticks_msec() < _stale_recovery_until_msec:
		return false
	return true

func refresh() -> void:
	var sources = main.get("screen_sources")
	if sources != null and (sources.get("switching_tab") == true or sources.get("switching_primary") == true):
		# Source changes drain native consumers across several frames. The old
		# browser texture can remain valid during that interval; it must not
		# cause refresh() to recreate the swapchain while we are retiring it.
		if active: deactivate(false)
		_last_eligible = false
		return
	if presentation_suspended: return
	# A resolution/refresh-rate change defers its actual swapchain rebuild by
	# a few frames (see start()'s C++ comment) rather than tearing it down
	# synchronously; if that deferred rebuild failed, the swapchain is gone
	# and this renderer can't recover on its own -- fall back like a normal
	# start() failure.
	if active and renderer.consume_pending_resize_failure():
		failure_reason = "swapchain rebuild failed after resolution change"
		main._log("[NATIVE-XR] Deferred resize rebuild failed; falling back to legacy renderer")
		deactivate(true)
		_last_eligible = false
		return
	var eligible := _eligible()
	if not eligible:
		if active:
			deactivate(true)
		_last_eligible = false
		return
	var size: Vector2i = main.primary_media_size()
	var primary_part := screen_part(main.primary_screen) if draws_secondary_screens() else {}
	if not primary_part.is_empty():
		size = primary_part.pixels
	if size.x <= 0 or size.y <= 0:
		return
	if draws_secondary_screens():
		var primary_crop: PackedFloat32Array = primary_part.get("crop", PackedFloat32Array())
		renderer.set_primary_crop(primary_crop)
		if renderer.has_method("set_screen_options"):
			var shown: Vector4 = main.primary_screen.display_crop
			renderer.set_screen_options(PackedFloat32Array([shown.x, shown.y, shown.z, shown.w]), main.screen_image_options.key_color())
		# On-device depth then sees the primary alone, matching what the primary draws.
		var source = main.primary_capture_source()
		if source and source.has_method("set_native_depth_capture_crop"):
			source.set_native_depth_capture_crop(primary_crop)
	var mode := _mode()
	var mode_changed := mode != _last_mode
	if not stream_started or size != _last_size:
		if not renderer.start(size.x, size.y):
			failure_reason = "swapchain or GLES initialization failed"
			main._log("[NATIVE-XR] Start failed; retaining legacy renderer")
			deactivate(true)
			return
		stream_started = true
		_last_size = size
		main._log("[NATIVE-XR] Native stream renderer ready at %dx%d" % [size.x, size.y])
	active = true
	if mode_changed:
		# A presentation-mode change is not itself a decoded video frame. Force
		# one native draw so SBS/AI-3D changes cannot leave the last swapchain
		# image displayed indefinitely while consume_new_frame() is quiet.
		_force_redraw = true
		if _last_mode >= 0:
			main._log("[NATIVE-XR] Presentation mode changed: %d -> %d" % [_last_mode, mode])
	_last_mode = mode
	_last_eligible = true
	_sync_geometry()
	# Hand off immediately after the native swapchain is ready. Keeping the
	# legacy Texture2DRD proxies alive while a restarted decoder is replacing
	# their backing textures can make Godot's GLThread dereference a null
	# remap target. The native renderer simply remains black until its first
	# decoder frame arrives, normally less than one display interval later.
	if not legacy_disabled:
		# Browser retains its RGBA copy for input-depth diagnostics and legacy
		# fallback. Stream decoding keeps its established direct-only fast path.
		if not main.browser_content_active():
			main.stream_backend.set_native_direct_mode(true)
		if main.depth_estimator:
			main.depth_estimator.set_native_renderer_active(true)
		if main.comp:
			main.comp.clear_native_ambient_sample()
		_disable_legacy_video()
		legacy_disabled = true
		_set_screen_overlay_visible(_screen_overlay_enabled())
		if _screen_overlay_enabled():
			request_stats_overlay_update()
		main._log("[NATIVE-XR] Native renderer active; legacy full-resolution passes disabled")

## Sphere grid screens are equirect bands (curvature 3); needs a renderer that has them.
const SPHERE_CURVATURE := 3

func supports_sphere() -> bool:
	return renderer != null and renderer.has_method("supports_equirect") and renderer.supports_equirect()

## A screen's layer placement: a cylinder is posed at its centre, a quad at the
## screen, and a sphere band at the sphere's centre.
func _layer_geometry(screen: VRScreen) -> Dictionary:
	var transform: Transform3D = screen.global_transform
	var curved := not screen.is_flat()
	var radius: float = screen.get_cylinder_radius() if curved else 1.0
	var central_angle: float = screen.mesh_size.x / radius if curved else 0.01
	var curvature: int = maxi(screen.curvature, 1) if curved else 0
	var upper := 0.0
	var lower := 0.0
	if screen.on_sphere() and supports_sphere():
		curvature = SPHERE_CURVATURE
		radius = screen.sphere_r()
		transform = ScreenPlacementGrid.sphere_frame(screen.global_transform, screen.surface_lat, radius)
		upper = screen.band_mid() + screen.band_half()
		lower = screen.band_mid() - screen.band_half()
	elif curved:
		var screen_forward: Vector3 = -screen.global_transform.basis.z
		transform.origin = screen.global_position - screen_forward * radius
	var view_dist := maxf((screen.global_position - main.xr_camera.global_position).length(), 0.5)
	return {
		"transform": transform, "width": screen.mesh_size.x, "height": screen.mesh_size.y,
		"curvature": curvature, "radius": radius, "central_angle": central_angle,
		"upper": upper, "lower": lower,
		"sort_order": clampi(int((10.0 - view_dist) * 10.0), 1, 100),
	}

func _sync_geometry() -> void:
	if not active or not main.primary_screen:
		return
	var g := _layer_geometry(main.primary_screen)
	renderer.set_geometry(g.transform, g.width, g.height, g.curvature, g.radius, g.central_angle,
			g.sort_order, main.settings.bezel_enabled)
	if supports_sphere():
		renderer.set_sphere_band(g.upper, g.lower)
	renderer.set_compositor_sharpening(_native_compositor_sharpening())
	if renderer.has_method("set_crt_mode"):
		renderer.set_crt_mode(main.settings.screen_crt_mode)
	if draws_secondary_screens():
		_sync_secondary_screens()

var _secondary_signature := ""

## The other stream screens, each drawn natively from its part of the frame.
func _sync_secondary_screens() -> void:
	var screens := []
	var signature := ""
	for screen in main.screens:
		if screen == main.primary_screen or _browser_output(screen) or screen.monitor == null:
			continue
		var part := screen_part(screen)
		if part.is_empty() or (part.crop as PackedFloat32Array).is_empty():
			continue
		var entry := _layer_geometry(screen)
		entry["pixels"] = part.pixels
		entry["crop"] = part.crop
		var shown: Vector4 = screen.display_crop
		entry["display_crop"] = PackedFloat32Array([shown.x, shown.y, shown.z, shown.w])
		screens.append(entry)
		signature += "%s:%s;" % [screen.monitor_id, str(part.pixels)]
	renderer.set_secondary_screens(screens)
	if signature != _secondary_signature:
		_secondary_signature = signature
		if legacy_disabled:
			_disable_legacy_video()
		# A new screen shows once a frame is drawn into it; don't wait for the desktop to change.
		_force_redraw = true
		main._log("[NATIVE-XR] Drawing %d further screen(s) natively" % screens.size())

func _disable_legacy_video() -> void:
	if not main.primary_screen:
		return
	for screen in main.screens:
		# The primary always; other stream screens when this renderer draws them too. Browser
		# screens keep their own layers.
		if screen != main.primary_screen and (not draws_secondary_screens() or _browser_output(screen)):
			continue
		for layer in [screen.comp_cylinder, screen.comp_cylinder_left, screen.comp_cylinder_right]:
			if layer:
				layer.visible = false
		for viewport in [screen.comp_viewport, screen.comp_viewport_left, screen.comp_viewport_right]:
			if viewport:
				viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	main.stream_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	var comp = main.get("comp")
	if comp:
		comp.sync_welcome_backgrounds()

func process_frame(new_frame: bool) -> void:
	refresh()
	pacing_policy.update(self)
	_process_stats_upload()
	_process_ambient_sample()
	var continuous := active and continuous_video_redraw()
	if renderer and renderer.has_method("set_frame_source_callback"):
		renderer.set_frame_source_callback(main.stream_backend.native_frame_source_callback() \
			if continuous and not main.browser_content_active() else Callable())
	# Decoder/render-thread updates may arrive after the main-thread new_frame
	# snapshot. For live OES video, let the later XR copy sample that texture on
	# every render tick. AI 3D, retained depth-sync colour and browsers keep
	# their gate: the AI-on trial did not show the flat-video benefit.
	if not active or (not new_frame and not _force_redraw and not continuous):
		return
	var source = main.primary_capture_source()
	var oes_id: int = source.get_oes_texture_id()
	if oes_id == 0:
		# This is normal during decoder startup/restart. Retain the prepared
		# native swapchain and wait for the first published OES frame instead
		# of thrashing back into the legacy renderer.
		return
	var mode := _mode()
	var depth_id := 0
	var guide_id := 0
	var separation := 0.0
	if mode == 6 or mode == 7 or mode == 10 or mode == 11 or mode == 12:
		var depth = main.depth_estimator
		if depth and depth.depth_texture:
			# Host depth (Meteor) has no on-device capture to guide it, and a
			# guide left over from on-device depth would belong to another
			# frame. Without one the renderer resizes depth linearly.
			guide_id = 0 if depth.meteor_in_use() else source.get_native_depth_guide_texture_id()
			if guide_id != 0 or depth.meteor_in_use():
				depth_id = RenderingServer.texture_get_native_handle(depth.depth_texture.get_rid())
				# DMap-Final needs the production depth conversion but no
				# occlusion-offset search.
				if mode != 7:
					separation = depth._pass_parallax * (main.settings.host.ai_3d_separation_pct / 100.0)
	var convergence: float = float(main.settings.host.ai_3d_convergence_pct) / 100.0
	var matrix: PackedFloat32Array = source.get_oes_transform_matrix()
	if matrix.size() < 16:
		return
	var fence: int = source.consume_oes_ready_fence() if main.browser_content_active() else source.get_oes_ready_fence()
	var color_transfer: int = 0 if main.browser_content_active() else source.get_color_transfer_type()
	var brightness: float = float(main.settings.brightness_pct) / 100.0
	var contrast: float = float(main.settings.contrast_pct) / 100.0
	var gamma: float = float(main.settings.gamma_pct) / 100.0
	var depth_sync_enabled: bool = main.settings.host.ai_3d_depth_sync \
		and mode in [6, 10, 11]
	var delay_frames := 1
	if depth_sync_enabled and main.depth_estimator:
		# Match the retained colour frame to the measured age of the newest
		# depth result. Native capture completes through a PBO on the following
		# render tick, before Java's inference clock starts, so account for that
		# additional frame here. The ring is deliberately bounded to two frames.
		if main.depth_estimator.meteor_in_use():
			# Meteor's maps carry frame numbers, so the delay is chosen to match them exactly.
			delay_frames = main.depth_estimator.meteor_sync_delay()
		else:
			delay_frames = depth_sync_delay_frames(
				main.depth_estimator.depth_source_age_ms,
				main.settings.host.stream_fps,
				main.depth_estimator._native_depth_capture_active)
	renderer.set_depth_sync(depth_sync_enabled, delay_frames)
	# Meteor has independent server-side refinement switches. Do not process
	# its already-refined maps again on the headset.
	var local_depth: bool = main.depth_estimator != null and not main.depth_estimator.meteor_in_use()
	renderer.set_depth_refinement(local_depth and main.settings.host.ai_3d_edge_alignment,
		main.settings.host.ai_3d_contour_cleanup)
	renderer.submit_frame(true, oes_id, depth_id, guide_id, matrix,
			3.0, main.primary_screen.mesh_size.x, false, separation,
			false, main.settings.passthrough_enabled, fence, mode,
			main.depth_estimator.depth_revision if main.depth_estimator else 0,
			color_transfer, convergence, brightness, contrast, gamma,
			main.settings_controller.get_depth_process_stage())
	_force_redraw = false

func request_redraw() -> void:
	_force_redraw = true

func request_ambient_sample() -> void:
	if active and stream_started and renderer:
		renderer.request_ambient_sample()

func _process_ambient_sample() -> void:
	if not active or not stream_started or not renderer or not main.comp:
		return
	var pixels: PackedByteArray = renderer.consume_ambient_sample()
	if pixels.size() == 32 * 32 * 4:
		main.comp.update_native_ambient_sample(pixels, 32, 32)

func _set_screen_overlay_visible(value: bool) -> void:
	var height := 0
	if main.comp != null and main.comp.screen_message_visible:
		height = int(main.comp._message_panel_size().y + CompositionLayerManager.MESSAGE_PADDING.y * 2)
	renderer.set_overlay_message_height(height)
	renderer.set_overlay_visible(value)

func _screen_overlay_enabled() -> bool:
	return main.settings.performance_overlay_enabled or (main.comp != null and main.comp.screen_message_visible)

func request_stats_overlay_update() -> void:
	if active:
		if renderer and stream_started:
			_set_screen_overlay_visible(_screen_overlay_enabled())
		_stats_upload_delay = 1

func set_stats_visible(value: bool) -> void:
	if renderer and stream_started:
		_set_screen_overlay_visible(value or (main.comp != null and main.comp.screen_message_visible))
		_force_redraw = true
	if _screen_overlay_enabled():
		request_stats_overlay_update()

func _process_stats_upload() -> void:
	if _stats_upload_delay < 0 or not active or not renderer.has_rendered_frame():
		return
	if _stats_upload_delay > 0:
		_stats_upload_delay -= 1
		return
	_stats_upload_delay = -1
	if not main.comp or not main.comp.stats_viewport:
		return
	if renderer.has_method("set_overlay_source"):
		# Sample the viewport's texture in place: reading it back stalled the
		# main thread ~14 ms each second the stats changed (frame drops).
		# The viewport's own texture: get_texture() is a proxy whose handle
		# can be 0.
		renderer.set_overlay_source(RenderingServer.texture_get_native_handle(
			RenderingServer.viewport_get_texture(main.comp.stats_viewport.get_viewport_rid())),
			OVERLAY_SOURCE_TOP_DOWN)
		_force_redraw = true
		return
	var image: Image = main.comp.stats_viewport.get_texture().get_image()
	if image == null or image.is_empty():
		return
	if image.get_format() != Image.FORMAT_RGBA8:
		image.convert(Image.FORMAT_RGBA8)
	if image.get_size() != CompositionLayerManager.SCREEN_OVERLAY_SIZE:
		image.resize(CompositionLayerManager.SCREEN_OVERLAY_SIZE.x, CompositionLayerManager.SCREEN_OVERLAY_SIZE.y)
	# Godot Images are top-left-origin while glTexSubImage2D feeds the native
	# in-screen stats texture bottom-left-origin data.
	image.flip_y()
	renderer.upload_overlay(image.get_data(), CompositionLayerManager.SCREEN_OVERLAY_SIZE.x, CompositionLayerManager.SCREEN_OVERLAY_SIZE.y)
	# Unlike the former XR quad, these pixels now live in the video swapchain.
	# A paused/static stream needs one draw to reveal the updated text.
	_force_redraw = true

func set_presentation_suspended(value: bool) -> bool:
	if value: pacing_policy.stop(self)
	if renderer and not renderer.has_method("set_presentation_suspended"):
		return false
	presentation_suspended = value
	if renderer: renderer.set_presentation_suspended(value)
	if not value: _force_redraw = true
	return true

func deactivate(restore_legacy: bool) -> void:
	pacing_policy.stop(self)
	if main.browser_content_active():
		main.browser_prototype.uploader.set_native_direct_mode(false)
	if main.stream_backend:
		main.stream_backend.set_native_direct_mode(false)
	if main.depth_estimator:
		main.depth_estimator.set_native_renderer_active(false)
	active = false
	legacy_disabled = false
	_stats_upload_delay = -1
	_secondary_signature = ""
	if main.comp:
		main.comp.clear_native_ambient_sample()
	if renderer and draws_secondary_screens():
		renderer.set_secondary_screens([])
		renderer.set_primary_crop(PackedFloat32Array())
		var source = main.primary_capture_source() if main.has_method("primary_capture_source") else null
		if source and source.has_method("set_native_depth_capture_crop"):
			source.set_native_depth_capture_crop(PackedFloat32Array())
	if stream_started and renderer:
		renderer.stop_stream()
	stream_started = false
	_last_size = Vector2i.ZERO
	if restore_legacy and main.is_streaming and main.comp and main.comp.available:
		var mode := _mode()
		if mode > 0:
			main.comp.switch_to_stereo_comp_layer()
		else:
			main.comp.switch_to_comp_layer()
		main.comp.invalidate_yuv_cache()
		main._bind_yuv_textures()
		# Re-sync the legacy overlay now that this renderer is no longer the
		# one presenting it - see toggle_performance_overlay()'s comment for
		# why the two display paths must stay mutually exclusive.
		main.comp.set_stats_visible(main.settings.performance_overlay_enabled and main.is_streaming)

func shutdown() -> void:
	if main.stream_backend:
		main.stream_backend.set_native_direct_mode(false)
	if main.depth_estimator:
		main.depth_estimator.set_native_renderer_active(false)
	active = false
	legacy_disabled = false
	stream_started = false
	if main.comp:
		main.comp.clear_native_ambient_sample()
	if renderer:
		renderer.shutdown()
	renderer = null
	provider_registered = false

func get_warp_gpu_ms() -> float:
	return renderer.get_warp_gpu_ms() if renderer and active else 0.0
