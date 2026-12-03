#pragma once
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <vector>
#include "surface_frame_ids.h"

// Opt-in bounded CPU timing. PTS is an identity key, never subtracted from
// the steady clock. This measures surface latching, not physical scanout.
class FrameTimingTrace {
public:
    enum Stage { OutputAvailable=1, SurfaceReleased=2, TextureLatched=3, AppSample=4, RenderPostDraw=5, XrSourceSample=6, XrLayerFrame=7, XrPredictedDisplay=8, XrPredictedPeriod=9, PresentationGateFallback=10, XrLateLatchCheck=11, XrLateLatchUnavailable=12, OutputDiscarded=13, DisplayCallback=14, SurfaceTimestampAssigned=18, DisplayWorkerBusy=19, DisplayPacingFallback=20, XrPacingTick=21, UnresolvedSurfaceTimestamp=98 };
    SurfaceFrameIds surface_frames; // Persists across capture windows, not codec sessions.
    // Stage 8 carries an OpenXR XrTime, NOT a media PTS or steady-clock value.
    // Stage 9 carries the runtime's predicted display period in nanoseconds.
    using Row=std::array<int64_t,3>; // stage, steady_ns, pts_or_xr_time_or_period_ns
    static constexpr size_t Capacity=100000;
    bool active() const {return active_.load(std::memory_order_relaxed);}
    void begin() {
        std::lock_guard<std::mutex> lock(mutex_);
        rows_.clear(); rows_.reserve(Capacity); dropped_=0;
        active_.store(true);
    }
    void record(Stage stage,int64_t pts_ns) {
        if(!active()) return;
        std::lock_guard<std::mutex> lock(mutex_);
        if(!active()) return;
        if(rows_.size()>=Capacity){++dropped_;return;}
        const auto now=std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
        rows_.push_back({int64_t(stage),now,pts_ns});
    }
    std::vector<Row> end(size_t &dropped) {
        std::lock_guard<std::mutex> lock(mutex_);
        active_.store(false); dropped=dropped_;
        return rows_;
    }
private:
    std::atomic<bool> active_{false};
    std::mutex mutex_;
    std::vector<Row> rows_;
    size_t dropped_=0;
};
