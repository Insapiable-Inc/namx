#include "PhaserProcessor.h"
#include "parity.hpp"

// The PH-3 in every mode with the knobs off their defaults: Res up in the Stage modes, a fast
// Step and Rise in stereo, Rate 0 (Stop), and the Stereo switch flipped while it runs. The
// settings are phaser_test.d's.
using namx::PhaserProcessor;

static void configure(PhaserProcessor& phaser, int type, float rate_hz, float depth_pct,
                      float res_pct) {
    phaser.set_type(type);
    phaser.set_rate_hz(rate_hz);
    phaser.set_depth_pct(depth_pct);
    phaser.set_feedback_pct(res_pct);
}

static void ph3(FILE* file, int type, float rate_hz, float depth_pct, float res_pct,
                bool expand = false) {
    PhaserProcessor phaser;
    configure(phaser, type, rate_hz, depth_pct, res_pct);
    parity::render(file, phaser, expand);
}

namespace
{

// The Stereo switch flipped every third block, so mono and expanded blocks meet in both orders
// and lead into the stereo input's: both ways the right voice catches up with the left
// (EffectBase's right_fed, the phaser's right_stale).
struct Switching
{
    PhaserProcessor phaser;
    int block = 0;

    void set_stereo_mode(bool) {
    }
    void set_enabled(bool enabled) {
        phaser.set_enabled(enabled);
    }
    void set_sample_rate(double rate) {
        phaser.set_sample_rate(rate);
        block = 0;
    }
    void reset() {
        phaser.reset();
    }
    bool process(float* left, float* right, size_t frames, bool stereo) {
        phaser.set_stereo_mode(block++ / 3 % 2 == 1);
        return phaser.process(left, right, frames, stereo);
    }
};

} // namespace

static parity::Case four_stage{"phaser-ph3-4stage", [](FILE* file) {
                                   ph3(file, PhaserProcessor::PH3_4_STAGE, 1.3f, 70.0f, 0.0f);
                               }};

static parity::Case four_stage_stereo{"phaser-ph3-4stage-stereo", [](FILE* file) {
                                          ph3(file, PhaserProcessor::PH3_4_STAGE, 1.3f, 70.0f, 0.0f,
                                              true);
                                      }};

static parity::Case eight_stage{"phaser-ph3-8stage-res", [](FILE* file) {
                                    ph3(file, PhaserProcessor::PH3_8_STAGE, 0.8f, 85.0f, 75.0f);
                                }};

static parity::Case ten_stage{"phaser-ph3-10stage-fast", [](FILE* file) {
                                  ph3(file, PhaserProcessor::PH3_10_STAGE, 7.5f, 100.0f, 45.0f);
                              }};

static parity::Case twelve_stage{"phaser-ph3-12stage-res", [](FILE* file) {
                                     ph3(file, PhaserProcessor::PH3_12_STAGE, 2.5f, 60.0f, 90.0f);
                                 }};

static parity::Case rise{"phaser-ph3-rise-stereo", [](FILE* file) {
                             ph3(file, PhaserProcessor::PH3_RISE, 3.0f, 50.0f, 50.0f, true);
                         }};

static parity::Case fall{"phaser-ph3-fall", [](FILE* file) {
                             ph3(file, PhaserProcessor::PH3_FALL, 8.0f, 50.0f, 20.0f);
                         }};

static parity::Case step{"phaser-ph3-step-stereo", [](FILE* file) {
                             ph3(file, PhaserProcessor::PH3_STEP, 6.0f, 90.0f, 30.0f, true);
                         }};

static parity::Case stop{"phaser-ph3-stop", [](FILE* file) {
                             ph3(file, PhaserProcessor::PH3_10_STAGE, 0.0f, 80.0f, 60.0f);
                         }};

static parity::Case switching{"phaser-ph3-switching", [](FILE* file) {
                                  Switching step;
                                  configure(step.phaser, PhaserProcessor::PH3_STEP, 4.5f, 75.0f,
                                            70.0f);
                                  parity::render(file, step, true);
                              }};
