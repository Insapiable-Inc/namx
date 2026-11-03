#pragma once

#include <algorithm>
#include <atomic>

#include "Bf3Flanger.h"
#include "Common.h"
#include "DelayLine.h"
#include "EffectBase.h"

namespace namx
{

// Flanger: a model of a Boss BF-3 Flanger (Bf3Flanger.h), its Standard and Ultra modes and
// the 2026-10-30 refit of Standard. Range is the pedal's Manual (100 % = fully
// counter-clockwise, the long end), Depth its Depth, Feedback its Res (0–99 %), Rate its Rate
// in Hz (the knob follows the pedal's curve, bf3::RATE_HZ). The pedal is mono: a stereo input
// runs it on each channel, with one LFO.
class FlangerProcessor : public EffectBase
{
public:
    // Type values (preset key flanger/type): append only. 0 was NAM-X's own flanger, removed
    // 2026-11-03 for the BF-3: a preset with it loads as BF-3 Standard.
    enum Type : int
    {
        BF3_STANDARD = 1,
        BF3_ULTRA = 2,
        BF3_STANDARD_REFIT = 3,
    };
    static constexpr int FIRST_TYPE = BF3_STANDARD;
    static constexpr int LAST_TYPE = BF3_STANDARD_REFIT;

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
    // The pedal's Manual: 0 = fully clockwise (the short end) … 100 = fully counter-clockwise.
    void set_range_pct(float pct) {
        range_pct.store(pct);
    }

    void set_type(int new_type) {
        type.store(std::clamp(new_type, FIRST_TYPE, LAST_TYPE));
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

protected:
    void on_sample_rate_changed(double sr) override;
    void process_block_mono(float* buf, size_t nframes) override;
    void process_block_dual(float* l, float* r, size_t nframes) override;

private:
    atomic<float> rate_hz{0.3f}; // matches FLANGER_RATE_DEFAULT
    atomic<float> depth_pct{50.0f};
    atomic<float> feedback_pct{0.0f};
    atomic<float> range_pct{100.0f};
    atomic<int> type{BF3_STANDARD};

    int last_type = BF3_STANDARD; // audio thread
    DelayLine line_l, line_r;
    BiquadChain<bf3::TONE_SECTIONS> tone;
    BiquadChain<bf3::TONE_SECTIONS> refit_tone; // REFIT_TONE_DB included
    float smoothing_k = 0.0f;
    float glide_k = 0.0f; // knob changes glide over ~20 ms
    bf3::Lfo lfo;
    bf3::Sweep sweep; // gliding toward the knobs

    struct Channel
    {
        BiquadChainState<bf3::TONE_SECTIONS> out_tone, loop_tone;
        float fb = 0.0f; // the loop's last output

        void reset() {
            out_tone.reset();
            loop_tone.reset();
            fb = 0.0f;
        }
    };
    Channel channels[2];

    // One block's settings, from the knobs.
    struct Block
    {
        bf3::Sweep target;
        float fs = 48000.0f;
        float phase_step = 0.0f;
        float ceiling = 1.0f;
        float dry = 1.0f;
        float wet = 1.0f; // STANDARD
        float res = 0.0f; // STANDARD's per pass, ULTRA's loop (re the dry)
        float taps[3] = {}; // ULTRA's d/2, d, 3d/2 levels with Res's trim
        bool ultra = false;
        bool refit = false;
    };
    Block block_settings() const;
    float next_delay_ms(const Block& b);
    float process_sample(DelayLine& line, Channel& ch, float x, float delay_ms,
                         const Block& b) const;
    void type_edge(int current_type);
};

} // namespace namx
