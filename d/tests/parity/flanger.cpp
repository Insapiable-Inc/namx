#include "FlangerProcessor.h"
#include "parity.hpp"

// The BF-3's two modes: Standard at its defaults with Res up (also over the dynamic
// stimulus); Ultra with Manual long, Depth and Res high and a fast Rate (the smoothing at
// work). The stimulus reaches the clip.
static void configure(namx::FlangerProcessor& flanger, int type, bool fast) {
    flanger.set_type(type);
    flanger.set_feedback_pct(80.0f);
    if (fast) {
        flanger.set_rate_hz(2.0f);
        flanger.set_depth_pct(90.0f);
        flanger.set_range_pct(80.0f);
        flanger.set_feedback_pct(95.0f);
    }
}

static parity::Case standard{"flanger-bf3-standard", [](FILE* file) {
                                 namx::FlangerProcessor flanger;
                                 configure(flanger, namx::FlangerProcessor::BF3_STANDARD, false);
                                 parity::render(file, flanger);
                             }};

static parity::Case ultra{"flanger-bf3-ultra-fast", [](FILE* file) {
                              namx::FlangerProcessor flanger;
                              configure(flanger, namx::FlangerProcessor::BF3_ULTRA, true);
                              parity::render(file, flanger);
                          }};

static parity::Case dynamic{"flanger-bf3-standard-dynamic", [](FILE* file) {
                              namx::FlangerProcessor flanger;
                              configure(flanger, namx::FlangerProcessor::BF3_STANDARD, false);
                              parity::render(file, flanger, false, true);
                          }};

static parity::Case top{"flanger-bf3-top-rate", [](FILE* file) {
                            namx::FlangerProcessor flanger;
                            configure(flanger, namx::FlangerProcessor::BF3_STANDARD, true);
                            flanger.set_rate_hz(10.0f);
                            flanger.set_range_pct(0.0f);
                            parity::render(file, flanger, true);
                        }};
