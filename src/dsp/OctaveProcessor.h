#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>

#include "Common.h"
#include "EffectBase.h"
#include "FilterBankShifter.h"
#include "YinPitch.h"

namespace namx
{

// Octave: a model of the Boss OC-5 Octave, fitted to captures of the real pedal (2026-10-29;
// the study and its data are in captures/boss/oc-5/README.md, tools/capture/analyze_oc5.py).
// The pedal's controls: Direct, +1 Oct, −1 Oct, −2 Oct / Range (the −2 octave's level in
// Vintage, Range in Poly), and the Vintage / Poly switch. GUITAR mode only (BASS isn't
// measured).
//
//   dry      clip at −8.1 dB re the guitar's peak, then Direct (the clip is before the knob)
//   Vintage  a divider: a comparator with hysteresis on the input band-passed at the pitch a
//            YIN estimator finds (YinPitch.h; the fundamental, not a strong harmonic) toggles
//            a flip-flop → the −1 square, a second one → the −2. Each is
//            scaled by the input's envelope (through a 750 Hz low-pass: the divider's band,
//            the −2 narrower), rounded by a one-pole at twice its own frequency and
//            high-passed at 15 Hz. +1 is a sawtooth-like wave (fast rise, slow fall, the
//            measured harmonics) at twice the tracked pitch, synced to the input's cycles,
//            from the second cycle on, scaled by the whole input's envelope.
//   Poly     two polyphonic shifters (FilterBankShifter, NAM-X's Transpose): −1 on the input
//            under Range's ceiling (an 8th-order low-pass, ~520 Hz at 12:00, ~1.1 kHz at
//            5:00), +1 on all of it. Range at 7:00 is a different engine: a clean sine an
//            octave under the lowest note, from the Vintage tracker.
//
// Levels are the measured ones re the input (a 0 dB note → the −1 square's fundamental at
// −5.7 dB at 12:00, and so on); every knob follows the one measured audio taper. Not
// modelled: the 1 ms converter delay, the subs' uneven duty (their even harmonics), the
// −2's steeper fall above 659 Hz beyond what its narrower envelope gives, Range between
// 7:00 and 12:00 (guessed), the pedal's idle noise. The dry clip is placed against an
// ASSUMED −6 dBFS guitar peak at NAM-X's input, as for the other pedal models: a hotter
// input squares off more of every attack, as the pedal does (up to 8 dB).
class OctaveProcessor : public EffectBase
{
public:
    // Mode values (preset key octave/mode): append only.
    enum Mode : int
    {
        VINTAGE = 0,
        POLY = 1,
    };
    static constexpr int MODE_COUNT = 2;

    void reset() override;

    void set_direct_pct(float pct) {
        direct_pct.store(pct);
    }
    void set_up_pct(float pct) {
        up_pct.store(pct);
    }
    void set_down_pct(float pct) {
        down_pct.store(pct);
    }
    // The −2 octave's level in Vintage, Range in Poly.
    void set_down2_pct(float pct) {
        down2_pct.store(pct);
    }
    void set_mode(int new_mode) {
        mode.store(std::clamp(new_mode, 0, MODE_COUNT - 1));
    }

protected:
    void on_sample_rate_changed(double sr) override;
    void sync_right_channel() override;
    void process_block_mono(float* buf, size_t n) override {
        process_channel(buf, n, 0);
    }
    void process_block_dual(float* l, float* r, size_t n) override {
        process_channel(l, n, 0);
        process_channel(r, n, 1);
    }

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
        void low_pass(float hz, float q, float fs);
        void band_pass(float hz, float q, float fs); // 0 dB at hz
    };
    // A one-pole low-pass (a = 1 − pole) or, as `high`, its complement.
    struct OnePole
    {
        float a = 1.0f;
        float y = 0.0f;

        float low(float x) {
            y += a * (x - y);
            return y;
        }
        float high(float x) {
            return x - low(x);
        }
    };

    // One channel's tracker and octave state: plain data (copied by sync_right_channel).
    struct Channel
    {
        YinPitch pitch; // the fundamental's period
        Biquad detect; // band-pass at it: the comparator's input
        float detect_hz = 0.0f; // where `detect` is tuned
        float narrow = 1.0f; // the −2's extra fall above the band, at detect_hz
        std::array<Biquad, 2> band{}; // 4th-order low-pass: the divider's level
        float detect_env = 0.0f; // peak followers
        float band_peak = 0.0f, full_peak = 0.0f;
        OnePole band_env, full_env; // … smoothed
        bool armed = false; // the input went under −hysteresis since the last cycle
        float last_detect = 0.0f; // the comparator's input one sample ago
        float since = 0.0f; // samples since the last rising crossing's sample
        float lag = 0.0f; // how far (samples) that crossing lay before its sample
        float period = 0.0f; // the input's period in samples (0 = none yet)
        int cycles = 0; // valid cycles in a row (+1 starts on the second)
        float flip1 = 1.0f, flip2 = 1.0f; // the −1 and −2 flip-flops
        OnePole round1, round2; // the subs' rounding (set per cycle)
        OnePole sag1, sag2; // … and their 15 Hz high-pass
        float up_phase = 0.0f; // +1, in cycles
        float sine_phase = 0.0f; // Range 7:00's sub, in cycles
        // Per-sample phase corrections toward the input's last cycle, spread over the next
        // one (a phase-locked loop: snapping each cycle clicked), and fades in and out.
        float up_pull = 0.0f, sine_pull = 0.0f;
        OnePole up_gate, sine_gate;
        std::array<Biquad, 4> ceiling{}; // Poly −1: Range's low-pass

        void clear();
    };

    void process_channel(float* buf, size_t n, size_t ch);
    // One sample of the tracker and the Vintage / Range-7:00 octaves (already scaled by
    // their knobs); the Poly shifters' outputs are added by the caller.
    float track(Channel& c, float x, bool vintage, bool sine_sub);
    void design_ceiling(float range_fraction);

    atomic<float> direct_pct{50.0f};
    atomic<float> up_pct{0.0f};
    atomic<float> down_pct{50.0f};
    atomic<float> down2_pct{0.0f};
    atomic<int> mode{VINTAGE};

    // Audio thread.
    std::array<Channel, 2> channels{};
    std::array<FilterBankShifter, 2> shift_down, shift_up; // Poly, per channel
    // Whether each shifter ran last block: one switched back on starts clean, not from the
    // audio it held when it stopped (the BUGS.md 05/06 kind of stale state).
    std::array<bool, 2> down_live{}, up_live{};
    int last_mode = VINTAGE;
    float designed_range = -1.0f;
    Biquad ceiling_design[4];
    // Per block: the knobs' gains.
    float direct_gain = 0.0f, up_gain = 0.0f, down_gain = 0.0f, down2_gain = 0.0f;
    float fs = 48000.0f;
    float detect_release = 0.0f, envelope_release = 0.0f;
    float floor_level = 0.0f; // the comparator's least hysteresis
    float min_period = 0.0f, max_period = 0.0f;
    std::array<float, 256> down_buf{}, up_buf{};
};

} // namespace namx
