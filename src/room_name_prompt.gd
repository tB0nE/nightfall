class_name RoomNamePrompt
extends RefCounted

# Types a room's name with Nightfall's own keyboard: keys go here instead of
# the PC (VirtualKeyboard.text_sink), and the name shows in the menu's status
# line. Enter saves it, Esc or closing the keyboard keeps the name it had.

var main: Node3D
var text := ""
var _original := ""
var _shift := false
var _caps := false
var _opened_keyboard := false
var _done: Callable

func _init(owner: Node3D, start: String, done: Callable):
	main = owner
	text = start
	_original = start
	_done = done

func begin() -> void:
	var keyboard = main.get("virtual_keyboard")
	if keyboard == null:
		finish(false)
		return
	keyboard.text_sink = self
	if not keyboard.visible:
		keyboard.toggle()
		_opened_keyboard = true
	_show()

func key(code: int, action: int) -> void:
	if code == KEY_SHIFT:
		_shift = action == 3
		return
	if action != 3:
		return
	match code:
		KEY_CAPSLOCK: _caps = not _caps
		KEY_BACKSPACE: text = text.substr(0, maxi(text.length() - 1, 0))
		KEY_ENTER, KEY_KP_ENTER: finish(true); return
		KEY_ESCAPE: finish(false); return
		_:
			var character := character_for(code, _shift != _caps)
			if not character.is_empty() and text.length() < RoomLibrary.NAME_MAX:
				text += character
	_show()

## The character a key types into a name, or "" for keys that don't.
static func character_for(code: int, upper: bool) -> String:
	if code >= KEY_A and code <= KEY_Z:
		var letter := String.chr(code)
		return letter if upper else letter.to_lower()
	if code >= KEY_0 and code <= KEY_9:
		return String.chr(code)
	match code:
		KEY_SPACE: return " "
		KEY_MINUS: return "-"
		KEY_APOSTROPHE: return "'"
		KEY_PERIOD: return "."
		KEY_COMMA: return ","
	return ""

func keyboard_closed() -> void:
	finish(false)

func finish(save: bool) -> void:
	var keyboard = main.get("virtual_keyboard")
	if keyboard != null and keyboard.text_sink == self:
		keyboard.text_sink = null
		if _opened_keyboard and keyboard.visible:
			keyboard.toggle()
	var name := RoomLibrary.clean_name(text) if save else _original
	if _done.is_valid():
		_done.call(name)
		_done = Callable()

func _show() -> void:
	var ui = main.get("ui_controller")
	if ui:
		ui.set_status("Room name: %s|   Enter saves, Esc keeps \"%s\"" % [text, _original])
