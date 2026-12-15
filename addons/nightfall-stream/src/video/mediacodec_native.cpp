#include "mediacodec_native.h"

#ifdef __ANDROID__
#include "nf_log.h"
#include <chrono>
#include <cstring>
#include <dlfcn.h>
#include <utility>

namespace godot {

namespace {
int64_t steady_ns() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}
using AHardwareBufferGetIdFn = int (*)(const AHardwareBuffer *, uint64_t *);

AHardwareBufferGetIdFn get_hardware_buffer_id_fn() {
    static auto fn = reinterpret_cast<AHardwareBufferGetIdFn>(
        dlsym(RTLD_DEFAULT, "AHardwareBuffer_getId"));
    return fn;
}

bool query_hardware_buffer_id(AHardwareBuffer *buffer, uint64_t &out_id) {
    auto fn = get_hardware_buffer_id_fn();
    return buffer && fn && fn(buffer, &out_id) == 0 && out_id != 0;
}
} // namespace

AndroidMediaCodec::AndroidMediaCodec() = default;

AndroidMediaCodec::~AndroidMediaCodec() {
    shutdown();
}

void AndroidMediaCodec::_reset_event_state() {
    std::lock_guard<std::mutex> lock(event_mutex_);
    available_input_indices_.clear();
    available_output_events_.clear();
    display_queue_.reset(frame_rate_);
    display_selected_.reset(); display_discarded_.clear();
    display_pacing_enabled_=false;
    display_xr_clock_=false;
    two_phase_enabled_=false;
    if(timing_trace_) timing_trace_->surface_frames.reset();
    presentation_gate_.configure(false,steady_ns());
    pending_output_ = OutputEvent{};
    pending_output_valid_ = false;
    image_event_generation_ = 0;
    stopping_ = false;
    async_error_ = AMEDIA_OK;
}

bool AndroidMediaCodec::init(const char *mime, int width, int height, int frame_rate, bool cpu_readback,
                             ANativeWindow *external_output_window,
                             EventNotifier event_notifier) {
    shutdown();

    frame_rate_=frame_rate>0 ? frame_rate : 60;
    width_.store(width);
    height_.store(height);
    reader_outputs_rgba_ = cpu_readback;
    external_surface_output_ = external_output_window != nullptr;
    owns_external_window_ = false;
    eos_.store(false);
    buffer_cache_supported_.store(false);
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        event_notifier_ = std::move(event_notifier);
    }
    _reset_event_state();

    media_status_t status = AMEDIA_OK;
    if (external_surface_output_) {
        window_ = external_output_window;
        ANativeWindow_acquire(window_);
        owns_external_window_ = true;
        NF_LOG("AndroidMediaCodec", "Output surface=GLES SurfaceTexture");
    } else {
        uint64_t usage = cpu_readback
            ? AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN
            : AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE;
        const int32_t image_format = cpu_readback ? AIMAGE_FORMAT_RGBA_8888 : AIMAGE_FORMAT_YUV_420_888;
        status = AImageReader_newWithUsage(width, height, image_format, usage, 4, &reader_);
        if (status != AMEDIA_OK || !reader_) {
            NF_LOGE("AndroidMediaCodec", "AImageReader_newWithUsage failed: %d", status);
            shutdown();
            return false;
        }
        NF_LOG("AndroidMediaCodec", "ImageReader format=%s usage=%s",
               cpu_readback ? "RGBA" : "YUV", cpu_readback ? "CPU_READ" : "GPU_SAMPLED");

        AImageReader_ImageListener image_listener{};
        image_listener.context = this;
        image_listener.onImageAvailable = &AndroidMediaCodec::_on_image_available;
        status = AImageReader_setImageListener(reader_, &image_listener);
        if (status != AMEDIA_OK) {
            NF_LOGE("AndroidMediaCodec", "AImageReader_setImageListener failed: %d", status);
            shutdown();
            return false;
        }

        AImageReader_BufferRemovedListener buffer_listener{};
        buffer_listener.context = this;
        buffer_listener.onBufferRemoved = &AndroidMediaCodec::_on_buffer_removed;
        status = AImageReader_setBufferRemovedListener(reader_, &buffer_listener);
        if (status == AMEDIA_OK) {
            buffer_cache_supported_.store(true);
            NF_LOG("AndroidMediaCodec", "AHardwareBuffer import cache enabled (%s keys)",
                   get_hardware_buffer_id_fn() ? "stable ID" : "opaque handle");
        } else {
            NF_LOGE("AndroidMediaCodec", "AHardwareBuffer import cache disabled; buffer listener failed: %d", status);
        }

        status = AImageReader_getWindow(reader_, &window_);
        if (status != AMEDIA_OK || !window_) {
            NF_LOGE("AndroidMediaCodec", "AImageReader_getWindow failed: %d", status);
            shutdown();
            return false;
        }
    }

    AMediaCodecOnAsyncNotifyCallback callbacks{};
    callbacks.onAsyncInputAvailable = &AndroidMediaCodec::_on_async_input_available;
    callbacks.onAsyncOutputAvailable = &AndroidMediaCodec::_on_async_output_available;
    callbacks.onAsyncFormatChanged = &AndroidMediaCodec::_on_async_format_changed;
    callbacks.onAsyncError = &AndroidMediaCodec::_on_async_error;

    // Moonlight Android supplies the stream rate and asks Qualcomm decoders to
    // operate at their maximum rate. Without these hints, Quest 3's codec was
    // empirically accepting 144 compressed frames/s but producing only about
    // 120 output buffers/s. Vendor keys are best-effort: rebuild the codec with
    // progressively safer formats if configure() rejects any of them.
    struct DecoderTuning {
        bool official_low_latency;
        bool max_operating_rate;
        bool qti_picture_order;
        bool qti_low_latency;
        const char *label;
    };
    const DecoderTuning tuning_attempts[] = {
        {true,  true,  true,  true,  "full"},
        {true,  true,  false, true,  "qti-low-latency"},
        {true,  true,  false, false, "standard-low-latency+max-rate"},
        {true,  false, false, false, "standard-low-latency"},
        {false, false, false, false, "frame-rate-only"},
    };

    bool configured = false;
    const char *accepted_tuning = nullptr;
    for (const DecoderTuning &tuning : tuning_attempts) {
        codec_ = AMediaCodec_createDecoderByType(mime);
        if (!codec_) {
            NF_LOGE("AndroidMediaCodec", "AMediaCodec_createDecoderByType failed for %s", mime);
            break;
        }

        char *codec_name = nullptr;
        if (AMediaCodec_getName(codec_, &codec_name) == AMEDIA_OK && codec_name) {
            codec_name_ = codec_name;
            AMediaCodec_releaseName(codec_, codec_name);
        } else {
            codec_name_ = mime;
        }

        status = AMediaCodec_setAsyncNotifyCallback(codec_, callbacks, this);
        if (status != AMEDIA_OK) {
            NF_LOGE("AndroidMediaCodec", "AMediaCodec_setAsyncNotifyCallback failed: %d", status);
            AMediaCodec_delete(codec_);
            codec_ = nullptr;
            break;
        }

        const bool is_qti = codec_name_.find("qti") != std::string::npos ||
                            codec_name_.find("qcom") != std::string::npos;
        AMediaFormat *format = AMediaFormat_new();
        AMediaFormat_setString(format, AMEDIAFORMAT_KEY_MIME, mime);
        AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_WIDTH, width);
        AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_HEIGHT, height);
        AMediaFormat_setInt32(format, "frame-rate", frame_rate);
        if (tuning.official_low_latency) {
            AMediaFormat_setInt32(format, "low-latency", 1);
        }
        if (tuning.max_operating_rate) {
            AMediaFormat_setInt32(format, "operating-rate", 32767);
        }
        if (is_qti && tuning.qti_picture_order) {
            AMediaFormat_setInt32(format, "vendor.qti-ext-dec-picture-order.enable", 1);
        }
        if (is_qti && tuning.qti_low_latency) {
            AMediaFormat_setInt32(format, "vendor.qti-ext-dec-low-latency.enable", 1);
        }

        // This is a max COMPRESSED input buffer size, not a raw frame size.
        // Keep ample headroom for large keyframes at high bitrates.
        AMediaFormat_setInt32(format, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, width * height * 3);

        status = AMediaCodec_configure(codec_, format, window_, nullptr, 0);
        AMediaFormat_delete(format);
        if (status == AMEDIA_OK) {
            configured = true;
            accepted_tuning = tuning.label;
            break;
        }

        NF_LOGE("AndroidMediaCodec", "configure rejected tuning=%s status=%d; retrying",
                tuning.label, status);
        AMediaCodec_delete(codec_);
        codec_ = nullptr;
    }

    if (!configured || !codec_) {
        NF_LOGE("AndroidMediaCodec", "AMediaCodec_configure failed for every tuning profile");
        shutdown();
        return false;
    }

    // Input callbacks may be delivered as AMediaCodec_start() completes.
    started_.store(true);
    status = AMediaCodec_start(codec_);
    if (status != AMEDIA_OK) {
        started_.store(false);
        NF_LOGE("AndroidMediaCodec", "AMediaCodec_start failed: %d", status);
        shutdown();
        return false;
    }

    NF_LOG("AndroidMediaCodec", "Initialized async codec: %dx%d@%d mime=%s name=%s tuning=%s",
           width, height, frame_rate, mime, codec_name_.c_str(),
           accepted_tuning ? accepted_tuning : "unknown");
    return true;
}

void AndroidMediaCodec::shutdown() {
    const bool was_started = started_.exchange(false);
    buffer_cache_supported_.store(false);
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        stopping_ = true;
    }
    configure_display_pacing(false);
    event_cv_.notify_all();
    _notify_event();

    // Unregister native callbacks before destroying their context. The NDK
    // guarantees codec callbacks are not delivered after unregistration.
    if (codec_) {
        AMediaCodecOnAsyncNotifyCallback callbacks{};
        AMediaCodec_setAsyncNotifyCallback(codec_, callbacks, nullptr);
    }
    if (reader_) {
        AImageReader_setImageListener(reader_, nullptr);
        AImageReader_setBufferRemovedListener(reader_, nullptr);
    }

    // Wait for a callback that entered immediately before unregistration.
    {
        std::lock_guard<std::mutex> callback_lock(callback_mutex_);
    }

    if (codec_) {
        if (was_started) {
            AMediaCodec_stop(codec_);
        }
        AMediaCodec_delete(codec_);
        codec_ = nullptr;
    }
    codec_name_.clear();

    if (owns_external_window_ && window_) {
        ANativeWindow_release(window_);
    }
    window_ = nullptr;
    owns_external_window_ = false;
    external_surface_output_ = false;
    if (reader_) {
        AImageReader_delete(reader_);
        reader_ = nullptr;
    }

    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        available_input_indices_.clear();
        available_output_events_.clear();
        pending_output_ = OutputEvent{};
        pending_output_valid_ = false;
        event_notifier_ = {};
    }
    {
        std::lock_guard<std::mutex> lock(removed_buffers_mutex_);
        removed_buffer_ids_.clear();
    }
    eos_.store(false);
}

void AndroidMediaCodec::_notify_event() {
    EventNotifier notifier;
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        notifier = event_notifier_;
    }
    event_cv_.notify_all();
    if (notifier) notifier();
}

void AndroidMediaCodec::_on_async_input_available(AMediaCodec *, void *userdata,
                                                   int32_t index) {
    auto *self = static_cast<AndroidMediaCodec *>(userdata);
    if (!self) return;

    std::lock_guard<std::mutex> callback_lock(self->callback_mutex_);
    if (!self->started_.load()) return;
    {
        std::lock_guard<std::mutex> lock(self->event_mutex_);
        if (self->stopping_) return;
        self->available_input_indices_.push_back((size_t)index);
    }
    self->_notify_event();
}

void AndroidMediaCodec::_on_async_output_available(AMediaCodec *, void *userdata,
                                                    int32_t index,
                                                    AMediaCodecBufferInfo *info) {
    auto *self = static_cast<AndroidMediaCodec *>(userdata);
    if (!self || !info) return;

    std::lock_guard<std::mutex> callback_lock(self->callback_mutex_);
    if (!self->started_.load()) return;
    {
        std::lock_guard<std::mutex> lock(self->event_mutex_);
        if (self->stopping_) return;

        OutputEvent event;
        event.index = (size_t)index;
        event.info = *info;
        event.ready_ns = steady_ns();
        if(self->timing_trace_) self->timing_trace_->record(FrameTimingTrace::OutputAvailable,info->presentationTimeUs*1000);
        event.width = self->width_.load();
        event.height = self->height_.load();
        if(self->display_pacing_enabled_ && !(event.info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM)) {
            bool hold=true;
            if(self->two_phase_enabled_ && self->display_xr_clock_) {
                // Straight through, unless outputs arrive near the XR poll
                // and this one lands in the half refresh before it.
                const int64_t period=1000000000LL/(self->frame_rate_>0 ? self->frame_rate_ : 60);
                hold=self->last_display_tick_ns_>0
                    && self->two_phase_.hold(event.ready_ns-self->last_display_tick_ns_,period);
            }
            if(hold) {
                auto discarded=self->display_queue_.push(event);
                if(discarded) self->display_discarded_.push_back(*discarded);
            } else {
                self->two_phase_last_direct_pts_us_=event.info.presentationTimeUs;
                self->available_output_events_.push_back(event);
            }
        } else self->available_output_events_.push_back(event);
    }
    self->_notify_event();
}

void AndroidMediaCodec::_on_async_format_changed(AMediaCodec *, void *userdata,
                                                  AMediaFormat *format) {
    auto *self = static_cast<AndroidMediaCodec *>(userdata);
    if (!self || !format) return;

    int32_t width = 0;
    int32_t height = 0;
    std::lock_guard<std::mutex> callback_lock(self->callback_mutex_);
    if (!self->started_.load()) return;
    AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_WIDTH, &width);
    AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_HEIGHT, &height);
    if (width > 0) self->width_.store(width);
    if (height > 0) self->height_.store(height);
    NF_LOG("AndroidMediaCodec", "Output format changed: %dx%d",
           self->width_.load(), self->height_.load());
    self->_notify_event();
}

void AndroidMediaCodec::_on_async_error(AMediaCodec *, void *userdata,
                                         media_status_t error,
                                         int32_t action_code,
                                         const char *detail) {
    auto *self = static_cast<AndroidMediaCodec *>(userdata);
    if (!self) return;

    std::lock_guard<std::mutex> callback_lock(self->callback_mutex_);
    {
        std::lock_guard<std::mutex> lock(self->event_mutex_);
        self->async_error_ = error;
    }
    NF_LOGE("AndroidMediaCodec", "Async codec error=%d action=%d detail=%s",
            error, action_code, detail ? detail : "");
    self->_notify_event();
}

void AndroidMediaCodec::_on_image_available(void *context, AImageReader *) {
    auto *self = static_cast<AndroidMediaCodec *>(context);
    if (!self) return;

    std::lock_guard<std::mutex> callback_lock(self->callback_mutex_);
    if (!self->started_.load()) return;
    {
        std::lock_guard<std::mutex> lock(self->event_mutex_);
        if (self->stopping_) return;
        ++self->image_event_generation_;
    }
    self->_notify_event();
}

bool AndroidMediaCodec::get_buffer_id(AHardwareBuffer *buffer, uint64_t &out_id) const {
    return buffer_cache_supported_.load() && query_hardware_buffer_id(buffer, out_id);
}

void AndroidMediaCodec::take_removed_buffer_ids(std::vector<uint64_t> &out_ids) {
    std::lock_guard<std::mutex> lock(removed_buffers_mutex_);
    out_ids.swap(removed_buffer_ids_);
}

void AndroidMediaCodec::_on_buffer_removed(void *context, AImageReader *,
                                            AHardwareBuffer *buffer) {
    auto *self = static_cast<AndroidMediaCodec *>(context);
    if (!self) return;

    std::lock_guard<std::mutex> callback_lock(self->callback_mutex_);
    if (!self->buffer_cache_supported_.load()) return;

    uint64_t buffer_id = 0;
    if (!query_hardware_buffer_id(buffer, buffer_id)) {
        // API 26-30 have removal callbacks but no documented stable ID API.
        // Retained imported memory keeps this opaque handle alive, so use the
        // same best-effort identity as the decode path on those releases.
        buffer_id = (uint64_t)buffer;
    }

    std::lock_guard<std::mutex> lock(self->removed_buffers_mutex_);
    self->removed_buffer_ids_.push_back(buffer_id);
}

AndroidMediaCodec::FeedResult AndroidMediaCodec::feed_packet(
        const uint8_t *data, size_t size, int64_t pts) {
    if (!data || size == 0 || !started_.load() || !codec_) {
        return FeedResult::ERROR;
    }

    size_t index = 0;
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if (stopping_ || async_error_ != AMEDIA_OK || !started_.load()) {
            return FeedResult::ERROR;
        }
        if (available_input_indices_.empty()) {
            return FeedResult::BACKPRESSURE;
        }
        index = available_input_indices_.front();
        available_input_indices_.pop_front();
    }

    size_t buffer_size = 0;
    uint8_t *buffer = AMediaCodec_getInputBuffer(codec_, index, &buffer_size);
    if (!buffer || buffer_size < size) {
        static int fail_count = 0;
        if (++fail_count <= 3) {
            NF_LOGE("AndroidMediaCodec", "getInputBuffer failed: buf=%p size=%zu needed=%zu",
                    (void *)buffer, buffer_size, size);
        }
        // Return the callback-owned index to the codec instead of stranding it.
        media_status_t return_status = AMediaCodec_queueInputBuffer(
            codec_, index, 0, 0, (uint64_t)pts, 0);
        if (return_status != AMEDIA_OK) {
            NF_LOGE("AndroidMediaCodec", "Failed to return unusable input buffer: %d",
                    return_status);
        }
        return FeedResult::ERROR;
    }

    memcpy(buffer, data, size);
    media_status_t status = AMediaCodec_queueInputBuffer(
        codec_, index, 0, size, (uint64_t)pts, 0);
    if (status != AMEDIA_OK) {
        static int fail_count = 0;
        if (++fail_count <= 3) {
            NF_LOGE("AndroidMediaCodec", "queueInputBuffer failed: %d", status);
        }
        return FeedResult::ERROR;
    }
    return FeedResult::QUEUED;
}

bool AndroidMediaCodec::configure_presentation_gate(bool enabled) {
    if (enabled && !external_surface_output_) return false;
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if(enabled && display_pacing_enabled_) return false;
        presentation_gate_.configure(enabled,steady_ns());
    }
    _notify_event();
    return true;
}

void AndroidMediaCodec::_disable_display_pacing_locked() {
    display_pacing_enabled_=false;
    display_xr_clock_=false;
    two_phase_enabled_=false;
    if(display_selected_) {
        available_output_events_.push_front(*display_selected_);
        display_selected_.reset();
    }
    auto queued=display_queue_.drain();
    for(auto &event:queued) available_output_events_.push_back(event);
}

bool AndroidMediaCodec::is_display_pacing_active() {
    std::lock_guard<std::mutex> lock(event_mutex_);
    return display_pacing_enabled_;
}

int AndroidMediaCodec::get_display_pacing_clock() {
    std::lock_guard<std::mutex> lock(event_mutex_);
    return display_pacing_enabled_ ? (display_xr_clock_ ? 1 : 0) : -1;
}

void AndroidMediaCodec::tick_xr_pacing() {
    bool notify=false;
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if(!started_.load() || stopping_ || !display_pacing_enabled_ || !display_xr_clock_) return;
        const auto now=steady_ns();
        last_display_tick_ns_=now;
        if(timing_trace_) timing_trace_->record(FrameTimingTrace::XrPacingTick,now);
        if(!display_selected_) {
            // Exactly one call per owning XR Surface poll. Do not apply the
            // Choreographer duplicate-vsync guard to genuine short XR frames.
            if(two_phase_enabled_) {
                // Release the newest held output; older ones, and any older
                // than an output that already went straight through, are surplus.
                int64_t stamp=now;
                while(auto held=display_queue_.on_frame(stamp++,true)) {
                    if(display_selected_) display_discarded_.push_back(*display_selected_);
                    display_selected_=held;
                }
                if(display_selected_ && display_selected_->info.presentationTimeUs<two_phase_last_direct_pts_us_) {
                    display_discarded_.push_back(*display_selected_);
                    display_selected_.reset();
                }
                if(display_selected_) display_selected_->surface_time_ns=now;
                if(display_selected_ || !display_discarded_.empty()) notify=true;
            } else {
                display_selected_=display_queue_.on_frame(now,true);
                if(display_selected_) {display_selected_->surface_time_ns=now;notify=true;}
            }
        } else if(timing_trace_) timing_trace_->record(FrameTimingTrace::DisplayWorkerBusy,1);
    }
    if(notify) _notify_event();
}

int AndroidMediaCodec::get_display_pacing_capacity() {
    std::lock_guard<std::mutex> lock(event_mutex_);
    return display_pacing_enabled_ ? display_queue_.capacity() : 0;
}

bool AndroidMediaCodec::configure_display_pacing(bool enabled, int queue_capacity, bool xr_clock, bool two_phase) {
    if(queue_capacity != 1 && queue_capacity != 2) return false;
    std::lock_guard<std::mutex> control(display_control_mutex_);
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if(enabled && (!started_.load() || stopping_ || !external_surface_output_ || presentation_gate_.enabled())) return false;
        _disable_display_pacing_locked();
    }
    // Never join a callback Looper while holding the codec event mutex.
    display_pacer_.stop();
    if(!enabled) { _notify_event(); return true; }
    auto weak=weak_from_this();
    if(weak.expired()) return false;
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if(!started_.load() || stopping_) return false;
        display_queue_.reset(frame_rate_, queue_capacity);
        for(auto &event:available_output_events_) {
            auto dropped=display_queue_.push(event);
            if(dropped) display_discarded_.push_back(*dropped);
        }
        available_output_events_.clear();
        display_pacing_enabled_=true;
        display_xr_clock_=xr_clock;
        two_phase_enabled_=two_phase && xr_clock;
        two_phase_.reset(); two_phase_last_direct_pts_us_=-1;
        display_start_ns_=steady_ns(); last_display_tick_ns_=0;
        if(timing_trace_) timing_trace_->surface_frames.enable();
    }
    const bool ready=display_pacer_.start([weak](int64_t frame_time) {
        if(auto codec=weak.lock()) codec->_display_tick(frame_time);
    });
    if(!ready) {
        std::lock_guard<std::mutex> lock(event_mutex_);
        _disable_display_pacing_locked();
    }
    _notify_event();
    return ready;
}

void AndroidMediaCodec::_display_tick(int64_t frame_time) {
    bool notify=false;
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        if(!started_.load() || stopping_ || !display_pacing_enabled_) return;
        const auto now=steady_ns();
        if(frame_time>0 && display_xr_clock_) {
            if(timing_trace_) timing_trace_->record(FrameTimingTrace::DisplayCallback,frame_time);
            return; // Handler remains a watchdog; XR poll owns queue selection.
        }
        if(frame_time>0) {
            last_display_tick_ns_=now;
            if(timing_trace_) timing_trace_->record(FrameTimingTrace::DisplayCallback,frame_time);
            if(!display_selected_) {
                display_selected_=display_queue_.on_frame(frame_time);
                if(display_selected_) { display_selected_->surface_time_ns=frame_time; notify=true; }
            } else if(timing_trace_) timing_trace_->record(FrameTimingTrace::DisplayWorkerBusy,1);
        } else if((last_display_tick_ns_ && now-last_display_tick_ns_>3*(1000000000LL/frame_rate_)) ||
                  (!last_display_tick_ns_ && now-display_start_ns_>500000000)) {
            // Handler heartbeat continues even if vsync stops during a pause.
            _disable_display_pacing_locked(); notify=true;
            if(timing_trace_) timing_trace_->record(FrameTimingTrace::DisplayPacingFallback,1);
        }
    }
    if(notify) _notify_event();
}

void AndroidMediaCodec::tick_presentation_gate(int64_t target, int64_t period) {
    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        presentation_gate_.tick(target,period,steady_ns());
    }
    _notify_event();
}

bool AndroidMediaCodec::dequeue_frame(NativeDecodedFrame &out_frame,
                                       int64_t timeout_us) {
    if (!started_.load() || !codec_ || (!reader_ && !external_surface_output_)) return false;

    const auto timeout = std::chrono::microseconds(timeout_us > 0 ? timeout_us : 0);
    const auto deadline = std::chrono::steady_clock::now() + timeout;

    {
        std::unique_lock<std::mutex> lock(event_mutex_);
        while(!display_discarded_.empty()) {
            const auto discarded=display_discarded_.front(); display_discarded_.pop_front();
            lock.unlock();
            const auto status=AMediaCodec_releaseOutputBuffer(codec_,discarded.index,false);
            if(timing_trace_) timing_trace_->record(FrameTimingTrace::OutputDiscarded,discarded.info.presentationTimeUs*1000);
            lock.lock();
            if(status!=AMEDIA_OK) { async_error_.store(status); return false; }
        }
        if(!pending_output_valid_ && display_pacing_enabled_) {
            if(display_selected_) {
                pending_output_=*display_selected_; display_selected_.reset(); pending_output_valid_=true;
            } else if(available_output_events_.empty()) return false;
        }
        if (!pending_output_valid_) {
            auto ready = [this] {
                return !available_output_events_.empty() || stopping_ ||
                       async_error_ != AMEDIA_OK || !started_.load();
            };
            if (!ready()) {
                if (timeout_us <= 0 || !event_cv_.wait_until(lock, deadline, ready)) {
                    return false;
                }
            }
            if (stopping_ || async_error_ != AMEDIA_OK || !started_.load() ||
                available_output_events_.empty()) {
                return false;
            }
            while (!available_output_events_.empty()) {
                const auto &front=available_output_events_.front();
                const bool gate_was_enabled=presentation_gate_.enabled();
                // EOS remains an ordinary codec control event.
                auto decision=(front.info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM)
                    ? PresentationGate::Present : presentation_gate_.decide(
                        available_output_events_.size(),front.ready_ns,steady_ns());
                if (gate_was_enabled && !presentation_gate_.enabled() && timing_trace_) {
                    timing_trace_->record(FrameTimingTrace::PresentationGateFallback,front.info.presentationTimeUs*1000);
                }
                if (decision==PresentationGate::Wait) return false;
                if (decision==PresentationGate::Present) break;
                const size_t dropped_index=front.index;
                available_output_events_.pop_front();
                lock.unlock();
                // Only the decode consumer releases callback-owned indices.
                const auto status=AMediaCodec_releaseOutputBuffer(codec_,dropped_index,false);
                lock.lock();
                if (status!=AMEDIA_OK) { async_error_.store(status); return false; }
            }
            if (available_output_events_.empty()) return false;
            pending_output_ = available_output_events_.front();
            available_output_events_.pop_front();
            pending_output_valid_ = true;
        }
    }

    if (pending_output_.info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) {
        media_status_t status = AMediaCodec_releaseOutputBuffer(
            codec_, pending_output_.index, false);
        if (status != AMEDIA_OK) {
            NF_LOGE("AndroidMediaCodec", "release EOS output failed: %d", status);
        }
        {
            std::lock_guard<std::mutex> lock(event_mutex_);
            pending_output_ = OutputEvent{};
            pending_output_valid_ = false;
        }
        eos_.store(true);
        return false;
    }

    if (!pending_output_.rendered) {
        const int64_t media_pts=pending_output_.info.presentationTimeUs*1000;
        if(timing_trace_) {
            // Some implementations preserve media PTS on the Surface; accept
            // that only when it is a verified released output identity.
            timing_trace_->surface_frames.remember(media_pts,media_pts);
            if(pending_output_.surface_time_ns) timing_trace_->surface_frames.remember(pending_output_.surface_time_ns,media_pts);
            if(pending_output_.surface_time_ns) timing_trace_->record(FrameTimingTrace::SurfaceTimestampAssigned,pending_output_.surface_time_ns);
        }
        if(timing_trace_) timing_trace_->record(FrameTimingTrace::SurfaceReleased,pending_output_.info.presentationTimeUs*1000);
        media_status_t status = pending_output_.surface_time_ns
            ? AMediaCodec_releaseOutputBufferAtTime(codec_,pending_output_.index,pending_output_.surface_time_ns)
            : AMediaCodec_releaseOutputBuffer(codec_,pending_output_.index,true);
        if (status != AMEDIA_OK) {
            NF_LOGE("AndroidMediaCodec", "releaseOutputBuffer failed: %d", status);
            std::lock_guard<std::mutex> lock(event_mutex_);
            pending_output_ = OutputEvent{};
            pending_output_valid_ = false;
            return false;
        }
        pending_output_.rendered = true;
    }

    if (external_surface_output_) {
        out_frame.pts = pending_output_.info.presentationTimeUs;
        out_frame.width = pending_output_.width;
        out_frame.height = pending_output_.height;
        out_frame.external_texture = true;
        {
            std::lock_guard<std::mutex> lock(event_mutex_);
            pending_output_ = OutputEvent{};
            pending_output_valid_ = false;
        }
        static int external_frame_count = 0;
        if (++external_frame_count <= 3) {
            NF_LOG("AndroidMediaCodec", "External SurfaceTexture frame #%d: %dx%d pts=%lld",
                   external_frame_count, out_frame.width, out_frame.height,
                   (long long)out_frame.pts);
        }
        return true;
    }

    AImage *image = nullptr;
    while (started_.load()) {
        uint64_t observed_generation = 0;
        {
            std::lock_guard<std::mutex> lock(event_mutex_);
            observed_generation = image_event_generation_;
        }

        media_status_t status = AImageReader_acquireLatestImage(reader_, &image);
        if (status == AMEDIA_OK && image) break;
        if (status != AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE) {
            static int image_fail_count = 0;
            if (++image_fail_count <= 3) {
                NF_LOGE("AndroidMediaCodec", "acquireLatestImage failed: %d", status);
            }
            return false;
        }

        if (timeout_us <= 0) return false;
        std::unique_lock<std::mutex> lock(event_mutex_);
        bool signaled = event_cv_.wait_until(lock, deadline, [this, observed_generation] {
            return image_event_generation_ != observed_generation || stopping_ ||
                   async_error_ != AMEDIA_OK || !started_.load();
        });
        if (!signaled || stopping_ || async_error_ != AMEDIA_OK || !started_.load()) {
            return false;
        }
    }

    if (!image) return false;

    AHardwareBuffer *buffer = nullptr;
    media_status_t status = AImage_getHardwareBuffer(image, &buffer);
    if (status != AMEDIA_OK || !buffer) {
        static int ahb_fail_count = 0;
        if (++ahb_fail_count <= 3) {
            NF_LOGE("AndroidMediaCodec", "AImage_getHardwareBuffer failed: %d", status);
        }
        AImage_delete(image);
        std::lock_guard<std::mutex> lock(event_mutex_);
        pending_output_ = OutputEvent{};
        pending_output_valid_ = false;
        return false;
    }

    AHardwareBuffer_acquire(buffer);
    out_frame.buffer = buffer;
    out_frame.pts = pending_output_.info.presentationTimeUs;
    out_frame.width = pending_output_.width;
    out_frame.height = pending_output_.height;
    out_frame.rgba = reader_outputs_rgba_;
    out_frame.image = image;

    {
        std::lock_guard<std::mutex> lock(event_mutex_);
        pending_output_ = OutputEvent{};
        pending_output_valid_ = false;
    }

    static int frame_count = 0;
    if (++frame_count <= 5) {
        NF_LOG("AndroidMediaCodec", "Frame ready: %dx%d pts=%lld buf=%p",
               out_frame.width, out_frame.height, (long long)out_frame.pts,
               (void *)buffer);
    }
    return true;
}

void AndroidMediaCodec::_release_frame_resources(NativeDecodedFrame &frame) {
    if (frame.image) {
        AImage_delete(frame.image);
        frame.image = nullptr;
    }
    if (frame.buffer) {
        AHardwareBuffer_release(frame.buffer);
        frame.buffer = nullptr;
    }
}

void AndroidMediaCodec::release_frame(NativeDecodedFrame &frame) {
    _release_frame_resources(frame);
}

} // namespace godot

#endif // __ANDROID__
