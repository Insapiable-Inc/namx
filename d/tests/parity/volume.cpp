#include <cstdlib>

#include "VolumeProcessor.h"
#include "parity.hpp"

// The pedal at 63 % (between Mid and the toe), and swept heel to toe and back, a step per
// block, Mid at −20 dB (the glide, the fade to silence near the heel).
static parity::Case fixed{"volume-63", [](FILE* file) {
                              namx::VolumeProcessor volume;
                              volume.set_position_pct(63.0f);
                              parity::render(file, volume);
                          }};

class Sweep
{
public:
    Sweep() {
        volume.set_mid(-20.0f);
    }
    void set_stereo_mode(bool on) {
        volume.set_stereo_mode(on);
    }
    void set_enabled(bool on) {
        volume.set_enabled(on);
    }
    void set_sample_rate(double rate) {
        volume.set_sample_rate(rate);
    }
    // A reset snaps the gain to the position it finds: the first block's, as in the engine,
    // where a reset comes just before the block it's for (and as the D port has it).
    void reset() {
        block = 0;
        set_position();
        volume.reset();
    }
    bool process(float* left, float* right, size_t frames, bool stereo) {
        set_position();
        ++block;
        return volume.process(left, right, frames, stereo);
    }

private:
    void set_position() {
        volume.set_position_pct(
            static_cast<float>(100 - std::abs(block % 64 * 4 - 128) * 100 / 128));
    }

    namx::VolumeProcessor volume;
    int block = 0;
};

static parity::Case swept{"volume-sweep", [](FILE* file) {
                              Sweep volume;
                              parity::render(file, volume);
                          }};
