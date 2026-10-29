#include "PhaserProcessor.h"

#include <algorithm>
#include <cmath>

#include "Common.h"
#include "Constants.h"

namespace namx
{

void PhaserProcessor::on_sample_rate_changed(double sr) {
    circuit_l.prepare(sr);
    circuit_r.prepare(sr);
    ph3_glide_k = static_cast<float>(1.0 - std::exp(-1.0 / (0.02 * sr)));
    ph3_designed = false;
    reset();
}

void PhaserProcessor::sync_right_channel() {
    circuit_r = circuit_l; // plain state, same design
    ph3_voice[1] = ph3_voice[0];
    right_stale = false;
}

void PhaserProcessor::reset() {
    lfo_phase = 0.0f;
    circuit_l.reset();
    circuit_r.reset();
    for (ph3::Voice& v : ph3_voice) {
        v.reset();
    }
    ph3_fresh = true;
    ph3_k = 0.0f;
    ph3_s = 1.0f;
    ladder_position = 0.0f;
    step_left = 0.0f;
    right_stale = false;
}

void PhaserProcessor::process_block_mono(float* buf, size_t nframes) {
    right_stale = true;
    render(buf, nullptr, nframes, false);
}

void PhaserProcessor::process_block_dual(float* l, float* r, size_t nframes) {
    right_stale = false; // EffectBase synced it on the way in
    render(l, r, nframes, false);
}

void PhaserProcessor::process_block_stereo_out(float* l, float* r, size_t nframes) {
    if (right_stale) {
        sync_right_channel();
    }
    render(l, r, nframes, true);
}

void PhaserProcessor::type_edge(int current_type) {
    // A new engine starts from rest, its fixed filters designed for the mode.
    if (current_type != last_type || !ph3_designed) {
        if (current_type != PHASE_90) {
            const ph3::Voicing& v = ph3::voicing(current_type - 1);
            for (ph3::Voice& voice : ph3_voice) {
                voice.reset();
                voice.design(v, static_cast<float>(sample_rate));
            }
            ph3_fresh = true;
            ph3_k = 0.0f;
            ph3_s = 1.0f;
            step_left = 0.0f;
            ph3_designed = true;
        } else if (current_type != last_type) {
            circuit_l.reset();
            circuit_r.reset();
        }
        last_type = current_type;
    }
}

void PhaserProcessor::ph3_control(const ph3::Voicing& v, int mode, size_t voices, float offset,
                                  size_t samples, float rate) {
    // Advance the clocks by `samples`, then point the voices' sections at where they are.
    const float fs = static_cast<float>(sample_rate);
    const int glide = ph3_fresh ? 0 : static_cast<int>(samples);
    ph3_fresh = false;
    lfo_phase += static_cast<float>(samples) * rate / fs;
    lfo_phase -= std::floor(lfo_phase);
    if (mode == ph3::RISE || mode == ph3::FALL) {
        const float ladder = static_cast<float>(ph3::LADDER);
        const float step = static_cast<float>(samples) * rate / fs;
        ladder_position += mode == ph3::RISE ? step : -step;
        ladder_position -= ladder * std::floor(ladder_position / ladder);
        for (size_t c = 0; c < voices; ++c) {
            ph3_voice[c].ladder_to(ladder_position + static_cast<float>(c) * offset, fs, glide);
        }
        return;
    }
    if (mode == ph3::STEP) {
        const float hold = ph3::step_hold_ms(rate) * fs / 1000.0f;
        step_left = std::min(step_left - static_cast<float>(samples), hold);
        const bool sample = step_left <= 0.0f || glide == 0;
        if (step_left <= 0.0f) {
            step_left += hold;
        }
        for (size_t c = 0; c < voices; ++c) {
            ph3::Voice& voice = ph3_voice[c];
            if (sample) {
                voice.held = ph3::triangle(lfo_phase + static_cast<float>(c) * offset);
            }
            voice.sweep_to(v, ph3_sweep.scale(voice.held), fs, glide);
        }
        return;
    }
    for (size_t c = 0; c < voices; ++c) {
        const float tri = ph3::triangle(lfo_phase + static_cast<float>(c) * offset);
        ph3_voice[c].sweep_to(v, ph3_sweep.scale(tri), fs, glide);
    }
}

void PhaserProcessor::ph3_render(float* l, float* r, size_t nframes, bool stereo_lfo) {
    const int mode = last_type - 1;
    const ph3::Voicing& v = ph3::voicing(mode);
    const float rate = std::max(rate_hz.load(), 0.0f);
    const float depth = depth_pct.load() / 100.0f;
    const float res = std::clamp(
        feedback_pct.load() / static_cast<float>(NAMConstants::PHASER_FEEDBACK_MAX), 0.0f, 1.0f);
    ph3_sweep.set(v, depth, rate);
    const float k_target = ph3::knob_map(ph3::RES_K, res) / ph3::RES_K.back() * v.k_full;
    const float s_target = 1.0f - (1.0f - v.s_full) * k_target / v.k_full;
    const size_t voices = r != nullptr ? 2 : 1;
    const float offset = stereo_lfo ? 0.5f : 0.0f; // Rise / Fall: half a spacing
    for (size_t i = 0; i < nframes;) {
        const size_t m = std::min(CONTROL, nframes - i);
        ph3_control(v, mode, voices, offset, m, rate);
        for (size_t j = i; j < i + m; ++j) {
            ph3_k += ph3_glide_k * (k_target - ph3_k);
            ph3_s += ph3_glide_k * (s_target - ph3_s);
            l[j] = ph3_voice[0].process(l[j], v, ph3_k, ph3_s);
            if (r != nullptr) {
                r[j] = ph3_voice[1].process(r[j], v, ph3_k, ph3_s);
            }
        }
        i += m;
    }
}

float PhaserProcessor::gate_vgs(float phase, float depth) {
    static constexpr float RISE = 0.65f;
    const float p = phase - std::floor(phase);
    const float tri = p < RISE ? p / RISE : 1.0f - (p - RISE) / (1.0f - RISE);
    return Phase90Circuit::GATE_BOTTOM_V + 2.0f * depth * Phase90Circuit::GATE_SWING_V * tri;
}

void PhaserProcessor::render(float* l, float* r, size_t nframes, bool stereo_lfo) {
    if (sample_rate <= 0.0) {
        return; // no sample rate yet
    }
    type_edge(type.load());
    if (last_type != PHASE_90) {
        ph3_render(l, r, nframes, stereo_lfo);
        return;
    }
    const float depth = depth_pct.load() / 100.0f;
    // The circuit runs away from ~98 % feedback; the knob stops at 90.
    const float fb_amt =
        std::min(feedback_pct.load(), static_cast<float>(NAMConstants::PHASER_FEEDBACK_MAX)) /
        100.0f;
    const float mix = mix_pct.load() / 100.0f;
    const float ph_inc = rate_hz.load() / static_cast<float>(sample_rate);
    for (size_t i = 0; i < nframes; ++i) {
        const float vgs_l = gate_vgs(lfo_phase, depth);
        l[i] = circuit_l.process(l[i] * VOLTS_PER_UNIT, vgs_l, fb_amt, mix) / VOLTS_PER_UNIT;
        if (r != nullptr) {
            const float vgs_r = stereo_lfo ? gate_vgs(lfo_phase + 0.5f, depth) : vgs_l;
            r[i] = circuit_r.process(r[i] * VOLTS_PER_UNIT, vgs_r, fb_amt, mix) / VOLTS_PER_UNIT;
        }
        lfo_phase += ph_inc;
        if (lfo_phase >= 1.0f) {
            lfo_phase -= 1.0f;
        }
    }
}

} // namespace namx
