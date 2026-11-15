module parity.flanger_test;

import namx.dsp.flanger;
import parity.harness;

private FlangerParameters configured(FlangerMode mode, bool fast) {
    FlangerParameters parameters = {enabled: true, mode: mode, feedbackPercent: 60};
    if (fast) {
        parameters.rateHz = 2;
        parameters.depthPercent = 90;
        parameters.manualMs = 6;
        parameters.feedbackPercent = 85;
    }
    return parameters;
}

shared static this() {
    register("flanger-bf3-standard", exact, (expected) {
        Flanger flanger;
        return largestError(flanger, configured(FlangerMode.standard, false), expected);
    });
    register("flanger-bf3-ultra-fast", exact, (expected) {
        Flanger flanger;
        return largestError(flanger, configured(FlangerMode.ultra, true), expected);
    });
    register("flanger-bf3-standard-dynamic", exact, (expected) {
        Flanger flanger;
        return largestError(flanger, configured(FlangerMode.standard, false), expected, false,
                            true);
    });
    register("flanger-bf3-stereo-top-rate", exact, (expected) {
        Flanger flanger;
        auto parameters = configured(FlangerMode.standard, true);
        parameters.rateHz = 10;
        parameters.manualMs = 0.447f;
        parameters.feedbackPercent = 89;
        return largestError(flanger, parameters, expected, true);
    });
    register("flanger-bf3-ultra-stereo", exact, (expected) {
        Flanger flanger;
        FlangerParameters parameters = {
            enabled: true,
            mode: FlangerMode.ultra,
            rateHz: 0.0553f,
            depthPercent: 15,
            manualMs: 2,
            feedbackPercent: 30,
        };
        return largestError(flanger, parameters, expected, true, true);
    });
}
