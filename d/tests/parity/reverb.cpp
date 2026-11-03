#include <array>
#include <cstdlib>
#include <string>

#include "ReverbProcessor.h"
#include "parity.hpp"

// The RV-6's six modes, mono and in stereo (outputs A and B), at the C++ golden test's knobs
// (Level 70, Tone 35, Time 60: off noon, so every law counts); the knobs' ends in Hall, Plate,
// Room and Spring, some with the loud/quiet stimulus (dynamic) so the tails fall to near
// silence; Shimmer's long tail likewise; and every mode in turn with the knobs moving (rendered
// here block by block, as reverb_test.d does).

namespace
{

using Type = namx::ReverbProcessor::Type;

struct Knobs
{
    float time = 60.0f;
    float tone = 35.0f;
    float level = 70.0f;
};

void configure(namx::ReverbProcessor& reverb, Type type, Knobs knobs) {
    reverb.set_type(static_cast<int>(type));
    reverb.set_room_size_pct(knobs.time);
    reverb.set_damping_pct(knobs.tone);
    reverb.set_mix_pct(knobs.level);
}

// One case per routing: "<name>" mono, "<name>-stereo" expanded.
struct Both
{
    parity::Case mono, stereo;

    Both(const std::string& name, Type type, Knobs knobs = {}, bool dynamic = false)
        : mono(name,
               [=](FILE* file) {
                   namx::ReverbProcessor reverb;
                   configure(reverb, type, knobs);
                   parity::render(file, reverb, false, dynamic);
               })
        , stereo(name + "-stereo", [=](FILE* file) {
            namx::ReverbProcessor reverb;
            configure(reverb, type, knobs);
            parity::render(file, reverb, true, dynamic);
        }) {
    }
};

Both modulate{"reverb-rv6-modulate", Type::RV6_MODULATE};
Both spring{"reverb-rv6-spring", Type::RV6_SPRING};
Both plate{"reverb-rv6-plate", Type::RV6_PLATE};
Both hall{"reverb-rv6-hall", Type::RV6_HALL};
Both room{"reverb-rv6-room", Type::RV6_ROOM};
Both shimmer{"reverb-rv6-shimmer", Type::RV6_SHIMMER};

// Time between 7:00 and 9:00 and Tone at its dark end; every knob at its other end; Time and Tone
// near there over the quiet runs; Spring's start and tail likewise; Shimmer at full Time, its
// octaves high.
Both hallShort{"reverb-rv6-hall-short-dark", Type::RV6_HALL, {10.0f, 5.0f, 50.0f}};
Both plateFull{"reverb-rv6-plate-long-bright-full", Type::RV6_PLATE, {100.0f, 100.0f, 100.0f}};
Both roomLong{"reverb-rv6-room-long-bright", Type::RV6_ROOM, {95.0f, 90.0f, 45.0f}, true};
Both springTail{"reverb-rv6-spring-tail", Type::RV6_SPRING, {80.0f, 65.0f, 85.0f}, true};
Both shimmerLong{"reverb-rv6-shimmer-long", Type::RV6_SHIMMER, {100.0f, 80.0f, 85.0f}, true};

// Every mode in turn, 16 blocks each, the knobs moving every block (the same schedule as
// reverb_test.d's sweep()); stereo out, the stimulus's stereo blocks included.
parity::Case sweep{
    "reverb-rv6-sweep", [](FILE* file) {
        namx::ReverbProcessor reverb;
        reverb.set_stereo_mode(true);
        reverb.set_enabled(true);
        for (const double rate : parity::RATES) {
            reverb.set_sample_rate(rate);
            reverb.reset();
            for (int block = 0; block < parity::BLOCKS; ++block) {
                const int type = static_cast<int>(Type::RV6_MODULATE) + block / 16 % 6;
                reverb.set_type(type);
                reverb.set_room_size_pct(static_cast<float>(block % 7 * 15));
                reverb.set_damping_pct(static_cast<float>(block % 5 * 25));
                reverb.set_mix_pct(static_cast<float>(40 + block % 3 * 30));
                std::array<float, parity::FRAMES> left{}, right{};
                for (int i = 0; i < parity::FRAMES; ++i) {
                    left[i] = parity::left_input(block, i);
                    right[i] = parity::right_input(block, i);
                }
                const bool stereo = parity::stereo_block(block);
                if (!stereo) {
                    right = left;
                }
                reverb.process(left.data(), right.data(), left.size(), stereo);
                if (std::fwrite(left.data(), sizeof(float), left.size(), file) != left.size() ||
                    std::fwrite(right.data(), sizeof(float), right.size(), file) != right.size()) {
                    std::abort();
                }
            }
        }
    }};

} // namespace
