module parity.wah_test;

import namx.dsp.wah;
import parity.harness;

// wah.cpp's settings: each mode with Sens, Manual and Decay off noon, Mix below 100 in two.
private enum WahParameters up = {
    enabled: true, mode: WahMode.up, sensitivityPercent: 80, manualPercent: 30,
    decayPercent: 85, mixPercent: 100
};
private enum WahParameters down = {
    enabled: true, mode: WahMode.down, sensitivityPercent: 35, manualPercent: 70,
    decayPercent: 15, mixPercent: 75
};
private enum WahParameters sharp = {
    enabled: true, mode: WahMode.sharp, sensitivityPercent: 65, manualPercent: 15,
    decayPercent: 40, mixPercent: 60
};
private enum WahParameters upStopsPartway = {
    enabled: true, mode: WahMode.up, sensitivityPercent: 20, manualPercent: 90,
    decayPercent: 60, mixPercent: 100
};

/// Over the dynamic stimulus, so the detector and Decay are exercised.
private float error(WahParameters parameters, bool expand = false)(const(float)[] expected) {
    Wah wah;
    return largestError(wah, parameters, expected, expand, true);
}

// Phobos' float tan rounds differently from glibc's tanf in the last bit (with glibc's swapped
// in, every case here is bit-exact in both builds), and the resonator, Q 14 at the bottom,
// carries that to 1.75e-5: 5e-5 leaves room.
private enum float tolerance = 5e-5f;

shared static this() {
    register("wah-aw3-up", tolerance, &error!up);
    register("wah-aw3-down", tolerance, &error!down);
    register("wah-aw3-sharp", tolerance, &error!sharp);
    register("wah-aw3-up-stereo", tolerance, &error!(upStopsPartway, true));
}
