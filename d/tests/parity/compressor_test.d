module parity.compressor_test;

import namx.dsp.compressor;
import parity.harness;

private CompressorParameters configured(CompressorMode mode, float releaseMs) {
    CompressorParameters parameters = {
        enabled: true,
        mode: mode,
        thresholdDb: -38,
        releaseMs: releaseMs,
        makeupDb: 10,
        tonePercent: 70,
    };
    return parameters;
}

// The CS-3 lifts the quiet stimulus by up to +30 dB (Sustain plus Level; outputs reach ±22),
// and its Tone's 38 Hz low cut has a slow pole: last-bit differences between Phobos' and
// glibc's exp2/log2 grow to ~2.4e-4 there. With glibc's functions the port is bit-exact.
private enum tolerance = 5e-4f;

shared static this() {
    register("compressor-cs3", tolerance, (expected) {
        Compressor compressor;
        return largestError(compressor, configured(CompressorMode.cs3, 62), expected, false, true);
    });
    register("compressor-cs3-refit", tolerance, (expected) {
        Compressor compressor;
        return largestError(compressor, configured(CompressorMode.cs3Refit, 62), expected, false,
                            true);
    });
    register("compressor-cs3-refit-slow", tolerance, (expected) {
        Compressor compressor;
        auto parameters = configured(CompressorMode.cs3Refit, 400);
        parameters.tonePercent = 20;
        return largestError(compressor, parameters, expected, false, true);
    });
}
