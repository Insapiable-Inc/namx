#pragma once

#include <algorithm>
#include <atomic>

#include "Aw3Wah.h"
#include "Common.h"
#include "EffectBase.h"

namespace namx
{

// Wah: a resonant SVF band-pass swept either by an envelope follower (Auto)
// or by Position (Pedal mode — a MIDI expression pedal's natural target).
//
// Type picks the engine: Wah (the above, the default) or a model of a Boss AW-3 Dynamic
// Wah in its Up, Down or Sharp mode (Aw3Wah.h). In the AW-3 types Sensitivity is the
// pedal's Sens, Position its Manual (both 0–100 % = 7:00–5:00), Decay (detail) its Decay;
// Resonance and the Manual switch do nothing; Mix still blends the dry signal back in.
class DynamicWahProcessor : public EffectBase
{
public:
    // Type values (preset key dynamicWah/type): append only.
    enum Type : int
    {
        WAH = 0,
        AW3_UP = 1,
        AW3_DOWN = 2,
        AW3_SHARP = 3,
    };
    static constexpr int TYPE_COUNT = 4;

    void set_type(int new_type) {
        type.store(std::clamp(new_type, 0, TYPE_COUNT - 1));
    }
    int get_type() const {
        return type.load();
    }
    // AW-3 Decay: 0–100 % = 7:00–5:00 (50 = 12:00).
    void set_aw3_decay_pct(float pct) {
        aw3_decay_pct.store(pct);
    }

    void reset() override;
    void sync_right_channel() override;

    void set_sensitivity_pct(float pct) {
        sensitivity_pct.store(pct);
    }
    void set_resonance_pct(float pct) {
        resonance_pct.store(pct);
    }
    void set_mix_pct(float pct) {
        mix_pct.store(pct);
    }
    void set_pedal_mode(bool on) {
        pedal.store(on);
    }
    void set_position_pct(float pct) {
        position_pct.store(pct);
    } // 0 heel … 100 toe

    float get_sensitivity_pct() const {
        return sensitivity_pct.load();
    }
    float get_resonance_pct() const {
        return resonance_pct.load();
    }
    float get_mix_pct() const {
        return mix_pct.load();
    }

protected:
    void on_sample_rate_changed(double sr) override;
    void process_block_mono(float* buf, size_t nframes) override;
    void process_block_dual(float* l, float* r, size_t nframes) override;

private:
    void process_channel(float* buf, size_t nframes, int ch);

    static constexpr float BASE_FREQ = 400.0f;
    static constexpr float PEAK_FREQ = 3000.0f;

    atomic<float> sensitivity_pct{70.0f};
    atomic<float> resonance_pct{60.0f};
    atomic<float> mix_pct{100.0f};
    atomic<bool> pedal{false};
    atomic<float> position_pct{50.0f};
    float pos_smooth[2]{0.5f, 0.5f}; // de-zippered pedal position per channel

    float env_attack{0.0f};
    float env_release{0.0f};

    // Per-channel state: [0] = mono/L, [1] = R (stereo input).
    float env_per_channel[2]{0.0f, 0.0f};
    float svf_lp[2]{0.0f, 0.0f};
    float svf_bp[2]{0.0f, 0.0f};

    // AW-3 types.
    atomic<int> type{WAH};
    atomic<float> aw3_decay_pct{50.0f};
    int last_type = WAH; // audio thread
    aw3::Engine aw3_engine;
    aw3::Channel aw3_channel[2];
    void aw3_block(float* l, float* r, size_t nframes);
    void type_edge(int current_type);
};

} // namespace namx
