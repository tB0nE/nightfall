class_name RoomLibrary
extends RefCounted

# The user's 3D rooms: user://rooms/<id>.glb, listed with their names in
# user://rooms/rooms.json in import order. A room downloaded from the website's
# catalogue also has `source` (catalogue id, title, author, licence, upload
# time, size, category, posture) and `thumbnail` (<id>.webp); one the user
# imported from a file has neither. Background lists them by name.

const DIR := "user://rooms"
const INDEX := "user://rooms/rooms.json"
# The one room 0.9.3 previews kept before rooms had names.
const LEGACY_FILE := "custom.glb"
const LEGACY_NAME := "Your Room"
const NAME_MAX := 32
# Matches the website's limit; larger files are refused while downloading.
const MAX_FILE_BYTES := 64000000

## [{id, name, file, source?, thumbnail?}] for rooms whose file is there,
## oldest first.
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

static func add(id: String, file: String, name: String, source: Dictionary = {}, thumbnail: String = "") -> void:
	var listed := _read()
	var room := {"id": id, "file": file, "name": clean_name(name)}
	if not source.is_empty():
		room.source = source
	if not thumbnail.is_empty():
		room.thumbnail = thumbnail
	listed.append(room)
	_write(listed)

## Rooms from the website's catalogue, and the user's own imports.
static func catalogue_rooms() -> Array:
	return rooms().filter(func(r): return is_from_catalogue(r))

static func custom_rooms() -> Array:
	return rooms().filter(func(r): return not is_from_catalogue(r))

static func is_from_catalogue(room: Dictionary) -> bool:
	return room.get("source") is Dictionary and str(room.source.get("catalogue_id", "")) != ""

## The installed room downloaded as catalogue item `catalogue_id`, or {}.
static func find_catalogue(catalogue_id: String) -> Dictionary:
	for room in rooms():
		if is_from_catalogue(room) and room.source.catalogue_id == catalogue_id:
			return room
	return {}

static func get_room(id: String) -> Dictionary:
	for room in rooms():
		if room.id == id:
			return room
	return {}

## Points room `id` at a newly downloaded file (an update), deleting the old.
static func replace_file(id: String, file: String, source: Dictionary, thumbnail: String) -> void:
	var listed := _read()
	for room in listed:
		if room.id != id:
			continue
		if room.file != file:
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path(room)))
		room.file = file
		room.source = source
		if not thumbnail.is_empty():
			if room.get("thumbnail", "") != thumbnail and room.get("thumbnail", "") != "":
				DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR.path_join(room.thumbnail)))
			room.thumbnail = thumbnail
	_write(listed)

static func thumbnail_path(room: Dictionary) -> String:
	var file := str(room.get("thumbnail", ""))
	return DIR.path_join(file) if not file.is_empty() else ""

## "" if the file at `path` is a self-contained glTF 2 binary the room loader
## can take, else what's wrong. Reads only the header and JSON chunk; the
## loader still checks triangles and meshes when the room is shown.
static func check_glb(file_path: String) -> String:
	var file := FileAccess.open(file_path, FileAccess.READ)
	if file == null:
		return "the file couldn't be read"
	var actual := file.get_length()
	if actual > MAX_FILE_BYTES:
		return "too large (%d MB; the limit is 64 MB)" % [actual / 1000000]
	if actual < 20:
		return "not a .glb file"
	var magic := file.get_32()
	var version := file.get_32()
	var declared := file.get_32()
	if magic != 0x46546C67:
		return "not a .glb file"
	if version != 2:
		return "glTF version %d isn't supported" % version
	if declared != actual:
		return "the file is incomplete (%d of %d bytes)" % [actual, declared]
	var json_length := file.get_32()
	var json_kind := file.get_32()
	if json_kind != 0x4E4F534A or json_length <= 0 or 20 + json_length > actual:
		return "the .glb has no glTF data"
	var gltf = JSON.parse_string(file.get_buffer(json_length).get_string_from_utf8())
	if not gltf is Dictionary:
		return "the .glb's glTF data couldn't be read"
	for buffer in gltf.get("buffers", []):
		if buffer is Dictionary and buffer.has("uri"):
			return "the .glb uses external files; export it as one .glb"
	for image in gltf.get("images", []):
		if image is Dictionary and image.has("uri"):
			return "the .glb uses external images; embed the textures"
	var required = gltf.get("extensionsRequired", [])
	for extension in (required if required is Array else []):
		if not str(extension) in SUPPORTED_REQUIRED_EXTENSIONS:
			return "the .glb needs %s, which isn't supported" % str(extension)
	return ""

# Extensions a room may require; Draco and meshopt compression aren't among them.
const SUPPORTED_REQUIRED_EXTENSIONS := ["KHR_materials_unlit", "KHR_texture_transform",
	"KHR_mesh_quantization", "KHR_materials_emissive_strength", "KHR_lights_punctual"]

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
			if str(room.get("thumbnail", "")) != "":
				DirAccess.remove_absolute(ProjectSettings.globalize_path(DIR.path_join(room.thumbnail)))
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
