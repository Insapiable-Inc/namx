#include "RotaryProcessor.h"
#include "parity.hpp"

// The rotary speaker slow and fast, with one microphone (mono) and two (the Stereo switch:
// expanded blocks), Balance, Width and Mix off their defaults; and a speed change, the rotors
// gliding up and back down with their own inertia.
static void configure(namx::RotaryProcessor& rotary, bool fast, float mix, float balance,
                      float width) {
    rotary.set_fast(fast);
    rotary.set_mix_pct(mix);
    rotary.set_balance_pct(balance);
    rotary.set_width_pct(width);
}

static parity::Case slow{"rotary-slow", [](FILE* file) {
                             namx::RotaryProcessor rotary;
                             configure(rotary, false, 100, 50, 70);
                             parity::render(file, rotary);
                         }};

static parity::Case slow_stereo{"rotary-slow-stereo", [](FILE* file) {
                                    namx::RotaryProcessor rotary;
                                    configure(rotary, false, 80, 30, 40);
                                    parity::render(file, rotary, true);
                                }};

// Fast from the start: a reset starts the rotors at the switch's speed.
static parity::Case fast{"rotary-fast", [](FILE* file) {
                             namx::RotaryProcessor rotary;
                             configure(rotary, true, 100, 70, 70);
                             parity::render(file, rotary);
                         }};

static parity::Case fast_stereo{"rotary-fast-stereo", [](FILE* file) {
                                    namx::RotaryProcessor rotary;
                                    configure(rotary, true, 100, 50, 100);
                                    parity::render(file, rotary, true);
                                }};

// Fast for blocks 24–79 (rotary_test.d has the same schedule): the rotors speed up, then
// slow down. A reset happens with the switch where block 0 has it, as the engine's would.
class SpeedChange
{
public:
    SpeedChange() {
        configure(rotary, false, 90, 60, 85);
    }
    void set_stereo_mode(bool on) {
        rotary.set_stereo_mode(on);
    }
    void set_enabled(bool on) {
        rotary.set_enabled(on);
    }
    void set_sample_rate(double rate) {
        rotary.set_sample_rate(rate);
    }
    void reset() {
        block = 0;
        rotary.set_fast(fast_at(0));
        rotary.reset();
    }
    bool process(float* left, float* right, size_t frames, bool stereo) {
        rotary.set_fast(fast_at(block++));
        return rotary.process(left, right, frames, stereo);
    }

private:
    static bool fast_at(int block) {
        return block >= 24 && block < 80;
    }

    namx::RotaryProcessor rotary;
    int block = 0;
};

static parity::Case speed_change{"rotary-speed-change", [](FILE* file) {
                                     SpeedChange rotary;
                                     parity::render(file, rotary, true);
                                 }};
