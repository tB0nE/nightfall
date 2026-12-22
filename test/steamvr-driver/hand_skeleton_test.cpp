// Builds and runs on Linux: test/run_native_unit_tests.sh.
#include "hand_skeleton.h"
#include <cassert>
#include <cstdio>

using namespace meteor_skeleton;

static bool near(float a, float b, float e = 1e-3f) { return std::abs(a - b) <= e; }
static float length(const Vec3 &v) { return std::sqrt(v.x * v.x + v.y * v.y + v.z * v.z); }
static float qnorm(const Quat &q) { return std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w); }

int main() {
    const float s = std::sqrt(0.5f);
    const float grips[2][7] = {{-0.2f, 1.1f, -0.3f, 0, 0, 0, 1}, {0.25f, 1.0f, -0.35f, 0, s, 0, s}};
    for (unsigned hand = 0; hand < 2; ++hand) {
        const float *grip = grips[hand];
        const float open[5] = {0, 0, 0, 0, 0}, fist[5] = {1, 1, 1, 1, 1};
        float joints[METEOR_HAND_JOINTS * 7], closed[METEOR_HAND_JOINTS * 7];
        estimated_joints(grip, hand, open, joints);
        estimated_joints(grip, hand, fist, closed);
        // Estimated joints pass the NFXK checks and put the palm where the grip says.
        MeteorHandSample sample; sample.epoch = 1; sample.client_ns = 1; sample.hands[hand].flags = 1;
        std::copy(joints, joints + METEOR_HAND_JOINTS * 7, sample.hands[hand].joints.begin());
        assert(MeteorHandWire::valid(sample));
        const auto again = meteor_hand::grip_from_palm(joints, hand);
        for (int i = 0; i < 7; ++i) assert(near(again[i], grip[i]) || near(again[i], -grip[i]));
        // An open index points the way the palm's -Z does; a fist brings the tip back.
        const Vec3 palm{joints[0], joints[1], joints[2]};
        const Vec3 tip_open{joints[10 * 7] - palm.x, joints[10 * 7 + 1] - palm.y, joints[10 * 7 + 2] - palm.z};
        const Vec3 tip_fist{closed[10 * 7] - palm.x, closed[10 * 7 + 1] - palm.y, closed[10 * 7 + 2] - palm.z};
        assert(length(tip_open) > 0.1f && length(tip_fist) < 0.07f);

        const Pose raw = pose_of(grip);
        Pose bones[BONES];
        bones_from_joints(joints, raw, hand, bones);
        assert(near(bones[0].p.x, 0) && near(bones[0].q.w, 1));
        for (int b = 0; b < BONES; ++b) assert(near(qnorm(bones[b].q), 1));
        // Finger bones follow SteamVR's layout: each child sits along its parent's
        // X axis, +X on the left hand and -X on the right, by the bone's length.
        const float sign = hand == 0 ? 1.f : -1.f;
        for (int b : {7, 8, 9, 12, 13, 14, 17, 18, 19, 22, 23, 24, 3, 4}) {
            const Vec3 p = bones[b + 1].p;
            assert(p.x * sign > 0.015f && near(p.y, 0, 2e-3f) && near(p.z, 0, 2e-3f));
        }
        // The index's three segments, rebuilt from the bones, keep their lengths.
        assert(near(length(bones[8].p), 0.040f) && near(length(bones[9].p), 0.024f) && near(length(bones[10].p), 0.022f));
        // Curling turns the finger bones and leaves the wrist alone.
        Pose curled[BONES];
        bones_from_joints(closed, raw, hand, curled);
        assert(near(curled[1].q.w, bones[1].q.w) && near(curled[1].p.y, bones[1].p.y));
        assert(!near(curled[8].q.w, bones[8].q.w, 0.05f));
        // Moving the hand and the controller together changes nothing.
        float moved[METEOR_HAND_JOINTS * 7];
        const float moved_grip[7] = {grip[0] + 1, grip[1], grip[2] - 2, grip[3], grip[4], grip[5], grip[6]};
        estimated_joints(moved_grip, hand, open, moved);
        Pose same[BONES];
        bones_from_joints(moved, pose_of(moved_grip), hand, same);
        for (int b = 0; b < BONES; ++b) assert(near(same[b].p.x, bones[b].p.x) && near(same[b].q.w, bones[b].q.w));
    }
    // The left hand mirrors the right.
    float left[METEOR_HAND_JOINTS * 7], right[METEOR_HAND_JOINTS * 7];
    const float identity[7] = {0, 1, 0, 0, 0, 0, 1}, half[5] = {.5f, .5f, .5f, .5f, .5f};
    estimated_joints(identity, 0, half, left);
    estimated_joints(identity, 1, half, right);
    for (size_t k = 0; k < METEOR_HAND_JOINTS; ++k) assert(near(left[k * 7], -right[k * 7]) && near(left[k * 7 + 2], right[k * 7 + 2]));

    float curls[5];
    curls_from_inputs(0.8f, 0.3f, 1u << 3, curls);
    assert(near(curls[0], 0.6f) && near(curls[1], 0.8f) && near(curls[4], 0.3f));
    curls_from_inputs(0, 0, 1u << 4, curls);
    assert(near(curls[0], 0.1f) && near(curls[1], 0.35f));
    // Lost tracking keeps the last fingers however long it lasts; a controller
    // in the hand (or no tracked hand yet) uses its buttons.
    Hold hold;
    assert(hold.next(false, false) == Hold::Estimated);
    assert(hold.next(true, false) == Hold::Tracked);
    for (int frame = 0; frame < 100000; ++frame) assert(hold.next(false, false) == Hold::Held);
    assert(hold.next(false, true) == Hold::Estimated);
    assert(hold.next(false, false) == Hold::Estimated); // Put down: buttons until the hand is seen.
    assert(hold.next(true, false) == Hold::Tracked && hold.next(false, false) == Hold::Held);
    std::puts("hand_skeleton_test passed");
}
