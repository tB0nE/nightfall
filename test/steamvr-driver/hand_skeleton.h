#pragma once
// SteamVR hand skeleton from OpenXR hand joints (docs/plans/active/pcvr-hand-tracking.md).
// No OpenVR dependency, so the tests run anywhere; driver.cpp copies the bones
// into vr::VRBoneTransform_t.
#include "pcvr_meteor_hands.h"
#include <cmath>

namespace meteor_skeleton {
using meteor_hand::Quat;
using meteor_hand::Vec3;
using meteor_hand::mul;
using meteor_hand::rotate;

// SteamVR's hand: root, wrist, thumb 0-3, then index, middle, ring and pinky
// 0-4, then one aux bone per finger. Bones 1-25 match OpenXR joints 1-25.
constexpr int BONES = 31;
constexpr int AUX = 26;

struct Pose { Vec3 p; Quat q; };

inline Quat conjugate(const Quat &q) { return {-q.x, -q.y, -q.z, q.w}; }
inline Pose compose(const Pose &a, const Pose &b) {
    const Vec3 r = rotate(a.q, b.p);
    return {{a.p.x + r.x, a.p.y + r.y, a.p.z + r.z}, meteor_hand::normalized(mul(a.q, b.q))};
}
inline Pose inverse(const Pose &a) {
    const Quat c = conjugate(a.q);
    const Vec3 r = rotate(c, a.p);
    return {{-r.x, -r.y, -r.z}, c};
}
inline Pose pose_of(const float *p) { return {{p[0], p[1], p[2]}, meteor_hand::normalized(meteor_hand::quat_of(p))}; }
inline Quat axis_angle(float x, float y, float z, float angle) {
    const float s = std::sin(angle / 2);
    return {x * s, y * s, z * s, std::cos(angle / 2)};
}

// OpenXR to SteamVR bone axes, as Monado's SteamVR driver, ALVR and xrizer
// (src/input/skeletal.rs) do it.
inline Pose to_steamvr(const Pose &in, unsigned hand) {
    Pose out{{in.p.z, in.p.y, -in.p.x}, {in.q.z, in.q.y, -in.q.x, in.q.w}};
    if (hand == 0) { out.p.x = -out.p.x; out.p.y = -out.p.y; out.q.x = -out.q.x; out.q.y = -out.q.y; }
    return out;
}

// joints: 26 OpenXR joints (pcvr_meteor_hands.h), in the same space as raw,
// the controller's SteamVR pose. bones: parent-relative, as
// IVRDriverInput::UpdateSkeletonComponent takes them.
inline void bones_from_joints(const float joints[METEOR_HAND_JOINTS * 7], const Pose &raw, unsigned hand, Pose bones[BONES]) {
    const float half_pi = 1.57079632679f, pi = 3.14159265359f;
    const Pose to_raw = inverse(raw);
    Pose j[METEOR_HAND_JOINTS];
    for (size_t k = 0; k < METEOR_HAND_JOINTS; ++k) j[k] = compose(to_raw, pose_of(joints + k * 7));
    const int distal[5] = {4, 9, 14, 19, 24};
    for (int f = 0; f < 5; ++f) bones[AUX + f] = to_steamvr(j[distal[f]], hand);
    // The wrist turns into SteamVR's wrist frame before and after the fingers
    // are made relative to it (glam's extrinsic YZX: qz * qy).
    j[1].q = mul(j[1].q, mul(axis_angle(0, 0, 1, half_pi), axis_angle(0, 1, 0, -half_pi)));
    bones[0] = {};
    for (int finger = 0; finger < 5; ++finger) {
        const int first = finger == 0 ? 2 : 6 + (finger - 1) * 5, last = finger == 0 ? 5 : first + 4;
        for (int k = first; k <= last; ++k) bones[k] = to_steamvr(compose(inverse(j[k == first ? 1 : k - 1]), j[k]), hand);
    }
    const Quat after = hand == 0 ? mul(axis_angle(0, 0, 1, pi), axis_angle(0, 1, 0, half_pi)) : axis_angle(0, 1, 0, -half_pi);
    bones[1] = {j[1].p, meteor_hand::normalized(mul(j[1].q, after))};
}

// A hand holding a Touch controller, for when only controllers are tracked:
// the index curls with the trigger, the other fingers with the grip, the thumb
// rests on the face buttons when touching one. Joints in the OpenXR layout,
// placed from the grip pose. curls: thumb, index, middle, ring, little (0-1).
inline void estimated_joints(const float grip[7], unsigned hand, const float curls[5], float joints[METEOR_HAND_JOINTS * 7]) {
    const float side = hand == 0 ? -1.f : 1.f; // Right hand: +X is the little finger side.
    // The palm from the grip (inverse of meteor_hand::grip_from_palm).
    static const Quat local[2] = {{0.5f, -0.5f, -0.5f, 0.5f}, {0.5f, 0.5f, 0.5f, 0.5f}};
    const Pose g = pose_of(grip);
    const Quat palm_q = meteor_hand::normalized(mul(g.q, conjugate(local[hand ? 1 : 0])));
    const Vec3 off = rotate(palm_q, {0, -0.02f, 0});
    const Pose palm{{g.p.x - off.x, g.p.y - off.y, g.p.z - off.z}, palm_q};

    Pose local_joints[METEOR_HAND_JOINTS];
    local_joints[0] = {};
    local_joints[1] = {{0, 0, 0.045f}, {}};
    // Per finger: knuckle x, metacarpal base x, segment lengths, and the bend of
    // each joint at full curl.
    struct Finger { float knuckle_x, base_x, length[3]; };
    static const Finger fingers[4] = {
        {-0.024f, -0.012f, {0.040f, 0.024f, 0.022f}},
        {-0.006f, -0.004f, {0.044f, 0.028f, 0.024f}},
        { 0.011f,  0.005f, {0.041f, 0.027f, 0.023f}},
        { 0.027f,  0.013f, {0.033f, 0.020f, 0.021f}},
    };
    const float bend[3] = {1.4f, 1.65f, 1.05f};
    for (int f = 0; f < 4; ++f) {
        const int first = 6 + f * 5;
        const Vec3 base{fingers[f].base_x * side, 0, 0.035f}, knuckle{fingers[f].knuckle_x * side, 0, -0.045f};
        const Vec3 d{knuckle.x - base.x, knuckle.y - base.y, knuckle.z - base.z};
        const float yaw = std::atan2(-d.x, -d.z);
        Pose at{base, axis_angle(0, 1, 0, yaw)};
        local_joints[first] = at;
        at.p = knuckle;
        for (int s = 0; s < 3; ++s) {
            at.q = meteor_hand::normalized(mul(at.q, axis_angle(1, 0, 0, -bend[s] * curls[f + 1])));
            local_joints[first + 1 + s] = at;
            const Vec3 step = rotate(at.q, {0, 0, -fingers[f].length[s]});
            at.p = {at.p.x + step.x, at.p.y + step.y, at.p.z + step.z};
        }
        local_joints[first + 4] = at;
    }
    // Thumb: from the base of the palm towards the index side, curling across it.
    Pose at{{-0.02f * side, -0.012f, 0.03f}, mul(axis_angle(0, 1, 0, 0.75f * side), axis_angle(0, 0, 1, -0.6f * side))};
    const float thumb_length[4] = {0.038f, 0.032f, 0.026f, 0};
    for (int s = 0; s < 4; ++s) {
        if (s > 0) at.q = meteor_hand::normalized(mul(at.q, axis_angle(1, 0, 0, -0.7f * curls[0])));
        local_joints[2 + s] = at;
        const Vec3 step = rotate(at.q, {0, 0, -thumb_length[s]});
        at.p = {at.p.x + step.x, at.p.y + step.y, at.p.z + step.z};
    }
    for (size_t k = 0; k < METEOR_HAND_JOINTS; ++k) {
        const Pose w = compose(palm, local_joints[k]);
        const float v[7] = {w.p.x, w.p.y, w.p.z, w.q.x, w.q.y, w.q.z, w.q.w};
        std::copy(v, v + 7, joints + k * 7);
    }
}

// Finger curls from Touch inputs (driver.cpp's buttons: bit 0 A/X, 2 A/X touch,
// 3 stick touch, 4 trigger touch, 5 B/Y, 6 B/Y touch).
inline void curls_from_inputs(float trigger, float squeeze, uint32_t buttons, float out[5]) {
    const bool thumb = (buttons & ((1u << 0) | (1u << 2) | (1u << 3) | (1u << 5) | (1u << 6))) != 0;
    out[0] = thumb ? 0.6f : 0.1f;
    out[1] = std::max(trigger, (buttons & (1u << 4)) ? 0.35f : 0.f);
    out[2] = out[3] = out[4] = squeeze;
}

// The headset sends a hand's joints only when all 26 are valid, and Quest hand
// tracking drops them now and then: a joint it isn't sure of, or the hand out
// of the cameras' view. Keep the last tracked bones (relative to the
// controller, so the hand still moves) until new ones come. Only a controller
// in the hand poses the fingers from its buttons: a real Touch controller
// reports its stick (controller flags bit 3), a hand acting as one never does.
struct Hold {
    enum Source { Tracked, Held, Estimated };
    Pose bones[BONES]{};
    bool has_bones = false;
    Source next(bool tracked, bool controller_in_hand) {
        if (tracked) { has_bones = true; return Tracked; }
        if (controller_in_hand) { has_bones = false; return Estimated; }
        return has_bones ? Held : Estimated;
    }
};
} // namespace meteor_skeleton
