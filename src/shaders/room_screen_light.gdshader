// A 3D room's surfaces lit by the stream screen (EnvironmentManager), plus
// the room's own base light and an optional sun. The screen is six patches,
// 3 across and 2 down, each glowing with the average colour of that part of
// the picture; every patch lights surfaces in front of the screen by distance
// and angle. A baked material passes ambient_light = 1, so its texture is its
// own light and the screen adds to it. Up to four glows (a campfire, a lamp)
// light it too, and a material can scroll its texture or flicker its
// emission. One pass, no texture reads beyond the
// material's own, so it suits the Compatibility renderer on Quest, where every
// real light would cost another pass of the room.
shader_type spatial;
render_mode unshaded, cull_back;

uniform vec4 albedo_color : source_color = vec4(1.0);
uniform sampler2D albedo_texture : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_albedo_texture = false;
uniform vec3 uv1_scale = vec3(1.0);
uniform vec3 uv1_offset = vec3(0.0);
uniform vec4 emission_color : source_color = vec4(0.0, 0.0, 0.0, 1.0);
uniform float emission_energy = 1.0;
uniform sampler2D emission_texture : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool use_emission_texture = false;
// Per material (docs/guides/environment-rooms.md): texture scroll in UV per
// second, emission flicker (0 steady, 1 down to black), and whether the room
// lights it at all ("static" materials with an effect don't).
uniform vec2 uv_scroll = vec2(0.0);
uniform float emission_flicker = 0.0;
uniform bool receives_light = true;

// Shared by every room material; set each frame by EnvironmentManager.
uniform vec3 ambient_light = vec3(0.02);
uniform vec3 screen_center;
uniform vec3 screen_right;   // half the width, along the screen's right
uniform vec3 screen_up;      // half the height
uniform vec3 screen_normal;  // the way the picture faces
uniform vec3 screen_colors[6];  // linear; top row left to right, then bottom
uniform float light_gain = 1.5;
// The room's sun: the direction towards it, and its colour times strength
// (black for none, and for baked materials).
uniform vec3 sun_direction = vec3(0.0, 1.0, 0.0);
uniform vec3 sun_color = vec3(0.0);
// Glows: position and range in metres, then colour times strength and flicker.
uniform vec4 glow_position_range[4];
uniform vec4 glow_color_flicker[4];
uniform int glow_count = 0;

varying vec3 world_position;
varying vec3 world_normal;

// 1 - amount at the dimmest, 1 at the brightest; a few unrelated sines read as
// a flame rather than a pulse.
float flicker(float amount, float seed, float t) {
	float wave = sin(t * 7.3 + seed) * 0.5 + sin(t * 13.1 + seed * 2.1) * 0.3 + sin(t * 23.7 + seed * 3.7) * 0.2;
	return 1.0 - amount * (0.5 + 0.5 * wave);
}

void vertex() {
	world_position = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = (MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz;
	UV = UV * uv1_scale.xy + uv1_offset.xy + fract(uv_scroll * TIME);
}

// The room's light at a point: base light, sun, glows and the screen.
vec3 room_light(vec3 n, vec3 at, float t) {
	float cell_area = 4.0 * length(screen_right) * length(screen_up) / 6.0;
	vec3 light = ambient_light + sun_color * max(dot(n, sun_direction), 0.0);
	for (int g = 0; g < glow_count; g++) {
		vec3 to_glow = glow_position_range[g].xyz - at;
		float d = length(to_glow);
		float reach = clamp(1.0 - d / max(glow_position_range[g].w, 0.01), 0.0, 1.0);
		float facing = max(dot(n, to_glow / max(d, 0.001)), 0.0);
		light += glow_color_flicker[g].rgb * (reach * reach * facing * flicker(glow_color_flicker[g].w, float(g) * 1.7, t));
	}
	for (int i = 0; i < 6; i++) {
		float column = float(i % 3) - 1.0;
		float row = i < 3 ? 0.5 : -0.5;
		vec3 cell = screen_center + screen_right * (column * 2.0 / 3.0) + screen_up * row;
		vec3 to_cell = cell - at;
		float d2 = max(dot(to_cell, to_cell), 0.01);
		vec3 l = to_cell * inversesqrt(d2);
		float lit = max(dot(n, l), 0.0) * max(dot(screen_normal, -l), 0.0);
		// Softened by the patch's own size, so it doesn't blow up at the screen
		// and a small room isn't dimmer than a big one.
		light += screen_colors[i] * (lit * cell_area * light_gain / (d2 + 0.25 * cell_area));
	}
	return light;
}

void fragment() {
	vec3 base = albedo_color.rgb;
	if (use_albedo_texture) {
		base *= texture(albedo_texture, UV).rgb;
	}
	vec3 n = normalize(world_normal);
	if (!FRONT_FACING) {
		n = -n;
	}
	vec3 emission = emission_color.rgb * emission_energy;
	if (use_emission_texture) {
		emission *= texture(emission_texture, UV).rgb;
	}
	if (emission_flicker > 0.0) {
		// Seeded by the object's position, so two torches don't flicker in step.
		vec3 origin = MODEL_MATRIX[3].xyz;
		emission *= flicker(emission_flicker, dot(origin, vec3(3.1, 1.7, 2.3)), TIME);
	}
	if (!receives_light) {
		ALBEDO = base + emission;
	} else {
		ALBEDO = base * room_light(n, world_position, TIME) + emission;
	}
}
