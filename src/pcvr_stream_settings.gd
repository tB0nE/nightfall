class_name PCVRStreamSettings
extends RefCounted
## Separate user preferences: never overwrite host identity or desktop settings.
const PATH := "user://pcvr_stream.cfg"
const EYE_SIZES := [512, 1024, 2048, 2560]
const RESOLUTION_PERCENTAGES := [75, 80, 85, 90, 95, 100, 105, 110, 115, 120, 125, 130, 135]
const EXTENDED_RESOLUTION_PERCENTAGES := [50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 150]
const BITRATES := [0, 16, 32, 48, 64, 80, 100, 120, 160]
const QUEST3_EYE_SIZE := 2048 # Square per-eye view, not the physical panel dimensions.
const QUEST3_BITRATE_MBPS := 80 # Conservative H.264 baseline; not a network benchmark.
const QUEST3_STREAM_FPS := 72
## Every supported headset (Quest 2, 3S and 3) runs PCVR at 72 Hz, and long sessions require 60 or 72.
const STREAM_FPS := 72
var codec_choice := -1 # Unset preserves the existing device/host codec default.
var codec_bitrates: Dictionary = {}
var _default_codec := VideoEncodingOptions.H264
var _default_eye_size := 0
var _default_bitrate_mbps := 0
var eye_size := 0 # Unset: retain the developer host profile's resolution.
var resolution_percent := 100 # 0 preserves a pre-percentage custom/host selection.
var extended_resolution_range := false
var bitrate_mbps := 0 # Auto: preserve resolution-dependent encoder default.
var sharpen := 0 # Runtime settings apply live; never a learned upscaler.
var sampling := 0
var foveated_encoding := false

func _init(quest3: bool = false) -> void:
	_default_codec = VideoEncodingOptions.HEVC if quest3 else VideoEncodingOptions.H264
	_default_eye_size = QUEST3_EYE_SIZE if quest3 else 0
	_default_bitrate_mbps = QUEST3_BITRATE_MBPS if quest3 else 0
	eye_size = _default_eye_size
	bitrate_mbps = _default_bitrate_mbps

func load_from(path: String = PATH) -> void:
	codec_choice = -1
	codec_bitrates = {}
	eye_size = _default_eye_size
	resolution_percent = 100
	extended_resolution_range = false
	bitrate_mbps = _default_bitrate_mbps
	sharpen = 0
	sampling = 0
	foveated_encoding = false
	var config := ConfigFile.new()
	if config.load(path) != OK: return
	extended_resolution_range = bool(config.get_value("video", "extended_resolution_range", false))
	foveated_encoding = bool(config.get_value("video", "foveated_encoding", false))
	var saved_codec := int(config.get_value("video", "codec_choice", -1))
	codec_choice = saved_codec if saved_codec in VideoEncodingOptions.CHOICES else -1
	var saved_profiles = config.get_value("video", "codec_bitrates", {})
	if saved_profiles is Dictionary:
		for choice in VideoEncodingOptions.CHOICES:
			var value = saved_profiles.get(str(choice))
			if value is int and value >= 0: codec_bitrates[str(choice)] = VideoEncodingOptions.clamp_bitrate(value, choice, 8)
	var size := int(config.get_value("video", "eye_size", _default_eye_size))
	var bitrate := int(config.get_value("video", "bitrate_mbps", _default_bitrate_mbps))
	eye_size = size if size == 0 or size in EYE_SIZES else _default_eye_size
	if config.has_section_key("video", "resolution_percent"):
		var percent := int(config.get_value("video", "resolution_percent", 100))
		resolution_percent = percent if (percent >= 50 and percent <= 150) or percent == 0 else 100
	elif config.has_section_key("video", "eye_size") and (size == 0 or size in EYE_SIZES):
		resolution_percent = 0 # Preserve the user's existing explicit resolution.
	if codec_choice == -1 and _default_codec == VideoEncodingOptions.H264 and bitrate > VideoEncodingOptions.maximum_bitrate(VideoEncodingOptions.H264): codec_choice = VideoEncodingOptions.H264_PLUS
	bitrate_mbps = VideoEncodingOptions.clamp_bitrate(bitrate if bitrate >= 0 else _default_bitrate_mbps, effective_codec_choice(), 8)
	sharpen = clampi(int(config.get_value("video", "sharpen", 0)), 0, 2)
	sampling = clampi(int(config.get_value("video", "sampling", 0)), 0, 2)

func save_to(path: String = PATH) -> Error:
	var config := ConfigFile.new()
	config.set_value("video", "codec_choice", codec_choice)
	config.set_value("video", "codec_bitrates", codec_bitrates)
	config.set_value("video", "eye_size", eye_size)
	config.set_value("video", "resolution_percent", resolution_percent)
	config.set_value("video", "extended_resolution_range", extended_resolution_range)
	config.set_value("video", "bitrate_mbps", bitrate_mbps)
	config.set_value("video", "sharpen", sharpen)
	config.set_value("video", "sampling", sampling)
	config.set_value("video", "foveated_encoding", foveated_encoding)
	return config.save(path)

static func valid_eye_size(size: int) -> bool:
	return size >= 256 and size <= 4096 and size % 16 == 0

static func recommended_eye_size(backend) -> int:
	if backend == null or not backend.has_method("get_pcvr_recommended_eye_size"): return 0
	var recommended: Vector2i = backend.get_pcvr_recommended_eye_size()
	# The current transport is square per eye: cover both recommended axes.
	return maxi(recommended.x, recommended.y)

static func recommended_eye_dimensions(backend) -> Vector2i:
	if backend == null or not backend.has_method("get_pcvr_recommended_eye_size"): return Vector2i.ZERO
	return backend.get_pcvr_recommended_eye_size()

## The PCVR rate to offer. Automatic XR (a discovered Meteor) sets no rate, so every headset
## gets STREAM_FPS; only a developer config's explicit rate overrides it, except on Quest 3,
## which always streams at 72 Hz.
static func offer_rate(configured_hz: int, quest3: bool) -> int:
	if quest3 or configured_hz <= 0:
		return STREAM_FPS
	return configured_hz

static func panel_eye_dimensions(device: String) -> Vector2i:
	match device.strip_edges().to_lower():
		"eureka": return Vector2i(2064,2208) # Quest 3
		"hollywood", "panther": return Vector2i(1832,1920) # Quest 2 / 3S
		"seacliff": return Vector2i(1800,1920) # Quest Pro
	return Vector2i.ZERO

static func reference_eye_dimensions(backend, stream_backend = null) -> Vector2i:
	if stream_backend != null and stream_backend.has_method("get_device_model"):
		var panel := panel_eye_dimensions(stream_backend.get_device_model())
		if panel != Vector2i.ZERO: return panel
	return recommended_eye_dimensions(backend)

func effective_eye_dimensions(profile_size: int, recommended: Vector2i, max_frame := Vector2i.ZERO) -> Vector2i:
	var dimensions: Vector2i
	if resolution_percent > 0 and recommended.x > 0 and recommended.y > 0:
		# One common scale preserves the reference ratio even at the size cap.
		var scale := minf(resolution_percent / 100.0, 4096.0 / maxi(recommended.x, recommended.y))
		dimensions = Vector2i(clampi(int(ceil(recommended.x * scale / 16.0)) * 16, 256, 4096),
			clampi(int(ceil(recommended.y * scale / 16.0)) * 16, 256, 4096))
	else:
		var legacy := effective_eye_size(profile_size)
		dimensions = Vector2i(legacy, legacy)
	return fit_encoder_frame(dimensions, max_frame)

## The largest H.264 frame: NVENC, AMF and VA-API all stop at 4096 per side for H.264,
## whatever they allow for HEVC, and Meteor doesn't report NVENC's limit.
const H264_MAX_FRAME := Vector2i(4096, 4096)
const DECODER_MIMES := {"h264": "video/avc", "h265": "video/hevc"}
static var _decode_cache := {}

## Eyes for the next session, within what both ends can handle: the host's encoder
## (max_frame, tightened to H264_MAX_FRAME for H.264) and the headset's decoder at fps.
## decodable(frame_width, frame_height) -> bool; null asks this headset's decoders.
func session_eye_dimensions(profile_size: int, recommended: Vector2i, max_frame: Vector2i, codec: String, fps: int, decodable = null) -> Vector2i:
	var eyes := effective_eye_dimensions(profile_size, recommended, encoder_frame_limit(max_frame, codec))
	if decodable == null: decodable = func(w: int, h: int) -> bool: return headset_can_decode(codec, w, h, fps)
	return fit_decoder(eyes, decodable)

static func encoder_frame_limit(max_frame: Vector2i, codec: String) -> Vector2i:
	if codec != "h264": return max_frame
	if max_frame.x <= 0 or max_frame.y <= 0: return H264_MAX_FRAME
	return Vector2i(mini(max_frame.x, H264_MAX_FRAME.x), mini(max_frame.y, H264_MAX_FRAME.y))

## Shrinks eyes (keeping their ratio, multiples of 16) until both side by side are decodable.
## A Quest 2 decodes H.264 4032 x 2112 at 72 fps at only half rate, for example.
static func fit_decoder(eyes: Vector2i, decodable: Callable) -> Vector2i:
	if decodable.call(eyes.x * 2, eyes.y): return eyes
	var scale := 1.0
	while scale > 0.25:
		scale -= 0.01
		var fitted := Vector2i(maxi(256, int(floor(eyes.x * scale / 16.0)) * 16), maxi(256, int(floor(eyes.y * scale / 16.0)) * 16))
		if decodable.call(fitted.x * 2, fitted.y): return fitted
	return eyes # Nothing fits: leave it to the decoder rather than guess.

## Asks Android whether a hardware decoder declares this size and rate. Unknown counts as
## yes, so a failed query never shrinks the picture. Off Android everything is decodable.
static func headset_can_decode(codec: String, width: int, height: int, fps: int) -> bool:
	return decode_rating(codec, width, height, fps) != 0

## 1: a hardware decoder is rated for it, 0: none is, -1: unknown (off Android, no
## hardware decoder, or the query failed).
static func decode_rating(codec: String, width: int, height: int, fps: int) -> int:
	var app = _android_app()
	if app == null or not DECODER_MIMES.has(codec): return -1
	var key := "%s/%dx%d@%d" % [codec, width, height, fps]
	if not _decode_cache.has(key):
		_decode_cache[key] = int(app.videoDecodeSupported(DECODER_MIMES[codec], width, height, float(fps)))
	return _decode_cache[key]

## One line for the session log: the headset's decoders and whether this frame fits them.
static func decoder_report(codec: String, eyes: Vector2i, fps: int) -> String:
	var app = _android_app()
	var decoders: String = str(app.videoDecoderSummary(DECODER_MIMES[codec])) if app != null and DECODER_MIMES.has(codec) else "not queried"
	var rating: int = decode_rating(codec, eyes.x * 2, eyes.y, fps)
	return "%s decoders: %s; %dx%d at %d fps rated: %s" % [codec, decoders, eyes.x * 2, eyes.y, fps,
		"yes" if rating == 1 else ("no" if rating == 0 else "unknown")]

static func _android_app() -> Object:
	if OS.get_name() != "Android" or not Engine.has_singleton("JavaClassWrapper"): return null
	return Engine.get_singleton("JavaClassWrapper").wrap("com.godot.game.GodotApp")

## Shrinks eyes (keeping their ratio, multiples of 16) until both, side by side, fit the host
## encoder's largest frame. Older GPUs stop at 4096 per side; ZERO means no known limit.
static func fit_encoder_frame(eyes: Vector2i, max_frame: Vector2i) -> Vector2i:
	if max_frame.x <= 0 or max_frame.y <= 0 or (eyes.x * 2 <= max_frame.x and eyes.y <= max_frame.y):
		return eyes
	var scale := minf(max_frame.x / (2.0 * eyes.x), float(max_frame.y) / eyes.y)
	return Vector2i(clampi(int(floor(eyes.x * scale / 16.0)) * 16, 256, 4096),
		clampi(int(floor(eyes.y * scale / 16.0)) * 16, 256, 4096))

func effective_eye_size(profile_size: int, recommended_size: int = 0) -> int:
	if resolution_percent > 0 and recommended_size > 0:
		# Encoder-friendly dimensions; bounded to 8192 x 4096 packed stereo.
		return clampi(int(ceil(float(recommended_size) * resolution_percent / 1600.0)) * 16, 256, 4096)
	return eye_size if eye_size in EYE_SIZES else profile_size

func cycle_resolution(_profile_size: int = 1024) -> void:
	if resolution_percent == 0:
		resolution_percent = 100
		return
	var choices: Array = EXTENDED_RESOLUTION_PERCENTAGES if extended_resolution_range else RESOLUTION_PERCENTAGES
	# Preserve the current value when ranges change; the next click advances
	# to the next available choice, even if the old value is off this grid.
	for percent in choices:
		if percent > resolution_percent:
			resolution_percent = percent
			return
	resolution_percent = choices[0]

func cycle_bitrate() -> void:
	bitrate_mbps = BITRATES[(BITRATES.find(bitrate_mbps) + 1) % BITRATES.size()]

func effective_codec_choice() -> int:
	return codec_choice if codec_choice in VideoEncodingOptions.CHOICES else _default_codec

func select_codec(choice: int) -> bool:
	if choice not in VideoEncodingOptions.CHOICES or choice == effective_codec_choice(): return false
	codec_bitrates[str(effective_codec_choice())] = bitrate_mbps
	codec_choice = choice
	bitrate_mbps = VideoEncodingOptions.clamp_bitrate(int(codec_bitrates.get(str(choice), bitrate_mbps)), choice, 8)
	return true

func set_bitrate(value: int) -> void:
	bitrate_mbps = VideoEncodingOptions.clamp_bitrate(value, effective_codec_choice(), 8)
	codec_bitrates[str(effective_codec_choice())] = bitrate_mbps
