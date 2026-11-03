#pragma once

#include <algorithm>
#include <atomic>

#include "Common.h"
#include "Cs3Compressor.h"
#include "EffectBase.h"

namespace namx
{

// Compressor: a model of a Boss CS-3 Compression Sustainer (Cs3Compressor.h), or CS-3
// (refit), its 2026-10-30 candidate (same controls). Threshold is the pedal's Sustain (as the
// input level that reaches its fixed ceiling; the pedal's span), Release its Attack knob (as
// the gain's recovery time, 44–458 ms; the clamp-down follows), Level the output on top of
// the pedal at full Level, Tone its Tone.
class CompressorProcessor : public EffectBase
{
public:
    // Type values (preset key compressor/type): append only. 0 was NAM-X's own compressor,
    // removed 2026-11-03 for the CS-3: a preset with it loads as CS-3.
    enum Type : int
    {
        CS3 = 1,
        CS3_REFIT = 2,
    };
    static constexpr int FIRST_TYPE = CS3;
    static constexpr int LAST_TYPE = CS3_REFIT;

    void set_type(int new_type) {
        type.store(std::clamp(new_type, FIRST_TYPE, LAST_TYPE));
    }
    int get_type() const {
        return type.load();
    }
    // Tone: 0–100 % = 7:00–5:00 (50 = 12:00).
    void set_tone_pct(float pct) {
        tone_pct.store(pct);
    }

    void reset() override;
    void sync_right_channel() override;

    void set_threshold(float db) {
        threshold_db.store(db);
    }
    void set_release(float ms) {
        release_ms.store(ms);
    }
    void set_makeup(float db) {
        makeup_db.store(db);
    }

    float threshold() const {
        return threshold_db.load();
    }
    float release() const {
        return release_ms.load();
    }
    float makeup() const {
        return makeup_db.load();
    }

    // Deepest gain reduction (dB, ≥ 0) since the last take — GUI meter.
    float take_gain_reduction_db() {
        return gr_peak_db.exchange(0.0f);
    }

protected:
    void on_sample_rate_changed(double /*sr*/) override {
        tone_fraction = -1.0f; // redesign at the new rate
        reset();
    }
    void process_block_mono(float* buf, size_t nframes) override;
    void process_block_dual(float* l, float* r, size_t nframes) override;

private:
    void process_channel(float* buf, size_t nframes, int ch);
    void type_edge(int current_type);

    atomic<float> threshold_db{-20.26f}; // matches COMP_THRESH_DEFAULT
    atomic<float> release_ms{100.0f};
    atomic<float> makeup_db{0.0f};
    atomic<float> tone_pct{50.0f};
    atomic<int> type{CS3};
    atomic<float> gr_peak_db{0.0f};

    int last_type = CS3; // audio thread
    // Per-channel state: [0] = mono/L, [1] = R (stereo input).
    float env[2]{0.0f, 0.0f}; // the peak detector, linear
    BiquadChain<cs3::TONE_SECTIONS> tone;
    BiquadChainState<cs3::TONE_SECTIONS> tone_state[2];
    float tone_fraction = -1.0f; // what `tone` is designed for
};

} // namespace namx
