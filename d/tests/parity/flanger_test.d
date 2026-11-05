module parity.flanger_test;

import namx.dsp.flanger;
import parity.harness;

private FlangerParameters configured(FlangerMode mode, bool fast) {
    FlangerParameters parameters = {enabled: true, mode: mode, resPercent: 80};
    if (fast) {
        parameters.rateHz = 2;
        parameters.depthPercent = 90;
        parameters.manualPercent = 80;
        parameters.resPercent = 95;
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
    register("flanger-bf3-top-rate", exact, (expected) {
        Flanger flanger;
        auto parameters = configured(FlangerMode.standard, true);
        parameters.rateHz = 10;
        parameters.manualPercent = 0;
        return largestError(flanger, parameters, expected, true);
    });
}
