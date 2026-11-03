module parity.rotary_test;

import namx.dsp.core : Routing;
import namx.dsp.rotary;
import parity.harness;

private enum RotaryParameters slow = {enabled: true};
private enum RotaryParameters slowStereo = {
    enabled: true, mixPercent: 80, balancePercent: 30, widthPercent: 40,
};
private enum RotaryParameters fast = {enabled: true, fast: true, balancePercent: 70};
private enum RotaryParameters fastStereo = {enabled: true, fast: true, widthPercent: 100};
private enum RotaryParameters speedChange = {
    enabled: true, mixPercent: 90, balancePercent: 60, widthPercent: 85,
};

/// rotary.cpp's SpeedChange: Fast for blocks 24–79.
private struct SpeedChange
{
    Rotary rotary;
    int block;

    void prepare(double rate) {
        rotary.prepare(rate);
        block = 0;
    }

    void process(float[] left, float[] right, Routing routing, in RotaryParameters parameters) {
        RotaryParameters switched = parameters;
        switched.fast = block >= 24 && block < 80;
        ++block;
        rotary.process(left, right, routing, switched);
    }
}

shared static this() {
    register("rotary-slow", 2e-5f, (expected) {
        Rotary rotary;
        return largestError(rotary, slow, expected);
    });
    register("rotary-slow-stereo", 2e-5f, (expected) {
        Rotary rotary;
        return largestError(rotary, slowStereo, expected, true);
    });
    register("rotary-fast", 2e-5f, (expected) {
        Rotary rotary;
        return largestError(rotary, fast, expected);
    });
    register("rotary-fast-stereo", 2e-5f, (expected) {
        Rotary rotary;
        return largestError(rotary, fastStereo, expected, true);
    });
    register("rotary-speed-change", 2e-5f, (expected) {
        SpeedChange rotary;
        return largestError(rotary, speedChange, expected, true);
    });
}
