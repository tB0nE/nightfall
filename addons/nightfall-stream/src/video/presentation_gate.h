#pragma once
#include <cstddef>
#include <cstdint>

// Diagnostic FIFO release policy. Caller owns the decoded buffers and mutex.
// A tick is an identity in the XR clock domain; ages use only steady time.
class PresentationGate {
public:
    enum Decision { Wait, Drop, Present };
    void configure(bool enabled, int64_t now) {
        enabled_=enabled; primed_=false; credit_=false; last_target_=0;
        last_tick_=now; period_=8333333;
    }
    void tick(int64_t target, int64_t period, int64_t now) {
        if (!enabled_ || target<=last_target_ || period<4000000 || period>50000000) return;
        last_target_=target; last_tick_=now; period_=period; credit_=true;
    }
    Decision decide(size_t count, int64_t oldest, int64_t now) {
        if (!enabled_) return count ? Present : Wait;
        // A paused app or failed diagnostic client must never strand outputs.
        if (now-last_tick_>3*period_) { enabled_=false; return count ? Present : Wait; }
        if (count && (count>3 || now-oldest>2*period_)) return Drop;
        if (!primed_) {
            if (count<2) return Wait;
            primed_=true;
        }
        if (!credit_ || !count) return Wait;
        credit_=false;
        return Present;
    }
    bool enabled() const { return enabled_; }
private:
    bool enabled_=false, primed_=false, credit_=false;
    int64_t last_target_=0, last_tick_=0, period_=8333333;
};
