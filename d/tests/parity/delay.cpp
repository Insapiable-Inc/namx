#include "DelayProcessor.h"
#include "parity.hpp"

using namx::DelayProcessor;

// Time 180 ms, R Time 270 ms, Feedback 70 %, Level 0 dB: the stimulus reaches the clip and
// the line's limit.
static void golden(DelayProcessor& delay, int type) {
    delay.set_type(type);
    delay.set_time(180.0f);
    delay.set_right_time(270.0f);
    delay.set_feedback_pct(70.0f);
    delay.set_level_db(0.0f);
}

// Every DD-8 mode at those settings, mono and in stereo (one loop, heard at Time and R Time).
static void render_golden(FILE* file, int type, bool stereo) {
    DelayProcessor delay;
    golden(delay, type);
    parity::render(file, delay, stereo);
}

static parity::Case standard{"delay-dd8-standard", [](FILE* file) {
                                 render_golden(file, DelayProcessor::DD8_STANDARD, false);
                             }};
static parity::Case standard_stereo{"delay-dd8-standard-stereo", [](FILE* file) {
                                        render_golden(file, DelayProcessor::DD8_STANDARD, true);
                                    }};
static parity::Case analog{"delay-dd8-analog", [](FILE* file) {
                               render_golden(file, DelayProcessor::DD8_ANALOG, false);
                           }};
static parity::Case analog_stereo{"delay-dd8-analog-stereo", [](FILE* file) {
                                      render_golden(file, DelayProcessor::DD8_ANALOG, true);
                                  }};
static parity::Case tape{"delay-dd8-tape", [](FILE* file) {
                             render_golden(file, DelayProcessor::DD8_TAPE, false);
                         }};
static parity::Case tape_stereo{"delay-dd8-tape-stereo", [](FILE* file) {
                                    render_golden(file, DelayProcessor::DD8_TAPE, true);
                                }};
static parity::Case warm{"delay-dd8-warm", [](FILE* file) {
                             render_golden(file, DelayProcessor::DD8_WARM, false);
                         }};
static parity::Case warm_stereo{"delay-dd8-warm-stereo", [](FILE* file) {
                                    render_golden(file, DelayProcessor::DD8_WARM, true);
                                }};
static parity::Case mod{"delay-dd8-mod", [](FILE* file) {
                            render_golden(file, DelayProcessor::DD8_MOD, false);
                        }};
static parity::Case mod_stereo{"delay-dd8-mod-stereo", [](FILE* file) {
                                   render_golden(file, DelayProcessor::DD8_MOD, true);
                               }};

// Standard at Feedback 100 % (the repeats hold), R Time before Time: the left tap is the
// later one, and the loop's.
static parity::Case hold{"delay-dd8-hold", [](FILE* file) {
                             DelayProcessor delay;
                             golden(delay, DelayProcessor::DD8_STANDARD);
                             delay.set_right_time(60.0f);
                             delay.set_feedback_pct(100.0f);
                             parity::render(file, delay, true);
                         }};

// Tape in stereo at the DD-8's own times (R Time twice Time), short: the wander on both taps.
static parity::Case tape_pairs{"delay-dd8-tape-pairs", [](FILE* file) {
                                   DelayProcessor delay;
                                   golden(delay, DelayProcessor::DD8_TAPE);
                                   delay.set_time(45.0f);
                                   delay.set_right_time(90.0f);
                                   delay.set_feedback_pct(85.0f);
                                   delay.set_level_db(-12.0f);
                                   parity::render(file, delay, true);
                               }};

// Analog at Feedback 100 % and Level at its top, in stereo, over the dynamic stimulus: the
// tails run on through the quiet passages, into the line's soft limit.
static parity::Case tails{"delay-dd8-tails", [](FILE* file) {
                              DelayProcessor delay;
                              golden(delay, DelayProcessor::DD8_ANALOG);
                              delay.set_time(120.0f);
                              delay.set_right_time(200.0f);
                              delay.set_feedback_pct(100.0f);
                              delay.set_level_db(6.0f);
                              parity::render(file, delay, true, true);
                          }};

// Level off: the dry alone.
static parity::Case off{"delay-dd8-off", [](FILE* file) {
                            DelayProcessor delay;
                            golden(delay, DelayProcessor::DD8_WARM);
                            delay.set_level_db(-30.0f);
                            parity::render(file, delay);
                        }};

// The knobs turned during each rate's render: Time and R Time at block 48 (the repeats glide
// to the new times), MODE at block 96 (Mod's voicing starts from rest on Standard's
// repeats). parity::render drives it like an effect.
class TurnedKnobs
{
public:
    void set_stereo_mode(bool on) {
        delay.set_stereo_mode(on);
    }
    void set_enabled(bool on) {
        delay.set_enabled(on);
    }
    void set_sample_rate(double rate) {
        delay.set_sample_rate(rate);
        golden(delay, DelayProcessor::DD8_STANDARD);
        block = 0;
    }
    void reset() {
        delay.reset();
    }
    bool process(float* left, float* right, size_t frames, bool stereo) {
        if (block == 48) {
            delay.set_time(90.0f);
            delay.set_right_time(330.0f);
        } else if (block == 96) {
            delay.set_type(DelayProcessor::DD8_MOD);
        }
        ++block;
        return delay.process(left, right, frames, stereo);
    }

private:
    DelayProcessor delay;
    int block = 0;
};

static parity::Case turns{"delay-dd8-turns", [](FILE* file) {
                              TurnedKnobs knobs;
                              parity::render(file, knobs, true);
                          }};
