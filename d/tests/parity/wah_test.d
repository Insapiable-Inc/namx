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

shared static this() {
    register("wah-aw3-up", exact, &error!up);
    register("wah-aw3-down", exact, &error!down);
    register("wah-aw3-sharp", exact, &error!sharp);
    register("wah-aw3-up-stereo", exact, &error!(upStopsPartway, true));
}
