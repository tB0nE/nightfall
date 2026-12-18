#pragma once
#include "pcvr_meteor_controllers.h"
#include <algorithm>

// Hand tracking for PC VR (docs/plans/active/pcvr-hand-tracking.md). No
// OpenXR dependency: the headset, the PC bridge and the tests share it.
//
// Joints follow XR_EXT_hand_tracking's order: palm 0, wrist 1, thumb 2-5,
// index 6-10, middle 11-15, ring 16-20, little 21-25. Each is position xyz
// and orientation xyzw in the shared STAGE space: -Z along the bone towards
// the fingertip, +Y out of the back of the hand.
constexpr size_t METEOR_HAND_JOINTS = 26;
constexpr size_t METEOR_HAND_PALM = 0;

namespace meteor_hand {
struct Quat { float x = 0, y = 0, z = 0, w = 1; };
struct Vec3 { float x = 0, y = 0, z = 0; };

inline Quat mul(const Quat &a, const Quat &b) {
    return {a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
            a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
            a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
            a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z};
}
inline Vec3 rotate(const Quat &q, const Vec3 &v) {
    const Vec3 u{q.x, q.y, q.z};
    const Vec3 t{2*(u.y*v.z - u.z*v.y), 2*(u.z*v.x - u.x*v.z), 2*(u.x*v.y - u.y*v.x)};
    return {v.x + q.w*t.x + (u.y*t.z - u.z*t.y),
            v.y + q.w*t.y + (u.z*t.x - u.x*t.z),
            v.z + q.w*t.z + (u.x*t.y - u.y*t.x)};
}
inline Quat normalized(Quat q) {
    const float n = std::sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
    if (!(n > 1e-6f) || !std::isfinite(n)) return {};
    return {q.x/n, q.y/n, q.z/n, q.w/n};
}
inline Quat quat_of(const float *pose) { return {pose[3], pose[4], pose[5], pose[6]}; }

// OpenXR's grip pose from the palm joint. Grip: +X normal to the palm (away
// from the palm on the left hand, into it on the right), -Z through the curled
// fingers from little finger to thumb, +Y = Z x X. In the palm joint's frame
// that is X = -Y / +Y, Y = +Z, Z = -X / +X (left / right): a fixed rotation,
// 120 degrees about (1,1,1) for the right hand. The fist's centre is a little
// in front of the palm.
inline std::array<float, 7> grip_from_palm(const float palm[7], unsigned hand) {
    static const Quat local[2] = {{0.5f, -0.5f, -0.5f, 0.5f}, {0.5f, 0.5f, 0.5f, 0.5f}};
    const Quat p = normalized(quat_of(palm));
    const Quat g = normalized(mul(p, local[hand ? 1 : 0]));
    const Vec3 offset = rotate(p, {0, -0.02f, 0});
    return {palm[0] + offset.x, palm[1] + offset.y, palm[2] + offset.z, g.x, g.y, g.z, g.w};
}

// Fills a controller sample from a tracked hand when its controller isn't
// tracked, so games see the hand as a controller: grip from the palm, aim
// from the runtime's hand aim, index pinch as the trigger, middle pinch as the
// grip. Matches MeteorControllerWire::valid().
inline bool emulate_controller(MeteorControllerState &out, unsigned hand, const float palm[7],
                               const float *aim, float pinch_index, float pinch_middle, bool analog) {
    if (!palm) return false;
    for (int i = 0; i < 7; ++i) if (!std::isfinite(palm[i])) return false;
    MeteorControllerState s;
    const auto grip = grip_from_palm(palm, hand);
    std::copy(grip.begin(), grip.end(), s.poses.begin());
    s.flags = 1;
    if (aim) {
        bool finite = true;
        for (int i = 0; i < 7; ++i) finite = finite && std::isfinite(aim[i]);
        const Quat q = normalized(quat_of(aim)); // aim is null when the runtime has no valid aim.
        if (finite) {
            const float values[7] = {aim[0], aim[1], aim[2], q.x, q.y, q.z, q.w};
            std::copy(values, values + 7, s.poses.begin() + 7);
            s.flags |= 2;
        }
    }
    if (analog) {
        auto unit = [](float v) { return std::isfinite(v) ? std::clamp(v, 0.f, 1.f) : 0.f; };
        s.flags |= 4;
        s.trigger = unit(pinch_index);
        s.squeeze = unit(pinch_middle);
        if (s.trigger > 0.1f) s.buttons |= 1u << 4; // Trigger touch: the index finger is on it.
    }
    out = s;
    return true;
}
} // namespace meteor_hand

struct MeteorHandState {
    // Bit 0 joints valid, bit 1 estimated from a held controller.
    uint32_t flags = 0;
    std::array<float, METEOR_HAND_JOINTS*7> joints = [] {
        std::array<float, METEOR_HAND_JOINTS*7> a{};
        for (size_t j = 0; j < METEOR_HAND_JOINTS; ++j) a[j*7 + 6] = 1;
        return a;
    }();
};
struct MeteorHandSample {
    uint64_t epoch = 0, sequence = 0, client_ns = 0;
    std::array<MeteorHandState, 2> hands;
};

// NFXK v1: the 32-byte header, then per hand flags (4), reserved zero (4) and
// 26 joints of 7 floats.
class MeteorHandWire {
    uint64_t epoch = 0, sequence = 0, last_ns = 0;
public:
    static constexpr size_t hand_size = 8 + METEOR_HAND_JOINTS*7*4;
    static constexpr size_t size = 32 + 2*hand_size;
    static bool valid(const MeteorHandSample &s) {
        if (!s.epoch || !s.client_ns) return false;
        for (const auto &hand : s.hands) {
            if (hand.flags > 3 || ((hand.flags & 2) && !(hand.flags & 1))) return false;
            for (size_t j = 0; j < METEOR_HAND_JOINTS; ++j) {
                const float *p = hand.joints.data() + j*7;
                float norm = 0;
                for (int i = 0; i < 7; ++i) if (!std::isfinite(p[i])) return false;
                for (int i = 3; i < 7; ++i) norm += p[i]*p[i];
                if (std::abs(norm - 1.f) > .001f) return false;
                for (int i = 0; i < 3; ++i) if (std::abs(p[i]) > 100) return false;
                if (!(hand.flags & 1) && (p[0] || p[1] || p[2] || p[6] != 1)) return false;
            }
        }
        return true;
    }
    static std::array<uint8_t, size> encode(const MeteorHandSample &s) {
        std::array<uint8_t, size> h{};
        std::memcpy(h.data(), "NFXK", 4); meteor_xr_put(h.data()+4, 1, 2); meteor_xr_put(h.data()+6, size, 2);
        meteor_xr_put(h.data()+8, s.epoch, 8); meteor_xr_put(h.data()+16, s.sequence, 8); meteor_xr_put(h.data()+24, s.client_ns, 8);
        for (size_t i = 0; i < 2; ++i) {
            uint8_t *p = h.data() + 32 + i*hand_size;
            meteor_xr_put(p, s.hands[i].flags, 4);
            for (size_t k = 0; k < s.hands[i].joints.size(); ++k) {
                uint32_t bits; std::memcpy(&bits, &s.hands[i].joints[k], 4); meteor_xr_put(p + 8 + k*4, bits, 4);
            }
        }
        return h;
    }
    bool accept(const std::array<uint8_t, size> &h, MeteorHandSample &out) {
        if (std::memcmp(h.data(), "NFXK", 4) || meteor_xr_le(h.data()+4, 2) != 1 || meteor_xr_le(h.data()+6, 2) != size) return false;
        MeteorHandSample s;
        s.epoch = meteor_xr_le(h.data()+8, 8); s.sequence = meteor_xr_le(h.data()+16, 8); s.client_ns = meteor_xr_le(h.data()+24, 8);
        if ((epoch && s.epoch != epoch) || s.sequence != sequence || sequence == UINT64_MAX || s.client_ns <= last_ns) return false;
        for (size_t i = 0; i < 2; ++i) {
            const uint8_t *p = h.data() + 32 + i*hand_size;
            s.hands[i].flags = uint32_t(meteor_xr_le(p, 4));
            if (meteor_xr_le(p+4, 4)) return false;
            for (size_t k = 0; k < s.hands[i].joints.size(); ++k) {
                uint32_t bits = uint32_t(meteor_xr_le(p + 8 + k*4, 4)); std::memcpy(&s.hands[i].joints[k], &bits, 4);
            }
        }
        if (!valid(s)) return false;
        epoch = s.epoch; ++sequence; last_ns = s.client_ns; out = s; return true;
    }
};
