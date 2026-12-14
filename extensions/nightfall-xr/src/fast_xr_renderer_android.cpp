#ifdef __ANDROID__

#include "fast_xr_renderer.h"
#include "depth_refinement_shaders.h"
#include "chroma_key_shader.h"
#include <string>

#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <utility>

#include <android/log.h>
#include <GLES2/gl2ext.h>
#include <GLES3/gl31.h>

#include <godot_cpp/variant/string.hpp>
#include <godot_cpp/variant/utility_functions.hpp>
#include <godot_cpp/classes/xr_server.hpp>

#define XR_LOG(...) __android_log_print(ANDROID_LOG_INFO, "nightfall-xr", __VA_ARGS__)
#define XR_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "nightfall-xr", __VA_ARGS__)

#ifndef GL_FRAMEBUFFER_SRGB_EXT
#define GL_FRAMEBUFFER_SRGB_EXT 0x8DB9
#endif

using namespace godot;

namespace {
inline double ms_between(std::chrono::steady_clock::time_point a, std::chrono::steady_clock::time_point b) {
	return std::chrono::duration<double, std::milli>(b - a).count();
}
} // namespace

// Ported near-verbatim from moonlight-android-xr's xr_renderer.c (FRAGMENT_SRC /
// UPSAMPLE_FRAGMENT_SRC / OFFSET_FRAGMENT_SRC) so the visual result and
// tuning stay identical to the reference implementation. See that file for
// the reasoning behind each pass; not repeated here.
static const char *VERTEX_SRC =
		"#version 300 es\n"
		"in vec4 a_position;\n"
		"in vec4 a_texcoord;\n"
		"out vec2 v_plain;\n"
		"void main() {\n"
		"    gl_Position = a_position;\n"
		"    v_plain = a_texcoord.xy;\n"
		"}\n";

static const char *FRAGMENT_SRC =
		"#version 300 es\n"
		"#ifndef NIGHTFALL_TEXTURE_2D\n"
		"#extension GL_OES_EGL_image_external_essl3 : require\n"
		"#define NIGHTFALL_SAMPLER samplerExternalOES\n"
		"#else\n"
		"#define NIGHTFALL_SAMPLER sampler2D\n"
		"#endif\n"
		"precision highp float;\n"
		"// NIGHTFALL_CHROMA_KEY_INCLUDE\n"
		"in vec2 v_plain;\n"
		"uniform NIGHTFALL_SAMPLER u_texture;\n"
		"uniform sampler2D u_depth;\n"
		"uniform sampler2D u_offsets;\n"
		"uniform mat4 u_texmatrix;\n"
		"uniform float u_disparity;\n"
		"uniform float u_occlusion;\n"
		"uniform float u_eyeIndex;\n"
		"uniform float u_convergence;\n"
		"uniform float u_dispTexels;\n"
		"uniform float u_lowResWidth;\n"
		"uniform float u_frameWidth;\n"
		"uniform float u_debugSolid;\n"
		"uniform vec4 u_screenCrop;\n"
		"uniform vec4 u_screenKey;\n"
		"uniform int u_stereoMode;\n"
		"uniform int u_depthProcessStage;\n"
		"#ifdef NIGHTFALL_PICTURE\n"
		"uniform float u_brightness;\n"
		"uniform float u_contrast;\n"
		"uniform float u_gamma;\n"
		"vec3 applyPicture(vec3 c) {\n"
		"    c = (c - 0.5) * u_contrast + 0.5 + u_brightness;\n"
		"    return pow(max(c, vec3(0.0)), vec3(1.0 / u_gamma));\n"
		"}\n"
		"#endif\n"
		// CRT look (a separate program, like Picture): u_crt is (scanline
		// count, picture aspect w/h, darkest point between lines, phosphor
		// mask strength). Lines and stripes fade out where they would alias
		// at the headset's resolution.
		"#ifdef NIGHTFALL_CRT\n"
		"uniform vec4 u_crt;\n"
		"vec3 crtShade(vec3 color, vec2 uv) {\n"
		"    float y = uv.y * u_crt.x;\n"
		"    float s = sin(3.14159265 * fract(y));\n"
		"    float luma = dot(color, vec3(0.299, 0.587, 0.114));\n"
		"    float beam = mix(mix(u_crt.z, 1.0, s * s), 1.0, luma * 0.4);\n"
		"    float scan = mix(1.0, beam, clamp(2.0 - 3.0 * fwidth(y), 0.0, 1.0));\n"
		"    float x = uv.x * u_crt.x * u_crt.y * 3.0;\n"
		"    vec3 mask = vec3(0.82);\n"
		"    mask[int(mod(floor(x), 3.0))] = 1.12;\n"
		"    mask = mix(vec3(1.0), mask, u_crt.w * clamp(2.0 - 3.0 * fwidth(x), 0.0, 1.0));\n"
		"    vec2 v = uv * (1.0 - uv);\n"
		"    float vignette = pow(clamp(v.x * v.y * 16.0, 0.0, 1.0), 0.15);\n"
		// Make up the light the lines and mask take away: 1.18 at the normal
		// settings, less for the fine ones, which darken less.
		"    float lift = 1.18 * (0.725 / (0.5 + 0.5 * u_crt.z)) * (0.936 / (1.0 - 0.08 * u_crt.w));\n"
		"    return color * scan * mask * vignette * lift;\n"
		"}\n"
		"#endif\n"
		"out vec4 fragColor;\n"
		"void main() {\n"
		"    vec2 displayUV = u_screenCrop.xy + v_plain * u_screenCrop.zw;\n"
		"    if (u_debugSolid > 0.5) { fragColor = vec4(1.0, 0.0, 1.0, 1.0); return; }\n"
		// DMap-Final shows the exact temporally-smoothed, normalized and
		// production-upsampled depth texture consumed by the following warp.
		// Keep it grayscale so it matches the offline temporal-depth evaluator
		// and exposes subtle frame-to-frame changes without heatmap banding.
		"    if (u_stereoMode == 7) {\n"
		"        float finalDepth = texture(u_depth, displayUV).r;\n"
		"        fragColor = vec4(vec3(finalDepth), 1.0);\n"
		"        return;\n"
		"    }\n"
		// DMap-Warp displays the exact offset field sampled by the final warp.
		// Mid-grey means no displacement; lighter/darker pixels move in
		// opposite horizontal directions. Contrast is amplified 4x so the
		// nearest-versus-linear sampling boundary is visible in-headset.
		"    if (u_stereoMode == 12) {\n"
		"        vec2 enc = texture(u_offsets, displayUV).rg;\n"
		"        float off = (u_eyeIndex < 0.5 ? enc.r : enc.g) - 0.5;\n"
		"        if (u_eyeIndex >= 0.5) off = -off;\n"
		"        float vis = clamp(0.5 + off * 4.0, 0.0, 1.0);\n"
		"        fragColor = vec4(vec3(vis), 1.0);\n"
		"        return;\n"
		"    }\n"
		"    float d = texture(u_depth, displayUV).r;\n"
		"    vec2 tc = displayUV;\n"
		"    if (u_depthProcessStage >= 4 && u_occlusion > 0.5) {\n"
		"        int reach = int(ceil(abs(u_dispTexels)\n"
		"                        * max(u_convergence, 1.0 - u_convergence))) + 2;\n"
		"        vec2 enc = texture(u_offsets, displayUV).rg;\n"
		"        float off = (u_eyeIndex < 0.5 ? enc.r : enc.g) - 0.5;\n"
		"        tc.x = displayUV.x + off * 2.0 * float(reach) / u_lowResWidth;\n"
		"        float h = 1.0 / u_frameWidth;\n"
		"        for (int i = 0; i < 2 && u_depthProcessStage >= 5; i++) {\n"
		"            float d0 = texture(u_depth, vec2(tc.x, displayUV.y)).a;\n"
		"            float dm = texture(u_depth, vec2(tc.x - h, displayUV.y)).a;\n"
		"            float dp = texture(u_depth, vec2(tc.x + h, displayUV.y)).a;\n"
		"            float e = (tc.x - displayUV.x) + u_disparity * (d0 - u_convergence);\n"
		"            float slope = 1.0 + u_disparity * (dp - dm) / (2.0 * h);\n"
		"            if (abs(slope) < 0.25) {\n"
		"                slope = 0.25;\n"
		"            }\n"
		"            tc.x -= clamp(e / slope, -4.0 * h, 4.0 * h);\n"
		"        }\n"
		"    }\n"
		"    else if (u_depthProcessStage > 0) {\n"
		"        tc.x -= u_disparity * (d - u_convergence);\n"
		"    }\n"
		// Defensive clamp (2026-09-04): the occlusion search above falls back
		// to -disparity * (depth - convergence) when it finds no root in its
		// 2-tap Newton refinement, which happens far more often when depth is
		// momentarily stale/garbage (e.g. a frame or two right after an AI-3D
		// speed/model switch, before the pipeline catches up). Because
		// disparity's sign is fixed per eye (+separation for eye 0/left,
		// -separation for eye 1/right), a bad depth value walks tc.x outside
		// [0,1] in a specific direction for one eye only - and Android's
		// external-OES sampler (u_texture below) is documented/observed to
		// return black for out-of-range UVs rather than clamping like a
		// normal 2D texture would. Reported symptom: only the left eye's
		// screen content goes solid black, right eye and the separately
		// composited cursor unaffected, while AI-3D is on; recovers instantly
		// once AI-3D is turned off. Clamping here is correct regardless of
		// the exact upstream cause of a bad tc.x/tc.y.
		"    tc = clamp(tc, 0.0, 1.0);\n"
		"    if (u_stereoMode == 1) {\n"
		"        tc.x = (u_eyeIndex < 0.5) ? tc.x * 0.5 : tc.x * 0.5 + 0.5;\n"
		"    } else if (u_stereoMode == 2) {\n"
		"        tc = (u_eyeIndex < 0.5) ? vec2(tc.x * 0.5, tc.y * 0.5 + 0.25)\n"
		"                                      : vec2(tc.x * 0.5 + 0.5, tc.y * 0.5 + 0.25);\n"
		"    }\n"
		"#ifdef NIGHTFALL_PICTURE\n"
		"    vec3 color = texture(u_texture, (u_texmatrix * vec4(tc, 0.0, 1.0)).xy).rgb;\n"
		"    fragColor = vec4(applyPicture(color), 1.0);\n"
		"#else\n"
		"    fragColor = texture(u_texture, (u_texmatrix * vec4(tc, 0.0, 1.0)).xy);\n"
		"#endif\n"
		"#ifdef NIGHTFALL_CRT\n"
		"    fragColor.rgb = crtShade(fragColor.rgb, v_plain);\n"
		"#endif\n"
		"    if (u_screenKey.a > 0.0) {\n"
		"        vec3 key = u_screenKey.rgb;\n"
		"#ifdef NIGHTFALL_PICTURE\n"
		"        key = applyPicture(key);\n"
		"#endif\n"
		"        fragColor = nightfall_chroma_key(fragColor, key, u_screenKey.a);\n"
		"    }\n"
		"}\n";

// Deliberately separate from FRAGMENT_SRC. A runtime HDR branch in the SDR
// program previously increased the hot shader's compiled instruction/register
// footprint even on SDR streams. Only this program contains transfer decoding,
// gamut conversion, tonemapping, and LUT sampling.
static const char *HDR_FRAGMENT_SRC =
		"#version 300 es\n"
		"#ifndef NIGHTFALL_TEXTURE_2D\n"
		"#extension GL_OES_EGL_image_external_essl3 : require\n"
		"#define NIGHTFALL_SAMPLER samplerExternalOES\n"
		"#else\n"
		"#define NIGHTFALL_SAMPLER sampler2D\n"
		"#endif\n"
		"precision highp float;\n"
		"// NIGHTFALL_CHROMA_KEY_INCLUDE\n"
		"precision highp int;\n"
		"in vec2 v_plain;\n"
		"uniform NIGHTFALL_SAMPLER u_texture;\n"
		"uniform sampler2D u_depth;\n"
		"uniform sampler2D u_offsets;\n"
		"uniform sampler2D u_hdrLut;\n"
		"uniform mat4 u_texmatrix;\n"
		"uniform float u_disparity;\n"
		"uniform float u_occlusion;\n"
		"uniform float u_eyeIndex;\n"
		"uniform float u_convergence;\n"
		"uniform float u_dispTexels;\n"
		"uniform float u_lowResWidth;\n"
		"uniform float u_frameWidth;\n"
		"uniform float u_debugSolid;\n"
		"uniform vec4 u_screenCrop;\n"
		"uniform vec4 u_screenKey;\n"
		"uniform int u_stereoMode;\n"
		"uniform int u_depthProcessStage;\n"
		"uniform int u_colorTransfer;\n"
		"uniform float u_brightness;\n"
		"uniform float u_contrast;\n"
		"uniform float u_gamma;\n"
		"out vec4 fragColor;\n"
		// Explicit interpolation makes GL_R32F filtering requirements irrelevant.
		"float hdrLutSample(float value, int row) {\n"
		"    float pos = clamp(value, 0.0, 1.0) * 255.0;\n"
		"    int x0 = int(floor(pos));\n"
		"    int x1 = min(x0 + 1, 255);\n"
		"    float f = fract(pos);\n"
		"    float a = texelFetch(u_hdrLut, ivec2(x0, row), 0).r;\n"
		"    float b = texelFetch(u_hdrLut, ivec2(x1, row), 0).r;\n"
		"    return mix(a, b, f);\n"
		"}\n"
		"vec3 bt2020ToBt709(vec3 c) {\n"
		"    return vec3(\n"
		"        1.6604910 * c.r - 0.5876411 * c.g - 0.0728499 * c.b,\n"
		"       -0.1245505 * c.r + 1.1328999 * c.g - 0.0083494 * c.b,\n"
		"       -0.0181508 * c.r - 0.1005789 * c.g + 1.1187297 * c.b);\n"
		"}\n"
		"vec3 tonemapHdrLinear(vec3 c) {\n"
		"    float l = dot(c, vec3(0.2126, 0.7152, 0.0722));\n"
		"    if (l <= 0.0001) return c;\n"
		"    float lOut = l / (1.0 + l);\n"
		"    return c * (lOut / l);\n"
		"}\n"
		"vec3 hdrToSdr(vec3 rgb) {\n"
		"    int decodeRow = (u_colorTransfer == 1) ? 0 : 1;\n"
		"    vec3 linear = vec3(\n"
		"        hdrLutSample(rgb.r, decodeRow),\n"
		"        hdrLutSample(rgb.g, decodeRow),\n"
		"        hdrLutSample(rgb.b, decodeRow));\n"
		"    linear = tonemapHdrLinear(bt2020ToBt709(linear));\n"
		"    return vec3(\n"
		"        hdrLutSample(linear.r, 2),\n"
		"        hdrLutSample(linear.g, 2),\n"
		"        hdrLutSample(linear.b, 2));\n"
		"}\n"
		"vec3 applyPicture(vec3 c) {\n"
		"    c = (c - 0.5) * u_contrast + 0.5 + u_brightness;\n"
		"    return pow(max(c, vec3(0.0)), vec3(1.0 / u_gamma));\n"
		"}\n"
		"void main() {\n"
		"    vec2 displayUV = u_screenCrop.xy + v_plain * u_screenCrop.zw;\n"
		"    if (u_debugSolid > 0.5) { fragColor = vec4(1.0, 0.0, 1.0, 1.0); return; }\n"
		"    if (u_stereoMode == 7) {\n"
		"        float finalDepth = texture(u_depth, displayUV).r;\n"
		"        fragColor = vec4(vec3(finalDepth), 1.0);\n"
		"        return;\n"
		"    }\n"
		"    if (u_stereoMode == 12) {\n"
		"        vec2 enc = texture(u_offsets, displayUV).rg;\n"
		"        float off = (u_eyeIndex < 0.5 ? enc.r : enc.g) - 0.5;\n"
		"        if (u_eyeIndex >= 0.5) off = -off;\n"
		"        float vis = clamp(0.5 + off * 4.0, 0.0, 1.0);\n"
		"        fragColor = vec4(vec3(vis), 1.0);\n"
		"        return;\n"
		"    }\n"
		"    float d = texture(u_depth, displayUV).r;\n"
		"    vec2 tc = displayUV;\n"
		"    if (u_depthProcessStage >= 4 && u_occlusion > 0.5) {\n"
		"        int reach = int(ceil(abs(u_dispTexels)\n"
		"                        * max(u_convergence, 1.0 - u_convergence))) + 2;\n"
		"        vec2 enc = texture(u_offsets, displayUV).rg;\n"
		"        float off = (u_eyeIndex < 0.5 ? enc.r : enc.g) - 0.5;\n"
		"        tc.x = displayUV.x + off * 2.0 * float(reach) / u_lowResWidth;\n"
		"        float h = 1.0 / u_frameWidth;\n"
		"        for (int i = 0; i < 2 && u_depthProcessStage >= 5; i++) {\n"
		"            float d0 = texture(u_depth, vec2(tc.x, displayUV.y)).a;\n"
		"            float dm = texture(u_depth, vec2(tc.x - h, displayUV.y)).a;\n"
		"            float dp = texture(u_depth, vec2(tc.x + h, displayUV.y)).a;\n"
		"            float e = (tc.x - displayUV.x) + u_disparity * (d0 - u_convergence);\n"
		"            float slope = 1.0 + u_disparity * (dp - dm) / (2.0 * h);\n"
		"            if (abs(slope) < 0.25) slope = 0.25;\n"
		"            tc.x -= clamp(e / slope, -4.0 * h, 4.0 * h);\n"
		"        }\n"
		"    } else if (u_depthProcessStage > 0) {\n"
		"        tc.x -= u_disparity * (d - u_convergence);\n"
		"    }\n"
		"    tc = clamp(tc, 0.0, 1.0);\n"
		"    if (u_stereoMode == 1) {\n"
		"        tc.x = (u_eyeIndex < 0.5) ? tc.x * 0.5 : tc.x * 0.5 + 0.5;\n"
		"    } else if (u_stereoMode == 2) {\n"
		"        tc = (u_eyeIndex < 0.5) ? vec2(tc.x * 0.5, tc.y * 0.5 + 0.25)\n"
		"                                      : vec2(tc.x * 0.5 + 0.5, tc.y * 0.5 + 0.25);\n"
		"    }\n"
		"    vec3 encoded = texture(u_texture, (u_texmatrix * vec4(tc, 0.0, 1.0)).xy).rgb;\n"
		"    fragColor = vec4(applyPicture(hdrToSdr(encoded)), 1.0);\n"
		"    if (u_screenKey.a > 0.0) fragColor = nightfall_chroma_key(fragColor, applyPicture(u_screenKey.rgb), u_screenKey.a);\n"
		"}\n";

static float pq_decode_lut(float e) {
	constexpr float m1 = 0.1593017578125f;
	constexpr float m2 = 78.84375f;
	constexpr float c1 = 0.8359375f;
	constexpr float c2 = 18.8515625f;
	constexpr float c3 = 18.6875f;
	float ep = std::pow(e, 1.0f / m2);
	float num = std::fmax(ep - c1, 0.0f);
	float den = std::fmax(c2 - c3 * ep, 1.0e-6f);
	return std::pow(num / den, 1.0f / m1) / 0.0203f;
}

static float hlg_decode_lut(float e) {
	constexpr float a = 0.17883277f;
	constexpr float b = 1.0f - 4.0f * a;
	const float c = 0.5f - a * std::log(4.0f * a);
	float scene = e < 0.5f ? (e * e) / 3.0f : (std::exp((e - c) / a) + b) / 12.0f;
	return std::pow(std::fmax(scene, 0.0f), 1.2f) / 0.203f;
}

static float srgb_encode_lut(float c) {
	c = std::fmin(std::fmax(c, 0.0f), 1.0f);
	return c <= 0.0031308f ? c * 12.92f : 1.055f * std::pow(c, 1.0f / 2.4f) - 0.055f;
}

// u_linear == 3 is Snapdragon Game Super Resolution 1 (sgsr1_shader_mobile_edge_
// direction.frag, https://github.com/SnapdragonStudios/snapdragon-gsr),
// Copyright (c) 2025, Qualcomm Innovation Center, Inc. All rights reserved.
// SPDX-License-Identifier: BSD-3-Clause. Adapted to upscale the single depth
// channel (.r, not the reference's green luma), with edge direction on. GLSL
// ES 3.10 is for its textureGather.
static const char *UPSAMPLE_FRAGMENT_SRC =
		"#version 310 es\n"
		"#ifndef NIGHTFALL_TEXTURE_2D\n"
		"#extension GL_OES_EGL_image_external_essl3 : require\n"
		"#define NIGHTFALL_SAMPLER samplerExternalOES\n"
		"#else\n"
		"#define NIGHTFALL_SAMPLER sampler2D\n"
		"#endif\n"
		"precision highp float;\n"
		"in vec2 v_plain;\n"
		"uniform NIGHTFALL_SAMPLER u_texture;\n"
		"uniform sampler2D u_depth;\n"
		"uniform sampler2D u_depthGuide;\n"
		"uniform mat4 u_texmatrix;\n"
		"uniform float u_sigmaR;\n"
		"uniform float u_sharp;\n"
		// 0=5x5 joint bilateral, 1=hardware linear, 2=depth-gated guided linear,
		// 3=Snapdragon GSR.
		"uniform int u_linear;\n"
		"out vec4 fragColor;\n"
		"const float SIGMA_S = 1.5;\n"
		"const float FLAT = 0.05;\n"
		"const float GSR_EDGE_THRESHOLD = 8.0 / 255.0;\n"
		"const float GSR_EDGE_SHARPNESS = 2.0;\n"
		"float gsrLanczos2(float x) {\n"
		"    float wA = x - 4.0;\n"
		"    float wB = x * wA - wA;\n"
		"    wA *= wA;\n"
		"    return wB * wA;\n"
		"}\n"
		"vec2 gsrWeight(float dx, float dy, float c, float stdev, vec2 dir) {\n"
		"    float edgeDis = dx * dir.y + dy * dir.x;\n"
		"    float x = (dx * dx + dy * dy)\n"
		"            + edgeDis * edgeDis * (clamp(c * c * stdev, 0.0, 1.0) * 0.7 - 1.0);\n"
		"    float w = gsrLanczos2(x);\n"
		"    return vec2(w, w * c);\n"
		"}\n"
		"vec2 gsrEdgeDirection(vec4 left, vec4 right) {\n"
		"    float RxLz = right.x - left.z;\n"
		"    float RwLy = right.w - left.y;\n"
		"    vec2 delta = vec2(RxLz + RwLy, RxLz - RwLy);\n"
		"    float lengthInv = inversesqrt(delta.x * delta.x + 3.075740e-05 + delta.y * delta.y);\n"
		"    return delta * lengthInv;\n"
		"}\n"
		// Bilinear, plus GSR's directional Lanczos correction where the 2x2
		// around the sample holds an edge: diagonal depth edges come out as
		// lines rather than the low-res grid's steps.
		"float gsrUpscale() {\n"
		"    vec2 size = vec2(textureSize(u_depth, 0));\n"
		"    vec2 texel = 1.0 / size;\n"
		"    float d = textureLod(u_depth, v_plain, 0.0).r;\n"
		"    vec2 imgCoord = v_plain * size + vec2(-0.5, 0.5);\n"
		"    vec2 imgCoordPixel = floor(imgCoord);\n"
		"    vec2 coord = imgCoordPixel * texel;\n"
		"    vec2 pl = imgCoord - imgCoordPixel;\n"
		"    vec4 left = textureGather(u_depth, coord, 0);\n"
		"    float edgeVote = abs(left.z - left.y) + abs(d - left.y) + abs(d - left.z);\n"
		"    if (edgeVote <= GSR_EDGE_THRESHOLD) {\n"
		"        return d;\n"
		"    }\n"
		"    coord.x += texel.x;\n"
		"    vec4 right = textureGather(u_depth, coord + vec2(texel.x, 0.0), 0);\n"
		"    vec4 upDown;\n"
		"    upDown.xy = textureGather(u_depth, coord + vec2(0.0, -texel.y), 0).wz;\n"
		"    upDown.zw = textureGather(u_depth, coord + vec2(0.0, texel.y), 0).yx;\n"
		"    float mean = (left.y + left.z + right.x + right.w) * 0.25;\n"
		"    left -= vec4(mean);\n"
		"    right -= vec4(mean);\n"
		"    upDown -= vec4(mean);\n"
		"    float centre = d - mean;\n"
		"    float sum = abs(left.x) + abs(left.y) + abs(left.z) + abs(left.w)\n"
		"            + abs(right.x) + abs(right.y) + abs(right.z) + abs(right.w)\n"
		"            + abs(upDown.x) + abs(upDown.y) + abs(upDown.z) + abs(upDown.w);\n"
		"    float sumMean = 1.014185e+01 / sum;\n"
		"    float stdev = sumMean * sumMean;\n"
		"    vec2 dir = gsrEdgeDirection(left, right);\n"
		"    vec2 aWY = gsrWeight(pl.x, pl.y + 1.0, upDown.x, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x - 1.0, pl.y + 1.0, upDown.y, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x - 1.0, pl.y - 2.0, upDown.z, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x, pl.y - 2.0, upDown.w, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x + 1.0, pl.y - 1.0, left.x, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x, pl.y - 1.0, left.y, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x, pl.y, left.z, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x + 1.0, pl.y, left.w, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x - 1.0, pl.y - 1.0, right.x, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x - 2.0, pl.y - 1.0, right.y, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x - 2.0, pl.y, right.z, stdev, dir);\n"
		"    aWY += gsrWeight(pl.x - 1.0, pl.y, right.w, stdev, dir);\n"
		"    float finalY = aWY.y / aWY.x;\n"
		"    float maxY = max(max(left.y, left.z), max(right.x, right.w));\n"
		"    float minY = min(min(left.y, left.z), min(right.x, right.w));\n"
		"    float deltaY = clamp(GSR_EDGE_SHARPNESS * finalY, minY, maxY) - centre;\n"
		"    deltaY = clamp(deltaY, -23.0 / 255.0, 23.0 / 255.0);\n"
		"    return clamp(d + deltaY, 0.0, 1.0);\n"
		"}\n"
		"void main() {\n"
		"    if (u_linear == 1) {\n"
		"        float d = texture(u_depth, v_plain).r;\n"
		"        fragColor = vec4(d);\n"
		"        return;\n"
		"    }\n"
		"    if (u_linear == 3) {\n"
		"        fragColor = vec4(gsrUpscale());\n"
		"        return;\n"
		"    }\n"
		// This grid was originally represented by one scalar N: first a
		// hardcoded 256, then the texture width. Both only work for square
		// models. Using width for Y sends rectangular maps past their last real
		// row and clamps the processed result there, so preserve both dimensions.
		"    ivec2 lowSizeI = textureSize(u_depth, 0);\n"
		"    vec2 lowSize = vec2(lowSizeI);\n"
		// Compare like with like: both the centre guide and neighbour guide are
		// sampled from the same prefiltered model-input texture. Comparing a
		// sharp full-resolution video pixel against a 384x384 averaged texel
		// transferred unsupported high-frequency text edges into the depth map.
		"    vec3 hi = texture(u_depthGuide, v_plain).rgb;\n"
		"    vec2 lp = v_plain * lowSize - 0.5;\n"
		"    ivec2 base = ivec2(floor(lp));\n"
		"    if (u_linear == 2) {\n"
		// Preserve hardware-linear as the baseline. Colour may only move an
		// already-present depth boundary; a colour-only text edge in a flat
		// depth neighbourhood therefore has exactly zero influence.
		"        float linearDepth = texture(u_depth, v_plain).r;\n"
		"        vec2 f = fract(lp);\n"
		"        float guidedNum = 0.0;\n"
		"        float guidedDen = 0.0;\n"
		"        float localLo = 1.0;\n"
		"        float localHi = 0.0;\n"
		"        for (int oy = 0; oy <= 1; oy++) {\n"
		"            for (int ox = 0; ox <= 1; ox++) {\n"
		"                ivec2 q = clamp(base + ivec2(ox, oy), ivec2(0), lowSizeI - ivec2(1));\n"
		"                float sd = texelFetch(u_depth, q, 0).r;\n"
		"                vec3 sg = texelFetch(u_depthGuide, q, 0).rgb;\n"
		"                float wx = ox == 0 ? 1.0 - f.x : f.x;\n"
		"                float wy = oy == 0 ? 1.0 - f.y : f.y;\n"
		"                vec3 cd = hi - sg;\n"
		"                float colourWeight = exp(-dot(cd, cd) / (2.0 * u_sigmaR * u_sigmaR));\n"
		"                float w = wx * wy * colourWeight;\n"
		"                guidedNum += w * sd;\n"
		"                guidedDen += w;\n"
		"                localLo = min(localLo, sd);\n"
		"                localHi = max(localHi, sd);\n"
		"            }\n"
		"        }\n"
		"        float guidedDepth = guidedNum / max(guidedDen, 1e-6);\n"
		"        float depthGate = smoothstep(0.025, 0.08, localHi - localLo);\n"
		"        float d = mix(linearDepth, guidedDepth, depthGate * 0.65);\n"
		"        fragColor = vec4(d);\n"
		"        return;\n"
		"    }\n"
		"    float num = 0.0;\n"
		"    float den = 0.0;\n"
		"    float dlo = 1.0;\n"
		"    float dhi = 0.0;\n"
		"    for (int dy = -2; dy <= 2; dy++) {\n"
		"        for (int dx = -2; dx <= 2; dx++) {\n"
		"            ivec2 q = clamp(base + ivec2(dx, dy), ivec2(0), lowSizeI - ivec2(1));\n"
		// u_depth (DepthEstimatorModule's raw MiDaS output, Image.FORMAT_L8) holds pure
		// depth in .r -- unlike xr_renderer.c's own depth texture, which
		// packs a colour guide into .rgb and depth into .a, ours never does,
		// so the guide comes from TextureUploader's native capture texture
		// (u_depthGuide). See fast_xr_renderer.h's
		// submit_frame() comment.
		"            float sd = texelFetch(u_depth, q, 0).r;\n"
		"            vec3 sg = texelFetch(u_depthGuide, q, 0).rgb;\n"
		"            vec2 off = vec2(q) - lp;\n"
		"            float ws = exp(-dot(off, off) / (2.0 * SIGMA_S * SIGMA_S));\n"
		"            vec3 cd = hi - sg;\n"
		"            float wr = exp(-dot(cd, cd) / (2.0 * u_sigmaR * u_sigmaR));\n"
		"            float w = ws * wr;\n"
		"            num += w * sd;\n"
		"            den += w;\n"
		"            dlo = min(dlo, sd);\n"
		"            dhi = max(dhi, sd);\n"
		"        }\n"
		"    }\n"
		"    float d = num / max(den, 1e-6);\n"
		"    float span = dhi - dlo;\n"
		"    if (u_sharp > 0.0 && span >= FLAT) {\n"
		"        float u = clamp((d - dlo) / max(span, 1e-6), 0.0, 1.0);\n"
		"        float snapped = dlo + span / (1.0 + exp(-24.0 * (u - 0.5)));\n"
		"        d = mix(d, snapped, u_sharp);\n"
		"    }\n"
		"    fragColor = vec4(d);\n"
		"}\n";

static const char *DELAY_COPY_FRAGMENT_SRC =
		"#version 300 es\n"
		"#extension GL_OES_EGL_image_external_essl3 : require\n"
		"precision highp float;\n"
		"in vec2 v_plain;\n"
		"uniform samplerExternalOES u_texture;\n"
		"uniform mat4 u_texmatrix;\n"
		"out vec4 fragColor;\n"
		"void main() {\n"
		"    fragColor = texture(u_texture, (u_texmatrix * vec4(v_plain, 0.0, 1.0)).xy);\n"
		"}\n";

static const char *OFFSET_FRAGMENT_SRC =
		"#version 300 es\n"
		"precision highp float;\n"
		"in vec2 v_plain;\n"
		"uniform sampler2D u_depth;\n"
		"uniform float u_dispTexels;\n"
		"uniform float u_convergence;\n"
		"out vec4 fragColor;\n"
		"void main() {\n"
		"    ivec2 sz = textureSize(u_depth, 0);\n"
		"    int x = int(gl_FragCoord.x);\n"
		"    int y = int(gl_FragCoord.y);\n"
		"    int reach = int(ceil(abs(u_dispTexels)\n"
		"                    * max(u_convergence, 1.0 - u_convergence))) + 2;\n"
		"    vec2 result = vec2(0.0);\n"
		"    for (int eye = 0; eye < 2; eye++) {\n"
		"        float disp = (eye == 0) ? u_dispTexels : -u_dispTexels;\n"
		"        float here = texelFetch(u_depth, ivec2(x, y), 0).a;\n"
		"        float bestD = -1.0;\n"
		"        float bestOff = -disp * (here - u_convergence);\n"
		"        float pd = texelFetch(u_depth,\n"
		"                ivec2(clamp(x - reach, 0, sz.x - 1), y), 0).a;\n"
		"        float pe = float(-reach) + disp * (pd - u_convergence);\n"
		"        for (int t = -reach + 1; t <= reach; t++) {\n"
		"            float cd = texelFetch(u_depth,\n"
		"                    ivec2(clamp(x + t, 0, sz.x - 1), y), 0).a;\n"
		"            float ce = float(t) + disp * (cd - u_convergence);\n"
		"            float span = ce - pe;\n"
		"            if (pe * ce <= 0.0 && abs(span) > 1e-6) {\n"
		"                float f = clamp(-pe / span, 0.0, 1.0);\n"
		"                float rd = pd + f * (cd - pd);\n"
		"                if (rd > bestD) {\n"
		"                    bestD = rd;\n"
		"                    bestOff = float(t - 1) + f;\n"
		"                }\n"
		"            }\n"
		"            pd = cd;\n"
		"            pe = ce;\n"
		"        }\n"
		"        result[eye] = bestOff;\n"
		"    }\n"
		"    fragColor = vec4(result / (2.0 * float(reach)) + 0.5, 0.0, 1.0);\n"
		"}\n";

static const float VERTEX_DATA[] = {
	-1.0f, -1.0f, 0.0f, 0.0f,
	1.0f, -1.0f, 1.0f, 0.0f,
	-1.0f, 1.0f, 0.0f, 1.0f,
	1.0f, 1.0f, 1.0f, 1.0f
};

// Every shader samples the decoder as texture(u_texture, (u_texmatrix * uv).xy) with uv in
// [0, 1]. Folding a crop into that matrix makes a screen sample only its part of the frame,
// with no shader change. crop is (x, y, w, h) with a top-left origin; the coordinates before the
// matrix have v = 0 at the bottom of the frame, so y flips.
static void crop_tex_matrix(const float *p_matrix, const float *p_crop, float *r_out) {
	const float c[16] = {
		p_crop[2], 0.0f, 0.0f, 0.0f,
		0.0f, p_crop[3], 0.0f, 0.0f,
		0.0f, 0.0f, 1.0f, 0.0f,
		p_crop[0], 1.0f - p_crop[1] - p_crop[3], 0.0f, 1.0f,
	};
	for (int col = 0; col < 4; col++) {
		for (int row = 0; row < 4; row++) {
			float sum = 0.0f;
			for (int k = 0; k < 4; k++) {
				sum += p_matrix[k * 4 + row] * c[col * 4 + k];
			}
			r_out[col * 4 + row] = sum;
		}
	}
}

#define OVERLAY_WIDTH 1100
#define OVERLAY_HEIGHT 960
static const char *OVERLAY_FRAGMENT_SRC =
		"#version 300 es\n"
		"precision mediump float;\n"
		"in vec2 v_plain;\n"
		"uniform sampler2D u_texture;\n"
		"uniform vec4 u_region;\n"
		"out vec4 fragColor;\n"
		"void main() { fragColor = texture(u_texture, u_region.xy + v_plain * u_region.zw); }\n";
#define UPSAMPLE_DIVISOR 4
// The GSR working grid as a fraction of the stream (see
// choose_working_size()): 1920x1080 for a 2560x1440 stream.
#define GSR_GRID_STREAM_FRACTION 0.75f
// How host depth (Nightfall Meteor, no colour guide) is resized: 1 =
// hardware linear on a map-sized grid, 3 = GSR to the larger grid above.
// Linear: Meteor softens VDA's edges itself, which hides the grid's steps
// at no headset cost. A finer GSR grid smoothed them only partly (tested
// 2026-10-06 at 1036x588 and 1920x1080), so it's kept for later use.
#define HOST_DEPTH_RESAMPLE_MODE 1
// Screen center height in the play/stage space, matching main.gd's own
// hardcoded assumption for the stats overlay quad and XRCamera3D's fallback
// seated height (both 1.6m) -- quad_layers[] left this at the pose default
// (y=0, i.e. floor height), which put the video well below where the stats
// overlay and camera default assume the screen actually is.
#define SCREEN_CENTER_Y 1.6f

static bool check_xr(XrResult p_res, const char *p_what) {
	if (XR_FAILED(p_res)) {
		XR_LOGE("%s failed: %d", p_what, p_res);
		return false;
	}
	return true;
}

static GLuint compile_shader(GLenum p_type, const char *p_src, const char *p_defines = nullptr) {
	std::string expanded(p_src);
	const std::string marker = "// NIGHTFALL_CHROMA_KEY_INCLUDE";
	const auto position = expanded.find(marker);
	if (position != std::string::npos) expanded.replace(position, marker.size(), NIGHTFALL_CHROMA_KEY_SHADER);
	p_src = expanded.c_str();
	GLuint shader = glCreateShader(p_type);
	if (p_defines != nullptr) {
		// GLSL requires #version to be the first directive. Insert optional
		// compile-time variants immediately after its first line so the neutral
		// SDR program completely preprocesses Picture grading out of existence.
		const char *body = strchr(p_src, '\n');
		if (body != nullptr) {
			body++;
			const char *sources[] = { p_src, p_defines, body };
			GLint lengths[] = { static_cast<GLint>(body - p_src), -1, -1 };
			glShaderSource(shader, 3, sources, lengths);
		} else {
			glShaderSource(shader, 1, &p_src, nullptr);
		}
	} else {
		glShaderSource(shader, 1, &p_src, nullptr);
	}
	glCompileShader(shader);
	GLint ok = 0;
	glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
	if (!ok) {
		char log[512];
		glGetShaderInfoLog(shader, sizeof(log), nullptr, log);
		XR_LOGE("shader compile failed: %s", log);
		glDeleteShader(shader);
		return 0;
	}
	return shader;
}

static GLuint link_program(const char *p_fragment_src, const char *p_fragment_defines = nullptr) {
	GLuint vs = compile_shader(GL_VERTEX_SHADER, VERTEX_SRC);
	GLuint fs = compile_shader(GL_FRAGMENT_SHADER, p_fragment_src, p_fragment_defines);
	if (vs == 0 || fs == 0) {
		return 0;
	}
	GLuint program = glCreateProgram();
	glAttachShader(program, vs);
	glAttachShader(program, fs);
	glBindAttribLocation(program, 0, "a_position");
	glBindAttribLocation(program, 1, "a_texcoord");
	glLinkProgram(program);
	glDeleteShader(vs);
	glDeleteShader(fs);
	GLint linked = 0;
	glGetProgramiv(program, GL_LINK_STATUS, &linked);
	if (!linked) {
		char log[512];
		glGetProgramInfoLog(program, sizeof(log), nullptr, log);
		XR_LOGE("program link failed: %s", log);
		return 0;
	}
	return program;
}

// get_instance_proc_addr() routes through Godot's own already-resolved
// xrGetInstanceProcAddr (see modules/openxr/openxr_api_extension.cpp) rather
// than us dlopen-ing the loader ourselves: it's the same underlying resolver
// Godot's own OpenXR module uses, so there's no question of a second,
// independently-dispatched loader copy missing the entry for Godot's already-
// created XrInstance.
bool NightfallXrRenderer::resolve_functions() {
	Ref<OpenXRAPIExtension> api = get_openxr_api();
	if (api.is_null()) {
		XR_LOGE("get_openxr_api() returned null");
		return false;
	}

#define RESOLVE(name)                                                                       \
	pfn_##name = (PFN_##name)(void *)api->get_instance_proc_addr(String(#name));            \
	if (pfn_##name == nullptr) {                                                             \
		XR_LOGE("get_instance_proc_addr(%s) failed", #name);                                 \
		return false;                                                                          \
	}

	RESOLVE(xrEnumerateInstanceExtensionProperties);
	RESOLVE(xrEnumerateSwapchainFormats);
	RESOLVE(xrCreateSwapchain);
	RESOLVE(xrDestroySwapchain);
	RESOLVE(xrEnumerateSwapchainImages);
	RESOLVE(xrAcquireSwapchainImage);
	RESOLVE(xrWaitSwapchainImage);
	RESOLVE(xrReleaseSwapchainImage);
#undef RESOLVE
	return true;
}

bool NightfallXrRenderer::register_provider() {
	if (registered_as_layer_provider) {
		return true;
	}
	Ref<OpenXRAPIExtension> api = get_openxr_api();
	if (api.is_null()) {
		XR_LOGE("register_provider() failed: get_openxr_api() returned null");
		return false;
	}
	xr_instance = (XrInstance)api->get_instance();
	xr_session = (XrSession)api->get_session();
	xr_system_id = (XrSystemId)api->get_system_id();
	xr_space = (XrSpace)api->get_play_space();

	if (xr_instance == XR_NULL_HANDLE || xr_session == XR_NULL_HANDLE) {
		XR_LOGE("register_provider() called with null OpenXR handles; is OpenXRInterface initialized?");
		return false;
	}

	if (!resolve_functions()) {
		return false;
	}

	uint32_t ext_count = 0;
	pfn_xrEnumerateInstanceExtensionProperties(nullptr, 0, &ext_count, nullptr);
	if (ext_count > 0) {
		XrExtensionProperties *exts = (XrExtensionProperties *)calloc(ext_count, sizeof(XrExtensionProperties));
		for (uint32_t i = 0; i < ext_count; i++) {
			exts[i].type = XR_TYPE_EXTENSION_PROPERTIES;
		}
		pfn_xrEnumerateInstanceExtensionProperties(nullptr, ext_count, &ext_count, exts);
		for (uint32_t i = 0; i < ext_count; i++) {
			if (strcmp(exts[i].extensionName, XR_KHR_COMPOSITION_LAYER_CYLINDER_EXTENSION_NAME) == 0) {
				cylinder_supported = true;
			} else if (strcmp(exts[i].extensionName, XR_KHR_COMPOSITION_LAYER_EQUIRECT2_EXTENSION_NAME) == 0) {
				// Godot's composition-layer extension requests equirect2 whenever
				// the runtime offers it, so availability here means enabled.
				equirect_supported = true;
			} else if (strcmp(exts[i].extensionName, XR_FB_COMPOSITION_LAYER_SETTINGS_EXTENSION_NAME) == 0) {
				// The patched Godot composition-layer extension requests this before
				// instance creation, so availability here also means it was enabled.
				compositor_sharpening_supported = true;
			}
		}
		::free(exts);
	}

	api->register_composition_layer_provider(this);
	registered_as_layer_provider = true;
	XR_LOG("nightfall-xr registered as composition layer provider (cylinder=%d equirect=%d compositor_sharpening=%d)",
			cylinder_supported, equirect_supported, compositor_sharpening_supported);
	return true;
}

bool NightfallXrRenderer::start(int p_video_width, int p_video_height) {
	if (!registered_as_layer_provider) {
		XR_LOGE("start() called before register_provider() succeeded");
		return false;
	}
	if (swapchain != XR_NULL_HANDLE) {
		// Don't destroy+rebuild the swapchain synchronously here: nothing
		// ensures the compositor has actually finished presenting from it
		// yet, and destroying it out from under a still-pending present is
		// the root cause traced for the recurring fault-addr-0xe0 SIGSEGVs
		// on resolution/refresh-rate changes. Arm the drain instead and
		// return immediately -- native_xr_renderer.gd's refresh() only calls
		// start() again if the requested size changes again, so it's safe to
		// report success now and let _get_composition_layer_count() perform
		// the actual rebuild once the compositor has had a few zero-layer
		// frames with nothing outstanding against the old swapchain.
		if (pending_resize_requested) {
			if (video_width == p_video_width && video_height == p_video_height) {
				// Reverted back to the size we're still actually running at
				// before the drain completed -- cancel the rebuild instead
				// of tearing down a swapchain that already matches.
				pending_resize_requested = false;
				resize_drain_frames_remaining = 0;
				return true;
			}
			if (pending_resize_width != p_video_width || pending_resize_height != p_video_height) {
				// Superseded by a newer request before the drain finished;
				// retarget it and restart the countdown.
				pending_resize_width = p_video_width;
				pending_resize_height = p_video_height;
				resize_drain_frames_remaining = RESIZE_DRAIN_FRAME_COUNT;
			}
			return true;
		}
		if (video_width == p_video_width && video_height == p_video_height) {
			return true;
		}
		pending_resize_requested = true;
		pending_resize_width = p_video_width;
		pending_resize_height = p_video_height;
		resize_drain_frames_remaining = RESIZE_DRAIN_FRAME_COUNT;
		pending_resize_failed = false;
		XR_LOG("nightfall-xr deferring swapchain rebuild for resize to %dx%d (draining %d frames)",
				p_video_width, p_video_height, RESIZE_DRAIN_FRAME_COUNT);
		return true;
	}
	video_width = p_video_width;
	video_height = p_video_height;
	// Reserve a tiny fixed border without adding bezel logic to the hot warp
	// shader. With bezel off, the draw simply covers the reserved pixels too.
	output_width = video_width + 2 * BEZEL_RESERVE;
	output_height = video_height + 2 * BEZEL_RESERVE;

	if (!init_egl() || !init_swapchain() || !init_gl()) {
		stop_stream();
		return false;
	}

	// init_egl()/init_swapchain()/init_gl() ran with our own context current
	// (needed to create our GL objects); hand Godot's context/surfaces back
	// before returning, since this runs on Godot's own render thread.
	eglMakeCurrent(egl_display, godot_draw_surface, godot_read_surface, godot_context);

	XR_LOG("nightfall-xr swapchain started %dx%d", video_width, video_height);
	return true;
}

// A second EGL context in Godot's share group, current on its own pbuffer.
// The frame loop cannot render on Godot's own context/thread without
// fighting Godot's render loop for it, but textures created by Godot (the
// decoder's OES texture, the depth texture) only resolve here because the
// share group is shared, not because the context is.
bool NightfallXrRenderer::init_egl() {
	egl_display = eglGetCurrentDisplay();
	if (egl_display == EGL_NO_DISPLAY) {
		XR_LOGE("eglGetCurrentDisplay failed; must call start() from Godot's GL render thread");
		return false;
	}
	godot_context = eglGetCurrentContext();
	if (godot_context == EGL_NO_CONTEXT) {
		XR_LOGE("no current EGL context on this thread");
		return false;
	}
	// Godot's own render loop (and hence every callback it drives, including
	// _get_composition_layer_count()) runs on this same thread and assumes
	// its own context stays current between its calls into us. Every place
	// below that makes our own context current must restore these before
	// returning control to Godot, or Godot's subsequent GL calls silently
	// operate on our context/surfaces instead of its own -- this is what was
	// actually breaking the whole render loop, not a composition-layer or
	// registration bug.
	godot_draw_surface = eglGetCurrentSurface(EGL_DRAW);
	godot_read_surface = eglGetCurrentSurface(EGL_READ);

	EGLint config_id = 0;
	eglQueryContext(egl_display, godot_context, EGL_CONFIG_ID, &config_id);
	const EGLint config_attribs[] = { EGL_CONFIG_ID, config_id, EGL_NONE };
	EGLint num_configs = 0;
	if (!eglChooseConfig(egl_display, config_attribs, &egl_config_placeholder, 1, &num_configs) || num_configs < 1) {
		XR_LOGE("eglChooseConfig (matching Godot's config) failed");
		return false;
	}

	const EGLint context_attribs[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
	egl_context = eglCreateContext(egl_display, egl_config_placeholder, godot_context, context_attribs);
	if (egl_context == EGL_NO_CONTEXT) {
		XR_LOGE("eglCreateContext (shared) failed: %d", eglGetError());
		return false;
	}

	const EGLint pbuffer_attribs[] = { EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE };
	egl_pbuffer = eglCreatePbufferSurface(egl_display, egl_config_placeholder, pbuffer_attribs);
	if (egl_pbuffer == EGL_NO_SURFACE) {
		XR_LOGE("eglCreatePbufferSurface failed: %d", eglGetError());
		return false;
	}

	if (!eglMakeCurrent(egl_display, egl_pbuffer, egl_pbuffer, egl_context)) {
		XR_LOGE("eglMakeCurrent failed: %d", eglGetError());
		return false;
	}
	return true;
}

bool NightfallXrRenderer::init_swapchain() {
	uint32_t format_count = 0;
	pfn_xrEnumerateSwapchainFormats(xr_session, 0, &format_count, nullptr);
	int64_t *formats = (int64_t *)calloc(format_count, sizeof(int64_t));
	pfn_xrEnumerateSwapchainFormats(xr_session, format_count, &format_count, formats);

	swapchain_format = 0;
	for (uint32_t i = 0; i < format_count; i++) {
		if (formats[i] == GL_SRGB8_ALPHA8) {
			swapchain_format = GL_SRGB8_ALPHA8;
			break;
		}
	}
	if (swapchain_format == 0 && format_count > 0) {
		swapchain_format = formats[0];
	}
	::free(formats);

	// Double-wide: both eyes render into one swapchain, split by
	// XrSwapchainSubImage.imageRect.offset.x in end_frame(). This is the
	// entire point of bypassing Godot's per-eye viewport layers.
	XrSwapchainCreateInfo swap_info = { XR_TYPE_SWAPCHAIN_CREATE_INFO };
	swap_info.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
	swap_info.format = swapchain_format;
	swap_info.sampleCount = 1;
	swap_info.width = output_width * 2;
	swap_info.height = output_height;
	swap_info.faceCount = 1;
	swap_info.arraySize = 1;
	swap_info.mipCount = 1;
	if (!check_xr(pfn_xrCreateSwapchain(xr_session, &swap_info, &swapchain), "xrCreateSwapchain")) {
		return false;
	}

	pfn_xrEnumerateSwapchainImages(swapchain, 0, &swapchain_image_count, nullptr);
	swapchain_images = (XrSwapchainImageOpenGLESKHR *)calloc(swapchain_image_count, sizeof(XrSwapchainImageOpenGLESKHR));
	for (uint32_t i = 0; i < swapchain_image_count; i++) {
		swapchain_images[i].type = XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR;
	}
	if (!check_xr(pfn_xrEnumerateSwapchainImages(swapchain, swapchain_image_count, &swapchain_image_count, (XrSwapchainImageBaseHeader *)swapchain_images), "enumerate swapchain images")) {
		return false;
	}

	return true;
}

bool NightfallXrRenderer::init_gl() {
	overlay_program = link_program(OVERLAY_FRAGMENT_SRC);
	if (overlay_program == 0) {
		XR_LOGE("Failed to compile in-screen statistics program");
		return false;
	}
	glUseProgram(overlay_program);
	glUniform1i(glGetUniformLocation(overlay_program, "u_texture"), 0);
	glGenTextures(1, &overlay_texture);
	glBindTexture(GL_TEXTURE_2D, overlay_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, OVERLAY_WIDTH, OVERLAY_HEIGHT,
			0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	glBindTexture(GL_TEXTURE_2D, 0);

	auto configure_warp_uniforms = [](GLuint program, WarpUniforms &uniforms, bool hdr, bool picture) {
		uniforms.texmatrix = glGetUniformLocation(program, "u_texmatrix");
		uniforms.disparity = glGetUniformLocation(program, "u_disparity");
		uniforms.occlusion = glGetUniformLocation(program, "u_occlusion");
		uniforms.eye_index = glGetUniformLocation(program, "u_eyeIndex");
		uniforms.convergence = glGetUniformLocation(program, "u_convergence");
		uniforms.disp_texels = glGetUniformLocation(program, "u_dispTexels");
		uniforms.low_res_width = glGetUniformLocation(program, "u_lowResWidth");
		uniforms.frame_width = glGetUniformLocation(program, "u_frameWidth");
		uniforms.debug_solid = glGetUniformLocation(program, "u_debugSolid");
		uniforms.screen_crop = glGetUniformLocation(program, "u_screenCrop");
		uniforms.screen_key = glGetUniformLocation(program, "u_screenKey");
		uniforms.stereo_mode = glGetUniformLocation(program, "u_stereoMode");
		uniforms.depth_process_stage = glGetUniformLocation(program, "u_depthProcessStage");
		glUseProgram(program);
		glUniform1i(glGetUniformLocation(program, "u_texture"), 0);
		glUniform1i(glGetUniformLocation(program, "u_depth"), 1);
		glUniform1i(glGetUniformLocation(program, "u_offsets"), 2);
		if (hdr) {
			uniforms.color_transfer = glGetUniformLocation(program, "u_colorTransfer");
			uniforms.hdr_lut = glGetUniformLocation(program, "u_hdrLut");
			glUniform1i(uniforms.hdr_lut, 3);
		}
		if (picture) {
			uniforms.brightness = glGetUniformLocation(program, "u_brightness");
			uniforms.contrast = glGetUniformLocation(program, "u_contrast");
			uniforms.gamma = glGetUniformLocation(program, "u_gamma");
		}
		uniforms.crt = glGetUniformLocation(program, "u_crt");
	};

	warp_program = link_program(FRAGMENT_SRC);
	if (warp_program == 0) {
		return false;
	}
	configure_warp_uniforms(warp_program, warp_uniforms, false, false);

	picture_warp_program = link_program(FRAGMENT_SRC, "#define NIGHTFALL_PICTURE 1\n");
	if (picture_warp_program == 0) {
		XR_LOGE("Failed to compile native Picture warp program");
		return false;
	}
	configure_warp_uniforms(picture_warp_program, picture_warp_uniforms, false, true);

	crt_warp_program = link_program(FRAGMENT_SRC, "#define NIGHTFALL_PICTURE 1\n#define NIGHTFALL_CRT 1\n");
	if (crt_warp_program == 0) {
		XR_LOGE("Failed to compile native CRT warp program; the CRT filter is unavailable");
	} else {
		configure_warp_uniforms(crt_warp_program, crt_warp_uniforms, false, true);
	}

	hdr_warp_program = link_program(HDR_FRAGMENT_SRC);
	if (hdr_warp_program == 0) {
		XR_LOGE("Failed to compile native HDR warp program");
		return false;
	}
	configure_warp_uniforms(hdr_warp_program, hdr_warp_uniforms, true, true);

	delayed_warp_program = link_program(FRAGMENT_SRC,
			"#define NIGHTFALL_TEXTURE_2D 1\n");
	delayed_picture_warp_program = link_program(FRAGMENT_SRC,
			"#define NIGHTFALL_TEXTURE_2D 1\n#define NIGHTFALL_PICTURE 1\n");
	delayed_hdr_warp_program = link_program(HDR_FRAGMENT_SRC,
			"#define NIGHTFALL_TEXTURE_2D 1\n");
	delayed_crt_warp_program = link_program(FRAGMENT_SRC,
			"#define NIGHTFALL_TEXTURE_2D 1\n#define NIGHTFALL_PICTURE 1\n#define NIGHTFALL_CRT 1\n");
	if (delayed_crt_warp_program != 0) {
		configure_warp_uniforms(delayed_crt_warp_program, delayed_crt_warp_uniforms, false, true);
	}
	if (delayed_warp_program == 0 || delayed_picture_warp_program == 0 ||
			delayed_hdr_warp_program == 0) {
		XR_LOGE("Failed to compile depth-sync 2D warp programs; depth sync unavailable");
		depth_sync_failed = true;
	} else {
		configure_warp_uniforms(delayed_warp_program, delayed_warp_uniforms, false, false);
		configure_warp_uniforms(delayed_picture_warp_program,
				delayed_picture_warp_uniforms, false, true);
		configure_warp_uniforms(delayed_hdr_warp_program,
				delayed_hdr_warp_uniforms, true, true);
	}

	float hdr_lut_data[256 * 3];
	for (int x = 0; x < 256; x++) {
		float e = static_cast<float>(x) / 255.0f;
		hdr_lut_data[x] = pq_decode_lut(e);
		hdr_lut_data[256 + x] = hlg_decode_lut(e);
		hdr_lut_data[512 + x] = srgb_encode_lut(e);
	}
	// Discard a bounded number of earlier optional-driver state errors before
	// validating the LUT. Do not spin forever if a lost context reports a
	// persistent error.
	for (int i = 0; i < 8 && glGetError() != GL_NO_ERROR; i++) {
	}
	glGenTextures(1, &hdr_lut_texture);
	glBindTexture(GL_TEXTURE_2D, hdr_lut_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_R32F, 256, 3, 0, GL_RED, GL_FLOAT, hdr_lut_data);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	GLenum lut_error = glGetError();
	if (hdr_lut_texture == 0 || lut_error != GL_NO_ERROR) {
		XR_LOGE("Failed to create native HDR LUT texture (GL error=0x%x)", lut_error);
		return false;
	}
	XR_LOG("Native HDR warp program and 256x3 LUT ready");

	upsample_program = link_program(UPSAMPLE_FRAGMENT_SRC);
	if (upsample_program == 0) {
		return false;
	}
	// Optional: a shader failure must not prevent video from starting.
	edge_alignment_program = link_program(EDGE_ALIGNMENT_FRAGMENT_SRC);
	edge_alignment_2d_program = link_program(EDGE_ALIGNMENT_FRAGMENT_SRC,
			"#define NIGHTFALL_TEXTURE_2D 1\n");
	contour_cleanup_program = link_program(CONTOUR_CLEANUP_FRAGMENT_SRC);
	if (!edge_alignment_program || !edge_alignment_2d_program || !contour_cleanup_program) {
		XR_LOGE("Optional depth refinement shader unavailable; falling back to existing depth processing");
	}
	u_upsample_texmatrix = glGetUniformLocation(upsample_program, "u_texmatrix");
	u_upsample_sigma = glGetUniformLocation(upsample_program, "u_sigmaR");
	u_upsample_sharp = glGetUniformLocation(upsample_program, "u_sharp");
	u_upsample_depth_guide = glGetUniformLocation(upsample_program, "u_depthGuide");
	u_upsample_linear = glGetUniformLocation(upsample_program, "u_linear");
	glUseProgram(upsample_program);
	glUniform1i(glGetUniformLocation(upsample_program, "u_texture"), 0);
	glUniform1i(glGetUniformLocation(upsample_program, "u_depth"), 1);
	glUniform1i(u_upsample_depth_guide, 2);

	if (!depth_sync_failed) {
		delayed_upsample_program = link_program(UPSAMPLE_FRAGMENT_SRC,
				"#define NIGHTFALL_TEXTURE_2D 1\n");
		depth_sync_copy_program = link_program(DELAY_COPY_FRAGMENT_SRC);
		if (delayed_upsample_program == 0 || depth_sync_copy_program == 0) {
			XR_LOGE("Failed to compile depth-sync copy/upsample program; depth sync unavailable");
			depth_sync_failed = true;
		} else {
			glUseProgram(delayed_upsample_program);
			u_delayed_upsample_texmatrix = glGetUniformLocation(delayed_upsample_program, "u_texmatrix");
			u_delayed_upsample_sigma = glGetUniformLocation(delayed_upsample_program, "u_sigmaR");
		u_delayed_upsample_sharp = glGetUniformLocation(delayed_upsample_program, "u_sharp");
		u_delayed_upsample_depth_guide = glGetUniformLocation(delayed_upsample_program, "u_depthGuide");
		u_delayed_upsample_linear = glGetUniformLocation(delayed_upsample_program, "u_linear");
			glUniform1i(glGetUniformLocation(delayed_upsample_program, "u_texture"), 0);
			glUniform1i(glGetUniformLocation(delayed_upsample_program, "u_depth"), 1);
			glUniform1i(u_delayed_upsample_depth_guide, 2);

			glUseProgram(depth_sync_copy_program);
			glUniform1i(glGetUniformLocation(depth_sync_copy_program, "u_texture"), 0);
			u_depth_sync_copy_matrix = glGetUniformLocation(depth_sync_copy_program, "u_texmatrix");
		}
	}

	offset_program = link_program(OFFSET_FRAGMENT_SRC);
	if (offset_program == 0) {
		return false;
	}
	u_offset_disp = glGetUniformLocation(offset_program, "u_dispTexels");
	u_offset_conv = glGetUniformLocation(offset_program, "u_convergence");
	glUseProgram(offset_program);
	glUniform1i(glGetUniformLocation(offset_program, "u_depth"), 0);

	upsample_width = video_width / UPSAMPLE_DIVISOR;
	upsample_height = video_height / UPSAMPLE_DIVISOR;
	glGenTextures(1, &upsample_texture);
	glBindTexture(GL_TEXTURE_2D, upsample_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, upsample_width, upsample_height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	glGenFramebuffers(1, &upsample_fbo);

	glGenTextures(1, &offset_texture);
	glBindTexture(GL_TEXTURE_2D, offset_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, upsample_width, upsample_height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	glGenFramebuffers(1, &offset_fbo);

	glGenFramebuffers(1, &warp_fbo);

	// Ambient lighting consumes only this 32x32 copy of the already-rendered
	// native image. The PBO ring keeps its readback off the critical draw path:
	// we map a buffer only after its fence reports completion on a later frame.
	glGenTextures(1, &ambient_sample_texture);
	glBindTexture(GL_TEXTURE_2D, ambient_sample_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, AMBIENT_SAMPLE_WIDTH,
			AMBIENT_SAMPLE_HEIGHT, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	glGenFramebuffers(1, &ambient_sample_fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, ambient_sample_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			ambient_sample_texture, 0);
	if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
		XR_LOGE("Failed to create native ambient sample framebuffer");
		glBindFramebuffer(GL_FRAMEBUFFER, 0);
		return false;
	}
	glGenBuffers(AMBIENT_SAMPLE_PBO_COUNT, ambient_sample_pbos);
	for (int i = 0; i < AMBIENT_SAMPLE_PBO_COUNT; i++) {
		glBindBuffer(GL_PIXEL_PACK_BUFFER, ambient_sample_pbos[i]);
		glBufferData(GL_PIXEL_PACK_BUFFER,
				AMBIENT_SAMPLE_WIDTH * AMBIENT_SAMPLE_HEIGHT * 4,
				nullptr, GL_STREAM_READ);
	}
	glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
	glGenTextures(1, &crop_sample_texture);
	glBindTexture(GL_TEXTURE_2D, crop_sample_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, CROP_SAMPLE_WIDTH,
			CROP_SAMPLE_HEIGHT, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	glGenFramebuffers(1, &crop_sample_fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, crop_sample_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			crop_sample_texture, 0);
	if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
		XR_LOGE("Failed to create native ambient sample framebuffer");
		glBindFramebuffer(GL_FRAMEBUFFER, 0);
		return false;
	}
	glGenBuffers(CROP_SAMPLE_PBO_COUNT, crop_sample_pbos);
	for (int i = 0; i < CROP_SAMPLE_PBO_COUNT; i++) {
		glBindBuffer(GL_PIXEL_PACK_BUFFER, crop_sample_pbos[i]);
		glBufferData(GL_PIXEL_PACK_BUFFER,
				CROP_SAMPLE_WIDTH * CROP_SAMPLE_HEIGHT * 4,
				nullptr, GL_STREAM_READ);
	}
	glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
	glBindFramebuffer(GL_FRAMEBUFFER, 0);

	const char *gl_exts = (const char *)glGetString(GL_EXTENSIONS);
	srgb_write_control = gl_exts != nullptr && strstr(gl_exts, "GL_EXT_sRGB_write_control") != nullptr;
	depth_gpu_timer_supported = gl_exts != nullptr && strstr(gl_exts, "GL_EXT_disjoint_timer_query") != nullptr;
	if (depth_gpu_timer_supported) {
		glGenQueries(DEPTH_GPU_QUERY_COUNT, depth_gpu_queries);
		for (int &state : depth_gpu_query_state) {
			state = 0;
		}
	}

	return true;
}

// Reads back the depth-pass timer queries that have finished.
void NightfallXrRenderer::collect_depth_gpu_times() {
	GLint disjoint = 0;
	glGetIntegerv(GL_GPU_DISJOINT_EXT, &disjoint);
	for (int i = 0; i < DEPTH_GPU_QUERY_COUNT; i++) {
		if (depth_gpu_query_state[i] == 0) {
			continue;
		}
		GLuint available = 0;
		glGetQueryObjectuiv(depth_gpu_queries[i], GL_QUERY_RESULT_AVAILABLE, &available);
		if (!available) {
			continue;
		}
		GLuint ns = 0;
		glGetQueryObjectuiv(depth_gpu_queries[i], GL_QUERY_RESULT, &ns);
		// A disjoint event (e.g. a clock change) makes in-flight results meaningless.
		if (depth_gpu_query_state[i] == 1 && !disjoint) {
			depth_gpu_sum_ms += ns / 1.0e6;
			depth_gpu_count++;
		}
		depth_gpu_query_state[i] = 0;
	}
}

void NightfallXrRenderer::stop_stream() {
	pending_new_frame = false;
	pending_depth_sync_enabled = false;
	depth_sync_valid_count = 0;
	depth_sync_write_index = 0;
	depth_sync_failed = false;
	ever_rendered = false;
	ambient_sample_requested.store(false, std::memory_order_release);
	{
		std::lock_guard<std::mutex> lock(ambient_sample_result_mutex);
		ambient_sample_result.clear();
		ambient_sample_result_ready = false;
	}
	crop_sample_requested.store(false, std::memory_order_release);
	{
		std::lock_guard<std::mutex> lock(crop_sample_result_mutex);
		crop_sample_result.clear();
		crop_sample_result_ready = false;
	}
	pending_color_transfer_type = 0;
	rendered_color_transfer_type = -1;
	pending_brightness = 0.0f;
	pending_contrast = 1.0f;
	pending_gamma = 1.0f;
	depth_cache_valid = false;
	rendered_depth_revision = UINT64_MAX;
	rendered_depth_separation = -1.0f;
	rendered_depth_convergence = -1.0f;
	rendered_depth_process_stage = -1;
	rendered_upsample_process_stage = -1;
	sized_depth_texture_id = 0;
	sized_depth_revision = UINT64_MAX;
	depth_map_width = depth_map_height = 0;
	layer_frame_counter = 0;
	eye_last_queried_frame[0] = 0;
	eye_last_queried_frame[1] = 0;
	{
		// Built again from the last description once a stream renders.
		std::lock_guard<std::mutex> lock(secondary_mutex);
		pending_secondaries_changed = true;
	}
	// Meta's GLES runtime imports swapchain images into whichever EGL context
	// is current when xrEnumerateSwapchainImages() runs. It requires that same
	// context to be current when xrDestroySwapchain() releases those imports.
	// start()/init_swapchain() run under our shared context, while stop_stream()
	// is normally entered from Godot's render thread with Godot's context
	// current. Destroying the swapchains before switching contexts produced:
	//
	//   DestroyImportedTextureResourcesGLES: must be called with the same
	//   EGLContext current ... when ImportTextureSwapChain was called
	//
	// followed by a repeatable null dereference in Godot's GLThread on every
	// resolution/FPS restart. Capture the caller's current state first, switch
	// once, and perform both the OpenXR and GL cleanup under the owner context.
	EGLContext restore_context = EGL_NO_CONTEXT;
	EGLSurface restore_draw = EGL_NO_SURFACE;
	EGLSurface restore_read = EGL_NO_SURFACE;
	bool cleanup_context_current = false;
	if (egl_display != EGL_NO_DISPLAY) {
		restore_context = eglGetCurrentContext();
		restore_draw = eglGetCurrentSurface(EGL_DRAW);
		restore_read = eglGetCurrentSurface(EGL_READ);
		if (egl_context != EGL_NO_CONTEXT && egl_pbuffer != EGL_NO_SURFACE) {
			cleanup_context_current = eglMakeCurrent(egl_display, egl_pbuffer, egl_pbuffer, egl_context) == EGL_TRUE;
			if (!cleanup_context_current) {
				XR_LOGE("Failed to make native cleanup context current: %d", eglGetError());
			}
		}
	}

	if (cleanup_context_current) {
		if (swapchain != XR_NULL_HANDLE) {
			pfn_xrDestroySwapchain(swapchain);
			swapchain = XR_NULL_HANDLE;
		}
		for (SecondaryScreen &screen : secondaries) {
			destroy_secondary_swapchain(screen);
		}
		destroy_retiring_secondaries(true);

		// xr_instance/xr_session/xr_space are Godot's, never destroyed here.
		if (egl_context != EGL_NO_CONTEXT && egl_pbuffer != EGL_NO_SURFACE) {
			for (int i = 0; i < AMBIENT_SAMPLE_PBO_COUNT; i++) {
				if (ambient_sample_fences[i] != nullptr) {
					glDeleteSync(ambient_sample_fences[i]);
					ambient_sample_fences[i] = nullptr;
				}
			}
			for (int i = 0; i < CROP_SAMPLE_PBO_COUNT; i++) {
				if (crop_sample_fences[i] != nullptr) {
					glDeleteSync(crop_sample_fences[i]);
					crop_sample_fences[i] = nullptr;
				}
			}
			if (pending_oes_fence != 0) {
				glDeleteSync(reinterpret_cast<GLsync>(pending_oes_fence));
				pending_oes_fence = 0;
			}
			for (uint64_t fence : superseded_oes_fences) {
				glDeleteSync(reinterpret_cast<GLsync>(fence));
			}
			superseded_oes_fences.clear();
			if (warp_fbo) glDeleteFramebuffers(1, &warp_fbo);
			if (crop_sample_fbo) glDeleteFramebuffers(1, &crop_sample_fbo);
			if (crop_sample_texture) glDeleteTextures(1, &crop_sample_texture);
			if (crop_sample_pbos[0] || crop_sample_pbos[1]) glDeleteBuffers(CROP_SAMPLE_PBO_COUNT, crop_sample_pbos);
			if (ambient_sample_fbo) glDeleteFramebuffers(1, &ambient_sample_fbo);
			if (upsample_fbo) glDeleteFramebuffers(1, &upsample_fbo);
			if (offset_fbo) glDeleteFramebuffers(1, &offset_fbo);
			if (depth_sync_fbo) glDeleteFramebuffers(1, &depth_sync_fbo);
			if (ambient_sample_pbos[0] || ambient_sample_pbos[1]) {
				glDeleteBuffers(AMBIENT_SAMPLE_PBO_COUNT, ambient_sample_pbos);
			}
			if (ambient_sample_texture) glDeleteTextures(1, &ambient_sample_texture);
			if (upsample_texture) glDeleteTextures(1, &upsample_texture);
			if (contour_cleanup_texture) glDeleteTextures(1, &contour_cleanup_texture);
			if (offset_texture) glDeleteTextures(1, &offset_texture);
			if (depth_gpu_timer_supported) {
				glDeleteQueries(DEPTH_GPU_QUERY_COUNT, depth_gpu_queries);
				depth_gpu_timer_supported = false;
			}
			if (hdr_lut_texture) glDeleteTextures(1, &hdr_lut_texture);
			if (overlay_texture) glDeleteTextures(1, &overlay_texture);
			overlay_source_texture = 0;
			if (depth_sync_textures[0]) {
				glDeleteTextures(DEPTH_SYNC_RING_SIZE, depth_sync_textures);
			}
			if (warp_program) glDeleteProgram(warp_program);
			if (picture_warp_program) glDeleteProgram(picture_warp_program);
			if (hdr_warp_program) glDeleteProgram(hdr_warp_program);
			if (delayed_warp_program) glDeleteProgram(delayed_warp_program);
			if (delayed_picture_warp_program) glDeleteProgram(delayed_picture_warp_program);
			if (delayed_hdr_warp_program) glDeleteProgram(delayed_hdr_warp_program);
			if (crt_warp_program) glDeleteProgram(crt_warp_program);
			if (delayed_crt_warp_program) glDeleteProgram(delayed_crt_warp_program);
			if (upsample_program) glDeleteProgram(upsample_program);
			if (edge_alignment_program) glDeleteProgram(edge_alignment_program);
			if (edge_alignment_2d_program) glDeleteProgram(edge_alignment_2d_program);
			if (contour_cleanup_program) glDeleteProgram(contour_cleanup_program);
			if (delayed_upsample_program) glDeleteProgram(delayed_upsample_program);
			if (offset_program) glDeleteProgram(offset_program);
			if (depth_sync_copy_program) glDeleteProgram(depth_sync_copy_program);
			if (overlay_program) glDeleteProgram(overlay_program);
		}
	} else {
		// Calling xrDestroySwapchain under the wrong context crashes the Meta
		// runtime. If the owning context is already unavailable, leave the
		// runtime resources for session teardown rather than risking process
		// corruption; clear our handles so a later stream can initialize cleanly.
		if (swapchain != XR_NULL_HANDLE) {
			XR_LOGE("Native cleanup context unavailable; deferring swapchain resource release to session teardown");
		}
		swapchain = XR_NULL_HANDLE;
	}
	::free(swapchain_images);
	swapchain_images = nullptr;
	swapchain_image_count = 0;
	overlay_has_content = false;
	overlay_visible = false;

	if (egl_display != EGL_NO_DISPLAY) {
		warp_fbo = ambient_sample_fbo = upsample_fbo = offset_fbo = depth_sync_fbo = 0;
		ambient_sample_pbos[0] = ambient_sample_pbos[1] = 0;
		ambient_sample_next_pbo = 0;
		crop_sample_next_pbo = 0;
		crop_sample_pbos[0] = crop_sample_pbos[1] = 0;
		crop_sample_fbo = crop_sample_texture = 0;
		ambient_sample_texture = upsample_texture = offset_texture = hdr_lut_texture = overlay_texture = 0;
		std::memset(depth_sync_textures, 0, sizeof(depth_sync_textures));
		warp_program = picture_warp_program = hdr_warp_program = 0;
		delayed_warp_program = delayed_picture_warp_program = delayed_hdr_warp_program = 0;
		crt_warp_program = delayed_crt_warp_program = 0;
		upsample_program = delayed_upsample_program = offset_program = depth_sync_copy_program = overlay_program = 0;
		edge_alignment_program = edge_alignment_2d_program = contour_cleanup_program = 0;
		contour_cleanup_texture = refined_depth_texture = 0;
		contour_cleanup_failed = false;
		if (cleanup_context_current) {
			eglMakeCurrent(egl_display, restore_draw, restore_read, restore_context);
		}
		if (egl_pbuffer != EGL_NO_SURFACE) {
			eglDestroySurface(egl_display, egl_pbuffer);
			egl_pbuffer = EGL_NO_SURFACE;
		}
		if (egl_context != EGL_NO_CONTEXT) {
			eglDestroyContext(egl_display, egl_context);
			egl_context = EGL_NO_CONTEXT;
		}
	}
	egl_display = EGL_NO_DISPLAY;
}

void NightfallXrRenderer::shutdown() {
	stop_stream();
	if (registered_as_layer_provider) {
		Ref<OpenXRAPIExtension> api = get_openxr_api();
		if (api.is_valid()) {
			api->unregister_composition_layer_provider(this);
		}
		registered_as_layer_provider = false;
	}
}

void NightfallXrRenderer::stop() {
	shutdown();
}

void NightfallXrRenderer::request_ambient_sample() {
	if (swapchain != XR_NULL_HANDLE) {
		ambient_sample_requested.store(true, std::memory_order_release);
	}
}

PackedByteArray NightfallXrRenderer::consume_ambient_sample() {
	PackedByteArray result;
	std::lock_guard<std::mutex> lock(ambient_sample_result_mutex);
	if (!ambient_sample_result_ready) {
		return result;
	}
	result.resize(static_cast<int64_t>(ambient_sample_result.size()));
	if (!ambient_sample_result.empty()) {
		memcpy(result.ptrw(), ambient_sample_result.data(), ambient_sample_result.size());
	}
	ambient_sample_result_ready = false;
	return result;
}

void NightfallXrRenderer::request_crop_sample() {
	if (swapchain != XR_NULL_HANDLE) {
		crop_sample_requested.store(true, std::memory_order_release);
	}
}

PackedByteArray NightfallXrRenderer::consume_crop_sample() {
	PackedByteArray result;
	std::lock_guard<std::mutex> lock(crop_sample_result_mutex);
	if (!crop_sample_result_ready) {
		return result;
	}
	result.resize(static_cast<int64_t>(crop_sample_result.size()));
	if (!crop_sample_result.empty()) {
		memcpy(result.ptrw(), crop_sample_result.data(), crop_sample_result.size());
	}
	crop_sample_result_ready = false;
	return result;
}

bool NightfallXrRenderer::is_started() const {
	return swapchain != XR_NULL_HANDLE;
}

bool NightfallXrRenderer::has_rendered_frame() const {
	return ever_rendered;
}

bool NightfallXrRenderer::has_stale_eye_layer() const {
	// Require enough history that both eyes have plausibly been queried at
	// least once (avoids a false positive during the first few frames after
	// start(), before layer_frame_counter has run past the threshold).
	if (layer_frame_counter < STALE_EYE_FRAME_THRESHOLD) {
		return false;
	}
	for (int eye = 0; eye < 2; eye++) {
		if (eye_last_queried_frame[eye] == 0) {
			// Never queried yet -- startup, not a stall.
			continue;
		}
		if (layer_frame_counter - eye_last_queried_frame[eye] > STALE_EYE_FRAME_THRESHOLD) {
			return true;
		}
	}
	return false;
}

bool NightfallXrRenderer::consume_pending_resize_failure() {
	bool failed = pending_resize_failed;
	pending_resize_failed = false;
	return failed;
}

bool NightfallXrRenderer::supports_cylinder() const {
	return cylinder_supported;
}

bool NightfallXrRenderer::supports_equirect() const {
	return equirect_supported;
}

void NightfallXrRenderer::set_sphere_band(float p_upper, float p_lower) {
	pending_upper = p_upper;
	pending_lower = p_lower;
}

bool NightfallXrRenderer::supports_compositor_sharpening() const {
	return compositor_sharpening_supported;
}

// A latitude/longitude band of a sphere centred at the pose (sphere grid
// screens). The bezel grows the band about its centre latitude.
void NightfallXrRenderer::fill_sphere_band(XrCompositionLayerEquirect2KHR *p_band, const void *p_next,
		XrEyeVisibility p_eye, const XrSwapchainSubImage &p_sub_image, XrSpace p_space, const XrPosef &p_pose,
		float p_radius, float p_horizontal, float p_upper, float p_lower, float p_grow_y) {
	memset(p_band, 0, sizeof(*p_band));
	p_band->type = XR_TYPE_COMPOSITION_LAYER_EQUIRECT2_KHR;
	p_band->next = p_next;
	p_band->layerFlags = display_key.a > 0.0 ? XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT | XR_COMPOSITION_LAYER_UNPREMULTIPLIED_ALPHA_BIT : 0;
	p_band->eyeVisibility = p_eye;
	p_band->subImage = p_sub_image;
	p_band->space = p_space;
	p_band->pose = p_pose;
	p_band->radius = std::max(0.05f, p_radius);
	p_band->centralHorizontalAngle = std::min(std::max(p_horizontal, 0.001f), 6.2831853f);
	const float middle = (p_upper + p_lower) * 0.5f;
	const float half = std::max((p_upper - p_lower) * 0.5f * p_grow_y, 0.0005f);
	p_band->upperVerticalAngle = std::min(middle + half, 1.5707963f);
	p_band->lowerVerticalAngle = std::max(middle - half, -1.5707963f);
}

void NightfallXrRenderer::set_geometry(const Transform3D &p_transform, float p_width, float p_height,
		int p_curvature, float p_radius, float p_central_angle, int p_sort_order,
		bool p_bezel_enabled) {
	pending_transform = p_transform;
	pending_width = p_width;
	pending_height = p_height;
	pending_curvature = p_curvature;
	pending_radius = p_radius;
	pending_central_angle = p_central_angle;
	pending_sort_order = p_sort_order;
	pending_bezel_enabled = p_bezel_enabled;
}

void NightfallXrRenderer::set_compositor_sharpening(int p_mode) {
	int mode = p_mode == 2 ? 2 : (p_mode == 1 ? 1 : 0);
	if (mode == pending_compositor_sharpening) {
		return;
	}
	pending_compositor_sharpening = mode;
	XR_LOG("Native compositor sharpening: %s", mode == 2 ? "quality" : (mode == 1 ? "normal" : "off"));
}

void NightfallXrRenderer::set_depth_refinement(bool p_alignment, bool p_cleanup) {
	if (pending_edge_alignment != p_alignment || pending_contour_cleanup != p_cleanup) {
		pending_edge_alignment = p_alignment;
		pending_contour_cleanup = p_cleanup;
		depth_cache_valid = false;
		XR_LOG("Depth refinement: alignment=%d cleanup=%d", p_alignment, p_alignment && p_cleanup);
	}
}

void NightfallXrRenderer::set_depth_sync(bool p_enabled, int p_delay_frames) {
	if (p_enabled && depth_sync_failed) {
		return;
	}
	const int clamped_delay = std::min(std::max(p_delay_frames, 1),
			DEPTH_SYNC_RING_SIZE - 1);
	if (p_enabled != pending_depth_sync_enabled ||
			(p_enabled && clamped_delay != pending_depth_sync_delay_frames)) {
		XR_LOG("Depth sync: %s%s", p_enabled ? "on" : "off",
				p_enabled ? (clamped_delay == 1 ? " (1 frame)" : " (2 frames)") : "");
	}
	if (p_enabled && !pending_depth_sync_enabled) {
		depth_sync_valid_count = 0;
		depth_sync_write_index = 0;
	}
	pending_depth_sync_enabled = p_enabled;
	pending_depth_sync_delay_frames = clamped_delay;
}

bool NightfallXrRenderer::ensure_depth_sync_ring() {
	if (depth_sync_failed) {
		return false;
	}
	if (depth_sync_textures[0] != 0) {
		return true;
	}
	for (int i = 0; i < 8 && glGetError() != GL_NO_ERROR; ++i) {
	}
	glGenTextures(DEPTH_SYNC_RING_SIZE, depth_sync_textures);
	for (int i = 0; i < DEPTH_SYNC_RING_SIZE; ++i) {
		glBindTexture(GL_TEXTURE_2D, depth_sync_textures[i]);
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, video_width, video_height,
				0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
	}
	glGenFramebuffers(1, &depth_sync_fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, depth_sync_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			depth_sync_textures[0], 0);
	bool ready = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
	glBindFramebuffer(GL_FRAMEBUFFER, 0);
	if (!ready || glGetError() != GL_NO_ERROR) {
		XR_LOGE("Failed to allocate %d-frame depth-sync ring at %dx%d",
				DEPTH_SYNC_RING_SIZE, video_width, video_height);
		if (depth_sync_fbo) glDeleteFramebuffers(1, &depth_sync_fbo);
		glDeleteTextures(DEPTH_SYNC_RING_SIZE, depth_sync_textures);
		std::memset(depth_sync_textures, 0, sizeof(depth_sync_textures));
		depth_sync_fbo = 0;
		depth_sync_failed = true;
		pending_depth_sync_enabled = false;
		return false;
	}
	XR_LOG("Depth sync ring ready: %d frames at %dx%d",
			DEPTH_SYNC_RING_SIZE, video_width, video_height);
	return true;
}

uint32_t NightfallXrRenderer::capture_depth_sync_frame(uint32_t p_oes_texture_id,
		const float *p_tex_matrix) {
	if (!ensure_depth_sync_ring()) {
		return 0;
	}
	const int write_slot = depth_sync_write_index;
	glBindFramebuffer(GL_FRAMEBUFFER, depth_sync_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
			depth_sync_textures[write_slot], 0);
	glViewport(0, 0, video_width, video_height);
	glUseProgram(depth_sync_copy_program);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_EXTERNAL_OES, p_oes_texture_id);
	glUniformMatrix4fv(u_depth_sync_copy_matrix, 1, GL_FALSE, p_tex_matrix);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(1);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);

	depth_sync_write_index = (depth_sync_write_index + 1) % DEPTH_SYNC_RING_SIZE;
	depth_sync_valid_count = std::min(depth_sync_valid_count + 1, DEPTH_SYNC_RING_SIZE);
	const int available_delay = std::min(pending_depth_sync_delay_frames,
			depth_sync_valid_count - 1);
	const int selected = (write_slot - available_delay + DEPTH_SYNC_RING_SIZE)
			% DEPTH_SYNC_RING_SIZE;
	return depth_sync_textures[selected];
}

// Hardware-linear depth gains nothing from a working grid bigger or smaller
// than the map itself: it would only resample the map once more before the
// warp stretches it to the screen. So when the map already has the stream's
// aspect (the widescreen models, Meteor's maps), the grid is the map's own
// size (but no smaller than a quarter-stream grid) and the upsample pass is
// a 1:1 copy only when that minimum is already met. Colour-guided modes and
// differently shaped maps keep a quarter of the stream, where the guide adds
// detail or the aspect needs correcting.
//
// GSR (host depth) is the exception: the warp shifts each grid cell as one
// block, so on a map-sized grid a sharp depth edge steps in blocks of about
// 5x5 screen pixels. GSR upscales the map to a grid of
// GSR_GRID_STREAM_FRACTION of the stream, where the blocks are small and its
// edges are lines.
void NightfallXrRenderer::choose_working_size(uint32_t p_depth_texture_id, int p_resample_mode) {
	if (p_depth_texture_id != sized_depth_texture_id || pending_depth_revision != sized_depth_revision) {
		sized_depth_texture_id = p_depth_texture_id;
		sized_depth_revision = pending_depth_revision;
		GLint width = 0, height = 0;
		glBindTexture(GL_TEXTURE_2D, p_depth_texture_id);
		glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &width);
		glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &height);
		depth_map_width = width;
		depth_map_height = height;
	}
	int width = video_width / UPSAMPLE_DIVISOR;
	int height = video_height / UPSAMPLE_DIVISOR;
	bool linear = p_resample_mode == 1 || p_resample_mode == 3;
	if (linear && depth_map_width > 0 && depth_map_height > 0 && video_height > 0) {
		float map_aspect = (float)depth_map_width / (float)depth_map_height;
		float video_aspect = (float)video_width / (float)video_height;
		if (p_resample_mode == 3) {
			width = std::max(depth_map_width, (int)(video_width * GSR_GRID_STREAM_FRACTION));
			height = std::max(depth_map_height, (int)(video_height * GSR_GRID_STREAM_FRACTION));
		} else if (std::fabs(map_aspect / video_aspect - 1.0f) < 0.05f) {
			// Keep matching maps direct only when they are at least as dense
			// as the quarter-stream grid. A 320x180 map otherwise leaves
			// nearest-sampled warp offsets in visibly large screen blocks.
			width = std::max(depth_map_width, width);
			height = std::max(depth_map_height, height);
		}
	}
	if (width != upsample_width || height != upsample_height) {
		resize_working_textures(width, height);
	}
}

void NightfallXrRenderer::resize_working_textures(int p_width, int p_height) {
	XR_LOG("Depth working grid %dx%d -> %dx%d (map %dx%d, stream %dx%d)",
			upsample_width, upsample_height, p_width, p_height,
			depth_map_width, depth_map_height, video_width, video_height);
	upsample_width = p_width;
	upsample_height = p_height;
	glBindTexture(GL_TEXTURE_2D, upsample_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, upsample_width, upsample_height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glBindTexture(GL_TEXTURE_2D, offset_texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, upsample_width, upsample_height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	// Both textures are empty again.
	if (contour_cleanup_texture) {
		glBindTexture(GL_TEXTURE_2D, contour_cleanup_texture);
		glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, upsample_width, upsample_height, 0, GL_RGBA, GL_HALF_FLOAT, nullptr);
	}
	refined_depth_texture = 0;
	depth_cache_valid = false;
}

bool NightfallXrRenderer::run_depth_refinement(uint32_t p_source, uint32_t p_depth,
		const float *p_matrix, bool p_texture_2d) {
	GLuint program = p_texture_2d ? edge_alignment_2d_program : edge_alignment_program;
	if (!program) return false;
	glBindFramebuffer(GL_FRAMEBUFFER, upsample_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, upsample_texture, 0);
	glViewport(0, 0, upsample_width, upsample_height);
	glUseProgram(program);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, p_depth);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glUniform1i(glGetUniformLocation(program, "u_depth"), 0);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(p_texture_2d ? GL_TEXTURE_2D : GL_TEXTURE_EXTERNAL_OES, p_source);
	glUniform1i(glGetUniformLocation(program, "u_guide"), 1);
	glUniformMatrix4fv(glGetUniformLocation(program, "u_texmatrix"), 1, GL_FALSE, p_matrix);
	glUniform1f(glGetUniformLocation(program, "u_radius"), 2.0f);
	glUniform1f(glGetUniformLocation(program, "u_strength"), 0.75f);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(1);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	refined_depth_texture = upsample_texture;
	if (pending_contour_cleanup && contour_cleanup_program && !contour_cleanup_failed) {
		if (!contour_cleanup_texture) {
			glGenTextures(1, &contour_cleanup_texture);
			glBindTexture(GL_TEXTURE_2D, contour_cleanup_texture);
			glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA16F, upsample_width, upsample_height, 0, GL_RGBA, GL_HALF_FLOAT, nullptr);
			glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
			glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
			glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
			glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
		}
		glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, contour_cleanup_texture, 0);
		if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
			glUseProgram(contour_cleanup_program);
			glActiveTexture(GL_TEXTURE0);
			glBindTexture(GL_TEXTURE_2D, upsample_texture);
			glUniform1i(glGetUniformLocation(contour_cleanup_program, "u_depth"), 0);
			glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
			refined_depth_texture = contour_cleanup_texture;
		} else {
			XR_LOGE("Contour cleanup target unsupported; retaining aligned depth only");
			contour_cleanup_failed = true;
		}
	}
	return true;
}

void NightfallXrRenderer::run_upsample(uint32_t p_oes_texture_id, uint32_t p_depth_texture_id,
		uint32_t p_depth_guide_texture_id, const float *p_tex_matrix, bool p_texture_2d,
		bool p_color_guided, int p_resample_mode) {
	glBindFramebuffer(GL_FRAMEBUFFER, upsample_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, upsample_texture, 0);
	glViewport(0, 0, upsample_width, upsample_height);
	GLuint program = p_texture_2d ? delayed_upsample_program : upsample_program;
	glUseProgram(program);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(p_texture_2d ? GL_TEXTURE_2D : GL_TEXTURE_EXTERNAL_OES,
			p_oes_texture_id);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(GL_TEXTURE_2D, p_depth_texture_id);
	if (p_resample_mode >= 1) {
		// Godot owns this ImageTexture, but its sampler state is ordinary GLES
		// texture state. Set it explicitly so Standard's production path is a
		// real hardware-linear resize regardless of project/UI filter defaults.
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	}
	glActiveTexture(GL_TEXTURE2);
	glBindTexture(GL_TEXTURE_2D, p_depth_guide_texture_id);
	glUniformMatrix4fv(p_texture_2d ? u_delayed_upsample_texmatrix : u_upsample_texmatrix,
			1, GL_FALSE, p_tex_matrix);
	// A very large range sigma makes the colour-range term effectively one,
	// leaving only the 5x5 spatial Gaussian. This isolates whether fine-detail
	// corruption comes from smoothing or from colour edges steering depth.
	glUniform1f(p_texture_2d ? u_delayed_upsample_sigma : u_upsample_sigma,
			p_color_guided ? 0.25f : 1000.0f);
	glUniform1f(p_texture_2d ? u_delayed_upsample_sharp : u_upsample_sharp, 0.0f);
	glUniform1i(p_texture_2d ? u_delayed_upsample_linear : u_upsample_linear,
			p_resample_mode);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(1);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

void NightfallXrRenderer::run_offset_search(float p_separation, float p_convergence) {
	glBindFramebuffer(GL_FRAMEBUFFER, offset_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, offset_texture, 0);
	glViewport(0, 0, upsample_width, upsample_height);
	glUseProgram(offset_program);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, refined_depth_texture ? refined_depth_texture : upsample_texture);
	glUniform1f(u_offset_disp, p_separation * upsample_width);
	glUniform1f(u_offset_conv, p_convergence);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(1);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

void NightfallXrRenderer::poll_ambient_sample() {
	const size_t byte_count = AMBIENT_SAMPLE_WIDTH * AMBIENT_SAMPLE_HEIGHT * 4;
	for (int i = 0; i < AMBIENT_SAMPLE_PBO_COUNT; i++) {
		if (ambient_sample_fences[i] == nullptr) {
			continue;
		}
		GLenum status = glClientWaitSync(ambient_sample_fences[i], 0, 0);
		if (status == GL_WAIT_FAILED) {
			XR_LOGE("Native ambient readback fence wait failed: 0x%x", glGetError());
			glDeleteSync(ambient_sample_fences[i]);
			ambient_sample_fences[i] = nullptr;
			continue;
		}
		if (status != GL_ALREADY_SIGNALED && status != GL_CONDITION_SATISFIED) {
			continue;
		}
		glBindBuffer(GL_PIXEL_PACK_BUFFER, ambient_sample_pbos[i]);
		void *mapped = glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, byte_count, GL_MAP_READ_BIT);
		if (mapped != nullptr) {
			std::vector<uint8_t> sample(byte_count);
			memcpy(sample.data(), mapped, byte_count);
			glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
			std::lock_guard<std::mutex> lock(ambient_sample_result_mutex);
			ambient_sample_result = std::move(sample);
			ambient_sample_result_ready = true;
		}
		glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
		glDeleteSync(ambient_sample_fences[i]);
		ambient_sample_fences[i] = nullptr;
	}
}

void NightfallXrRenderer::poll_crop_sample() {
	const size_t byte_count = CROP_SAMPLE_WIDTH * CROP_SAMPLE_HEIGHT * 4;
	for (int i = 0; i < CROP_SAMPLE_PBO_COUNT; i++) {
		if (crop_sample_fences[i] == nullptr) {
			continue;
		}
		GLenum status = glClientWaitSync(crop_sample_fences[i], 0, 0);
		if (status == GL_WAIT_FAILED) {
			XR_LOGE("Native ambient readback fence wait failed: 0x%x", glGetError());
			glDeleteSync(crop_sample_fences[i]);
			crop_sample_fences[i] = nullptr;
			continue;
		}
		if (status != GL_ALREADY_SIGNALED && status != GL_CONDITION_SATISFIED) {
			continue;
		}
		glBindBuffer(GL_PIXEL_PACK_BUFFER, crop_sample_pbos[i]);
		void *mapped = glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, byte_count, GL_MAP_READ_BIT);
		if (mapped != nullptr) {
			std::vector<uint8_t> sample(byte_count);
			memcpy(sample.data(), mapped, byte_count);
			glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
			std::lock_guard<std::mutex> lock(crop_sample_result_mutex);
			crop_sample_result = std::move(sample);
			crop_sample_result_ready = true;
		}
		glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
		glDeleteSync(crop_sample_fences[i]);
		crop_sample_fences[i] = nullptr;
	}
}

bool NightfallXrRenderer::issue_ambient_sample() {
	int slot = -1;
	for (int offset = 0; offset < AMBIENT_SAMPLE_PBO_COUNT; offset++) {
		int candidate = (ambient_sample_next_pbo + offset) % AMBIENT_SAMPLE_PBO_COUNT;
		if (ambient_sample_fences[candidate] == nullptr) {
			slot = candidate;
			break;
		}
	}
	if (slot < 0) {
		return false;
	}

	// Sample the video alone, so the bezel cannot tint the edge sample.
	const int inset = BEZEL_RESERVE;
	glBindFramebuffer(GL_READ_FRAMEBUFFER, warp_fbo);
	glReadBuffer(GL_COLOR_ATTACHMENT0);
	glBindFramebuffer(GL_DRAW_FRAMEBUFFER, ambient_sample_fbo);
	glBlitFramebuffer(inset, inset, output_width - inset, output_height - inset,
			0, 0, AMBIENT_SAMPLE_WIDTH, AMBIENT_SAMPLE_HEIGHT,
			GL_COLOR_BUFFER_BIT, GL_LINEAR);

	glBindFramebuffer(GL_FRAMEBUFFER, ambient_sample_fbo);
	glReadBuffer(GL_COLOR_ATTACHMENT0);
	glBindBuffer(GL_PIXEL_PACK_BUFFER, ambient_sample_pbos[slot]);
	glReadPixels(0, 0, AMBIENT_SAMPLE_WIDTH, AMBIENT_SAMPLE_HEIGHT,
			GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
	ambient_sample_fences[slot] = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
	ambient_sample_next_pbo = (slot + 1) % AMBIENT_SAMPLE_PBO_COUNT;
	return ambient_sample_fences[slot] != nullptr;
}

bool NightfallXrRenderer::issue_crop_sample(uint32_t texture, const float *matrix, bool is_2d) {
	int slot = -1;
	for (int offset = 0; offset < CROP_SAMPLE_PBO_COUNT; offset++) {
		int candidate = (crop_sample_next_pbo + offset) % CROP_SAMPLE_PBO_COUNT;
		if (crop_sample_fences[candidate] == nullptr) {
			slot = candidate;
			break;
		}
	}
	if (slot < 0) {
		return false;
	}

	// Sample uncropped colour, before warp, picture controls, bezel and keying.
	glBindFramebuffer(GL_FRAMEBUFFER, crop_sample_fbo);
	glViewport(0, 0, CROP_SAMPLE_WIDTH, CROP_SAMPLE_HEIGHT);
	WarpUniforms &u = is_2d ? delayed_warp_uniforms : warp_uniforms;
	glUseProgram(is_2d ? delayed_warp_program : warp_program);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(is_2d ? GL_TEXTURE_2D : GL_TEXTURE_EXTERNAL_OES, texture);
	glUniformMatrix4fv(u.texmatrix, 1, GL_FALSE, matrix);
	glUniform4f(u.screen_crop, 0, 0, 1, 1);
	glUniform4f(u.screen_key, 0, 0, 0, 0);
	glUniform1i(u.stereo_mode, pending_stereo_mode == 1 || pending_stereo_mode == 2 ? pending_stereo_mode : 0);
	glUniform1f(u.eye_index, 0);
	glUniform1f(u.disparity, 0);
	glUniform1i(u.depth_process_stage, 0);
	glUniform1f(u.occlusion, 0);
	glUniform1f(u.debug_solid, 0);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(0);
	glEnableVertexAttribArray(1);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	glBindFramebuffer(GL_FRAMEBUFFER, crop_sample_fbo);
	glReadBuffer(GL_COLOR_ATTACHMENT0);
	glBindBuffer(GL_PIXEL_PACK_BUFFER, crop_sample_pbos[slot]);
	glReadPixels(0, 0, CROP_SAMPLE_WIDTH, CROP_SAMPLE_HEIGHT,
			GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
	glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
	crop_sample_fences[slot] = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
	crop_sample_next_pbo = (slot + 1) % CROP_SAMPLE_PBO_COUNT;
	return crop_sample_fences[slot] != nullptr;
}

void NightfallXrRenderer::render_video_frame(uint32_t p_oes_texture_id, uint32_t p_depth_texture_id,
		uint32_t p_depth_guide_texture_id, const float *p_tex_matrix, float p_separation,
		float p_convergence, bool p_occluding, int p_depth_process_stage) {
	const auto t_frame_start = std::chrono::steady_clock::now();
	// Must run first, with egl_context already current (true here) and
	// before any sampling of p_oes_texture_id (run_upsample() below samples
	// it too): waits for TextureUploader's updateTexImage() write -- on
	// Godot's context -- to actually complete before we read the texture
	// from this, a different context. GPU-side wait, returns immediately on
	// the CPU.
	if (pending_oes_fence != 0) {
	#ifdef NIGHTFALL_DEBUG
		static int fence_waits_logged = 0;
		if (fence_waits_logged < 5) {
			fence_waits_logged++;
			XR_LOG("DEBUG waiting on OES ready fence %llu (count=%d)", (unsigned long long)pending_oes_fence, fence_waits_logged);
		}
	#endif
		glWaitSync(reinterpret_cast<GLsync>(pending_oes_fence), 0, GL_TIMEOUT_IGNORED);
		glDeleteSync(reinterpret_cast<GLsync>(pending_oes_fence));
		pending_oes_fence = 0;
	}
	poll_ambient_sample();
	poll_crop_sample();
	const auto t_fence_ambient_done = std::chrono::steady_clock::now();
	static const float identity_matrix[16] = {
		1.0f, 0.0f, 0.0f, 0.0f,
		0.0f, 1.0f, 0.0f, 0.0f,
		0.0f, 0.0f, 1.0f, 0.0f,
		0.0f, 0.0f, 0.0f, 1.0f,
	};
	uint32_t source_texture_id = p_oes_texture_id;
	const float *source_matrix = p_tex_matrix;
	bool source_is_2d = false;
	if (pending_depth_sync_enabled) {
		uint32_t delayed_texture = capture_depth_sync_frame(
				p_oes_texture_id, p_tex_matrix);
		if (delayed_texture != 0) {
			source_texture_id = delayed_texture;
			source_matrix = identity_matrix;
			source_is_2d = true;
		}
	}

	// The guide is the on-device capture of the model's input. Host depth
	// (Nightfall Meteor) has no capture, so without a guide the depth is
	// resized as HOST_DEPTH_RESAMPLE_MODE says, neither of which reads it.
	bool has_depth = p_depth_texture_id != 0;
	bool has_guide = p_depth_guide_texture_id != 0;
	int resample_mode = !has_guide ? HOST_DEPTH_RESAMPLE_MODE
			: (p_depth_process_stage == 6 ? 1 : (p_depth_process_stage == 7 ? 2 : 0));
	// Cache key: the stage, plus whether a guide was available.
	int upsample_key = p_depth_process_stage * 2 + (has_guide ? 1 : 0);
	bool use_upsample = has_depth && p_depth_process_stage >= 2;
	if (use_upsample) {
		choose_working_size(p_depth_texture_id, resample_mode);
	}
	bool refresh_depth = use_upsample && (!depth_cache_valid ||
			pending_depth_revision != rendered_depth_revision ||
			upsample_key != rendered_upsample_process_stage);
	bool did_depth_work = false;
	int depth_gpu_query = -1;
	if (depth_gpu_timer_supported) {
		collect_depth_gpu_times();
		if (depth_gpu_query_state[depth_gpu_query_next] == 0) {
			depth_gpu_query = depth_gpu_query_next;
			depth_gpu_query_next = (depth_gpu_query_next + 1) % DEPTH_GPU_QUERY_COUNT;
			glBeginQuery(GL_TIME_ELAPSED_EXT, depth_gpu_queries[depth_gpu_query]);
		}
	}
	if (refresh_depth) {
		refined_depth_texture = 0;
		// Only on-device maps (which have a guide). Meteor refinement is
		// server-side. Intermediate debug stages retain their original meaning.
		bool refine = pending_edge_alignment && has_guide && p_depth_process_stage >= 5;
		// HDR OES samples are transfer-encoded; use the existing SDR model
		// capture instead, rather than steering edges with PQ/HLG values.
		bool hdr = pending_color_transfer_type != 0;
		bool refined = refine && run_depth_refinement(
				hdr ? p_depth_guide_texture_id : source_texture_id, p_depth_texture_id,
				hdr ? identity_matrix : source_matrix, hdr || source_is_2d);
		if (!refined) run_upsample(source_texture_id, p_depth_texture_id,
				p_depth_guide_texture_id, source_matrix, source_is_2d,
				// Guided and production modes use scale-matched colour guidance;
				// Spatial remains an explicit un-guided comparison/fallback.
				has_guide && p_depth_process_stage >= 3,
				resample_mode);
		depth_cache_valid = true;
		rendered_depth_revision = pending_depth_revision;
		rendered_upsample_process_stage = upsample_key;
		did_depth_work = true;
	}
	bool upsampling = use_upsample && depth_cache_valid;
	if (upsampling && p_occluding && (refresh_depth || p_separation != rendered_depth_separation ||
			p_convergence != rendered_depth_convergence ||
			p_depth_process_stage != rendered_depth_process_stage)) {
		run_offset_search(p_separation, p_convergence);
		rendered_depth_separation = p_separation;
		rendered_depth_convergence = p_convergence;
		rendered_depth_process_stage = p_depth_process_stage;
		did_depth_work = true;
	}
	if (depth_gpu_query >= 0) {
		glEndQuery(GL_TIME_ELAPSED_EXT);
		depth_gpu_query_state[depth_gpu_query] = did_depth_work ? 1 : 2;
	}
	const auto t_depth_done = std::chrono::steady_clock::now();

	uint32_t image_index = 0;
	XrSwapchainImageAcquireInfo acquire_info = { XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO };
	if (!check_xr(pfn_xrAcquireSwapchainImage(swapchain, &acquire_info, &image_index), "acquire image")) {
		return;
	}
	XrSwapchainImageWaitInfo wait_info = { XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO };
	wait_info.timeout = XR_INFINITE_DURATION;
	pfn_xrWaitSwapchainImage(swapchain, &wait_info);
	const auto t_acquire_wait_done = std::chrono::steady_clock::now();

	glBindFramebuffer(GL_FRAMEBUFFER, warp_fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, swapchain_images[image_index].image, 0);
	if (srgb_write_control) {
		glDisable(GL_FRAMEBUFFER_SRGB_EXT);
	}

	if (crop_sample_requested.exchange(false, std::memory_order_acq_rel)) {
		if (!issue_crop_sample(source_texture_id, source_matrix, source_is_2d))
			crop_sample_requested.store(true, std::memory_order_release);
		glBindFramebuffer(GL_FRAMEBUFFER, warp_fbo);
	}
	bool use_hdr = pending_color_transfer_type == 1 || pending_color_transfer_type == 2;
	bool use_picture = std::fabs(pending_brightness) > 0.0001f ||
			std::fabs(pending_contrast - 1.0f) > 0.0001f ||
			std::fabs(pending_gamma - 1.0f) > 0.0001f;
	GLuint active_warp_program;
	WarpUniforms *uniforms_ptr;
	const GLuint crt_program = source_is_2d ? delayed_crt_warp_program : crt_warp_program;
	const bool use_crt = pending_crt_mode > 0 && !use_hdr && crt_program != 0;
	if (use_crt) {
		active_warp_program = crt_program;
		uniforms_ptr = source_is_2d ? &delayed_crt_warp_uniforms : &crt_warp_uniforms;
	} else if (source_is_2d) {
		active_warp_program = use_hdr ? delayed_hdr_warp_program
				: (use_picture ? delayed_picture_warp_program : delayed_warp_program);
		uniforms_ptr = use_hdr ? &delayed_hdr_warp_uniforms
				: (use_picture ? &delayed_picture_warp_uniforms : &delayed_warp_uniforms);
	} else {
		active_warp_program = use_hdr ? hdr_warp_program
				: (use_picture ? picture_warp_program : warp_program);
		uniforms_ptr = use_hdr ? &hdr_warp_uniforms
				: (use_picture ? &picture_warp_uniforms : &warp_uniforms);
	}
	WarpUniforms &uniforms = *uniforms_ptr;
	glUseProgram(active_warp_program);
	if (rendered_color_transfer_type != pending_color_transfer_type) {
		const char *transfer_name = pending_color_transfer_type == 1 ? "PQ"
				: (pending_color_transfer_type == 2 ? "HLG" : "SDR");
		XR_LOG("Video transfer changed: %s; native %s warp program active",
				transfer_name, use_hdr ? "HDR" : "SDR");
		rendered_color_transfer_type = pending_color_transfer_type;
	}
	if (bezel_px() > 0) {
		glViewport(0, 0, output_width * 2, output_height);
		glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
		glClear(GL_COLOR_BUFFER_BIT);
	}
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(source_is_2d ? GL_TEXTURE_2D : GL_TEXTURE_EXTERNAL_OES,
			source_texture_id);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(GL_TEXTURE_2D, upsampling ? (refined_depth_texture ? refined_depth_texture : upsample_texture) : p_depth_texture_id);
	glActiveTexture(GL_TEXTURE2);
	glBindTexture(GL_TEXTURE_2D, offset_texture);
	if (use_hdr) {
		glActiveTexture(GL_TEXTURE3);
		glBindTexture(GL_TEXTURE_2D, hdr_lut_texture);
		glUniform1i(uniforms.color_transfer, pending_color_transfer_type);
	}
	if (use_crt) {
		// Normal: about 240 lines, like a TV. Fine: about 480, shallower and
		// with a fainter mask, like a PC monitor. Each line is a whole number
		// of source rows, so lines stay on the picture's own rows.
		const bool fine = pending_crt_mode == 2;
		const float rows = std::max(1.0f, (float)video_height * display_crop[3]);
		const float lines = rows / std::max(1.0f, std::round(rows / (fine ? 480.0f : 240.0f)));
		const float aspect = (float)video_width * display_crop[2] / rows;
		glUniform4f(uniforms.crt, lines, aspect, fine ? 0.65f : 0.45f, fine ? 0.5f : 0.8f);
	}
	if (use_hdr || use_picture || use_crt) {
		glUniform1f(uniforms.brightness, pending_brightness);
		glUniform1f(uniforms.contrast, pending_contrast);
		glUniform1f(uniforms.gamma, pending_gamma);
	}
	glUniformMatrix4fv(uniforms.texmatrix, 1, GL_FALSE, source_matrix);
	glUniform1f(uniforms.debug_solid, debug_solid_color ? 1.0f : 0.0f);
	glUniform1f(uniforms.occlusion, p_occluding ? 1.0f : 0.0f);
	glUniform1f(uniforms.convergence, p_convergence);
	glUniform1f(uniforms.disp_texels, p_separation * upsample_width);
	glUniform1f(uniforms.low_res_width, (float)upsample_width);
	glUniform1f(uniforms.frame_width, (float)video_width);
	glUniform1i(uniforms.stereo_mode, pending_stereo_mode);
	glUniform4fv(uniforms.screen_crop, 1, display_crop);
	glUniform4f(uniforms.screen_key, display_key.r, display_key.g, display_key.b, display_key.a);
	glUniform1i(uniforms.depth_process_stage, p_depth_process_stage);

	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(1);

	// Single draw call per eye into its half of the double-wide swapchain:
	// this replaces Godot's two full-res eye SubViewports.
	// A retained 2D colour/depth-sync frame has its own identity. Do not
	// mislabel it with the live external texture's most recent PTS.
	const int64_t sampled_pts = trace_native_frame(6, source_is_2d ? 0 : -1);
	for (int eye = 0; eye < 2; eye++) {
		glViewport(eye * output_width + BEZEL_RESERVE, BEZEL_RESERVE, video_width, video_height);
		float disparity = (eye == 0) ? p_separation : -p_separation;
		glUniform1f(uniforms.disparity, disparity);
		glUniform1f(uniforms.eye_index, (float)eye);
		glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
	}
	const GLuint overlay_draw_texture = overlay_source_texture != 0 ? overlay_source_texture
			: (overlay_has_content ? overlay_texture : 0);
	if (overlay_visible && overlay_draw_texture != 0) {
		// Regions are in the uploaded (bottom-up) layout; a top-down source
		// has the same rows mirrored.
		const bool top_down = overlay_source_texture != 0 && overlay_source_top_down;
		auto overlay_region = [top_down](GLint location, float x, float y, float w, float h) {
			if (top_down) glUniform4f(location, x, 1.0f - y, w, -h);
			else glUniform4f(location, x, y, w, h);
		};
		glUseProgram(overlay_program);
		glActiveTexture(GL_TEXTURE0);
		glBindTexture(GL_TEXTURE_2D, overlay_draw_texture);
		glEnable(GL_BLEND);
		glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
		const GLint region = glGetUniformLocation(overlay_program, "u_region");
		const int margin = std::max(1, (int)(video_width * 0.02f));
		const int stats_w = std::max(1, (int)(video_width * 0.30f));
		const int stats_h = std::max(1, (int)(stats_w * 512.0f / 768.0f));
		const int message_w = std::max(1, (int)(video_width * 0.55f));
		const int message_pixels = overlay_message_height.load(std::memory_order_relaxed);
		const int message_h = std::max(1, (int)(message_w * (float)message_pixels / 1100.0f));
		for (int eye = 0; eye < 2; eye++) {
			// The shared atlas is flipped before upload. Keep stats top-left;
			// draw its notification strip at the centre of the same eye image.
			overlay_region(region, 0.0f, 448.0f / OVERLAY_HEIGHT, 768.0f / OVERLAY_WIDTH, 512.0f / OVERLAY_HEIGHT);
			const int left = eye * output_width + BEZEL_RESERVE;
			glViewport(left + margin, BEZEL_RESERVE + video_height - margin - stats_h, stats_w, stats_h);
			glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
			if (message_pixels > 0) {
				overlay_region(region, 0.0f, (4.0f + (440.0f - message_pixels) * 0.5f) / OVERLAY_HEIGHT, 1.0f, (float)message_pixels / OVERLAY_HEIGHT);
				glViewport(left + (video_width - message_w) / 2, BEZEL_RESERVE + (video_height - message_h) / 2, message_w, message_h);
				glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
			}
		}
		glDisable(GL_BLEND);
	}
	if (ambient_sample_requested.exchange(false, std::memory_order_acq_rel) &&
			!issue_ambient_sample()) {
		// Both readback buffers are still in flight. Retain one coalesced request
		// and retry after a later frame frees a slot.
		ambient_sample_requested.store(true, std::memory_order_release);
	}
	const auto t_draw_done = std::chrono::steady_clock::now();

	glBindFramebuffer(GL_FRAMEBUFFER, 0);
	XrSwapchainImageReleaseInfo release_info = { XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO };
	const XrResult release_result = pfn_xrReleaseSwapchainImage(swapchain, &release_info);
	if (XR_SUCCEEDED(release_result)) frame_timing_copied_pts.store(sampled_pts);
	ever_rendered = true;
	const auto t_frame_end = std::chrono::steady_clock::now();

	xr_timing_sum_fence_ambient_ms += ms_between(t_frame_start, t_fence_ambient_done);
	if (did_depth_work) {
		xr_timing_sum_depth_ms += ms_between(t_fence_ambient_done, t_depth_done);
		++xr_timing_depth_count;
	}
	xr_timing_sum_acquire_wait_ms += ms_between(t_depth_done, t_acquire_wait_done);
	xr_timing_sum_draw_ms += ms_between(t_acquire_wait_done, t_draw_done);
	xr_timing_sum_release_ms += ms_between(t_draw_done, t_frame_end);
	xr_timing_sum_total_ms += ms_between(t_frame_start, t_frame_end);
	++xr_timing_count;
}

// Just caches the frame's params; _on_pre_render() does the actual GL work
// once Godot has begun that frame, and _get_composition_layer() builds the
// XrCompositionLayerQuads from these same pose params on demand.
void NightfallXrRenderer::submit_frame(bool p_new_frame, uint32_t p_oes_texture_id, uint32_t p_depth_texture_id,
		uint32_t p_depth_guide_texture_id, PackedFloat32Array p_tex_matrix, float p_distance,
		float p_quad_width, bool p_head_locked, float p_separation, bool p_eye_swap,
		bool p_passthrough, uint64_t p_oes_fence, int p_stereo_mode, uint64_t p_depth_revision,
		int p_color_transfer_type, float p_convergence, float p_brightness,
		float p_contrast, float p_gamma, int p_depth_process_stage) {
	pending_new_frame = p_new_frame;
	pending_oes_texture_id = p_oes_texture_id;
	pending_depth_texture_id = p_depth_texture_id;
	pending_depth_guide_texture_id = p_depth_guide_texture_id;
	int n = p_tex_matrix.size() < 16 ? p_tex_matrix.size() : 16;
	for (int i = 0; i < n; i++) {
		pending_tex_matrix[i] = p_tex_matrix[i];
	}
	pending_distance = p_distance;
	pending_quad_width = p_quad_width;
	pending_head_locked = p_head_locked;
	pending_separation = p_separation;
	pending_convergence = std::fmin(std::fmax(p_convergence, 0.0f), 1.0f);
	pending_eye_swap = p_eye_swap;
	pending_passthrough = p_passthrough;
	pending_stereo_mode = p_stereo_mode;
	pending_color_transfer_type = (p_color_transfer_type == 1 || p_color_transfer_type == 2)
			? p_color_transfer_type : 0;
	pending_brightness = std::fmin(std::fmax(p_brightness, -1.0f), 1.0f);
	pending_contrast = std::fmin(std::fmax(p_contrast, 0.01f), 4.0f);
	pending_gamma = std::fmin(std::fmax(p_gamma, 0.01f), 4.0f);
	// Stage 6 is Full with hardware-linear conversion; stage 7 is the
	// conservative 2x2 depth-gated guided-linear experiment.
	pending_depth_process_stage = std::min(std::max(p_depth_process_stage, 0), 7);
	pending_depth_revision = p_depth_revision;
	if (pending_oes_fence != 0) {
		// submit_frame() runs on the script thread, where no GL context is
		// guaranteed current. Retire replaced fences later from our EGL context.
		superseded_oes_fences.push_back(pending_oes_fence);
	}
	pending_oes_fence = p_oes_fence;
}

void NightfallXrRenderer::set_debug_solid_color(bool p_enabled) {
	debug_solid_color = p_enabled;
}

// _on_pre_render() is a dead letter for a normally-instantiated GDExtension:
// Godot only calls it for wrappers in registered_extension_wrappers
// (openxr_api.cpp: `for (wrapper : registered_extension_wrappers) wrapper->on_pre_render();`),
// a list populated exclusively by register_extension_wrapper() -- which has
// a hard guard against registering once the XrInstance exists (it always
// does by the time _ready() runs). composition_layer_providers (what
// register_provider() actually registers with, via register_composition_layer_provider())
// is a completely separate list, iterated only by end_frame()'s layer
// collection. So _get_composition_layer_count() -- confirmed reliably called
// every frame -- is where the actual render has to happen instead.
void NightfallXrRenderer::_on_pre_render() {
}

void NightfallXrRenderer::maybe_render_pending_frame() {
	if (!pending_new_frame) {
		return;
	}
	pending_new_frame = false;
	bool occluding = pending_depth_texture_id != 0 && pending_separation > 0.0f &&
			pending_depth_process_stage >= 4;

	// Query Godot's current context/surfaces fresh rather than reusing the
	// long-lived godot_context/godot_draw_surface/godot_read_surface members
	// -- those are only valid for the one immediate restore inside start().
	// Godot recreates its EGLSurface (though not its EGLContext, preserved
	// via setPreserveEGLContextOnPause(true)) on ordinary pause/resume-style
	// transitions a Quest headset can trigger mid-session; restoring to a
	// stale cached surface produces EGL_BAD_SURFACE on Godot's next
	// eglSwapBuffers.
	EGLContext restore_context = eglGetCurrentContext();
	EGLSurface restore_draw = eglGetCurrentSurface(EGL_DRAW);
	EGLSurface restore_read = eglGetCurrentSurface(EGL_READ);
	if (restore_context == EGL_NO_CONTEXT) {
		// Not called from inside Godot's own frame with its context current
		// (shouldn't normally happen -- we're only ever called from
		// _get_composition_layer_count()) -- skip rather than leave our own
		// context current with nothing valid to hand back.
		XR_LOGE("maybe_render_pending_frame: no current EGL context to restore, skipping render");
		return;
	}
	if (restore_draw != last_seen_draw_surface || restore_read != last_seen_read_surface) {
	#ifdef NIGHTFALL_DEBUG
		XR_LOG("DEBUG Godot's EGL surface changed: draw %p -> %p, read %p -> %p",
				(void *)last_seen_draw_surface, (void *)restore_draw,
				(void *)last_seen_read_surface, (void *)restore_read);
	#endif
		last_seen_draw_surface = restore_draw;
		last_seen_read_surface = restore_read;
	}

	// Switch to our context for the warp draw, then hand Godot's
	// context/surfaces straight back so its own subsequent GL calls this
	// frame (and every future call into us) keep working. See init_egl()'s
	// comment for why this matters.
	// Opt-in last handoff experiment: SurfaceTexture is attached to Godot's
	// context, so a pending update MUST run before switching away from it.
	Dictionary latched;
	if (frame_latch_enabled.load()) latched=latch_frame_source();
	const auto t_egl_in_start = std::chrono::steady_clock::now();
	if (!eglMakeCurrent(egl_display, egl_pbuffer, egl_pbuffer, egl_context)) {
		// A pre-switch latch transferred fence ownership even if the EGL
		// switch fails. Retain it for retry/normal teardown, never leak it.
		const uint64_t fence=static_cast<int64_t>(latched.get("fence",0));
		if (fence) {
			if (pending_oes_fence) glDeleteSync(reinterpret_cast<GLsync>(pending_oes_fence));
			pending_oes_fence=fence;
		}
		XR_LOGE("maybe_render_pending_frame: activating native EGL context failed: %d", eglGetError());
		return;
	}
	const auto t_egl_in_end = std::chrono::steady_clock::now();
	for (uint64_t fence : superseded_oes_fences) {
		glDeleteSync(reinterpret_cast<GLsync>(fence));
	}
	superseded_oes_fences.clear();
	// A decoder update can land after GDScript submitted its early-frame
	// parameters. Consume its matching transform/fence immediately before the
	// native draw, without invoking GDScript or touching the scene tree here.
	const Dictionary latest=latched.has("matrix") ? latched : latest_frame_source();
	// A zero requested guide intentionally disables local guidance (Meteor
	// depth has already been refined). Never revive an old local AI guide.
	if (pending_depth_guide_texture_id != 0 && latest.has("depth_guide_texture_id")) pending_depth_guide_texture_id=static_cast<int64_t>(latest["depth_guide_texture_id"]);
	if (latest.has("color_transfer_type")) pending_color_transfer_type=static_cast<int64_t>(latest["color_transfer_type"]);
	if (latest.has("matrix")) {
		const PackedFloat32Array matrix=latest["matrix"];
		if (matrix.size()==16) memcpy(pending_tex_matrix,matrix.ptr(),16*sizeof(float));
		const uint64_t fence=static_cast<int64_t>(latest.get("fence",0));
		if (fence) {
			// The newer fence covers prior writes on the same producer context.
			if (pending_oes_fence) glDeleteSync(reinterpret_cast<GLsync>(pending_oes_fence));
			pending_oes_fence=fence;
		}
	}
	float crop[4];
	{
		std::lock_guard<std::mutex> lock(secondary_mutex);
		memcpy(crop, primary_crop, sizeof(crop));
	}
	float primary_matrix[16];
	crop_tex_matrix(pending_tex_matrix, crop, primary_matrix);
	render_video_frame(pending_oes_texture_id, pending_depth_texture_id, pending_depth_guide_texture_id,
			primary_matrix, pending_separation, pending_convergence, occluding,
			pending_depth_process_stage);
	render_secondary_screens(pending_oes_texture_id, pending_tex_matrix);
	const auto t_egl_out_start = std::chrono::steady_clock::now();
	if (!eglMakeCurrent(egl_display, restore_draw, restore_read, restore_context)) {
		XR_LOGE("maybe_render_pending_frame: restoring Godot's EGL context/surface failed: %d", eglGetError());
	}
	const auto t_egl_out_end = std::chrono::steady_clock::now();
	xr_timing_sum_egl_in_ms += ms_between(t_egl_in_start, t_egl_in_end);
	xr_timing_sum_egl_out_ms += ms_between(t_egl_out_start, t_egl_out_end);
	if (xr_timing_count >= 120) {
		double n = (double)xr_timing_count;
		XR_LOG("Native render timing avg over %d frames: total=%.3fms egl_in=%.3fms "
				"fence/ambient=%.3fms depth=%.3fms(n=%d) depth_gpu=%.3fms(n=%d) grid=%dx%d "
				"acquire/wait=%.3fms draw=%.3fms release=%.3fms egl_out=%.3fms",
				xr_timing_count,
				(xr_timing_sum_total_ms + xr_timing_sum_egl_in_ms + xr_timing_sum_egl_out_ms) / n,
				xr_timing_sum_egl_in_ms / n,
				xr_timing_sum_fence_ambient_ms / n,
				xr_timing_depth_count > 0 ? xr_timing_sum_depth_ms / xr_timing_depth_count : 0.0,
				xr_timing_depth_count,
				depth_gpu_count > 0 ? depth_gpu_sum_ms / depth_gpu_count : 0.0,
				depth_gpu_count,
				upsample_width, upsample_height,
				xr_timing_sum_acquire_wait_ms / n,
				xr_timing_sum_draw_ms / n,
				xr_timing_sum_release_ms / n,
				xr_timing_sum_egl_out_ms / n);
		xr_timing_sum_egl_in_ms = 0.0;
		xr_timing_sum_fence_ambient_ms = 0.0;
		xr_timing_sum_depth_ms = 0.0;
		xr_timing_sum_acquire_wait_ms = 0.0;
		xr_timing_sum_draw_ms = 0.0;
		xr_timing_sum_release_ms = 0.0;
		xr_timing_sum_egl_out_ms = 0.0;
		xr_timing_sum_total_ms = 0.0;
		xr_timing_count = 0;
		xr_timing_depth_count = 0;
		depth_gpu_sum_ms = 0.0;
		depth_gpu_count = 0;
	}
}

// Runs the destroy+rebuild that start() deferred, once resize_drain_frames_remaining
// (counted down in _get_composition_layer_count()) has given the compositor a
// few frames with zero layers -- nothing outstanding against the old
// swapchain -- before it's destroyed. Same threading assumptions as the
// synchronous path it replaces: _get_composition_layer_count() runs on
// Godot's render thread with Godot's own EGL context current (see
// init_egl()'s comment), which is exactly what init_egl()/init_swapchain()/
// init_gl() need.
void NightfallXrRenderer::perform_pending_resize_rebuild() {
	pending_resize_requested = false;
	stop_stream();
	video_width = pending_resize_width;
	video_height = pending_resize_height;
	output_width = video_width + 2 * BEZEL_RESERVE;
	output_height = video_height + 2 * BEZEL_RESERVE;
	if (!init_egl() || !init_swapchain() || !init_gl()) {
		stop_stream();
		pending_resize_failed = true;
		XR_LOGE("nightfall-xr deferred resize rebuild failed at %dx%d", video_width, video_height);
		return;
	}
	eglMakeCurrent(egl_display, godot_draw_surface, godot_read_surface, godot_context);
	XR_LOG("nightfall-xr swapchain rebuilt after deferred resize, now %dx%d", video_width, video_height);
}

int32_t NightfallXrRenderer::_get_composition_layer_count() {
	// Preserve decoder/swapchain ownership during XR handover. No stale quad
	// may be submitted, and the frame counter must not age eye-query watchdogs.
	if (presentation_suspended.load()) return 0;
	if (pending_resize_requested) {
		if (resize_drain_frames_remaining > 0) {
			--resize_drain_frames_remaining;
			++layer_frame_counter;
			return 0;
		}
		perform_pending_resize_rebuild();
	}
	apply_pending_secondaries();
	maybe_render_pending_frame();
	if (ever_rendered) trace_native_frame(7, frame_timing_copied_pts.load());
	++layer_frame_counter;
	int32_t count = ever_rendered ? 2 : 0;
	if (ever_rendered) {
		for (const SecondaryScreen &screen : secondaries) {
			count += screen.rendered ? 1 : 0;
		}
	}
	#ifdef NIGHTFALL_DEBUG
	static int calls = 0;
	++calls;
	if (calls <= 10) {
		XR_LOG("DEBUG _get_composition_layer_count FIRST calls=%d ever_rendered=%d count=%d pending_new_frame=%d", calls, ever_rendered, count, pending_new_frame);
	}
	if (calls % 180 == 0) {
		XR_LOG("DEBUG _get_composition_layer_count calls=%d ever_rendered=%d count=%d", calls, ever_rendered, count);
	}
	#endif
	return count;
}

uint64_t NightfallXrRenderer::_get_composition_layer(int32_t p_index) {
	if (presentation_suspended.load()) return 0;
	// Fetch fresh rather than using the xr_space member cached once in
	// register_provider(): Godot's play space is created lazily, INSIDE its
	// own per-frame OpenXRAPI::process() (gated by play_space_is_dirty,
	// true by default), a distinct and LATER point in the lifecycle than
	// instance/session creation -- unlike those, it is very likely still
	// XR_NULL_HANDLE at _ready() time, when register_provider() runs. A quad
	// referencing a null space submits without error but is never actually
	// visible -- exactly this bug's symptom.
	Ref<OpenXRAPIExtension> api = get_openxr_api();
	XrSpace space = api.is_valid() ? (XrSpace)api->get_play_space() : xr_space;
	#ifdef NIGHTFALL_DEBUG
	static XrSpace last_logged_space = (XrSpace)0xdeadbeef; // never a real handle
	if (space != last_logged_space) {
		XR_LOG("DEBUG play space %s -> %p", last_logged_space == (XrSpace)0xdeadbeef ? "(first)" : "changed", (void *)space);
		last_logged_space = space;
	}
	#endif

	if (p_index < 2) {
		int eye = p_index;
		eye_last_queried_frame[eye] = layer_frame_counter;
		int half = pending_eye_swap ? (1 - eye) : eye;

		XrSwapchainSubImage sub_image{};
		sub_image.swapchain = swapchain;
		// The video and the bezel around it, out of the reserved border.
		const int bezel = bezel_px();
		sub_image.imageRect.offset.x = half * output_width + BEZEL_RESERVE - bezel;
		sub_image.imageRect.offset.y = BEZEL_RESERVE - bezel;
		sub_image.imageRect.extent.width = video_width + 2 * bezel;
		sub_image.imageRect.extent.height = video_height + 2 * bezel;
		const float bezel_grow_x = (float)(video_width + 2 * bezel) / (float)video_width;
		const float bezel_grow_y = (float)(video_height + 2 * bezel) / (float)video_height;
		sub_image.imageArrayIndex = 0;

		Transform3D xf = pending_transform;
		XRServer *xr_server = XRServer::get_singleton();
		if (xr_server != nullptr) {
			xf = xr_server->get_reference_frame().inverse() * xf;
		}
		Quaternion q(xf.basis.orthonormalized());
		if (q.length_squared() < 0.000001f) {
			q = Quaternion();
		}
		XrPosef pose{};
		pose.orientation = { (float)q.x, (float)q.y, (float)q.z, (float)q.w };
		pose.position = { (float)xf.origin.x, (float)xf.origin.y, (float)xf.origin.z };

		const void *layer_next = nullptr;
		if (compositor_sharpening_supported && pending_compositor_sharpening > 0) {
			XrCompositionLayerSettingsFB *settings = &compositor_settings[eye];
			memset(settings, 0, sizeof(*settings));
			settings->type = XR_TYPE_COMPOSITION_LAYER_SETTINGS_FB;
			settings->layerFlags = pending_compositor_sharpening == 2
					? XR_COMPOSITION_LAYER_SETTINGS_QUALITY_SHARPENING_BIT_FB
					: XR_COMPOSITION_LAYER_SETTINGS_NORMAL_SHARPENING_BIT_FB;
			layer_next = settings;
		}

		if (pending_curvature == SPHERE_CURVATURE && equirect_supported) {
			const float grow_x = bezel_grow_x;
			const float grow_y = bezel_grow_y;
			XrCompositionLayerEquirect2KHR *band = &equirect_layers[eye];
			fill_sphere_band(band, layer_next, eye == 0 ? XR_EYE_VISIBILITY_LEFT : XR_EYE_VISIBILITY_RIGHT,
					sub_image, space, pose, pending_radius, pending_central_angle * grow_x,
					pending_upper, pending_lower, grow_y);
			return (uint64_t)(void *)band;
		}

		if (pending_curvature > 0 && cylinder_supported) {
			XrCompositionLayerCylinderKHR *cylinder = &cylinder_layers[eye];
			memset(cylinder, 0, sizeof(*cylinder));
			cylinder->type = XR_TYPE_COMPOSITION_LAYER_CYLINDER_KHR;
			cylinder->next = layer_next;
			cylinder->layerFlags = display_key.a > 0.0 ? XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT | XR_COMPOSITION_LAYER_UNPREMULTIPLIED_ALPHA_BIT : 0;
		cylinder->eyeVisibility = eye == 0 ? XR_EYE_VISIBILITY_LEFT : XR_EYE_VISIBILITY_RIGHT;
			cylinder->subImage = sub_image;
			cylinder->space = space;
			cylinder->pose = pose;
			cylinder->radius = pending_radius;
			// The bezel adds pixels outside the video on both horizontal edges.
			// Expand the cylinder arc by the same ratio as the rendered image;
			// changing only aspectRatio stretches its height but leaves the
			// curved bezel squeezed into the video's original arc.
			cylinder->centralAngle = pending_central_angle * bezel_grow_x;
			const float layer_w = pending_width * bezel_grow_x;
			const float layer_h = pending_height * bezel_grow_y;
			cylinder->aspectRatio = layer_w / layer_h;
			return (uint64_t)(void *)cylinder;
		}

		XrCompositionLayerQuad *quad = &quad_layers[eye];
		memset(quad, 0, sizeof(*quad));
		quad->type = XR_TYPE_COMPOSITION_LAYER_QUAD;
		quad->next = layer_next;
		quad->layerFlags = display_key.a > 0.0 ? XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT | XR_COMPOSITION_LAYER_UNPREMULTIPLIED_ALPHA_BIT : 0;
		quad->eyeVisibility = eye == 0 ? XR_EYE_VISIBILITY_LEFT : XR_EYE_VISIBILITY_RIGHT;
		quad->subImage = sub_image;
		quad->space = space;
		quad->pose = pose;
		quad->size.width = pending_width * bezel_grow_x;
		quad->size.height = pending_height * bezel_grow_y;
		return (uint64_t)(void *)quad;
	}

	int remaining = p_index - 2;
	for (SecondaryScreen &screen : secondaries) {
		if (!screen.rendered) {
			continue;
		}
		if (remaining-- == 0) {
			return secondary_layer(screen, space);
		}
	}
	return 0;
}

int32_t NightfallXrRenderer::_get_composition_layer_order(int32_t p_index) {
	// Order 0 is Godot's own reserved default (the projection layer, even
	// though we run projectionless -- see openxr_api.cpp:2720's warning);
	// a layer returning 0 risks being overwritten by it. Matches main.gd's
	// old OpenXRCompositionLayerQuad convention (sort_order 1 for video).
	if (p_index < 2) {
		return pending_sort_order + p_index;
	}
	int remaining = p_index - 2;
	for (const SecondaryScreen &screen : secondaries) {
		if (screen.rendered && remaining-- == 0) {
			return screen.sort_order;
		}
	}
	return pending_sort_order;
}

void NightfallXrRenderer::set_primary_crop(PackedFloat32Array p_crop) {
	std::lock_guard<std::mutex> lock(secondary_mutex);
	if (p_crop.size() == 4 && p_crop[2] > 0.0f && p_crop[3] > 0.0f) {
		for (int i = 0; i < 4; i++) {
			primary_crop[i] = p_crop[i];
		}
	} else {
		primary_crop[0] = primary_crop[1] = 0.0f;
		primary_crop[2] = primary_crop[3] = 1.0f;
	}
}

void NightfallXrRenderer::set_secondary_screens(Array p_screens) {
	std::vector<SecondaryScreen> screens;
	for (int i = 0; i < p_screens.size(); i++) {
		Dictionary d = p_screens[i];
		SecondaryScreen screen;
		screen.transform = d.get("transform", Transform3D());
		screen.width = std::max(0.01f, (float)d.get("width", 1.0f));
		screen.height = std::max(0.01f, (float)d.get("height", 1.0f));
		screen.curvature = d.get("curvature", 0);
		screen.radius = std::max(0.01f, (float)d.get("radius", 1.0f));
		screen.central_angle = std::max(0.001f, (float)d.get("central_angle", 0.5f));
		screen.upper = d.get("upper", 0.0f);
		screen.lower = d.get("lower", 0.0f);
		screen.sort_order = d.get("sort_order", 1);
		Vector2i pixels = d.get("pixels", Vector2i());
		PackedFloat32Array crop = d.get("crop", PackedFloat32Array());
		PackedFloat32Array shown = d.get("display_crop", PackedFloat32Array());
		if (pixels.x <= 0 || pixels.y <= 0 || pixels.x > 8192 || pixels.y > 8192 || crop.size() != 4) {
			continue;
		}
		screen.pixel_width = pixels.x;
		screen.pixel_height = pixels.y;
		for (int k = 0; k < 4; k++) {
			screen.crop[k] = crop[k];
			if (shown.size()==4) screen.display_crop[k]=shown[k];
		}
		screens.push_back(screen);
	}
	std::lock_guard<std::mutex> lock(secondary_mutex);
	pending_secondaries = std::move(screens);
	pending_secondaries_changed = true;
}

int NightfallXrRenderer::get_secondary_screen_count() const {
	int count = 0;
	for (const SecondaryScreen &screen : secondaries) {
		count += screen.rendered ? 1 : 0;
	}
	return count;
}

// Runs on the render thread from _get_composition_layer_count(). Geometry and crops apply at
// once; swapchains are only made or retired when the screens or their pixel sizes change, under
// our own EGL context (see the SecondaryScreen comment in the header).
bool NightfallXrRenderer::apply_pending_secondaries() {
	if (retiring_frames_remaining > 0) {
		--retiring_frames_remaining;
	}
	bool have_update = false;
	std::vector<SecondaryScreen> wanted;
	{
		std::lock_guard<std::mutex> lock(secondary_mutex);
		if (pending_secondaries_changed && swapchain != XR_NULL_HANDLE) {
			wanted = pending_secondaries;
			pending_secondaries_changed = false;
			have_update = true;
		}
	}
	bool structural = false;
	if (have_update) {
		structural = wanted.size() != secondaries.size();
		for (size_t i = 0; !structural && i < wanted.size(); i++) {
			structural = secondaries[i].swapchain == XR_NULL_HANDLE ||
					secondaries[i].pixel_width != wanted[i].pixel_width ||
					secondaries[i].pixel_height != wanted[i].pixel_height;
		}
		if (!structural) {
			for (size_t i = 0; i < wanted.size(); i++) {
				SecondaryScreen &screen = secondaries[i];
				memcpy(screen.crop, wanted[i].crop, sizeof(screen.crop));
				memcpy(screen.display_crop, wanted[i].display_crop, sizeof(screen.display_crop));
				screen.transform = wanted[i].transform;
				screen.width = wanted[i].width;
				screen.height = wanted[i].height;
				screen.curvature = wanted[i].curvature;
				screen.radius = wanted[i].radius;
				screen.central_angle = wanted[i].central_angle;
				screen.upper = wanted[i].upper;
				screen.lower = wanted[i].lower;
				screen.sort_order = wanted[i].sort_order;
			}
		}
	}
	const bool retire_now = !retiring_secondaries.empty() && retiring_frames_remaining == 0;
	if (!structural && !retire_now) {
		return have_update;
	}
	EGLContext restore_context = eglGetCurrentContext();
	EGLSurface restore_draw = eglGetCurrentSurface(EGL_DRAW);
	EGLSurface restore_read = eglGetCurrentSurface(EGL_READ);
	if (restore_context == EGL_NO_CONTEXT || egl_context == EGL_NO_CONTEXT ||
			!eglMakeCurrent(egl_display, egl_pbuffer, egl_pbuffer, egl_context)) {
		if (structural) {
			std::lock_guard<std::mutex> lock(secondary_mutex);
			pending_secondaries_changed = true;
		}
		return false;
	}
	if (structural) {
		// Keep a screen's swapchain when the screen in its place has the same size; the rest
		// stop being submitted now and are destroyed a few frames later.
		std::vector<SecondaryScreen> next = wanted;
		for (size_t i = 0; i < next.size(); i++) {
			if (i < secondaries.size() && secondaries[i].swapchain != XR_NULL_HANDLE &&
					secondaries[i].pixel_width == next[i].pixel_width &&
					secondaries[i].pixel_height == next[i].pixel_height) {
				next[i].swapchain = secondaries[i].swapchain;
				next[i].images = secondaries[i].images;
				next[i].image_count = secondaries[i].image_count;
				next[i].rendered = secondaries[i].rendered;
				secondaries[i].swapchain = XR_NULL_HANDLE;
				secondaries[i].images = nullptr;
				secondaries[i].image_count = 0;
			} else if (!create_secondary_swapchain(next[i])) {
				XR_LOGE("nightfall-xr secondary screen %d (%dx%d): swapchain creation failed",
						(int)i, next[i].pixel_width, next[i].pixel_height);
			}
		}
		for (SecondaryScreen &old : secondaries) {
			if (old.swapchain != XR_NULL_HANDLE) {
				old.rendered = false;
				retiring_secondaries.push_back(old);
				old.swapchain = XR_NULL_HANDLE;
				old.images = nullptr;
				old.image_count = 0;
			}
		}
		if (!retiring_secondaries.empty()) {
			retiring_frames_remaining = RESIZE_DRAIN_FRAME_COUNT;
		}
		secondaries = std::move(next);
		XR_LOG("nightfall-xr %d secondary screen(s)", (int)secondaries.size());
	} else {
		destroy_retiring_secondaries(false);
	}
	eglMakeCurrent(egl_display, restore_draw, restore_read, restore_context);
	return true;
}

bool NightfallXrRenderer::create_secondary_swapchain(SecondaryScreen &p_screen) {
	XrSwapchainCreateInfo info = { XR_TYPE_SWAPCHAIN_CREATE_INFO };
	info.usageFlags = XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | XR_SWAPCHAIN_USAGE_SAMPLED_BIT;
	info.format = swapchain_format;
	info.sampleCount = 1;
	// A fixed 8-pixel border on each side, as the primary reserves for its bezel; with the bezel
	// off the video covers it.
	info.width = p_screen.pixel_width + 16;
	info.height = p_screen.pixel_height + 16;
	info.faceCount = 1;
	info.arraySize = 1;
	info.mipCount = 1;
	if (!check_xr(pfn_xrCreateSwapchain(xr_session, &info, &p_screen.swapchain), "xrCreateSwapchain (secondary)")) {
		p_screen.swapchain = XR_NULL_HANDLE;
		return false;
	}
	pfn_xrEnumerateSwapchainImages(p_screen.swapchain, 0, &p_screen.image_count, nullptr);
	p_screen.images = (XrSwapchainImageOpenGLESKHR *)calloc(p_screen.image_count, sizeof(XrSwapchainImageOpenGLESKHR));
	for (uint32_t i = 0; i < p_screen.image_count; i++) {
		p_screen.images[i].type = XR_TYPE_SWAPCHAIN_IMAGE_OPENGL_ES_KHR;
	}
	if (!check_xr(pfn_xrEnumerateSwapchainImages(p_screen.swapchain, p_screen.image_count, &p_screen.image_count,
						  (XrSwapchainImageBaseHeader *)p_screen.images),
				"enumerate secondary swapchain images")) {
		destroy_secondary_swapchain(p_screen);
		return false;
	}
	p_screen.rendered = false;
	return true;
}

void NightfallXrRenderer::destroy_secondary_swapchain(SecondaryScreen &p_screen) {
	if (p_screen.swapchain != XR_NULL_HANDLE) {
		pfn_xrDestroySwapchain(p_screen.swapchain);
		p_screen.swapchain = XR_NULL_HANDLE;
	}
	if (p_screen.images != nullptr) {
		::free(p_screen.images);
		p_screen.images = nullptr;
	}
	p_screen.image_count = 0;
	p_screen.rendered = false;
}

// Our EGL context must be current.
void NightfallXrRenderer::destroy_retiring_secondaries(bool p_all) {
	(void)p_all;
	for (SecondaryScreen &screen : retiring_secondaries) {
		destroy_secondary_swapchain(screen);
	}
	retiring_secondaries.clear();
	retiring_frames_remaining = 0;
}

// One mono draw per screen, straight from the decoder's texture with that screen's crop. Uses
// the primary's program family (plain, Picture or HDR) with depth and stereo off, so grading and
// tonemapping match the primary. Our EGL context is current and the OES fence already waited on.
void NightfallXrRenderer::render_secondary_screens(uint32_t p_oes_texture_id, const float *p_tex_matrix) {
	if (secondaries.empty() || p_oes_texture_id == 0) {
		return;
	}
	const bool use_hdr = pending_color_transfer_type == 1 || pending_color_transfer_type == 2;
	const bool use_picture = std::fabs(pending_brightness) > 0.0001f ||
			std::fabs(pending_contrast - 1.0f) > 0.0001f ||
			std::fabs(pending_gamma - 1.0f) > 0.0001f;
	const GLuint program = use_hdr ? hdr_warp_program : (use_picture ? picture_warp_program : warp_program);
	WarpUniforms &uniforms = use_hdr ? hdr_warp_uniforms : (use_picture ? picture_warp_uniforms : warp_uniforms);
	if (program == 0) {
		return;
	}
	glUseProgram(program);
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_EXTERNAL_OES, p_oes_texture_id);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(GL_TEXTURE_2D, 0);
	glActiveTexture(GL_TEXTURE2);
	glBindTexture(GL_TEXTURE_2D, 0);
	if (use_hdr) {
		glActiveTexture(GL_TEXTURE3);
		glBindTexture(GL_TEXTURE_2D, hdr_lut_texture);
		glUniform1i(uniforms.color_transfer, pending_color_transfer_type);
	}
	if (use_hdr || use_picture) {
		glUniform1f(uniforms.brightness, pending_brightness);
		glUniform1f(uniforms.contrast, pending_contrast);
		glUniform1f(uniforms.gamma, pending_gamma);
	}
	glUniform1f(uniforms.debug_solid, debug_solid_color ? 1.0f : 0.0f);
	glUniform1f(uniforms.occlusion, 0.0f);
	glUniform1f(uniforms.convergence, 0.5f);
	glUniform1f(uniforms.disp_texels, 0.0f);
	glUniform1f(uniforms.low_res_width, 1.0f);
	glUniform1i(uniforms.stereo_mode, 0);
	glUniform1i(uniforms.depth_process_stage, 0);
	glUniform1f(uniforms.disparity, 0.0f);
	glUniform1f(uniforms.eye_index, 0.0f);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 16, VERTEX_DATA + 2);
	glEnableVertexAttribArray(1);
	glBindFramebuffer(GL_FRAMEBUFFER, warp_fbo);
	if (srgb_write_control) {
		glDisable(GL_FRAMEBUFFER_SRGB_EXT);
	}
	for (SecondaryScreen &screen : secondaries) {
		if (screen.swapchain == XR_NULL_HANDLE) {
			continue;
		}
		uint32_t image_index = 0;
		XrSwapchainImageAcquireInfo acquire_info = { XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO };
		if (!check_xr(pfn_xrAcquireSwapchainImage(screen.swapchain, &acquire_info, &image_index), "acquire secondary image")) {
			continue;
		}
		XrSwapchainImageWaitInfo wait_info = { XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO };
		wait_info.timeout = XR_INFINITE_DURATION;
		pfn_xrWaitSwapchainImage(screen.swapchain, &wait_info);
		glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, screen.images[image_index].image, 0);
		float matrix[16];
		crop_tex_matrix(p_tex_matrix, screen.crop, matrix);
		glUniform4fv(uniforms.screen_crop, 1, screen.display_crop);
		glUniform4f(uniforms.screen_key, display_key.r, display_key.g, display_key.b, display_key.a);
		glUniformMatrix4fv(uniforms.texmatrix, 1, GL_FALSE, matrix);
		glUniform1f(uniforms.frame_width, (float)screen.pixel_width);
		const int out_w = screen.pixel_width + 16, out_h = screen.pixel_height + 16;
		if (pending_bezel_enabled) {
			glViewport(0, 0, out_w, out_h);
			glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
			glClear(GL_COLOR_BUFFER_BIT);
			glViewport(8, 8, screen.pixel_width, screen.pixel_height);
		} else {
			glViewport(0, 0, out_w, out_h);
		}
		glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
		XrSwapchainImageReleaseInfo release_info = { XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO };
		pfn_xrReleaseSwapchainImage(screen.swapchain, &release_info);
		screen.rendered = true;
	}
	glBindFramebuffer(GL_FRAMEBUFFER, 0);
}

uint64_t NightfallXrRenderer::secondary_layer(SecondaryScreen &p_screen, XrSpace p_space) {
	Transform3D xf = p_screen.transform;
	XRServer *xr_server = XRServer::get_singleton();
	if (xr_server != nullptr) {
		xf = xr_server->get_reference_frame().inverse() * xf;
	}
	Quaternion q(xf.basis.orthonormalized());
	if (q.length_squared() < 0.000001f) {
		q = Quaternion();
	}
	XrPosef pose{};
	pose.orientation = { (float)q.x, (float)q.y, (float)q.z, (float)q.w };
	pose.position = { (float)xf.origin.x, (float)xf.origin.y, (float)xf.origin.z };

	XrSwapchainSubImage sub_image{};
	sub_image.swapchain = p_screen.swapchain;
	sub_image.imageRect.offset = { 0, 0 };
	sub_image.imageRect.extent = { p_screen.pixel_width + 16, p_screen.pixel_height + 16 };
	// The bezel adds pixels outside the video; grow the layer by the same ratio, as the primary does.
	const float grow_x = pending_bezel_enabled ? (float)(p_screen.pixel_width + 16) / (float)p_screen.pixel_width : 1.0f;
	const float grow_y = pending_bezel_enabled ? (float)(p_screen.pixel_height + 16) / (float)p_screen.pixel_height : 1.0f;
	const float layer_w = p_screen.width * grow_x;
	const float layer_h = p_screen.height * grow_y;
	sub_image.imageArrayIndex = 0;

	const void *layer_next = nullptr;
	if (compositor_sharpening_supported && pending_compositor_sharpening > 0) {
		memset(&p_screen.settings, 0, sizeof(p_screen.settings));
		p_screen.settings.type = XR_TYPE_COMPOSITION_LAYER_SETTINGS_FB;
		p_screen.settings.layerFlags = pending_compositor_sharpening == 2
				? XR_COMPOSITION_LAYER_SETTINGS_QUALITY_SHARPENING_BIT_FB
				: XR_COMPOSITION_LAYER_SETTINGS_NORMAL_SHARPENING_BIT_FB;
		layer_next = &p_screen.settings;
	}
	if (p_screen.curvature == SPHERE_CURVATURE && equirect_supported) {
		fill_sphere_band(&p_screen.equirect, layer_next, XR_EYE_VISIBILITY_BOTH, sub_image, p_space, pose,
				p_screen.radius, p_screen.central_angle * grow_x, p_screen.upper, p_screen.lower, grow_y);
		return (uint64_t)(void *)&p_screen.equirect;
	}
	if (p_screen.curvature > 0 && cylinder_supported) {
		XrCompositionLayerCylinderKHR *cylinder = &p_screen.cylinder;
		memset(cylinder, 0, sizeof(*cylinder));
		cylinder->type = XR_TYPE_COMPOSITION_LAYER_CYLINDER_KHR;
		cylinder->next = layer_next;
		cylinder->layerFlags = display_key.a > 0.0 ? XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT | XR_COMPOSITION_LAYER_UNPREMULTIPLIED_ALPHA_BIT : 0;
		cylinder->eyeVisibility = XR_EYE_VISIBILITY_BOTH;
		cylinder->subImage = sub_image;
		cylinder->space = p_space;
		cylinder->pose = pose;
		cylinder->radius = p_screen.radius;
		cylinder->centralAngle = p_screen.central_angle * grow_x;
		cylinder->aspectRatio = layer_w / layer_h;
		return (uint64_t)(void *)cylinder;
	}
	XrCompositionLayerQuad *quad = &p_screen.quad;
	memset(quad, 0, sizeof(*quad));
	quad->type = XR_TYPE_COMPOSITION_LAYER_QUAD;
	quad->next = layer_next;
	quad->layerFlags = display_key.a > 0.0 ? XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT | XR_COMPOSITION_LAYER_UNPREMULTIPLIED_ALPHA_BIT : 0;
		quad->eyeVisibility = XR_EYE_VISIBILITY_BOTH;
	quad->subImage = sub_image;
	quad->space = p_space;
	quad->pose = pose;
	quad->size.width = layer_w;
	quad->size.height = layer_h;
	return (uint64_t)(void *)quad;
}


void NightfallXrRenderer::upload_overlay(PackedByteArray p_pixels, int p_width, int p_height) {
	if (overlay_texture == 0 || p_width != OVERLAY_WIDTH || p_height != OVERLAY_HEIGHT) {
		return;
	}
	// GDScript-callable directly, so (unlike maybe_render_pending_frame(),
	// only ever called from inside our own end_frame() callback) this can
	// run with Godot's context current -- same save/restore is needed here,
	// queried fresh rather than cached; see maybe_render_pending_frame()'s
	// comment for why.
	EGLContext restore_context = eglGetCurrentContext();
	EGLSurface restore_draw = eglGetCurrentSurface(EGL_DRAW);
	EGLSurface restore_read = eglGetCurrentSurface(EGL_READ);
	if (restore_context == EGL_NO_CONTEXT) {
		XR_LOGE("upload_overlay: no current EGL context to restore, skipping");
		return;
	}
	if (!eglMakeCurrent(egl_display, egl_pbuffer, egl_pbuffer, egl_context)) {
		XR_LOGE("upload_overlay: activating native EGL context failed: %d", eglGetError());
		return;
	}

	glBindTexture(GL_TEXTURE_2D, overlay_texture);
	glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, p_width, p_height, GL_RGBA, GL_UNSIGNED_BYTE, p_pixels.ptr());
	glBindTexture(GL_TEXTURE_2D, 0);
	if (!overlay_has_content) {
		XR_LOG("In-screen performance statistics texture uploaded");
	}
	overlay_has_content = true;

	if (!eglMakeCurrent(egl_display, restore_draw, restore_read, restore_context)) {
		XR_LOGE("upload_overlay: restoring Godot's EGL context/surface failed: %d", eglGetError());
	}
}

void NightfallXrRenderer::set_overlay_message_height(int p_height) {
	overlay_message_height.store(std::clamp(p_height, 0, 440), std::memory_order_relaxed);
}

void NightfallXrRenderer::set_overlay_source(int64_t p_texture_id, bool p_top_down) {
	if (overlay_source_texture != (GLuint)p_texture_id) {
		XR_LOG("In-screen statistics sampled from Godot texture %d", (int)p_texture_id);
	}
	overlay_source_texture = (GLuint)p_texture_id;
	overlay_source_top_down = p_top_down;
}

void NightfallXrRenderer::set_overlay_visible(bool p_visible) {
	overlay_visible = p_visible;
}

float NightfallXrRenderer::get_warp_gpu_ms() {
	// GPU timer queries were dropped from this port (debug/tuning feature in
	// the reference, not required for the double-wide-swapchain fps win);
	// main.gd's existing stats overlay already measures app fps.
	return 0.0f;
}

void NightfallXrRenderer::set_crt_mode(int p_mode) {
	const int mode = p_mode == 2 ? 2 : (p_mode == 1 ? 1 : 0);
	if (mode != pending_crt_mode) {
		pending_crt_mode = mode;
		XR_LOG("Native CRT filter: %s", mode == 2 ? "fine" : (mode == 1 ? "normal" : "off"));
	}
}

void NightfallXrRenderer::set_screen_options(PackedFloat32Array p_crop, Color p_key) {

	if (p_crop.size()==4 && p_crop[2]>0 && p_crop[3]>0) for (int i=0;i<4;i++) display_crop[i]=p_crop[i];
	display_key=p_key;
}

#endif // __ANDROID__
