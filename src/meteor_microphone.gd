class_name MeteorMicrophone
extends RefCounted

## Sends the headset's microphone to Nightfall Meteor, which plays it into a
## "Nightfall Microphone" input device on the PC
## (docs/plans/active/meteor-microphone.md). Capture is native AAudio
## (addons/nightfall-stream/src/audio/meteor_mic.cpp); this decides when it
## runs: the Microphone setting is on, a stream goes through a Meteor that
## offers a microphone, the app has RECORD_AUDIO, and it isn't paused. The
## audio is encrypted for the key Meteor publishes in discovery.

const PERMISSION := "android.permission.RECORD_AUDIO"
const RETRY_SEC := 5.0
const LOG_EVERY_SEC := 10.0

var main
var _paused := false
var _running := false
var _host := ""
var _port := 0
var _retry_at := 0.0
var _last_error := ""
var _log_at := 0.0
var _logged_packets := 0
var _told_unavailable := false
var _peak := 0.0

func _init(owner) -> void:
	main = owner

static func is_supported() -> bool:
	return OS.get_name() == "Android"

## Android lists every permission (and logs a stack trace for each one it
## can't describe) on each OS.get_granted_permissions() call, and process()
## asks every frame. A grant is kept: revoking a permission kills the app.
## A refusal is asked again at most every RECHECK_MSEC, since the user can
## grant it in the headset's Settings while the app runs.
const RECHECK_MSEC := 2000
static var _granted := false
static var _checked_at_msec := -RECHECK_MSEC

static func has_permission() -> bool:
	if not is_supported() or _granted:
		return true
	var now := Time.get_ticks_msec()
	if now - _checked_at_msec < RECHECK_MSEC:
		return false
	_checked_at_msec = now
	_granted = OS.get_granted_permissions().has(PERMISSION)
	return _granted

## Asks for RECORD_AUDIO when it's missing. Calls done(granted) once the
## user has answered (straight away when it's already granted).
func request_permission(done: Callable) -> void:
	if has_permission():
		done.call(true)
		return
	var tree: SceneTree = main.get_tree()
	var on_result := func(permission: String, granted: bool) -> void:
		if permission == PERMISSION:
			_granted = granted
			done.call(granted)
	tree.on_request_permissions_result.connect(on_result, CONNECT_ONE_SHOT)
	if OS.request_permission(PERMISSION):
		# Granted without a dialog: no result signal follows.
		if tree.on_request_permissions_result.is_connected(on_result):
			tree.on_request_permissions_result.disconnect(on_result)
		_granted = true
		done.call(true)

func is_live() -> bool:
	return _running

## Stops capture while the app is paused (headset asleep, app in the
## background); process() starts it again after resume.
func set_paused(paused: bool) -> void:
	_paused = paused
	if paused and _running:
		_stop("app paused")

## True while streaming through a Meteor that offers no microphone input.
func host_lacks_microphone() -> bool:
	if not main.stream_manager or not main.stream_manager.through_meteor():
		return false
	return main.stream_manager.meteor_mic_info().is_empty()

func process() -> void:
	if not is_supported():
		return
	var native = _native()
	var offer: Dictionary = main.stream_manager.meteor_mic_info() if main.stream_manager else {}
	# Turned on earlier, now streaming through a Meteor that can't take it: say so once (#124).
	if main.settings.microphone_enabled and main.is_streaming and host_lacks_microphone():
		if not _told_unavailable:
			_told_unavailable = true
			main._log("[METEOR-MIC] This PC's Meteor has no microphone input")
			main.ui_controller.show_temporary_status("Microphone on, but this PC can't take it (see Meteor's menu)", 3.0)
	elif not main.is_streaming:
		_told_unavailable = false
	var wanted: bool = native != null and main.settings.microphone_enabled and main.is_streaming \
		and not offer.is_empty() and not _paused and has_permission()
	if not wanted:
		if _running:
			_stop("stream ended" if not main.is_streaming else "microphone turned off")
		_last_error = ""
		return
	var host: String = main.stream_manager.meteor_address()
	var port := int(offer["port"])
	if _running and (host != _host or port != _port):
		_stop("Meteor moved")
	var now := Time.get_ticks_msec() / 1000.0
	if not _running:
		if now < _retry_at:
			return
		var err: String = native.start_meteor_mic(host, port, String(offer["key"]), bool(offer.get("opus", false)))
		if err.is_empty():
			_running = true
			_host = host
			_port = port
			_log_at = now
			_logged_packets = 0
			_peak = 0.0
			_last_error = ""
			main._log("[METEOR-MIC] Sending the microphone to %s:%d as %s" % [host, port, "Opus" if offer.get("opus", false) else "PCM"])
			main.ui_controller.show_temporary_status("Microphone on", 2.0)
		else:
			_retry_at = now + RETRY_SEC
			if err != _last_error:
				_last_error = err
				main._log("[METEOR-MIC] Can't start: %s" % err)
				main.ui_controller.show_temporary_status("Microphone unavailable", 2.0)
		return
	var status: Dictionary = native.get_meteor_mic_status()
	if not status.get("running", false):
		main._log("[METEOR-MIC] Capture stopped: %s" % status.get("error", "unknown"))
		_running = false
		_retry_at = now + RETRY_SEC
		return
	_peak = maxf(_peak, float(status.get("level", 0.0)))
	if now - _log_at >= LOG_EVERY_SEC:
		var packets := int(status.get("packets", 0))
		main._log("[METEOR-MIC] %.0f packets/s, peak %.0f dBFS" % [
			(packets - _logged_packets) / (now - _log_at), linear_to_db(maxf(_peak, 0.00001))])
		_log_at = now
		_logged_packets = packets
		_peak = 0.0

func _stop(reason: String) -> void:
	var native = _native()
	if native:
		native.stop_meteor_mic()
	_running = false
	main._log("[METEOR-MIC] Stopped (%s)" % reason)

func _native():
	var backend = main.stream_backend
	if backend and backend._v2 and backend._v2.has_method("start_meteor_mic"):
		return backend._v2
	return null
