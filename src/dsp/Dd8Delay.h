#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

#include "BiquadChain.h"
#include "Common.h"

namespace namx
{

// The Boss DD-8 Digital Delay's Standard, Analog, Tape, Warm and Mod modes, as voicings
// of one engine, from captures of a real one (2026-10-26/27; the study and its data are
// in captures/boss/dd-8/README.md — "The four voicings side by side" is this file's
// table). Per line:
//
//   r    = loop chain( line read at the delay time (± the voicing's LFO) )
//   wet  = Level · out chain( clip(r) )            Level: the DD-8's taper + repeat gain
//   line ← limit( input + Feedback · feedback chain( loop low-pass(r) ) )
//   out  = dry + wet                               the dry path is untouched (analog)
//
// The loop chain acts on every pass, the first repeat included; the out chain only shapes
// what is heard, after the clip; the feedback chain and the loop low-pass (the small extra
// high cut per pass measured in Standard) act from the second repeat on. Analog's and
// Tape's were refitted 2026-11-10 from the first repeat and the passes after it
// (tools/capture/dd8/refit.py) and checked on guitar; Warm's tilt sits on the output, its
// placement unmeasured.
//
// The clip is on the way out, not in the loop (2026-11-10, from the focused session's marker
// chirp at the reference level, in every mode): the first repeat is squashed by the clip
// and the second is not its copy a Feedback lower but louder (Tape: −2.2 dB where Feedback
// is −6.7; Standard −5.8 for −7.4; Analog −5.5 for −7.9) — the line holds the signal whole
// and each repeat is clipped as it leaves. Until then the clip sat before the line. Its
// curve is fitted to the first repeat's gain loss against the input level (0.1–0.2 dB); a
// static curve can't also match the pedal's third harmonic, which it overstates by 3–6 dB.
// Its ceiling is relative to REFERENCE_DBFS, which stands for the hard guitar peak the
// pedal was measured against. The line has its own hard limit on the way in (line_db, also
// re REFERENCE_DBFS), a little over the clip: it is what holds the loop at Feedback 5:00,
// and how much louder than the first the second repeat of an overloaded note comes out
// reads it — −2.6 dB in Standard, Tape and Mod (so one limit, the pedal's converter
// presumably; Warm's clip is about that limit itself); the repeat-to-repeat steps of the
// chirp then within 0.5 dB in every mode. Analog's is a soft saturation (−3 dB, exponent
// 4): at Feedback 3:00 a loud pulse going round with the playing is squeezed a little on
// every pass, and over 55 repeats its level follows the pedal's within ~1 dB (a hard limit
// left it 4 dB too loud to the end; Standard's follows with the hard one). Mono and allocation-free; the
// caller keeps the filter state.
namespace dd8
{

// A hard-played guitar's peak after a loudness-normalized amp model (-18 dB): where
// the pedal's clip is calibrated from. An assumption — the pedal sat before the amp.
constexpr float REFERENCE_DBFS = -6.0f;

// Every pass round the loop takes this much longer than the first repeat's delay: the
// pedal's repeats come at T, 2T + 17 samples, 3T + 34… (48 kHz; the same at Time 9:00,
// 12:00 and 3:00, in Standard, Warm and Tape — its feedback path's own latency). Without
// it the model's later repeats run ahead and overlap each other and the dry differently
// (2026-11-10; the model's loop low-pass is the other 0.25 sample).
constexpr float FEEDBACK_DELAY_MS = 0.349f;

// The positions the knob maps are measured at: 9:00, 12:00, 3:00, 5:00 (fraction of the
// rotation). At 7:00 both Level and Feedback are off.
constexpr std::array<float, 4> KNOB_AT{0.2f, 0.5f, 0.8f, 1.0f};

// Level, dB re 5:00 (an audio taper; the same in every mode within ~1 dB).
constexpr std::array<float, 4> LEVEL_DB{-33.6f, -13.4f, -2.6f, 0.0f};

constexpr size_t CHAIN = 4;
using Chain = FilterChain<CHAIN>;

struct Voicing
{
    float repeat_db = 0.0f; // the first repeat over the dry at Level 5:00
    float ceiling_db = 0.0f; // the clip, re REFERENCE_DBFS
    float knee = 0.0f; // 0: hard; else the soft clip's exponent n (x / (1 + |x/c|^n)^(1/n))
    float line_db = -2.6f; // the line's limit on the way in, re REFERENCE_DBFS
    float line_knee = 0.0f; // its shape, as `knee` (0: hard)
    float advance_ms =
        0.0f; // the line read this much early: the pedal makes up for its filters' delay
    std::array<float, 4> feedback_db{}; // per repeat at 1 kHz, at KNOB_AT
    Chain loop{}; // on every pass
    Chain out{}; // on the output only
    Chain feedback{}; // on the way back into the line only
    float loop_low_pass_hz = 0.0f; // first-order, on the feedback path (0: none)
    float lfo_hz = 0.0f; // sine on the delay time (Mod; Tape's wow)
    float lfo_ms = 0.0f; // its depth, ± ms
    float flutter_hz = 0.0f; // a second sine (Tape)
    float flutter_ms = 0.0f;
};

// The first repeat's tone: 1.3 dB under its 1 kHz level below 250 Hz, a hump of +1.1 dB at
// 1.6 kHz, −4.6 dB at 2.5 kHz, −19 dB at 4 kHz, −38 dB at 6.3 kHz (within 0.14 dB from 60 Hz
// to 5 kHz), and the same again on every pass. With the hump in the loop the mids outlast the
// rest at high Feedback, as on the pedal; the Feedback map below is at 1 kHz, 1.1 dB under it.
// The clip sits inside that filter: the shelf and the resonant section ahead of it, the
// other low-pass after it (ANALOG_AFTER: on the output, and on the way back) — the pedal's
// first repeat of a clipped chirp keeps harmonics at 4–9 kHz that the whole filter after the
// clip would remove (21 dB short at 6–9 kHz) and the whole filter before it would leave
// 9 dB too strong; this split is within 5 dB.
constexpr Chain ANALOG_LOOP{{
    {FilterKind::LOW_SHELF, 2773.0f, 0.5f, 2.01f},
    {FilterKind::LOW_PASS, 2005.8f, 1.2808f, 0.0f},
    {},
    {},
}};
constexpr FilterSection ANALOG_AFTER{FilterKind::LOW_PASS, 2987.6f, 0.7675f, 0.0f};

// The first repeat's tone, re 1 kHz: flat to 4 kHz, −2.2 dB at 8 kHz, −28.9 dB at 16 kHz,
// +1.9 dB at 63 Hz (within 0.07 dB per third octave). The voicings' chains were refitted
// 2026-10-29 (tools/capture/fit_voicings.py) when the study's dry reference was corrected.
constexpr Chain STANDARD_OUT{{
    {FilterKind::LOW_PASS, 13461.9f, 0.300f, 0.0f},
    {FilterKind::LOW_PASS, 8461.5f, 1.311f, 0.0f},
    {FilterKind::PEAK, 59.7f, 0.796f, 1.89f},
    {},
}};

constexpr float LOOP_LOW_PASS_HZ = 13000.0f; // −1.4 dB at 8 kHz per pass

constexpr Voicing STANDARD{
    .repeat_db = 4.46f,
    .ceiling_db = -4.10f,
    .feedback_db = {-12.23f, -7.07f, -0.6f, 0.02f},
    .out = STANDARD_OUT,
    .loop_low_pass_hz = LOOP_LOW_PASS_HZ,
};

// Darker on every pass, repeats 1.6 dB hotter, a soft knee; every pass also loses bass (a
// first-order high-pass at 103 Hz on the way back: −3 dB at 100 Hz, −1 dB at 200 Hz per
// repeat). Feedback 5:00 runs away slowly (+0.4 dB per repeat at 1 kHz), held by the clip.
// Feedback 3:00 is −1.1 dB, not October's −1.40 (two sessions, two hands): in the focused
// session the knob stayed put between Standard's take and Analog's, and against Standard's
// −0.67 dB there Analog's mids ring on as −1.1 gives (2026-11-10).
constexpr Voicing ANALOG{
    .repeat_db = 6.03f,
    .ceiling_db = -6.12f,
    .knee = 26.9f,
    .line_db = -3.0f,
    .line_knee = 4.0f,
    .advance_ms = 0.2444f,
    .feedback_db = {-12.0f, -7.9f, -1.10f, 0.4f},
    .loop = ANALOG_LOOP,
    .out = {{ANALOG_AFTER, {}, {}, {}}},
    .feedback = {{ANALOG_AFTER, {FilterKind::HIGH_PASS_1, 102.7f, 0.707f, 0.0f}, {}, {}}},
};

// A band: the first repeat −14.2 / −8.4 / −1.9 dB at 63 / 100 / 200 Hz, flat to 2 kHz,
// −4.7 dB at 4 kHz, −14.1 dB at 8 kHz (within 0.4 dB; the low cut on the output, the high
// cut in the loop), and every pass narrower: −2.6 dB at 100 Hz, −1.7 dB at 400 Hz, −2.9 dB
// at 2.5 kHz, −6.7 dB at 4 kHz, −14.7 dB at 6.3 kHz re 1 kHz (within 0.2 dB; on guitar the
// repeats' top is ~1 dB per pass brighter than this). Wow (0.53 Hz, 1.65 cents rms) and
// flutter (6.7 Hz, 0.48 cents rms) — as delay swings, 1.65 cents rms at 0.53 Hz is
// ±0.40 ms (corrected 2026-10-29: the study's band rms read 22 % high). The measured 2.4 dB
// level wobble is left out (its phase against the wow is unknown).
constexpr Voicing TAPE{
    .repeat_db = 7.9f,
    .ceiling_db = -7.75f,
    .feedback_db = {-10.8f, -6.65f, -0.04f, 0.003f},
    .loop = {{{FilterKind::LOW_PASS, 3957.9f, 0.5941f, 0.0f}, {}, {}, {}}},
    .out = {{
        {FilterKind::HIGH_PASS, 136.1f, 0.5476f, 0.0f},
        {FilterKind::LOW_PASS, 12046.9f, 0.7520f, 0.0f},
        {},
        {},
    }},
    .feedback = {{
        {FilterKind::PEAK, 1228.7f, 0.7816f, 2.36f},
        {FilterKind::HIGH_PASS_1, 46.4f, 0.707f, 0.0f},
        {FilterKind::LOW_PASS_1, 6900.3f, 0.707f, 0.0f},
        {},
    }},
    .lfo_hz = 0.53f,
    .lfo_ms = 0.405f,
    .flutter_hz = 6.7f,
    .flutter_ms = 0.0093f,
};

// Standard with a warm tilt: +2.4–3.5 dB below 250 Hz, −2.1 dB at 4 kHz, −4.8 dB at 8 kHz,
// −17.6 dB at 16 kHz (within 0.3 dB), 1.6 dB quieter, the clip 1.6 dB later.
constexpr Voicing WARM{
    .repeat_db = 2.85f,
    .ceiling_db = -2.46f,
    .feedback_db = {-11.6f, -7.46f, -0.82f, 0.06f},
    .out = {{
        {FilterKind::LOW_SHELF, 649.4f, 0.389f, 4.62f},
        {FilterKind::LOW_PASS, 10615.1f, 0.536f, 0.0f},
        {FilterKind::LOW_PASS, 20503.9f, 0.396f, 0.0f},
        {},
    }},
    .loop_low_pass_hz = LOOP_LOW_PASS_HZ,
};

// Standard plus a 1.51 Hz sine of ±0.62 ms on the delay (the same at every Time). Its
// tone couldn't be measured (the LFO smears the sweeps): Standard's, as everything else
// matches Standard.
constexpr Voicing MOD{
    .repeat_db = 4.47f,
    .ceiling_db = -4.10f,
    .feedback_db = {-12.2f, -7.45f, -0.84f, 0.02f},
    .out = STANDARD_OUT,
    .loop_low_pass_hz = LOOP_LOW_PASS_HZ,
    .lfo_hz = 1.51f,
    .lfo_ms = 0.62f,
};

inline float db_to_gain(float db) {
    return std::pow(10.0f, db / 20.0f);
}

// A knob at `fraction` of its rotation through a map in dB at KNOB_AT, linear in dB in
// between; below 9:00 the gain falls linearly to 0 at 7:00.
inline float knob_gain(const std::array<float, 4>& db, float fraction) {
    const float x = std::clamp(fraction, 0.0f, 1.0f);
    if (x < KNOB_AT[0]) {
        return x / KNOB_AT[0] * db_to_gain(db[0]);
    }
    size_t i = 0;
    while (i + 2 < KNOB_AT.size() && x > KNOB_AT[i + 1]) {
        ++i;
    }
    const float t = (x - KNOB_AT[i]) / (KNOB_AT[i + 1] - KNOB_AT[i]);
    return db_to_gain(db[i] + t * (db[i + 1] - db[i]));
}

// The clip, with the ceiling as a linear amplitude.
inline float clip(float x, float ceiling, float knee) {
    if (knee <= 0.0f) {
        return std::clamp(x, -ceiling, ceiling);
    }
    const float u = std::abs(x) / ceiling;
    if (knee > 24.0f && u < 0.5f) {
        return x; // (1/2)^n is below float precision for a knee that sharp
    }
    return x / std::pow(1.0f + std::pow(u, knee), 1.0f / knee);
}

// A voicing's filters at one sample rate.
struct Coefficients
{
    BiquadChain<CHAIN> loop;
    BiquadChain<CHAIN> out;
    BiquadChain<CHAIN> feedback;
    float loop_low_pass = 1.0f; // one-pole coefficient (1: pass-through)

    void prepare(const Voicing& v, double sr) {
        loop.design(v.loop, sr);
        out.design(v.out, sr);
        feedback.design(v.feedback, sr);
        loop_low_pass = v.loop_low_pass_hz > 0.0f
                            ? static_cast<float>(
                                  1.0 - std::exp(-2.0 * std::numbers::pi * v.loop_low_pass_hz / sr))
                            : 1.0f;
    }
};

} // namespace dd8

} // namespace namx
