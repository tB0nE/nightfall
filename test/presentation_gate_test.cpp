#include "../addons/nightfall-stream/src/video/presentation_gate.h"
#include <cassert>
#include <iostream>
int main() {
    PresentationGate g;
    constexpr int64_t p=8333333, base=1000000000;
    assert(g.decide(1,base,base)==PresentationGate::Present);
    g.configure(true,base);
    g.tick(9000000000000,p,base);
    assert(g.decide(1,base,base)==PresentationGate::Wait);
    assert(g.decide(2,base,base+p)==PresentationGate::Present);
    assert(g.decide(2,base,base+p)==PresentationGate::Wait);
    g.tick(9000000000000,p,base+p); // Duplicate XR tick cannot release twice.
    assert(g.decide(2,base,base+p)==PresentationGate::Wait);
    g.tick(9000000000000+p,p,base+p);
    assert(g.decide(4,base,base+p)==PresentationGate::Drop);
    assert(g.decide(2,base-3*p,base+p)==PresentationGate::Drop);
    assert(g.decide(2,base,base+p)==PresentationGate::Present);
    assert(g.decide(1,base+4*p,base+5*p)==PresentationGate::Present);
    assert(!g.enabled()); // Missing ticks fail open; no permanent decoder stall.
    g.configure(true,base);
    g.tick(1,0,base); // Invalid period must not create release credit.
    assert(g.decide(2,base,base)==PresentationGate::Wait);
    g.configure(false,base);
    assert(g.decide(1,base,base)==PresentationGate::Present);
    std::cout << "Presentation gate priming, bounds, clock domains and watchdog passed\n";
}
