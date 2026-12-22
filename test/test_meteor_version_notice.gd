extends SceneTree

const Notice := preload("res://src/meteor_version_notice.gd")

func _init():
	assert(Notice.parse("0.9.2") == [0, 9, 2])
	assert(Notice.parse("v0.9.3-dev+abc123-dirty") == [0, 9, 3])
	assert(Notice.parse("0.9.0-preview.1") == [0, 9, 0])
	assert(Notice.parse("") == [] and Notice.parse("?") == [] and Notice.parse("0.9") == [])
	assert(Notice.is_older("0.9.2", "0.9.3"))
	assert(Notice.is_older("0.8.9", "0.9.0"))
	assert(not Notice.is_older("0.9.3", "0.9.3"), "same version: no notice")
	assert(not Notice.is_older("0.9.3", "0.9.3-dev+abc"), "dev build of the same version: no notice")
	assert(not Notice.is_older("0.9.4", "0.9.3"), "newer Meteor: no notice")
	assert(not Notice.is_older("0.9.2", ""), "desktop builds don't know their version")
	assert(not Notice.is_older("", "0.9.3"))
	assert(Notice.message("0.9.2", "0.9.3-dev+x").begins_with("Meteor 0.9.2 on this PC is older than Nightfall 0.9.3."))
	var path := "user://test_meteor_version_notice.cfg"
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	assert(not Notice.take("0.9.2", "0.9.3", path).is_empty(), "first time: told")
	assert(Notice.take("0.9.2", "0.9.3", path).is_empty(), "second time: not again")
	assert(not Notice.take("0.9.1", "0.9.3", path).is_empty(), "another old Meteor: told")
	assert(not Notice.take("0.9.2", "0.9.4", path).is_empty(), "a newer app: told again")
	assert(Notice.take("0.9.3", "0.9.3", path).is_empty())
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	print("All Meteor version notice tests passed")
	quit()
