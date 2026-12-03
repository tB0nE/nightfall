#include "../addons/nightfall-stream/src/video/frame_timing_trace.h"
#include <cassert>
#include <thread>
#include <iostream>

int main() {
    FrameTimingTrace trace;
    size_t dropped=0;
    trace.record(FrameTimingTrace::TextureLatched,123);
    assert(trace.end(dropped).empty());
    trace.begin();
    trace.surface_frames.enable();
    trace.surface_frames.remember(9000000000,123);
    trace.begin();
    assert(trace.surface_frames.resolve(9000000000)==123); // Capture reset must not erase pending Surface identities.
    auto emit=[&trace](){for(int i=0;i<1000;++i)trace.record(FrameTimingTrace::OutputAvailable,i);};
    std::thread a(emit),b(emit);a.join();b.join();
    auto rows=trace.end(dropped);
    assert(rows.size()==2000 && dropped==0);
    for(size_t i=1;i<rows.size();++i)assert(rows[i][1]>=rows[i-1][1]);
    trace.record(FrameTimingTrace::TextureLatched,999);
    assert(trace.end(dropped).size()==2000);
    trace.begin();
    for(size_t i=0;i<FrameTimingTrace::Capacity+3;++i)trace.record(FrameTimingTrace::RenderPostDraw,i);
    assert(trace.end(dropped).size()==FrameTimingTrace::Capacity && dropped==3);
    std::cout<<"Frame timing trace lifetime, concurrency and bounds passed\n";
}
