class_name RoomLibrary
extends RefCounted

# The user's imported 3D rooms: user://rooms/<id>.glb, listed with their names
# in user://rooms/rooms.json in import order. Background lists them by name.

const DIR := "user://rooms"
const INDEX := "user://rooms/rooms.json"
# The one room 0.9.3 previews kept before rooms had names.
const LEGACY_FILE := "custom.glb"
const LEGACY_NAME := "Your Room"
const NAME_MAX := 32

## [{id, name, file}] for rooms whose file is there, oldest first.
static func rooms() -> Array:
	var listed := _read()
	var changed := false
	if FileAccess.file_exists(DIR.path_join(LEGACY_FILE)) and not listed.any(func(r): return r.file == LEGACY_FILE):
		listed.append({"id": "custom", "name": LEGACY_NAME, "file": LEGACY_FILE})
		changed = true
	var present := listed.filter(func(r): return FileAccess.file_exists(DIR.path_join(r.file)))
	if changed or present.size() != listed.size():
		_write(present)
	return present

static func path(room: Dictionary) -> String:
	return DIR.path_join(room.file)

static func find(id: String) -> int:
	var listed := rooms()
	for i in listed.size():
		if listed[i].id == id:
			return i
	return -1

## A fresh id and its file path, for an import to copy into.
static func new_room() -> Dictionary:
	var id := "room-%d-%d" % [int(Time.get_unix_time_from_system()), randi() % 10000]
	return {"id": id, "file": id + ".glb"}

static func add(id: String, file: String, name: String) -> void:
	var listed := _read()
	listed.append({"id": id, "file": file, "name": clean_name(name)})
	_write(listed)

static func rename(id: String, name: String) -> void:
	var listed := _read()
	for room in listed:
		if room.id == id:
			room.name = clean_name(name)
	_write(listed)

static func remove(id: String) -> void:
	var listed := _read()
	for room in listed:
		if room.id == id:
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path(room)))
	_write(listed.filter(func(r): return r.id != id))

## "nightfall_red-room.glb" -> "Nightfall Red Room".
static func name_from_file(file_name: String) -> String:
	var base := file_name.get_file()
	if base.get_extension().to_lower() in ["glb", "gltf"]:
		base = base.get_basename()
	var words: PackedStringArray = []
	for word in base.replace("_", " ").replace("-", " ").split(" ", false):
		words.append(word.substr(0, 1).to_upper() + word.substr(1))
	var name := " ".join(words)
	return clean_name(name) if not name.is_empty() else "Room"

static func clean_name(name: String) -> String:
	var trimmed := name.strip_edges().substr(0, NAME_MAX).strip_edges()
	return trimmed if not trimmed.is_empty() else "Room"

static func _read() -> Array:
	if not FileAccess.file_exists(INDEX):
		return []
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(INDEX))
	if not parsed is Array:
		return []
	return parsed.filter(func(r): return r is Dictionary and r.get("id") is String \
		and r.get("file") is String and r.get("name") is String)

static func _write(listed: Array) -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR))
	var file := FileAccess.open(INDEX, FileAccess.WRITE)
	if file:
		file.store_string(JSON.stringify(listed, "\t"))
