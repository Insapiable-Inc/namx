module parity.chorus_test;

import namx.dsp.chorus;
import parity.harness;

shared static this() {
    register("chorus-ce5", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {enabled: true, levelDb: 2.4f};
        return largestError(chorus, parameters, expected);
    });
    register("chorus-ce5-stereo-filters", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {
            enabled: true,
            levelDb: 2.4f,
            rateHz: 2,
            depthPercent: 80,
            lowCutHz: 300,
            highCutHz: 3000,
        };
        return largestError(chorus, parameters, expected, true);
    });
    register("chorus-ce5-slow-quiet", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {
            enabled: true,
            levelDb: -16,
            rateHz: 0.25f,
            depthPercent: 100,
            lowCutHz: 771,
            highCutHz: 12_000,
        };
        return largestError(chorus, parameters, expected, false, true);
    });
    register("chorus-ce5-fast-shallow", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {
            enabled: true,
            levelDb: -6,
            rateHz: 5.934f,
            depthPercent: 20,
            lowCutHz: 120,
            highCutHz: 640,
        };
        return largestError(chorus, parameters, expected, true);
    });
    register("chorus-ce5-still", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {enabled: true, depthPercent: 0};
        return largestError(chorus, parameters, expected);
    });
    register("chorus-ce5-off", exact, (expected) {
        Chorus chorus;
        ChorusParameters parameters = {enabled: true, levelDb: -24};
        return largestError(chorus, parameters, expected, true);
    });
}
