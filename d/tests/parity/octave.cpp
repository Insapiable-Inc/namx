#include "OctaveProcessor.h"
#include "parity.hpp"

// The OC-5's engines with every octave up: Vintage (the tracker, the divider's −1 and −2, the
// +1 wave, the dry clip) and Poly (the shifters under Range's ceiling; Range 7:00's sine).
// Most run the dynamic stimulus: under its −70 dB stretches the tracker loses the note and the
// waves fade out, then it locks on again.
static void configure(namx::OctaveProcessor& octave, int mode, float direct, float down, float up,
                      float down2) {
    octave.set_mode(mode);
    octave.set_direct_pct(direct);
    octave.set_down_pct(down);
    octave.set_up_pct(up);
    octave.set_down2_pct(down2);
}

static parity::Case vintage{"octave-vintage", [](FILE* file) {
                                namx::OctaveProcessor octave;
                                configure(octave, namx::OctaveProcessor::VINTAGE, 65, 70, 60, 55);
                                parity::render(file, octave, false, true);
                            }};

// Every knob at 5:00, the input at full level throughout: the dry clip at its loudest, the
// tracker locked for the whole render.
static parity::Case vintage_full{"octave-vintage-full", [](FILE* file) {
                                     namx::OctaveProcessor octave;
                                     configure(octave, namx::OctaveProcessor::VINTAGE, 100, 100,
                                               100, 100);
                                     parity::render(file, octave);
                                 }};

static parity::Case poly{"octave-poly", [](FILE* file) {
                             namx::OctaveProcessor octave;
                             configure(octave, namx::OctaveProcessor::POLY, 40, 70, 60, 70);
                             parity::render(file, octave, false, true);
                         }};

// Range at 7:00 (its default): the tracker's sine an octave down; +1 is still the shifter.
static parity::Case poly_sine{"octave-poly-sine", [](FILE* file) {
                                  namx::OctaveProcessor octave;
                                  configure(octave, namx::OctaveProcessor::POLY, 50, 80, 55, 0);
                                  parity::render(file, octave, false, true);
                              }};

// The Stereo switch on an effect without a stereo output: expanded blocks are mono ones. Range
// at 5:00 (the highest ceiling), the −1 shifter alone.
static parity::Case poly_expand{"octave-poly-expand", [](FILE* file) {
                                    namx::OctaveProcessor octave;
                                    configure(octave, namx::OctaveProcessor::POLY, 50, 50, 0, 100);
                                    parity::render(file, octave, true);
                                }};

// Knobs that move every few blocks (octave_test.d has the same schedule): Vintage ↔ Poly (each
// switch resets), Range across the sine engine's sliver, the −1 and +1 coming and going — a
// shifter coming back on starts clean.
class Switching
{
public:
    void set_stereo_mode(bool on) {
        octave.set_stereo_mode(on);
    }
    void set_enabled(bool on) {
        octave.set_enabled(on);
    }
    void set_sample_rate(double rate) {
        octave.set_sample_rate(rate);
    }
    void reset() {
        block = 0;
        octave.reset();
    }
    bool process(float* left, float* right, size_t frames, bool stereo) {
        const bool poly = block < 40 || block >= 88;
        configure(octave, poly ? namx::OctaveProcessor::POLY : namx::OctaveProcessor::VINTAGE, 50,
                  block >= 24 && block < 32 ? 0 : 60, (block / 12) % 2 == 1 ? 50 : 0,
                  (block / 8) % 2 == 1 ? 60 : 0);
        ++block;
        return octave.process(left, right, frames, stereo);
    }

private:
    namx::OctaveProcessor octave;
    int block = 0;
};

static parity::Case switching{"octave-switching", [](FILE* file) {
                                  Switching octave;
                                  parity::render(file, octave, false, true);
                              }};
