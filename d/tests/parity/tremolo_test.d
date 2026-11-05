module parity.tremolo_test;

import namx.dsp.tremolo;
import parity.harness;

private enum TremoloParameters tr2 = {enabled: true, rateHz: 7, depthPercent: 85, wavePercent: 70};

shared static this() {
    register("tremolo-tr2", rounding, (expected) {
        Tremolo tremolo;
        return largestError(tremolo, tr2, expected);
    });
    register("tremolo-tr2-stereo", rounding, (expected) {
        Tremolo tremolo;
        return largestError(tremolo, tr2, expected, true);
    });
}
