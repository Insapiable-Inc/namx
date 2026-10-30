#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

#include "Common.h"

namespace namx
{

// A monophonic pitch estimator for the Octave's tracker: YIN (de Cheveigné & Kawahara 2002)
// on the input decimated to ~12 kHz, a new estimate every HOP decimated samples (~2.7 ms)
// over a WINDOW of ~21 ms. YIN's cumulative-mean normalization and absolute threshold pick
// the fundamental's period, not a strong harmonic's — what zero crossings alone get wrong on
// a real string. An estimate an octave away from the last one has to repeat before it's
// taken (a decaying note's harmonics briefly win). Fixed buffers: no allocation after
// prepare(), audio thread.
class YinPitch
{
public:
    static constexpr size_t WINDOW = 256;
    static constexpr size_t MAX_LAG = 224; // ~54 Hz at 12 kHz
    static constexpr size_t HOP = 32;
    static constexpr float THRESHOLD = 0.15f;
    static constexpr float UNVOICED = 0.4f; // no dip this deep: not a note

    void prepare(double sr) {
        factor = std::max(1, static_cast<int>(std::lround(sr / 12000.0)));
        rate = static_cast<float>(sr) / static_cast<float>(factor);
        // Anti-alias: a 4th-order Butterworth low-pass at 0.4 × the decimated Nyquist.
        const float hz = 0.2f * rate;
        constexpr float Q[2] = {0.5412f, 1.3066f};
        for (size_t k = 0; k < 2; ++k) {
            const float w = 2.0f * std::numbers::pi_v<float> * hz / static_cast<float>(sr);
            const float alpha = std::sin(w) / (2.0f * Q[k]);
            const float c = std::cos(w);
            const float a0 = 1.0f + alpha;
            aa[k] = {(1.0f - c) / 2.0f / a0, (1.0f - c) / a0, (1.0f - c) / 2.0f / a0,
                     -2.0f * c / a0, (1.0f - alpha) / a0};
        }
        min_lag = std::max<size_t>(2, static_cast<size_t>(rate / 1500.0f));
        max_lag = std::min(MAX_LAG, static_cast<size_t>(rate / 55.0f));
        reset();
    }

    void reset() {
        ring.fill(0.0f);
        for (Section& s : aa) {
            s.s1 = s.s2 = 0.0f;
        }
        write = 0;
        filled = 0;
        phase = 0;
        hop_count = 0;
        period = 0.0f;
        candidate = 0.0f;
        voiced = false;
    }

    // One input sample; true when a new estimate was made.
    bool push(float x) {
        for (Section& s : aa) {
            x = s.process(x);
        }
        if (++phase < factor) {
            return false;
        }
        phase = 0;
        ring[write] = x;
        write = (write + 1) % RING;
        filled = std::min(filled + 1, RING);
        if (++hop_count < HOP || filled < WINDOW + max_lag + 1) {
            return false;
        }
        hop_count = 0;
        estimate();
        return true;
    }

    // The fundamental's period in input samples (0 = none yet), and whether the last
    // estimate found a note.
    float period_samples() const {
        return period * static_cast<float>(factor);
    }
    bool is_voiced() const {
        return voiced;
    }

private:
    static constexpr size_t RING = 512; // ≥ WINDOW + MAX_LAG + 1

    struct Section
    {
        float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f, a1 = 0.0f, a2 = 0.0f;
        float s1 = 0.0f, s2 = 0.0f;

        float process(float x) {
            const float y = b0 * x + s1;
            s1 = b1 * x - a1 * y + s2;
            s2 = b2 * x - a2 * y;
            return y;
        }
    };

    void estimate() {
        // The last WINDOW + max_lag samples, oldest first.
        const size_t n = WINDOW + max_lag;
        size_t at = (write + RING - n) % RING;
        float energy = 0.0f;
        for (size_t i = 0; i < n; ++i) {
            frame[i] = ring[at];
            at = (at + 1) % RING;
        }
        for (size_t j = 0; j < WINDOW; ++j) {
            energy += frame[j] * frame[j];
        }
        if (energy < 1e-9f) { // ~−75 dBFS rms: nothing played
            voiced = false;
            return;
        }
        // The difference function and its cumulative-mean normalization.
        float running = 0.0f;
        cmnd[0] = 1.0f;
        for (size_t tau = 1; tau <= max_lag; ++tau) {
            float d = 0.0f;
            for (size_t j = 0; j < WINDOW; ++j) {
                const float e = frame[j] - frame[j + tau];
                d += e * e;
            }
            running += d;
            cmnd[tau] = running > 0.0f ? d * static_cast<float>(tau) / running : 1.0f;
        }
        // The first dip under the threshold, down to its minimum; else the deepest dip.
        size_t best = 0;
        for (size_t tau = min_lag; tau <= max_lag; ++tau) {
            if (cmnd[tau] < THRESHOLD) {
                while (tau + 1 <= max_lag && cmnd[tau + 1] < cmnd[tau]) {
                    ++tau;
                }
                best = tau;
                break;
            }
        }
        if (best == 0) {
            best = min_lag;
            for (size_t tau = min_lag + 1; tau <= max_lag; ++tau) {
                if (cmnd[tau] < cmnd[best]) {
                    best = tau;
                }
            }
            if (cmnd[best] > UNVOICED) {
                voiced = false;
                return;
            }
        }
        float lag = static_cast<float>(best);
        if (best > min_lag && best < max_lag) {
            const float a = cmnd[best - 1], b = cmnd[best], c = cmnd[best + 1];
            const float curve = a - 2.0f * b + c;
            if (curve > 1e-9f) {
                lag += 0.5f * (a - c) / curve;
            }
        }
        voiced = true;
        // An octave jump has to be seen twice in a row.
        if (period > 0.0f) {
            const float ratio = lag / period;
            const bool octave_away =
                std::abs(ratio - 2.0f) < 0.1f || std::abs(ratio - 0.5f) < 0.03f;
            if (octave_away && std::abs(lag / std::max(candidate, 1e-6f) - 1.0f) > 0.05f) {
                candidate = lag;
                return;
            }
        }
        candidate = lag;
        period = lag;
    }

    std::array<Section, 2> aa{};
    std::array<float, RING> ring{};
    std::array<float, WINDOW + MAX_LAG> frame{};
    std::array<float, MAX_LAG + 1> cmnd{};
    size_t write = 0, filled = 0, hop_count = 0;
    size_t min_lag = 8, max_lag = MAX_LAG;
    int factor = 4, phase = 0;
    float rate = 12000.0f;
    float period = 0.0f; // decimated samples
    float candidate = 0.0f; // an octave jump waiting for confirmation
    bool voiced = false;
};

} // namespace namx
