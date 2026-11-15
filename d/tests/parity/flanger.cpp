#include "FlangerProcessor.h"
#include "parity.hpp"

// The BF-3's two modes: Standard at its defaults with Feedback up (also over the dynamic
// stimulus); Ultra with Manual short of its longest, Depth and Feedback high and a fast Rate
// (the smoothing at work). The stimulus reaches the clip.
static void configure(namx::FlangerProcessor& flanger, int type, bool fast) {
    flanger.set_type(type);
    flanger.set_feedback_pct(60.0f);
    if (fast) {
        flanger.set_rate_hz(2.0f);
        flanger.set_depth_pct(90.0f);
        flanger.set_manual_ms(6.0f);
        flanger.set_feedback_pct(85.0f);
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

// Stereo (the right sweep an eighth of a cycle ahead) at the top Rate, Manual at its shortest
// and Feedback at its top.
static parity::Case top{"flanger-bf3-stereo-top-rate", [](FILE* file) {
                            namx::FlangerProcessor flanger;
                            configure(flanger, namx::FlangerProcessor::BF3_STANDARD, true);
                            flanger.set_rate_hz(10.0f);
                            flanger.set_manual_ms(0.447f);
                            flanger.set_feedback_pct(89.0f);
                            parity::render(file, flanger, true);
                        }};

// Ultra in stereo, slow and shallow, over the dynamic stimulus.
static parity::Case wide{"flanger-bf3-ultra-stereo", [](FILE* file) {
                             namx::FlangerProcessor flanger;
                             flanger.set_type(namx::FlangerProcessor::BF3_ULTRA);
                             flanger.set_rate_hz(0.0553f);
                             flanger.set_depth_pct(15.0f);
                             flanger.set_manual_ms(2.0f);
                             flanger.set_feedback_pct(30.0f);
                             parity::render(file, flanger, true, true);
                         }};
