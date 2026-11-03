module parity.gate_test;

import namx.dsp.gate;
import parity.harness;

shared static this() {
    register("gate-ns2", 2e-5f, (expected) {
        NoiseGate gate;
        GateParameters parameters = {enabled: true, thresholdDb: -40, releaseMs: 220};
        return largestError(gate, parameters, expected, false, true);
    });
    register("gate-ns2-fast", 2e-5f, (expected) {
        NoiseGate gate;
        GateParameters parameters = {enabled: true, thresholdDb: -70, releaseMs: 30};
        return largestError(gate, parameters, expected, false, true);
    });
}
