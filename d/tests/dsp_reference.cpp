#include <array>
#include <cstdio>
#include <cstdlib>

#include "ChorusProcessor.h"
#include "CompressorProcessor.h"
#include "DelayProcessor.h"
#include "DriveProcessor.h"
#include "DynamicWahProcessor.h"
#include "EQProcessor.h"
#include "FlangerProcessor.h"
#include "NoiseGateProcessor.h"
#include "PhaserProcessor.h"
#include "ReverbProcessor.h"
#include "TransposeProcessor.h"
#include "TremoloProcessor.h"
#include "VolumeProcessor.h"
template <class T>
void render(FILE* file, T& effect, bool expand = false) {
    effect.set_stereo_mode(expand);
    effect.set_enabled(true);
    for (double rate : {44100., 48000., 96000.}) {
        effect.set_sample_rate(rate);
        effect.reset();
        for (int block = 0; block < 128; ++block) {
            std::array<float, 257> left{}, right{};
            for (int i = 0; i < 257; ++i) {
                left[i] = ((i + block * 257) % 97 - 48) / 64.0f;
                right[i] = ((i + block * 257) % 53 - 26) / 64.0f;
            }
            bool stereo = block >= 4 && block < 9;
            if (expand && !stereo) {
                right = left;
            }
            effect.process(left.data(), right.data(), left.size(), stereo);
            if (std::fwrite(left.data(), sizeof(float), left.size(), file) != left.size() ||
                std::fwrite(right.data(), sizeof(float), right.size(), file) != right.size()) {
                std::abort();
            }
        }
    }
}
int main(int argc, char** argv) {
    if (argc != 2) {
        return 1;
    }
    FILE* file = std::fopen(argv[1], "wb");
    if (!file) {
        return 1;
    }
    namx::NoiseGateProcessor gate;
    gate.set_threshold(-18);
    render(file, gate);
    namx::CompressorProcessor compressor;
    render(file, compressor);
    namx::EQProcessor eq;
    eq.set_gain(namx::EQProcessor::Band::BASS, 4);
    eq.set_gain(namx::EQProcessor::Band::MIDDLE, -5);
    eq.set_gain(namx::EQProcessor::Band::HIGH_MID, 3);
    eq.set_gain(namx::EQProcessor::Band::TREBLE, -2);
    eq.set_freq(namx::EQProcessor::Band::LOW_CUT, 80);
    eq.set_freq(namx::EQProcessor::Band::HIGH_CUT, 12000);
    render(file, eq);
    namx::DynamicWahProcessor wah;
    render(file, wah);
    wah.set_pedal_mode(true);
    wah.set_position_pct(80);
    render(file, wah);
    namx::ChorusProcessor chorus;
    for (int mode = 0; mode < 4; ++mode) {
        chorus.set_mode(mode);
        render(file, chorus);
    }
    namx::FlangerProcessor flanger;
    flanger.set_feedback_pct(35);
    render(file, flanger);
    namx::PhaserProcessor phaser;
    phaser.set_feedback_pct(30);
    render(file, phaser);
    namx::DriveProcessor drive;
    render(file, drive);
    namx::DelayProcessor delay;
    delay.set_time(5);
    delay.set_right_time(7);
    render(file, delay);
    namx::ReverbProcessor reverb;
    for (int type = 0; type < 3; ++type) {
        reverb.set_type(type);
        render(file, reverb);
    }
    namx::TransposeProcessor transpose;
    transpose.set_semitones(-5);
    render(file, transpose);
    namx::VolumeProcessor volume;
    volume.set_position_pct(63);
    render(file, volume);
    namx::TremoloProcessor tremolo;
    render(file, tremolo, true);
    for (int mode = 0; mode < 4; ++mode) {
        chorus.set_mode(mode);
        render(file, chorus, true);
    }
    namx::FlangerProcessor stereoFlanger;
    stereoFlanger.set_feedback_pct(35);
    namx::PhaserProcessor stereoPhaser;
    stereoPhaser.set_feedback_pct(30);
    render(file, stereoFlanger, true);
    render(file, stereoPhaser, true);
    namx::DelayProcessor stereoDelay;
    stereoDelay.set_time(5);
    stereoDelay.set_right_time(7);
    stereoDelay.set_shimmer_pct(40);
    render(file, stereoDelay, true);
    reverb.set_shimmer_pct(50);
    for (int type = 0; type < 3; ++type) {
        reverb.set_type(type);
        render(file, reverb, true);
    }
    return std::fclose(file);
}
