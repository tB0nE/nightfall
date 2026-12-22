class_name MeteorClient
extends RefCounted

## Nightfall Meteor (meteor/) is an optional companion app on the Sunshine PC.
## Before each launch the client asks it, on discovery_port(), which ports to
## use. When it answers, the launch, RTSP, and stream traffic go through
## Meteor's ports instead of Sunshine's; Meteor forwards them to Sunshine.

## Meteor's discovery port sits this far below the host's base (HTTP) port:
## 47900 for the default 47989, 49900 for a second host on 49989. Keep in
## sync with DISCOVERY_BELOW_BASE in meteor/src/config.rs.
const DISCOVERY_BELOW_BASE := 89
## The host's HTTP port is 5 above its HTTPS port.
const HTTPS_BELOW_BASE := 5
const PROTOCOL_VERSION := 1
const PROBE_TIMEOUT_SEC := 0.8
## Read by NightfallComputerManager::establish_stream() in place of the host's
## saved HTTPS port.
const HTTPS_PORT_OPTION := "meteor_https_port"

## Meteor's port map for this host, or {} when Meteor isn't running there.
## sunshine_https_port guards against a Meteor that fronts a different
## Sunshine instance on the same PC.
static func probe(owner: Node, ip: String, sunshine_https_port: int) -> Dictionary:
	if ip.is_empty():
		return {}
	var port := discovery_port(sunshine_https_port)
	if is_link_local(ip):
		# Godot's HTTP client can't reach a zoned link-local address (USB
		# Link); nightfall-stream's can.
		var url := "http://[%s]:%d/meteor" % [zone_address(ip).replace("%", "%25"), port]
		return parse_info(await _native_get(owner, url), sunshine_https_port)
	var request := HTTPRequest.new()
	request.timeout = PROBE_TIMEOUT_SEC
	owner.add_child(request)
	var host := "[%s]" % ip if ":" in ip else ip
	var err := request.request("http://%s:%d/meteor" % [host, port])
	if err != OK:
		request.queue_free()
		return {}
	var result: Array = await request.request_completed
	request.queue_free()
	if result[0] != HTTPRequest.RESULT_SUCCESS or result[1] != 200:
		return {}
	return parse_info(PackedByteArray(result[3]).get_string_from_utf8(), sunshine_https_port)

## Where the Meteor in front of a host with this HTTPS port answers.
static func discovery_port(sunshine_https_port: int) -> int:
	return sunshine_https_port + HTTPS_BELOW_BASE - DISCOVERY_BELOW_BASE

static func is_link_local(ip: String) -> bool:
	return ip.to_lower().begins_with("fe80:")

## A link-local address with the USB Link interface as its zone
## ("fe80::1%usb0"), which sockets need to know where to send. Other
## addresses, and ones that already have a zone, come back unchanged.
static func zone_address(ip: String) -> String:
	if not is_link_local(ip) or "%" in ip or not ClassDB.class_exists("UsbLinkBridge"):
		return ip
	var iface: String = ClassDB.instantiate("UsbLinkBridge").get_interface_name()
	return ip if iface.is_empty() else "%s%%%s" % [ip, iface]

## GET through nightfall-stream's HttpRequester; the body, or "" on failure.
static func _native_get(owner: Node, url: String) -> String:
	var reply: Dictionary = await _native_request(owner, url, "GET", PackedByteArray(), {}, PROBE_TIMEOUT_SEC)
	if reply.code != 200:
		return ""
	return PackedByteArray(reply.body).get_string_from_utf8()

## A request through nightfall-stream's HttpRequester, which (unlike Godot's
## HTTPRequest) reaches a zoned link-local address. {code, body}; code 0 when
## it failed or timed out.
static func _native_request(owner: Node, url: String, method: String, body: PackedByteArray,
		headers: Dictionary, timeout_sec: float) -> Dictionary:
	if not ClassDB.class_exists("HttpRequester"):
		return {"code": 0, "body": PackedByteArray()}
	var state := {"done": false, "code": 0, "body": PackedByteArray()}
	var requester = ClassDB.instantiate("HttpRequester")
	requester.request(url, method, body, headers, {}, func(code: int, reply: PackedByteArray, _headers, _error) -> void:
		state["code"] = code
		state["body"] = reply
		state["done"] = true, int(timeout_sec * 1000))
	var give_up := Time.get_ticks_msec() + int(timeout_sec * 1000) + 500
	while not state["done"] and Time.get_ticks_msec() < give_up:
		await owner.get_tree().process_frame
	if not state["done"]:
		return {"code": 0, "body": PackedByteArray()}
	return {"code": int(state["code"]), "body": state["body"]}

## "http://host:port/path", with an IPv6 host in brackets and a link-local
## one with its USB Link zone (escaped as %25).
static func url_for(host: String, port: int, path: String) -> String:
	var address := zone_address(host).replace("%", "%25") if is_link_local(host) else host
	if ":" in address:
		address = "[%s]" % address
	return "http://%s:%d%s" % [address, port, path]

static func parse_info(body: String, sunshine_https_port: int) -> Dictionary:
	# Something else may answer on the port; JSON.parse_string() would log an error.
	var json := JSON.new()
	if json.parse(body) != OK:
		return {}
	var info = json.data
	if not info is Dictionary or info.get("service", "") != "nightfall-meteor":
		return {}
	if int(info.get("protocol", 0)) != PROTOCOL_VERSION:
		push_warning("Nightfall Meteor speaks protocol %d, expected %d" % [int(info.get("protocol", 0)), PROTOCOL_VERSION])
		return {}
	var ports = info.get("ports", {})
	var sunshine = info.get("sunshine", {})
	if not ports is Dictionary or not sunshine is Dictionary:
		return {}
	if int(sunshine.get("https", 0)) != sunshine_https_port:
		return {}
	if int(ports.get("https", 0)) <= 0 or int(ports.get("rtsp", 0)) <= 0:
		return {}
	return info

## Points Sunshine's RTSP session URL at Meteor's RTSP port. moonlight-common-c
## only takes the port from this URL; it connects to the host it was given.
static func route_rtsp_url(session_url: String, info: Dictionary) -> String:
	if info.is_empty() or session_url.is_empty():
		return session_url
	var port_re := RegEx.create_from_string(":(\\d+)/?$")
	var found := port_re.search(session_url)
	if found == null:
		return session_url
	return session_url.substr(0, found.get_start(1)) + str(int(info["ports"]["rtsp"])) + session_url.substr(found.get_end(1))

## Keep in sync with FORMAT_PCM_S16LE_48K_MONO in meteor/src/mic.rs and
## ENCRYPTION in meteor/src/crypto.rs.
const MIC_FORMAT := "pcm_s16le_48k_mono"
const MIC_FORMAT_OPUS := "opus_48k_mono"
const ENCRYPTION := "x25519-hkdf-sha256-aes256gcm"
## Meteor keys this client has seen, by Sunshine host (see check_key()).
const KEYS_FILE := "user://meteor_keys.cfg"
enum KeyCheck { NEW, SAME, CHANGED }

## Meteor's public key (64 hex digits), which its side channels are
## encrypted for, or "" if it sent none.
static func meteor_key(info: Dictionary) -> String:
	var key := String(info.get("key", "")).to_lower()
	if key.length() != 64:
		return ""
	for c in key:
		if not c in "0123456789abcdef":
			return ""
	return key

## XR control is discovered only after the caller checks the remembered host key.
static func xr_info(info: Dictionary) -> Dictionary:
	var xr = info.get("xr", {})
	if not xr is Dictionary or meteor_key(info).is_empty(): return {}
	var raw_port = xr.get("port", 0)
	if not raw_port is int and not raw_port is float: return {}
	if not is_finite(float(raw_port)) or raw_port < 1 or raw_port > 65535 or raw_port != floor(raw_port): return {}
	var port := int(raw_port)
	if xr.get("backend", "") != "linux-nvidia": return {}
	if xr.get("authorization", "") != "allowlist": return {}
	var protocol = xr.get("protocol", 1)
	if (not protocol is int and not protocol is float) or protocol != 1: return {}
	return {"port": port, "key": meteor_key(info)}

## True when this Meteor copies every stream packet to each network path a
## client pings from (multipath). A plain host sends the stream to whichever
## path pinged last, so the client must only use a second path when this is
## true.
static func multipath_supported(info: Dictionary) -> bool:
	var multipath = info.get("multipath", {})
	return multipath is Dictionary and int(multipath.get("protocol", 0)) >= 1

## Meteor's microphone offer ({port, formats, encryption, key, opus}), or {} when
## it has no microphone device, or none in a format and encryption this
## client sends.
static func mic_info(info: Dictionary) -> Dictionary:
	var mic = info.get("mic", {})
	if not mic is Dictionary or int(mic.get("port", 0)) <= 0:
		return {}
	var formats = mic.get("formats", [])
	if not formats is Array or not (formats.has(MIC_FORMAT) or formats.has(MIC_FORMAT_OPUS)):
		return {}
	if mic.get("encryption", "") != ENCRYPTION or meteor_key(info).is_empty():
		return {}
	var offer: Dictionary = mic.duplicate()
	offer["key"] = meteor_key(info)
	offer["opus"] = formats.has(MIC_FORMAT_OPUS)
	return offer

## Trust on first use: the first key a host's Meteor sends is remembered,
## and a different one later means another program answered as Meteor (or
## Meteor was reinstalled), so the client doesn't use it until the user
## forgets the old key (Settings > Connection).
static func check_key(remembered: String, offered: String) -> KeyCheck:
	if remembered.is_empty():
		return KeyCheck.NEW
	return KeyCheck.SAME if remembered == offered else KeyCheck.CHANGED

## Which host a remembered key belongs to: the id the host gave when paired,
## which PIN pairing remembers it under too. A saved host's "uuid" won't do: it
## is this client's own id, the same for every host.
static func key_id(host: Dictionary, address: String) -> String:
	var server := String(host.get("server_unique_id", ""))
	return server if not server.is_empty() else address

static func remembered_key(host_id: String) -> String:
	var keys := ConfigFile.new()
	keys.load(KEYS_FILE)
	return String(keys.get_value("keys", host_id, ""))

static func remember_key(host_id: String, key: String) -> void:
	var keys := ConfigFile.new()
	keys.load(KEYS_FILE)
	keys.set_value("keys", host_id, key)
	keys.save(KEYS_FILE)

static func forget_keys() -> void:
	DirAccess.remove_absolute(ProjectSettings.globalize_path(KEYS_FILE))

## Meteor's host depth offer ({port, width, height, model, key, ...}), or {}
## when it isn't offering depth in a format and encryption this client reads.
## Virtual display capability reported by Meteor ({driver_installed, max_count}),
## or {} when the bundled host doesn't support virtual displays.
static func virtual_display_info(info: Dictionary) -> Dictionary:
	var vd = info.get("virtual_display", {})
	if not vd is Dictionary or not vd.get("driver_installed", false):
		return {}
	return {"driver_installed": true, "max_count": int(vd.get("max_count", 1))}

## Sends POST /meteor/virtual to request virtual display creation or removal.
## count is 0 through the advertised maximum. Calls back with true on success.
static func post_virtual(owner: Node, host: String, sunshine_https_port: int, count: int, callback: Callable) -> void:
	var port := discovery_port(sunshine_https_port)
	var url := url_for(host, port, "/meteor/virtual")
	var body := JSON.stringify({"count": count})
	if is_link_local(host):
		# Over USB Link: Godot's HTTPRequest can't reach a zoned address.
		var native: Dictionary = await _native_request(owner, url, "POST", body.to_utf8_buffer(),
			{"Content-Type": "application/json"}, 6.0)
		var native_reply := {}
		if native.code in [200, 202]:
			var parsed_native = JSON.parse_string(PackedByteArray(native.body).get_string_from_utf8())
			if parsed_native is Dictionary:
				native_reply = parsed_native
		callback.call(native.code in [200, 202], native_reply)
		return
	var request := HTTPRequest.new()
	request.timeout = 6.0
	owner.add_child(request)
	var err := request.request(url, ["Content-Type: application/json"], HTTPClient.METHOD_POST, body)
	if err != OK:
		request.queue_free()
		callback.call(false, {})
		return
	var result: Array = await request.request_completed
	request.queue_free()
	var ok: bool = result[0] == HTTPRequest.RESULT_SUCCESS and result[1] in [200, 202]
	# Meteor reports whether it applied the change through Vibepollo's config
	# reload or fell back to restarting the host, which decide how long the
	# client must wait before the new manifest is available.
	var reply := {}
	if ok and result.size() > 3:
		var parsed = JSON.parse_string((result[3] as PackedByteArray).get_string_from_utf8())
		if parsed is Dictionary:
			reply = parsed
	callback.call(ok, reply)

static func depth_info(info: Dictionary) -> Dictionary:
	var depth = info.get("depth", {})
	if not depth is Dictionary or depth.is_empty():
		return {}
	var formats = depth.get("formats", [])
	if not formats is Array or not formats.has("L8") or depth.get("compression", "") != "zstd":
		return {}
	if int(depth.get("port", 0)) <= 0 or int(depth.get("width", 0)) <= 0 or int(depth.get("height", 0)) <= 0:
		return {}
	if depth.get("encryption", "") != ENCRYPTION or meteor_key(info).is_empty():
		return {}
	var offer: Dictionary = depth.duplicate()
	offer["key"] = meteor_key(info)
	return offer

## Advisory process liveness. Paired host requests still establish actual readiness.
## Where Meteor says a stream's sound plays: "headset", "pc" or "both". ""
## when the host doesn't say, which plays on both (Moonlight's own default).
const AUDIO_OUTPUTS := ["headset", "pc", "both"]

static func audio_output(info: Dictionary) -> String:
	var audio = info.get("audio", {})
	var output := str(audio.get("output", "")) if audio is Dictionary else ""
	return output if output in AUDIO_OUTPUTS else ""

## Moonlight's localAudioPlayMode for that choice: 0 mutes the PC while it
## streams the sound; 1 keeps the PC playing too. "PC" only also mutes the
## headset's own playback, so it streams with 1.
static func local_audio_play_mode(output: String) -> int:
	return 0 if output == "headset" else 1

static func host_status(owner: Node, host: String, sunshine_https_port: int) -> Dictionary:
	var url := url_for(host, discovery_port(sunshine_https_port), "/meteor/host-status")
	if is_link_local(host):
		# Over USB Link: Godot's HTTPRequest can't reach a zoned address.
		var native: Dictionary = await _native_request(owner, url, "GET", PackedByteArray(), {}, 1.0)
		if native.code != 200: return {}
		var parsed = JSON.parse_string(PackedByteArray(native.body).get_string_from_utf8())
		return parsed if parsed is Dictionary else {}
	var request := HTTPRequest.new()
	request.timeout = 1.0
	owner.add_child(request)
	if request.request(url) != OK:
		request.queue_free()
		return {}
	var result: Array = await request.request_completed
	request.queue_free()
	if result[0] != HTTPRequest.RESULT_SUCCESS or result[1] != 200: return {}
	var json := JSON.new()
	if json.parse(PackedByteArray(result[3]).get_string_from_utf8()) != OK: return {}
	return json.data if json.data is Dictionary else {}
