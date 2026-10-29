#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

#include "Common.h"

namespace namx
{

// The Boss PH-3 Phase Shifter, every mode, fitted to captures of a real one (2026-10-28;
// the study and its data are in captures/boss/ph-3/README.md, tools/capture/analyze_ph3.py).
// A digital phaser:
//
//   4/8/10 Stage  v = x + k(Res) · HP( z⁻¹ · A(v) )         the loop around the whole engine,
//                 out = s · TONE( DRY · v + WET · A(v) )      the dry inside it
//   12 Stage      a 6 Stage phaser run twice, each pass with the loop round its own three
//                 sections and the dry outside: u′ = DRY · u + WET · A3(u + k · HP(z⁻¹ · …))
//   A             second-order all-pass sections, every frequency × c(t)
//   c(t)          = a(Depth) + b(Depth) · tri(t)²  (4 Stage; the other modes map its range
//                 onto theirs in log), tri a 0–1 triangle at the Rate
//   Step          the 8 Stage sweep, its LFO sampled and held (hold from the Rate)
//   Rise / Fall   a barber pole: notches 1.88 octaves apart sliding one spacing per LFO
//                 period; Depth does nothing
//
// The study's open items show here: 4 Stage's Res is the 10 Stage loop (the pedal's top
// notch fills, this one's doesn't); Rise/Fall's structure isn't the pedal's (a ladder of
// sections an equal step apart, re-seated from one end to the other — only its notch spacing
// and speed are measured); 12 Stage's two passes share one LFO (the pedal's second one
// lags, by an unmeasured amount); Step's hold above Rate 1:30 is the LFO period / 8; Res in
// Rise and Fall, and any distortion, aren't measured. Every loop has one sample of delay
// (8 Stage's fit had none: not realisable). Levels and tone were refitted 2026-10-29 to the
// corrected responses (0.14–0.48 dB rms at Depth 7:00).
namespace ph3
{

enum Mode : int
{
    STAGE_4 = 0,
    STAGE_8,
    STAGE_10,
    STAGE_12,
    RISE,
    FALL,
    STEP,
};
constexpr int MODE_COUNT = 7;

struct Section
{
    float hz = 0.0f;
    float q = 0.7f;
};

constexpr size_t MAX_SECTIONS = 6; // 12 Stage: two passes of three; the Rise/Fall ladder

struct Voicing
{
    std::array<Section, MAX_SECTIONS> sections{};
    size_t count = 0; // per pass
    float low = 1.0f, high = 1.0f; // the section scale's range at full Depth and a slow Rate
    float rest = 1.0f; // … and where Depth 7:00 leaves it (the static filter)
    float dry = 1.0f, wet = 1.0f; // the mix (Res off)
    float hp_hz = 0.0f; // TONE: a one-pole high-pass …
    float shelf_hz = 0.0f; // … and a first-order high shelf
    float shelf_db = 0.0f;
    float k_full = 0.0f; // the loop's gain at Res 5:00
    float s_full = 0.0f; // the output's scale at Res 5:00
    float loop_hp_hz = 0.0f; // the loop's DC blocker
    Section parked{}; // 8 Stage: a fifth section in the loop only, fixed (hz 0 = none)
    bool twin = false; // 12 Stage
    bool ladder = false; // Rise / Fall
};

// 4 Stage: the Depth-7:00 sections (c = 1 at Depth 7:00); the loop is 10 Stage's.
constexpr Voicing STAGE_4_VOICING{
    .sections = {{{209.1f, 0.618f}, {659.7f, 0.645f}}},
    .count = 2,
    .low = 0.244f,
    .high = 11.287f,
    .rest = 1.0f,
    .dry = 0.757f,
    .wet = 0.757f,
    .hp_hz = 52.3f,
    .shelf_hz = 2695.0f,
    .shelf_db = 0.35f,
    .k_full = 0.681f,
    .s_full = 0.877f,
    .loop_hp_hz = 54.9f,
};
// 8 and 10 Stage: the sections fitted jointly to frozen sweeps and the folded cycle (the
// Depth-7:00 fit alone isn't unique and doesn't sweep); `rest` is the scale on them closest
// to the Depth-7:00 response (not close: 5–6 dB rms).
constexpr Voicing STAGE_8_VOICING{
    .sections = {{{599.6f, 0.655f}, {1024.5f, 0.423f}, {1198.0f, 0.358f}, {2696.9f, 0.128f}}},
    .count = 4,
    .low = 0.46f,
    .high = 5.16f,
    .rest = 0.90f,
    .dry = 0.823f,
    .wet = 0.836f,
    .hp_hz = 221.4f,
    .shelf_hz = 2047.0f,
    .shelf_db = 0.56f,
    .k_full = 0.714f,
    .s_full = 0.762f,
    .loop_hp_hz = 242.5f,
    .parked = {8336.0f, 0.602f},
};
constexpr Voicing STAGE_10_VOICING{
    .sections = {{{448.7f, 0.67f},
                  {936.4f, 1.104f},
                  {3145.9f, 0.886f},
                  {3774.9f, 0.077f},
                  {10081.4f, 1.108f}}},
    .count = 5,
    .low = 0.50f,
    .high = 5.31f,
    .rest = 0.868f,
    .dry = 0.766f,
    .wet = 0.768f,
    .hp_hz = 55.1f,
    .shelf_hz = 12324.0f,
    .shelf_db = -0.54f,
    .k_full = 0.681f,
    .s_full = 0.877f,
    .loop_hp_hz = 54.9f,
};
constexpr Voicing STAGE_12_VOICING{
    .sections = {{{1152.7f, 0.959f}, {1437.0f, 0.27f}, {2999.1f, 0.775f}}},
    .count = 3,
    .low = 0.32f,
    .high = 5.10f,
    .rest = 1.0f,
    .dry = 0.712f,
    .wet = 0.638f,
    .hp_hz = 58.4f,
    .shelf_hz = 1399.0f,
    .shelf_db = -1.64f,
    .k_full = 0.706f,
    .s_full = 0.58f,
    .loop_hp_hz = 103.0f,
    .twin = true,
};

// Rise / Fall: LADDER sections LADDER_OCTAVES apart from LADDER_BOTTOM_HZ, 4 Stage's mix
// and tone, 10 Stage's loop. Each section fades in over the bottom spacing and out over the
// top one (blended with its input), so it wraps from one end to the other unheard.
constexpr size_t LADDER = 6;
constexpr float LADDER_OCTAVES = 1.88f;
constexpr float LADDER_BOTTOM_HZ = 8.0f; // the top section reaches 19.9 kHz
constexpr float LADDER_Q = 0.62f;
constexpr Voicing LADDER_VOICING{
    .count = LADDER,
    .low = 1.0f,
    .high = 1.0f,
    .rest = 1.0f,
    .dry = 0.757f,
    .wet = 0.757f,
    .hp_hz = 52.3f,
    .shelf_hz = 2695.0f,
    .shelf_db = 0.35f,
    .k_full = 0.681f,
    .s_full = 0.877f,
    .loop_hp_hz = 54.9f,
    .ladder = true,
};

inline const Voicing& voicing(int mode) {
    switch (mode) {
        case STAGE_8:
        case STEP:
            return STAGE_8_VOICING;
        case STAGE_10:
            return STAGE_10_VOICING;
        case STAGE_12:
            return STAGE_12_VOICING;
        case RISE:
        case FALL:
            return LADDER_VOICING;
        default:
            return STAGE_4_VOICING;
    }
}

// Knob maps at 7:00, 9:00, 12:00, 3:00, 5:00 (fraction of the rotation), linear in between.
constexpr std::array<float, 5> KNOB_AT{0.0f, 0.2f, 0.5f, 0.8f, 1.0f};

// Depth: 4 Stage's c = a + b · tri² (7:00 stops the sweep at the static sections).
constexpr std::array<float, 5> DEPTH_A{1.0f, 0.912f, 0.609f, 0.316f, 0.244f};
constexpr std::array<float, 5> DEPTH_B{0.0f, 0.947f, 4.257f, 9.009f, 11.043f};
constexpr float FULL_LOW = 0.244f;
constexpr float FULL_HIGH = 11.287f;

// Fast Rates shrink the swing and raise its centre (4 Stage, Depth 5:00).
constexpr std::array<float, 3> FAST_HZ{4.64f, 12.1f, 21.5f};
constexpr std::array<float, 3> FAST_LOW{0.244f, 0.725f, 1.42f};
constexpr std::array<float, 3> FAST_HIGH{11.287f, 10.375f, 8.76f};

// Res: the loop's gain (8 Stage's ladder; ≈ 0.7 · fraction^0.6), scaled to each mode's k_full.
constexpr std::array<float, 5> RES_K{0.0f, 0.245f, 0.443f, 0.634f, 0.698f};

// Step: the hold against the LFO's rate; above the last, the LFO period / 8.
constexpr std::array<float, 5> STEP_HZ{0.047f, 0.225f, 0.394f, 0.654f, 1.77f};
constexpr std::array<float, 5> STEP_MS{350.0f, 178.0f, 121.0f, 86.0f, 71.0f};

inline float knob_map(const std::array<float, 5>& map, float fraction) {
    const float x = std::clamp(fraction, 0.0f, 1.0f);
    size_t i = 0;
    while (i + 2 < KNOB_AT.size() && x > KNOB_AT[i + 1]) {
        ++i;
    }
    const float t = (x - KNOB_AT[i]) / (KNOB_AT[i + 1] - KNOB_AT[i]);
    return map[i] + t * (map[i + 1] - map[i]);
}

// y at x on a table, interpolating in log x (x clamped to the table's ends).
template <size_t N>
float log_interpolate(const std::array<float, N>& xs, const std::array<float, N>& ys, float x,
                      bool log_y) {
    const float lx = std::log(std::clamp(x, xs.front(), xs.back()));
    size_t i = 0;
    while (i + 2 < N && lx > std::log(xs[i + 1])) {
        ++i;
    }
    const float t = (lx - std::log(xs[i])) / (std::log(xs[i + 1]) - std::log(xs[i]));
    if (log_y) {
        return std::exp(std::log(ys[i]) + t * (std::log(ys[i + 1]) - std::log(ys[i])));
    }
    return ys[i] + t * (ys[i + 1] - ys[i]);
}

inline float step_hold_ms(float rate_hz) {
    if (rate_hz > STEP_HZ.back()) {
        return 1000.0f / (8.0f * rate_hz);
    }
    return log_interpolate(STEP_HZ, STEP_MS, rate_hz, true);
}

inline float triangle(float phase) {
    const float p = phase - std::floor(phase);
    return 1.0f - std::abs(2.0f * p - 1.0f);
}

// The section scale for one setting and LFO position (tri 0–1).
struct Sweep
{
    float a = 1.0f, b = 0.0f; // 4 Stage's law at this Depth
    float depth = 0.0f;
    float fast_low = FULL_LOW, fast_gamma = 1.0f; // the fast-Rate remap at full Depth
    // 4 Stage's range → the mode's, in log, each side of the rest point on its own.
    float mode_rest = 1.0f, gamma_below = 1.0f, gamma_above = 1.0f;

    void set(const Voicing& v, float depth_fraction, float rate_hz) {
        depth = std::clamp(depth_fraction, 0.0f, 1.0f);
        a = knob_map(DEPTH_A, depth);
        b = knob_map(DEPTH_B, depth);
        const float span = std::log(FULL_HIGH / FULL_LOW);
        fast_low = log_interpolate(FAST_HZ, FAST_LOW, rate_hz, true);
        fast_gamma = std::log(log_interpolate(FAST_HZ, FAST_HIGH, rate_hz, true) / fast_low) / span;
        mode_rest = v.rest;
        gamma_below = std::log(v.low / v.rest) / std::log(FULL_LOW);
        gamma_above = std::log(v.high / v.rest) / std::log(FULL_HIGH);
    }

    float scale(float tri) const {
        float c4 = a + b * tri * tri;
        if (fast_gamma != 1.0f || fast_low != FULL_LOW) {
            const float fast = fast_low * std::pow(c4 / FULL_LOW, fast_gamma);
            c4 *= std::pow(fast / c4, depth);
        }
        return mode_rest * std::pow(c4, c4 < 1.0f ? gamma_below : gamma_above);
    }
};

// A second-order all-pass, direct form I (stays all-pass while its coefficients glide).
struct AllPass
{
    float a1 = 0.0f, a2 = 0.0f;
    float step1 = 0.0f, step2 = 0.0f; // per-sample glide toward the next control point
    float x1 = 0.0f, x2 = 0.0f, y1 = 0.0f, y2 = 0.0f;

    float process(float x) {
        a1 += step1;
        a2 += step2;
        const float y = a2 * x + a1 * x1 + x2 - a1 * y1 - a2 * y2;
        x2 = x1;
        x1 = x;
        y2 = y1;
        y1 = y;
        return y;
    }

    void clear() {
        x1 = x2 = y1 = y2 = 0.0f;
    }

    // As if it had passed its input straight through: what an all-pass far below or above
    // the band nearly does (Rise / Fall re-seat sections there; clearing them clicked).
    void seat() {
        y1 = x1;
        y2 = x2;
    }

    // RBJ's all-pass at hz, glided to over `samples` (0 = at once).
    void target(float hz, float q, float fs, int samples) {
        const float top = std::min(21900.0f, 0.46f * fs);
        const float w = 2.0f * std::numbers::pi_v<float> * std::clamp(hz, 1.0f, top) / fs;
        const float alpha = std::sin(w) / (2.0f * q);
        const float t1 = -2.0f * std::cos(w) / (1.0f + alpha);
        const float t2 = (1.0f - alpha) / (1.0f + alpha);
        if (samples <= 0) {
            a1 = t1;
            a2 = t2;
            step1 = step2 = 0.0f;
        } else {
            step1 = (t1 - a1) / static_cast<float>(samples);
            step2 = (t2 - a2) / static_cast<float>(samples);
        }
    }
};

// A first-order section (bilinear designs).
struct FirstOrder
{
    float b0 = 1.0f, b1 = 0.0f, a1 = 0.0f;
    float x1 = 0.0f, y1 = 0.0f;

    float process(float x) {
        const float y = b0 * x + b1 * x1 - a1 * y1;
        x1 = x;
        y1 = y;
        return y;
    }

    void clear() {
        x1 = y1 = 0.0f;
    }

    void high_pass(float hz, float fs) {
        const float k = std::tan(std::numbers::pi_v<float> * hz / fs);
        b0 = 1.0f / (1.0f + k);
        b1 = -b0;
        a1 = -(1.0f - k) / (1.0f + k);
    }

    // Unity at DC, `db` at Nyquist, corner at hz.
    void high_shelf(float hz, float db, float fs) {
        const float g = std::pow(10.0f, db / 20.0f);
        const float k = std::tan(std::numbers::pi_v<float> * std::min(hz, 0.45f * fs) / fs);
        b0 = (g + k) / (1.0f + k);
        b1 = (k - g) / (1.0f + k);
        a1 = (k - 1.0f) / (1.0f + k);
    }
};

// One channel of the pedal.
struct Voice
{
    std::array<AllPass, 2 * MAX_SECTIONS> ap{}; // the chain (twin: 0–2, 3–5), then parked
    FirstOrder hp, shelf;
    std::array<FirstOrder, 2> loop_hp{}; // twin: one loop per pass
    std::array<float, 2> fb{};
    std::array<float, LADDER> exponent{}; // Rise / Fall: each section's place on the ladder
    std::array<float, LADDER> weight{}; // … and how much of it is heard (0 at the ends)
    float held = 0.0f; // Step: the sampled LFO

    void reset() {
        for (AllPass& s : ap) {
            s.clear();
        }
        hp.clear();
        shelf.clear();
        for (FirstOrder& f : loop_hp) {
            f.clear();
        }
        fb = {};
    }

    // Filters that don't move: TONE and the loops' high-passes.
    void design(const Voicing& v, float fs) {
        hp.high_pass(v.hp_hz, fs);
        shelf.high_shelf(v.shelf_hz, v.shelf_db, fs);
        for (FirstOrder& f : loop_hp) {
            f.high_pass(v.loop_hp_hz, fs);
        }
        if (v.parked.hz > 0.0f) {
            ap[v.count].target(v.parked.hz, v.parked.q, fs, 0);
        }
    }

    // The chain's sections at scale c, glided to over `samples`.
    void sweep_to(const Voicing& v, float c, float fs, int samples) {
        for (size_t i = 0; i < v.count; ++i) {
            const Section& s = v.sections[i];
            ap[i].target(s.hz * c, s.q, fs, samples);
            if (v.twin) {
                ap[v.count + i].target(s.hz * c, s.q, fs, samples);
            }
        }
    }

    // Rise / Fall: the ladder at `position` (in spacings, 0–LADDER); a section that wrapped
    // round to the other end starts there at once, seated.
    void ladder_to(float position, float fs, int samples) {
        for (size_t i = 0; i < LADDER; ++i) {
            float e = std::fmod(static_cast<float>(i) + position, static_cast<float>(LADDER));
            if (e < 0.0f) {
                e += static_cast<float>(LADDER);
            }
            const bool wrapped = std::abs(e - exponent[i]) > 0.5f * static_cast<float>(LADDER);
            exponent[i] = e;
            const float edge = std::clamp(std::min(e, static_cast<float>(LADDER) - e), 0.0f, 1.0f);
            weight[i] = edge * edge * (3.0f - 2.0f * edge);
            const float hz = LADDER_BOTTOM_HZ * std::exp2(LADDER_OCTAVES * e);
            if (wrapped) {
                ap[i].seat();
                ap[i].target(hz, LADDER_Q, fs, 0);
            } else {
                ap[i].target(hz, LADDER_Q, fs, samples);
            }
        }
    }

    float process(float x, const Voicing& v, float k, float s) {
        float core;
        if (v.twin) {
            float u = x;
            for (size_t p = 0; p < 2; ++p) {
                float w = u + k * loop_hp[p].process(fb[p]);
                for (size_t i = 0; i < v.count; ++i) {
                    w = ap[p * v.count + i].process(w);
                }
                fb[p] = w;
                u = v.dry * u + v.wet * w;
            }
            core = u;
        } else {
            const float in = x + k * loop_hp[0].process(fb[0]);
            float a = in;
            if (v.ladder) {
                for (size_t i = 0; i < LADDER; ++i) {
                    a += weight[i] * (ap[i].process(a) - a);
                }
            } else {
                for (size_t i = 0; i < v.count; ++i) {
                    a = ap[i].process(a);
                }
            }
            fb[0] = v.parked.hz > 0.0f ? ap[v.count].process(a) : a;
            core = v.dry * in + v.wet * a;
        }
        return s * shelf.process(hp.process(core));
    }
};

} // namespace ph3

} // namespace namx
