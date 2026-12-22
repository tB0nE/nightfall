class_name StartScreen
extends RefCounted
## Connection Settings' "Start on" choice (HostSettings.start_screen): what the
## next connection asks the PC for. Applied once, on Connect, then cleared:
## without a pick a connection starts as the last stream did.

const AS_LAST_TIME := ""
const VIRTUAL := "virtual"
const PHYSICAL_PREFIX := "physical:"

static func physical(label: String) -> String:
	return PHYSICAL_PREFIX + label

## What to launch with: {virtual, outputs, fell_back}. `virtual` asks for one
## virtual monitor alone; otherwise `outputs` names the physical monitor ("" =
## the host's choice). A virtual choice falls back to the PC's main monitor
## when the PC can't make one. Empty for "as last time".
static func plan(choice: String, can_make_virtual: bool, known_monitors: Array) -> Dictionary:
	if choice == AS_LAST_TIME:
		return {}
	if choice == VIRTUAL:
		if can_make_virtual:
			return {"virtual": true, "outputs": "", "fell_back": false}
		return {"virtual": false, "outputs": main_label(known_monitors), "fell_back": true}
	if choice.begins_with(PHYSICAL_PREFIX):
		var label := choice.trim_prefix(PHYSICAL_PREFIX)
		# A monitor the PC no longer has: its main one instead.
		if not label.is_empty() and not has_label(known_monitors, label):
			label = main_label(known_monitors)
		return {"virtual": false, "outputs": label, "fell_back": false}
	return {}

static func has_label(monitors: Array, label: String) -> bool:
	for monitor in monitors:
		if str(monitor.get("label", "")) == label: return true
	return false

## Whether `previous` named this monitor as the one main monitor.
static func _was_main(previous: Array, label: String) -> bool:
	var mains := previous.filter(func(m): return m is Dictionary and bool(m.get("primary", false)))
	return mains.size() == 1 and str(mains[0].get("label", "")) == label

static func main_label(monitors: Array) -> String:
	for monitor in monitors:
		if monitor.get("primary", false): return str(monitor.get("label", ""))
	return str(monitors[0].get("label", "")) if not monitors.is_empty() else ""

## The PC's physical monitors in a host manifest, left to right, for the next
## visit to Connection Settings. The PC's main monitor is the one at the
## desktop's origin (the stream's primary can be another). Empty when the
## manifest lists none.
##
## A Windows host gives monitors it isn't capturing no position, so several
## can sit at the origin. Then each keeps what `previous` (the last known
## monitors) said, matched by label, and none is called main without it.
static func monitors_from_layout(layout: ScreenLayout, previous: Array = []) -> Array:
	var found: Array[ScreenLayout.MonitorSpec] = []
	for monitor in layout.monitors:
		if monitor.hint.get("virtual", false) or monitor.label.is_empty() or not monitor.capturable: continue
		found.append(monitor)
	found.sort_custom(func(a, b): return a.desktop_rect.position.x < b.desktop_rect.position.x \
		or (a.desktop_rect.position.x == b.desktop_rect.position.x and (a.desktop_rect.position.y < b.desktop_rect.position.y \
		or (a.desktop_rect.position.y == b.desktop_rect.position.y and a.label < b.label))))
	var at_origin := 0
	for monitor in found:
		if monitor.desktop_rect.position == Vector2i.ZERO: at_origin += 1
	var monitors := []
	for monitor in found:
		var size: Vector2i = monitor.desktop_rect.size if monitor.desktop_rect.size != Vector2i.ZERO else monitor.frame_rect.size
		var main_monitor := monitor == found[0]
		if at_origin == 1: main_monitor = monitor.desktop_rect.position == Vector2i.ZERO
		elif at_origin > 1: main_monitor = _was_main(previous, monitor.label)
		monitors.append({"label": monitor.label, "width": size.x, "height": size.y, "primary": main_monitor})
	return monitors

## The stream's primary screen, as HostSettings.last_primary keeps it.
static func describe_primary(layout: ScreenLayout) -> Dictionary:
	var primary := layout.get_primary()
	if primary == null: return {}
	var size := primary.frame_rect.size
	return {"virtual": primary.hint.get("virtual", false), "label": primary.label, "width": size.x, "height": size.y}
