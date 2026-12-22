#include "pcvr_meteor_hands.h"
#include <cassert>
#include <cstdio>

using namespace meteor_hand;

static bool near(float a, float b, float e = 1e-4f) { return std::abs(a - b) <= e; }
static bool near(const Vec3 &a, const Vec3 &b) { return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z); }

int main() {
    // The grip axes in the palm joint's frame, per the OpenXR definitions.
    const float identity_palm[7] = {0, 1, 0, 0, 0, 0, 1};
    for (unsigned hand = 0; hand < 2; ++hand) {
        const auto grip = grip_from_palm(identity_palm, hand);
        const Quat g = quat_of(grip.data());
        const float side = hand ? 1.f : -1.f;
        assert(near(rotate(g, {1, 0, 0}), {0, side, 0}));   // X normal to the palm.
        assert(near(rotate(g, {0, 1, 0}), {0, 0, 1}));      // Y towards the wrist.
        assert(near(rotate(g, {0, 0, 1}), {side, 0, 0}));   // -Z little finger to thumb.
        assert(near(grip[1], 1 - 0.02f));                  // In front of the palm.
    }
    // A turned palm turns the grip with it.
    const float s = std::sqrt(0.5f);
    const float turned[7] = {0, 0, 0, 0, s, 0, s}; // 90 degrees about +Y.
    const Quat turned_grip = quat_of(grip_from_palm(turned, 1).data());
    assert(near(rotate(turned_grip, {1, 0, 0}), rotate(quat_of(turned), {0, 1, 0})));

    // Controller emulation fits the controller wire's rules.
    MeteorControllerSample sample; sample.epoch = 7; sample.client_ns = 100;
    const float aim[7] = {0.1f, 1.2f, -0.3f, 0, 0, 0, 2}; // Not normalised: emulation fixes it.
    assert(emulate_controller(sample.hands[1], 1, identity_palm, aim, 0.9f, 0.2f, true));
    assert(sample.hands[1].flags == 7 && near(sample.hands[1].trigger, 0.9f) && near(sample.hands[1].squeeze, 0.2f));
    assert(sample.hands[1].buttons == (1u << 4));
    assert(emulate_controller(sample.hands[0], 0, identity_palm, nullptr, 0.f, 0.f, false));
    assert(sample.hands[0].flags == 1 && sample.hands[0].trigger == 0 && !sample.hands[0].buttons);
    assert(MeteorControllerWire::valid(sample));
    auto packet = MeteorControllerWire::encode(sample, true);
    MeteorControllerWire controllers(true); MeteorControllerSample decoded;
    assert(controllers.accept(packet, decoded) && decoded.hands[1].flags == 7);
    const float bad[7] = {0, NAN, 0, 0, 0, 0, 1};
    MeteorControllerState untouched; untouched.flags = 5;
    assert(!emulate_controller(untouched, 0, bad, nullptr, 0, 0, true) && untouched.flags == 5);
    // Out-of-range pinch is clamped.
    assert(emulate_controller(sample.hands[0], 0, identity_palm, nullptr, 3.f, -1.f, true));
    assert(sample.hands[0].trigger == 1 && sample.hands[0].squeeze == 0);

    // NFXK round trip.
    MeteorHandSample hands; hands.epoch = 9; hands.client_ns = 50;
    hands.hands[0].flags = 1;
    for (size_t j = 0; j < METEOR_HAND_JOINTS; ++j) {
        hands.hands[0].joints[j*7 + 0] = 0.01f * j;
        hands.hands[0].joints[j*7 + 1] = 1.f;
    }
    assert(MeteorHandWire::size == 1504);
    auto wire = MeteorHandWire::encode(hands);
    MeteorHandWire reader; MeteorHandSample got;
    assert(reader.accept(wire, got) && got.hands[0].flags == 1 && !got.hands[1].flags);
    assert(near(got.hands[0].joints[25*7], 0.25f));
    // Replays and stale samples are refused.
    assert(!reader.accept(wire, got));
    hands.sequence = 1; assert(!reader.accept(MeteorHandWire::encode(hands), got)); // Same time.
    hands.client_ns = 60; assert(reader.accept(MeteorHandWire::encode(hands), got));
    // Bad contents are refused.
    auto check_bad = [&](auto change) {
        MeteorHandSample h = hands; h.sequence = 2; h.client_ns = 70; change(h);
        MeteorHandWire fresh_reader; h.sequence = 0;
        assert(!fresh_reader.accept(MeteorHandWire::encode(h), got));
    };
    check_bad([](MeteorHandSample &h) { h.hands[0].joints[6] = 0.5f; });          // Not a unit quaternion.
    check_bad([](MeteorHandSample &h) { h.hands[0].joints[0] = NAN; });           // Not finite.
    check_bad([](MeteorHandSample &h) { h.hands[0].joints[0] = 200; });           // Out of range.
    check_bad([](MeteorHandSample &h) { h.hands[1].joints[0] = 1; });             // Data on an untracked hand.
    check_bad([](MeteorHandSample &h) { h.hands[0].flags = 4; });                 // Unknown flag.
    check_bad([](MeteorHandSample &h) { h.hands[1].flags = 2; });                 // Controller estimate without joints.
    auto reserved = MeteorHandWire::encode(hands); reserved[32 + 4] = 1;
    MeteorHandWire r2; hands.sequence = 0; assert(!r2.accept(reserved, got));
    auto magic = MeteorHandWire::encode(hands); magic[3] = 'J';
    MeteorHandWire r3; assert(!r3.accept(magic, got));
    std::puts("pcvr_meteor_hands_test passed");
}
