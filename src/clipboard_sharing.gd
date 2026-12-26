class_name ClipboardSharing
extends RefCounted

const MAX_BYTES := 65536
var main: Node3D
var _busy := false
var _queue: Array = []
var _last_remote := ""
var _epoch := 0
var _java: Object

func _init(owner: Node3D): main = owner

func _context() -> Array:
	var browser = main.screen_sources.focused_browser()
	var in_browser: bool = browser != null and browser.active
	return [main.current_host_id, in_browser, browser.get_instance_id() if in_browser else 0,
		browser.selected_page if in_browser else 0, main.primary_screen.get_instance_id(), main.primary_screen.content_tabs.selected_id, _epoch]

func _bridge() -> Object:
	if _java == null:
		var wrapper: Object = Engine.get_singleton("JavaClassWrapper")
		if wrapper != null: _java = wrapper.wrap("com.godot.game.GodotApp")
	return _java

func _read_local() -> Dictionary:
	if OS.get_name() == "Android":
		var bridge := _bridge()
		var value = JSON.parse_string(str(bridge.browserClipboardRead())) if bridge != null else null
		return value if value is Dictionary else {"ok":false}
	var text: String = _desktop_clipboard().text
	return {"ok":true,"text":text,"stamp":text,"local":text != _last_remote}

func _write_local(text: String, expected: Variant) -> bool:
	if OS.get_name() == "Android":
		var bridge := _bridge()
		return bridge != null and bridge.browserClipboardWrite(text,int(expected))
	var current := _desktop_clipboard()
	if current.text != str(expected): return false
	DisplayServer.clipboard_set(text)
	if current.bus != "": _klipper(current.bus, ["setClipboardContents","s",text])
	_last_remote = text
	return true

func _request(host_id: int, write: bool, text := "") -> Dictionary:
	var reply := {"done":false,"result":{}}
	main.stream_backend.request_clipboard(host_id,write,text,func(value):
		reply.result = value
		reply.done = true)
	var deadline := Time.get_ticks_msec()+3500
	while not reply.done and Time.get_ticks_msec()<deadline: await main.get_tree().process_frame
	return reply.result

func _copy_settle() -> void:
	await main.get_tree().create_timer(0.15).timeout

func _same_host(context: Array) -> bool:
	return main.is_streaming and main.current_host_id == context[0] and context[-1] == _epoch

func _status() -> void:
	main.ui_controller.set_status("Host clipboard sharing unavailable; check host support and clipboard permissions")

# User-triggered operations only. No clipboard polling, logging or persistence.
func cancel() -> void:
	_epoch += 1
	_queue.clear()

func perform(operation: String, send: Callable) -> void:
	if _queue.size() >= 8: return
	_queue.append({"operation":operation,"send":send,"context":_context()})
	if _busy: return
	_busy = true
	while not _queue.is_empty():
		var item: Dictionary = _queue.pop_front()
		if item.context == _context(): await _execute(item.operation,item.send,item.context)
	_busy = false

func _execute(operation: String, send: Callable, context: Array) -> void:
	var local := _read_local()
	if operation in ["copy","cut"]:
		send.call()
		if context[1] or not _same_host(context) or not local.get("ok",false): return
		await _copy_settle()
		if not _same_host(context): return
		var response := await _request(context[0],false)
		if _same_host(context) and response.get("ok",false):
			var text := str(response.get("text",""))
			if text.to_utf8_buffer().size() <= MAX_BYTES: _write_local(text,local.stamp)
		return
	if operation != "paste": return
	if not _same_host(context) or not local.get("ok",false):
		send.call()
		return
	var text := str(local.get("text",""))
	if text.to_utf8_buffer().size()>MAX_BYTES:
		main.ui_controller.set_status("Clipboard sharing supports text up to 64 KiB")
		return
	if context[1]:
		# A local browser copy wins. Otherwise refresh lazily, which also
		# handles Copy from the desktop application's own context menu.
		if not local.get("local",false):
			var response := await _request(context[0],false)
			if context != _context(): return
			if response.get("ok",false):
				var remote := str(response.get("text",""))
				if remote.to_utf8_buffer().size()<=MAX_BYTES: _write_local(remote,local.stamp)
		if context == _context(): send.call()
	elif local.get("local",false):
		var response := await _request(context[0],true,text)
		if context != _context() or not _same_host(context): return
		if not response.get("ok",false):
			_status()
			return # Never paste unrelated old host contents after a failed write.
		_write_local(text,local.stamp)
		send.call()
	else:
		send.call() # Host-to-host paste: preserve its current clipboard.

# Steam Frame: the SteamVR desktop is a nested KDE Plasma session with its own
# D-Bus, while Nightfall runs on its own Xwayland display under gamescope, so
# Godot's clipboard isn't shared with it. Use that session's Klipper when it
# answers; otherwise Godot's clipboard as before.
const KLIPPER_CALL := ["--json=short","--timeout=1","--","call","org.kde.klipper","/klipper","org.kde.klipper.klipper"]

# busctl's output (stdout only), or "" on failure.
static func _klipper(bus: String, args: Array) -> String:
	var out: Array = []
	var code := OS.execute("busctl", [bus] + KLIPPER_CALL + args, out)
	return str(out[0]) if code == 0 and out.size() > 0 else ""

const KDE_PROGRAMS := ["kwin_wayland","kwin_wayland_wr","kwin_x11","startplasma-way","plasmashell","klipper","kded6","kded5"]

# The local clipboard and the bus it came from, looked up afresh on each use
# (nothing cached): Klipper on DBUS_SESSION_BUS_ADDRESS of each of the
# desktop's KDE processes in /proc first, the session bus last; Godot's
# clipboard (bus "") when none answers or off Linux.
static func _desktop_clipboard() -> Dictionary:
	if OS.get_name() == "Linux" and FileAccess.file_exists("/usr/bin/busctl"):
		var procs := []
		for pid in DirAccess.get_directories_at("/proc"):
			var name := read_proc("/proc/%s/comm" % pid).get_string_from_utf8().strip_edges() if pid.is_valid_int() else ""
			if KDE_PROGRAMS.has(name): procs.append({"name":name,"bus":env_value(read_proc("/proc/%s/environ" % pid), "DBUS_SESSION_BUS_ADDRESS")})
		for bus in klipper_buses(procs):
			var reply := parse_klipper_reply(_klipper(bus, ["getClipboardContents"]))
			if reply.ok: return {"bus":bus,"text":reply.text}
	return {"bus":"","text":DisplayServer.clipboard_get()}

static func klipper_buses(procs: Array) -> Array:
	var buses := []
	for p in procs:
		if p.bus != "" and not buses.has("--address=" + p.bus): buses.append("--address=" + p.bus)
	buses.append("--user")
	return buses

# Godot's FileAccess sees /proc files as 0 bytes long, so they are read in pieces.
static func read_proc(path: String) -> PackedByteArray:
	var data := PackedByteArray()
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null: return data
	while data.size() < 1048576:
		var piece := f.get_buffer(4096)
		if piece.is_empty(): break
		data.append_array(piece)
	return data

static func env_value(environ: PackedByteArray, key: String) -> String:
	for entry in _split_nul(environ):
		if entry.begins_with(key + "="): return entry.substr(key.length() + 1)
	return ""

static func _split_nul(data: PackedByteArray) -> PackedStringArray:
	var parts := PackedStringArray()
	var start := 0
	for i in data.size() + 1:
		if i == data.size() or data[i] == 0:
			if i > start: parts.append(data.slice(start, i).get_string_from_utf8())
			start = i + 1
	return parts

# busctl --json=short reply ({"type":"s","data":["text"]}): the first line that is JSON.
static func parse_klipper_reply(reply: String) -> Dictionary:
	for line in reply.split("\n", false):
		if line.begins_with("{"):
			var value = JSON.parse_string(line)
			if value is Dictionary and value.get("data") is Array and value.data.size() > 0:
				return {"ok":true,"text":str(value.data[0])}
	return {"ok":false,"text":""}
