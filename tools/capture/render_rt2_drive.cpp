// The RT-2's Mode III Drive alone (rt2::Mode3Drive) rendered offline, for checking the C++
// against the fitted model (tools/capture/rt2/drive3.py).
//
//   render_rt2_drive KNOB [RATE] < mono.f32 > mono.f32
//
// KNOB 0-1 (7:00-5:00). Input and output: raw float32 mono, 1.0 = the guitar's peak. Build
// from the repository root:
//
//   g++ -std=c++23 -O2 -Isrc/dsp tools/capture/render_rt2_drive.cpp -o render_rt2_drive
#include <cstdio>
#include <cstdlib>
#include <vector>

#include "Rt2Drive.h"

int main(int argc, char** argv) {
    if (argc < 2) {
        std::fprintf(stderr, "usage: render_rt2_drive KNOB [RATE] < mono.f32 > mono.f32\n");
        return 2;
    }
    namx::rt2::Mode3Drive drive;
    drive.prepare(argc > 2 ? std::strtod(argv[2], nullptr) : 48000.0);
    drive.set_knob(std::strtof(argv[1], nullptr));
    std::vector<float> buf(4096);
    size_t got;
    while ((got = std::fread(buf.data(), sizeof(float), buf.size(), stdin)) > 0) {
        for (size_t i = 0; i < got; ++i) {
            buf[i] = drive.process(buf[i]);
        }
        std::fwrite(buf.data(), sizeof(float), got, stdout);
    }
    return 0;
}
