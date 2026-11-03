module parity.equalizer_test;

import namx.dsp.equalizer;
import parity.harness;

/// equalizer.cpp's mixed(): the C++ golden test's GE-7 setting (tests/DspGoldenTest.cpp) —
/// boosts and cuts across the bands, the 6.4 kHz shelf all the way down, Level +5 — with both
/// cuts in.
private enum EqualizerParameters mixed = {
    sliders: [-5, 10, 0, -10, 5, 15, -15, 5],
    lowCutHz: 80,
    highCutHz: 5000,
};

/// Every slider up, Level too; the cuts open.
private enum EqualizerParameters allUp = {sliders: [15, 15, 15, 15, 15, 15, 15, 15]};

shared static this() {
    register("equalizer-ge7", 2e-5f, (expected) {
        Equalizer eq;
        return largestError(eq, mixed, expected);
    });
    register("equalizer-ge7-expand", 2e-5f, (expected) {
        Equalizer eq;
        return largestError(eq, mixed, expected, true);
    });
    register("equalizer-ge7-all-up", 2e-5f, (expected) {
        Equalizer eq;
        return largestError(eq, allUp, expected, false, true);
    });
}
