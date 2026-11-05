module parity.compressor_test;

import namx.dsp.compressor;
import parity.harness;

private CompressorParameters configured(float releaseMs) {
    CompressorParameters parameters = {
        enabled: true,
        thresholdDb: -38,
        releaseMs: releaseMs,
        makeupDb: 10,
        tonePercent: 70,
    };
    return parameters;
}

shared static this() {
    register("compressor-cs3", exact, (expected) {
        Compressor compressor;
        return largestError(compressor, configured(62), expected, false, true);
    });
    register("compressor-cs3-slow", exact, (expected) {
        Compressor compressor;
        auto parameters = configured(400);
        parameters.tonePercent = 20;
        return largestError(compressor, parameters, expected, false, true);
    });
}
