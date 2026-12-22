#pragma once

#include "config/config_manager.h"
#include "config/computer_manager.h"
#include "video/depth_bridge.h"
#include <godot_cpp/classes/node.hpp>
#include <godot_cpp/classes/timer.hpp>
#include <godot_cpp/classes/shader_material.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <atomic>

namespace godot {

class StreamConnection;
class FfmpegDecoder;
class TextureUploader;
class AudioRenderer;
class InputBridge;
class PipeWireCapture;
class DmaBufImporter;
class PipeWireAudio;
class X11Capture;
class MeteorMic;

class NightfallStream : public Node {
    GDCLASS(NightfallStream, Node);

public:
    enum StreamState {
        STATE_IDLE = 0,
        STATE_CONNECTING = 1,
        STATE_CONNECTED = 2,
        STATE_DISCONNECTED = 3,
        STATE_RECONNECTING = 4,
        STATE_STOPPING = 5
    };

    NightfallStream();
    ~NightfallStream();

    void _ready() override;
    void _process(double delta) override;

    String get_version() const;
    int get_state() const;

    void start_stream(const String &host, const Dictionary &server_info, const Dictionary &stream_config, bool disable_hw = false);
    void stop_stream();

    int probe_video_format(int codec_preference, bool disable_hw);
    Dictionary probe_all_video_formats();
    int get_server_codec_mode_support() const;

    void set_auto_reconnect(bool enabled);
    // When enabled, a due retry emits reconnect_requested instead of
    // replaying the previous LiStartConnection: Sunshine discards an RTSP
    // session once its stream ends, so a retry needs a fresh /resume launch,
    // which only the script side knows how to perform.
    void set_reconnect_via_launch(bool enabled);
    // Called by the script side when its relaunch failed before a stream
    // could start; schedules the next attempt or reports reconnect_failed.
    void retry_reconnect();
    bool get_auto_reconnect() const;
    void set_max_reconnect_attempts(int attempts);
    int get_max_reconnect_attempts() const;
    void set_reconnect_delay_ms(int ms);
    int get_reconnect_delay_ms() const;

    void set_local_capture_mode(bool enabled);
    bool get_local_capture_mode() const;
    Dictionary get_local_capture_region() const;
    void set_restore_token(const String &token);
    String get_restore_token() const;

    Ref<FfmpegDecoder> get_decoder() const;
    Ref<TextureUploader> get_texture_uploader() const;
    bool configure_presentation_gate(bool enabled);
    bool configure_display_pacing(bool enabled, int queue_capacity = 2, bool xr_clock = false, bool two_phase = false);
    int get_display_pacing_clock();
    int get_display_pacing_capacity();
    bool is_display_pacing_active();
    void tick_presentation_gate(int64_t target, int64_t period);
    Ref<ShaderMaterial> get_shader_material() const;
    Ref<AudioRenderer> get_audio_renderer() const;
    Ref<InputBridge> get_input_bridge() const;
    Ref<DepthBridge> get_depth_bridge() const;

    int get_frames_dropped() const;
    int get_frames_decoded() const;
    int get_presented_frame_number() const;
    int get_decode_queue_size() const;
    int get_last_frame_latency_us() const;
    int get_network_latency_ms() const;
    Dictionary get_multipath_packets() const;
    Dictionary take_performance_stats();
    bool is_display_ready() const;
    String get_codec_capabilities_info() const;

    String get_decoder_name() const;
    int get_video_width() const;
    int get_video_height() const;
    bool is_hw_decode() const;
    String get_decode_mode() const;

    static String get_error_string(int error_code);

    // The headset microphone to Nightfall Meteor (audio/meteor_mic.h).
    // start_meteor_mic() returns an empty string, or why it couldn't start.
    // opus: send Opus rather than PCM (when Meteor's offer lists it).
    String start_meteor_mic(const String &host, int port, const String &meteor_key, bool opus);
    void stop_meteor_mic();
    void set_meteor_mic_muted(bool muted);
    // {running, muted, packets, level, error}
    Dictionary get_meteor_mic_status() const;

    Object *get_computer_manager() const;
    Object *get_config_manager() const;
    Object *get_stream_connection() const;

protected:
    static void _bind_methods();
    void _notification(int what);

private:
    void _stop_stream(bool notify);
    bool shutting_down_ = false;
    void _on_pair_completed(bool success, const String &msg);
    void _on_stream_started();
    void _on_stream_terminated(int error_code, const String &error_message);
    void _on_stage_starting(const String &stage_name);
    void _on_stage_complete(const String &stage_name);
    void _on_stage_failed(const String &stage_name, int error_code);
    void _on_connection_status_update(int status);
    void _on_log_message(const String &message);
    void _on_h264_hw_upgraded();
    void _on_hdr_mode_changed(bool hdr_enabled, const Dictionary &metadata);
    void _on_controller_rumble(int controller, int low_freq, int high_freq);
    void _on_controller_trigger_rumble(int controller, int left_motor, int right_motor);

    void _attempt_reconnect();
    void _reset_reconnect();
    void _do_reconnect();
    void _on_reconnect_timeout();

    StreamState state_ = STATE_IDLE;

    StreamConnection *stream_connection_ = nullptr;
    MeteorMic *meteor_mic_ = nullptr;
    Ref<NightfallComputerManager> computer_manager_;
    Ref<NightfallConfigManager> config_manager_;
    HttpRequester *http_requester_ = nullptr;

    String last_host_;
    Dictionary last_server_info_;
    Dictionary last_stream_config_;
    bool last_disable_hw_ = false;

    bool auto_reconnect_ = true;
    bool reconnect_via_launch_ = false;
    int max_reconnect_attempts_ = 5;
    int reconnect_delay_ms_ = 2000;
    int reconnect_attempts_ = 0;
    Timer *reconnect_timer_ = nullptr;

    bool local_capture_mode_ = false;
    String restore_token_;

    PipeWireCapture *pipewire_capture_ = nullptr;
    DmaBufImporter *dmabuf_importer_ = nullptr;
    PipeWireAudio *pipewire_audio_ = nullptr;
    X11Capture *x11_capture_ = nullptr;

    double stage_progress_ = 0.0;
    String current_stage_;
};

} // namespace godot

VARIANT_ENUM_CAST(godot::NightfallStream::StreamState);
