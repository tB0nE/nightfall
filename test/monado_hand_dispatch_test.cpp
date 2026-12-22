// Joint conversion for Meteor's Linux hand tracking (monado_hand_dispatch.h).
// Built against a Monado source tree: see the command at the end of
// test/run_monado_hand_dispatch_test.sh.
#include "xrt/xrt_device.h"
#include "math/m_api.h"
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

// Stand-ins for monado_controller_dispatch.h, which opens the bridge.
struct meteor_controller_bridge { void *module; };
static void *meteor_controller_symbol(void *, const char *) { return nullptr; }

#include "monado_hand_dispatch.h"

static bool near(float a, float b) { return std::fabs(a - b) < 1e-4f; }

// A hand turned 90 degrees about +Y at (1, 1.5, -0.5), each joint 1 cm further
// along the hand's -Z: the wrist becomes the hand pose and every joint sits on
// the wrist's -Z axis, i cm from the palm's place.
static void fill_hand(float joints[METEOR_HAND_JOINT_COUNT * 7]) {
    const float s = std::sqrt(0.5f);
    for (int i = 0; i < METEOR_HAND_JOINT_COUNT; ++i) {
        float *p = joints + i * 7;
        // -Z of a +90 degree turn about Y is world -X.
        p[0] = 1.0f - 0.01f * i; p[1] = 1.5f; p[2] = -0.5f;
        p[3] = 0; p[4] = s; p[5] = 0; p[6] = s;
    }
}

int main() {
    float joints[METEOR_HAND_JOINT_COUNT * 7];
    fill_hand(joints);
    xrt_hand_joint_set set;

    meteor_hand_fill(joints, 1, false, &set);
    assert(set.is_active);
    assert(near(set.hand_pose.pose.position.x, 0.99f) && near(set.hand_pose.pose.position.z, -0.5f));
    for (int i = 0; i < METEOR_HAND_JOINT_COUNT; ++i) {
        const xrt_pose &r = set.values.hand_joint_set_default[i].relation.pose;
        assert(near(r.position.x, 0) && near(r.position.y, 0));
        assert(near(r.position.z, -0.01f * (i - XRT_HAND_JOINT_WRIST)));
        assert(near(std::fabs(r.orientation.w), 1));
        assert(set.values.hand_joint_set_default[i].relation.relation_flags & XRT_SPACE_RELATION_POSITION_TRACKED_BIT);
        assert(set.values.hand_joint_set_default[i].radius > 0);
    }

    // Hand joints answer the unobstructed source only, controller estimates the conforming one.
    meteor_hand_fill(joints, 1, true, &set); assert(!set.is_active);
    meteor_hand_fill(joints, 3, true, &set); assert(set.is_active);
    meteor_hand_fill(joints, 3, false, &set); assert(!set.is_active);
    // Not valid, or not finite: inactive, so xrizer falls back to its estimate.
    meteor_hand_fill(joints, 0, false, &set); assert(!set.is_active);
    joints[10] = NAN;
    meteor_hand_fill(joints, 1, false, &set); assert(!set.is_active);

    // The device answers only its own hand's sources.
    meteor_controller_bridge bridge{};
    xrt_device device{};
    xrt_input inputs[4]{};
    device.inputs = inputs; device.input_count = 4;
    meteor_hand_bridge hand;
    assert(!meteor_hand_initialize(&hand, &bridge, &device, XRT_DEVICE_TYPE_LEFT_HAND_CONTROLLER, 2));
    assert(inputs[2].name == XRT_INPUT_HT_UNOBSTRUCTED_LEFT && inputs[3].name == XRT_INPUT_HT_CONFORMING_LEFT);
    int64_t at = 0;
    assert(meteor_hand_get(&hand, XRT_INPUT_HT_UNOBSTRUCTED_RIGHT, 5, &set, &at) == XRT_ERROR_INPUT_UNSUPPORTED);
    assert(meteor_hand_get(&hand, XRT_INPUT_HT_UNOBSTRUCTED_LEFT, 5, &set, &at) == XRT_SUCCESS && !set.is_active && at == 5);
    inputs[2].active = inputs[3].active = false;
    meteor_hand_keep_inputs(&hand, &device);
    assert(inputs[2].active && inputs[3].active);

    std::puts("Monado hand dispatch tests passed");
    return 0;
}
