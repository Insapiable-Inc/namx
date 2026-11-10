#pragma once

#include <atomic>

#include "Ce5Chorus.h"
#include "Common.h"
#include "DelayLine.h"
#include "EffectBase.h"

namespace namx
{

// Chorus: a model of a Boss CE-5 Chorus Ensemble (Ce5Chorus.h). Mix is the pedal's E.Level
// (the dry stays, 2.3 dB up, and the chorus never fully mutes), Depth its knob, Rate its Rate
// in Hz (the knob follows the pedal's curve, ce5::RATE_HZ), Low and High its filter knobs.
// Stereo mode is the pedal's two outputs: the chorus left, the dry right. A stereo input
// runs the mono pedal on each channel, with one LFO.
class ChorusProcessor : public EffectBase
{
public:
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
    void set_mix_pct(float pct) {
        mix_pct.store(pct);
    }
    // The filter knobs, 0–100 % of the rotation (100 = fully clockwise, open).
    void set_low_pct(float pct) {
        low_pct.store(pct);
    }
    void set_high_pct(float pct) {
        high_pct.store(pct);
    }

    float get_rate_hz() const {
        return rate_hz.load();
    }
    float get_depth_pct() const {
        return depth_pct.load();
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
    atomic<float> rate_hz{1.0f};
    atomic<float> depth_pct{50.0f};
    atomic<float> mix_pct{50.0f};
    atomic<float> low_pct{100.0f};
    atomic<float> high_pct{100.0f};

    // Double: a float's steps near 1 are 6e-8, 1 % of a slow sweep's increment per sample (the
    // rate came out that far off).
    double lfo_phase{0.0};
    DelayLine line_l, line_r;
    ce5::Tone tone;
    ce5::ToneState tone_state[2];

    // The longest delay the sweep reads, with room: the deepest swing's top is ~8.1 ms.
    static constexpr float MAX_DELAY_MS = 30.0f;

    // One block's settings, from the knobs.
    struct Block
    {
        ce5::Sweep sweep;
        float level, input_ceiling, wet_ceiling, dry_gain, fs;
        double ph_inc;
    };
    Block block_settings();
    // One channel's sample: the dry (after the input clip) and the wet.
    struct Output
    {
        float dry, wet;
    };
    Output process_sample(DelayLine& line, ce5::ToneState& state, float x, float phase,
                          const Block& b);
    void advance_lfo(const Block& b);
};

} // namespace namx
