#pragma once
#include <deque>
#include <cstdint>
#include <optional>
#include <utility>

// Moonlight Balanced semantics: producer keeps two outputs; only an actual
// display callback selects one oldest output. No startup priming/late credit.
// Caller serializes access and returns discarded codec indices to the codec.
template<class T> class DisplayPacingQueue {
public:
    void reset(int fps, int capacity=2) { items_.clear(); last_=0; capacity_=capacity==1 ? 1 : 2; spacing_=800000000LL/(fps>0 ? fps : 60); }
    int capacity() const { return capacity_; }
    std::optional<T> push(T item) {
        std::optional<T> dropped;
        if (items_.size()==static_cast<size_t>(capacity_)) { dropped=std::move(items_.front()); items_.pop_front(); }
        items_.push_back(std::move(item));
        return dropped;
    }
    std::optional<T> on_frame(int64_t frame_time, bool xr_tick=false) {
        if (frame_time<=0 || (last_ && (frame_time<=last_ || (!xr_tick && frame_time-last_<spacing_))) || items_.empty()) return {};
        last_=frame_time;
        T item=std::move(items_.front()); items_.pop_front();
        return item;
    }
    std::deque<T> drain() { auto result=std::move(items_); items_.clear(); last_=0; return result; }
private:
    std::deque<T> items_;
    int capacity_=2;
    int64_t last_=0, spacing_=6666666;
};
