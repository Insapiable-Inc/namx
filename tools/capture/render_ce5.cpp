// NAM-X's Chorus (the CE-5 model, ChorusProcessor) rendered offline: a capture's played signal
// through the processor exactly as the app runs it, Stereo on (the pedal's two outputs), for
// checking it against the pedal (tools/capture/ce5/focused.py).
//
//   render_ce5 ELEVEL RATE_HZ DEPTH LOW HIGH < mono.f32 > stereo.f32
//
// ELEVEL, DEPTH, LOW, HIGH: the pedal's knobs, 0–1 of their rotation (7:00–5:00). RATE_HZ: the
// sweep's rate as measured on the take (NAM-X's Rate is in Hz). The sweep starts at its top
// with the first sample: put silence before the signal to place it. Input: raw float32 mono at
// 48 kHz in NAM-X's scale; output interleaved left (the chorus alone, OUTPUT A with a plug in
// B), right (the dry, OUTPUT B); their sum is the mono output. 256-frame blocks. Build from the
// repository root:
//
//   g++ -std=c++23 -O2 -Isrc/dsp tools/capture/render_ce5.cpp src/dsp/ChorusProcessor.cpp -o build-ce5/render_ce5
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <vector>

#include "ChorusProcessor.h"

int main(int argc, char** argv) {
    if (argc != 6) {
        std::fprintf(stderr, "usage: render_ce5 ELEVEL RATE_HZ DEPTH LOW HIGH < mono.f32 > stereo.f32\n");
        return 2;
    }
    namx::ChorusProcessor chorus;
    chorus.set_sample_rate(48000.0);
    chorus.set_enabled(true);
    chorus.set_stereo_mode(true);
    chorus.set_mix_pct(100.0f * std::strtof(argv[1], nullptr));
    chorus.set_rate_hz(std::strtof(argv[2], nullptr));
    chorus.set_depth_pct(100.0f * std::strtof(argv[3], nullptr));
    chorus.set_low_pct(100.0f * std::strtof(argv[4], nullptr));
    chorus.set_high_pct(100.0f * std::strtof(argv[5], nullptr));
    std::vector<float> in;
    float buf[4096];
    size_t got;
    while ((got = std::fread(buf, sizeof(float), 4096, stdin)) > 0) {
        in.insert(in.end(), buf, buf + got);
    }
    std::vector<float> right(in);
    for (size_t done = 0; done < in.size(); done += 256) {
        const size_t n = std::min<size_t>(256, in.size() - done);
        chorus.process(in.data() + done, right.data() + done, n, false);
    }
    std::vector<float> both(2 * in.size());
    for (size_t i = 0; i < in.size(); ++i) {
        both[2 * i] = in[i];
        both[2 * i + 1] = right[i];
    }
    std::fwrite(both.data(), sizeof(float), both.size(), stdout);
    return 0;
}
