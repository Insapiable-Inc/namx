#pragma once

#include <algorithm>
#include <atomic>

#include "Common.h"
#include "EffectBase.h"
#include "Ph3Phaser.h"
#include "Phase90Circuit.h"

namespace namx
{

// The MXR Phase 90 (Phase90Circuit) with its LFO, plus Depth, Feedback and Mix. Stereo
// runs the right channel's LFO 180° behind.
//
// Type picks the engine: Phase 90 (the above, the default) or one of a Boss PH-3's seven
// modes (Ph3Phaser.h). In the PH-3 types Depth is the pedal's Depth (nothing in Rise and
// Fall), Feedback its Res (90 % = fully clockwise), Rate stays in Hz; Mix does nothing (the
// pedal's mix is fixed). Stereo runs the right channel's LFO half a cycle behind, as for
// the Phase 90 (the pedal itself is mono).
class PhaserProcessor : public EffectBase
{
public:
    // Type values (preset key phaser/type): append only.
    enum Type : int
    {
        PHASE_90 = 0,
        PH3_4_STAGE = 1,
        PH3_8_STAGE = 2,
        PH3_10_STAGE = 3,
        PH3_12_STAGE = 4,
        PH3_RISE = 5,
        PH3_FALL = 6,
        PH3_STEP = 7,
    };
    static constexpr int TYPE_COUNT = 8;

    bool supports_stereo_out() const override {
        return true;
    }
    void reset() override;
    void sync_right_channel() override;

    void set_rate_hz(float hz) {
        rate_hz.store(hz);
    }
    void set_depth_pct(float pct) {
        depth_pct.store(pct);
    }
    void set_feedback_pct(float pct) {
        feedback_pct.store(pct);
    }
    void set_mix_pct(float pct) {
        mix_pct.store(pct);
    }
    void set_type(int new_type) {
        type.store(std::clamp(new_type, 0, TYPE_COUNT - 1));
    }
    int get_type() const {
        return type.load();
    }

    float get_rate_hz() const {
        return rate_hz.load();
    }
    float get_depth_pct() const {
        return depth_pct.load();
    }
    float get_feedback_pct() const {
        return feedback_pct.load();
    }
    float get_mix_pct() const {
        return mix_pct.load();
    }

protected:
    void on_sample_rate_changed(double sr) override;
    void process_block_mono(float* buf, size_t nframes) override;
    void process_block_dual(float* l, float* r, size_t nframes) override;
    void process_block_stereo_out(float* l, float* r, size_t nframes) override;

private:
    atomic<float> rate_hz{0.4f};
    atomic<float> depth_pct{50.0f};
    atomic<float> feedback_pct{0.0f};
    atomic<float> mix_pct{50.0f};

    float lfo_phase{0.0f};
    Phase90Circuit circuit_l, circuit_r;

    // r is null for mono; with stereo_lfo the right channel's LFO runs 180° behind.
    void render(float* l, float* r, size_t nframes, bool stereo_lfo);
    // The Phase 90's LFO as gate − source volts: an asymmetric triangle (rises for 65 %
    // of the period, as in the paper's reference), up from the sweep's low end; Depth
    // 50 % is the pedal's swing, 100 % twice it.
    static float gate_vgs(float phase, float depth);
    // Digital full scale ↔ volts at the pedal's input (≈ a guitar's level at −12 dBFS);
    // the JFETs' grit depends on it.
    static constexpr float VOLTS_PER_UNIT = 1.0f;

    // Mono blocks advance only the left channel; the stereo-out path lines the right one up
    // first (EffectBase calls sync_right_channel only for stereo input — BUGS.md 05).
    bool right_stale = false;

    // PH-3 types (audio thread but `type`).
    atomic<int> type{PHASE_90};
    int last_type = PHASE_90;
    std::array<ph3::Voice, 2> ph3_voice{};
    ph3::Sweep ph3_sweep;
    bool ph3_designed = false; // the voices' fixed filters match last_type and the rate
    bool ph3_fresh = true; // the next control point sets the sections at once
    float ph3_k = 0.0f; // the loop's gain and the output's scale, gliding to Res
    float ph3_s = 1.0f;
    float ph3_glide_k = 0.0f; // ~20 ms
    float ladder_position = 0.0f; // Rise / Fall, in spacings (0–LADDER)
    float step_left = 0.0f; // Step: samples to the next sample-and-hold
    // Sections move at control points CONTROL samples apart, gliding in between.
    static constexpr size_t CONTROL = 16;

    void type_edge(int current_type);
    void ph3_render(float* l, float* r, size_t nframes, bool stereo_lfo);
    void ph3_control(const ph3::Voicing& v, int mode, size_t voices, float offset, size_t samples,
                     float rate);
};

} // namespace namx
