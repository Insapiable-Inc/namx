module parity.volume_test;

import namx.dsp.core : Routing;
import namx.dsp.volume;
import parity.harness;
import std.math : abs;

private enum VolumeParameters fixed = {enabled: true, position: 63};

/// Heel to toe and back, a step per block, Mid at −20 dB (volume.cpp's Sweep).
private struct Sweep
{
    Volume volume;
    int block;

    void prepare(double rate) {
        volume.prepare(rate);
        block = 0;
    }

    void process(float[] left, float[] right, Routing routing, in VolumeParameters) {
        const VolumeParameters parameters = {
            enabled: true,
            position: 100 - abs(block % 64 * 4 - 128) * 100 / 128,
            midpointDb: -20,
        };
        ++block;
        volume.process(left, right, routing, parameters);
    }
}

shared static this() {
    register("volume-63", exact, (expected) {
        Volume volume;
        return largestError(volume, fixed, expected);
    });
    register("volume-sweep", exact, (expected) {
        Sweep sweep;
        return largestError(sweep, VolumeParameters.init, expected);
    });
}
