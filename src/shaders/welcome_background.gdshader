shader_type canvas_item;

// The welcome picture behind the menu, one eye's view of it.
//
// stereo_map comes from tools/welcome_stereo.py: for each pixel, red holds
// the left eye's and green the right eye's horizontal offset into the
// picture, made for a half shift of reference_half_shift_px picture pixels.
// half_shift_px scales them to the screen's real size
// (CompositionLayerManager.welcome_half_shift_px()), so the far scenery
// stays at a comfortable depth behind the menu whatever the screen's size.
// eye 0 is the plain picture, for a mono layer.

uniform sampler2D picture : source_color, filter_linear, repeat_disable;
uniform sampler2D stereo_map : filter_nearest, repeat_disable;
uniform int eye = 0;
uniform float half_shift_px = 0.0;
// Must match tools/welcome_stereo.py's REFERENCE_HALF_SHIFT_PX.
uniform float reference_half_shift_px = 32.0;

void fragment() {
	vec2 uv = UV;
	if (eye != 0 && half_shift_px > 0.0) {
		vec2 enc = texture(stereo_map, uv).rg;
		float offset = ((eye == 1) ? enc.r : enc.g) * 2.0 - 1.0;
		float width = float(textureSize(picture, 0).x);
		uv.x = clamp(uv.x + offset * half_shift_px / width, 0.0, 1.0);
	}
	COLOR = vec4(texture(picture, uv).rgb, 1.0);
}
