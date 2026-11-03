#include "ChorusProcessor.h"
#include "parity.hpp"

// The CE-5 with E.Level up: mono with the filters open, and the pedal's two outputs with
// both filters part-way down, deeper and faster; the stimulus reaches both clips.
static parity::Case mono{"chorus-ce5", [](FILE* file) {
                             namx::ChorusProcessor chorus;
                             chorus.set_mix_pct(100.0f);
                             parity::render(file, chorus);
                         }};

static parity::Case expanded{"chorus-ce5-stereo-filters", [](FILE* file) {
                                 namx::ChorusProcessor chorus;
                                 chorus.set_mix_pct(100.0f);
                                 chorus.set_rate_hz(2.0f);
                                 chorus.set_depth_pct(80.0f);
                                 chorus.set_low_pct(50.0f);
                                 chorus.set_high_pct(40.0f);
                                 parity::render(file, chorus, true);
                             }};

static parity::Case slow{"chorus-ce5-slow-quiet", [](FILE* file) {
                             namx::ChorusProcessor chorus;
                             chorus.set_mix_pct(30.0f);
                             chorus.set_rate_hz(0.25f);
                             chorus.set_depth_pct(100.0f);
                             chorus.set_low_pct(0.0f);
                             chorus.set_high_pct(90.0f);
                             parity::render(file, chorus, false, true);
                         }};
