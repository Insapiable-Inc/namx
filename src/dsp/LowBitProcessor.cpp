#include "LowBitProcessor.h"

#include <algorithm>
#include <cmath>
#include <numbers>

namespace namx
{

namespace
{

constexpr float PI = std::numbers::pi_v<float>;

// The Aquarius's emphasis pair and the low-passes around its hold (captures/joyo/aquarius).
constexpr float EMPHASIS_HZ = 1200.0f;
constexpr float INPUT_LOWPASS_HZ = 11000.0f;
constexpr float OUTPUT_LOWPASS_HZ = 13000.0f;
// A corner never closer to Nyquist than this (44.1 kHz: 19.8 kHz).
constexpr float MAX_CORNER = 0.45f;
// The hold's range. At least three samples per hold, so the two-sample corrections of
// neighbouring steps never meet.
constexpr float MIN_RATE_HZ = 1000.0f;
constexpr float MAX_RATE_FRACTION = 1.0f / 3.0f;
// Interpolating the held value needs one sample ahead; the step's correction reaches
// one sample back.
constexpr size_t LATENCY_SAMPLES = 2;

// (1 + s/zero) / (1 + s/pole), or 1 / (1 + s/pole) with zero_hz = 0, through the bilinear
// transform with both corners prewarped.
void first_order(float& b0, float& b1, float& a1, float zero_hz, float pole_hz, float fs) {
    const float k = 2.0f * fs;
    const float pole = k * std::tan(PI * std::min(pole_hz, MAX_CORNER * fs) / fs);
    const float a0 = 1.0f + k / pole;
    a1 = (1.0f - k / pole) / a0;
    if (zero_hz > 0.0f) {
        const float zero = k * std::tan(PI * zero_hz / fs);
        b0 = (1.0f + k / zero) / a0;
        b1 = (1.0f - k / zero) / a0;
    } else {
        b0 = 1.0f / a0;
        b1 = 1.0f / a0;
    }
}

// Catmull-Rom between p1 (t = 0) and p2 (t = 1).
float cubic(float p0, float p1, float p2, float p3, float t) noexcept {
    return p1 +
           0.5f * t *
               (p2 - p0 +
                t * (2.0f * p0 - 5.0f * p1 + 4.0f * p2 - p3 + t * (3.0f * (p1 - p2) + p3 - p0)));
}

float hold_samples(float rate, float fs) noexcept {
    return fs / std::clamp(rate, MIN_RATE_HZ, MAX_RATE_FRACTION * fs);
}

} // namespace

void LowBitProcessor::Channel::clear() noexcept {
    emphasis.clear();
    deemphasis.clear();
    smoothing.clear();
    history.fill(0.0f);
    phase = 0.0f;
    held = 0.0f;
    pending = 0.0f;
    dry.fill(0.0f);
    dry_pos = 0;
}

void LowBitProcessor::design(Channel& c) const noexcept {
    first_order(c.emphasis.b0, c.emphasis.b1, c.emphasis.a1, EMPHASIS_HZ, INPUT_LOWPASS_HZ, fs);
    first_order(c.deemphasis.b0, c.deemphasis.b1, c.deemphasis.a1, 0.0f, EMPHASIS_HZ, fs);
    first_order(c.smoothing.b0, c.smoothing.b1, c.smoothing.a1, 0.0f, OUTPUT_LOWPASS_HZ, fs);
}

void LowBitProcessor::on_sample_rate_changed(double sr) {
    fs = static_cast<float>(sr);
    for (Channel& c : channels) {
        design(c);
    }
    reset();
}

void LowBitProcessor::reset() {
    for (Channel& c : channels) {
        c.clear();
    }
    mix = std::clamp(mix_pct.load() / 100.0f, 0.0f, 1.0f);
}

double LowBitProcessor::latency_ms() const {
    const double rate = rate_for_any_thread.load(std::memory_order_relaxed);
    const float hold = hold_samples(rate_hz.load(), static_cast<float>(rate));
    return (static_cast<double>(LATENCY_SAMPLES) + 0.5 * hold) * 1000.0 / rate;
}

void LowBitProcessor::sync_right_channel() {
    channels[1] = channels[0];
}

LowBitProcessor::Block LowBitProcessor::begin_block() noexcept {
    const float hold = hold_samples(rate_hz.load(), fs);
    Block b;
    b.step = 1.0f / hold;
    b.dry_delay =
        std::min(LATENCY_SAMPLES + static_cast<size_t>(std::lround(0.5f * hold)), DRY_SIZE - 1);
    b.mix_from = mix;
    b.mix_to = std::clamp(mix_pct.load() / 100.0f, 0.0f, 1.0f);
    mix = b.mix_to;
    return b;
}

void LowBitProcessor::run(Channel& c, float* buf, size_t nframes, const Block& b) const noexcept {
    const float mix_step =
        nframes > 0 ? (b.mix_to - b.mix_from) / static_cast<float>(nframes) : 0.0f;
    float wet_gain = b.mix_from;
    for (size_t i = 0; i < nframes; ++i) {
        const float x = buf[i];
        std::array<float, 4>& h = c.history;
        h[3] = h[2];
        h[2] = h[1];
        h[1] = h[0];
        h[0] = c.emphasis.process(x);

        // The staircase at m - 1 goes out now; the one at m waits for the next step.
        float out = c.pending;
        float now = c.held;
        c.phase += b.step;
        if (c.phase >= 1.0f) {
            c.phase -= 1.0f;
            // The hold's instant lies `back` samples before m: sample the signal there,
            // and spread the step over m - 1 and m (polyBLEP).
            const float back = c.phase / b.step;
            const float value = cubic(h[3], h[2], h[1], h[0], 1.0f - back);
            const float jump = value - c.held;
            out += 0.5f * jump * back * back;
            now = value - 0.5f * jump * (1.0f - back) * (1.0f - back);
            c.held = value;
        }
        c.pending = now;
        const float wet = c.smoothing.process(c.deemphasis.process(out));

        c.dry[c.dry_pos] = x;
        const float dry = c.dry[(c.dry_pos + DRY_SIZE - b.dry_delay) % DRY_SIZE];
        c.dry_pos = (c.dry_pos + 1) % DRY_SIZE;

        wet_gain += mix_step;
        buf[i] = dry + wet_gain * (wet - dry);
    }
}

void LowBitProcessor::process_block_mono(float* buf, size_t nframes) {
    const Block b = begin_block();
    run(channels[0], buf, nframes, b);
}

void LowBitProcessor::process_block_dual(float* l, float* r, size_t nframes) {
    const Block b = begin_block();
    run(channels[0], l, nframes, b);
    run(channels[1], r, nframes, b);
}

} // namespace namx
