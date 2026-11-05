module parity.gate_test;

import namx.dsp.gate;
import parity.harness;

shared static this() {
    register("gate-ns2", exact, (expected) {
        NoiseGate gate;
        GateParameters parameters = {enabled: true, thresholdDb: -40, releaseMs: 220};
        return largestError(gate, parameters, expected, false, true);
    });
    register("gate-ns2-fast", exact, (expected) {
        NoiseGate gate;
        GateParameters parameters = {enabled: true, thresholdDb: -70, releaseMs: 30};
        return largestError(gate, parameters, expected, false, true);
    });
}
