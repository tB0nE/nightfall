extends SceneTree

## The in-screen stats shrink their font until every line fits the panel.

func _init():
	var Comp = load("res://src/composition_layer_manager.gd")
	var mono := SystemFont.new()
	mono.font_names = PackedStringArray(["monospace"])
	var area := Vector2(748, 496)
	# Without AI 3D: 13 short lines keep the full size.
	var short := PackedStringArray()
	for i in 13: short.append("Average decoding time: 3.%d ms" % i)
	assert(Comp.stats_font_size(mono, "\n".join(short), area) == Comp.STATS_FONT_SIZE)
	# With Meteor depth: 18 lines, the longest about 66 characters.
	var long := short.duplicate()
	long.append_array(["Depth: Nightfall Meteor (vda_s_392x392_tiles)",
		"Host depth: 48 maps/s received, 47 shown, 13.1 Mbit/s",
		"Meteor frame-to-map time: 13.8 ms",
		"Depth match: 100% exact, 100% 1 frame old, 100% older, 100% none",
		"Depth Sync: off"])
	var size: int = Comp.stats_font_size(mono, "\n".join(long), area)
	assert(size < Comp.STATS_FONT_SIZE and size >= Comp.STATS_MIN_FONT_SIZE)
	assert(long.size() * (mono.get_height(size) + Comp.STATS_LINE_SPACING) <= area.y)
	for line in long:
		assert(mono.get_string_size(line, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x <= area.x)
	print("Stats font size tests passed")
	quit()
