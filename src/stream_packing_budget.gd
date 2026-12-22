class_name StreamPackingBudget
extends RefCounted

const QUEST2_MAX_PIXELS := 2 * 1920 * 1080

# Match the existing Quest decode guards; H.264+ is the same spatial codec.
static func options(codec: int, quest2: bool, target := Vector2i.ZERO, percent := 100) -> Dictionary:
	var axis := 4032 if codec == 0 or codec == 5 else 8192
	var pixels := axis * axis if axis == 4032 else 21233664
	# Quest 2: two 1080p screens. Each screen stays at most 1080p (main.gd's
	# QUEST2_MAX_RESOLUTION, the panel's limit), but the whole frame only has
	# to fit the decoder: 3840x1080 is under H.264 level 5.2's rate even at
	# 120 fps. One 1080p frame in total greyed out Add Screen above 720p (#72).
	# At most 4096 a side, its H.264 decoder's limit (HEVC's isn't measured on a
	# Quest 2), which a row of 720p screens could otherwise pass.
	if quest2:
		pixels = mini(pixels, QUEST2_MAX_PIXELS)
		axis = mini(axis, 4096)
	return {"nf_budget": 1, "nf_max_axis": axis, "nf_max_pixels": pixels,
		"nf_physical_w": target.x, "nf_physical_h": target.y, "nf_physical_scale": percent}

static func query(options: Dictionary) -> String:
	var parts := PackedStringArray()
	parts.append("outputs=" + str(options.get("capture_outputs", "")).uri_encode())
	parts.append("virtual_displays=" + str(options.get("virtual_displays", 0)))
	for key in ["virtual_only", "virtual_modes", "nf_budget", "nf_max_axis", "nf_max_pixels", "nf_physical_w", "nf_physical_h", "nf_physical_scale", "nf_physical_modes"]:
		if options.has(key): parts.append(key + "=" + str(options[key]).uri_encode())
	return "&".join(parts)

static func full_size_fits(plan: Dictionary, budget: Dictionary) -> bool:
	if int(plan.get("packing_budget_version", 0)) != 1 or not plan.get("packing_fits", false): return false
	var size := StreamRestartPolicy.planned_size(plan)
	return size.x > 0 and size.y > 0 and size.x <= int(budget.nf_max_axis) and size.y <= int(budget.nf_max_axis) and size.x * size.y <= int(budget.nf_max_pixels)
