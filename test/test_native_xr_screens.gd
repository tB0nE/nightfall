extends SceneTree

class LatchBackend extends RefCounted:
	var owned := false
	func get_xr_owned_latch() -> bool: return owned

class VideoMain extends Node3D:
	var settings := AppSettings.new()
	var stream_backend := LatchBackend.new()
	var is_streaming := true
	var browser := false
	func browser_content_active() -> bool: return browser

class FakeMain:
	extends Node3D
	var layout: ScreenLayout = null
	var media := Vector2i.ZERO
	var screen_sources: RefCounted

	func primary_media_size() -> Vector2i:
		return media

class Transition extends RefCounted:
	var switching_tab := true
	var switching_primary := false
class RendererPolicy extends NativeXrRendererManager:
	var probes := 0
	var restore_legacy := true
	func _eligible() -> bool:
		probes += 1
		return false
	func deactivate(restore: bool) -> void:
		restore_legacy = restore
		active = false

func _init():
	# Live video may receive a render-thread frame after the main-thread flag.
	assert(NativeXrRendererManager.continuous_redraw_allowed(true, false, false, false))
	# Repeated writes must not advance retained colour history or turn idle
	# browser pages into a continuously redrawn video source.
	assert(not NativeXrRendererManager.continuous_redraw_allowed(true, false, true, false))
	assert(not NativeXrRendererManager.continuous_redraw_allowed(true, true, false, false))
	assert(not NativeXrRendererManager.continuous_redraw_allowed(false, false, false, false))
	assert(not NativeXrRendererManager.continuous_redraw_allowed(true, false, false, true))
	var video := VideoMain.new()
	video.settings.host.ai_3d_speed = 3
	var manager := NativeXrRendererManager.new(video)
	assert(not manager.continuous_video_redraw())
	video.stream_backend.owned = true
	assert(manager.continuous_video_redraw(), "Late-owned AI must redraw even when the early frame flag misses an update")
	video.settings.host.ai_3d_depth_sync = true
	assert(not manager.continuous_video_redraw())
	video.settings.host.ai_3d_depth_sync = false
	video.browser = true
	assert(not manager.continuous_video_redraw())
	video.free()
	_test_screen_part()
	var owner := FakeMain.new()
	var transition := Transition.new()
	owner.screen_sources = transition
	var policy := RendererPolicy.new(owner)
	policy.active = true
	policy.refresh()
	assert(not policy.active and not policy.restore_legacy and policy.probes == 0)
	transition.switching_tab = false
	transition.switching_primary = true
	policy.refresh()
	assert(policy.probes == 0, "A source drain must never recreate native/legacy swapchains")
	transition.switching_primary = false
	policy.refresh()
	assert(policy.probes == 1, "Ordinary eligibility resumes after the switch")
	owner.free()
	print("All native_xr_screens tests passed")
	quit()

func _screen(rect: Rect2i) -> VRScreen:
	var screen := VRScreen.new()
	screen.monitor = ScreenLayout.MonitorSpec.new()
	screen.monitor.frame_rect = rect
	return screen

func _close(a: float, b: float) -> bool:
	return absf(a - b) < 0.00001

func _test_screen_part() -> void:
	var main := FakeMain.new()
	main.layout = ScreenLayout.new()
	main.layout.frame_size = Vector2i(5120, 2880)
	main.media = Vector2i(5120, 2880)
	var native := NativeXrRendererManager.new(main)

	# A screen that fills the frame needs no crop.
	main.layout.frame_size = Vector2i(2560, 1440)
	main.media = Vector2i(2560, 1440)
	var whole := _screen(Rect2i(0, 0, 2560, 1440))
	var part := native.screen_part(whole)
	assert(part.pixels == Vector2i(2560, 1440))
	assert((part.crop as PackedFloat32Array).is_empty(), "A lone screen draws the whole frame")

	# Four screens in a 2x2 grid: the bottom-right one is its quarter, half a texel inset.
	main.layout.frame_size = Vector2i(5120, 2880)
	main.media = Vector2i(5120, 2880)
	var corner := _screen(Rect2i(2560, 1440, 2560, 1440))
	part = native.screen_part(corner)
	assert(part.pixels == Vector2i(2560, 1440))
	var crop: PackedFloat32Array = part.crop
	assert(crop.size() == 4)
	assert(_close(crop[0], 0.5 + 0.5 / 5120.0))
	assert(_close(crop[1], 0.5 + 0.5 / 2880.0))
	assert(_close(crop[2], 0.5 - 1.0 / 5120.0))
	assert(_close(crop[3], 0.5 - 1.0 / 2880.0))

	# A decoded frame smaller than the planned one scales each screen's pixels with it.
	main.media = Vector2i(2560, 1440)
	part = native.screen_part(corner)
	assert(part.pixels == Vector2i(1280, 720), "Pixels follow the decoded frame, not the plan")

	# A screen without a monitor (the welcome surface) falls back to the whole frame.
	var welcome := VRScreen.new()
	part = native.screen_part(welcome)
	assert((part.crop as PackedFloat32Array).is_empty())
	assert(native.screen_part(null).is_empty())
	# Reusing this screen for a browser must not reuse its packed-monitor crop.
	var browser_tab := ScreenContentTab.new()
	browser_tab.id = &"browser:page:1"
	browser_tab.kind = ScreenContentTab.BROWSER
	browser_tab.locator = {"url":"about:blank"}
	corner.content_tabs.add(browser_tab)
	main.media = Vector2i(1920,1080)
	part = native.screen_part(corner)
	assert(part.pixels == main.media and (part.crop as PackedFloat32Array).is_empty())
	for screen in [whole, corner, welcome]:
		screen.free()
	main.free()
