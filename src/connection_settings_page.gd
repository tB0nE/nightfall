extends RefCounted
## Connection Settings, a welcome page for the selected PC: which screen a new
## connection starts on (StartScreen). Saved with the PC's other settings.

## Zero is the size of the PC's main monitor.
const VIRTUAL_SIZES: Array[Vector2i] = [
	Vector2i.ZERO, Vector2i(1920, 1080), Vector2i(2560, 1440), Vector2i(3840, 2160),
	Vector2i(1920, 1200), Vector2i(2560, 1600), Vector2i(2560, 1080), Vector2i(3440, 1440),
]

var welcome: RefCounted
var _host_label: Label
var _choices: VBoxContainer
var _virtual_box: VBoxContainer
var _size_button: Button
var _rate_button: Button
var _monitor_rate_row: HBoxContainer
var _monitor_rate_button: Button
var _last_label: Label
var _group := ButtonGroup.new()

func _init(owner: RefCounted) -> void:
	welcome = owner

## The options for these known monitors: [{id, text}]. Before the first stream
## there's one monitor, the PC's main one.
static func choices(known: Array) -> Array:
	var list := []
	if known.is_empty():
		list.append({"id": StartScreen.physical(""), "text": TranslationServer.translate("PC monitor")})
	for index in known.size():
		var monitor: Dictionary = known[index]
		var text := TranslationServer.translate("Monitor %d") % (index + 1)
		if monitor.get("primary", false): text += " (%s)" % TranslationServer.translate("main")
		text += "   %d × %d" % [int(monitor.get("width", 0)), int(monitor.get("height", 0))]
		list.append({"id": StartScreen.physical(str(monitor.get("label", ""))), "text": text})
	list.append({"id": StartScreen.VIRTUAL, "text": TranslationServer.translate("Virtual monitor")})
	return list

## The option to highlight: the one picked for the next connection, else
## what the last stream started on (the first monitor before any stream, or
## when that monitor has gone).
static func shown_choice(choice: String, last: Dictionary, list: Array) -> String:
	var wanted := choice
	if wanted == StartScreen.AS_LAST_TIME and not last.is_empty():
		wanted = StartScreen.VIRTUAL if last.get("virtual", false) else StartScreen.physical(str(last.get("label", "")))
	for entry in list:
		if entry.id == wanted: return wanted
	return list[0].id

static func last_stream_text(last: Dictionary, known: Array) -> String:
	if last.is_empty(): return TranslationServer.translate("Last stream: none yet")
	var size := "%d × %d" % [int(last.get("width", 0)), int(last.get("height", 0))]
	var name := TranslationServer.translate("Virtual monitor")
	if not last.get("virtual", false):
		name = TranslationServer.translate("PC monitor")
		for index in known.size():
			if str(known[index].get("label", "")) == str(last.get("label", "")):
				name = TranslationServer.translate("Monitor %d") % (index + 1)
	return TranslationServer.translate("Last stream: %s") % ("%s   %s" % [name, size])

func build(parent: Node) -> void:
	var screen := VBoxContainer.new()
	screen.name = "ConnectionScreen"
	screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	screen.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.visible = false
	parent.add_child(screen)
	_spacer(screen, 0, true)
	_label(screen, "Select Monitor", 48)
	_host_label = _label(screen, "", 24, 0.6)
	_host_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	_spacer(screen, 24)
	_label(screen, "Start on", 30)
	_spacer(screen, 8)
	_choices = VBoxContainer.new()
	_choices.name = "StartScreenChoices"
	_choices.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_choices.add_theme_constant_override("separation", 8)
	_choices.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(_choices)
	_spacer(screen, 12)
	_virtual_box = VBoxContainer.new()
	_virtual_box.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_virtual_box.add_theme_constant_override("separation", 8)
	_virtual_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	screen.add_child(_virtual_box)
	var sizes := _row(_virtual_box)
	_label(sizes, "Resolution", 24).custom_minimum_size = Vector2(240, 0)
	_size_button = _button(sizes, "", _next_size)
	_size_button.name = "StartVirtualSize"
	_size_button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	var rates := _row(_virtual_box)
	_label(rates, "Refresh rate", 24).custom_minimum_size = Vector2(240, 0)
	_rate_button = _button(rates, "", _next_rate)
	_rate_button.name = "StartVirtualRate"
	_rate_button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	_label(_virtual_box, "The refresh rate is the stream's frame rate.", 20, 0.5)
	# Windows PCs can run the virtual monitor faster than the stream.
	_monitor_rate_row = _row(_virtual_box)
	_label(_monitor_rate_row, "Monitor refresh", 24).custom_minimum_size = Vector2(240, 0)
	_monitor_rate_button = _button(_monitor_rate_row, "", _next_monitor_rate)
	_monitor_rate_button.name = "StartVirtualMonitorRate"
	_monitor_rate_button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	_spacer(screen, 16)
	_label(screen, "Virtual monitors need Nightfall Meteor on this PC.", 22, 0.6)
	_last_label = _label(screen, "", 22, 0.6)
	_last_label.name = "LastStream"
	_last_label.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
	_spacer(screen, 0, true)
	_button(screen, "Back", func(): welcome.show_welcome_screen("welcome"))
	_spacer(screen, 36)

func refresh() -> void:
	var main: Node3D = welcome.main
	var host = main.settings.host
	var ip: String = main.get_node("%IPInput").text
	_host_label.text = main._last_hostname if not main._last_hostname.is_empty() else ip
	for child in _choices.get_children():
		_choices.remove_child(child)
		child.queue_free()
	var list := choices(host.known_monitors)
	var selected := shown_choice(host.start_screen, host.last_primary, list)
	for entry in list:
		var button := _button(_choices, entry.text, func(): _choose(entry.id))
		button.custom_minimum_size = Vector2(560, 60)
		button.toggle_mode = true
		button.button_group = _group
		button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		button.alignment = HORIZONTAL_ALIGNMENT_LEFT
		button.set_pressed_no_signal(entry.id == selected)
		_mark_selected(button)
	_virtual_box.visible = selected == StartScreen.VIRTUAL
	var size: Vector2i = host.start_virtual_size
	_size_button.text = TranslationServer.translate("Same as the PC's monitor") if size == Vector2i.ZERO else "%d × %d" % [size.x, size.y]
	_rate_button.text = "%d Hz" % host.stream_fps
	_monitor_rate_row.visible = host.virtual_refresh_supported
	_monitor_rate_button.text = monitor_rate_text(host.start_virtual_refresh)
	_last_label.text = last_stream_text(host.last_primary, host.known_monitors)

## The chosen option is outlined, as the selected PC is on Select Server.
func _mark_selected(button: Button) -> void:
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.23, 0.23, 0.36, 0.95)
	style.border_color = Color(0.6, 0.57, 1, 1)
	style.set_border_width_all(3)
	style.set_corner_radius_all(6)
	style.content_margin_left = 16
	button.add_theme_stylebox_override("pressed", style)
	button.add_theme_stylebox_override("hover_pressed", style)
	var plain := StyleBoxFlat.new()
	plain.bg_color = Color(0.10, 0.12, 0.18, 0.9)
	plain.set_corner_radius_all(6)
	plain.content_margin_left = 16
	button.add_theme_stylebox_override("normal", plain)
	var hover := plain.duplicate()
	hover.bg_color = Color(0.18, 0.18, 0.28, 0.95)
	button.add_theme_stylebox_override("hover", hover)

func _choose(id: String) -> void:
	welcome.main.settings.host.start_screen = id
	_save()

func _next_size() -> void:
	var host = welcome.main.settings.host
	var index := VIRTUAL_SIZES.find(host.start_virtual_size)
	host.start_virtual_size = VIRTUAL_SIZES[(index + 1) % VIRTUAL_SIZES.size()]
	_save()

func _next_rate() -> void:
	welcome.main.settings_controller.cycle_fps()
	_save()

static func monitor_rate_text(hz: int) -> String:
	return TranslationServer.translate("Default") if hz <= 0 else "%d Hz" % hz

## Default, then each rate ScreenSources offers.
static func next_monitor_rate(hz: int) -> int:
	var rates: Array[int] = [0]
	rates.append_array(ScreenSources.VIRTUAL_REFRESH_RATES)
	return rates[(rates.find(hz) + 1) % rates.size()]

func _next_monitor_rate() -> void:
	var host = welcome.main.settings.host
	host.start_virtual_refresh = next_monitor_rate(host.start_virtual_refresh)
	_save()

func _save() -> void:
	welcome.main.state_manager.save_host_settings()
	refresh()

func _label(parent: Node, text: String, size: int, alpha := 1.0) -> Label:
	var label := Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_color", Color(1, 1, 1, alpha))
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(label)
	return label

func _row(parent: Node) -> HBoxContainer:
	var row := HBoxContainer.new()
	row.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	row.add_theme_constant_override("separation", 20)
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(row)
	return row

func _button(parent: Node, text: String, action: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.custom_minimum_size = Vector2(300, 60)
	button.add_theme_font_size_override("font_size", 26)
	button.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	button.focus_mode = Control.FOCUS_NONE
	button.pressed.connect(action)
	parent.add_child(button)
	return button

func _spacer(parent: Node, height: int, expand := false) -> void:
	var spacer := Control.new()
	spacer.custom_minimum_size.y = height
	if expand: spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(spacer)
