// The headset's tracking channel carries every reply Meteor accepts, up to the
// 1504-byte NFXK hand joints (meteor/src/xr_data.rs Kind::bound).
#include "network/meteor_xr_data.h"
#include "pcvr_meteor_hands.h"
#include <cassert>
#include <cstdio>
int main() {
    using Secure=godot::MeteorXrDataCipher;
    std::array<uint8_t,32> seed,identity,pin,server_nonce,client_nonce;std::array<uint8_t,16> session;
    seed.fill(1);identity.fill(2);server_nonce.fill(3);client_nonce.fill(4);session.fill(5);
    assert(godot::MeteorCipher::identity_public(seed.data(),pin.data()));
    Secure tracking;assert(tracking.init(pin,identity,server_nonce,client_nonce,session,Secure::Kind::HeadsetTracking));
    std::vector<uint8_t> packet;
    assert(MeteorHandWire::size==1504);
    assert(tracking.seal(std::vector<uint8_t>(MeteorHandWire::size,7),packet));
    Secure other;assert(other.init(pin,identity,server_nonce,client_nonce,session,Secure::Kind::HeadsetTracking));
    assert(!other.seal(std::vector<uint8_t>(MeteorHandWire::size+1,7),packet));
    std::puts("Meteor XR data bound tests passed");
}
