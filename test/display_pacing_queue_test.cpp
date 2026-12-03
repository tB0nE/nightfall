#include "../addons/nightfall-stream/src/video/display_pacing_queue.h"
#include "../addons/nightfall-stream/src/video/surface_frame_ids.h"
#include <cassert>
#include <iostream>

int main() {
    DisplayPacingQueue<int> q;
    constexpr int64_t p=10000000;
    q.reset(100);
    assert(!q.on_frame(p)); // Empty tick cannot grant later-arrival credit.
    assert(!q.push(1));
    assert(q.on_frame(2*p)==1); // No two-frame startup requirement.
    q.push(2); q.push(3);
    assert(q.push(4)==2); // Producer drops oldest, retains just two.
    assert(!q.on_frame(2*p)); // Duplicate callback cannot release twice.
    assert(!q.on_frame(2*p+p/2)); // 80% interval guard.
    assert(q.on_frame(3*p)==3);
    assert(q.on_frame(4*p)==4);
    q.push(5); q.push(6);
    auto drained=q.drain();
    assert(drained.size()==2 && drained[0]==5 && drained[1]==6);
    assert(!q.on_frame(5*p));
    q.reset(100,1);
    assert(q.capacity()==1);
    assert(!q.push(7));
    assert(q.push(8)==7);
    assert(q.on_frame(p)==8);
    assert(!q.on_frame(2*p));
    q.reset(100);
    assert(q.capacity()==2);
    q.reset(100);
    q.push(9);q.push(10);
    assert(q.on_frame(p,true)==9);
    assert(!q.on_frame(p,true)); // Same explicit tick cannot select twice.
    assert(q.on_frame(p+p/2,true)==10); // Genuine short XR interval is valid.
    assert(!q.on_frame(p+p/2-1,true)); // Never accept backwards time.
    SurfaceFrameIds ids;
    assert(ids.resolve(123)==123); // Normal path unchanged before activation.
    ids.enable();
    ids.remember(9000000000,123);
    assert(ids.resolve(9000000000)==123);
    assert(ids.resolve(777)==0); // Never silently label an unknown timestamp.
    ids.remember(456,456); // Normal release after a paced interval.
    assert(ids.resolve(456)==456);
    for(int i=0;i<1100;++i) ids.remember(10000+i,20000+i);
    assert(ids.resolve(10000)==0 && ids.resolve(11099)==21099);
    ids.reset(); assert(ids.resolve(55)==55);
    std::cout << "Display callback queue ownership, bounds and surface identities passed\n";
}
