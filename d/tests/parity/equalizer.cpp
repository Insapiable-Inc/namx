#include <array>

#include "EQProcessor.h"
#include "parity.hpp"

using namx::EQProcessor;

static void set_sliders(EQProcessor& eq, const std::array<double, namx::ge7::SLIDER_COUNT>& db) {
    for (size_t i = 0; i < db.size(); ++i) {
        eq.set_slider(i, db[i]);
    }
}

// The C++ golden test's GE-7 setting (tests/DspGoldenTest.cpp) — boosts and cuts across the
// bands, the shelf all the way down, Level +5 — with both cuts in.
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

// Every slider up, Level too, the cuts open, over the dynamic stimulus.
static parity::Case all_up{"equalizer-ge7-all-up", [](FILE* file) {
                               EQProcessor eq;
                               set_sliders(eq, {15.0, 15.0, 15.0, 15.0, 15.0, 15.0, 15.0, 15.0});
                               parity::render(file, eq, false, true);
                           }};

// The bands moved: some to the ends of their octave, some between, the shelf down an octave.
static parity::Case moved{"equalizer-ge7-frequencies", [](FILE* file) {
                              EQProcessor eq;
                              set_sliders(eq, {12.0, -12.0, 6.0, -3.0, 9.0, -15.0, 15.0, -6.0});
                              const std::array<double, namx::ge7::BAND_COUNT> hz{
                                  45.5365, 300.0, 369.663, 1457.938, 1000.0, 5000.0, 3200.0};
                              for (size_t band = 0; band < hz.size(); ++band) {
                                  eq.set_frequency(band, hz[band]);
                              }
                              parity::render(file, eq);
                          }};
