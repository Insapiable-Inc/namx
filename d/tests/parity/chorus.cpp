#include "ChorusProcessor.h"
#include "parity.hpp"

// The CE-5 with Level at its top: mono with the cuts open, and in stereo with both cuts
// part-way in, deeper and faster; the stimulus reaches both clips.
static parity::Case mono{"chorus-ce5", [](FILE* file) {
                             namx::ChorusProcessor chorus;
                             chorus.set_level_db(2.4f);
                             parity::render(file, chorus);
                         }};

static parity::Case expanded{"chorus-ce5-stereo-filters", [](FILE* file) {
                                 namx::ChorusProcessor chorus;
                                 chorus.set_level_db(2.4f);
                                 chorus.set_rate_hz(2.0f);
                                 chorus.set_depth_pct(80.0f);
                                 chorus.set_low_cut_hz(300.0f);
                                 chorus.set_high_cut_hz(3000.0f);
                                 parity::render(file, chorus, true);
                             }};

static parity::Case slow{"chorus-ce5-slow-quiet", [](FILE* file) {
                             namx::ChorusProcessor chorus;
                             chorus.set_level_db(-16.0f);
                             chorus.set_rate_hz(0.25f);
                             chorus.set_depth_pct(100.0f);
                             chorus.set_low_cut_hz(771.0f);
                             chorus.set_high_cut_hz(12000.0f);
                             parity::render(file, chorus, false, true);
                         }};

// The fastest Rate on a shallow sweep, the High Cut all the way in, in stereo.
static parity::Case fast{"chorus-ce5-fast-shallow", [](FILE* file) {
                             namx::ChorusProcessor chorus;
                             chorus.set_level_db(-6.0f);
                             chorus.set_rate_hz(5.934f);
                             chorus.set_depth_pct(20.0f);
                             chorus.set_low_cut_hz(120.0f);
                             chorus.set_high_cut_hz(640.0f);
                             parity::render(file, chorus, true);
                         }};

// Depth at its bottom (the sweep all but still) and Level off: the dry alone.
static parity::Case still{"chorus-ce5-still", [](FILE* file) {
                              namx::ChorusProcessor chorus;
                              chorus.set_depth_pct(0.0f);
                              parity::render(file, chorus);
                          }};
static parity::Case off{"chorus-ce5-off", [](FILE* file) {
                            namx::ChorusProcessor chorus;
                            chorus.set_level_db(-24.0f);
                            parity::render(file, chorus, true);
                        }};
