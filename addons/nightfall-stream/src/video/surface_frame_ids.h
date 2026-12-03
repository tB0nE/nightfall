#pragma once
#include <array>
#include <atomic>
#include <cstdint>
#include <mutex>

// Timed MediaCodec releases replace SurfaceTexture timestamps. Keep that
// surface timestamp separate from the media identity used by diagnostics.
class SurfaceFrameIds {
public:
    void enable() { enabled_.store(true); }
    void reset() {
        std::lock_guard<std::mutex> lock(mutex_);
        enabled_.store(false); count_=0; next_=0;
    }
    void remember(int64_t surface, int64_t media) {
        if (!enabled_.load()) return;
        std::lock_guard<std::mutex> lock(mutex_);
        values_[next_]={surface,media}; next_=(next_+1)%values_.size();
        if(count_<values_.size()) ++count_;
    }
    int64_t resolve(int64_t surface) {
        if (!enabled_.load()) return surface;
        std::lock_guard<std::mutex> lock(mutex_);
        for(size_t i=0;i<count_;++i) {
            const auto &entry=values_[(next_+values_.size()-1-i)%values_.size()];
            if(entry[0]==surface) return entry[1];
        }
        return 0;
    }
private:
    std::atomic<bool> enabled_{false};
    std::mutex mutex_;
    std::array<std::array<int64_t,2>,1024> values_{};
    size_t count_=0,next_=0;
};
