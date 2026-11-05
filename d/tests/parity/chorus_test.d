module parity.chorus_test;

import namx.dsp.chorus;
import parity.harness;

shared static this() {
    register("chorus-ce5", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {enabled: true, levelPercent: 100};
        return largestError(chorus, parameters, expected);
    });
    register("chorus-ce5-stereo-filters", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {
            enabled: true,
            levelPercent: 100,
            rateHz: 2,
            depthPercent: 80,
            lowPercent: 50,
            highPercent: 40,
        };
        return largestError(chorus, parameters, expected, true);
    });
    register("chorus-ce5-slow-quiet", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {
            enabled: true,
            levelPercent: 30,
            rateHz: 0.25f,
            depthPercent: 100,
            lowPercent: 0,
            highPercent: 90,
        };
        return largestError(chorus, parameters, expected, false, true);
    });
}
