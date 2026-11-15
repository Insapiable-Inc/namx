module parity.tremolo_test;

import namx.dsp.tremolo;
import parity.harness;

private enum TremoloParameters tr2 = {enabled: true, rateHz: 7, depthPercent: 85, wavePercent: 70};
private enum TremoloParameters rail = {enabled: true, rateHz: 2, depthPercent: 30, wavePercent: 100};

shared static this() {
    register("tremolo-tr2", exact, (expected) {
        Tremolo tremolo;
        return largestError(tremolo, tr2, expected);
    });
    register("tremolo-tr2-stereo", exact, (expected) {
        Tremolo tremolo;
        return largestError(tremolo, tr2, expected, true);
    });
    register("tremolo-tr2-rail", exact, (expected) {
        Tremolo tremolo;
        return largestError(tremolo, rail, expected);
    });
}
