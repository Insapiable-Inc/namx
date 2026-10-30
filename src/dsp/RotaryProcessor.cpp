#include "RotaryProcessor.h"

#include <algorithm>
#include <cmath>
#include <numbers>

namespace namx
{

namespace
{

constexpr float PI = std::numbers::pi_v<float>;

constexpr float CROSSOVER_HZ = 800.0f;
// Rotor speeds (turns per second): chorale and tremolo, a 122's 48/400 rpm horn and
// 40/340 rpm drum.
constexpr float HORN_SLOW = 0.8f, HORN_FAST = 6.7f;
constexpr float DRUM_SLOW = 0.67f, DRUM_FAST = 5.7f;
// Inertia: time constants (s) speeding up and slowing down.
constexpr float HORN_UP_S = 0.45f, HORN_DOWN_S = 0.8f;
constexpr float DRUM_UP_S = 1.8f, DRUM_DOWN_S = 2.8f;
// Doppler: the delay's swing either side of BASE_MS (the horn's ~15 cm radius ≈ 0.44 ms;
// the drum's baffle moves the sound less).
constexpr float BASE_MS = 1.5f;
constexpr float HORN_SWING_MS = 0.42f;
constexpr float DRUM_SWING_MS = 0.2f;
// Level swing (cos weight), and the horn's tone facing away / towards the microphone.
constexpr float HORN_AM = 0.6f;
constexpr float DRUM_AM = 0.3f;
constexpr float HORN_DULL_HZ = 2500.0f, HORN_BRIGHT_HZ = 14000.0f;
// The drum starts a quarter turn from the horn, so the two don't swing in step.
constexpr float DRUM_START = 0.25f;

void butterworth_low(float& b0, float& b1, float& b2, float& a1, float& a2, float hz, float fs) {
    const float w = 2.0f * PI * hz / fs;
    const float alpha = std::sin(w) / std::numbers::sqrt2_v<float>; // Q = 1/√2
    const float c = std::cos(w);
    const float a0 = 1.0f + alpha;
    b0 = (1.0f - c) / 2.0f / a0;
    b1 = (1.0f - c) / a0;
    b2 = b0;
    a1 = -2.0f * c / a0;
    a2 = (1.0f - alpha) / a0;
}

void butterworth_high(float& b0, float& b1, float& b2, float& a1, float& a2, float hz, float fs) {
    const float w = 2.0f * PI * hz / fs;
    const float alpha = std::sin(w) / std::numbers::sqrt2_v<float>; // Q = 1/√2
    const float c = std::cos(w);
    const float a0 = 1.0f + alpha;
    b0 = (1.0f + c) / 2.0f / a0;
    b1 = -(1.0f + c) / a0;
    b2 = b0;
    a1 = -2.0f * c / a0;
    a2 = (1.0f - alpha) / a0;
}

float glide(float seconds, float fs) {
    return 1.0f - std::exp(-1.0f / (seconds * fs));
}

} // namespace

void RotaryProcessor::Input::clear() {
    for (Biquad& b : low) {
        b.clear();
    }
    for (Biquad& b : high) {
        b.clear();
    }
    if (!horn.empty()) {
        horn.clear();
        drum.clear();
    }
}

void RotaryProcessor::on_sample_rate_changed(double sr) {
    fs = static_cast<float>(sr);
    base = BASE_MS * fs / 1000.0f;
    horn_swing = HORN_SWING_MS * fs / 1000.0f;
    drum_swing = DRUM_SWING_MS * fs / 1000.0f;
    const size_t length = static_cast<size_t>(base + std::max(horn_swing, drum_swing)) + 4;
    for (Input& in : inputs) {
        in.horn.resize(length); // allocates: not on the audio thread
        in.drum.resize(length);
        for (size_t k = 0; k < 2; ++k) {
            // Two Butterworths in a row: a Linkwitz-Riley crossover, the bands summing flat.
            Biquad& lo = in.low[k];
            Biquad& hi = in.high[k];
            butterworth_low(lo.b0, lo.b1, lo.b2, lo.a1, lo.a2, CROSSOVER_HZ, fs);
            butterworth_high(hi.b0, hi.b1, hi.b2, hi.a1, hi.a2, CROSSOVER_HZ, fs);
        }
    }
    reset();
}

void RotaryProcessor::reset() {
    for (Input& in : inputs) {
        in.clear();
    }
    for (Mic& m : mics) {
        m.tone = 0.0f;
    }
    const bool on_fast = fast.load();
    horn = {0.0f, on_fast ? HORN_FAST : HORN_SLOW};
    drum = {DRUM_START, on_fast ? DRUM_FAST : DRUM_SLOW};
    right_stale = false;
}

void RotaryProcessor::sync_right_channel() {
    // Plain state and same-length lines: allocation-free.
    Input& right = inputs[1];
    const Input& left = inputs[0];
    right.low = left.low;
    right.high = left.high;
    right.horn.copy_from(left.horn);
    right.drum.copy_from(left.drum);
    mics[1] = mics[0];
    right_stale = false;
}

RotaryProcessor::Block RotaryProcessor::block() const {
    Block b;
    const float balance = std::clamp(balance_pct.load() / 100.0f, 0.0f, 1.0f);
    b.horn_gain = std::min(1.0f, 2.0f * balance);
    b.drum_gain = std::min(1.0f, 2.0f * (1.0f - balance));
    const float mix = std::clamp(mix_pct.load() / 100.0f, 0.0f, 1.0f);
    b.wet = mix;
    b.dry = 1.0f - mix;
    b.spread = 0.25f * std::clamp(width_pct.load() / 100.0f, 0.0f, 1.0f); // turns: 90° at 100 %
    const bool on_fast = fast.load();
    b.horn_target = on_fast ? HORN_FAST : HORN_SLOW;
    b.drum_target = on_fast ? DRUM_FAST : DRUM_SLOW;
    const bool horn_up = b.horn_target > horn.speed;
    const bool drum_up = b.drum_target > drum.speed;
    b.horn_k = glide(horn_up ? HORN_UP_S : HORN_DOWN_S, fs);
    b.drum_k = glide(drum_up ? DRUM_UP_S : DRUM_DOWN_S, fs);
    return b;
}

void RotaryProcessor::split(Input& in, float x) {
    in.drum.push(in.low[1].process(in.low[0].process(x)));
    in.horn.push(in.high[1].process(in.high[0].process(x)));
}

void RotaryProcessor::turn(const Block& b) {
    horn.speed += b.horn_k * (b.horn_target - horn.speed);
    drum.speed += b.drum_k * (b.drum_target - drum.speed);
    horn.angle += horn.speed / fs;
    horn.angle -= std::floor(horn.angle);
    drum.angle -= drum.speed / fs; // the other way round
    drum.angle -= std::floor(drum.angle);
}

float RotaryProcessor::mic(const Input& in, Mic& m, float angle, const Block& b) const {
    const float facing_horn = std::cos(2.0f * PI * (horn.angle - angle));
    const float facing_drum = std::cos(2.0f * PI * (drum.angle - angle));
    // Facing the mic, the horn's mouth is nearest: the shortest delay.
    float h = in.horn.interpolate(base - horn_swing * facing_horn);
    // Its tone: duller facing away (a one-pole low-pass, cutoff swept in log frequency).
    const float bright = 0.5f * (1.0f + facing_horn);
    const float hz = HORN_DULL_HZ * std::pow(HORN_BRIGHT_HZ / HORN_DULL_HZ, bright);
    const float a = 1.0f - std::exp(-2.0f * PI * std::min(hz, 0.45f * fs) / fs);
    m.tone += a * (h - m.tone);
    h = m.tone * (1.0f + HORN_AM * facing_horn);
    const float d =
        in.drum.interpolate(base - drum_swing * facing_drum) * (1.0f + DRUM_AM * facing_drum);
    return b.horn_gain * h + b.drum_gain * d;
}

void RotaryProcessor::process_block_mono(float* buf, size_t nframes) {
    if (inputs[0].horn.empty()) {
        return; // no sample rate yet
    }
    right_stale = true;
    const Block b = block();
    for (size_t i = 0; i < nframes; ++i) {
        const float x = buf[i];
        split(inputs[0], x);
        buf[i] = b.dry * x + b.wet * mic(inputs[0], mics[0], 0.0f, b);
        turn(b);
    }
}

void RotaryProcessor::process_block_stereo_out(float* l, float* r, size_t nframes) {
    if (inputs[0].horn.empty()) {
        return;
    }
    // One speaker, two microphones: both read the left input's lines; the right ones
    // aren't fed.
    right_stale = true;
    const Block b = block();
    for (size_t i = 0; i < nframes; ++i) {
        const float x = l[i];
        split(inputs[0], x);
        l[i] = b.dry * x + b.wet * mic(inputs[0], mics[0], -b.spread, b);
        r[i] = b.dry * x + b.wet * mic(inputs[0], mics[1], b.spread, b);
        turn(b);
    }
}

void RotaryProcessor::process_block_dual(float* l, float* r, size_t nframes) {
    if (inputs[0].horn.empty()) {
        return;
    }
    // EffectBase lines the right channel up after mono blocks; after stereo-out blocks it
    // doesn't (BUGS.md 05): this effect does it itself.
    if (right_stale) {
        sync_right_channel();
    }
    // Stereo input: each side through its own speaker, heard by its own microphone; one
    // pair of rotors.
    const Block b = block();
    for (size_t i = 0; i < nframes; ++i) {
        const float xl = l[i];
        const float xr = r[i];
        split(inputs[0], xl);
        split(inputs[1], xr);
        l[i] = b.dry * xl + b.wet * mic(inputs[0], mics[0], -b.spread, b);
        r[i] = b.dry * xr + b.wet * mic(inputs[1], mics[1], b.spread, b);
        turn(b);
    }
}

} // namespace namx
