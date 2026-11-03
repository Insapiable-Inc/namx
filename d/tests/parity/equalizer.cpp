#include <array>

#include "EQProcessor.h"
#include "parity.hpp"

using namx::EQProcessor;

static void set_sliders(EQProcessor& eq, const std::array<double, namx::ge7::SLIDER_COUNT>& marks) {
    for (size_t i = 0; i < marks.size(); ++i) {
        eq.set_slider(i, marks[i]);
    }
}

// The C++ golden test's GE-7 setting (tests/DspGoldenTest.cpp) — boosts and cuts across the
// bands, the 6.4 kHz shelf all the way down, Level +5 — with both cuts in.
static void mixed(EQProcessor& eq) {
    set_sliders(eq, {-5.0, 10.0, 0.0, -10.0, 5.0, 15.0, -15.0, 5.0});
    eq.set_cut(EQProcessor::Cut::LOW, 80.0);
    eq.set_cut(EQProcessor::Cut::HIGH, 5000.0);
}

// Mono blocks and the stimulus's stereo ones (each channel through its own state).
static parity::Case ge7{"equalizer-ge7", [](FILE* file) {
                            EQProcessor eq;
                            mixed(eq);
                            parity::render(file, eq);
                        }};

// The stereo mode set: the EQ has no stereo output, so its mono blocks stay mono.
static parity::Case expanded{"equalizer-ge7-expand", [](FILE* file) {
                                 EQProcessor eq;
                                 mixed(eq);
                                 parity::render(file, eq, true);
                             }};

// Every slider up, Level too (the study's clipping take), the cuts open, over the dynamic
// stimulus: the full-level runs clip, the quiet ones stay in the circuit's linear range.
static parity::Case all_up{"equalizer-ge7-all-up", [](FILE* file) {
                               EQProcessor eq;
                               set_sliders(eq, {15.0, 15.0, 15.0, 15.0, 15.0, 15.0, 15.0, 15.0});
                               parity::render(file, eq, false, true);
                           }};
