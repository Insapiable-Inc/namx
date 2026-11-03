module parity.octave_test;

import namx.dsp.core : Routing;
import namx.dsp.octave;
import parity.harness;

private enum OctaveParameters vintage = {
    enabled: true, directPercent: 65, downPercent: 70, upPercent: 60, down2Percent: 55,
};
private enum OctaveParameters vintageFull = {
    enabled: true, directPercent: 100, downPercent: 100, upPercent: 100, down2Percent: 100,
};
private enum OctaveParameters poly = {
    enabled: true, directPercent: 40, downPercent: 70, upPercent: 60, down2Percent: 70,
    mode: OctaveMode.poly,
};
private enum OctaveParameters polySine = {
    enabled: true, directPercent: 50, downPercent: 80, upPercent: 55, down2Percent: 0,
    mode: OctaveMode.poly,
};
private enum OctaveParameters polyExpand = {
    enabled: true, directPercent: 50, downPercent: 50, upPercent: 0, down2Percent: 100,
    mode: OctaveMode.poly,
};

/// octave.cpp's Switching: the knobs move every few blocks.
private struct Switching
{
    Octave octave;
    int block;

    void prepare(double rate) {
        octave.prepare(rate);
        block = 0;
    }

    void process(float[] left, float[] right, Routing routing, in OctaveParameters) {
        OctaveParameters parameters = {
            enabled: true,
            directPercent: 50,
            downPercent: block >= 24 && block < 32 ? 0 : 60,
            upPercent: (block / 12) % 2 == 1 ? 50 : 0,
            down2Percent: (block / 8) % 2 == 1 ? 60 : 0,
            mode: block < 40 || block >= 88 ? OctaveMode.poly : OctaveMode.vintage,
        };
        ++block;
        octave.process(left, right, routing, parameters);
    }
}

shared static this() {
    register("octave-vintage", 2e-5f, (expected) {
        Octave octave;
        return largestError(octave, vintage, expected, false, true);
    });
    register("octave-vintage-full", 2e-5f, (expected) {
        Octave octave;
        return largestError(octave, vintageFull, expected);
    });
    // Pitch shifting: the +1 shifter (transpose.d's FilterBankShifter) drifts from the C++ one
    // by a few 1e-4 over a render (its phasors integrate Phobos's and glibc's last-bit
    // differences); alone it reaches 2.8e-4, scaled here by +1 OCT's level.
    register("octave-poly", 5e-4f, (expected) {
        Octave octave;
        return largestError(octave, poly, expected, false, true);
    });
    register("octave-poly-sine", 5e-4f, (expected) {
        Octave octave;
        return largestError(octave, polySine, expected, false, true);
    });
    register("octave-poly-expand", 2e-5f, (expected) {
        Octave octave;
        return largestError(octave, polyExpand, expected, true);
    });
    register("octave-switching", 2e-5f, (expected) {
        Switching switching;
        return largestError(switching, OctaveParameters.init, expected, false, true);
    });
}
