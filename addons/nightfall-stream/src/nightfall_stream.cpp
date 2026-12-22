#include "nightfall_stream.h"
#include "video/stream_connection.h"
#include "video/ffmpeg_decoder.h"
#include "video/texture_uploader.h"
#include "video/pipewire_capture.h"
#include "video/dmabuf_importer.h"
#include "video/x11_capture.h"
#include "audio/audio_renderer.h"
#include "audio/pipewire_audio.h"
#include "audio/meteor_mic.h"
#include "input/input_bridge.h"
#include "config/computer_manager.h"
#include "config/config_manager.h"
#include "network/http_requester.h"

#include <godot_cpp/classes/timer.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include "nf_log.h"

#ifdef __ANDROID__
#include <dlfcn.h>
#include <jni.h>
#endif

using namespace godot;

#ifdef NIGHTFALL_HAS_X11
static bool is_wayland() {
    const char *xdg = getenv("XDG_SESSION_TYPE");
    if (xdg && strcmp(xdg, "wayland") == 0) return true;
    const char *wl = getenv("WAYLAND_DISPLAY");
    if (wl && wl[0]) return true;
    return false;
}
#endif

NightfallStream::NightfallStream() {}

NightfallStream::~NightfallStream() {
    shutting_down_ = true;
    _stop_stream(false);
    delete meteor_mic_;
    meteor_mic_ = nullptr;
    if (http_requester_) {
        memdelete(http_requester_);
        http_requester_ = nullptr;
    }
}

void NightfallStream::_notification(int what) {
    if (what == NOTIFICATION_EXIT_TREE) {
        // Stop while children still exist. Shutdown must not emit signals back
        // into a scene tree that is already being destroyed.
        shutting_down_ = true;
        _stop_stream(false);
    }
}

void NightfallStream::_ready() {
    shutting_down_ = false;
    set_process(true);
    config_manager_.instantiate();
    computer_manager_.instantiate();
    computer_manager_->set_config_manager(config_manager_.ptr());

    http_requester_ = memnew(HttpRequester);
    computer_manager_->set_http_requester(http_requester_);

    stream_connection_ = memnew(StreamConnection);
    add_child(stream_connection_);

    computer_manager_->set_parent_node(this);

    stream_connection_->connect("stream_started", callable_mp(this, &NightfallStream::_on_stream_started));
    stream_connection_->connect("stream_terminated", callable_mp(this, &NightfallStream::_on_stream_terminated));
    stream_connection_->connect("stage_starting", callable_mp(this, &NightfallStream::_on_stage_starting));
    stream_connection_->connect("stage_complete", callable_mp(this, &NightfallStream::_on_stage_complete));
    stream_connection_->connect("stage_failed", callable_mp(this, &NightfallStream::_on_stage_failed));
    stream_connection_->connect("connection_status_update", callable_mp(this, &NightfallStream::_on_connection_status_update));
    stream_connection_->connect("log_message", callable_mp(this, &NightfallStream::_on_log_message));
    stream_connection_->connect("h264_hw_upgraded", callable_mp(this, &NightfallStream::_on_h264_hw_upgraded));
    stream_connection_->connect("hdr_mode_changed", callable_mp(this, &NightfallStream::_on_hdr_mode_changed));
    stream_connection_->connect("controller_rumble", callable_mp(this, &NightfallStream::_on_controller_rumble));
    stream_connection_->connect("controller_trigger_rumble", callable_mp(this, &NightfallStream::_on_controller_trigger_rumble));
}

void NightfallStream::_process(double /*delta*/) {
    if (pipewire_capture_ && dmabuf_importer_ && pipewire_capture_->has_new_frame()) {
        PipeWireCapture::FrameData frame;
        if (pipewire_capture_->get_latest_frame(frame)) {
            dmabuf_importer_->import_frame(frame);
            pipewire_capture_->release_frame(frame.spa_buf_ptr);
        }
    }
    if (x11_capture_ && x11_capture_->has_new_frame()) {
        X11Capture::FrameData frame;
        if (x11_capture_->get_latest_frame(frame) && frame.data) {
            Ref<TextureUploader> uploader = get_texture_uploader();
            if (uploader.is_valid()) {
                static uint32_t last_w = 0, last_h = 0;
                if (last_w != frame.width || last_h != frame.height) {
                    last_w = frame.width;
                    last_h = frame.height;
                    uploader->setup_bgra(frame.width, frame.height);
                }
                // Convert X11 BGRA (B,G,R,X) to RGBA (R,G,B,A) in CPU.
                // Eliminates shader swizzle dependency entirely.
                uint32_t data_size = frame.width * frame.height * 4;
                std::vector<uint8_t> rgba(data_size);
                for (uint32_t y = 0; y < frame.height; y++) {
                    const uint8_t *src = frame.data + y * frame.stride;
                    uint8_t *dst = rgba.data() + y * frame.width * 4;
                    for (uint32_t x = 0; x < frame.width; x++) {
                        dst[x*4 + 0] = src[x*4 + 2]; // R from byte 2 (red)
                        dst[x*4 + 1] = src[x*4 + 1]; // G from byte 1 (green)
                        dst[x*4 + 2] = src[x*4 + 0]; // B from byte 0 (blue)
                        dst[x*4 + 3] = 0xFF;          // A = 255
                    }
                }
                uploader->update_from_raw_bgra(frame.width, frame.height, rgba.data(), data_size);
            }
            x11_capture_->release_frame();
        }
    }
}

void NightfallStream::set_restore_token(const String &token) {
    restore_token_ = token;
}

String NightfallStream::get_restore_token() const {
    return restore_token_;
}

String NightfallStream::get_version() const {
    return "2.0.0-alpha";
}

int NightfallStream::get_state() const {
    return (int)state_;
}

void NightfallStream::start_stream(const String &host, const Dictionary &server_info, const Dictionary &stream_config, bool disable_hw) {
    NF_LOG("NightfallStream", "start_stream: host=%s server_info_keys=%d stream_config_keys=%d state=%d stream_conn=%p",
        host.utf8().get_data(), (int)server_info.size(), (int)stream_config.size(), (int)state_, (void*)stream_connection_);
    // A retry keeps its attempt count (reset on a successful connection
    // instead), or max_reconnect_attempts_ could never be reached.
    bool is_retry = state_ == STATE_RECONNECTING;
    if (state_ == STATE_CONNECTING || state_ == STATE_CONNECTED) {
        stop_stream();
    }

    last_host_ = host;
    last_server_info_ = server_info.duplicate();
    last_stream_config_ = stream_config.duplicate();
    last_disable_hw_ = disable_hw;

    state_ = STATE_CONNECTING;
    if (!is_retry) {
        _reset_reconnect();
    }
    emit_signal("state_changed", (int)state_);

    // Set local_capture_mode so _cb_submit_decode_unit skips Sunshine frames
    // (avoiding texture corruption from YUV/BGRA conflict).
    // _cb_decoder_setup still runs normally to create the uploader's ShaderMaterial.
    stream_connection_->set_local_capture_mode(local_capture_mode_);
    stream_connection_->start(host, server_info, stream_config, disable_hw);

    if (local_capture_mode_) {
        // Ensure shader material exists on main thread so _setup_v2_yuv_rect()
        // can access it immediately when the stream starts.
        Ref<TextureUploader> uploader = get_texture_uploader();
        if (uploader.is_valid()) {
            uploader->ensure_shader_material();
        }

        // Mute Sunshine audio - audio is already on the machine
        Ref<AudioRenderer> audio = get_audio_renderer();
        if (audio.is_valid()) {
            audio->set_muted(true);
            NF_LOG("NightfallStream", "Audio muted (local capture mode)");
        }
#ifdef NIGHTFALL_HAS_X11
        if (!is_wayland()) {
            NF_LOG("NightfallStream", "Starting X11 SHM capture for local mode (X11 detected)");
            x11_capture_ = new X11Capture();
            if (!x11_capture_->start()) {
                NF_LOGE("NightfallStream", "X11 capture failed to start");
                delete x11_capture_;
                x11_capture_ = nullptr;
            }
        } else
#endif
        {
            NF_LOG("NightfallStream", "Starting PipeWire capture for local mode (Wayland detected)");
            pipewire_capture_ = new PipeWireCapture();
            dmabuf_importer_ = new DmaBufImporter(get_texture_uploader());
            pipewire_capture_->start(restore_token_.utf8().get_data());

            pipewire_audio_ = new PipeWireAudio(get_audio_renderer().ptr());
            pipewire_audio_->start();
        }
    }
}

void NightfallStream::stop_stream() {
    _stop_stream(!shutting_down_);
}

void NightfallStream::_stop_stream(bool notify) {
    if (state_ == STATE_IDLE) return;

    // Unmute audio
    Ref<AudioRenderer> audio = get_audio_renderer();
    if (audio.is_valid()) audio->set_muted(false);

    if (x11_capture_) {
        x11_capture_->stop();
        delete x11_capture_;
        x11_capture_ = nullptr;
    }
    if (pipewire_audio_) {
        pipewire_audio_->stop();
        delete pipewire_audio_;
        pipewire_audio_ = nullptr;
    }
    if (pipewire_capture_) {
        pipewire_capture_->stop();
        std::string tok = pipewire_capture_->get_restore_token();
        if (!tok.empty()) {
            restore_token_ = String(tok.c_str());
            if (notify) emit_signal("restore_token_updated", restore_token_);
        }
        delete pipewire_capture_;
        pipewire_capture_ = nullptr;
    }
    if (dmabuf_importer_) {
        delete dmabuf_importer_;
        dmabuf_importer_ = nullptr;
    }

    StreamState prev_state = state_;
    state_ = STATE_STOPPING;
    _reset_reconnect();
    if (notify) emit_signal("state_changed", (int)state_);

    if (stream_connection_) stream_connection_->stop();

    state_ = STATE_IDLE;
    if (notify) emit_signal("state_changed", (int)state_);
    if (notify && (prev_state == STATE_CONNECTED || prev_state == STATE_RECONNECTING)) {
        emit_signal("stream_terminated", 0, "Disconnected");
    }
}

int NightfallStream::probe_video_format(int codec_preference, bool disable_hw) {
    if (!stream_connection_) return 1;
    return stream_connection_->probe_video_format(codec_preference, disable_hw);
}

Dictionary NightfallStream::probe_all_video_formats() {
    if (!stream_connection_) {
        Dictionary result;
        result["h264"] = true;
        result["hevc"] = false;
        result["av1"] = false;
        result["raw"] = true;
        return result;
    }
    return stream_connection_->probe_all_video_formats();
}

int NightfallStream::get_server_codec_mode_support() const {
    if (!stream_connection_) return 0;
    return stream_connection_->get_server_codec_mode_support();
}

void NightfallStream::set_reconnect_via_launch(bool enabled) {
    reconnect_via_launch_ = enabled;
}

void NightfallStream::retry_reconnect() {
    if (state_ != STATE_RECONNECTING) return;
    if (reconnect_attempts_ < max_reconnect_attempts_) {
        _attempt_reconnect();
    } else {
        emit_signal("reconnect_failed");
    }
}

void NightfallStream::set_auto_reconnect(bool enabled) {
    auto_reconnect_ = enabled;
}

bool NightfallStream::get_auto_reconnect() const {
    return auto_reconnect_;
}

void NightfallStream::set_max_reconnect_attempts(int attempts) {
    max_reconnect_attempts_ = attempts;
}

int NightfallStream::get_max_reconnect_attempts() const {
    return max_reconnect_attempts_;
}

void NightfallStream::set_reconnect_delay_ms(int ms) {
    reconnect_delay_ms_ = ms;
}

int NightfallStream::get_reconnect_delay_ms() const {
    return reconnect_delay_ms_;
}

void NightfallStream::set_local_capture_mode(bool enabled) {
    local_capture_mode_ = enabled;
}

bool NightfallStream::get_local_capture_mode() const {
    return local_capture_mode_;
}

// Ground-truth diagnostic (2026-08-21, Linux vertical-click investigation) -
// surfaces the ACTUAL region x11_capture_ grabbed (offset + size within the
// X11 root window), so GDScript can compare it against what it assumes
// (resolutions[idx]/layout.frame_size) instead of trusting those blindly.
// {} (empty dict, all zero) when local capture isn't active - callers should
// treat that as "no region info available", not "0x0 capture region".
Dictionary NightfallStream::get_local_capture_region() const {
    Dictionary d;
    if (!x11_capture_) {
        d["width"] = 0;
        d["height"] = 0;
        d["x"] = 0;
        d["y"] = 0;
        return d;
    }
    d["width"] = (int)x11_capture_->get_width();
    d["height"] = (int)x11_capture_->get_height();
    d["x"] = x11_capture_->get_x_offset();
    d["y"] = x11_capture_->get_y_offset();
    return d;
}

Ref<FfmpegDecoder> NightfallStream::get_decoder() const {
    if (stream_connection_) return stream_connection_->get_decoder();
    return nullptr;
}

bool NightfallStream::configure_presentation_gate(bool enabled) {
    return stream_connection_ && stream_connection_->configure_presentation_gate(enabled);
}

bool NightfallStream::configure_display_pacing(bool enabled, int queue_capacity, bool xr_clock, bool two_phase) {
    return stream_connection_ ? stream_connection_->configure_display_pacing(enabled, queue_capacity, xr_clock, two_phase) : !enabled;
}
int NightfallStream::get_display_pacing_clock() {
    return stream_connection_ ? stream_connection_->get_display_pacing_clock() : -1;
}

int NightfallStream::get_display_pacing_capacity() {
    return stream_connection_ ? stream_connection_->get_display_pacing_capacity() : 0;
}

bool NightfallStream::is_display_pacing_active() {
    return stream_connection_ && stream_connection_->is_display_pacing_active();
}

void NightfallStream::tick_presentation_gate(int64_t target, int64_t period) {
    if (stream_connection_) stream_connection_->tick_presentation_gate(target,period);
}

Ref<TextureUploader> NightfallStream::get_texture_uploader() const {
    if (stream_connection_) return stream_connection_->get_texture_uploader();
    return nullptr;
}

Ref<ShaderMaterial> NightfallStream::get_shader_material() const {
    if (stream_connection_) return stream_connection_->get_shader_material();
    return nullptr;
}

String NightfallStream::start_meteor_mic(const String &host, int port, const String &meteor_key, bool opus) {
    if (!meteor_mic_) meteor_mic_ = new MeteorMic();
    return String::utf8(meteor_mic_->start(host.utf8().get_data(), port, meteor_key.utf8().get_data(), opus).c_str());
}

void NightfallStream::stop_meteor_mic() {
    if (meteor_mic_) meteor_mic_->stop();
}

void NightfallStream::set_meteor_mic_muted(bool muted) {
    if (!meteor_mic_) meteor_mic_ = new MeteorMic();
    meteor_mic_->set_muted(muted);
}

Dictionary NightfallStream::get_meteor_mic_status() const {
    Dictionary status;
    status["running"] = meteor_mic_ && meteor_mic_->is_running();
    status["muted"] = meteor_mic_ && meteor_mic_->is_muted();
    status["packets"] = meteor_mic_ ? static_cast<int64_t>(meteor_mic_->packets_sent()) : 0;
    status["level"] = meteor_mic_ ? meteor_mic_->level() : 0.0f;
    status["error"] = meteor_mic_ ? String::utf8(meteor_mic_->error().c_str()) : String();
    return status;
}

Ref<AudioRenderer> NightfallStream::get_audio_renderer() const {
    if (stream_connection_) return stream_connection_->get_audio_renderer();
    return nullptr;
}

Ref<InputBridge> NightfallStream::get_input_bridge() const {
    if (stream_connection_) return stream_connection_->get_input_bridge();
    return nullptr;
}

Ref<DepthBridge> NightfallStream::get_depth_bridge() const {
    if (stream_connection_) return stream_connection_->get_depth_bridge();
    return nullptr;
}

int NightfallStream::get_frames_dropped() const {
    if (stream_connection_) return stream_connection_->get_frames_dropped();
    return 0;
}

int NightfallStream::get_presented_frame_number() const {
    if (stream_connection_) return stream_connection_->get_presented_frame_number();
    return 0;
}

int NightfallStream::get_frames_decoded() const {
    if (stream_connection_) return stream_connection_->get_frames_decoded();
    return 0;
}

int NightfallStream::get_decode_queue_size() const {
    if (stream_connection_) return stream_connection_->get_decode_queue_size();
    return 0;
}

int NightfallStream::get_last_frame_latency_us() const {
    if (stream_connection_) return stream_connection_->get_last_frame_latency_us();
    return 0;
}

Dictionary NightfallStream::get_multipath_packets() const {
    if (stream_connection_) return stream_connection_->get_multipath_packets();
    return Dictionary();
}

int NightfallStream::get_network_latency_ms() const {
    if (stream_connection_) return stream_connection_->get_network_latency_ms();
    return -1;
}

Dictionary NightfallStream::take_performance_stats() {
    if (stream_connection_) return stream_connection_->take_performance_stats();
    return Dictionary();
}

bool NightfallStream::is_display_ready() const {
    if (stream_connection_) return stream_connection_->is_display_ready();
    return false;
}

// One-off diagnostic: queries the real on-device H.264/HEVC hardware decoder
// limits via MediaCodecInfo.CodecCapabilities.VideoCapabilities (see
// GodotApp.getCodecCapabilitiesInfo()), rather than inferring them from trial
// and error. Not on any hot path - call once from GDScript and read the result
// from logcat/the returned string.
// Pre-existing Linux-build bug (found 2026-08-20 while adding native AI-3D
// depth on Linux, unrelated to that work) - JavaVM/jclass were declared here
// unconditionally, with only the FUNCTION BODY below guarded by
// #ifdef __ANDROID__. On Android something else transitively pulls in
// <jni.h> before this point so it happened to compile; on Linux nothing ever
// defines those types at all, failing the whole target's build outright.
#ifdef __ANDROID__
extern JavaVM *nightfall_get_jvm();
extern jclass nightfall_get_godot_app_class();
#endif

String NightfallStream::get_codec_capabilities_info() const {
#ifdef __ANDROID__
    JavaVM *vm = nightfall_get_jvm();
    if (!vm) return "ERROR: no JavaVM (initializeMoonlightJNI not called yet?)";

    JNIEnv *env = nullptr;
    jint res = vm->GetEnv((void **)&env, JNI_VERSION_1_6);
    if (res == JNI_EDETACHED) {
        if (vm->AttachCurrentThread(&env, nullptr) != JNI_OK || !env) {
            return "ERROR: AttachCurrentThread failed";
        }
    } else if (res != JNI_OK || !env) {
        return "ERROR: GetEnv failed";
    }

    // Use the class reference cached at Java-static-init time (see
    // initializeMoonlightJNI in ffmpeg_decoder.cpp) instead of calling
    // FindClass("com/godot/game/GodotApp") here - this runs on whatever thread
    // GDScript happens to be on (Godot's own native engine thread, not one the
    // JVM created), and FindClass from that context can't see the app's
    // classloader; it doesn't fail cleanly, it hangs the whole app.
    jclass app_class = nightfall_get_godot_app_class();
    if (!app_class) return "ERROR: GodotApp class not cached (initializeMoonlightJNI not called yet?)";

    jmethodID method = env->GetStaticMethodID(app_class, "getCodecCapabilitiesInfo", "()Ljava/lang/String;");
    if (!method) {
        return "ERROR: getCodecCapabilitiesInfo method not found";
    }

    jstring result_jstr = (jstring)env->CallStaticObjectMethod(app_class, method);
    String result = "ERROR: null result";
    if (result_jstr) {
        const char *chars = env->GetStringUTFChars(result_jstr, nullptr);
        if (chars) {
            result = String(chars);
            env->ReleaseStringUTFChars(result_jstr, chars);
        }
        env->DeleteLocalRef(result_jstr);
    }
    // app_class is the cached global ref (see above) - not ours to delete.
    return result;
#else
    return "Not supported on this platform";
#endif
}

String NightfallStream::get_decoder_name() const {
    if (stream_connection_) return stream_connection_->get_decoder_name();
    return "";
}

int NightfallStream::get_video_width() const {
    if (stream_connection_) return stream_connection_->get_video_width();
    return 0;
}

int NightfallStream::get_video_height() const {
    if (stream_connection_) return stream_connection_->get_video_height();
    return 0;
}

bool NightfallStream::is_hw_decode() const {
    if (stream_connection_) return stream_connection_->is_hw_decode();
    return false;
}

String NightfallStream::get_decode_mode() const {
    if (stream_connection_) return stream_connection_->get_decode_mode();
    return "SW";
}

String NightfallStream::get_error_string(int error_code) {
    return StreamConnection::get_error_string(error_code);
}

Object *NightfallStream::get_computer_manager() const {
    return computer_manager_.ptr();
}

Object *NightfallStream::get_config_manager() const {
    return config_manager_.ptr();
}

Object *NightfallStream::get_stream_connection() const {
    return stream_connection_;
}

void NightfallStream::_on_pair_completed(bool success, const String &msg) {
    if (shutting_down_) return;
    NF_LOG("NightfallStream", "_on_pair_completed: success=%d msg=%s", success, msg.utf8().get_data());
    emit_signal("pair_completed", success, msg);
}

void NightfallStream::_on_stream_started() {
    if (shutting_down_) return;
    NF_LOG("NightfallStream", "_on_stream_started");
    state_ = STATE_CONNECTED;
    _reset_reconnect();
    emit_signal("state_changed", (int)state_);
    emit_signal("stream_started");
}

void NightfallStream::_on_stream_terminated(int error_code, const String &error_message) {
    if (shutting_down_) return;
    // A stop interrupts a connection in progress, and its error arrives after the
    // stop has finished. That was asked for, so it isn't a failure to retry.
    if (state_ == STATE_STOPPING || state_ == STATE_IDLE) return;

    state_ = STATE_DISCONNECTED;
    emit_signal("state_changed", (int)state_);
    emit_signal("stream_terminated", error_code, error_message);

    if (error_code == 0) return;

    if (reconnect_timer_) {
        // Second report of the same failure; a retry is already pending.
        state_ = STATE_RECONNECTING;
        emit_signal("state_changed", (int)state_);
        return;
    }
    if (auto_reconnect_ && reconnect_attempts_ < max_reconnect_attempts_) {
        state_ = STATE_RECONNECTING;
        emit_signal("state_changed", (int)state_);
        emit_signal("reconnect_attempt", reconnect_attempts_ + 1, max_reconnect_attempts_);
        _attempt_reconnect();
    } else if (reconnect_attempts_ >= max_reconnect_attempts_) {
        emit_signal("reconnect_failed");
    }
}

void NightfallStream::_on_stage_starting(const String &stage_name) {
    if (shutting_down_) return;
    current_stage_ = stage_name;
    emit_signal("stage_starting", stage_name);
}

void NightfallStream::_on_stage_complete(const String &stage_name) {
    if (shutting_down_) return;
    emit_signal("stage_complete", stage_name);
}

void NightfallStream::_on_stage_failed(const String &stage_name, int error_code) {
    if (shutting_down_) return;
    emit_signal("stage_failed", stage_name, error_code);

    if (reconnect_timer_) {
        // Second report of the same failure; a retry is already pending.
        state_ = STATE_RECONNECTING;
        emit_signal("state_changed", (int)state_);
        return;
    }
    if (auto_reconnect_ && reconnect_attempts_ < max_reconnect_attempts_) {
        state_ = STATE_RECONNECTING;
        emit_signal("state_changed", (int)state_);
        emit_signal("reconnect_attempt", reconnect_attempts_ + 1, max_reconnect_attempts_);
        _attempt_reconnect();
    } else if (reconnect_attempts_ >= max_reconnect_attempts_) {
        emit_signal("reconnect_failed");
    }
}

void NightfallStream::_on_connection_status_update(int status) {
    if (shutting_down_) return;
    emit_signal("connection_status_update", status);
}

void NightfallStream::_on_log_message(const String &message) {
    if (shutting_down_) return;
    emit_signal("log_message", message);
}

void NightfallStream::_on_h264_hw_upgraded() {
    if (shutting_down_) return;
    emit_signal("h264_hw_upgraded");
}

void NightfallStream::_on_hdr_mode_changed(bool hdr_enabled, const Dictionary &metadata) {
    if (shutting_down_) return;
    emit_signal("hdr_mode_changed", hdr_enabled, metadata);
}

void NightfallStream::_on_controller_rumble(int controller, int low_freq, int high_freq) {
    if (shutting_down_) return;
    emit_signal("controller_rumble", controller, low_freq, high_freq);
}

void NightfallStream::_on_controller_trigger_rumble(int controller, int left_motor, int right_motor) {
    if (shutting_down_) return;
    emit_signal("controller_trigger_rumble", controller, left_motor, right_motor);
}

void NightfallStream::_attempt_reconnect() {
    // One failed connection reports both stage_failed and stream_terminated;
    // only the first should schedule (and count) a retry.
    if (reconnect_timer_) {
        return;
    }
    reconnect_attempts_++;

    int delay = reconnect_delay_ms_;
    for (int i = 1; i < reconnect_attempts_; i++) {
        delay *= 2;
        if (delay > 30000) { delay = 30000; break; }
    }

    NF_LOG("NightfallStream", "Reconnect attempt %d/%d in %dms", reconnect_attempts_, max_reconnect_attempts_, delay);

    call_deferred("emit_signal", "reconnect_scheduled", reconnect_attempts_, max_reconnect_attempts_, delay);

    if (reconnect_timer_) {
        reconnect_timer_->stop();
        reconnect_timer_->queue_free();
        reconnect_timer_ = nullptr;
    }
    reconnect_timer_ = memnew(Timer);
    reconnect_timer_->set_wait_time((double)delay / 1000.0);
    reconnect_timer_->set_one_shot(true);
    add_child(reconnect_timer_);
    reconnect_timer_->connect("timeout", callable_mp(this, &NightfallStream::_on_reconnect_timeout));
    reconnect_timer_->start();
}

void NightfallStream::_on_reconnect_timeout() {
    if (shutting_down_) return;
    if (reconnect_timer_) {
        reconnect_timer_->queue_free();
        reconnect_timer_ = nullptr;
    }
    _do_reconnect();
}

void NightfallStream::_do_reconnect() {
    if (state_ != STATE_RECONNECTING) return;
    if (reconnect_via_launch_) {
        NF_LOG("NightfallStream", "_do_reconnect: requesting relaunch (attempt %d/%d)", reconnect_attempts_, max_reconnect_attempts_);
        emit_signal("reconnect_requested", reconnect_attempts_, max_reconnect_attempts_);
        return;
    }
    NF_LOG("NightfallStream", "_do_reconnect: last_host_=%s last_server_info_keys=%d last_stream_config_keys=%d",
        last_host_.utf8().get_data(), (int)last_server_info_.size(), (int)last_stream_config_.size());
    // Copies: start_stream() reassigns last_* from its by-reference
    // arguments, and godot-cpp's String/Dictionary assignment is not
    // self-assignment safe - passing the members directly wiped last_host_
    // after the first retry, so every later attempt connected to "".
    String host = last_host_;
    Dictionary server_info = last_server_info_;
    Dictionary stream_config = last_stream_config_;
    start_stream(host, server_info, stream_config, last_disable_hw_);
}

void NightfallStream::_reset_reconnect() {
    reconnect_attempts_ = 0;
    if (reconnect_timer_) {
        reconnect_timer_->stop();
        reconnect_timer_->queue_free();
        reconnect_timer_ = nullptr;
    }
}

void NightfallStream::_bind_methods() {
    BIND_ENUM_CONSTANT(STATE_IDLE);
    BIND_ENUM_CONSTANT(STATE_CONNECTING);
    BIND_ENUM_CONSTANT(STATE_CONNECTED);
    BIND_ENUM_CONSTANT(STATE_DISCONNECTED);
    BIND_ENUM_CONSTANT(STATE_RECONNECTING);
    BIND_ENUM_CONSTANT(STATE_STOPPING);

    ClassDB::bind_method(D_METHOD("get_version"), &NightfallStream::get_version);
    ClassDB::bind_method(D_METHOD("get_state"), &NightfallStream::get_state);

    ClassDB::bind_method(D_METHOD("start_stream", "host", "server_info", "stream_config", "disable_hw"), &NightfallStream::start_stream, DEFVAL(false));
    ClassDB::bind_method(D_METHOD("stop_stream"), &NightfallStream::stop_stream);
    ClassDB::bind_method(D_METHOD("probe_video_format", "codec_preference", "disable_hw"), &NightfallStream::probe_video_format);
    ClassDB::bind_method(D_METHOD("probe_all_video_formats"), &NightfallStream::probe_all_video_formats);
    ClassDB::bind_method(D_METHOD("get_server_codec_mode_support"), &NightfallStream::get_server_codec_mode_support);

    ClassDB::bind_method(D_METHOD("set_auto_reconnect", "enabled"), &NightfallStream::set_auto_reconnect);
    ClassDB::bind_method(D_METHOD("set_reconnect_via_launch", "enabled"), &NightfallStream::set_reconnect_via_launch);
    ClassDB::bind_method(D_METHOD("retry_reconnect"), &NightfallStream::retry_reconnect);
    ClassDB::bind_method(D_METHOD("get_auto_reconnect"), &NightfallStream::get_auto_reconnect);
    ClassDB::bind_method(D_METHOD("set_max_reconnect_attempts", "attempts"), &NightfallStream::set_max_reconnect_attempts);
    ClassDB::bind_method(D_METHOD("get_max_reconnect_attempts"), &NightfallStream::get_max_reconnect_attempts);
    ClassDB::bind_method(D_METHOD("set_reconnect_delay_ms", "ms"), &NightfallStream::set_reconnect_delay_ms);
    ClassDB::bind_method(D_METHOD("get_reconnect_delay_ms"), &NightfallStream::get_reconnect_delay_ms);
    ClassDB::bind_method(D_METHOD("set_local_capture_mode", "enabled"), &NightfallStream::set_local_capture_mode);
    ClassDB::bind_method(D_METHOD("get_local_capture_mode"), &NightfallStream::get_local_capture_mode);
    ClassDB::bind_method(D_METHOD("get_local_capture_region"), &NightfallStream::get_local_capture_region);
    ClassDB::bind_method(D_METHOD("set_restore_token", "token"), &NightfallStream::set_restore_token);
    ClassDB::bind_method(D_METHOD("get_restore_token"), &NightfallStream::get_restore_token);

    ClassDB::bind_method(D_METHOD("get_decoder"), &NightfallStream::get_decoder);
    ClassDB::bind_method(D_METHOD("get_texture_uploader"), &NightfallStream::get_texture_uploader);
    ClassDB::bind_method(D_METHOD("configure_presentation_gate", "enabled"), &NightfallStream::configure_presentation_gate);
    ClassDB::bind_method(D_METHOD("configure_display_pacing", "enabled", "queue_capacity", "xr_clock", "two_phase"), &NightfallStream::configure_display_pacing, DEFVAL(2), DEFVAL(false), DEFVAL(false));
    ClassDB::bind_method(D_METHOD("get_display_pacing_capacity"), &NightfallStream::get_display_pacing_capacity);
    ClassDB::bind_method(D_METHOD("get_display_pacing_clock"), &NightfallStream::get_display_pacing_clock);
    ClassDB::bind_method(D_METHOD("is_display_pacing_active"), &NightfallStream::is_display_pacing_active);
    ClassDB::bind_method(D_METHOD("tick_presentation_gate", "target", "period"), &NightfallStream::tick_presentation_gate);
    ClassDB::bind_method(D_METHOD("get_shader_material"), &NightfallStream::get_shader_material);
    ClassDB::bind_method(D_METHOD("get_audio_renderer"), &NightfallStream::get_audio_renderer);
    ClassDB::bind_method(D_METHOD("start_meteor_mic", "host", "port", "meteor_key", "opus"), &NightfallStream::start_meteor_mic);
    ClassDB::bind_method(D_METHOD("stop_meteor_mic"), &NightfallStream::stop_meteor_mic);
    ClassDB::bind_method(D_METHOD("set_meteor_mic_muted", "muted"), &NightfallStream::set_meteor_mic_muted);
    ClassDB::bind_method(D_METHOD("get_meteor_mic_status"), &NightfallStream::get_meteor_mic_status);
    ClassDB::bind_method(D_METHOD("get_input_bridge"), &NightfallStream::get_input_bridge);
    ClassDB::bind_method(D_METHOD("get_depth_bridge"), &NightfallStream::get_depth_bridge);
    ClassDB::bind_method(D_METHOD("get_frames_dropped"), &NightfallStream::get_frames_dropped);
    ClassDB::bind_method(D_METHOD("get_frames_decoded"), &NightfallStream::get_frames_decoded);
    ClassDB::bind_method(D_METHOD("get_presented_frame_number"), &NightfallStream::get_presented_frame_number);
    ClassDB::bind_method(D_METHOD("get_decode_queue_size"), &NightfallStream::get_decode_queue_size);
    ClassDB::bind_method(D_METHOD("get_last_frame_latency_us"), &NightfallStream::get_last_frame_latency_us);
    ClassDB::bind_method(D_METHOD("get_network_latency_ms"), &NightfallStream::get_network_latency_ms);
    ClassDB::bind_method(D_METHOD("get_multipath_packets"), &NightfallStream::get_multipath_packets);
    ClassDB::bind_method(D_METHOD("take_performance_stats"), &NightfallStream::take_performance_stats);
    ClassDB::bind_method(D_METHOD("is_display_ready"), &NightfallStream::is_display_ready);
    ClassDB::bind_method(D_METHOD("get_codec_capabilities_info"), &NightfallStream::get_codec_capabilities_info);
    ClassDB::bind_method(D_METHOD("get_decoder_name"), &NightfallStream::get_decoder_name);
    ClassDB::bind_method(D_METHOD("get_video_width"), &NightfallStream::get_video_width);
    ClassDB::bind_method(D_METHOD("get_video_height"), &NightfallStream::get_video_height);
    ClassDB::bind_method(D_METHOD("is_hw_decode"), &NightfallStream::is_hw_decode);
    ClassDB::bind_method(D_METHOD("get_decode_mode"), &NightfallStream::get_decode_mode);
    ClassDB::bind_static_method("NightfallStream", D_METHOD("get_error_string", "error_code"), &NightfallStream::get_error_string);
    ClassDB::bind_method(D_METHOD("get_computer_manager"), &NightfallStream::get_computer_manager);
    ClassDB::bind_method(D_METHOD("get_config_manager"), &NightfallStream::get_config_manager);
    ClassDB::bind_method(D_METHOD("get_stream_connection"), &NightfallStream::get_stream_connection);
    ClassDB::bind_method(D_METHOD("_on_pair_completed", "success", "message"), &NightfallStream::_on_pair_completed);
    ClassDB::bind_method(D_METHOD("_on_log_message", "message"), &NightfallStream::_on_log_message);
    ClassDB::bind_method(D_METHOD("_on_h264_hw_upgraded"), &NightfallStream::_on_h264_hw_upgraded);

    ADD_PROPERTY(PropertyInfo(Variant::BOOL, "auto_reconnect"), "set_auto_reconnect", "get_auto_reconnect");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "max_reconnect_attempts"), "set_max_reconnect_attempts", "get_max_reconnect_attempts");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "reconnect_delay_ms"), "set_reconnect_delay_ms", "get_reconnect_delay_ms");
    ADD_PROPERTY(PropertyInfo(Variant::BOOL, "local_capture_mode"), "set_local_capture_mode", "get_local_capture_mode");
    ADD_PROPERTY(PropertyInfo(Variant::STRING, "restore_token"), "set_restore_token", "get_restore_token");

    ADD_SIGNAL(MethodInfo("state_changed", PropertyInfo(Variant::INT, "state")));
    ADD_SIGNAL(MethodInfo("stream_started"));
    ADD_SIGNAL(MethodInfo("stream_terminated", PropertyInfo(Variant::INT, "error_code"), PropertyInfo(Variant::STRING, "error_message")));
    ADD_SIGNAL(MethodInfo("restore_token_updated", PropertyInfo(Variant::STRING, "token")));
    ADD_SIGNAL(MethodInfo("stage_starting", PropertyInfo(Variant::STRING, "stage_name")));
    ADD_SIGNAL(MethodInfo("stage_complete", PropertyInfo(Variant::STRING, "stage_name")));
    ADD_SIGNAL(MethodInfo("stage_failed", PropertyInfo(Variant::STRING, "stage_name"), PropertyInfo(Variant::INT, "error_code")));
    ADD_SIGNAL(MethodInfo("connection_status_update", PropertyInfo(Variant::INT, "status")));
    ADD_SIGNAL(MethodInfo("reconnect_scheduled", PropertyInfo(Variant::INT, "attempt"), PropertyInfo(Variant::INT, "max_attempts"), PropertyInfo(Variant::INT, "delay_ms")));
    ADD_SIGNAL(MethodInfo("reconnect_attempt", PropertyInfo(Variant::INT, "attempt"), PropertyInfo(Variant::INT, "max_attempts")));
    ADD_SIGNAL(MethodInfo("reconnect_failed"));
    ADD_SIGNAL(MethodInfo("reconnect_requested", PropertyInfo(Variant::INT, "attempt"), PropertyInfo(Variant::INT, "max_attempts")));
    ADD_SIGNAL(MethodInfo("pair_completed", PropertyInfo(Variant::BOOL, "success"), PropertyInfo(Variant::STRING, "message")));
    ADD_SIGNAL(MethodInfo("log_message", PropertyInfo(Variant::STRING, "message")));
    ADD_SIGNAL(MethodInfo("h264_hw_upgraded"));
    ADD_SIGNAL(MethodInfo("hdr_mode_changed", PropertyInfo(Variant::BOOL, "hdr_enabled"), PropertyInfo(Variant::DICTIONARY, "metadata")));
    ADD_SIGNAL(MethodInfo("controller_rumble", PropertyInfo(Variant::INT, "controller"), PropertyInfo(Variant::INT, "low_freq"), PropertyInfo(Variant::INT, "high_freq")));
    ADD_SIGNAL(MethodInfo("controller_trigger_rumble", PropertyInfo(Variant::INT, "controller"), PropertyInfo(Variant::INT, "left_motor"), PropertyInfo(Variant::INT, "right_motor")));
}
