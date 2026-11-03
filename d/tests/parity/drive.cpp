#include "DriveProcessor.h"
#include "parity.hpp"

// The Tube Screamer at its defaults, and pushed (Drive 80 %, Tone 30 %, Level −6 dB) with the
// loud/quiet stimulus; each channel through its own circuit on the stereo blocks.
static parity::Case defaults{"drive-ts", [](FILE* file) {
                                 namx::DriveProcessor drive;
                                 parity::render(file, drive);
                             }};

static parity::Case pushed{"drive-ts-pushed", [](FILE* file) {
                               namx::DriveProcessor drive;
                               drive.set_drive_pct(80.0f);
                               drive.set_tone_pct(30.0f);
                               drive.set_level(-6.0f);
                               parity::render(file, drive, false, true);
                           }};
