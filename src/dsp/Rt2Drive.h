#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

#include "Oversampler4x.h"

namespace namx::rt2
{

// The RT-2's Drive in Mode III, fitted to the parked-rotor session of 2026-11-21
// (captures/boss/rt-2/README.md → Mode III's Drive). With the rotors stopped each rotor is a
// fixed filter, so its response can be divided out and the Drive's own output read directly:
//
//   gain in (the knob) → a one-pole low-pass → y = F(x − c) → the low-pass's inverse →
//   gain out (the knob) → a DC blocker
//
// F is an odd curve of two parabolas with a continuous slope: A·v² up to V1 (a square-law
// dead zone), then the slope falling linearly to zero at V3, flat after (the ceiling, TOP).
// c is a bias. A leak pulls it away from the curve's centre, towards C_FAR; the signal's
// excursions more than THETA from c pull it back at PULL per second per unit of excess
// (the excess capped at CAP):
//
//   dc/dt = (C_FAR − c) / LEAK_S + PULL · G(x − c),   G odd: sign · clamp(|u| − THETA, 0, CAP)
//
// At rest c sits just outside THETA, so a quiet signal rides the curve's side, nearly clean;
// a louder one pulls the dead zone under itself within 5–40 ms (crossover distortion, then
// the ceiling), and it drifts back out over a few hundred ms once the playing stops. The
// knob only moves the gains: every position is the same curve.
//
// Levels are re the guitar's peak (1.0). Run at 4× the rate (the pedal's own shows little
// aliasing). Mono; nothing here allocates.
class Mode3Drive
{
public:
    // The oversampling filters' delay, in base-rate samples.
    static constexpr double latency_samples() {
        return Oversampler4x::latency_samples();
    }

    void prepare(double rate) {
        const double os_rate = 4.0 * rate;
        low_alpha = static_cast<float>(1.0 - std::exp(-2.0 * std::numbers::pi * LOW_HZ / os_rate));
        leak = static_cast<float>(1.0 - std::exp(-1.0 / (LEAK_S * os_rate)));
        pull = static_cast<float>(PULL / os_rate);
        dc_pole = static_cast<float>(std::exp(-2.0 * std::numbers::pi * DC_HZ / rate));
        reset();
    }

    void reset() {
        oversampler.reset();
        low = 0.0f;
        bias = REST;
        shaped_before = 0.0f;
        dc_in = dc_out = 0.0f;
    }

    // The Drive knob, 0–1 (7:00–5:00): linear in dB between the five measured positions.
    void set_knob(float pos) {
        gain_in = std::pow(10.0f, at(INTO_DB, pos) / 20.0f);
        gain_out = std::pow(10.0f, (at(AFTER_DB, pos) + ROTORS_DB) / 20.0f);
    }

    float process(float x) {
        // audio thread
        std::array<float, 4> s{};
        oversampler.up(x * gain_in, s);
        for (float& v : s) {
            v = shape(v);
        }
        const float y = oversampler.down(s) * gain_out;
        const float out = y - dc_in + dc_pole * dc_out;
        dc_in = y;
        dc_out = out;
        return out;
    }

private:
    // The curve: 8.93·v² to −23.3 dB, the ceiling (−12.2 dB) reached at −7.9 dB.
    static constexpr float A = 8.93024f;
    static constexpr float V1 = 0.068514f;
    static constexpr float V3 = 0.401017f;
    static constexpr float SLOPE = 2.0f * A * V1;
    static constexpr float B = SLOPE / (2.0f * (V3 - V1));
    static constexpr float TOP = A * V1 * V1 + SLOPE * (V3 - V1) / 2.0f;
    // The bias: where the leak pulls it (−16.6 dB) and how slowly, how far from it the
    // signal starts to pull (−24.1 dB) and how hard.
    static constexpr float C_FAR = 0.148188f;
    static constexpr double LEAK_S = 0.4307;
    static constexpr float THETA = 0.062497f;
    static constexpr float CAP = 1.05944f;
    static constexpr double PULL = 63.08;
    // Where the two balance with no signal (−23.7 dB), and the curve's output there: taken
    // off so silence comes out as silence.
    static constexpr float REST =
        static_cast<float>((C_FAR + PULL * LEAK_S * THETA) / (1.0 + PULL * LEAK_S));
    static constexpr float IDLE = -A * REST * REST;
    // The filter round the curve, and the DC blocker after it.
    static constexpr double LOW_HZ = 5000.0;
    static constexpr double DC_HZ = 10.0;
    // The knob: gain into the curve and after it, dB, at 7:00, 9:00, 12:00, 3:00, 5:00 (after
    // it: the fit's values less 0.13 dB, the guitar's level at the pedal's outputs).
    static constexpr std::array<float, 5> POSITION{0.0f, 0.2f, 0.5f, 0.8f, 1.0f};
    static constexpr std::array<float, 5> INTO_DB{0.0f, 18.63f, 27.74f, 32.02f, 33.33f};
    static constexpr std::array<float, 5> AFTER_DB{0.07f, -11.47f, -14.85f, -15.44f, -15.49f};
    // The rotors' filters were fitted on −12 dB white noise through the pedal at Drive 7:00,
    // which the pedal's Drive turned down by 1.22 dB: they hold that gain already.
    static constexpr float ROTORS_DB = 1.22f;

    static float at(const std::array<float, 5>& db, float pos) {
        pos = std::clamp(pos, 0.0f, 1.0f);
        size_t i = 0;
        while (i + 2 < POSITION.size() && pos > POSITION[i + 1]) {
            ++i;
        }
        const float t = (pos - POSITION[i]) / (POSITION[i + 1] - POSITION[i]);
        return db[i] + t * (db[i + 1] - db[i]);
    }

    // One sample at the oversampled rate.
    float shape(float x) {
        low += low_alpha * (x - low);
        const float u = low - bias;
        const float size = std::abs(u);
        const float excess = std::clamp(size - THETA, 0.0f, CAP);
        bias += (C_FAR - bias) * leak + std::copysign(pull * excess, u);
        float f = TOP;
        if (size < V1) {
            f = A * size * size;
        } else if (size < V3) {
            f = TOP - B * (V3 - size) * (V3 - size);
        }
        f = std::copysign(f, u) - IDLE;
        const float y = (f - (1.0f - low_alpha) * shaped_before) / low_alpha;
        shaped_before = f;
        return y;
    }

    Oversampler4x oversampler;
    float low_alpha = 1.0f, leak = 0.0f, pull = 0.0f, dc_pole = 0.0f;
    float gain_in = 1.0f, gain_out = 1.0f;
    float low = 0.0f, bias = REST, shaped_before = 0.0f;
    float dc_in = 0.0f, dc_out = 0.0f;
};

} // namespace namx::rt2
