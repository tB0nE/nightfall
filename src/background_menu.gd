class_name BackgroundMenu
extends Control

## The Background menu: Basic (black and the particle backgrounds),
## Environments (the built-in Red Room, rooms downloaded from the website, and
## the website's catalogue) and Custom (rooms imported from a file). Opened
## from the Display tab's Background button and the grab bar.
##
## In-viewport modal like SettingsOptionPopup: no window or extra XR layer.
## GLES flips ScrollContainer clipping in the menu SubViewport, so cards
## outside the visible area are hidden by hand (_cull).

const TAB_BASIC := &"basic"
const TAB_ENVIRONMENTS := &"environments"
const TAB_CUSTOM := &"custom"
const RED_ROOM_KEY := "builtin:red_room"
const RED_ROOM_THUMBNAIL := "res://src/assets/environments/red_room_thumbnail.webp"
const PANEL_COLOR := Color(0.07, 0.08, 0.12, 0.98)
const CARD_COLOR := Color(0.12, 0.13, 0.18, 1.0)
const CARD_SELECTED := Color(0.32, 0.64, 1.0, 1.0)
const DIM_TEXT := Color(0.78, 0.8, 0.86)
const CARD_SIZE := Vector2(230, 190)
const THUMB_SIZE := Vector2(230, 144)
const POSTURE_LABELS := {"": "Any Posture", "seated": "Seated", "reclined": "Reclined", "standing": "Standing"}
const CATEGORY_LABELS := {"": "All Types", "cinema": "Cinema", "bedroom": "Bedroom", "workspace": "Workspace",
	"outdoors": "Outdoors", "space": "Outer Space", "other": "Other"}
const SORT_LABELS := {"newest": "Newest", "downloads": "Popular"}

var main: Node
var catalogue: RoomCatalogue
var tab: StringName = TAB_BASIC
## The selected card: RED_ROOM_KEY, "room:<library id>" or "item:<catalogue id>".
var selected := ""
var _remove_armed := false
var _panel: PanelContainer
var _tab_buttons := {}
var _body: HBoxContainer
var _scroll: ScrollContainer
var _grid: GridContainer
var _details: VBoxContainer
var _thumb_rects := {}          # catalogue id -> TextureRect
var _drag_start := 0.0
var _drag_last := 0.0
var _dragged := false
var _browsed := false
var _progress_bar: ProgressBar
var _progress_label: Label
var _progress_id := ""
var _local_thumbnails := {}     # file path -> Texture2D

func _init(owner: Node, room_catalogue: RoomCatalogue) -> void:
	main = owner
	catalogue = room_catalogue
	name = "BackgroundMenu"
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	z_index = 100
	hide()
	gui_input.connect(func(event):
		if event is InputEventMouseButton:
			accept_event()
			if event.button_index == MOUSE_BUTTON_LEFT and not event.pressed:
				close())
	catalogue.changed.connect(func(): if visible and tab == TAB_ENVIRONMENTS: _rebuild())
	catalogue.thumbnail_ready.connect(_on_thumbnail_ready)
	catalogue.download_changed.connect(_on_download_changed)

func open(start_tab: StringName = &"") -> void:
	if start_tab == &"":
		start_tab = _tab_for_current()
	tab = start_tab
	selected = _current_key()
	_remove_armed = false
	show()
	move_to_front()
	_rebuild()

func close() -> void:
	hide()

func is_open() -> bool:
	return visible

func set_tab(next: StringName) -> void:
	tab = next
	_remove_armed = false
	if tab == TAB_ENVIRONMENTS and not _browsed:
		_browsed = true
		catalogue.browse()
	if not _key_in_tab(selected):
		selected = _current_key() if _key_in_tab(_current_key()) else ""
	_rebuild()

# --- What's applied ---------------------------------------------------------

func _controller():
	return main.settings_controller

func _current_key() -> String:
	var controller = _controller()
	var mode: int = main.settings.background_mode
	if mode == controller.red_room_background():
		return RED_ROOM_KEY
	var room: Dictionary = controller.background_room_entry()
	if not room.is_empty():
		return "room:" + room.id
	return "basic:%d" % mode

func _tab_for_current() -> StringName:
	var key := _current_key()
	if key == RED_ROOM_KEY:
		return TAB_ENVIRONMENTS
	if key.begins_with("room:"):
		var room := RoomLibrary.get_room(key.trim_prefix("room:"))
		return TAB_ENVIRONMENTS if RoomLibrary.is_from_catalogue(room) else TAB_CUSTOM
	return TAB_BASIC

func _key_in_tab(key: String) -> bool:
	if key.is_empty():
		return false
	match tab:
		TAB_BASIC:
			return key.begins_with("basic:")
		TAB_CUSTOM:
			return key.begins_with("room:") and not RoomLibrary.is_from_catalogue(RoomLibrary.get_room(key.trim_prefix("room:")))
	return key == RED_ROOM_KEY or key.begins_with("item:") \
		or (key.begins_with("room:") and RoomLibrary.is_from_catalogue(RoomLibrary.get_room(key.trim_prefix("room:"))))

# --- Entries ----------------------------------------------------------------

## The Environments tab's cards: the Red Room, downloaded rooms matching the
## filters, then catalogue rooms not downloaded yet. Each entry is {key, title,
## subtitle, room ({} if not downloaded), item ({} if not on the website's
## current list), builtin}.
func environment_entries() -> Array:
	var entries: Array = [{"key": RED_ROOM_KEY, "title": "Red Room", "subtitle": "Built in", "room": {}, "item": {}, "builtin": true}]
	var listed := {}
	for item in catalogue.items:
		listed[item.id] = item
	var shown := {}
	for room in RoomLibrary.catalogue_rooms():
		var source: Dictionary = room.source
		if catalogue.filters.posture != "" and source.get("posture", "") != catalogue.filters.posture:
			continue
		if catalogue.filters.category != "" and source.get("category", "") != catalogue.filters.category:
			continue
		shown[source.catalogue_id] = true
		entries.append({"key": "room:" + room.id, "title": room.name, "subtitle": str(source.get("author", "")),
			"room": room, "item": listed.get(source.catalogue_id, {}), "builtin": false})
	for item in catalogue.items:
		if not shown.has(item.id):
			entries.append({"key": "item:" + item.id, "title": item.title, "subtitle": item.author,
				"room": {}, "item": item, "builtin": false})
	return entries

func _entry(key: String) -> Dictionary:
	if tab == TAB_ENVIRONMENTS:
		for entry in environment_entries():
			if entry.key == key:
				return entry
		# A room just downloaded from the list: its card is now the installed one.
		if key.begins_with("item:"):
			var room := RoomLibrary.find_catalogue(key.trim_prefix("item:"))
			if not room.is_empty():
				selected = "room:" + room.id
				return _entry(selected)
	elif tab == TAB_CUSTOM and key.begins_with("room:"):
		var room := RoomLibrary.get_room(key.trim_prefix("room:"))
		if not room.is_empty():
			return {"key": key, "title": room.name, "subtitle": "", "room": room, "item": {}, "builtin": false}
	return {}

# --- Layout -----------------------------------------------------------------

func _clear() -> void:
	for child in get_children():
		remove_child(child)
		child.queue_free()
	_thumb_rects = {}
	_tab_buttons = {}
	_progress_bar = null
	_progress_label = null
	_progress_id = ""
	_scroll = null
	_grid = null
	_details = null

func _rebuild() -> void:
	if not visible:
		return
	var scroll_at := _scroll.scroll_vertical if is_instance_valid(_scroll) else 0
	_clear()
	_panel = PanelContainer.new()
	_panel.name = "BackgroundPanel"
	_panel.mouse_filter = Control.MOUSE_FILTER_STOP
	var bounds := size if size.x > 0 and size.y > 0 else Vector2(1200, 580)
	_panel.custom_minimum_size = Vector2(minf(1150, bounds.x - 24), minf(556, bounds.y - 16))
	_panel.add_theme_stylebox_override("panel", _box(PANEL_COLOR, 12, 20, 14))
	add_child(_panel)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 12)
	_panel.add_child(column)
	column.add_child(_header())
	_body = HBoxContainer.new()
	_body.add_theme_constant_override("separation", 20)
	_body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	column.add_child(_body)
	match tab:
		TAB_BASIC:
			_build_basic()
		TAB_ENVIRONMENTS:
			_build_environments()
		TAB_CUSTOM:
			_build_custom()
	_panel.reset_size()
	_panel.position = ((bounds - _panel.size) * 0.5).max(Vector2(8, 8))
	if is_instance_valid(_scroll):
		_restore_scroll.call_deferred(scroll_at)

func _restore_scroll(at: int) -> void:
	if is_instance_valid(_scroll):
		_scroll.scroll_vertical = at
	_cull.call_deferred()

func _header() -> HBoxContainer:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 12)
	var title := Label.new()
	title.text = tr("Background")
	title.add_theme_font_size_override("font_size", 28)
	title.custom_minimum_size.x = 220
	row.add_child(title)
	for spec in [[TAB_BASIC, "Basic"], [TAB_ENVIRONMENTS, "Environments"], [TAB_CUSTOM, "Custom"]]:
		var button := _button(spec[1], func(): set_tab(spec[0]), Vector2(220, 56))
		button.name = "Tab_" + String(spec[0])
		button.toggle_mode = true
		button.button_pressed = tab == spec[0]
		_tab_buttons[spec[0]] = button
		row.add_child(button)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(spacer)
	row.add_child(_button("Close", close, Vector2(150, 56)))
	return row

func _build_basic() -> void:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 16)
	box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_body.add_child(box)
	var grid := GridContainer.new()
	grid.columns = 4
	grid.add_theme_constant_override("h_separation", 12)
	grid.add_theme_constant_override("v_separation", 12)
	box.add_child(grid)
	var current: int = main.settings.background_mode
	for index in main.bg_names.size() + 1:
		var label: String = main.background_labels[index]
		var button := _button(label, func(): _apply_basic(index), Vector2(245, 96))
		button.toggle_mode = true
		button.button_pressed = current == index
		grid.add_child(button)
	box.add_child(_note("Shown when passthrough is off. Environments puts you in a 3D room; Custom has rooms you imported from a file."))

func _build_environments() -> void:
	var left := VBoxContainer.new()
	left.add_theme_constant_override("separation", 10)
	left.custom_minimum_size.x = 3 * CARD_SIZE.x + 2 * 12 + 16
	_body.add_child(left)
	var filters := HBoxContainer.new()
	filters.add_theme_constant_override("separation", 10)
	left.add_child(filters)
	filters.add_child(_cycle_button("posture", POSTURE_LABELS))
	filters.add_child(_cycle_button("category", CATEGORY_LABELS))
	filters.add_child(_cycle_button("sort", SORT_LABELS))
	var status := _catalogue_status()
	if not status.is_empty():
		left.add_child(_status_row(status))
	_add_grid(left)
	for entry in environment_entries():
		_grid.add_child(_card(entry))
	if catalogue.has_more() and not catalogue.offline:
		var more := _button("Load More" if not catalogue.loading else "Loading...", catalogue.load_more, CARD_SIZE)
		more.disabled = catalogue.loading
		_track(more)
		_grid.add_child(more)
	_build_details()

func _build_custom() -> void:
	var left := VBoxContainer.new()
	left.add_theme_constant_override("separation", 10)
	left.custom_minimum_size.x = 3 * CARD_SIZE.x + 2 * 12 + 16
	_body.add_child(left)
	var rooms := RoomLibrary.custom_rooms()
	if rooms.is_empty():
		left.add_child(_note("No rooms imported yet. Import a .glb room from the headset's files to see it here."))
	_add_grid(left)
	for room in rooms:
		_grid.add_child(_card({"key": "room:" + room.id, "title": room.name, "subtitle": "", "room": room, "item": {}, "builtin": false}))
	_build_details()

func _add_grid(parent: Control) -> void:
	_scroll = ScrollContainer.new()
	_scroll.name = "BackgroundScroll"
	_scroll.scroll_deadzone = 1000000
	_scroll.clip_contents = false
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scroll.get_v_scroll_bar().value_changed.connect(func(_v): _cull.call_deferred())
	_scroll.gui_input.connect(_drag_input)
	parent.add_child(_scroll)
	_grid = GridContainer.new()
	_grid.columns = 3
	_grid.add_theme_constant_override("h_separation", 12)
	_grid.add_theme_constant_override("v_separation", 12)
	_scroll.add_child(_grid)

func _card(entry: Dictionary) -> Button:
	var card := Button.new()
	card.name = "Card_" + entry.key.replace(":", "_")
	card.custom_minimum_size = CARD_SIZE
	card.focus_mode = Control.FOCUS_NONE
	card.toggle_mode = true
	card.button_pressed = entry.key == selected
	card.tooltip_text = entry.title
	var normal := _box(CARD_COLOR, 10, 0, 0)
	var chosen := _box(CARD_COLOR, 10, 0, 0)
	chosen.border_color = CARD_SELECTED
	chosen.set_border_width_all(4)
	card.add_theme_stylebox_override("normal", chosen if entry.key == selected else normal)
	card.add_theme_stylebox_override("hover", chosen if entry.key == selected else _box(CARD_COLOR.lightened(0.08), 10, 0, 0))
	card.add_theme_stylebox_override("pressed", chosen)
	card.add_theme_stylebox_override("hover_pressed", chosen)
	var key: String = entry.key
	card.pressed.connect(func():
		if _dragged: return
		selected = key
		_remove_armed = false
		_rebuild())
	_track(card)
	var stack := VBoxContainer.new()
	stack.mouse_filter = Control.MOUSE_FILTER_IGNORE
	stack.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	stack.add_theme_constant_override("separation", 4)
	card.add_child(stack)
	if tab == TAB_ENVIRONMENTS:
		var thumb := TextureRect.new()
		thumb.custom_minimum_size = THUMB_SIZE
		thumb.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		thumb.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
		thumb.mouse_filter = Control.MOUSE_FILTER_IGNORE
		thumb.texture = _thumbnail_for(entry)
		var catalogue_id := _catalogue_id(entry)
		if not catalogue_id.is_empty():
			_thumb_rects[catalogue_id] = thumb
		stack.add_child(thumb)
	else:
		var spacer := Control.new()
		spacer.custom_minimum_size.y = 40
		spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
		stack.add_child(spacer)
	var title := Label.new()
	title.text = tr(entry.title) if entry.builtin else entry.title
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	title.custom_minimum_size.x = CARD_SIZE.x - 16
	title.add_theme_font_size_override("font_size", 22)
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	stack.add_child(title)
	var badge_text := _badge(entry)
	if not badge_text.is_empty():
		var badge := Label.new()
		badge.text = tr(badge_text)
		badge.add_theme_font_size_override("font_size", 18)
		badge.add_theme_stylebox_override("normal", _box(Color(0, 0, 0, 0.7), 6, 8, 2))
		badge.position = Vector2(8, 8)
		badge.mouse_filter = Control.MOUSE_FILTER_IGNORE
		card.add_child(badge)
	return card

func _badge(entry: Dictionary) -> String:
	if entry.key == _current_key():
		return "In Use"
	var id := _catalogue_id(entry)
	if catalogue.is_downloading() and catalogue.download.catalogue_id == id:
		return "Downloading"
	if not entry.room.is_empty() and not entry.item.is_empty() and RoomCatalogue.has_update(entry.room, entry.item):
		return "Update"
	if not entry.room.is_empty() and tab == TAB_ENVIRONMENTS:
		return "Downloaded"
	return ""

func _catalogue_id(entry: Dictionary) -> String:
	if not entry.item.is_empty():
		return entry.item.id
	if RoomLibrary.is_from_catalogue(entry.room):
		return entry.room.source.catalogue_id
	return ""

func _thumbnail_for(entry: Dictionary) -> Texture2D:
	if entry.builtin:
		return load(RED_ROOM_THUMBNAIL) if ResourceLoader.exists(RED_ROOM_THUMBNAIL) else null
	var local := RoomLibrary.thumbnail_path(entry.room)
	if _local_thumbnails.has(local):
		return _local_thumbnails[local]
	if not local.is_empty() and FileAccess.file_exists(local):
		var image := Image.load_from_file(ProjectSettings.globalize_path(local))
		if image:
			_local_thumbnails[local] = ImageTexture.create_from_image(image)
			return _local_thumbnails[local]
	if not entry.item.is_empty():
		return catalogue.thumbnail(entry.item)
	return null

func _on_thumbnail_ready(catalogue_id: String) -> void:
	var rect = _thumb_rects.get(catalogue_id)
	if is_instance_valid(rect) and rect.texture == null:
		rect.texture = catalogue.thumbnail({"id": catalogue_id})
	if visible and _details and selected.ends_with(catalogue_id):
		_rebuild()

func _on_download_changed(catalogue_id: String) -> void:
	if not catalogue.is_downloading():
		# A finished download is a new Background; list it everywhere.
		_controller().sync_room_backgrounds()
	if not visible or tab != TAB_ENVIRONMENTS:
		return
	# Progress only moves the bar; anything else (started, checking, done,
	# failed) redraws.
	var state := catalogue.download
	if not state.is_empty() and state.stage == "downloading" and catalogue_id == _progress_id and is_instance_valid(_progress_bar):
		_progress_bar.max_value = maxi(int(state.total), 1)
		_progress_bar.value = int(state.received)
		_progress_label.text = progress_text(state)
		return
	_rebuild()

# --- Details and actions ----------------------------------------------------

func _build_details() -> void:
	_details = VBoxContainer.new()
	_details.name = "BackgroundDetails"
	_details.add_theme_constant_override("separation", 8)
	_details.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_body.add_child(_details)
	var entry := _entry(selected)
	if entry.is_empty():
		_details.add_child(_note("Choose an environment." if tab == TAB_ENVIRONMENTS else "Choose a room, or import one."))
		var actions := _actions_row()
		if tab == TAB_CUSTOM:
			actions.add_child(_import_button())
		return
	var title := Label.new()
	title.text = tr(entry.title) if entry.builtin else entry.title
	title.add_theme_font_size_override("font_size", 26)
	title.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	title.custom_minimum_size.x = 300
	_details.add_child(title)
	for line in detail_lines(entry):
		_details.add_child(_note(line, 19))
	var description := _description(entry)
	if not description.is_empty():
		var text := _note(description, 19)
		text.max_lines_visible = 4
		text.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
		_details.add_child(text)
	var id := _catalogue_id(entry)
	if catalogue.is_downloading() and catalogue.download.catalogue_id == id:
		_progress_id = id
		_details.add_child(_progress(catalogue.download))
	elif catalogue.download_errors.has(id):
		var problem := _note(download_error_text(catalogue.download_errors[id]), 19)
		problem.modulate = Color(1.0, 0.6, 0.55)
		_details.add_child(problem)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_details.add_child(spacer)
	var actions := _actions_row()
	if tab == TAB_CUSTOM:
		actions.add_child(_import_button())
	var downloading_this: bool = catalogue.is_downloading() and catalogue.download.catalogue_id == id
	if downloading_this:
		actions.add_child(_button("Cancel", catalogue.cancel_download, Vector2(150, 60)))
	elif entry.room.is_empty() and not entry.builtin:
		var get := _button("Download", func(): catalogue.start_download(entry.item), Vector2(150, 60))
		get.disabled = catalogue.is_downloading()
		actions.add_child(get)
	elif not entry.item.is_empty() and RoomCatalogue.has_update(entry.room, entry.item):
		var update := _button("Update", func(): catalogue.start_download(entry.item), Vector2(150, 60))
		update.disabled = catalogue.is_downloading()
		actions.add_child(update)
	if entry.builtin or not entry.room.is_empty():
		var apply := _button("Apply", func(): _apply(entry), Vector2(150, 60))
		apply.disabled = entry.key == _current_key()
		actions.add_child(apply)
	if tab == TAB_CUSTOM and not entry.room.is_empty():
		actions.add_child(_button("Rename", func(): _rename(entry.room), Vector2(150, 60)))
	if not entry.builtin and not entry.room.is_empty():
		var remove := _button("Remove?" if _remove_armed else "Remove", func(): _remove(entry.room), Vector2(150, 60))
		if _remove_armed:
			remove.modulate = Color(1.0, 0.65, 0.6)
		actions.add_child(remove)

func _actions_row() -> HFlowContainer:
	var actions := HFlowContainer.new()
	actions.add_theme_constant_override("h_separation", 10)
	actions.add_theme_constant_override("v_separation", 10)
	_details.add_child(actions)
	return actions

func _import_button() -> Button:
	var button := _button("Import", _import, Vector2(150, 60))
	button.disabled = OS.get_name() != "Android"
	return button

## The details shown under a room's name.
func detail_lines(entry: Dictionary) -> Array:
	if entry.builtin:
		return [tr("Built in") + " · " + tr("Seated")]
	var info: Dictionary = entry.item if not entry.item.is_empty() else entry.room.get("source", {})
	if info.is_empty():
		return [tr("Imported from a file")]
	var lines: Array = []
	var by := str(info.get("author", ""))
	var licence := str(info.get("license", ""))
	var first := PackedStringArray()
	if not by.is_empty():
		first.append(tr("by %s") % by)
	if not licence.is_empty():
		first.append(licence)
	if not first.is_empty():
		lines.append(" · ".join(first))
	var second := PackedStringArray()
	var posture := str(info.get("posture", ""))
	if not posture.is_empty():
		second.append(tr(POSTURE_LABELS.get(posture, posture.capitalize())))
	if int(info.get("file_size", 0)) > 0:
		second.append(size_text(int(info.file_size)))
	if int(info.get("triangles", 0)) > 0:
		second.append(tr("%s triangles") % _thousands(int(info.triangles)))
	if info.get("has_audio") == true:
		second.append(tr("Sound"))
	if not second.is_empty():
		lines.append(" · ".join(second))
	return lines

func _description(entry: Dictionary) -> String:
	if entry.builtin:
		return tr("A private cinema with crimson curtains, a zigzag floor and leather seats.")
	return str(entry.item.get("description", "")) if not entry.item.is_empty() else ""

static func size_text(bytes: int) -> String:
	return "%.1f MB" % (bytes / 1000000.0)

static func _thousands(value: int) -> String:
	var digits := str(value)
	var out := ""
	while digits.length() > 3:
		out = "," + digits.substr(digits.length() - 3) + out
		digits = digits.substr(0, digits.length() - 3)
	return digits + out

func _progress(state: Dictionary) -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	var bar := ProgressBar.new()
	bar.custom_minimum_size = Vector2(300, 22)
	bar.show_percentage = false
	bar.max_value = maxi(int(state.total), 1)
	bar.value = int(state.received)
	box.add_child(bar)
	_progress_bar = bar
	_progress_label = _note(progress_text(state), 19)
	box.add_child(_progress_label)
	return box

func progress_text(state: Dictionary) -> String:
	if state.stage == "checking":
		return tr("Checking...")
	return tr("Downloading %s") % ("%d%%" % roundi(100.0 * state.received / state.total) if state.total > 0 else size_text(state.received))

static func download_error_text(reason: String) -> String:
	if reason.begins_with("invalid:"):
		return TranslationServer.translate("This room can't be used: %s") % reason.trim_prefix("invalid:")
	match reason:
		"too_large":
			return TranslationServer.translate("This room is larger than 64 MB.")
		"disk":
			return TranslationServer.translate("Not enough space on the headset.")
		"missing":
			return TranslationServer.translate("This room is no longer on the website.")
		"busy":
			return TranslationServer.translate("The website is busy. Try again soon.")
		"offline":
			return TranslationServer.translate("Couldn't reach nightfallvr.com. Check the headset's connection.")
	return TranslationServer.translate("The download failed. Try again.")

func _catalogue_status() -> String:
	if catalogue.loading and catalogue.items.is_empty():
		return tr("Loading environments...")
	if catalogue.offline:
		return tr("Offline: showing saved results.")
	match catalogue.error:
		"offline":
			return tr("Couldn't reach nightfallvr.com. Downloaded rooms still work.")
		"busy":
			return tr("The website is busy. Try again soon.")
		"version":
			return tr("Update Nightfall to browse environments.")
		"error":
			return tr("Couldn't load environments.")
	if not catalogue.loading and catalogue.items.is_empty() and not catalogue.has_more() and _browsed:
		return tr("No environments match these filters.")
	return ""

func _status_row(text: String) -> HBoxContainer:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 12)
	var label := _note(text, 19)
	label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(label)
	if not catalogue.error.is_empty() or catalogue.offline:
		row.add_child(_button("Retry", func(): catalogue.browse(), Vector2(140, 44)))
	return row

func _cycle_button(key: String, labels: Dictionary) -> Button:
	var values: Array = labels.keys()
	var current := str(catalogue.filters.get(key, values[0]))
	var button := _button(labels.get(current, labels[values[0]]), func():
		var next: String = values[(values.find(current) + 1) % values.size()]
		catalogue.browse({key: next})
		_rebuild(), Vector2(225, 50))
	button.name = "Filter_" + key
	return button

func _apply_basic(index: int) -> void:
	_controller().set_background(index)
	_rebuild()

func _apply(entry: Dictionary) -> void:
	if entry.builtin:
		_controller().set_background(_controller().red_room_background())
	else:
		_controller().select_room(entry.room.id)
	_rebuild()

func _remove(room: Dictionary) -> void:
	if not _remove_armed:
		_remove_armed = true
		_rebuild()
		return
	_remove_armed = false
	_controller().remove_room(room.id)
	selected = ""
	if RoomLibrary.is_from_catalogue(room):
		var id: String = room.source.catalogue_id
		if catalogue.items.any(func(i): return i.id == id):
			selected = "item:" + id
	_rebuild()

func _rename(room: Dictionary) -> void:
	_controller().rename_room(room.id, func(): if visible: _rebuild())

func _import() -> void:
	_controller().import_room(func(room_id: String):
		if visible:
			tab = TAB_CUSTOM
			selected = "room:" + room_id
			_rebuild())

# --- Widgets ----------------------------------------------------------------

func _box(color: Color, radius: int, margin_x: int, margin_y: int) -> StyleBoxFlat:
	var style := StyleBoxFlat.new()
	style.bg_color = color
	style.set_corner_radius_all(radius)
	style.content_margin_left = margin_x
	style.content_margin_right = margin_x
	style.content_margin_top = margin_y
	style.content_margin_bottom = margin_y
	return style

func _button(label: String, callback: Callable, minimum: Vector2) -> Button:
	var button := Button.new()
	button.text = tr(label)
	button.custom_minimum_size = minimum
	button.add_theme_font_size_override("font_size", 22)
	button.focus_mode = Control.FOCUS_NONE
	button.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	button.pressed.connect(callback)
	return button

func _note(text: String, font_size: int = 20) -> Label:
	var label := Label.new()
	label.text = tr(text)
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.add_theme_font_size_override("font_size", font_size)
	label.modulate = DIM_TEXT
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	label.custom_minimum_size.x = 300
	return label

func _track(control: Control) -> void:
	control.set_meta(&"nightfall_clip", _scroll)
	control.gui_input.connect(_drag_input)

func _process(_delta: float) -> void:
	if visible:
		_cull()

func _cull() -> void:
	if not is_instance_valid(_scroll) or not _scroll.is_visible_in_tree():
		return
	var bounds := _scroll.get_global_rect()
	for card in _grid.get_children():
		var rect: Rect2 = card.get_global_rect()
		var inside := rect.position.y >= bounds.position.y - 1.0 and rect.end.y <= bounds.end.y + 1.0
		card.modulate.a = 1.0 if inside else 0.0
		card.mouse_filter = Control.MOUSE_FILTER_STOP if inside else Control.MOUSE_FILTER_IGNORE

## XR pointers send mouse events, so drag-scrolling is done here; a swipe
## never selects. Scrolling to the end loads more of the catalogue.
func _drag_input(event: InputEvent) -> void:
	if not is_instance_valid(_scroll):
		return
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		_drag_start = event.global_position.y
		_drag_last = _drag_start
		_dragged = false
	elif event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_LEFT:
		var travel: float = event.global_position.y - _drag_start
		if not _dragged and absf(travel) < 12.0:
			return
		var movement: float = event.global_position.y - _drag_last if _dragged else travel
		_dragged = true
		_drag_last = event.global_position.y
		var bar := _scroll.get_v_scroll_bar()
		var end := maxi(0, ceili(bar.max_value - bar.page))
		_scroll.scroll_vertical = clampi(_scroll.scroll_vertical - roundi(movement), 0, end)
		_scroll.accept_event()
		if tab == TAB_ENVIRONMENTS and _scroll.scroll_vertical >= end - 20 and catalogue.has_more():
			catalogue.load_more()
	elif event is InputEventMouseButton and event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
		_scroll.scroll_vertical += (-60 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 60)
