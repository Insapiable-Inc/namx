module parity.equalizer_test;

import namx.dsp.equalizer;
import parity.harness;

/// equalizer.cpp's mixed(): the C++ golden test's GE-7 setting (tests/DspGoldenTest.cpp) —
/// boosts and cuts across the bands, the shelf all the way down, Level +5 — with both
/// cuts in.
private enum EqualizerParameters mixed = {
    sliders: [-5, 10, 0, -10, 5, 15, -15, 5],
    lowCutHz: 80,
    highCutHz: 5000,
};

/// Every slider up, Level too; the cuts open.
private enum EqualizerParameters allUp = {sliders: [15, 15, 15, 15, 15, 15, 15, 15]};

/// The bands moved: some to the ends of their octave, some between, the shelf down an octave.
private enum EqualizerParameters moved = {
    sliders: [12, -12, 6, -3, 9, -15, 15, -6],
    frequenciesHz: [45.5365, 300.0, 369.663, 1457.938, 1000.0, 5000.0, 3200.0],
};

shared static this() {
    register("equalizer-ge7", exact, (expected) {
        Equalizer eq;
        return largestError(eq, mixed, expected);
    });
    register("equalizer-ge7-expand", exact, (expected) {
        Equalizer eq;
        return largestError(eq, mixed, expected, true);
    });
    register("equalizer-ge7-all-up", exact, (expected) {
        Equalizer eq;
        return largestError(eq, allUp, expected, false, true);
    });
    register("equalizer-ge7-frequencies", exact, (expected) {
        Equalizer eq;
        return largestError(eq, moved, expected);
    });
}
