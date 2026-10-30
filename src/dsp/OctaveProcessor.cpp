#include "OctaveProcessor.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

namespace namx
{

namespace
{

constexpr float PI = std::numbers::pi_v<float>;

// A hard-played guitar's peak at NAM-X's input, as for the other pedal models: an
// assumption. The levels below are re that peak.
constexpr float REFERENCE_DBFS = -6.0f;
constexpr float CLIP_DB = -8.1f; // the dry path's ceiling, before Direct
constexpr float DIRECT_DB = 0.3f; // the dry at Direct 12:00, re bypass

// The knobs' one audio taper: dB re 12:00 at 7:00, 9:00, 12:00, 3:00, 5:00 (7:00 mutes).
constexpr std::array<float, 5> KNOB_AT{0.0f, 0.2f, 0.5f, 0.8f, 1.0f};
constexpr std::array<float, 5> KNOB_DB{-76.0f, -9.7f, 0.0f, 4.6f, 6.1f};

// Each octave's size re the input at 12:00: first from a held 220 Hz sine's fundamental
// (−1 −5.7, −2 −9.1, +1 −7.5 dB; the squares' amplitude allowing for their fundamental, 4/π,
// and the rounding, −1 dB there), then calibrated by rendering the tracking takes' played
// notes (73 Hz–1.3 kHz) against the pedal's output: the held sine had read them 2.3–4 dB low.
constexpr float SUB1 = 0.644f;
constexpr float SUB2 = 0.488f;
constexpr float UP = 0.549f; // the +1 wave's fundamental
constexpr float SINE_SUB = 0.537f;
constexpr float POLY_DOWN = 1.04f;
constexpr float POLY_UP = 0.502f;

// The +1 wave: a sawtooth's direction (fast rise, slow fall), the measured harmonics
// (−4.9, −14.9, −35 dB re the fundamental).
constexpr std::array<float, 4> UP_HARMONICS{1.0f, 0.569f, 0.178f, 0.018f};

// The tracker.
// The comparator sees the input through a band-pass at the pitch YIN estimates (YinPitch.h),
// and takes a rising crossing as a cycle only a good part of the estimated period after the
// last: a string's strong 2nd and 3rd harmonics, hum and noise can't toggle the flip-flops.
// (A fixed 250 Hz low-pass did, by ear on a real guitar: octaves jumped, worst on the high
// strings, whose notes it buried under hum.)
constexpr float DETECT_Q = 1.0f;
constexpr float MIN_CYCLE = 0.7f; // of the estimated period, for a crossing to count
constexpr float BAND_HZ = 750.0f; // the divider's band (4th order): −1 falls above 659 Hz
constexpr float HYSTERESIS = 0.3f; // of the comparator input's own peak
constexpr float FLOOR_DB = -70.0f; // re the guitar's peak: the pedal follows to −33 dB and on
constexpr float LOWEST_HZ = 25.0f, HIGHEST_HZ = 1600.0f; // a cycle outside isn't a note
constexpr float DETECT_RELEASE_MS = 20.0f;
constexpr float ENVELOPE_RELEASE_MS = 30.0f; // peak followers, then a 30 Hz smoothing
constexpr float ENVELOPE_SMOOTH_HZ = 30.0f;
constexpr float SAG_HZ = 15.0f;
constexpr float GATE_HZ = 30.0f; // the synthesized waves fade in and out over ~5 ms
constexpr float BUTTERWORTH_4[2] = {0.5412f, 1.3066f};
constexpr float BUTTERWORTH_8[4] = {0.5098f, 0.6013f, 0.9000f, 2.5629f};

// Range in Poly: at most this it's the 7:00 engine; above, the ceiling (Hz; 12:00 and 5:00
// measured, between 494 and 659 Hz and about 1.1 kHz; the rest guessed), log-interpolated.
constexpr float RANGE_SINE_MAX = 0.02f;
constexpr std::array<float, 5> RANGE_AT{RANGE_SINE_MAX, 0.2f, 0.5f, 0.8f, 1.0f};
constexpr std::array<float, 5> RANGE_HZ{220.0f, 330.0f, 520.0f, 800.0f, 1100.0f};

float db_to_gain(float db) {
    return std::pow(10.0f, db / 20.0f);
}

float knob_gain(float pct) {
    const float x = std::clamp(pct / 100.0f, 0.0f, 1.0f);
    if (x <= 0.0f) {
        return 0.0f;
    }
    size_t i = 0;
    while (i + 2 < KNOB_AT.size() && x > KNOB_AT[i + 1]) {
        ++i;
    }
    const float t = (x - KNOB_AT[i]) / (KNOB_AT[i + 1] - KNOB_AT[i]);
    return db_to_gain(KNOB_DB[i] + t * (KNOB_DB[i + 1] - KNOB_DB[i]));
}

float ceiling_hz(float fraction) {
    const float x = std::clamp(fraction, RANGE_AT.front(), RANGE_AT.back());
    size_t i = 0;
    while (i + 2 < RANGE_AT.size() && x > RANGE_AT[i + 1]) {
        ++i;
    }
    const float t = (x - RANGE_AT[i]) / (RANGE_AT[i + 1] - RANGE_AT[i]);
    return std::exp(std::log(RANGE_HZ[i]) +
                    t * (std::log(RANGE_HZ[i + 1]) - std::log(RANGE_HZ[i])));
}

float one_pole_coefficient(float hz, float fs) {
    return 1.0f - std::exp(-2.0f * PI * hz / fs);
}

float release_coefficient(float ms, float fs) {
    return std::exp(-1000.0f / (ms * fs));
}

float wrap_unit(float phase) {
    return phase - std::floor(phase);
}

} // namespace

void OctaveProcessor::Biquad::low_pass(float hz, float q, float fs) {
    const float w = 2.0f * PI * std::min(hz, 0.45f * fs) / fs;
    const float alpha = std::sin(w) / (2.0f * q);
    const float c = std::cos(w);
    const float a0 = 1.0f + alpha;
    b0 = (1.0f - c) / 2.0f / a0;
    b1 = (1.0f - c) / a0;
    b2 = b0;
    a1 = -2.0f * c / a0;
    a2 = (1.0f - alpha) / a0;
}

void OctaveProcessor::Biquad::band_pass(float hz, float q, float fs) {
    const float w = 2.0f * PI * std::min(hz, 0.45f * fs) / fs;
    const float alpha = std::sin(w) / (2.0f * q);
    const float a0 = 1.0f + alpha;
    b0 = alpha / a0;
    b1 = 0.0f;
    b2 = -alpha / a0;
    a1 = -2.0f * std::cos(w) / a0;
    a2 = (1.0f - alpha) / a0;
}

void OctaveProcessor::Channel::clear() {
    pitch.reset();
    detect.clear();
    detect_hz = 0.0f;
    narrow = 1.0f;
    for (Biquad& b : band) {
        b.clear();
    }
    for (Biquad& b : ceiling) {
        b.clear();
    }
    detect_env = band_peak = full_peak = 0.0f;
    band_env.y = full_env.y = 0.0f;
    armed = false;
    last_detect = 0.0f;
    since = 0.0f;
    lag = 0.0f;
    period = 0.0f;
    cycles = 0;
    flip1 = flip2 = 1.0f;
    round1.y = round2.y = sag1.y = sag2.y = 0.0f;
    up_phase = sine_phase = 0.0f;
    up_pull = sine_pull = 0.0f;
    up_gate.y = sine_gate.y = 0.0f;
}

void OctaveProcessor::on_sample_rate_changed(double sr) {
    fs = static_cast<float>(sr);
    for (size_t ch = 0; ch < channels.size(); ++ch) {
        shift_down[ch].prepare(sr); // allocates: not on the audio thread
        shift_down[ch].set_semitones(-12.0f);
        shift_up[ch].prepare(sr);
        shift_up[ch].set_semitones(12.0f);
        Channel& c = channels[ch];
        c.pitch.prepare(sr);
        for (size_t k = 0; k < 2; ++k) {
            c.band[k].low_pass(BAND_HZ, BUTTERWORTH_4[k], fs);
        }
        c.band_env.a = c.full_env.a = one_pole_coefficient(ENVELOPE_SMOOTH_HZ, fs);
        c.sag1.a = c.sag2.a = one_pole_coefficient(SAG_HZ, fs);
        c.up_gate.a = c.sine_gate.a = one_pole_coefficient(GATE_HZ, fs);
    }
    detect_release = release_coefficient(DETECT_RELEASE_MS, fs);
    envelope_release = release_coefficient(ENVELOPE_RELEASE_MS, fs);
    floor_level = db_to_gain(REFERENCE_DBFS + FLOOR_DB);
    min_period = fs / HIGHEST_HZ;
    max_period = fs / LOWEST_HZ;
    designed_range = -1.0f;
    reset();
}

void OctaveProcessor::reset() {
    for (Channel& c : channels) {
        c.clear();
    }
    for (FilterBankShifter& s : shift_down) {
        s.reset();
    }
    for (FilterBankShifter& s : shift_up) {
        s.reset();
    }
    down_live = {};
    up_live = {};
}

void OctaveProcessor::sync_right_channel() {
    // The tracker is plain data: copy it. The shifters aren't (copying them could allocate):
    // the right ones start over, as after a reset — they lock on within a note's attack.
    channels[1] = channels[0];
    shift_down[1].reset();
    shift_up[1].reset();
    for (Biquad& b : channels[1].ceiling) {
        b.clear();
    }
}

void OctaveProcessor::design_ceiling(float range_fraction) {
    if (range_fraction == designed_range) {
        return;
    }
    designed_range = range_fraction;
    const float hz = ceiling_hz(range_fraction);
    for (size_t k = 0; k < 4; ++k) {
        Biquad design;
        design.low_pass(hz, BUTTERWORTH_8[k], fs);
        for (Channel& c : channels) {
            Biquad& b = c.ceiling[k];
            b.b0 = design.b0;
            b.b1 = design.b1;
            b.b2 = design.b2;
            b.a1 = design.a1;
            b.a2 = design.a2;
        }
    }
}

float OctaveProcessor::track(Channel& c, float x, bool vintage, bool sine_sub) {
    // The comparator: the fundamental's rising crossings.
    if (c.pitch.push(x)) {
        const float estimate = c.pitch.period_samples();
        const float hz = estimate > 0.0f ? fs / estimate : 0.0f;
        if (hz > 0.0f && std::abs(hz - c.detect_hz) > 0.01f * hz) {
            c.detect.band_pass(hz, DETECT_Q, fs);
            c.detect_hz = hz;
            c.narrow = 1.0f / std::sqrt(1.0f + std::pow(hz / BAND_HZ, 8.0f));
        }
    }
    // The comparator's input is the fundamental, within the divider's band: also what the
    // subs' level follows (the pedal's subs follow the fundamental, not the string's louder
    // harmonics — scaled by everything under 750 Hz they came out ~5 dB loud on a low E).
    const float b = c.band[1].process(c.band[0].process(x));
    const float expected = c.pitch.period_samples();
    const float d = expected > 0.0f ? c.detect.process(b) : 0.0f;
    c.detect_env = std::max(std::abs(d), c.detect_env * detect_release);
    const float h = std::max(HYSTERESIS * c.detect_env, floor_level);
    c.since += 1.0f;
    bool cycle = false;
    float lag = 0.0f; // this sample's crossing, in samples before it (0–1)
    // Where between the samples it crossed: timing to a fraction of a sample keeps the pitch
    // exact and the waves' edges from jumping a whole sample.
    const float crossing_lag =
        std::clamp((d - h) / std::max(d - c.last_detect, 1e-12f), 0.0f, 1.0f);
    if (c.armed && d > h && c.since + c.lag - crossing_lag >= MIN_CYCLE * expected) {
        c.armed = false;
        cycle = true;
        lag = crossing_lag;
        const float interval = c.since + c.lag - lag;
        c.lag = lag;
        if (std::abs(interval / expected - 1.0f) < 0.25f && interval >= min_period &&
            interval <= max_period) {
            c.period = interval; // this cycle, exactly
            c.cycles = std::min(c.cycles + 1, 2);
        } else {
            // A new note, or a cycle missed: the estimate, unless the last measured cycle is
            // still near it (YIN's is rougher: switching to it would jerk the oscillators).
            // The note is still there: the synthesized waves keep going.
            if (std::abs(c.period / expected - 1.0f) >= 0.25f) {
                c.period = expected;
            }
            c.cycles = std::max(c.cycles, 1);
        }
        c.since = 0.0f;
        c.flip1 = -c.flip1;
        if (c.flip1 > 0.0f) {
            c.flip2 = -c.flip2;
        }
        if (c.period > 0.0f) {
            c.round1.a = 1.0f - std::exp(-2.0f * PI / c.period); // twice the −1's pitch
            c.round2.a = 1.0f - std::exp(-PI / c.period); // twice the −2's
        }
    } else if (d < -h) {
        c.armed = true;
    }
    c.last_detect = d;
    if (c.since > max_period) {
        c.cycles = 0; // the note is gone
    }

    // The envelopes: the fundamental within the divider's band, and the whole input.
    c.band_peak = std::max(std::abs(d), c.band_peak * envelope_release);
    c.full_peak = std::max(std::abs(x), c.full_peak * envelope_release);
    const float band_env = c.band_env.low(c.band_peak);
    const float full_env = c.full_env.low(c.full_peak);

    float out = 0.0f;
    if (vintage) {
        // On a toggle, this sample holds the new state only for the crossing's fraction.
        const float edge = cycle ? 2.0f * lag - 1.0f : 1.0f;
        const bool flip2_toggled = cycle && c.flip1 > 0.0f;
        out += down_gain * SUB1 * c.sag1.high(c.round1.low(c.flip1 * edge * band_env));
        // The −2 falls off sooner above the band: its envelope is the band's, narrowed again.
        const float narrow_env = band_env * c.narrow;
        out += down2_gain * SUB2 *
               c.sag2.high(c.round2.low(c.flip2 * (flip2_toggled ? edge : 1.0f) * narrow_env));
        const float gate = c.up_gate.low(c.cycles >= 1 && c.period > 0.0f ? 1.0f : 0.0f);
        if (cycle && c.period > 0.0f) {
            // Two of its cycles per input cycle, starting at the crossing.
            const float error = wrap_unit(lag * 2.0f / c.period - c.up_phase + 0.5f) - 0.5f;
            if (gate < 0.01f) {
                c.up_phase = wrap_unit(c.up_phase + error); // silent: start in step
                c.up_pull = 0.0f;
            } else {
                c.up_pull = error / c.period;
            }
        }
        if (gate > 1e-4f && up_gain > 0.0f && c.period > 0.0f) {
            float wave = 0.0f;
            for (size_t k = 0; k < UP_HARMONICS.size(); ++k) {
                wave +=
                    UP_HARMONICS[k] * std::sin(2.0f * PI * static_cast<float>(k + 1) * c.up_phase);
            }
            out += up_gain * UP * full_env * gate * wave;
        }
        if (c.period > 0.0f) {
            c.up_phase = wrap_unit(c.up_phase + 2.0f / c.period + c.up_pull);
        }
    }
    if (sine_sub) {
        // Half the lowest note's pitch, pulled to a half cycle per input cycle.
        const float gate = c.sine_gate.low(c.cycles >= 1 && c.period > 0.0f ? 1.0f : 0.0f);
        if (cycle && c.period > 0.0f) {
            const float target = (c.flip1 > 0.0f ? 0.0f : 0.5f) + lag * 0.5f / c.period;
            const float error = wrap_unit(target - c.sine_phase + 0.5f) - 0.5f;
            if (gate < 0.01f) {
                c.sine_phase = wrap_unit(c.sine_phase + error);
                c.sine_pull = 0.0f;
            } else {
                c.sine_pull = error / c.period;
            }
        }
        if (gate > 1e-4f) {
            out += down_gain * SINE_SUB * full_env * gate * std::sin(2.0f * PI * c.sine_phase);
        }
        if (c.period > 0.0f) {
            c.sine_phase = wrap_unit(c.sine_phase + 0.5f / c.period + c.sine_pull);
        }
    }
    return out;
}

void OctaveProcessor::process_channel(float* buf, size_t n, size_t ch) {
    const int current_mode = mode.load(std::memory_order_relaxed);
    if (current_mode != last_mode) {
        reset(); // the other engine starts from rest
        last_mode = current_mode;
    }
    direct_gain = knob_gain(direct_pct.load(std::memory_order_relaxed)) * db_to_gain(DIRECT_DB);
    up_gain = knob_gain(up_pct.load(std::memory_order_relaxed));
    down_gain = knob_gain(down_pct.load(std::memory_order_relaxed));
    const float down2 = down2_pct.load(std::memory_order_relaxed);
    const bool poly = last_mode == POLY;
    const float range = std::clamp(down2 / 100.0f, 0.0f, 1.0f);
    const bool sine_sub = poly && range <= RANGE_SINE_MAX;
    down2_gain = poly ? 0.0f : knob_gain(down2);
    const bool shift_down_on = poly && !sine_sub && down_gain > 0.0f;
    const bool shift_up_on = poly && up_gain > 0.0f;
    if (shift_down_on) {
        design_ceiling(range);
    }
    const float ceiling = db_to_gain(REFERENCE_DBFS + CLIP_DB);
    Channel& c = channels[ch];
    if (shift_down_on && !down_live[ch]) {
        shift_down[ch].reset();
        for (Biquad& b : c.ceiling) {
            b.clear();
        }
    }
    if (shift_up_on && !up_live[ch]) {
        shift_up[ch].reset();
    }
    down_live[ch] = shift_down_on;
    up_live[ch] = shift_up_on;

    for (size_t done = 0; done < n;) {
        const size_t chunk = std::min(down_buf.size(), n - done);
        float* const part = buf + done;
        if (shift_down_on) {
            for (size_t i = 0; i < chunk; ++i) {
                float y = part[i];
                for (Biquad& b : c.ceiling) {
                    y = b.process(y);
                }
                down_buf[i] = y;
            }
            shift_down[ch].process(down_buf.data(), chunk);
        }
        if (shift_up_on) {
            std::copy(part, part + chunk, up_buf.begin());
            shift_up[ch].process(up_buf.data(), chunk);
        }
        for (size_t i = 0; i < chunk; ++i) {
            const float x = part[i];
            float out = track(c, x, !poly, sine_sub);
            if (shift_down_on) {
                out += down_gain * POLY_DOWN * down_buf[i];
            }
            if (shift_up_on) {
                out += up_gain * POLY_UP * up_buf[i];
            }
            part[i] = direct_gain * std::clamp(x, -ceiling, ceiling) + out;
        }
        done += chunk;
    }
}

} // namespace namx
