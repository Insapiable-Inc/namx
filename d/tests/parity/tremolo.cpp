#include "TremoloProcessor.h"
#include "parity.hpp"

// The TR-2 at a fast Rate, deep, between triangle and square; mono and in stereo (auto-pan).
static void configure(namx::TremoloProcessor& tremolo) {
    tremolo.set_rate_hz(7.0f);
    tremolo.set_depth_pct(85.0f);
    tremolo.set_wave_pct(70.0f);
}

static parity::Case mono{"tremolo-tr2", [](FILE* file) {
                             namx::TremoloProcessor tremolo;
                             configure(tremolo);
                             parity::render(file, tremolo);
                         }};

static parity::Case expanded{"tremolo-tr2-stereo", [](FILE* file) {
                                 namx::TremoloProcessor tremolo;
                                 configure(tremolo);
                                 parity::render(file, tremolo, true);
                             }};

// Wave up and Depth down, slow: the rail under the squared wave, and Wave's top at a low rate.
static parity::Case rail{"tremolo-tr2-rail", [](FILE* file) {
                             namx::TremoloProcessor tremolo;
                             tremolo.set_rate_hz(2.0f);
                             tremolo.set_depth_pct(30.0f);
                             tremolo.set_wave_pct(100.0f);
                             parity::render(file, tremolo);
                         }};
