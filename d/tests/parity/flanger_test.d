module parity.flanger_test;

import namx.dsp.flanger;
import parity.harness;

// The wet is read from the delay line at a modulated fractional position, round a feedback
// loop: the sweep's pow() rounds differently in Phobos and glibc, and with Res at 95 % on a
// fast sweep that grows to ~6e-4. With glibc's functions every case is bit-exact; at the
// default Rate the Standard already is.
private enum fastSweepTolerance = 1e-3f;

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
    register("flanger-bf3-ultra-fast", fastSweepTolerance, (expected) {
        Flanger flanger;
        return largestError(flanger, configured(FlangerMode.ultra, true), expected);
    });
    register("flanger-bf3-standard-dynamic", exact, (expected) {
        Flanger flanger;
        return largestError(flanger, configured(FlangerMode.standard, false), expected, false,
                            true);
    });
    register("flanger-bf3-top-rate", fastSweepTolerance, (expected) {
        Flanger flanger;
        auto parameters = configured(FlangerMode.standard, true);
        parameters.rateHz = 10;
        parameters.manualPercent = 0;
        return largestError(flanger, parameters, expected, true);
    });
}
