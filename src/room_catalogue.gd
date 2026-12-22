class_name RoomCatalogue
extends Node

## The website's environment catalogue (nightfallvr.com/environments): browse
## approved rooms, fetch their thumbnails, and download one into RoomLibrary.
## Only catalogue, thumbnail and explicit download requests go to the website.
## API: nightfall-website docs/environments.md, read API v1, no account.

signal changed                                  # results, loading or error changed
signal thumbnail_ready(catalogue_id: String)
signal download_changed(catalogue_id: String)   # progress, finished or failed

const ORIGIN := "https://nightfallvr.com"
const API_VERSION := 1
const PAGE_SIZE := 24
# A filtered page can come back short or empty with a cursor; keep following
# it, but only this many requests per load.
const MAX_REQUESTS_PER_LOAD := 6
const LIST_TIMEOUT := 15.0
const THUMBNAIL_TIMEOUT := 20.0
const DOWNLOAD_TIMEOUT := 900.0
const THUMBNAIL_SIZE := Vector2i(320, 200)
const MAX_THUMBNAIL_TEXTURES := 64
const MAX_THUMBNAIL_REQUESTS := 2
const MAX_RETRY_AFTER := 60
const CACHE_DIR := "user://rooms/catalogue"
const CATEGORIES := ["cinema", "bedroom", "workspace", "outdoors", "space", "other"]
const POSTURES := ["seated", "reclined", "standing"]
const SORTS := ["newest", "downloads"]
# Catalogue copies of rooms built into the app; the built-in one is shown.
const BUILT_IN_TWINS := ["5f23c5fb-051f-4307-a563-c33b35254693"]

var origin := ORIGIN
## {category: "", posture: "", sort: "newest"}; "" means all.
var filters := {"category": "", "posture": "", "sort": "newest"}
## Items from the website, in order, without duplicates or built-in twins.
var items: Array = []
var next_cursor = null
var loading := false
## "" or why the last load failed; the results shown may then be cached.
var error := ""
## The results came from the cache because the website couldn't be reached.
var offline := false
## When a failed load may be retried (Retry-After), in engine msec; 0 = now.
var retry_at_msec := 0

## The download in progress: {catalogue_id, received, total, stage} or {}.
## stage: "downloading" or "checking".
var download := {}
## catalogue_id -> why its last download failed.
var download_errors := {}
## The last download's HTTPRequest result and status code, for logs.
var last_download_result := []

var _generation := 0
var _ids := {}
var _requests_this_load := 0
var _list: HTTPRequest
var _download_http: HTTPRequest
var _download_item := {}
var _download_part := ""
var _download_room := {}
var _thumbnail_queue: Array = []
var _thumbnail_busy := {}       # catalogue_id -> HTTPRequest
var _thumbnails := {}           # catalogue_id -> Texture2D
var _thumbnail_order: Array = []

func _ready() -> void:
	_ensure_requests()

func _ensure_requests() -> void:
	if _list != null:
		return
	_list = _make_http(LIST_TIMEOUT)
	_list.request_completed.connect(_on_list_completed)
	_download_http = _make_http(DOWNLOAD_TIMEOUT)
	_download_http.body_size_limit = RoomLibrary.MAX_FILE_BYTES
	_download_http.request_completed.connect(_on_download_completed)
	set_process(false)

func _make_http(timeout: float) -> HTTPRequest:
	var http := HTTPRequest.new()
	http.use_threads = true
	http.timeout = timeout
	http.max_redirects = 5
	add_child(http)
	return http

# --- Browsing ---------------------------------------------------------------

## Starts over with these filters (keys as `filters`), dropping older results
## and any answer still on its way.
func browse(new_filters: Dictionary = {}) -> void:
	_ensure_requests()
	for key in new_filters:
		if filters.has(key):
			filters[key] = str(new_filters[key])
	_generation += 1
	items = []
	_ids = {}
	next_cursor = null
	error = ""
	offline = false
	_requests_this_load = 0
	_list.cancel_request()
	loading = false
	_request_page()

## Loads the next page, if there is one.
func load_more() -> void:
	if loading or next_cursor == null:
		return
	_requests_this_load = 0
	_request_page()

func has_more() -> bool:
	return next_cursor != null

func list_url(cursor = null) -> String:
	var query := PackedStringArray(["limit=%d" % PAGE_SIZE, "sort=" + (filters.sort if filters.sort in SORTS else "newest")])
	if filters.category in CATEGORIES:
		query.append("category=" + filters.category)
	if filters.posture in POSTURES:
		query.append("posture=" + filters.posture)
	if cursor != null:
		query.append("cursor=" + str(cursor).uri_encode())
	return origin + "/api/v1/environments?" + "&".join(query)

func _request_page() -> void:
	if Time.get_ticks_msec() < retry_at_msec:
		error = "busy"
		changed.emit()
		return
	loading = true
	_requests_this_load += 1
	var generation := _generation
	_list.set_meta(&"generation", generation)
	if _list.request(list_url(next_cursor)) != OK:
		_list_failed(generation, "offline", 0)
	changed.emit()

func _on_list_completed(result: int, code: int, headers: PackedStringArray, body: PackedByteArray) -> void:
	var generation: int = _list.get_meta(&"generation", -1)
	if generation != _generation:
		return  # the filters changed while it was on its way
	if result != HTTPRequest.RESULT_SUCCESS:
		_list_failed(generation, "offline", 0)
		return
	if code != 200:
		_list_failed(generation, "busy" if code == 429 or code >= 500 else "error", retry_after(headers))
		return
	var page := parse_page(body.get_string_from_utf8())
	if page.has("error"):
		_list_failed(generation, page.error, 0)
		return
	var first := items.is_empty() and next_cursor == null
	add_items(page.items)
	next_cursor = page.next_cursor
	error = ""
	offline = false
	if first and not page.items.is_empty():
		_save_cache(page)
	# A short or empty page with a cursor isn't the end: keep going a little.
	if next_cursor != null and items.size() < PAGE_SIZE and _requests_this_load < MAX_REQUESTS_PER_LOAD:
		_request_page()
		return
	loading = false
	changed.emit()

func _list_failed(generation: int, reason: String, wait_seconds: int) -> void:
	if generation != _generation:
		return
	loading = false
	error = reason
	if wait_seconds > 0:
		retry_at_msec = Time.get_ticks_msec() + wait_seconds * 1000
	if items.is_empty():
		var cached := _load_cache()
		if not cached.is_empty():
			add_items(cached.items)
			offline = true
	changed.emit()

## Seconds from a Retry-After header (capped), or 0.
static func retry_after(headers: PackedStringArray) -> int:
	for header in headers:
		if header.to_lower().begins_with("retry-after:"):
			var value := header.substr(header.find(":") + 1).strip_edges()
			if value.is_valid_int():
				return clampi(int(value), 1, MAX_RETRY_AFTER)
			return 10
	return 0

## A list response as {items, next_cursor}, or {error}.
static func parse_page(text: String) -> Dictionary:
	var json := JSON.new()
	if json.parse(text) != OK:
		return {"error": "error"}
	var parsed = json.data
	if not parsed is Dictionary:
		return {"error": "error"}
	var version = parsed.get("api_version", API_VERSION)
	if not (version is float or version is int) or int(version) != API_VERSION:
		return {"error": "version"}
	var listed = parsed.get("items", [])
	var cursor = parsed.get("next_cursor")
	var valid: Array = []
	for item in (listed if listed is Array else []):
		var clean := clean_item(item)
		if not clean.is_empty():
			valid.append(clean)
	return {"items": valid, "next_cursor": cursor if cursor is String and not cursor.is_empty() else null}

## The fields the app uses from one catalogue item, or {} if it's unusable.
static func clean_item(item) -> Dictionary:
	if not item is Dictionary:
		return {}
	var id := str(item.get("id", ""))
	if not is_valid_id(id) or not item.get("download_url") is String:
		return {}
	var size = item.get("file_size", 0)
	var tags: Array = []
	for tag in (item.get("tags") if item.get("tags") is Array else []):
		tags.append(str(tag))
	return {
		"id": id,
		"title": _text(item.get("title"), "Room").substr(0, 80),
		"description": _text(item.get("description"), "").substr(0, 400),
		"author": _text(item.get("author"), "").substr(0, 60),
		"category": _text(item.get("category"), ""),
		"posture": _text(item.get("posture"), ""),
		"tags": tags,
		"license": _text(item.get("license"), ""),
		"uploaded_at": _text(item.get("uploaded_at"), ""),
		"downloads": int(item.get("downloads", 0)) if (item.get("downloads") is float or item.get("downloads") is int) else 0,
		"file_size": int(size) if (size is float or size is int) else 0,
		"triangles": int(item.get("triangles", 0)) if (item.get("triangles") is float or item.get("triangles") is int) else 0,
		"materials": int(item.get("materials", 0)) if (item.get("materials") is float or item.get("materials") is int) else 0,
		"has_audio": item.get("has_audio") == true,
		"thumbnail_url": _text(item.get("thumbnail_url"), ""),
		"download_url": str(item.download_url),
	}

static func _text(value, fallback: String) -> String:
	return str(value).strip_edges() if value is String and not str(value).strip_edges().is_empty() else fallback

static func is_valid_id(id: String) -> bool:
	if id.is_empty() or id.length() > 64:
		return false
	for c in id:
		if not (c >= "a" and c <= "z") and not (c >= "0" and c <= "9") and c != "-":
			return false
	return true

## Appends items not seen yet and not built into the app.
func add_items(new_items: Array) -> void:
	for item in new_items:
		if _ids.has(item.id) or item.id in BUILT_IN_TWINS:
			continue
		_ids[item.id] = true
		items.append(item)

## A URL from the API: one starting "/" is on the website's origin.
func resolve(url: String) -> String:
	if url.begins_with("https://"):
		return url
	if url.begins_with("/") and not url.begins_with("//"):
		return origin + url
	return ""

func _save_cache(page: Dictionary) -> void:
	if filters.category != "" or filters.posture != "" or filters.sort != "newest":
		return
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(CACHE_DIR))
	var file := FileAccess.open(CACHE_DIR.path_join("list.json"), FileAccess.WRITE)
	if file:
		file.store_string(JSON.stringify({"api_version": API_VERSION, "items": page.items, "next_cursor": null}))

func _load_cache() -> Dictionary:
	var path := CACHE_DIR.path_join("list.json")
	if not FileAccess.file_exists(path):
		return {}
	var page := parse_page(FileAccess.get_file_as_string(path))
	if page.has("error"):
		return {}
	page.items = page.items.filter(func(i):
		return (filters.category == "" or i.category == filters.category) and (filters.posture == "" or i.posture == filters.posture))
	return page

# --- Thumbnails -------------------------------------------------------------

## The item's thumbnail if it's loaded; otherwise starts loading it (from the
## disk cache, or the website) and returns null. thumbnail_ready follows.
func thumbnail(item: Dictionary) -> Texture2D:
	var id: String = item.get("id", "")
	if _thumbnails.has(id):
		return _thumbnails[id]
	if not is_valid_id(id):
		return null
	var cached := thumbnail_cache_path(id)
	if FileAccess.file_exists(cached):
		var image := Image.load_from_file(ProjectSettings.globalize_path(cached))
		if image:
			_keep_thumbnail(id, ImageTexture.create_from_image(image))
			return _thumbnails[id]
	var url := resolve(str(item.get("thumbnail_url", "")))
	if url.is_empty() or _thumbnail_busy.has(id) or _thumbnail_queue.any(func(q): return q.id == id):
		return null
	_thumbnail_queue.append({"id": id, "url": url})
	_next_thumbnail()
	return null

static func thumbnail_cache_path(id: String) -> String:
	return CACHE_DIR.path_join("thumbs").path_join(id + ".webp")

func _next_thumbnail() -> void:
	while _thumbnail_busy.size() < MAX_THUMBNAIL_REQUESTS and not _thumbnail_queue.is_empty():
		var job: Dictionary = _thumbnail_queue.pop_front()
		var http := _make_http(THUMBNAIL_TIMEOUT)
		http.body_size_limit = 5000000
		_thumbnail_busy[job.id] = http
		http.request_completed.connect(func(result, code, _headers, body):
			_thumbnail_busy.erase(job.id)
			http.queue_free()
			if result == HTTPRequest.RESULT_SUCCESS and code == 200:
				var texture := _store_thumbnail(job.id, body)
				if texture:
					thumbnail_ready.emit(job.id)
			_next_thumbnail())
		if http.request(job.url) != OK:
			_thumbnail_busy.erase(job.id)
			http.queue_free()

func _store_thumbnail(id: String, body: PackedByteArray) -> Texture2D:
	var image := Image.new()
	var loaded := image.load_webp_from_buffer(body)
	if loaded != OK:
		loaded = image.load_png_from_buffer(body)
	if loaded != OK:
		loaded = image.load_jpg_from_buffer(body)
	if loaded != OK or image.is_empty():
		return null
	image.resize(THUMBNAIL_SIZE.x, THUMBNAIL_SIZE.y, Image.INTERPOLATE_BILINEAR)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(CACHE_DIR.path_join("thumbs")))
	image.save_webp(ProjectSettings.globalize_path(thumbnail_cache_path(id)), true, 0.85)
	var texture := ImageTexture.create_from_image(image)
	_keep_thumbnail(id, texture)
	return texture

func _keep_thumbnail(id: String, texture: Texture2D) -> void:
	_thumbnails[id] = texture
	_thumbnail_order.erase(id)
	_thumbnail_order.append(id)
	while _thumbnail_order.size() > MAX_THUMBNAIL_TEXTURES:
		_thumbnails.erase(_thumbnail_order.pop_front())

# --- Downloads --------------------------------------------------------------

func is_downloading() -> bool:
	return not download.is_empty()

## Downloads catalogue `item` through its counted download link, checks it,
## and adds it to RoomLibrary (or replaces the installed copy, for an update).
## One at a time. Returns false if it can't start.
func start_download(item: Dictionary) -> bool:
	_ensure_requests()
	if is_downloading() or not is_valid_id(str(item.get("id", ""))):
		return false
	var id: String = item.id
	download_errors.erase(id)
	if int(item.get("file_size", 0)) > RoomLibrary.MAX_FILE_BYTES:
		download_errors[id] = "too_large"
		download_changed.emit(id)
		return false
	var url := resolve(str(item.get("download_url", "")))
	if url.is_empty():
		download_errors[id] = "error"
		download_changed.emit(id)
		return false
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(RoomLibrary.DIR))
	_download_room = RoomLibrary.new_room()
	_download_part = RoomLibrary.DIR.path_join(_download_room.id + ".part")
	_download_item = item
	_download_http.download_file = ProjectSettings.globalize_path(_download_part)
	if _download_http.request(url) != OK:
		_download_cleanup()
		download_errors[id] = "offline"
		download_changed.emit(id)
		return false
	download = {"catalogue_id": id, "received": 0, "total": int(item.get("file_size", 0)), "stage": "downloading"}
	set_process(true)
	download_changed.emit(id)
	return true

func cancel_download() -> void:
	if not is_downloading():
		return
	var id: String = download.catalogue_id
	_download_http.cancel_request()
	_download_cleanup()
	download_changed.emit(id)

func _process(_delta: float) -> void:
	if not is_downloading() or download.stage != "downloading":
		set_process(false)
		return
	var received := _download_http.get_downloaded_bytes()
	var total := _download_http.get_body_size()
	if received != download.received or (total > 0 and total != download.total):
		download.received = received
		if total > 0:
			download.total = total
		download_changed.emit(download.catalogue_id)

func _on_download_completed(result: int, code: int, _headers: PackedStringArray, _body: PackedByteArray) -> void:
	if not is_downloading():
		return
	var id: String = download.catalogue_id
	last_download_result = [result, code]
	var reason := ""
	match result:
		HTTPRequest.RESULT_SUCCESS:
			if code != 200:
				reason = "busy" if code == 429 or code >= 500 else ("missing" if code == 404 else "error")
		HTTPRequest.RESULT_BODY_SIZE_LIMIT_EXCEEDED:
			reason = "too_large"
		HTTPRequest.RESULT_DOWNLOAD_FILE_CANT_OPEN, HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR:
			reason = "disk"
		HTTPRequest.RESULT_REDIRECT_LIMIT_REACHED, HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			reason = "error"
		_:
			reason = "offline"
	if reason.is_empty():
		download.stage = "checking"
		download_changed.emit(id)
		var problem := RoomLibrary.check_glb(_download_part)
		if not problem.is_empty():
			reason = "invalid:" + problem
	if reason.is_empty():
		reason = _install(_download_item)
	if not reason.is_empty():
		download_errors[id] = reason
	_download_cleanup()
	download_changed.emit(id)

# Moves the checked download into place and lists it. "" or why it failed.
func _install(item: Dictionary) -> String:
	var installed := RoomLibrary.find_catalogue(item.id)
	var file: String = _download_room.file
	var target := RoomLibrary.DIR.path_join(file)
	if DirAccess.rename_absolute(ProjectSettings.globalize_path(_download_part), ProjectSettings.globalize_path(target)) != OK:
		return "disk"
	var thumbnail := ""
	var cached := thumbnail_cache_path(item.id)
	if FileAccess.file_exists(cached):
		thumbnail = _download_room.id + ".webp"
		DirAccess.copy_absolute(ProjectSettings.globalize_path(cached), ProjectSettings.globalize_path(RoomLibrary.DIR.path_join(thumbnail)))
	var source := source_for(item, origin)
	if installed.is_empty():
		RoomLibrary.add(_download_room.id, file, item.title, source, thumbnail)
	else:
		RoomLibrary.replace_file(installed.id, file, source, thumbnail)
	return ""

## What's kept with a downloaded room: where it came from, for attribution.
static func source_for(item: Dictionary, from_origin: String = ORIGIN) -> Dictionary:
	return {
		"catalogue_id": item.id, "title": item.title, "author": item.author,
		"license": item.license, "uploaded_at": item.uploaded_at, "file_size": item.file_size,
		"category": item.category, "posture": item.posture, "triangles": item.triangles,
		"materials": item.materials, "has_audio": item.has_audio,
		"details_url": from_origin + "/api/v1/environments/" + item.id,
	}

## True if the website has a newer upload of an installed room.
static func has_update(installed: Dictionary, item: Dictionary) -> bool:
	if not RoomLibrary.is_from_catalogue(installed):
		return false
	var had := str(installed.source.get("uploaded_at", ""))
	return not had.is_empty() and not str(item.get("uploaded_at", "")).is_empty() and had != item.uploaded_at

func _download_cleanup() -> void:
	if not _download_part.is_empty() and FileAccess.file_exists(_download_part):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(_download_part))
	_download_part = ""
	_download_item = {}
	_download_room = {}
	download = {}
	set_process(false)

## Removes leftovers of downloads the app was closed during.
static func clean_partial_downloads() -> void:
	var dir := DirAccess.open(RoomLibrary.DIR)
	if dir == null:
		return
	for file in dir.get_files():
		if file.ends_with(".part"):
			dir.remove(file)
