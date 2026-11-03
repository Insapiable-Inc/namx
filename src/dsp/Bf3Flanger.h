#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

#include "BiquadChain.h"
#include "Common.h"

namespace namx
{

// The Boss BF-3 Flanger, STANDARD and ULTRA modes, fitted to captures of a real one
// (2026-10-27; the study and its data are in captures/boss/bf-3/README.md,
// tools/capture/analyze_bf3.py measures STANDARD). A digital flanger:
//
//   STANDARD  line = x + r(Res) · y               y = TONE( line(t − d(t)) )
//             out  = clip( DRY · x + WET · y )
//   ULTRA     v    = x + ρ(Res) · TONE( v(t − d) )            the loop re-enters before
//             out  = clip( DRY · v + TONE( Σ G_k · c_k(Res) · v(t − k·d/2) ) ), k = 1..3
//   d(t)  = floor + swing(Depth) · s(t)^2.5       (after the dry)
//   floor = (1 − b(Depth)) · m(Manual) + b(Depth) · 0.33 ms
//   s(t)  = a 0–1 triangle at the Rate, through a one-pole low-pass at 1.53 Hz
//
// ULTRA is four evenly spaced copies — the dry and three taps at d/2, d, 3d/2, nearly
// equal — with STANDARD's sweep on the middle one. Its Res wiring is the study's best
// reading, not proven; its echoes' levels are calibrated to the pedal's (ULTRA_RES).
// The pedal delays its dry by 0.55 ms (converter latency); here the dry is undelayed and
// the delays are the pedal's dry-to-wet spacings.
//
// STANDARD (refit) is the 2026-10-30 research candidate (tools/research/BF3_PHASE_FOLLOWUP.html,
// BF3_LOCKED_VALIDATION.html), beside STANDARD for an A/B: TONE → REFIT_TONE (three biquads
// fitted to the complex wet response, so the dry/wet sum is right in the bass too), its own
// delay compensation, and the loop fed from this sample's wet instead of the previous one's:
//   w = REFIT_TONE( line(t − d) )      read before the push
//   line = x + r(Res) · w
// It scores 0.40/0.47 dB rms (100 Hz–10 kHz) against the pedal at Res 3:00/5:00 with the
// timing frozen, against STANDARD's 1.21/1.52; the treble (10–16 kHz) is ~0.4 dB worse. Fitted
// at 48 kHz only (the same frequencies and Qs at other rates shift the top octave).
namespace bf3
{

// A hard-played guitar's peak, as for the DD-8 and CE-5 (Dd8Delay.h, Ce5Chorus.h): an
// assumption — the clip sits 0.55 dB over the guitar's peak in the study's rig.
constexpr float REFERENCE_DBFS = -6.0f;
constexpr float CEILING_DB = 0.55f; // re REFERENCE_DBFS, on the summed output

// TONE's own delay (phase slope at 300 Hz–5 kHz), part of every measured spacing: taken
// off the delays so the dry-to-wet spacing stays the pedal's.
constexpr float TONE_DELAY_MS = 0.068f;

// The wet's tone, re 1 kHz (within 0.12 dB rms, 100 Hz–16 kHz; refitted 2026-10-29 with
// tools/capture/fit_voicings.py); also each pass round the loop.
constexpr size_t TONE_SECTIONS = 4;
constexpr FilterChain<TONE_SECTIONS> TONE{{
    {FilterKind::HIGH_PASS, 205.4f, 0.573f, 0.0f},
    {FilterKind::HIGH_PASS, 97.3f, 1.784f, 0.0f},
    {FilterKind::LOW_PASS, 6824.1f, 0.481f, 0.0f},
    {FilterKind::LOW_PASS, 18401.4f, 0.817f, 0.0f},
}};

// The refit's wet tone, re 1 kHz and then REFIT_TONE_DB (on every pass round the loop too),
// and its own delay compensation (in place of TONE_DELAY_MS).
constexpr FilterChain<TONE_SECTIONS> REFIT_TONE{{
    {FilterKind::HIGH_PASS, 148.322387f, 0.544603f, 0.0f},
    {FilterKind::LOW_PASS, 7899.7738f, 0.405237f, 0.0f},
    {FilterKind::LOW_PASS, 9995.4989f, 1.013955f, 0.0f},
    {FilterKind::NONE, 0.0f, 0.707f, 0.0f},
}};
constexpr float REFIT_TONE_DB = -0.24726f;
constexpr float REFIT_DELAY_MS = 0.052985f;

// Levels at 1 kHz re bypass (re-measured 2026-10-29: each was ~2 dB high, the bypass
// reference read low).
constexpr float STANDARD_DRY_DB = -0.13f;
constexpr float STANDARD_WET_DB = 1.45f;
constexpr float ULTRA_DRY_DB = -1.00f;
constexpr std::array<float, 3> ULTRA_TAP_DB{-1.22f, -1.35f, -1.58f}; // at d/2, d, 3d/2

// Knob maps at 7:00, 9:00, 12:00, 3:00, 5:00 (fraction of the rotation), linear in between.
constexpr std::array<float, 5> KNOB_AT{0.0f, 0.2f, 0.5f, 0.8f, 1.0f};

// Manual: the delay after the dry at Depth minimum (ms; log interpolation).
constexpr std::array<float, 5> MANUAL_MS{14.673f, 9.065f, 2.005f, 0.701f, 0.447f};

// Depth: how far the floor moves from Manual's delay toward LOW_MS, and the swing (as at a
// slow Rate; the smoothing takes some off as Rate rises).
constexpr float LOW_MS = 0.33f;
constexpr std::array<float, 5> BLEND{0.0f, 0.368f, 0.657f, 0.882f, 0.984f};
constexpr std::array<float, 5> SWING_MS{0.0f, 1.102f, 4.867f, 10.655f, 14.582f};

constexpr float SMOOTHING_HZ = 1.53f;
constexpr float POWER = 2.5f;

// Rate: the LFO at KNOB_AT (Hz; periods 18.1, 8.1, 3.07, 0.40 and 0.10 s), the manual's
// 0.1–18 s end to end. NAM-X's Rate knob follows this curve, log-interpolated in between.
constexpr std::array<float, 5> RATE_HZ{0.0553f, 0.1228f, 0.326f, 2.52f, 10.0f};

// Res: STANDARD's gain per pass round the loop at 1 kHz (−16.7, −8.1, −3.5, −1.4 dB).
constexpr std::array<float, 5> STANDARD_RES{0.0f, 0.146f, 0.394f, 0.668f, 0.849f};
// ULTRA: the loop's gain (re the dry) and the second and third taps' levels. The taps'
// trims are the structure fit's; the gains are calibrated by rendering this model against
// the pedal's echo levels at 1 kHz (the first eight d/2 slots, Manual 7:00: within 1.9,
// 1.4, 0.9, 0.6 dB rms for Res 9:00 … 5:00).
constexpr std::array<float, 5> ULTRA_RES{0.0f, 0.153f, 0.393f, 0.678f, 0.894f};
constexpr std::array<float, 5> ULTRA_TAP2{1.0f, 0.91f, 0.80f, 0.74f, 0.76f};
constexpr std::array<float, 5> ULTRA_TAP3{1.0f, 0.85f, 0.66f, 0.57f, 0.61f};

// The longest delay any tap reads: 3/2 of the longest sweep, with room.
constexpr float MAX_DELAY_MS = 1.5f * 16.0f + 2.0f;

inline float db_to_gain(float db) {
    return std::pow(10.0f, db / 20.0f);
}

// A knob at `fraction` of its rotation through a map at KNOB_AT.
inline float knob_map(const std::array<float, 5>& map, float fraction) {
    const float x = std::clamp(fraction, 0.0f, 1.0f);
    size_t i = 0;
    while (i + 2 < KNOB_AT.size() && x > KNOB_AT[i + 1]) {
        ++i;
    }
    const float t = (x - KNOB_AT[i]) / (KNOB_AT[i + 1] - KNOB_AT[i]);
    return map[i] + t * (map[i + 1] - map[i]);
}

// The same, interpolating the logarithm (delays).
inline float knob_map_log(const std::array<float, 5>& map, float fraction) {
    std::array<float, 5> logs{};
    std::transform(map.begin(), map.end(), logs.begin(), [](float v) {
        return std::log(v);
    });
    return std::exp(knob_map(logs, fraction));
}

// The sweep's floor and swing (ms after the dry, the tone's delay taken off) for one setting.
struct Sweep
{
    float floor_ms = 0.0f;
    float swing_ms = 0.0f;

    void set(float manual_fraction, float depth_fraction, float tone_delay_ms) {
        const float b = knob_map(BLEND, depth_fraction);
        floor_ms =
            (1.0f - b) * knob_map_log(MANUAL_MS, manual_fraction) + b * LOW_MS - tone_delay_ms;
        swing_ms = knob_map(SWING_MS, depth_fraction);
    }
};

// The LFO: a triangle, one-pole smoothed, to POWER. One per processor.
struct Lfo
{
    float phase = 0.0f;
    float smoothed = 0.0f;

    // The sweep's position (0–1) now, then a step on.
    float next(float phase_step, float smoothing_k) {
        const float triangle = 1.0f - std::abs(2.0f * phase - 1.0f);
        smoothed += smoothing_k * (triangle - smoothed);
        phase += phase_step;
        if (phase >= 1.0f) {
            phase -= 1.0f;
        }
        return std::pow(std::clamp(smoothed, 0.0f, 1.0f), POWER);
    }

    void reset() {
        phase = 0.0f;
        smoothed = 0.0f;
    }
};

inline float smoothing_coefficient(double sr) {
    return static_cast<float>(1.0 - std::exp(-2.0 * std::numbers::pi * SMOOTHING_HZ / sr));
}

} // namespace bf3

} // namespace namx
