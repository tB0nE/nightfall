extends SceneTree

# The website's environment catalogue (RoomCatalogue) and the room files it
# installs (RoomLibrary), against a local stand-in for the website
# (fixtures/room_catalogue_server.py), so the live download counts don't move.

var _server_pid := -1

func _initialize() -> void:
	# The runner keeps user data between runs; start without rooms or cache.
	_remove_tree(ProjectSettings.globalize_path(RoomLibrary.DIR))
	_test_parsing()
	_test_check_glb()
	_test_library_sources()
	var port := _start_server()
	assert(port > 0, "the fixture server started")
	var catalogue := RoomCatalogue.new()
	catalogue.origin = "http://127.0.0.1:%d" % port
	root.add_child(catalogue)
	await process_frame
	await _test_browsing(catalogue)
	await _test_downloads(catalogue)
	catalogue.queue_free()
	OS.kill(_server_pid)
	print("Room catalogue tests passed")
	quit()

func _test_parsing() -> void:
	var page := RoomCatalogue.parse_page(JSON.stringify({"api_version": 1, "next_cursor": "abc",
		"items": [{"id": "a-1", "title": "  A  ", "download_url": "/d", "file_size": 10.0, "has_audio": true, "new_field": 1},
			{"id": "BAD", "download_url": "/d"}, {"id": "b", "title": 5}, "nope"]}))
	assert(page.items.size() == 1 and page.next_cursor == "abc", str(page))
	var a: Dictionary = page.items[0]
	assert(a.title == "A" and a.file_size == 10 and a.has_audio and a.author == "" and a.category == "")
	assert(RoomCatalogue.parse_page("{}").items.is_empty())
	assert(RoomCatalogue.parse_page(JSON.stringify({"items": [], "next_cursor": null})).next_cursor == null)
	assert(RoomCatalogue.parse_page(JSON.stringify({"api_version": 2, "items": []})).error == "version")
	assert(RoomCatalogue.parse_page("not json").error == "error")
	assert(RoomCatalogue.is_valid_id("e441c6aa-887f-453d-9644-425cc00c3ecd"))
	for bad in ["", "../x", "A", "a/b", "a b"]:
		assert(not RoomCatalogue.is_valid_id(bad), bad)
	assert(RoomCatalogue.retry_after(PackedStringArray(["Content-Type: x", "Retry-After: 7"])) == 7)
	assert(RoomCatalogue.retry_after(PackedStringArray(["retry-after: 9999"])) == RoomCatalogue.MAX_RETRY_AFTER)
	assert(RoomCatalogue.retry_after(PackedStringArray(["Retry-After: Wed, 21 Oct 2026 07:28:00 GMT"])) == 10)
	assert(RoomCatalogue.retry_after(PackedStringArray()) == 0)
	var catalogue := RoomCatalogue.new()
	assert(catalogue.resolve("/api/v1/x") == "https://nightfallvr.com/api/v1/x")
	assert(catalogue.resolve("https://cdn.example/x") == "https://cdn.example/x")
	assert(catalogue.resolve("//evil.example/x") == "" and catalogue.resolve("http://plain/x") == "" and catalogue.resolve("x") == "")
	catalogue.filters = {"category": "bedroom", "posture": "lying", "sort": "downloads"}
	var url := catalogue.list_url("a/b=?")
	assert(url.contains("category=bedroom") and not url.contains("posture") and url.contains("sort=downloads"), url)
	assert(url.contains("cursor=a%2Fb%3D%3F"), url)
	# Duplicates and rooms built into the app are left out.
	catalogue.add_items([{"id": "x"}, {"id": RoomCatalogue.BUILT_IN_TWINS[0]}, {"id": "x"}, {"id": "y"}])
	assert(catalogue.items.map(func(i): return i.id) == ["x", "y"])
	catalogue.free()
	# Updates: only when the website's upload time differs.
	var room := {"id": "r", "source": {"catalogue_id": "x", "uploaded_at": "2026-01-01"}}
	assert(not RoomCatalogue.has_update(room, {"uploaded_at": "2026-01-01"}))
	assert(RoomCatalogue.has_update(room, {"uploaded_at": "2026-02-01"}))
	assert(not RoomCatalogue.has_update({"id": "own"}, {"uploaded_at": "2026-02-01"}))
	assert(BackgroundMenu.size_text(8310024) == "8.3 MB")
	assert(BackgroundMenu._thousands(48217) == "48,217" and BackgroundMenu._thousands(512) == "512")

func _test_check_glb() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("user://glb"))
	var good := "user://glb/good.glb"
	write_triangle_glb(good)
	assert(RoomLibrary.check_glb(good) == "", RoomLibrary.check_glb(good))
	var bytes := FileAccess.get_file_as_bytes(good)
	_write("user://glb/cut.glb", bytes.slice(0, bytes.size() - 8))
	assert(RoomLibrary.check_glb("user://glb/cut.glb").contains("incomplete"))
	var wrong := bytes.duplicate()
	wrong[0] = 0
	_write("user://glb/wrong.glb", wrong)
	assert(RoomLibrary.check_glb("user://glb/wrong.glb") == "not a .glb file")
	assert(RoomLibrary.check_glb("user://glb/none.glb") != "")
	write_triangle_glb("user://glb/external.glb", {"buffers": [{"byteLength": 36, "uri": "data.bin"}]})
	assert(RoomLibrary.check_glb("user://glb/external.glb").contains("external"))
	write_triangle_glb("user://glb/draco.glb", {"extensionsRequired": ["KHR_draco_mesh_compression"]})
	assert(RoomLibrary.check_glb("user://glb/draco.glb").contains("KHR_draco_mesh_compression"))
	write_triangle_glb("user://glb/unlit.glb", {"extensionsRequired": ["KHR_materials_unlit"]})
	assert(RoomLibrary.check_glb("user://glb/unlit.glb") == "")

func _test_library_sources() -> void:
	var own := RoomLibrary.new_room()
	_write(RoomLibrary.DIR.path_join(own.file), PackedByteArray([1]))
	RoomLibrary.add(own.id, own.file, "My Room")
	var downloaded := {"id": "dl-1", "file": "dl-1.glb"}
	_write(RoomLibrary.DIR.path_join("dl-1.glb"), PackedByteArray([1]))
	_write(RoomLibrary.DIR.path_join("dl-1.webp"), PackedByteArray([1]))
	RoomLibrary.add("dl-1", "dl-1.glb", "Downloaded", {"catalogue_id": "abc", "uploaded_at": "t1"}, "dl-1.webp")
	assert(RoomLibrary.custom_rooms().map(func(r): return r.id) == [own.id])
	assert(RoomLibrary.catalogue_rooms().map(func(r): return r.id) == ["dl-1"])
	assert(RoomLibrary.find_catalogue("abc").id == "dl-1" and RoomLibrary.find_catalogue("nope").is_empty())
	assert(RoomLibrary.get_room(own.id).name == "My Room")
	# An update points the room at the new file and drops the old one.
	_write(RoomLibrary.DIR.path_join("dl-2.glb"), PackedByteArray([2]))
	RoomLibrary.replace_file("dl-1", "dl-2.glb", {"catalogue_id": "abc", "uploaded_at": "t2"}, "")
	var updated := RoomLibrary.get_room("dl-1")
	assert(updated.file == "dl-2.glb" and updated.source.uploaded_at == "t2" and updated.name == "Downloaded")
	assert(not FileAccess.file_exists(RoomLibrary.DIR.path_join("dl-1.glb")))
	RoomLibrary.remove("dl-1")
	assert(not FileAccess.file_exists(RoomLibrary.DIR.path_join("dl-2.glb")) and not FileAccess.file_exists(RoomLibrary.DIR.path_join("dl-1.webp")))
	RoomLibrary.remove(own.id)
	assert(RoomLibrary.rooms().is_empty())

func _test_browsing(catalogue: RoomCatalogue) -> void:
	# Page 1, an empty page with a cursor, then page 3: one load follows them
	# all (the list is short), without duplicates or the built-in twin.
	catalogue.browse()
	await _until(func(): return not catalogue.loading)
	assert(catalogue.error == "", catalogue.error)
	assert(catalogue.items.map(func(i): return i.id) == ["good", "bed", "cut"], str(catalogue.items.map(func(i): return i.id)))
	assert(not catalogue.has_more())
	# Changing the filters while a page is on its way drops it.
	catalogue.browse()
	catalogue.browse({"category": "bedroom"})
	await _until(func(): return not catalogue.loading)
	assert(catalogue.items.map(func(i): return i.id) == ["bed"])
	# Thumbnails come from the website once, then the disk cache.
	catalogue.browse({"category": ""})
	await _until(func(): return not catalogue.loading)
	var good: Dictionary = catalogue.items[0]
	assert(catalogue.thumbnail(good) == null)
	await _until(func(): return catalogue.thumbnail(good) != null)
	assert(FileAccess.file_exists(RoomCatalogue.thumbnail_cache_path("good")))
	assert(catalogue.thumbnail(catalogue.items[1]) == null)  # 404: stays a placeholder
	# The website down: the saved first page is shown, marked offline.
	var origin := catalogue.origin
	catalogue.origin = "http://127.0.0.1:1"
	catalogue.browse()
	await _until(func(): return not catalogue.loading)
	assert(catalogue.error == "offline" and catalogue.offline and catalogue.items.size() == 2, "%s %s %d" % [catalogue.error, catalogue.offline, catalogue.items.size()])
	catalogue.origin = origin

func _test_downloads(catalogue: RoomCatalogue) -> void:
	var good: Dictionary = catalogue.items[0]
	# Installs through the counted link (a relative redirect), with the
	# website's details kept, and only after the file checks out.
	assert(catalogue.start_download(good))
	assert(not catalogue.start_download(catalogue.items[1]), "one at a time")
	await _until(func(): return not catalogue.is_downloading())
	assert(not catalogue.download_errors.has("good"), "%s %s" % [catalogue.download_errors, catalogue.last_download_result])
	var room := RoomLibrary.find_catalogue("good")
	assert(not room.is_empty() and room.name == "Good Room" and room.source.license == "MIT" and room.source.author == "Tester")
	assert(room.source.details_url.ends_with("/api/v1/environments/good"))
	assert(RoomLibrary.check_glb(RoomLibrary.path(room)) == "")
	assert(FileAccess.file_exists(RoomLibrary.thumbnail_path(room)), "the thumbnail is kept for offline use")
	assert(_parts() == 0)
	# Downloading it again replaces the installed copy, rather than adding one.
	assert(catalogue.start_download(good))
	await _until(func(): return not catalogue.is_downloading())
	assert(RoomLibrary.catalogue_rooms().size() == 1 and RoomLibrary.find_catalogue("good").id == room.id)
	# Failures leave nothing installed and no partial file.
	var cases := {"cut": "invalid:", "missing": "missing", "busy": "busy", "broken": "busy", "big": "too_large"}
	catalogue._download_http.body_size_limit = FileAccess.get_file_as_bytes(RoomLibrary.path(RoomLibrary.find_catalogue("good"))).size() + 100
	for id in cases:
		var item := good.duplicate()
		item.id = id
		item.download_url = "/api/v1/environments/%s/download" % id
		assert(catalogue.start_download(item), id)
		await _until(func(): return not catalogue.is_downloading())
		assert(str(catalogue.download_errors.get(id, "")).begins_with(cases[id]), "%s: %s" % [id, catalogue.download_errors.get(id)])
		assert(RoomLibrary.find_catalogue(id).is_empty() and _parts() == 0, id)
	catalogue._download_http.body_size_limit = RoomLibrary.MAX_FILE_BYTES
	# Too big by the website's own figure: refused before downloading.
	var huge := good.duplicate()
	huge.id = "huge"
	huge.file_size = RoomLibrary.MAX_FILE_BYTES + 1
	assert(not catalogue.start_download(huge) and catalogue.download_errors.huge == "too_large")
	# Cancelling leaves nothing behind.
	var slow := good.duplicate()
	slow.id = "slow"
	slow.download_url = "/api/v1/environments/good/download?delay=2"
	assert(catalogue.start_download(slow))
	catalogue.cancel_download()
	assert(not catalogue.is_downloading() and RoomLibrary.find_catalogue("slow").is_empty() and _parts() == 0)
	# Leftovers from a download the app was closed during are cleared.
	_write(RoomLibrary.DIR.path_join("room-1.part"), PackedByteArray([1]))
	RoomCatalogue.clean_partial_downloads()
	assert(_parts() == 0)
	RoomLibrary.remove(room.id)

func _parts() -> int:
	return Array(DirAccess.get_files_at(RoomLibrary.DIR)).filter(func(f): return f.ends_with(".part")).size()

func _until(condition: Callable, seconds: float = 10.0) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000)
	while not condition.call():
		assert(Time.get_ticks_msec() < deadline, "timed out")
		if Time.get_ticks_msec() >= deadline:
			return
		await process_frame

func _start_server() -> int:
	var dir := ProjectSettings.globalize_path("user://fixture")
	DirAccess.make_dir_recursive_absolute(dir)
	write_triangle_glb("user://fixture/room.glb")
	var port_file := dir.path_join("port")
	DirAccess.remove_absolute(port_file)
	_server_pid = OS.create_process("/usr/bin/python3", [ProjectSettings.globalize_path("res://test/fixtures/room_catalogue_server.py"),
		port_file, dir.path_join("room.glb")])
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		if FileAccess.file_exists(port_file):
			var text := FileAccess.get_file_as_string(port_file).strip_edges()
			if text.is_valid_int():
				return int(text)
		OS.delay_msec(50)
	return -1

func _write(path: String, bytes: PackedByteArray) -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_buffer(bytes)
	file.close()

# A .glb with one root node holding one triangle; `extra` is merged into its
# glTF JSON.
static func write_triangle_glb(path: String, extra: Dictionary = {}) -> void:
	var points := PackedFloat32Array([0, 0, 0, 1, 0, 0, 0, 1, 0]).to_byte_array()
	var gltf := {"asset": {"version": "2.0", "generator": "test"}, "scene": 0,
		"scenes": [{"nodes": [0]}], "nodes": [{"name": "Floor", "mesh": 0}],
		"meshes": [{"primitives": [{"attributes": {"POSITION": 0}}]}],
		"accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
			"min": [0, 0, 0], "max": [1, 1, 0]}],
		"bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": points.size()}],
		"buffers": [{"byteLength": points.size()}]}
	gltf.merge(extra, true)
	var text := JSON.stringify(gltf).to_utf8_buffer()
	while text.size() % 4 != 0:
		text.append(32)
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_32(0x46546C67)
	file.store_32(2)
	file.store_32(12 + 8 + text.size() + 8 + points.size())
	file.store_32(text.size())
	file.store_32(0x4E4F534A)
	file.store_buffer(text)
	file.store_32(points.size())
	file.store_32(0x004E4942)
	file.store_buffer(points)
	file.close()

func _remove_tree(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path):
		return
	for dir in DirAccess.get_directories_at(path):
		_remove_tree(path.path_join(dir))
	for file in DirAccess.get_files_at(path):
		DirAccess.remove_absolute(path.path_join(file))
	DirAccess.remove_absolute(path)
