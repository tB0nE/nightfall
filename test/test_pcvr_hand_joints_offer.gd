extends SceneTree

## The headset offers hand joints only to a Meteor that says it takes them:
## older Meteors refuse unknown fields in configure_video.

class Owner extends Node:
	func _log(_text: String) -> void: pass

func _initialize() -> void:
	var owner_node := Owner.new()
	var control = preload("res://src/meteor_xr_control.gd").new(owner_node)
	assert(not control.host_hand_joints)
	var older: Dictionary = control.configure_video_request(80, "h265", false)
	assert(not older.has("hand_joints"))
	assert(older == {"type": "configure_video", "bitrate_mbps": 80, "codec": "h265", "foveated_encoding": false})
	control.host_hand_joints = true
	var newer: Dictionary = control.configure_video_request(80, "h265", true)
	assert(newer.get("hand_joints") == true and newer.get("foveated_encoding") == true)
	owner_node.free()
	print("PASS: hand joints offered only to a Meteor that takes them")
	quit()
