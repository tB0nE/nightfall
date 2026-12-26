#pragma once
// Virtual surround for headphones: each channel of a 5.1 or 7.1 stream plays
// as a speaker placed around the screen, heard through a spherical-head model
// (Brown and Duda, "A structural model for binaural sound synthesis", 1998):
// an interaural delay and a head-shadow filter per ear, plus a gentle
// high-frequency cut for speakers behind. No measured HRTF data is needed.
//
// The speakers stay where the screen is: set_screen_azimuth() gives the
// screen's direction relative to where the head faces. No Godot dependency,
// so the tests build anywhere (test/virtual_surround_test.cpp).
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>

namespace nightfall {

class VirtualSurround {
public:
    static constexpr int MAX_CHANNELS = 8;
    static constexpr int LFE = 3;

    // Moonlight's channel order: FL FR FC LFE BL BR (SL SR). Returns false for
    // layouts it doesn't place (anything but 6 or 8 channels).
    bool configure(int channels, int sample_rate) {
        channels_ = 0;
        if ((channels != 6 && channels != 8) || sample_rate < 8000) return false;
        channels_ = channels;
        rate_ = float(sample_rate);
        const float deg = 3.14159265f / 180.f;
        // ITU-R BS.775 placements, positive to the right.
        static const float five[6] = {-30, 30, 0, 0, -110, 110};
        static const float seven[8] = {-30, 30, 0, 0, -150, 150, -90, 90};
        static const float gain5[6] = {1, 1, .7071f, .5f, .7071f, .7071f};
        static const float gain7[8] = {1, 1, .7071f, .5f, .7071f, .7071f, .7071f, .7071f};
        for (int c = 0; c < channels; ++c) {
            azimuth_[c] = (channels == 6 ? five[c] : seven[c]) * deg;
            gain_[c] = channels == 6 ? gain5[c] : gain7[c];
        }
        for (auto &s : state_) s = {};
        history_.fill(0.f);
        write_ = 0;
        first_block_ = true;
        return true;
    }

    bool configured() const { return channels_ != 0; }

    // The screen's direction seen from the head, in radians: 0 straight ahead,
    // positive to the right. Safe to call from any thread.
    void set_screen_azimuth(float radians) {
        if (std::isfinite(radians)) screen_azimuth_.store(radians, std::memory_order_relaxed);
    }

    // in: frames of interleaved channels; out: frames of interleaved stereo.
    // gain is the user's volume boost (linear). It goes in before the one soft
    // limiter here: limiting first and boosting after would squash loud
    // passages twice and crackle at high boost.
    void process(const float *in, int frames, float *out, float gain = 1.f) {
        if (!channels_ || frames <= 0) return;
        const float turn = screen_azimuth_.load(std::memory_order_relaxed);
        for (int c = 0; c < channels_; ++c) {
            if (c == LFE) continue;
            for (int ear = 0; ear < 2; ++ear) {
                Path &p = state_[c].ear[ear];
                const Target t = target(azimuth_[c] + turn, ear);
                p.delay_from = first_block_ ? t.delay : p.delay_to;
                p.delay_to = t.delay;
                // Coefficients only: the filters keep their state, so no clicks.
                p.shadow.take(t.shadow);
                p.rear.take(t.rear);
            }
        }
        first_block_ = false;
        const float step = 1.f / float(frames);
        for (int i = 0; i < frames; ++i) {
            const float *x = in + i * channels_;
            float sum[2] = {0, 0};
            const float mix = (i + 1) * step;
            for (int c = 0; c < channels_; ++c) {
                const float v = x[c] * gain_[c];
                history_[size_t(c) * HISTORY + write_] = v;
                if (c == LFE) { sum[0] += v; sum[1] += v; continue; }
                for (int ear = 0; ear < 2; ++ear) {
                    Path &p = state_[c].ear[ear];
                    const float delay = p.delay_from + (p.delay_to - p.delay_from) * mix;
                    float s = p.shadow.run(read(c, delay));
                    s = p.rear.run(s);
                    sum[ear] += s;
                }
            }
            write_ = (write_ + 1) % HISTORY;
            out[i * 2] = soft_limit(sum[0] * OUTPUT_GAIN * gain);
            out[i * 2 + 1] = soft_limit(sum[1] * OUTPUT_GAIN * gain);
        }
    }

    // Exposed for tests: an ear's delay (samples) and its head-shadow
    // high-frequency gain for a source at this azimuth.
    float delay_samples(float azimuth, int ear) const { return target(azimuth, ear).delay; }
    float shadow_gain(float azimuth, int ear) const { return alpha(ear_angle(azimuth, ear)); }

private:
    static constexpr float HEAD_RADIUS = 0.0875f, SPEED_OF_SOUND = 343.f;
    static constexpr int HISTORY = 64; // Longest delay is about 32 samples at 48 kHz.
    // Every speaker reaches both ears, so the low end adds up; this keeps the
    // overall level near the old stereo mixdown.
    static constexpr float OUTPUT_GAIN = 0.6f;

    // First-order shelf from the bilinear transform of
    // (1 + a*s/(2*w0)) / (1 + s/(2*w0)): unity at DC, gain a at high frequency.
    struct Shelf {
        float b0 = 1, b1 = 0, a1 = 0, x1 = 0, y1 = 0;
        void set(float a, float w0, float rate) {
            const float k = rate / w0;
            b0 = (1 + a * k) / (1 + k); b1 = (1 - a * k) / (1 + k); a1 = (1 - k) / (1 + k);
        }
        void take(const Shelf &o) { b0 = o.b0; b1 = o.b1; a1 = o.a1; }
        float run(float x) { const float y = b0 * x + b1 * x1 - a1 * y1; x1 = x; y1 = y; return y; }
    };
    struct Path { Shelf shadow, rear; float delay_from = 0, delay_to = 0; };
    struct Speaker { Path ear[2]; };
    struct Target { float delay; Shelf shadow, rear; };

    // Angle between the source and the ear's axis, 0..pi. Ear 0 is the left
    // (at -90 degrees), ear 1 the right.
    static float ear_angle(float azimuth, int ear) {
        const float pi = 3.14159265f;
        float a = azimuth - (ear ? pi / 2 : -pi / 2);
        a = std::remainder(a, 2 * pi);
        return std::fabs(a);
    }
    // Brown and Duda's head-shadow coefficient: +6 dB facing the ear, -20 dB
    // at 150 degrees from it.
    static float alpha(float theta) {
        const float pi = 3.14159265f, alpha_min = 0.1f, theta_min = 150.f * pi / 180.f;
        return (1 + alpha_min / 2) + (1 - alpha_min / 2) * std::cos(theta / theta_min * pi);
    }
    Target target(float azimuth, int ear) const {
        const float pi = 3.14159265f, theta = ear_angle(azimuth, ear);
        const float a_c = HEAD_RADIUS / SPEED_OF_SOUND;
        // Brown and Duda's delay, shifted so the nearest ear hears it first at 0.
        const float t = theta < pi / 2 ? -a_c * std::cos(theta) : a_c * (theta - pi / 2);
        Target out{};
        out.delay = (a_c + t) * rate_;
        out.shadow = state_shelf(alpha(theta), SPEED_OF_SOUND / HEAD_RADIUS);
        // Behind the head the outer ear dulls high frequencies a little: up to
        // -6 dB above about 4 kHz, which helps tell front from back.
        const float behind = std::max(0.f, -std::cos(std::remainder(azimuth, 2 * pi)));
        out.rear = state_shelf(1.f - 0.5f * behind, 2 * pi * 4000.f);
        return out;
    }
    Shelf state_shelf(float a, float w0) const { Shelf s; s.set(a, w0, rate_); return s; }

    float read(int channel, float delay) const {
        const int whole = int(delay);
        const float frac = delay - float(whole);
        const float *h = history_.data() + size_t(channel) * HISTORY;
        const int i0 = (write_ - whole + HISTORY) % HISTORY;
        const int i1 = (i0 - 1 + HISTORY) % HISTORY;
        return h[i0] * (1 - frac) + h[i1] * frac;
    }
public:
    // The same limiter as the stereo volume boost (audio_renderer.cpp).
    static float soft_limit(float s) {
        const float knee = 0.8f, mag = std::fabs(s);
        if (mag <= knee) return s;
        return std::copysign(knee + (1 - knee) * std::tanh((mag - knee) / (1 - knee)), s);
    }
private:

    int channels_ = 0;
    float rate_ = 48000;
    float azimuth_[MAX_CHANNELS] = {}, gain_[MAX_CHANNELS] = {};
    std::array<Speaker, MAX_CHANNELS> state_{};
    std::array<float, MAX_CHANNELS * HISTORY> history_{};
    int write_ = 0;
    bool first_block_ = true;
    std::atomic<float> screen_azimuth_{0.f};
};

} // namespace nightfall
