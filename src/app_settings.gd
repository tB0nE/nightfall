class_name AppSettings
extends RefCounted

## Typed, side-effect-free application settings.
##
## Runtime controllers may react to these values, but this object deliberately
## owns no UI nodes, renderer objects, persistence paths, or platform checks.
## Runtime code reads this store directly; main.gd does not mirror these values.

const APP_STATE_VERSION := 1

var host: HostSettings = HostSettings.new()

const DEFAULT_BEZEL_ENABLED := true
const DEFAULT_PASSTHROUGH_ENABLED := true
## Auto (ScreenImageOptions.AUTO_MODE): trims black bars.
const DEFAULT_SCREEN_CROP_MODE := 6
const DEFAULT_BACKGROUND_MODE := 0
const DEFAULT_SHARPEN_MODE := 0
const DEFAULT_BRIGHTNESS_PCT := 0
const DEFAULT_CONTRAST_PCT := 100
const DEFAULT_GAMMA_PCT := 100
const DEFAULT_AMBIENT_MODE := 0
const DEFAULT_AMBIENT_COLOR := 0
const DEFAULT_BROWSER_RESOLUTION := 0 # 0=1080p, 1=1440p
const DEFAULT_CURSOR_MODE := 1
const DEFAULT_POINTER_STEADY := 1
const DEFAULT_DOUBLE_CLICK_MODE := 0
const DEFAULT_MOUSE_FOLLOWS_POINTER := false
const DEFAULT_HIGH_REFRESH_RATES := false
const DEFAULT_PASSTHROUGH_FADE_PCT := 0
const DEFAULT_TRACKING_MODE := 0
const DEFAULT_CODEC_PREFERENCE := 1
const DEFAULT_GRID_MODE_ENABLED := true
const DEFAULT_PERFORMANCE_OVERLAY_ENABLED := false
const DEFAULT_AI_3D_GPU_PRIORITY := 0
const DEFAULT_AUTO_RECONNECT_ENABLED := true
const DEFAULT_QUICK_START_ENABLED := false
const DEFAULT_AUDIO_BOOST_DB := 0
const DEFAULT_IDLE_TIMEOUT_MIN := 0
const DEFAULT_PIPEWIRE_RESTORE_TOKEN := ""
const DEFAULT_USB_LINK_ENABLED := false
const DEFAULT_HDR_ENABLED := false
## Multipath: also receive the stream over a second network (NF_MULTIPATH_REMOTE)
## when Nightfall Meteor offers it.
const DEFAULT_MULTIPATH_ENABLED := true
const DEFAULT_MICROPHONE_ENABLED := false
# Empty means "follow the OS language" (see Localization.resolve_language()).
const DEFAULT_LANGUAGE := ""

## Frame pacing on the headset (Android). Off: frames show as they're decoded.
## Low Latency: the two-phase latch (Nightfall discussion #127) evens out
## judder from frames landing near the headset's refresh, adding about 3 ms.
## Balanced: every frame waits for the next refresh, about a frame of delay.
const PACING_OFF := 0
const PACING_LOW_LATENCY := 1
const PACING_BALANCED := 2
const PACING_LABELS := ["Off", "Low Latency", "Balanced"]
# Low Latency by default: it held nearly every frame of a steady 120 fps
# stream where Off showed up to one in five twice (0.9.3 plan, 2026-12-22).
var frame_pacing := PACING_LOW_LATENCY:
	set(value):
		frame_pacing = clampi(value, PACING_OFF, PACING_BALANCED)
## Before 0.9.3 pacing was on or off; on meant Balanced. Kept for scripts.
var balanced_pacing: bool:
	get: return frame_pacing == PACING_BALANCED
	set(value): frame_pacing = PACING_BALANCED if value else PACING_OFF

var h264_high_bitrate := false
var extended_bitrate_limits := false:
	set(value):
		extended_bitrate_limits = value
		VideoEncodingOptions.extended_limits = value
var grip_scroll_enabled := false
var button_guide_enabled := true
var controller_models_enabled := true
var screen_crop_mode: int = DEFAULT_SCREEN_CROP_MODE
var screen_host_background: bool = false
var screen_key_mode: int = 0
var screen_key_tolerance: int = 1
## CRT look on the main screen: 0 off, 1 normal (TV-sized lines), 2 fine (monitor-sized lines).
var screen_crt_mode: int = 0

var bezel_enabled: bool = DEFAULT_BEZEL_ENABLED
var passthrough_enabled: bool = DEFAULT_PASSTHROUGH_ENABLED
var background_mode: int = DEFAULT_BACKGROUND_MODE
## The imported room a room Background shows (RoomLibrary id); "" for none.
var background_room: String = ""
var sharpen_mode: int = DEFAULT_SHARPEN_MODE
var brightness_pct: int = DEFAULT_BRIGHTNESS_PCT
var contrast_pct: int = DEFAULT_CONTRAST_PCT
var gamma_pct: int = DEFAULT_GAMMA_PCT
var ambient_gain: float = 1.0
var ambient_mode: int = DEFAULT_AMBIENT_MODE
var ambient_color: int = DEFAULT_AMBIENT_COLOR
## Screen Res (Settings > Display, Linux only): Auto renders each screen at the
## sharpness the headset can show (EyeResolution); strength 1-6 sets how far it
## may go below the stream's resolution. Auto 2 looked identical to Full on a
## Steam Frame.
const DEFAULT_EYE_RESOLUTION_STRENGTH := 2
var eye_resolution_auto: bool = true
var eye_resolution_strength: int = DEFAULT_EYE_RESOLUTION_STRENGTH
var browser_resolution: int = DEFAULT_BROWSER_RESOLUTION
## Hidden draws no VR pointer on stream screens, for Mouse Follows Pointer,
## where the PC's own cursor already shows where you point.
const CURSOR_MODE_HIDDEN := 2
var cursor_mode: int = DEFAULT_CURSOR_MODE
var pointer_steady: int = DEFAULT_POINTER_STEADY
var double_click_mode: int = DEFAULT_DOUBLE_CLICK_MODE
## Move the host cursor wherever the pointer is on the screen, without a click.
var mouse_follows_pointer: bool = DEFAULT_MOUSE_FOLLOWS_POINTER
## Offer the 200 and 207 Hz stream rates, which can glitch the headset.
var high_refresh_rates: bool = DEFAULT_HIGH_REFRESH_RATES
## How much to darken passthrough, in percent (PassthroughFade.FADE_VALUES).
var passthrough_fade_pct: int = DEFAULT_PASSTHROUGH_FADE_PCT
var tracking_mode: int = DEFAULT_TRACKING_MODE
var codec_preference: int = DEFAULT_CODEC_PREFERENCE
var grid_mode_enabled: bool = DEFAULT_GRID_MODE_ENABLED
var placement_grid_shape: int = 1
var placement_grid_spacing: float = 0.1
## Cylinder/sphere grids: 0 curves like a Slightly Curved screen, 100 bends
## it tightest (ScreenPlacementController.curve_factor()).
var placement_grid_curve: int = 0
## Lock Screens: secondary screens hide their grab bar, shortcuts and corners
## (and stop catching the pointer there), so only the primary moves the layout.
var secondary_screens_locked: bool = false
var performance_overlay_enabled: bool = DEFAULT_PERFORMANCE_OVERLAY_ENABLED
var ai_3d_gpu_priority: int = DEFAULT_AI_3D_GPU_PRIORITY
var auto_reconnect_enabled: bool = DEFAULT_AUTO_RECONNECT_ENABLED
var quick_start_enabled: bool = DEFAULT_QUICK_START_ENABLED
## Stream audio gain in dB, one of SettingsPersistence.AUDIO_BOOST_VALUES.
var audio_boost_db: int = DEFAULT_AUDIO_BOOST_DB
## Diagnostic Android output: 0 native (default), 1 AudioTrack.
var android_audio_output: int = 0
## Channels asked of the host: 2 stereo, or 6/8 for 5.1/7.1 played as virtual
## speakers around the screen (addons/nightfall-stream/src/audio/virtual_surround.h).
var surround_channels: int = 2
var idle_timeout_min: int = DEFAULT_IDLE_TIMEOUT_MIN
var pipewire_restore_token: String = DEFAULT_PIPEWIRE_RESTORE_TOKEN
var usb_link_enabled: bool = DEFAULT_USB_LINK_ENABLED
## Ask the host for an HDR10 stream (10-bit, PQ) and tone-map it for the
## headset, instead of the host squashing its HDR desktop to SDR.
var hdr_enabled: bool = DEFAULT_HDR_ENABLED
var multipath_enabled: bool = DEFAULT_MULTIPATH_ENABLED
## Send the headset microphone to Nightfall Meteor (MeteorMicrophone).
var microphone_enabled: bool = DEFAULT_MICROPHONE_ENABLED
# Not reset with the other general settings: a settings reset should not
# switch the menus to another language.
var language: String = DEFAULT_LANGUAGE

func reset_display() -> void:
	screen_crop_mode = DEFAULT_SCREEN_CROP_MODE
	screen_host_background = false
	screen_key_mode = 0
	screen_key_tolerance = 1
	screen_crt_mode = 0
	bezel_enabled = DEFAULT_BEZEL_ENABLED
	passthrough_enabled = DEFAULT_PASSTHROUGH_ENABLED
	background_mode = DEFAULT_BACKGROUND_MODE
	background_room = ""
	sharpen_mode = DEFAULT_SHARPEN_MODE
	brightness_pct = DEFAULT_BRIGHTNESS_PCT
	contrast_pct = DEFAULT_CONTRAST_PCT
	gamma_pct = DEFAULT_GAMMA_PCT
	ambient_gain = 1.0
	ambient_mode = DEFAULT_AMBIENT_MODE
	ambient_color = DEFAULT_AMBIENT_COLOR

func reset_general() -> void:
	grip_scroll_enabled = false
	button_guide_enabled = true
	controller_models_enabled = true
	browser_resolution = DEFAULT_BROWSER_RESOLUTION
	cursor_mode = DEFAULT_CURSOR_MODE
	pointer_steady = DEFAULT_POINTER_STEADY
	double_click_mode = DEFAULT_DOUBLE_CLICK_MODE
	mouse_follows_pointer = DEFAULT_MOUSE_FOLLOWS_POINTER
	high_refresh_rates = DEFAULT_HIGH_REFRESH_RATES
	passthrough_fade_pct = DEFAULT_PASSTHROUGH_FADE_PCT
	tracking_mode = DEFAULT_TRACKING_MODE
	h264_high_bitrate = false
	extended_bitrate_limits = false
	codec_preference = DEFAULT_CODEC_PREFERENCE
	grid_mode_enabled = DEFAULT_GRID_MODE_ENABLED
	placement_grid_shape = 1
	placement_grid_spacing = 0.1
	placement_grid_curve = 0
	secondary_screens_locked = false
	performance_overlay_enabled = DEFAULT_PERFORMANCE_OVERLAY_ENABLED
	ai_3d_gpu_priority = DEFAULT_AI_3D_GPU_PRIORITY
	auto_reconnect_enabled = DEFAULT_AUTO_RECONNECT_ENABLED
	quick_start_enabled = DEFAULT_QUICK_START_ENABLED
	audio_boost_db = DEFAULT_AUDIO_BOOST_DB
	android_audio_output = 0
	surround_channels = 2
	microphone_enabled = DEFAULT_MICROPHONE_ENABLED
	idle_timeout_min = DEFAULT_IDLE_TIMEOUT_MIN
	pipewire_restore_token = DEFAULT_PIPEWIRE_RESTORE_TOKEN
	usb_link_enabled = DEFAULT_USB_LINK_ENABLED
	hdr_enabled = DEFAULT_HDR_ENABLED
	multipath_enabled = DEFAULT_MULTIPATH_ENABLED
