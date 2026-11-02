#pragma once

#include <array>
#include <atomic>

#include "Common.h"
#include "EffectBase.h"

namespace namx
{

// Low Bit: the JOYO R-07 Aquarius's Low Bit delay without the delay (measured 2026-11-02,
// captures/joyo/aquarius/README.md on branch captures/aquarius). Despite the name it lowers
// the sample rate, not the bit depth: the pedal keeps every 8th sample of its 44.1 kHz stream
// (5512.5 Hz) with no anti-alias filter in front and holds it, so whatever lies above half
// that rate folds back down as tones that aren't harmonics of the note (and move the other
// way in a bend). A first-order pre-emphasis before the hold (a zero at 1.2 kHz) and its
// inverse after it leave the passband flat but those aliases ~15 dB louder; ~11 kHz and
// ~13 kHz low-passes before and after (fitted to the pedal's aliasing). Its quantization is
// inaudible and isn't modelled. Sample Rate moves the hold (the pedal: 5512.5 Hz); Mix blends
// the dry signal back in.
//
// The hold rarely lands on one of the engine's samples: each held value is the signal
// interpolated (cubic) at the exact instant, and each step is band-limited with a two-sample
// polyBLEP, so the steps don't add aliasing of their own against the engine's rate. That
// takes two samples of latency; the dry is delayed to line up with the held signal's centre.
class LowBitProcessor : public EffectBase
{
public:
    static constexpr float AQUARIUS_RATE_HZ = 5512.5f;

    void reset() override;
    double latency_ms() const override;

    void set_rate_hz(float hz) {
        rate_hz.store(hz);
    }
    void set_mix_pct(float pct) {
        mix_pct.store(pct);
    }

protected:
    void on_sample_rate_changed(double sr) override;
    void sync_right_channel() override;
    void process_block_mono(float* buf, size_t nframes) override;
    void process_block_dual(float* l, float* r, size_t nframes) override;

private:
    // A first-order section (bilinear, each corner prewarped).
    struct FirstOrder
    {
        float b0 = 1.0f, b1 = 0.0f, a1 = 0.0f;
        float x1 = 0.0f, y1 = 0.0f;

        float process(float x) noexcept {
            const float y = b0 * x + b1 * x1 - a1 * y1;
            x1 = x;
            y1 = y;
            return y;
        }
        void clear() noexcept {
            x1 = y1 = 0.0f;
        }
    };

    // Up to 2 + half the longest hold (the lowest Sample Rate at 192 kHz): a power of two.
    static constexpr size_t DRY_SIZE = 128;

    struct Channel
    {
        FirstOrder emphasis, deemphasis, smoothing;
        // The emphasized signal, newest first: e[m+1], e[m], e[m-1], e[m-2] (m = the
        // sample whose step is being placed, one behind the input).
        std::array<float, 4> history{};
        float phase = 0.0f; // of the hold, in holds
        float held = 0.0f;
        float pending = 0.0f; // the staircase at m, still open to the next step's correction
        std::array<float, DRY_SIZE> dry{};
        size_t dry_pos = 0;

        void clear() noexcept;
    };

    // Per block: the hold's step per sample, the dry's delay, the mix ramp's ends.
    struct Block
    {
        float step = 0.0f;
        size_t dry_delay = 0;
        float mix_from = 1.0f, mix_to = 1.0f;
    };
    Block begin_block() noexcept;
    void run(Channel& c, float* buf, size_t nframes, const Block& b) const noexcept;
    void design(Channel& c) const noexcept;

    atomic<float> rate_hz{AQUARIUS_RATE_HZ};
    atomic<float> mix_pct{100.0f};

    // Audio thread.
    std::array<Channel, 2> channels{};
    float fs = 48000.0f;
    float mix = 1.0f; // the last block's, for the ramp
};

} // namespace namx
