extends SceneTree
const Video = preload("res://src/pcvr_stream_settings.gd")

class RuntimeRecommendation extends RefCounted:
	func get_pcvr_recommended_eye_size() -> Vector2i: return Vector2i(1680,1760)

class Device extends RefCounted:
	var codename := "eureka"
	func get_device_model() -> String: return codename

func _init() -> void:
	_test_quest3_defaults()
	var runtime := RuntimeRecommendation.new()
	var device := Device.new()
	assert(Video.reference_eye_dimensions(runtime, device) == Vector2i(2064,2208))
	for codename in ["hollywood", "panther"]:
		device.codename = codename
		assert(Video.reference_eye_dimensions(runtime, device) == Vector2i(1832,1920))
	device.codename = "seacliff"
	assert(Video.reference_eye_dimensions(runtime, device) == Vector2i(1800,1920))
	# Off Android the decoder can't be asked: unknown, never a reason to shrink.
	assert(Video.decode_rating("h264", 4032, 2112, 72) == -1 and Video.headset_can_decode("h264", 4032, 2112, 72))
	assert(Video.decoder_report("h264", Vector2i(2016,2112), 72) == "h264 decoders: not queried; 4032x2112 at 72 fps rated: unknown")
	device.codename = "unknown"
	assert(Video.reference_eye_dimensions(runtime, device) == Vector2i(1680,1760))
	assert(Video.reference_eye_dimensions(runtime) == Vector2i(1680,1760))
	var settings := Video.new()
	assert(settings.effective_eye_size(512) == 512)
	assert(settings.effective_eye_size(1024) == 1024)
	settings.cycle_resolution(2560)
	assert(settings.resolution_percent == 105)
	settings.cycle_resolution()
	assert(settings.resolution_percent == 110)
	settings.resolution_percent = 120
	assert(settings.effective_eye_size(512, 2208) == 2656)
	assert(settings.effective_eye_size(512, 1920) == 2304)
	settings.resolution_percent = 150
	assert(settings.effective_eye_size(512, 2208) == 3312)
	settings.cycle_resolution()
	assert(settings.resolution_percent == 75)
	settings.resolution_percent = 100
	assert(settings.effective_eye_size(512, 2208) == 2208)
	assert(settings.effective_eye_size(512, 4096) == 4096)
	assert(settings.effective_eye_dimensions(512, Vector2i(2064,2208)) == Vector2i(2064,2208))
	assert(settings.effective_eye_dimensions(512, Vector2i(1832,1920)) == Vector2i(1840,1920))
	settings.resolution_percent = 120
	assert(settings.effective_eye_dimensions(512, Vector2i(2064,2208)) == Vector2i(2480,2656))
	settings.resolution_percent = 150
	assert(settings.effective_eye_dimensions(512, Vector2i(4000,3200)) == Vector2i(4096,3280))
	settings.resolution_percent = 100
	# A host encoder that stops at 4096 per side (AMD Polaris): both eyes must fit side by side.
	assert(settings.effective_eye_dimensions(512, Vector2i(2064,2208), Vector2i(4096,4096)) == Vector2i(2048,2176))
	assert(settings.effective_eye_dimensions(512, Vector2i(1832,1920), Vector2i(4096,4096)) == Vector2i(1840,1920))
	assert(settings.effective_eye_dimensions(512, Vector2i(2064,2208), Vector2i(8192,4096)) == Vector2i(2064,2208))
	settings.resolution_percent = 120
	var fitted := settings.effective_eye_dimensions(512, Vector2i(2064,2208), Vector2i(4096,4096))
	assert(fitted.x * 2 <= 4096 and fitted.y <= 4096 and fitted.x % 16 == 0 and fitted.y % 16 == 0)
	settings.resolution_percent = 100
	# H.264 stops at 4096 per side even when the host reports no limit (NVENC); HEVC doesn't.
	assert(Video.encoder_frame_limit(Vector2i.ZERO, "h264") == Vector2i(4096,4096))
	assert(Video.encoder_frame_limit(Vector2i(8192,8192), "h264") == Vector2i(4096,4096))
	assert(Video.encoder_frame_limit(Vector2i.ZERO, "h265") == Vector2i.ZERO)
	var any_size := func(_w: int, _h: int) -> bool: return true
	settings.resolution_percent = 115 # Quest 2: 2112 per eye, 4224 wide, past NVENC's H.264 limit.
	var h264 := settings.session_eye_dimensions(512, Vector2i(1832,1920), Vector2i.ZERO, "h264", 72, any_size)
	assert(h264.x * 2 <= 4096 and h264.x % 16 == 0 and h264.y % 16 == 0)
	assert(settings.session_eye_dimensions(512, Vector2i(1832,1920), Vector2i.ZERO, "h265", 72, any_size) == Vector2i(2112,2208))
	# A Quest 2-like H.264 decoder (level 5.2, 2,073,600 macroblocks a second): 110% only
	# decodes at half rate, so it shrinks to fit; 100% already fits and is left alone.
	var level_52 := func(w: int, h: int) -> bool: return ceili(w / 16.0) * ceili(h / 16.0) * 72 <= 2073600
	settings.resolution_percent = 110
	var decoded := settings.session_eye_dimensions(512, Vector2i(1832,1920), Vector2i.ZERO, "h264", 72, level_52)
	assert(level_52.call(decoded.x * 2, decoded.y) and decoded.x % 16 == 0 and decoded.y % 16 == 0)
	assert(decoded.x >= 1792 and decoded.x < 2016)
	settings.resolution_percent = 100
	assert(settings.session_eye_dimensions(512, Vector2i(1832,1920), Vector2i.ZERO, "h264", 72, level_52) == Vector2i(1840,1920))
	var nothing := func(_w: int, _h: int) -> bool: return false
	assert(Video.fit_decoder(Vector2i(1840,1920), nothing) == Vector2i(1840,1920))
	for size in [256, 1920, 2208, 2656, 3312, 4096]: assert(Video.valid_eye_size(size))
	for size in [0, 255, 2209, 4112]: assert(not Video.valid_eye_size(size))
	settings.cycle_bitrate()
	assert(settings.bitrate_mbps == 16)
	settings.sharpen = 2
	settings.sampling = 1
	var path := "user://pcvr-video-unit-test.cfg"
	assert(settings.save_to(path) == OK)
	var loaded := Video.new()
	loaded.load_from(path)
	assert(loaded.resolution_percent == 100 and loaded.bitrate_mbps == 16)
	assert(loaded.sharpen == 2 and loaded.sampling == 1)
	# Extended mode changes choices without silently changing the target.
	settings.resolution_percent = 105
	settings.extended_resolution_range = true
	settings.foveated_encoding = true
	assert(settings.save_to(path) == OK)
	loaded.load_from(path)
	assert(loaded.extended_resolution_range and loaded.resolution_percent == 105 and loaded.foveated_encoding)
	loaded.cycle_resolution()
	assert(loaded.resolution_percent == 110)
	loaded.resolution_percent = 150
	loaded.cycle_resolution()
	assert(loaded.resolution_percent == 50)
	loaded.extended_resolution_range = false
	loaded.cycle_resolution()
	assert(loaded.resolution_percent == 75)
	loaded.resolution_percent = 135
	loaded.cycle_resolution()
	assert(loaded.resolution_percent == 75)
	loaded.resolution_percent = 0
	loaded.cycle_resolution()
	assert(loaded.resolution_percent == 100)
	var bad := ConfigFile.new()
	bad.set_value("video", "eye_size", 99999)
	bad.set_value("video", "bitrate_mbps", -1)
	assert(bad.save(path) == OK)
	loaded.load_from(path)
	assert(loaded.eye_size == 0 and loaded.bitrate_mbps == 0)
	assert(DirAccess.remove_absolute(path) == OK)
	for _i in Video.BITRATES.size() - 1: settings.cycle_bitrate()
	assert(settings.bitrate_mbps == 0)
	print("All pcvr_stream_settings tests passed")
	quit()

func _test_quest3_defaults() -> void:
	var settings := Video.new(true)
	assert(settings.eye_size == 2048 and settings.bitrate_mbps == 80)
	assert(Video.QUEST3_STREAM_FPS == 72)
	# Automatic XR sends no rate: Quest 2 and 3S used to fall back to 20 Hz, which long
	# sessions refuse ("Unsupported developer XR rate or eye size", issue #72).
	assert(Video.offer_rate(0, false) == 72)
	assert(Video.offer_rate(0, true) == 72)
	assert(Video.offer_rate(20, false) == 20)
	assert(Video.offer_rate(20, true) == 72)
	var path := "user://pcvr-quest3-defaults-unit-test.cfg"
	settings.load_from(path)
	assert(settings.eye_size == 2048 and settings.bitrate_mbps == 80)
	var explicit := ConfigFile.new()
	explicit.set_value("video", "eye_size", 512)
	explicit.set_value("video", "bitrate_mbps", 32)
	assert(explicit.save(path) == OK)
	settings.load_from(path)
	assert(settings.eye_size == 512 and settings.bitrate_mbps == 32)
	# Explicit Auto/host-profile selections are preferences, not missing values.
	explicit.set_value("video", "eye_size", 0)
	explicit.set_value("video", "bitrate_mbps", 0)
	assert(explicit.save(path) == OK)
	settings.load_from(path)
	assert(settings.eye_size == 0 and settings.bitrate_mbps == 0)
	explicit.set_value("video", "eye_size", 9999)
	explicit.set_value("video", "bitrate_mbps", -1)
	assert(explicit.save(path) == OK)
	settings.load_from(path)
	assert(settings.eye_size == 2048 and settings.bitrate_mbps == 80)
	assert(DirAccess.remove_absolute(path) == OK)
