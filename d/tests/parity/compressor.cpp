#include "CompressorProcessor.h"
#include "parity.hpp"

// Sustain about 12:00, a fast Attack (short recovery), Tone brighter, some Level; the
// dynamic stimulus has it clamp down and recover. Both modes, and the refit at a slow Attack.
static void configure(namx::CompressorProcessor& compressor, int type, float release_ms) {
    compressor.set_type(type);
    compressor.set_threshold(-38.0f);
    compressor.set_release(release_ms);
    compressor.set_tone_pct(70.0f);
    compressor.set_makeup(10.0f);
}

static parity::Case cs3{"compressor-cs3", [](FILE* file) {
                            namx::CompressorProcessor compressor;
                            configure(compressor, namx::CompressorProcessor::CS3, 62.0f);
                            parity::render(file, compressor, false, true);
                        }};

static parity::Case refit{"compressor-cs3-refit", [](FILE* file) {
                              namx::CompressorProcessor compressor;
                              configure(compressor, namx::CompressorProcessor::CS3_REFIT, 62.0f);
                              parity::render(file, compressor, false, true);
                          }};

static parity::Case refit_slow{"compressor-cs3-refit-slow", [](FILE* file) {
                                   namx::CompressorProcessor compressor;
                                   configure(compressor, namx::CompressorProcessor::CS3_REFIT,
                                             400.0f);
                                   compressor.set_tone_pct(20.0f);
                                   parity::render(file, compressor, false, true);
                               }};
