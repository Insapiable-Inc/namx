#include "TransposeProcessor.h"
#include "parity.hpp"

// The filter bank down a fourth (the old harness's case), up a fifth at Mix 60 % with the
// loud/quiet stimulus, and at unison in continuous mode (the shifter running at ratio 1); each
// channel through its own shifter on the stereo blocks.
static parity::Case down{"transpose-down", [](FILE* file) {
                             namx::TransposeProcessor transpose;
                             transpose.set_semitones(-5.0f);
                             parity::render(file, transpose);
                         }};

static parity::Case up{"transpose-up-mix", [](FILE* file) {
                           namx::TransposeProcessor transpose;
                           transpose.set_semitones(7.0f);
                           transpose.set_mix_pct(60.0f);
                           parity::render(file, transpose, false, true);
                       }};

static parity::Case unison{"transpose-continuous", [](FILE* file) {
                               namx::TransposeProcessor transpose;
                               transpose.set_continuous(true);
                               parity::render(file, transpose);
                           }};
