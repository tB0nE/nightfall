#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>

// Two-phase latch for Balanced pacing on the XR clock (after calvinprior1's
// change, Nightfall discussion #127).
//
// Plain Balanced holds every decoded output for the next XR poll, which costs
// about a refresh of latency. Without pacing, outputs go straight to the
// Surface; but when they arrive close to the XR poll, a little jitter makes
// them fall alternately before and after it, and the picture repeats one
// frame and skips the next.
//
// This sends outputs straight through unless they've been arriving near the
// poll. Then, one landing in the half refresh before the next poll is held and
// released just after that poll, so it shows at the following one: outputs a
// little early or late land on the same side every time.
class TwoPhaseLatch {
public:
    void reset() { cos_=sin_=0.0; deferred_=false; }
    bool deferred() const { return deferred_; }
    // Where outputs arrive in the refresh, 0..1 after the poll (circular mean).
    double mean_phase() const {
        double mean=std::atan2(sin_,cos_)/kTau;
        return mean<0 ? mean+1.0 : mean;
    }
    // An output arrived `since` ns after the last XR poll; the refresh is
    // `period` ns. Returns whether to hold it for the poll after next.
    bool hold(int64_t since, int64_t period) {
        if(period<=0 || since<0 || since>=3*period) return false;
        const double phase=std::fmod(static_cast<double>(since)/static_cast<double>(period),1.0);
        cos_=0.9*cos_+0.1*std::cos(kTau*phase);
        sin_=0.9*sin_+0.1*std::sin(kTau*phase);
        const double mean=mean_phase();
        const double edge=std::min(mean,1.0-mean);
        if(!deferred_ && edge<kEnter) deferred_=true;
        else if(deferred_ && edge>kLeave) deferred_=false;
        // From the last real poll, not wrapped: when a poll runs late, an
        // output landing after its expected time is still before it.
        return deferred_ && since>period/2;
    }
private:
    static constexpr double kTau=6.283185307179586;
    // Within this fraction of a refresh from the poll, start holding; past
    // kLeave, stop. The gap keeps it from flapping.
    static constexpr double kEnter=0.22, kLeave=0.28;
    double cos_=0.0, sin_=0.0;
    bool deferred_=false;
};
