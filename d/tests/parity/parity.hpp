#pragma once

// Parity cases, C++ side: each case renders one configured C++ effect over the shared
// stimulus into <directory>/<name>.bin (reference.cpp's main). The D side (harness.d)
// renders its port over the same stimulus and compares, case by case, by name.
//
// A case file (one per effect, e.g. tremolo.cpp) registers its cases at static
// initialization:
//
//   static parity::Case tr2{"tremolo-tr2", [](FILE* file) {
//       namx::TremoloProcessor tremolo;
//       tremolo.set_rate_hz(7.0f);
//       parity::render(file, tremolo);
//   }};

#include <array>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include <utility>
#include <vector>

namespace parity
{

// The stimulus, per rate: BLOCKS blocks of FRAMES frames of two sawtooth-like waves (the
// left one 97 samples per period, the right one 53, peaks ±0.75). Blocks 4–8 are a stereo
// input, the rest mono; with `expand` (the effect's stereo mode) mono blocks carry the left
// wave on both sides, as the engine's would.
constexpr std::array<double, 3> RATES{44100.0, 48000.0, 96000.0};
constexpr int BLOCKS = 128;
constexpr int FRAMES = 257;

inline float left_input(int block, int i) {
    return static_cast<float>((i + block * FRAMES) % 97 - 48) / 64.0f;
}

inline float right_input(int block, int i) {
    return static_cast<float>((i + block * FRAMES) % 53 - 26) / 64.0f;
}

inline bool stereo_block(int block) {
    return block >= 4 && block < 9;
}

// With `dynamic`, the input's level per block, in runs of 16 blocks (~90 ms at 44.1 kHz):
// full, −40 dB, full, −70 dB — so gates close, compressors recover and followers fall.
inline float dynamic_level(int block) {
    switch ((block / 16) % 4) {
        case 1:
            return 0.01f;
        case 3:
            return 0.0003f;
        default:
            return 1.0f;
    }
}

struct Case;

inline std::vector<Case*>& registry() {
    static std::vector<Case*> cases;
    return cases;
}

struct Case
{
    std::string name;
    std::function<void(FILE*)> write;

    Case(std::string case_name, std::function<void(FILE*)> writer)
        : name(std::move(case_name))
        , write(std::move(writer)) {
        for (const Case* other : registry()) {
            if (other->name == name) { // one would overwrite the other's reference
                std::fprintf(stderr, "duplicate parity case %s\n", name.c_str());
                std::abort();
            }
        }
        registry().push_back(this);
    }
};

// Renders `effect` (enabled, in stereo mode when `expand`) over the stimulus at every rate,
// resetting it per rate, and writes each block's left then right frames. `dynamic` scales
// each block's input by dynamic_level().
template <class Effect>
void render(FILE* file, Effect& effect, bool expand = false, bool dynamic = false) {
    effect.set_stereo_mode(expand);
    effect.set_enabled(true);
    for (const double rate : RATES) {
        effect.set_sample_rate(rate);
        effect.reset();
        for (int block = 0; block < BLOCKS; ++block) {
            std::array<float, FRAMES> left{}, right{};
            const float level = dynamic ? dynamic_level(block) : 1.0f;
            for (int i = 0; i < FRAMES; ++i) {
                left[i] = level * left_input(block, i);
                right[i] = level * right_input(block, i);
            }
            const bool stereo = stereo_block(block);
            if (expand && !stereo) {
                right = left;
            }
            effect.process(left.data(), right.data(), left.size(), stereo);
            if (std::fwrite(left.data(), sizeof(float), left.size(), file) != left.size() ||
                std::fwrite(right.data(), sizeof(float), right.size(), file) != right.size()) {
                std::abort();
            }
        }
    }
}

} // namespace parity
