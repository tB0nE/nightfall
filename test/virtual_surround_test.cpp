// Run by test/run_native_unit_tests.sh.
#include "audio/virtual_surround.h"
#include <cassert>
#include <cstdio>
#include <vector>

using nightfall::VirtualSurround;

static const float PI = 3.14159265f, DEG = PI / 180.f;
static bool near(float a, float b, float e) { return std::fabs(a - b) <= e; }

// Plays one channel (the rest silent) through the renderer in 240-frame
// blocks, as Opus packets arrive, and returns the stereo output.
static std::vector<float> play(VirtualSurround &v, int channels, int channel, const std::vector<float> &signal, float turn = 0) {
    v.set_screen_azimuth(turn);
    std::vector<float> out(signal.size() * 2);
    const int block = 240;
    for (size_t start = 0; start < signal.size(); start += block) {
        const int n = int(std::min<size_t>(block, signal.size() - start));
        std::vector<float> in(size_t(n) * channels, 0.f);
        for (int i = 0; i < n; ++i) in[size_t(i) * channels + channel] = signal[start + i];
        v.process(in.data(), n, out.data() + start * 2);
    }
    return out;
}
static float energy(const std::vector<float> &stereo, int ear, size_t from = 0) {
    double e = 0;
    for (size_t i = from; i * 2 + ear < stereo.size(); ++i) e += double(stereo[i * 2 + ear]) * stereo[i * 2 + ear];
    return float(e);
}
static size_t first_peak(const std::vector<float> &stereo, int ear) {
    size_t best = 0;
    for (size_t i = 0; i * 2 + ear < stereo.size(); ++i)
        if (std::fabs(stereo[i * 2 + ear]) > std::fabs(stereo[best * 2 + ear])) best = i;
    return best;
}
static std::vector<float> tone(float hz, int frames, float level = 0.5f) {
    std::vector<float> s(static_cast<size_t>(frames));
    for (int i = 0; i < frames; ++i) s[size_t(i)] = level * std::sin(2 * PI * hz * float(i) / 48000.f);
    return s;
}

int main() {
    VirtualSurround v;
    assert(!v.configure(2, 48000) && !v.configured());
    assert(!v.configure(6, 0));
    assert(v.configure(8, 48000) && v.configure(6, 48000));

    // Interaural delay: equal for a source ahead, about 0.66 ms (32 samples at
    // 48 kHz) between the ears for one at the side.
    assert(near(v.delay_samples(0, 0), v.delay_samples(0, 1), 1e-3f));
    assert(near(v.delay_samples(90 * DEG, 1), 0, 1e-3f));
    assert(near(v.delay_samples(90 * DEG, 0), 0.0875f / 343.f * (1 + PI / 2) * 48000.f, 0.1f));
    // Head shadow: +6 dB facing the ear, -20 dB at 150 degrees from it.
    assert(near(v.shadow_gain(90 * DEG, 1), 2, 1e-3f));
    assert(near(v.shadow_gain(-60 * DEG, 1), 0.1f, 1e-3f));

    // An impulse from front left reaches the left ear first and louder.
    std::vector<float> impulse(960, 0.f); impulse[100] = 1;
    v.configure(6, 48000);
    auto fl = play(v, 6, 0, impulse);
    assert(first_peak(fl, 0) < first_peak(fl, 1));
    assert(energy(fl, 0) > 1.5f * energy(fl, 1));
    // The centre speaker is the same in both ears; so is the LFE.
    v.configure(6, 48000);
    auto centre = play(v, 6, 2, tone(1000, 4800));
    for (size_t i = 0; i < centre.size(); i += 2) assert(near(centre[i], centre[i + 1], 1e-5f));
    v.configure(6, 48000);
    auto lfe = play(v, 6, 3, tone(60, 4800));
    for (size_t i = 0; i < lfe.size(); i += 2) assert(near(lfe[i], lfe[i + 1], 1e-6f));

    // Turning the head left puts the screen, and front left, to the right.
    v.configure(6, 48000);
    auto turned = play(v, 6, 0, tone(4000, 9600), 90 * DEG);
    assert(energy(turned, 1, 2400) > 2 * energy(turned, 0, 2400));

    // Behind sounds duller than in front, at the same angle from the ear.
    v.configure(6, 48000);
    auto front = play(v, 6, 0, tone(8000, 9600), -40 * DEG);  // Front left lands at -70.
    v.configure(6, 48000);
    auto back = play(v, 6, 4, tone(8000, 9600));               // Back left at -110.
    assert(energy(back, 0, 2400) < 0.7f * energy(front, 0, 2400));

    // Low frequencies keep their level: every speaker reaches both ears.
    v.configure(6, 48000);
    std::vector<float> dc(4800, 0.5f);
    auto steady = play(v, 6, 0, dc);
    assert(near(steady[4000 * 2], 0.3f, 0.01f) && near(steady[4000 * 2 + 1], 0.3f, 0.01f));

    // Turning while playing doesn't click: no jump bigger than the tone itself makes.
    v.configure(8, 48000);
    auto sine = tone(440, 240);
    float worst = 0, previous = 0;
    std::vector<float> in(240 * 8), out(240 * 2);
    for (int block = 0; block < 200; ++block) {
        v.set_screen_azimuth(std::sin(block * 0.2f) * 1.5f);
        for (int i = 0; i < 240; ++i) {
            const float s = 0.5f * std::sin(2 * PI * 440.f * float(block * 240 + i) / 48000.f);
            for (int c = 0; c < 8; ++c) in[size_t(i) * 8 + c] = c == 0 ? s : 0;
        }
        v.process(in.data(), 240, out.data());
        for (int i = 0; i < 240; ++i) {
            if (block > 0 || i > 0) worst = std::max(worst, std::fabs(out[size_t(i) * 2] - previous));
            previous = out[size_t(i) * 2];
        }
    }
    assert(worst < 0.05f);

    // Everything at full scale stays finite and within range.
    v.configure(8, 48000);
    std::vector<float> loud(480 * 8, 1.f), stereo(480 * 2);
    v.process(loud.data(), 480, stereo.data());
    for (float s : stereo) assert(std::isfinite(s) && std::fabs(s) <= 1.f);
    v.set_screen_azimuth(NAN);
    v.process(loud.data(), 480, stereo.data());
    for (float s : stereo) assert(std::isfinite(s));

    // A boost goes in before the one limiter: a quiet signal comes out exactly
    // boosted, and a loud one is limited once, not limited and then boosted
    // into the limiter again.
    {
        VirtualSurround plain, boosted;
        plain.configure(6, 48000);
        boosted.configure(6, 48000);
        const float gain = std::pow(10.f, 12.f / 20.f);
        std::vector<float> quiet(480 * 6), a(480 * 2), b(480 * 2);
        for (int i = 0; i < 480; ++i) quiet[size_t(i) * 6] = 0.01f * std::sin(2 * PI * 440.f * float(i) / 48000.f);
        plain.process(quiet.data(), 480, a.data());
        boosted.process(quiet.data(), 480, b.data(), gain);
        for (int i = 0; i < 960; ++i) assert(std::fabs(b[size_t(i)] - a[size_t(i)] * gain) < 1e-5f);
        // Loud, on every channel: the boost acts like louder input into the
        // one limiter, never as a second limiter after it.
        plain.configure(6, 48000);
        boosted.configure(6, 48000);
        std::vector<float> hot(480 * 6), louder(480 * 6);
        for (int i = 0; i < 480; ++i)
            for (int c = 0; c < 6; ++c) {
                hot[size_t(i) * 6 + c] = 0.9f * std::sin(2 * PI * (220.f + 110.f * float(c)) * float(i) / 48000.f);
                louder[size_t(i) * 6 + c] = hot[size_t(i) * 6 + c] * gain;
            }
        plain.process(louder.data(), 480, a.data());
        boosted.process(hot.data(), 480, b.data(), gain);
        for (int i = 0; i < 960; ++i) {
            assert(std::fabs(b[size_t(i)] - a[size_t(i)]) < 1e-4f);
            assert(std::isfinite(b[size_t(i)]) && std::fabs(b[size_t(i)]) <= 1.f);
        }
    }

    std::puts("virtual_surround_test passed");
}
