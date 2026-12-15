// c++ -std=c++17 test/two_phase_latch_test.cpp && ./a.out
#include "../addons/nightfall-stream/src/video/two_phase_latch.h"
#include <cassert>
#include <iostream>

int main() {
    constexpr int64_t p=13888889; // 72 Hz
    TwoPhaseLatch latch;
    // Arriving mid-refresh: always straight through.
    for(int i=0;i<100;i++) assert(!latch.hold(p/2+(i%2 ? p/20 : -p/20),p));
    assert(!latch.deferred());
    // Jitter around the poll: once the mean settles there, outputs just before
    // it are held and outputs just after it pass, so both show one poll later.
    latch.reset();
    int held=0, passed=0;
    for(int i=0;i<100;i++) {
        const int64_t since=(i%2) ? p/20 : p-p/20;
        if(latch.hold(since,p)) held++; else passed++;
    }
    assert(latch.deferred());
    assert(held>40 && passed>40);
    // Holding needs the second half of the refresh, counted from the real
    // poll: an output after a late poll's expected time is still held.
    assert(latch.hold(p+p/10,p));
    assert(!latch.hold(p/10,p));
    // Drifting back to mid-refresh leaves the deferred phase (hysteresis).
    for(int i=0;i<60;i++) latch.hold(p/2,p);
    assert(!latch.deferred());
    // Nonsense timing never holds.
    assert(!latch.hold(-1,p) && !latch.hold(3*p,p) && !latch.hold(p/2,0));
    std::cout << "Two-phase latch: straight-through, deferred hold, late polls and hysteresis passed\n";
}
