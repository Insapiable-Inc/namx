#include "DelayProcessor.h"
#include "parity.hpp"

using namx::DelayProcessor;

// The C++ golden test's settings (tests/DspGoldenTest.cpp): Time 180 ms, R Time 270 ms,
// Feedback 70 %, Mix 80 %.
static void golden(DelayProcessor& delay, int type) {
    delay.set_type(type);
    delay.set_time(180.0f);
    delay.set_right_time(270.0f);
    delay.set_feedback_pct(70.0f);
    delay.set_mix_pct(80.0f);
}

// Every DD-8 mode at the golden settings, mono and in stereo (two lines: Time, R Time).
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

// Standard at Feedback 5:00 (the repeats hold) with both cuts in the loop: each repeat
// thinner and darker than the last.
static parity::Case cuts{"delay-dd8-cuts", [](FILE* file) {
                             DelayProcessor delay;
                             golden(delay, DelayProcessor::DD8_STANDARD);
                             delay.set_feedback_pct(90.0f);
                             delay.set_low_cut(300.0f);
                             delay.set_high_cut(2500.0f);
                             parity::render(file, delay);
                         }};

// Tape in stereo with Cross-feed (the repeats partly ping-pong) and the cuts in.
static parity::Case cross{"delay-dd8-cross", [](FILE* file) {
                              DelayProcessor delay;
                              golden(delay, DelayProcessor::DD8_TAPE);
                              delay.set_feedback_pct(80.0f);
                              delay.set_cross_feed(60.0f);
                              delay.set_low_cut(200.0f);
                              delay.set_high_cut(4000.0f);
                              parity::render(file, delay, true);
                          }};

// Analog at Feedback 5:00 (its slow runaway, held by the soft clip) and Level 5:00, in stereo,
// over the dynamic stimulus: the tails run on through the quiet passages.
static parity::Case tails{"delay-dd8-tails", [](FILE* file) {
                              DelayProcessor delay;
                              golden(delay, DelayProcessor::DD8_ANALOG);
                              delay.set_time(120.0f);
                              delay.set_right_time(200.0f);
                              delay.set_feedback_pct(90.0f);
                              delay.set_mix_pct(100.0f);
                              parity::render(file, delay, true, true);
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
