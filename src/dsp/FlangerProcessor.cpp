#include "FlangerProcessor.h"

#include <algorithm>
#include <cmath>

#include "Common.h"
#include "Constants.h"

namespace namx
{

static_assert(static_cast<float>(NAMConstants::FLANGER_RATE_MIN) == bf3::RATE_HZ.front() &&
                  static_cast<float>(NAMConstants::FLANGER_RATE_MAX) == bf3::RATE_HZ.back(),
              "the Rate knob spans the pedal's");

void FlangerProcessor::on_sample_rate_changed(double sr) {
    const size_t length = static_cast<size_t>(bf3::MAX_DELAY_MS * sr / 1000.0) + 4;
    line_l.resize(length);
    line_r.resize(length);
    tone.design(bf3::TONE, sr);
    refit_tone.design(bf3::REFIT_TONE, sr);
    refit_tone.gain *= bf3::db_to_gain(bf3::REFIT_TONE_DB);
    smoothing_k = bf3::smoothing_coefficient(sr);
    glide_k = static_cast<float>(1.0 - std::exp(-1.0 / (0.02 * sr)));
    reset();
}

void FlangerProcessor::sync_right_channel() {
    if (!line_l.empty()) {
        line_r.copy_from(line_l);
    }
    channels[1] = channels[0];
}

void FlangerProcessor::reset() {
    line_l.clear();
    line_r.clear();
    lfo.reset();
    channels[0].reset();
    channels[1].reset();
    sweep = block_settings().target;
}

void FlangerProcessor::type_edge(int current_type) {
    // A new mode starts from rest: its loop, filters and LFO, the sweep at the knobs.
    if (current_type != last_type) {
        last_type = current_type; // first: block_settings() reads it (the refit's delay offset)
        channels[0].reset();
        channels[1].reset();
        lfo.reset();
        sweep = block_settings().target;
    }
}

FlangerProcessor::Block FlangerProcessor::block_settings() const {
    Block b;
    b.fs = static_cast<float>(sample_rate);
    const float manual = 1.0f - std::clamp(range_pct.load(), 0.0f, 100.0f) / 100.0f;
    const float depth = std::clamp(depth_pct.load(), 0.0f, 100.0f) / 100.0f;
    const float res = std::clamp(
        feedback_pct.load() / static_cast<float>(NAMConstants::FLANGER_FEEDBACK_MAX), 0.0f, 1.0f);
    b.refit = last_type == BF3_STANDARD_REFIT;
    b.target.set(manual, depth, b.refit ? bf3::REFIT_DELAY_MS : bf3::TONE_DELAY_MS);
    b.phase_step = rate_hz.load() / b.fs;
    b.ceiling = bf3::db_to_gain(bf3::REFERENCE_DBFS + bf3::CEILING_DB);
    b.ultra = last_type == BF3_ULTRA;
    if (b.ultra) {
        b.dry = bf3::db_to_gain(bf3::ULTRA_DRY_DB);
        const float middle = bf3::db_to_gain(bf3::ULTRA_TAP_DB[1]);
        b.res = bf3::knob_map(bf3::ULTRA_RES, res) * middle / b.dry;
        b.taps[0] = bf3::db_to_gain(bf3::ULTRA_TAP_DB[0]);
        b.taps[1] = middle * bf3::knob_map(bf3::ULTRA_TAP2, res);
        b.taps[2] = bf3::db_to_gain(bf3::ULTRA_TAP_DB[2]) * bf3::knob_map(bf3::ULTRA_TAP3, res);
    } else {
        b.dry = bf3::db_to_gain(bf3::STANDARD_DRY_DB);
        b.wet = bf3::db_to_gain(bf3::STANDARD_WET_DB);
        b.res = bf3::knob_map(bf3::STANDARD_RES, res);
    }
    return b;
}

float FlangerProcessor::next_delay_ms(const Block& b) {
    sweep.floor_ms += glide_k * (b.target.floor_ms - sweep.floor_ms);
    sweep.swing_ms += glide_k * (b.target.swing_ms - sweep.swing_ms);
    return sweep.floor_ms + sweep.swing_ms * lfo.next(b.phase_step, smoothing_k);
}

float FlangerProcessor::process_sample(DelayLine& line, Channel& ch, float x, float delay_ms,
                                       const Block& b) const {
    const float d = delay_ms * b.fs / 1000.0f;
    if (b.refit) {
        // This sample's wet feeds the loop: read before the push, so d − 1 behind the newest
        // is d behind x (d is over 12 samples, no instant loop).
        const float wet = ch.out_tone.process(line.interpolate(d - 1.0f), refit_tone);
        line.push(x + b.res * wet);
        return std::clamp(b.dry * x + b.wet * wet, -b.ceiling, b.ceiling);
    }
    const float in = x + b.res * ch.fb;
    line.push(in);
    float out;
    if (b.ultra) {
        // The dry and three taps, evenly spaced; the loop on the middle one, re-entering
        // ahead of the dry.
        const float middle = line.interpolate(d);
        ch.fb = ch.loop_tone.process(middle, tone);
        const float taps = b.taps[0] * line.interpolate(0.5f * d) + b.taps[1] * middle +
                           b.taps[2] * line.interpolate(1.5f * d);
        out = b.dry * in + ch.out_tone.process(taps, tone);
    } else {
        ch.fb = ch.out_tone.process(line.interpolate(d), tone);
        out = b.dry * x + b.wet * ch.fb;
    }
    return std::clamp(out, -b.ceiling, b.ceiling);
}

void FlangerProcessor::process_block_mono(float* buf, size_t nframes) {
    if (line_l.empty()) {
        return; // no sample rate yet (audit 2026-10-04, Fable item 17)
    }
    type_edge(type.load());
    const Block b = block_settings();
    for (size_t i = 0; i < nframes; ++i) {
        buf[i] = process_sample(line_l, channels[0], buf[i], next_delay_ms(b), b);
    }
}

void FlangerProcessor::process_block_dual(float* l, float* r, size_t nframes) {
    if (line_l.empty()) {
        return; // no sample rate yet (audit 2026-10-04, Fable item 17)
    }
    type_edge(type.load());
    // Stereo input: the mono pedal on each channel, one LFO.
    const Block b = block_settings();
    for (size_t i = 0; i < nframes; ++i) {
        const float delay_ms = next_delay_ms(b);
        l[i] = process_sample(line_l, channels[0], l[i], delay_ms, b);
        r[i] = process_sample(line_r, channels[1], r[i], delay_ms, b);
    }
}

} // namespace namx
