module namx.dsp.phaser;

import ranges = namx.dsp.constants;
import namx.dsp.core : Routing;
import std.math : PI, floor, isFinite;
import std.algorithm : min;

// Phase 90 component values (SI units), matching the reference circuit.
private enum stageCount = 4;
private enum inputResistanceOhms = 480e3;
private enum inputCapacitanceFarads = 0.01e-6;
private enum stageCapacitanceFarads = 47e-9;
private enum feedbackHighPassHz = 20.0;
private enum outputHighPassHz = 17.4;
private enum inputDividerGain = 470.0 / 480.0;
private enum jfetSaturationCurrentAmps = 5.367e-3f;
private enum jfetPinchOffVolts = -2.021f;
private enum jfetChannelModulation = 4e-3f;
private enum parallelResistanceOhms = 24e3f;
private enum oscillatorRiseFraction = 0.65f;
private enum gateBottomVolts = 3.1f - 5.1f;
private enum gateSwingVolts = 0.3f;
private enum maximumFeedbackPercent = 90.0f; // Higher feedback can self-oscillate.

// Closed-form Phase 90 circuit, after Giampiccolo et al. (MIT, 2024).
// Retains the original circuit equations and voltage-domain state.
struct Phase90
{
    private float inputConductance = 0;
    private float stageConductanceScale = 0;
    private float feedbackConductance = 0;
    private float outputConductance = 0;
    private float inputState = 0;
    private float feedbackState = 0;
    private float outputState = 0;
    private float[stageCount] capacitor = 0;
    private float[stageCount] vds = 0;

    void prepare(double rate) @safe nothrow @nogc {
        assert(isFinite(rate) && rate > 0);
        inputConductance =
            cast(float)(1 / rate / (2 * inputResistanceOhms * inputCapacitanceFarads));
        stageConductanceScale = cast(float)(1 / rate / (2 * stageCapacitanceFarads));
        feedbackConductance = cast(float)(PI * feedbackHighPassHz / rate);
        outputConductance = cast(float)(PI * outputHighPassHz / rate);
        reset();
    }

    void reset() @safe nothrow @nogc {
        capacitor[] = 0;
        vds[] = 0;
        inputState = feedbackState = outputState = 0;
    }

    private static float conductance(float overdrive, float saturation, float voltage)
        @safe nothrow @nogc {
        if (overdrive < 0) {
            return 0;
        }
        if (voltage <= overdrive) {
            return (2.0f * jfetSaturationCurrentAmps / (jfetPinchOffVolts * jfetPinchOffVolts)) *
                   (overdrive - 0.5f * voltage);
        }
        return saturation * (1 + jfetChannelModulation * voltage) / voltage;
    }

    float process(float input, float gate, float feedback, float mix) @safe nothrow @nogc {
        const inputVoltage = (inputState + inputConductance * input) / (1 + inputConductance);
        inputState = 2 * inputVoltage - inputState;
        const dry = (input - inputVoltage) * cast(float)(inputDividerGain);
        const overdrive = gate - jfetPinchOffVolts;
        const pinch = 1 - gate / jfetPinchOffVolts;
        const saturation = jfetSaturationCurrentAmps * pinch * pinch;
        float[stageCount] g = 0;
        float[stageCount] inverse = 0;
        float totalA = 1;
        float totalB = 0;
        foreach (k; 0 .. stageCount) {
            g[k] = stageConductanceScale *
                   (1.0f / parallelResistanceOhms + conductance(overdrive, saturation, vds[k]));
            inverse[k] = 1 / (1 + g[k]);
            const a = (1 - g[k]) * inverse[k];
            const b = -2 * capacitor[k] * inverse[k];
            totalA *= a;
            totalB = a * totalB + b;
        }
        const feedbackInverse = 1 / (1 + feedbackConductance);
        const offset = -feedbackState * feedbackInverse;
        const wet = (totalA * (dry + feedback * offset) + totalB) /
                    (1 - feedback * feedbackInverse * totalA);
        const voltage = (feedbackState + feedbackConductance * wet) * feedbackInverse;
        feedbackState = 2 * voltage - feedbackState;
        float x = dry + feedback * (wet - voltage);
        foreach (k; 0 .. stageCount) {
            const vc = (capacitor[k] + g[k] * x) * inverse[k];
            capacitor[k] = 2 * vc - capacitor[k];
            vds[k] = x - vc;
            x = 2 * vds[k] - x;
        }
        const mixed = dry * (1 - mix) + x * mix;
        const outputVoltage = (outputState + outputConductance * mixed) / (1 + outputConductance);
        outputState = 2 * outputVoltage - outputState;
        return mixed - outputVoltage;
    }
}

struct PhaserParameters
{
    bool enabled = false;
    float rateHz = cast(float) ranges.phaser_rate.initial;
    float depthPercent = cast(float) ranges.phaser_depth.initial;
    float feedbackPercent = cast(float) ranges.phaser_feedback.initial;
    float mixPercent = cast(float) ranges.phaser_mix.initial;
}

struct Phaser
{
    private Phase90[2] circuits;
    private float phase = 0;
    private float rate = 0;
    private bool rightFed = true;

    void prepare(double sampleRate) @safe nothrow @nogc {
        foreach (ref c; circuits) {
            c.prepare(sampleRate);
        }
        rate = cast(float) sampleRate;
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref c; circuits) {
            c.reset();
        }
        phase = 0;
        rightFed = true;
    }

    private static float gate(float phase, float depth) @safe nothrow @nogc {
        const parameters = phase - floor(phase);
        const triangle =
            parameters < oscillatorRiseFraction
                ? parameters / oscillatorRiseFraction
                : 1 - (parameters - oscillatorRiseFraction) / (1 - oscillatorRiseFraction);
        return gateBottomVolts + 2 * depth * gateSwingVolts * triangle;
    }

    void process(float[] left, float[] right, Routing routing, PhaserParameters parameters)
        @safe nothrow @nogc {
        assert(left.length == right.length && rate > 0);
        if (!parameters.enabled) {
            return;
        }
        if (routing == Routing.stereo && !rightFed) {
            circuits[1] = circuits[0];
        }
        rightFed = routing != Routing.mono;
        foreach (i, ref sample; left) {
            const dry = sample;
            sample =
                circuits[0].process(dry, gate(phase, parameters.depthPercent / 100),
                                    min(parameters.feedbackPercent, maximumFeedbackPercent) / 100,
                                    parameters.mixPercent / 100);
            if (routing == Routing.mono) {
                right[i] = sample;
            } else {
                right[i] = circuits[1].process(
                    routing == Routing.autoPan ? dry : right[i],
                    gate(phase + (routing == Routing.autoPan ? 0.5f : 0),
                         parameters.depthPercent / 100),
                    min(parameters.feedbackPercent, maximumFeedbackPercent) / 100,
                    parameters.mixPercent / 100);
            }
            phase += parameters.rateHz / rate;
            if (phase >= 1) {
                phase -= 1;
            }
        }
    }
}
