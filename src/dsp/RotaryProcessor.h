#pragma once

#include <algorithm>
#include <array>
#include <atomic>

#include "Common.h"
#include "DelayLine.h"
#include "EffectBase.h"

namespace namx
{

// Rotary speaker, after a Leslie 122-style cabinet: a crossover splits the signal between a
// treble horn and a bass drum rotor, turning in opposite directions. For each microphone:
//
//   horn  delay  = BASE + HORN_SWING · cos(θh − mic)       Doppler: the mouth moves to/from it
//         level  = 1 + HORN_AM · cos(θh − mic)             louder facing the mic …
//         tone   = a one-pole low-pass from HORN_DULL_HZ (facing away) to HORN_BRIGHT_HZ
//   drum  delay  = BASE + DRUM_SWING · cos(θd − mic),  level = 1 + DRUM_AM · cos(θd − mic)
//
// The rotors' speeds glide between Slow (chorale) and Fast (tremolo) with each rotor's own
// inertia: the light horn gets there in about a second, the heavy drum takes several, which
// is the classic smear of a speed change. Mono: one microphone in front. Stereo (and stereo
// input): two microphones Width × 90° either side. Mix blends the dry signal back in.
//
// Not a measured model (no cabinet to capture): speeds and inertia are the commonly quoted
// 122 figures, the Doppler swing from the horn's ~15 cm radius; no amplifier drive, no
// cabinet resonance.
class RotaryProcessor : public EffectBase
{
public:
    bool supports_stereo_out() const override {
        return true;
    }
    void reset() override;

    void set_fast(bool on) {
        fast.store(on);
    }
    void set_mix_pct(float pct) {
        mix_pct.store(pct);
    }
    // 0 % = the drum only, 50 % = both, 100 % = the horn only.
    void set_balance_pct(float pct) {
        balance_pct.store(pct);
    }
    // The stereo microphones' spread: 0 % = both in front, 100 % = 90° either side.
    void set_width_pct(float pct) {
        width_pct.store(pct);
    }

protected:
    void on_sample_rate_changed(double sr) override;
    void sync_right_channel() override;
    void process_block_mono(float* buf, size_t nframes) override;
    void process_block_dual(float* l, float* r, size_t nframes) override;
    void process_block_stereo_out(float* l, float* r, size_t nframes) override;

private:
    // Transposed direct form II.
    struct Biquad
    {
        float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f, a1 = 0.0f, a2 = 0.0f;
        float s1 = 0.0f, s2 = 0.0f;

        float process(float x) {
            const float y = b0 * x + s1;
            s1 = b1 * x - a1 * y + s2;
            s2 = b2 * x - a2 * y;
            return y;
        }
        void clear() {
            s1 = s2 = 0.0f;
        }
    };

    // One input channel's crossover and rotor delay lines.
    struct Input
    {
        std::array<Biquad, 2> low{}, high{}; // Linkwitz-Riley 4th order (two Butterworths)
        DelayLine horn, drum;

        void clear();
    };
    // One microphone's horn tone (a one-pole low-pass).
    struct Mic
    {
        float tone = 0.0f;
    };

    // The rotors, one cabinet: angle (in turns) and speed (turns per second) each.
    struct Rotor
    {
        float angle = 0.0f;
        float speed = 0.0f;
    };

    // Per block: the knobs, and per sample: the rotors and one microphone's sample.
    struct Block
    {
        float horn_gain = 1.0f, drum_gain = 1.0f, wet = 1.0f, dry = 0.0f, spread = 0.0f;
        float horn_target = 0.0f, drum_target = 0.0f;
        float horn_k = 0.0f, drum_k = 0.0f; // the speeds' glide per sample
    };
    Block block() const;
    void split(Input& in, float x);
    void turn(const Block& b);
    float mic(const Input& in, Mic& m, float angle, const Block& b) const;

    atomic<bool> fast{false};
    atomic<float> mix_pct{100.0f};
    atomic<float> balance_pct{50.0f};
    atomic<float> width_pct{70.0f};

    // Audio thread.
    std::array<Input, 2> inputs{};
    std::array<Mic, 2> mics{};
    Rotor horn, drum;
    float fs = 48000.0f;
    float base = 0.0f, horn_swing = 0.0f, drum_swing = 0.0f; // samples
    float tone_step = 0.0f; // the tone low-pass's coefficient range, see mic()
    bool right_stale = false; // mono / stereo-out blocks didn't feed the right input
};

} // namespace namx
