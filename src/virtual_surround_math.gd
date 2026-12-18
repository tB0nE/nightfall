class_name VirtualSurroundMath
extends RefCounted

## Channel layouts and head direction for virtual surround
## (addons/nightfall-stream/src/audio/virtual_surround.h).

## Moonlight's channel masks: stereo, 5.1, 7.1.
const CHANNEL_MASKS := {2: 0x3, 6: 0x3F, 8: 0x63F}

## moonlight-common-c's MAKE_AUDIO_CONFIGURATION(channels, mask).
static func audio_configuration(channels: int) -> int:
	if not CHANNEL_MASKS.has(channels): channels = 2
	return (CHANNEL_MASKS[channels] << 16) | (channels << 8) | 0xCA

## The launch request's surroundAudioInfo: mask << 16 | channel count, as
## Moonlight sends it (SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION).
static func surround_audio_info(channels: int) -> int:
	if not CHANNEL_MASKS.has(channels): channels = 2
	return (CHANNEL_MASKS[channels] << 16) | channels

## Where the screen is, seen from the head: radians, 0 straight ahead,
## positive to the right. Only the horizontal direction counts.
static func screen_azimuth(head: Transform3D, screen_position: Vector3) -> float:
	var to_screen := screen_position - head.origin
	to_screen.y = 0.0
	var forward := -head.basis.z
	forward.y = 0.0
	if forward.length_squared() < 0.01:
		# Looking straight down or up: the top of the head points the way the face did.
		forward = head.basis.y * (1.0 if head.basis.z.y > 0.0 else -1.0)
		forward.y = 0.0
	if to_screen.length_squared() < 1e-8 or forward.length_squared() < 1e-8:
		return 0.0
	forward = forward.normalized()
	var right := Vector3(-forward.z, 0.0, forward.x)
	return atan2(to_screen.dot(right), to_screen.dot(forward))
