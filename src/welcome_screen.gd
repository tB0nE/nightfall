class_name WelcomeScreen
extends RefCounted

var main: Node3D
var mdns_browsing: bool = false
var wol_sender: WolSender = WolSender.new()
var _xr_control: RefCounted
var app_picker: AppPicker
var server_picker: RefCounted
var connection_settings: RefCounted
var _auto_retry := 0.0
## The last server, for start-up (main.gd reads it too).
var last_connection_path := "user://last_connection.cfg"
var _auto_suppressed := false
## The picture behind the welcome menu, and its per-eye map from
## tools/welcome_stereo.py (null when it has none).
var background_picture: Texture2D
var background_stereo_map: Texture2D
var _background_rect: TextureRect
var _background_drawn_by_layers := false

## While the screen layers draw the picture themselves, one view per eye
## (CompositionLayerManager.sync_welcome_backgrounds()), the welcome viewport
## holds only the menu, over a transparent background.
func set_background_drawn_by_layers(on: bool) -> void:
	_background_drawn_by_layers = on
	if is_instance_valid(_background_rect):
		_background_rect.visible = not on
	main.welcome_viewport.transparent_bg = on

func resume_auto_xr() -> void:
	_auto_suppressed = false
	_auto_retry = 2.0

func process_auto_xr(delta: float) -> void:
	if not main.is_streaming:
		_auto_suppressed = false
		if _xr_control and _xr_control.state == "watching": _xr_control.cancel()
		return
	_auto_retry -= delta
	if _auto_retry > 0 or _auto_suppressed: return
	# An established watcher already owns discovery. Do not reload its config
	# and enumerate hosts on every rendered desktop frame.
	if _xr_control != null and _xr_control.state not in ["idle", "failed"]: return
	_auto_retry = 5.0
	if not main.pcvr_test.available: return
	if main.pcvr_test.application_paused or main.pcvr_test.standby_active or main.pcvr_test.is_exclusive(): return
	if main.pcvr_handover.state != main.pcvr_handover.State.IDLE: return
	# Watching/authentication does not change the desktop workspace.
	if main.session_lifecycle.phase != SessionLifecycle.Phase.STREAMING: return
	var control = get_xr_control()
	var config: ConfigFile = control.current_config()
	if config == null: return
	if not bool(config.get_value("host","auto_xr",true)) or not bool(config.get_value("host","handover_on_ready",false)) or not bool(config.get_value("host","relay",false)): return
	var address := str(config.get_value("host","address",""))
	var same_host := false
	for host in main.stream_backend.get_hosts():
		if host.get("id") == main.current_host_id and address in [host.get("localaddress",""),host.get("remoteaddress","")]: same_host = true
	if not same_host: return
	if control.state not in ["idle","failed"]: return
	_auto_retry = 5.0
	control.connect_offer(true)

func _init(owner: Node3D):
	app_picker = AppPicker.new(owner, self)
	server_picker = preload("res://src/server_picker.gd").new(self)
	connection_settings = preload("res://src/connection_settings_page.gd").new(self)
	main = owner

func xr_settings_available() -> bool:
	# Show setup before approval; depth-only discovery still exposes no PCVR UI.
	return main.is_streaming and _xr_control != null and (_xr_control.state in ["watching", "prepared"] or _xr_control.discovered_service_available())

func xr_encoder_capabilities() -> Dictionary:
	return _xr_control.encoder_capabilities if _xr_control != null else {}

func xr_foveation_available() -> bool:
	return _xr_control != null and _xr_control.foveation_available()

func update_xr_foveation(enabled: bool) -> bool:
	return _xr_control != null and _xr_control.queue_foveation(enabled)

func update_xr_bitrate(mbps: int) -> bool:
	return _xr_control != null and _xr_control.has_method("queue_bitrate") and _xr_control.queue_bitrate(mbps)

func xr_bitrate_message() -> String:
	if _xr_control == null: return ""
	var text = _xr_control.get("bitrate_message")
	var foveation = _xr_control.get("foveation_message")
	var messages := PackedStringArray()
	if text != null and not str(text).is_empty(): messages.append(str(text))
	if foveation != null and not str(foveation).is_empty(): messages.append(str(foveation))
	return " • ".join(messages)

func build_welcome_ui():
	cancel_xr_control()
	var root = main.welcome_viewport.get_node("WelcomeRoot")
	for child in root.get_children():
		child.queue_free()

	var twilight_images = [
		"res://src/assets/early_twilight.png",
		"res://src/assets/late_twilight.png",
		"res://src/assets/twilight_of_life.png",
		"res://src/assets/jungle_twlight.png",
	]
	var picture_path: String = twilight_images[randi() % twilight_images.size()]
	background_picture = load(picture_path)
	# Made by tools/welcome_stereo.py; without one the picture stays flat.
	var map_path := picture_path.get_basename() + ".stereo.png"
	background_stereo_map = load(map_path) if ResourceLoader.exists(map_path) else null
	var bg = TextureRect.new()
	bg.name = "WelcomeBackground"
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	bg.texture = background_picture
	bg.expand_mode = TextureRect.EXPAND_FIT_WIDTH_PROPORTIONAL
	bg.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(bg)
	_background_rect = bg
	set_background_drawn_by_layers(_background_drawn_by_layers)
	if main.comp:
		main.comp.refresh_welcome_backgrounds()

	var screens = Node.new()
	screens.name = "Screens"
	root.add_child(screens)

	build_welcome_screen(screens)
	build_setup_screen(screens)
	build_server_screen(screens)
	connection_settings.build(screens)
	build_ip_screen(screens)
	build_pin_screen(screens)
	app_picker.build(screens)
	build_language_picker(root)
	build_notice(root)
	if OS.has_feature("android"):
		build_browser_picker(root)

	show_welcome_screen("welcome")

# Why the last connection failed. A failed launch returns to the welcome
# screens, where the in-stream menu's status line isn't visible.
func build_notice(root: Control) -> void:
	var panel := PanelContainer.new()
	panel.name = "WelcomeNotice"
	panel.anchor_left = 0.5
	panel.anchor_right = 0.5
	panel.offset_left = -560
	panel.offset_right = 560
	panel.offset_top = 104
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.visible = false
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.05, 0.04, 0.02, 0.82)
	style.border_color = Color(1.0, 0.75, 0.3, 0.9)
	style.set_border_width_all(2)
	style.set_corner_radius_all(16)
	style.set_content_margin_all(20)
	panel.add_theme_stylebox_override("panel", style)
	var label := Label.new()
	label.name = "NoticeText"
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.add_theme_font_size_override("font_size", 28)
	label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.55))
	panel.add_child(label)
	root.add_child(panel)

func show_notice(text: String) -> void:
	var panel = main.welcome_viewport.get_node_or_null("WelcomeRoot/WelcomeNotice")
	if not panel:
		return
	panel.get_node("NoticeText").text = text
	panel.visible = not text.is_empty()

func clear_notice() -> void:
	show_notice("")

func get_xr_control() -> RefCounted:
	# Welcome and the in-stream DEV entry share one lease and one receiver.
	if not _xr_control:
		_xr_control = preload("res://src/meteor_xr_control.gd").new(main)
		_xr_control.library_open_requested.connect(func(): main.ui_controller.open_vr_apps())
	return _xr_control

func request_xr_control() -> void:
	var control = get_xr_control()
	if control.state not in ["idle", "failed", "offered"]: return
	var config: ConfigFile = control.current_config()
	if config == null: return
	var reason := _xr_entry_busy_reason(config)
	if not reason.is_empty():
		control.message = reason
		control.changed.emit()
		return
	if control.state == "offered": control.accept_offer()
	else: control.connect_offer()

func _xr_entry_busy_reason(config: ConfigFile) -> String:
	# An in-stream entry must never fall through to the old exclusive test,
	# which is deliberately restricted to a clean welcome workspace.
	var handover := bool(config.get_value("host", "handover_on_ready", false))
	return main.pcvr_test.standby_busy_reason() if handover else main.pcvr_test.busy_reason()

func cancel_xr_control(stop_projection: bool = true, suppress_auto: bool = true) -> void:
	# Native teardown also closes this connection. Ending a game must not
	# disable detection of the next game; an explicit user cancel still does.
	if suppress_auto: _auto_suppressed = true
	else: _auto_retry = maxf(_auto_retry, 1.0)
	if _xr_control: _xr_control.cancel(stop_projection)

func retains_xr_lease_during_timing_transition() -> bool:
	return _xr_control != null and _xr_control.retains_lease_during_timing_transition()

# Browser dropdown in the top-left corner, opposite the language picker. The
# options open below the toggle, so the toggle never moves.
func build_browser_picker(root: Control) -> void:
	# In-viewport buttons rather than a popup Window, so XR input reaches
	# every option without another composition layer.
	var picker := VBoxContainer.new()
	picker.name = "BrowserPicker"
	picker.position = Vector2(24, 24)
	picker.add_theme_constant_override("separation", 8)
	root.add_child(picker)
	var toggle := Button.new()
	toggle.name = "BrowserToggle"
	toggle.text = Localization.t("Open Browser") + " ▾"
	toggle.custom_minimum_size = Vector2(360, 64)
	toggle.add_theme_font_size_override("font_size", 26)
	picker.add_child(toggle)
	var options := VBoxContainer.new()
	options.name = "BrowserOptions"
	options.add_theme_constant_override("separation", 8)
	options.visible = false
	picker.add_child(options)
	for entry in [["Open browser here", false], ["New browser screen", true]]:
		var separate: bool = entry[1]
		var option := Button.new()
		option.text = Localization.t(entry[0])
		option.custom_minimum_size = Vector2(360, 64)
		option.add_theme_font_size_override("font_size", 26)
		options.add_child(option)
		option.pressed.connect(func():
			options.hide()
			if separate: main.screen_sources.add_browser_screen()
			else: main.screen_sources.choose_source(ScreenContentTab.BROWSER))
	toggle.pressed.connect(func():
		for i in options.get_child_count():
			options.get_child(i).disabled = not (main.screen_sources.can_add_browser_screen() if i == 1 else main.screen_sources.can_open_browser())
		options.visible = not options.visible)

# Language dropdown in the top-right corner, so a new user can switch language
# before reaching the in-stream Settings page. It is a plain grid of buttons rather
# than an OptionButton, whose popup is a separate window that the projected XR
# pointer can't reach.
func build_language_picker(root: Control):
	var picker = VBoxContainer.new()
	picker.name = "LanguagePicker"
	picker.add_theme_constant_override("separation", 4)
	picker.anchor_left = 1.0
	picker.anchor_right = 1.0
	picker.offset_left = -720
	picker.offset_right = -24
	picker.offset_top = 24
	picker.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(picker)

	var toggle = Button.new()
	toggle.name = "LanguageToggle"
	toggle.custom_minimum_size = Vector2(260, 56)
	toggle.add_theme_font_size_override("font_size", 24)
	toggle.add_theme_color_override("font_color", Color(1, 1, 1, 0.7))
	toggle.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	toggle.size_flags_horizontal = Control.SIZE_SHRINK_END
	picker.add_child(toggle)

	var options = GridContainer.new()
	options.name = "LanguageOptions"
	options.columns = 3
	options.add_theme_constant_override("h_separation", 6)
	options.add_theme_constant_override("v_separation", 6)
	options.size_flags_horizontal = Control.SIZE_SHRINK_END
	options.visible = false
	options.mouse_filter = Control.MOUSE_FILTER_IGNORE
	picker.add_child(options)
	for language in Localization.LANGUAGES:
		var code: String = language["code"]
		var option = Button.new()
		option.text = language["name"]
		option.custom_minimum_size = Vector2(228, 56)
		option.add_theme_font_size_override("font_size", 24)
		option.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		options.add_child(option)
		option.pressed.connect(func():
			options.visible = false
			main.settings_controller.set_language(code)
		)
	toggle.pressed.connect(func(): options.visible = not options.visible)
	_update_language_toggle()

func _update_language_toggle():
	var toggle = main.welcome_viewport.get_node_or_null("WelcomeRoot/LanguagePicker/LanguageToggle")
	if toggle:
		toggle.text = "%s  \u25BC" % Localization.language_name(Localization.current())

## Labels and buttons translate themselves; this refreshes text composed at
## runtime after a language change.
func retranslate():
	_update_language_toggle()
	refresh_app_display()

func build_welcome_screen(parent: Node):
	var screen = VBoxContainer.new()
	screen.name = "WelcomeScreen"
	screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	screen.add_theme_constant_override("separation", 0)
	screen.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(screen)

	var top_spacer = Control.new()
	top_spacer.custom_minimum_size = Vector2(0, 120)
	top_spacer.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	top_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(top_spacer)

	var title = Label.new()
	title.text = "Nightfall"
	title.add_theme_font_size_override("font_size", 72)
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(title)

	var subtitle = Label.new()
	subtitle.text = "VR Desktop Streaming"
	subtitle.add_theme_font_size_override("font_size", 24)
	subtitle.add_theme_color_override("font_color", Color(1, 1, 1, 0.5))
	subtitle.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	subtitle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(subtitle)

	var mid_spacer = Control.new()
	mid_spacer.custom_minimum_size = Vector2(0, 0)
	mid_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(mid_spacer)

	var server_info = VBoxContainer.new()
	server_info.add_theme_constant_override("separation", 2)
	server_info.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	server_info.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(server_info)

	var host_label = Label.new()
	host_label.name = "WelcomeHostName"
	host_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	host_label.add_theme_font_size_override("font_size", 32)
	host_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	host_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	server_info.add_child(host_label)

	var ip_label = Label.new()
	ip_label.name = "WelcomeHostIP"
	ip_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	ip_label.add_theme_font_size_override("font_size", 20)
	ip_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.4))
	ip_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	ip_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	server_info.add_child(ip_label)

	var btn_spacer = Control.new()
	btn_spacer.custom_minimum_size = Vector2(0, 0)
	btn_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(btn_spacer)

	# The selected app's cover (refresh_app_display()) beside the buttons.
	# Pressing the cover opens the app picker.
	var main_row = HBoxContainer.new()
	main_row.name = "WelcomeMain"
	main_row.add_theme_constant_override("separation", 60)
	main_row.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	main_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(main_row)

	var cover_btn = Button.new()
	cover_btn.name = "WelcomeAppCover"
	cover_btn.custom_minimum_size = Vector2(300, 440)
	cover_btn.flat = true
	cover_btn.focus_mode = Control.FOCUS_NONE
	main_row.add_child(cover_btn)
	var cover_box = VBoxContainer.new()
	cover_box.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	cover_box.add_theme_constant_override("separation", 8)
	cover_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cover_btn.add_child(cover_box)
	var pc_icon = TextureRect.new()
	pc_icon.name = "WelcomeAppCoverImage"
	pc_icon.texture = load("res://src/assets/pc_icon.svg")
	pc_icon.custom_minimum_size = Vector2(280, 373)
	pc_icon.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	pc_icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	pc_icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	pc_icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cover_box.add_child(pc_icon)
	var app_name_label = Label.new()
	app_name_label.name = "WelcomeAppName"
	app_name_label.add_theme_font_size_override("font_size", 24)
	app_name_label.add_theme_color_override("font_color", Color(1, 1, 1, 0.8))
	app_name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	app_name_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	app_name_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	app_name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cover_box.add_child(app_name_label)

	var buttons = VBoxContainer.new()
	buttons.name = "WelcomeButtons"
	buttons.alignment = BoxContainer.ALIGNMENT_CENTER
	buttons.add_theme_constant_override("separation", 0)
	buttons.mouse_filter = Control.MOUSE_FILTER_IGNORE
	main_row.add_child(buttons)

	var connect_btn = Button.new()
	connect_btn.name = "WelcomeConnect"
	connect_btn.custom_minimum_size = Vector2(400, 80)
	connect_btn.add_theme_font_size_override("font_size", 32)
	connect_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	connect_btn.text = "Connect"
	buttons.add_child(connect_btn)

	# Which screen a connection to this PC starts on.
	var settings_btn = Button.new()
	settings_btn.name = "WelcomeConnectionSettings"
	settings_btn.custom_minimum_size = Vector2(400, 60)
	settings_btn.add_theme_font_size_override("font_size", 24)
	settings_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.8))
	settings_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	settings_btn.text = "Select Monitor"
	settings_btn.visible = false
	var settings_gap = Control.new()
	settings_gap.name = "ConnectionSettingsGap"
	settings_gap.custom_minimum_size = Vector2(0, 10)
	settings_gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	settings_gap.visible = false
	buttons.add_child(settings_gap)
	buttons.add_child(settings_btn)
	settings_btn.pressed.connect(func(): show_welcome_screen("connection"))

	# Nightfall works without a PC too: the browser needs no host.
	var browser_btn = Button.new()
	browser_btn.name = "WelcomeBrowser"
	browser_btn.custom_minimum_size = Vector2(400, 60)
	browser_btn.add_theme_font_size_override("font_size", 24)
	browser_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.8))
	browser_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	browser_btn.text = "Start Browser"
	browser_btn.visible = OS.has_feature("android")
	var browser_gap = Control.new()
	browser_gap.custom_minimum_size = Vector2(0, 10)
	browser_gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	browser_gap.visible = browser_btn.visible
	buttons.add_child(browser_gap)
	buttons.add_child(browser_btn)

	var wol_btn = Button.new()
	wol_btn.name = "WelcomeWol"
	wol_btn.custom_minimum_size = Vector2(400, 60)
	wol_btn.add_theme_font_size_override("font_size", 24)
	wol_btn.add_theme_color_override("font_color", Color(0.4, 0.7, 1.0, 0.8))
	wol_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	wol_btn.text = "Wake PC"
	wol_btn.visible = false
	buttons.add_child(wol_btn)

	var spacer1 = Control.new()
	spacer1.name = "Spacer1"
	spacer1.custom_minimum_size = Vector2(0, 10)
	spacer1.mouse_filter = Control.MOUSE_FILTER_IGNORE
	buttons.add_child(spacer1)


	var spacer2 = Control.new()
	spacer2.name = "Spacer2"
	spacer2.custom_minimum_size = Vector2(0, 10)
	spacer2.mouse_filter = Control.MOUSE_FILTER_IGNORE
	buttons.add_child(spacer2)

	var change_btn = Button.new()
	change_btn.name = "WelcomeChangeServer"
	change_btn.custom_minimum_size = Vector2(400, 60)
	change_btn.add_theme_font_size_override("font_size", 24)
	change_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.6))
	change_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	change_btn.text = "Select Server"
	change_btn.visible = false
	buttons.add_child(change_btn)

	var spacer3 = Control.new()
	spacer3.custom_minimum_size = Vector2(0, 10)
	spacer3.mouse_filter = Control.MOUSE_FILTER_IGNORE
	buttons.add_child(spacer3)

	var exit_btn = Button.new()
	exit_btn.name = "WelcomeExit"
	exit_btn.custom_minimum_size = Vector2(400, 60)
	exit_btn.add_theme_font_size_override("font_size", 28)
	exit_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.4))
	exit_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	exit_btn.text = "Exit"
	buttons.add_child(exit_btn)

	var bottom_pad = Control.new()
	bottom_pad.custom_minimum_size = Vector2(0, 40)
	bottom_pad.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_pad)

	connect_btn.pressed.connect(func():
		var btn_text = connect_btn.text
		var current_ip = main.get_node("%IPInput").text
		if btn_text == "Pair":
			show_welcome_screen("setup")
		elif btn_text == "Select Server":
			show_welcome_screen("server")
		elif btn_text == "Connect" and current_ip.is_empty():
			show_welcome_screen("server")
		else:
			connect_btn.text = "Connecting..."
			connect_btn.disabled = true
			main.start_connect_timeout()
			main.stream_manager.on_pair_pressed()
	)
	wol_btn.pressed.connect(func():
		# Parsed (port-suffix stripped) - send_wol_to_host() below sends a
		# UDP packet DIRECTLY to this address (port 9, hardcoded, unrelated
		# to any pairing port in the field), so it needs a real bare IP.
		var current_ip = main.parse_ip_port(main.get_node("%IPInput").text)[0]
		var mac = _get_host_mac(current_ip)
		if mac.is_empty():
			main._log("[WOL] No MAC address found for " + current_ip)
			wol_btn.text = "No MAC"
			return
		main._log("[WOL] Sending WoL to " + mac + " via " + current_ip)
		wol_sender.send_wol_to_host(mac, current_ip)
		wol_btn.text = "Sent!"
		await main.get_tree().create_timer(2.0).timeout
		wol_btn.text = "Wake PC"
	)
	change_btn.pressed.connect(func(): show_welcome_screen("server"))
	browser_btn.pressed.connect(func():
		if main.screen_sources.can_open_browser():
			main.screen_sources.choose_source(ScreenContentTab.BROWSER))
	cover_btn.pressed.connect(func():
		if not main._available_apps.is_empty():
			show_welcome_screen("apps"))
	exit_btn.pressed.connect(func(): main.get_tree().quit())

# Before the first pairing: what Nightfall streams from, and where to get it.
func build_setup_screen(parent: Node):
	var screen = VBoxContainer.new()
	screen.name = "SetupScreen"
	screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	screen.add_theme_constant_override("separation", 0)
	screen.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.visible = false
	parent.add_child(screen)

	var top_spacer = Control.new()
	top_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	top_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(top_spacer)

	var heading = Label.new()
	heading.name = "SetupHeading"
	heading.text = "Set up your PC"
	heading.add_theme_font_size_override("font_size", 48)
	heading.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	heading.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(heading)

	var gap = Control.new()
	gap.custom_minimum_size = Vector2(0, 30)
	gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(gap)

	for line in [
		["Nightfall streams your PC's screens and games from Nightfall Meteor, free for Windows, macOS and Linux.", 28, 0.9],
		["Download it on your PC from:", 28, 0.9],
		[AppInfo.WEBSITE, 44, 1.0],
		["Already use Sunshine, Apollo or another Moonlight-compatible host? Nightfall works with it too.", 24, 0.6],
	]:
		var label = Label.new()
		label.text = line[0]
		label.add_theme_font_size_override("font_size", line[1])
		label.add_theme_color_override("font_color", Color(0.4, 0.7, 1.0, 1.0) if line[0] == AppInfo.WEBSITE else Color(1, 1, 1, line[2]))
		label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		label.custom_minimum_size = Vector2(1300, 0)
		label.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		if line[0] == AppInfo.WEBSITE:
			label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		screen.add_child(label)
		var line_gap = Control.new()
		line_gap.custom_minimum_size = Vector2(0, 20)
		line_gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
		screen.add_child(line_gap)

	var button_gap = Control.new()
	button_gap.custom_minimum_size = Vector2(0, 20)
	button_gap.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(button_gap)

	var find_btn = Button.new()
	find_btn.name = "SetupFindPC"
	find_btn.custom_minimum_size = Vector2(400, 80)
	find_btn.add_theme_font_size_override("font_size", 32)
	find_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	find_btn.text = "Find My PC"
	screen.add_child(find_btn)
	find_btn.pressed.connect(func(): show_welcome_screen("server"))

	var bottom_spacer = Control.new()
	bottom_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	bottom_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_spacer)

	var back_btn = Button.new()
	back_btn.name = "SetupBack"
	back_btn.custom_minimum_size = Vector2(300, 60)
	back_btn.add_theme_font_size_override("font_size", 28)
	back_btn.text = "Back"
	back_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	screen.add_child(back_btn)
	back_btn.pressed.connect(func(): show_welcome_screen("welcome"))

	var bottom_margin = Control.new()
	bottom_margin.custom_minimum_size = Vector2(0, 40)
	bottom_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_margin)

func build_server_screen(parent: Node):
	server_picker.build(parent)

func build_ip_screen(parent: Node):
	var screen = VBoxContainer.new()
	screen.name = "IPScreen"
	screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	screen.add_theme_constant_override("separation", 0)
	screen.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.visible = false
	parent.add_child(screen)

	var top_spacer = Control.new()
	top_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	top_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(top_spacer)

	var heading = Label.new()
	heading.text = "Enter Server IP"
	heading.add_theme_font_size_override("font_size", 48)
	heading.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	heading.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(heading)

	var ip_spacer = Control.new()
	ip_spacer.custom_minimum_size = Vector2(0, 40)
	ip_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(ip_spacer)

	var ip_center = HBoxContainer.new()
	ip_center.alignment = BoxContainer.ALIGNMENT_CENTER
	ip_center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(ip_center)

	var ip_input = LineEdit.new()
	ip_input.name = "IPField"
	ip_input.custom_minimum_size = Vector2(600, 80)
	ip_input.add_theme_font_size_override("font_size", 36)
	ip_input.placeholder_text = "e.g. 192.168.1.100"
	ip_input.alignment = HORIZONTAL_ALIGNMENT_CENTER
	ip_center.add_child(ip_input)

	var numpad_spacer = Control.new()
	numpad_spacer.custom_minimum_size = Vector2(0, 30)
	numpad_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(numpad_spacer)

	var numpad_center = CenterContainer.new()
	numpad_center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(numpad_center)

	var numpad = GridContainer.new()
	numpad.name = "IPNumpad"
	numpad.columns = 3
	numpad.add_theme_constant_override("h_separation", 8)
	numpad.add_theme_constant_override("v_separation", 8)
	numpad_center.add_child(numpad)

	# ":" added (2026-08-26) so an optional custom port can be typed here too
	# ("ip:port") - matches the main %IPInput numpad in ui_controller.gd, see
	# main.gd's parse_ip_port(). Max length raised 15 -> 21 to fit it. "DEL"
	# moved out of this grid (below, next to PairBtn) - with 13 items (after
	# adding ":") a 3-column grid left DEL alone on its own final row,
	# isolated from the other keys.
	var keys = ["7","8","9","4","5","6","1","2","3",".","0",":"]
	for key in keys:
		var btn = Button.new()
		btn.text = key
		btn.custom_minimum_size = Vector2(120, 80)
		btn.add_theme_font_size_override("font_size", 36)
		numpad.add_child(btn)
		btn.pressed.connect(func():
			var text = ip_input.text
			if text.length() < 21:
				ip_input.text = text + key
		)

	var btn_spacer = Control.new()
	btn_spacer.custom_minimum_size = Vector2(0, 30)
	btn_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(btn_spacer)

	# Pair + DEL share a row (2026-08-26) - Pair on the left, DEL on the
	# right, rather than DEL sitting alone in the numpad grid above. Widths
	# sized so the row's total width (240 + 16 separation + 120 = 376)
	# matches the numpad grid's own width (3 * 120 + 2 * 8 h_separation =
	# 376), so this row visually aligns with the grid above it.
	var action_row = HBoxContainer.new()
	action_row.alignment = BoxContainer.ALIGNMENT_CENTER
	action_row.add_theme_constant_override("separation", 16)
	action_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(action_row)

	var pair_btn = Button.new()
	pair_btn.name = "PairBtn"
	pair_btn.custom_minimum_size = Vector2(240, 90)
	pair_btn.add_theme_font_size_override("font_size", 36)
	pair_btn.text = "Pair"
	action_row.add_child(pair_btn)

	var del_btn = Button.new()
	del_btn.name = "DelBtn"
	del_btn.custom_minimum_size = Vector2(120, 90)
	del_btn.add_theme_font_size_override("font_size", 36)
	del_btn.text = "DEL"
	action_row.add_child(del_btn)
	del_btn.pressed.connect(func():
		var text = ip_input.text
		if text.length() > 0:
			ip_input.text = text.substr(0, text.length() - 1)
	)

	var bottom_spacer = Control.new()
	bottom_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	bottom_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_spacer)

	var back_btn = Button.new()
	back_btn.custom_minimum_size = Vector2(300, 60)
	back_btn.add_theme_font_size_override("font_size", 28)
	back_btn.text = "Back"
	back_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	screen.add_child(back_btn)

	var bottom_margin = Control.new()
	bottom_margin.custom_minimum_size = Vector2(0, 40)
	bottom_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_margin)

	pair_btn.pressed.connect(func():
		var ip = ip_input.text
		if ip.is_empty():
			return
		main._connecting_ip = ip
		main.get_node("%IPInput").text = ip
		start_pair(ip)
	)
	back_btn.pressed.connect(func(): show_welcome_screen("server"))

func build_pin_screen(parent: Node):
	var screen = VBoxContainer.new()
	screen.name = "PINScreen"
	screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	screen.add_theme_constant_override("separation", 0)
	screen.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.visible = false
	parent.add_child(screen)

	var top_spacer = Control.new()
	top_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	top_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(top_spacer)

	var heading = Label.new()
	heading.name = "PINHeading"
	heading.text = "Enter PIN on Host"
	heading.add_theme_font_size_override("font_size", 40)
	heading.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	heading.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(heading)

	var pin_spacer = Control.new()
	pin_spacer.custom_minimum_size = Vector2(0, 40)
	pin_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(pin_spacer)

	var pin_label = Label.new()
	pin_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	pin_label.name = "PINLabel"
	pin_label.add_theme_font_size_override("font_size", 80)
	pin_label.add_theme_color_override("font_color", Color(0.4, 0.7, 1, 1))
	pin_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	pin_label.text = "----"
	pin_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(pin_label)

	var bottom_spacer = Control.new()
	bottom_spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	bottom_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_spacer)

	var back_btn = Button.new()
	back_btn.custom_minimum_size = Vector2(400, 90)
	back_btn.add_theme_font_size_override("font_size", 36)
	back_btn.text = "Back"
	back_btn.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	screen.add_child(back_btn)

	var bottom_margin = Control.new()
	bottom_margin.custom_minimum_size = Vector2(0, 40)
	bottom_spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(bottom_margin)

	back_btn.pressed.connect(func():
		pairing_finished()
		var manager = main.stream_backend.get_computer_manager()
		if manager and manager.has_method("cancel_pair"): manager.cancel_pair()
		show_welcome_screen("server"))

const WELCOME_FRAME := Vector2i(1920, 1080)

func show_welcome_screen(name: String):
	if "pcvr_test" in main and main.pcvr_test.is_exclusive(): return
	main._welcome_screen = name
	# A notice belongs to the screen it was raised on. Callers navigate first
	# and call show_notice() afterwards, so clearing here keeps a fresh error
	# visible but stops an old one (e.g. "Pairing failed") from following the
	# user back to the main menu. Previously only a stream start cleared it.
	clear_notice()
	# A failed connection can navigate here while the ray is still over the
	# previous screen. Clear the world-space cursor filter before changing the
	# welcome viewport/layout, otherwise the rendered pointer can retain the old
	# hit point and appear offset until the app is restarted.
	main._reset_steady_filter()
	main.was_clicking = false
	# The welcome UI is rendered on the same shared mesh/material as the stream
	# (see main.gd's comp_shader_mat main_texture reuse), and several code paths
	# can leave that mesh in a non-16:9 state that main.layout doesn't reflect:
	# a multi-monitor stream attempt that reshapes it before the connection
	# outcome is known, or load_host_state() restoring a saved per-screen
	# mesh_size/position directly onto main.screens without ever touching
	# main.layout. Checking main.layout.frame_size alone can silently miss
	# both, so force this back to a fixed 16:9 unconditionally instead of
	# trying to detect every way it could have drifted - this function is only
	# ever shown while not actively streaming, and apply_screen_layout() is
	# cheap enough to call on every navigation click.
	if not main.is_streaming:
		main.settings_controller.apply_screen_layout(ScreenLayout.single(WELCOME_FRAME))
	var root = main.welcome_viewport.get_node("WelcomeRoot/Screens")
	for child in root.get_children():
		child.visible = false
	match name:
		"welcome":
			root.get_node_or_null("WelcomeScreen").visible = true
			update_welcome_info()
		"setup":
			root.get_node_or_null("SetupScreen").visible = true
		"server":
			root.get_node_or_null("ServerScreen").visible = true
			populate_server_list()
		"connection":
			root.get_node_or_null("ConnectionScreen").visible = true
			connection_settings.refresh()
		"ip":
			root.get_node_or_null("IPScreen").visible = true
		"apps":
			root.get_node_or_null("AppsScreen").visible = true
			app_picker.open()
		"pin":
			var pin_screen = root.get_node_or_null("PINScreen")
			if pin_screen:
				pin_screen.visible = true
			var pin_label = root.get_node_or_null("PINScreen/PINLabel")
			if pin_label:
				pin_label.text = main._pair_pin if not main._pair_pin.is_empty() else "----"

func update_welcome_info():
	var root = main.welcome_viewport.get_node_or_null("WelcomeRoot")
	if not root:
		return
	var screens = root.get_node_or_null("Screens")
	if not screens:
		return
	var ws = screens.get_node_or_null("WelcomeScreen")
	if not ws:
		return
	var host_label = ws.find_child("WelcomeHostName", true, false)
	var ip_label = ws.find_child("WelcomeHostIP", true, false)
	var connect_btn = ws.find_child("WelcomeConnect", true, false)
	var change_btn = ws.find_child("WelcomeChangeServer", true, false)
	var wol_btn = ws.find_child("WelcomeWol", true, false)
	var spacer1 = ws.find_child("Spacer1", true, false)
	var spacer2 = ws.find_child("Spacer2", true, false)
	var settings_btn = ws.find_child("WelcomeConnectionSettings", true, false)
	var settings_gap = ws.find_child("ConnectionSettingsGap", true, false)

	var saved_ip_raw = main.get_node("%IPInput").text
	var saved_ip = main.parse_ip_port(saved_ip_raw)[0]
	var has_saved = not saved_ip_raw.is_empty()
	var _cm = main.stream_backend.get_config_manager() if main.stream_backend else null
	var _hosts = _cm.get_hosts() if _cm else []
	var has_hosts = _hosts.size() > 0

	var host_name = main._last_hostname
	if host_name.is_empty():
		for h in _hosts:
			if main.host_matches_address(h, saved_ip):
				var hname = h.get("hostname", "")
				if hname != saved_ip and not hname.is_empty():
					host_name = hname
				break

	if has_saved:
		if connect_btn and connect_btn.text != "Connecting...":
			connect_btn.text = "Connect"
			connect_btn.disabled = false
		if not host_name.is_empty():
			if host_label: host_label.text = host_name
			if ip_label: ip_label.text = saved_ip
		else:
			if host_label: host_label.text = saved_ip
			if ip_label: ip_label.text = ""
		if change_btn: change_btn.visible = true
		if spacer1: spacer1.visible = true
		if settings_btn: settings_btn.visible = true
		if settings_gap: settings_gap.visible = true
		if spacer2: spacer2.visible = true
		var has_mac = not _get_host_mac(saved_ip).is_empty()
		if wol_btn: wol_btn.visible = has_mac
		if main.current_host_id >= 0:
			query_app_list()
		elif not main._available_apps.is_empty():
			refresh_app_display()
	else:
		if has_hosts:
			if connect_btn: connect_btn.text = "Connect"
		else:
			if connect_btn: connect_btn.text = "Pair"
		if host_label: host_label.text = ""
		if ip_label: ip_label.text = ""
		if change_btn: change_btn.visible = true
		if wol_btn: wol_btn.visible = false
		if spacer1: spacer1.visible = false
		if settings_btn: settings_btn.visible = false
		if settings_gap: settings_gap.visible = false
		if spacer2: spacer2.visible = true

func reset_connect_button():
	var root = main.welcome_viewport.get_node_or_null("WelcomeRoot")
	if not root:
		return
	var screens = root.get_node_or_null("Screens")
	if not screens:
		return
	var ws = screens.get_node_or_null("WelcomeScreen")
	if not ws:
		return
	var connect_btn = ws.find_child("WelcomeConnect", true, false)
	if connect_btn:
		connect_btn.text = "Connect"
		connect_btn.disabled = false

func save_last_ip(ip: String, server_unique_id: String = ""):
	var save = ConfigFile.new()
	save.set_value("connection", "ip", ip)
	# server_unique_id (2026-08-27) - a host reached via NAT port-forwarding
	# can share a bare IP with a completely different, already-paired host
	# (see stream_manager.gd's on_pair_completed() fix). Startup auto-connect
	# needs this same unique_id, not just the IP, to find the right saved
	# host record - see main.gd's _init_textures_and_ui()/_try_auto_connect().
	save.set_value("connection", "server_unique_id", server_unique_id)
	save.save(last_connection_path)

func browse_mdns():
	if mdns_browsing: return
	mdns_browsing = true
	server_picker.set_scanning(true)
	var hosts = await main.stream_manager.browse_mdns()
	server_picker.set_discovered(hosts)
	server_picker.set_scanning(false)
	mdns_browsing = false

func populate_server_list():
	var cm = main.stream_backend.get_config_manager() if main.stream_backend else null
	var hosts: Array = cm.get_hosts() if cm else []
	server_picker.refresh(hosts, main.current_host_id, not main.stream_manager._usb_link_iface().is_empty())

func select_saved_server(host: Dictionary) -> void:
	var ip := str(host.get("localaddress",""))
	main.get_node("%IPInput").text = ip
	save_last_ip(ip,host.get("server_unique_id",""))
	main.state_manager.load_host_state(ip)
	main.current_host_id = host.id
	main.settings_controller.detect_polaris_host(ip, main.current_host_id)
	show_welcome_screen("welcome")

func select_discovered_server(host: Dictionary) -> void:
	var address := pair_address(str(host.get("ip","")),int(host.get("port",main.DEFAULT_PAIR_PORT)))
	main.get_node("%IPInput").text = address
	save_last_ip(address)
	main.state_manager.load_host_state(address)
	start_pair(address)

func clear_saved_servers():
	var _cm = main.stream_backend.get_config_manager() if main.stream_backend else null
	if _cm:
		_cm.clear_hosts()
		main._log("[PAIR] Cleared all saved server pairings")
	forget_current_server()
	populate_server_list()
	var connect_btn = main.welcome_viewport.find_child("WelcomeConnect", true, false)
	if connect_btn:
		connect_btn.disabled = false
	update_welcome_info()

## The main page's server, app and saved last connection, so it shows Pair.
func forget_current_server() -> void:
	main.get_node("%IPInput").text = ""
	main._last_hostname = ""
	main.current_host_id = -1
	main._available_apps = []
	main._selected_app_idx = 0
	DirAccess.remove_absolute(ProjectSettings.globalize_path(last_connection_path))
	var ws = main.welcome_viewport.get_node_or_null("WelcomeRoot/Screens/WelcomeScreen")
	if ws:
		var name_label = ws.find_child("WelcomeAppName", true, false)
		if name_label: name_label.text = ""
		var cover = ws.find_child("WelcomeAppCoverImage", true, false)
		if cover: cover.texture = load("res://src/assets/pc_icon.svg")

func start_pair(ip: String):
	main.get_node("%IPInput").text = ip
	var parsed = main.parse_ip_port(ip)
	var host_ip: String = parsed[0]
	var host_port: int = parsed[1]
	main._log("[PAIR] Starting pair with %s:%d..." % [host_ip, host_port])
	var pin = main.stream_backend.start_pair(host_ip, host_port)
	main._log("[PAIR] start_pair completed")
	if str(pin) == "" or str(pin) == "0":
		main._log("[PAIR] FAILED - no pin returned")
		return
	show_pin_when_needed(str(pin))

# Pairing first checks whether the server already knows this client (a known
# machine reached by a new address, say over USB Link); that answers
# "Already paired" within a moment. The PIN only shows if the check hasn't
# finished by then, so a known machine doesn't flash a PIN it never needs.
const PIN_DELAY_SEC := 1.0
var _pin_pending := 0

func show_pin_when_needed(pin: String) -> void:
	main._pair_pin = pin
	_pin_pending += 1
	var ticket := _pin_pending
	await main.get_tree().create_timer(PIN_DELAY_SEC).timeout
	if ticket == _pin_pending:
		show_welcome_screen("pin")
		var heading = main.welcome_viewport.get_node_or_null("WelcomeRoot/Screens/PINScreen/PINHeading")
		if heading: heading.text = "Enter PIN on Host"
		var address: Array = main.parse_ip_port(main.get_node("%IPInput").text)
		var identity: String = main.stream_backend.get_last_paired_unique_id()
		var xr_identity: String = get_xr_control().public_identity()
		var offered := await MeteorHostPairing.request(main, address[0], address[1], pin, identity, xr_identity, func(): return ticket == _pin_pending)
		if offered and ticket == _pin_pending:
			if heading: heading.text = "Approve pairing in Meteor on your PC"
			main._log("[PAIR] Meteor is waiting for desktop approval")
			await main.get_tree().create_timer(60.0).timeout
			if ticket == _pin_pending and is_instance_valid(heading):
				heading.text = "Approval expired — enter PIN on Host or retry"

## Called when pairing finishes, either way: a PIN still waiting stays hidden.
func pairing_finished() -> void:
	_pin_pending += 1

func cycle_app():
	if main._available_apps.is_empty():
		return
	main._selected_app_idx = (main._selected_app_idx + 1) % main._available_apps.size()
	main._selected_app_id = main._available_apps[main._selected_app_idx].get("id", 881448767)
	app_picker.remember()
	refresh_app_display()

## The main page's app button text and cover for the selected app (the PC
## icon until its cover has arrived, or when the host has none).
func refresh_app_display() -> void:
	var screens = main.welcome_viewport.get_node_or_null("WelcomeRoot/Screens")
	if not screens or main._available_apps.is_empty():
		return
	var idx: int = clampi(main._selected_app_idx, 0, main._available_apps.size() - 1)
	var app: Dictionary = main._available_apps[idx]
	var ws = screens.get_node_or_null("WelcomeScreen")
	if not ws:
		return
	var name_label = ws.find_child("WelcomeAppName", true, false)
	if name_label:
		name_label.text = String(app.get("name", "Desktop"))
	var cover = ws.find_child("WelcomeAppCoverImage", true, false)
	if cover:
		cover.texture = app_picker.cover_for(int(app.get("id", AppPicker.DEFAULT_APP_ID)))

# The address to pair with, in the form main.parse_ip_port() reads: the bare
# address on the default port, else "ip:port", or "[v6]:port" for IPv6.
static func pair_address(ip: String, port: int) -> String:
	if port <= 0 or port > 65535 or port == 47989:
		return ip
	if ip.contains(":"):
		return "[%s]:%d" % [ip, port]
	return "%s:%d" % [ip, port]

# Hosts list apps in their own order (vibepollo also pulls in Lutris games), and
# the first entry is preselected - so pin Desktop, then Steam, ahead of the rest.
# Everything else keeps the host's order.
static func order_apps(apps: Array) -> Array:
	var rank := func(app) -> int:
		var name := String(app.get("name", "")).strip_edges().to_lower()
		if name == "desktop":
			return 0
		if name.begins_with("steam"):
			return 1
		return 2
	var indexed := []
	for i in apps.size():
		indexed.append([rank.call(apps[i]), i, apps[i]])
	indexed.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
	var ordered := []
	for entry in indexed:
		ordered.append(entry[2])
	return ordered

func query_app_list():
	if main.current_host_id < 0:
		return
	main.stream_backend.get_app_list(main.current_host_id, func(success: bool):
		if success:
			var _cm3 = main.stream_backend.get_config_manager() if main.stream_backend else null
			main._available_apps = order_apps(_cm3.get_apps(main.current_host_id) if _cm3 else [])
			if main._available_apps.is_empty():
				main._available_apps = [{"name": "Desktop", "id": 881448767}]
			# The app used last time on this host, if it still exists.
			main._selected_app_idx = app_picker.remembered_index(main._available_apps)
			main._selected_app_id = main._available_apps[main._selected_app_idx].get("id", 881448767)
			refresh_app_display()
	)

func _get_host_mac(ip: String) -> String:
	var _cm = main.stream_backend.get_config_manager() if main.stream_backend else null
	var hosts = _cm.get_hosts() if _cm else []
	for h in hosts:
		if main.host_matches_address(h, ip):
			var mac = h.get("mac", "")
			if not mac.is_empty() and mac != "00:00:00:00:00:00":
				return mac
	return ""
