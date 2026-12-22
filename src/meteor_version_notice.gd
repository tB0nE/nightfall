extends RefCounted

## Tells the user once when the PC's Meteor is older than this app, so features
## that need the matching Meteor aren't just missing without a reason. Shown
## once per Meteor version; nothing is blocked.

const SEEN_FILE := "user://meteor_version_notice.cfg"
const SHOW_SECONDS := 8.0

## "0.9.2" from "0.9.2", "v0.9.2" or "0.9.2-dev+abc"; [] when unreadable.
static func parse(version: String) -> Array:
	var core := version.strip_edges().trim_prefix("v").split("-")[0].split("+")[0]
	var parts := core.split(".")
	if parts.size() < 3:
		return []
	var out := []
	for i in 3:
		if not parts[i].is_valid_int():
			return []
		out.append(int(parts[i]))
	return out

## True only when both versions are readable and Meteor's is lower.
static func is_older(meteor_version: String, app_version: String) -> bool:
	var m := parse(meteor_version)
	var a := parse(app_version)
	if m.is_empty() or a.is_empty():
		return false
	for i in 3:
		if m[i] != a[i]:
			return m[i] < a[i]
	return false

static func message(meteor_version: String, app_version: String) -> String:
	return "Meteor %s on this PC is older than Nightfall %s.\nUpdate Meteor from nightfallvr.com for the newest features." % [
		parse_text(meteor_version), parse_text(app_version)]

static func parse_text(version: String) -> String:
	var p := parse(version)
	return version if p.is_empty() else "%d.%d.%d" % p

## The message to show for this Meteor, or "" when it's current or the user
## has already been told about this Meteor version for this app version.
## Records it as told.
static func take(meteor_version: String, app_version: String, path: String = SEEN_FILE) -> String:
	if not is_older(meteor_version, app_version):
		return ""
	var key := "%s<%s" % [parse_text(meteor_version), parse_text(app_version)]
	var cfg := ConfigFile.new()
	cfg.load(path)
	if cfg.get_value("told", key, false):
		return ""
	cfg.set_value("told", key, true)
	cfg.save(path)
	return message(meteor_version, app_version)
