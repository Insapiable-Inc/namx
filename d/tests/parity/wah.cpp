#include "DynamicWahProcessor.h"
#include "parity.hpp"

// The AW-3 in each mode with Sens, Manual and Decay off noon, over the dynamic stimulus (loud,
// −40 dB, loud, −70 dB), so the filter opens, falls back at Decay's pace and parks; Mix below
// 100 in Down and Sharp; and the Stereo switch, which the mono pedal ignores. The settings are
// wah_test.d's.
using namx::DynamicWahProcessor;

static void aw3(FILE* file, int type, float sens_pct, float manual_pct, float decay_pct,
                float mix_pct, bool expand = false) {
    DynamicWahProcessor wah;
    wah.set_type(type);
    wah.set_sensitivity_pct(sens_pct);
    wah.set_position_pct(manual_pct);
    wah.set_decay_pct(decay_pct);
    wah.set_mix_pct(mix_pct);
    parity::render(file, wah, expand, true);
}

static parity::Case up{"wah-aw3-up", [](FILE* file) {
                           aw3(file, DynamicWahProcessor::AW3_UP, 80.0f, 30.0f, 85.0f, 100.0f);
                       }};

static parity::Case down{"wah-aw3-down", [](FILE* file) {
                             aw3(file, DynamicWahProcessor::AW3_DOWN, 35.0f, 70.0f, 15.0f, 75.0f);
                         }};

static parity::Case sharp{"wah-aw3-sharp", [](FILE* file) {
                              aw3(file, DynamicWahProcessor::AW3_SHARP, 65.0f, 15.0f, 40.0f, 60.0f);
                          }};

static parity::Case up_stereo{"wah-aw3-up-stereo", [](FILE* file) {
                                  aw3(file, DynamicWahProcessor::AW3_UP, 20.0f, 90.0f, 60.0f,
                                      100.0f, true);
                              }};
