extends SceneTree

## Channel layouts asked of the host, and the screen's direction from the head
## for virtual surround.

func _near(a: float, b: float) -> bool:
	return absf(a - b) < 1e-4

func _initialize() -> void:
	# Moonlight's audio configurations and launch values.
	assert(VirtualSurroundMath.audio_configuration(2) == 0x0302CA)
	assert(VirtualSurroundMath.audio_configuration(6) == 0x3F06CA)
	assert(VirtualSurroundMath.audio_configuration(8) == 0x63F08CA)
	assert(VirtualSurroundMath.audio_configuration(5) == 0x0302CA)
	assert(VirtualSurroundMath.surround_audio_info(2) == 196610) # Sunshine's default.
	assert(VirtualSurroundMath.surround_audio_info(6) == 0x3F0006)
	assert(VirtualSurroundMath.surround_audio_info(8) == 0x63F0008)

	var screen := Vector3(0, 1.5, -2)
	var head := Transform3D(Basis(), Vector3(0, 1.6, 0))
	assert(_near(VirtualSurroundMath.screen_azimuth(head, screen), 0.0))
	# Turn the head 90 degrees left: the screen is now to the right.
	var left := Transform3D(Basis(Vector3.UP, PI / 2), head.origin)
	assert(_near(VirtualSurroundMath.screen_azimuth(left, screen), PI / 2))
	var right := Transform3D(Basis(Vector3.UP, -PI / 2), head.origin)
	assert(_near(VirtualSurroundMath.screen_azimuth(right, screen), -PI / 2))
	# Tilting the head up or rolling it doesn't move the screen sideways.
	var tilted := Transform3D(Basis(Vector3.RIGHT, 0.6) * Basis(Vector3.FORWARD, 0.3), head.origin)
	assert(absf(VirtualSurroundMath.screen_azimuth(tilted, screen)) < 0.35)
	var up := Transform3D(Basis(Vector3.RIGHT, 0.6), head.origin)
	assert(_near(VirtualSurroundMath.screen_azimuth(up, screen), 0.0))
	# Looking straight down still knows which way the face points.
	var down := Transform3D(Basis(Vector3.UP, PI / 2) * Basis(Vector3.RIGHT, -PI / 2), head.origin)
	assert(_near(VirtualSurroundMath.screen_azimuth(down, screen), PI / 2))
	# Screen behind.
	assert(_near(absf(VirtualSurroundMath.screen_azimuth(head, Vector3(0, 1.5, 2))), PI))

	# Saved settings only take known layouts.
	var config := ConfigFile.new()
	var settings := AppSettings.new()
	SettingsPersistence.read_app(config, settings, false, [0])
	assert(settings.surround_channels == 2) # Stereo unless chosen.
	settings.surround_channels = 8
	SettingsPersistence.write_app(config, settings)
	var loaded := AppSettings.new()
	SettingsPersistence.read_app(config, loaded, false, [0])
	assert(loaded.surround_channels == 8)
	config.set_value("stream", "surround_channels", 5)
	SettingsPersistence.read_app(config, loaded, false, [0])
	assert(loaded.surround_channels == 2)
	print("PASS: virtual surround layouts and head direction")
	quit()
