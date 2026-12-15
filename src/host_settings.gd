class_name HostSettings
extends RefCounted

## Settings associated with the currently selected streaming host.
## Screen layout and physical placements remain owned by their typed layout
## objects; this class holds only scalar stream and AI-3D preferences.

const HOST_STATE_VERSION := 1
const MIN_MANUAL_BITRATE_MBPS := 5
const MAX_MANUAL_BITRATE_MBPS := 1000 # Absolute storage/wire ceiling; codec UI policy is lower by default.

## New hosts: 72 fps (72 Hz on Quest), and AI 3D on Auto.
const DEFAULT_STREAM_FPS := 72
const DEFAULT_AI_3D_SPEED := 1

var stream_fps: int = DEFAULT_STREAM_FPS
var resolution_scale_pct: int = 100
var native_resolution: Vector2i = Vector2i(1920, 1080)
var is_polaris_host: bool = false
var default_resolution_selected := false
var resolution_idx: int = 1
var codec_bitrates: Dictionary = {} # UI codec ID -> manual Mbps; 0 is Auto.
var bitrate_mbps: int = 0 # 0 keeps legacy preset/Auto selection.
var bitrate_idx: int = -1
var double_h: bool = false
## 0=Off, 1=Stretch, 2=Crop.
var sbs_mode: int = 0
var sbs_last_mode: int = 1
## Index into SettingsController.ai_3d_models.
var ai_3d_model: int = 0
## Android depth GPU API: 0=OpenCL, 1=OpenGL. Ignored while Model is Auto.
var ai_3d_gpu_api: int = 0
## 0=Off, 1=Auto, 2=Fast, 3=Standard.
var ai_3d_speed: int = DEFAULT_AI_3D_SPEED
## 0=Off, 1=DMap-Final, 2=DMap-Raw, 3=DMap-Input, 4=DMap-Warp.
var ai_3d_debug: int = 0
## User-facing, session-only view of the final depth map consumed by the warp.
## This is separate from ai_3d_debug so release builds expose only Normal/Final
## while development builds retain the full Raw/Input/Warp diagnostic cycle.
var ai_3d_depth_view: bool = false
## Android warp diagnostic: 0=Off, 1=Raw, 2=Spatial, 3=Guided, 4=Occlusion, 5=Full.
var ai_3d_process_debug: int = 5
## Last active AI-3D mode, used when the display toggle is turned back on.
var ai_3d_last_mode: int = 1
## Matches DepthBridge's 1=CPU and 2=GPU values.
var ai_3d_backend_pref: int = 2
## Depth inference update-rate cap in Hz.
var ai_3d_hz_cap: int = 20
## Percentage multiplier over the renderer's tuned parallax baseline.
var ai_3d_separation_pct: int = 75
## Depth fraction that appears at the screen plane, expressed as a percentage.
var ai_3d_convergence_pct: int = 50
## Cursor correction over AI-warped video: -1=Left, 0=Default, 1=Right.
var ai_3d_cursor_position: int = 0
## Delay native Android video by the measured depth age so both represent the same frame.
var ai_3d_depth_sync: bool = false
## Native Android boundary alignment and tangent-only contour cleanup.
var ai_3d_edge_alignment: bool = true
var ai_3d_contour_cleanup: bool = true
## The user picked an on-device model while this host's Nightfall Meteor
## offered depth; stays until they pick Meteor again.
var ai_3d_meteor_declined: bool = false
## True when Meteor's bundled host has the SunshineVDD virtual display driver
## installed. Gates the Virtual button in the Monitors tab.
var virtual_display_installed: bool = false
## Maximum number of virtual monitors Meteor supports (0 when unavailable).
var virtual_display_max_count: int = 0
## Virtual monitors the user asked this host for; sent with every launch so the
## host creates that many (the host only keeps the setting for the session).
var virtual_display_count: int = 0
## Capture only the virtual monitors; the physical ones stay on the desk and out of the stream.
var virtual_only: bool = false
## Connection Settings: the screen the next connection starts on, cleared once
## used. "" as the last stream had it, "physical:<output>" that PC monitor
## alone ("physical:" the PC's main one), "virtual" one virtual monitor alone
## (needs Meteor).
var start_screen: String = ""
## The virtual monitor's size; zero is the size of the PC's main monitor.
var start_virtual_size: Vector2i = Vector2i.ZERO
## The virtual monitor's refresh in hertz; 0 leaves it to the PC.
var start_virtual_refresh: int = 0
## The PC makes virtual monitors at the refresh asked for (from its last screen plan).
var virtual_refresh_supported: bool = false
## The PC's monitors as the last stream found them: {label, width, height, primary}.
var known_monitors: Array = []
## What the last stream's primary screen was, for Connection Settings.
## {virtual, label, width, height}; empty before the first stream.
var last_primary: Dictionary = {}
