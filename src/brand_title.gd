class_name BrandTitle
extends RefCounted

## "Nightfall" with the logo's "N" (the moon-cut N from the store wordmark,
## src/assets/brand_n.png) in place of the font's N, for the welcome screen
## and the menu's title. Other text shows as plain text.

const N_TEXTURE := preload("res://src/assets/brand_n.png")
## 48 px tall, shrunk with a sharp filter: small titles keep the crescent's
## thin end, which the big image's mipmaps blur away.
const N_TEXTURE_SMALL := preload("res://src/assets/brand_n_small.png")
## The default font's capital height as a share of its size (Open Sans: 1462/2048).
const CAP_HEIGHT := 0.714
const WORD := "Nightfall"

static var _mipmapped := {}

## The N with mipmaps made here: .import files aren't in git, so an import
## setting wouldn't reach a fresh checkout or a release build.
static func _texture(small: bool) -> Texture2D:
	if not _mipmapped.has(small):
		var source: Texture2D = N_TEXTURE_SMALL if small else N_TEXTURE
		var image := source.get_image()
		if image == null:
			return source
		if image.is_compressed():
			image.decompress()
		image.generate_mipmaps()
		_mipmapped[small] = ImageTexture.create_from_image(image)
	return _mipmapped[small]

## A centred title label.
static func make(text: String, font_size: int, color := Color.WHITE) -> RichTextLabel:
	var label := RichTextLabel.new()
	label.fit_content = true
	label.autowrap_mode = TextServer.AUTOWRAP_OFF
	label.scroll_active = false
	label.selection_enabled = false
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	# The N is drawn about 5x smaller than its image.
	label.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	label.add_theme_font_size_override("normal_font_size", font_size)
	label.add_theme_color_override("default_color", color)
	label.set_meta("brand_font_size", font_size)
	label.set_meta("brand_color", color)
	set_text(label, text)
	return label

## Changes the text of a label made by make().
static func set_text(label: RichTextLabel, text: String) -> void:
	label.clear()
	label.push_paragraph(HORIZONTAL_ALIGNMENT_CENTER)
	if text.begins_with(WORD):
		var height := roundi(int(label.get_meta("brand_font_size", 30)) * CAP_HEIGHT)
		label.add_image(_texture(height <= 48), 0, height, label.get_meta("brand_color", Color.WHITE),
			INLINE_ALIGNMENT_BOTTOM_TO | INLINE_ALIGNMENT_TO_BASELINE)
		label.add_text(text.substr(1))
	else:
		label.add_text(text)
	label.pop()
	label.set_meta("brand_text", text)
