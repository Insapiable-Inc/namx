#include "NoiseGateProcessor.h"
#include "parity.hpp"

// The NS-2 opening near the top of its range with Decay about 3:00, and at its bottom with the
// shortest Decay; the dynamic stimulus closes it.
static parity::Case high{"gate-ns2", [](FILE* file) {
                             namx::NoiseGateProcessor gate;
                             gate.set_threshold(-40.0f);
                             gate.set_release(220.0f);
                             parity::render(file, gate, false, true);
                         }};

static parity::Case low{"gate-ns2-fast", [](FILE* file) {
                            namx::NoiseGateProcessor gate;
                            gate.set_threshold(-70.0f);
                            gate.set_release(30.0f);
                            parity::render(file, gate, false, true);
                        }};
