module namx.dsp.dynamics;

import ranges = namx.dsp.constants;
import std.algorithm : min, max;
import std.math : abs, exp, exp2, log2, log10, pow, isFinite;

private enum silenceDb = -120.0f;
private enum detectorAmplitudeFloor = 1e-9f;
private enum maximumGateReductionDb = 60.0f;
private enum gateMeterFloor = 1e-3f; // 60 dB attenuation.

struct GateParameters
{
    bool enabled = false;
    float thresholdDb = cast(float) ranges.gate_thresh.initial;
    float attackMs = cast(float) ranges.gate_attack.initial;
    float releaseMs = cast(float) ranges.gate_release.initial;
}

struct CompressorParameters
{
    bool enabled = false;
    float thresholdDb = cast(float) ranges.comp_thresh.initial;
    float ratio = cast(float) ranges.comp_ratio.initial;
    float attackMs = cast(float) ranges.comp_attack.initial;
    float releaseMs = cast(float) ranges.comp_release.initial;
    float makeupDb = cast(float) ranges.comp_makeup.initial;
}

private float follow(float previous, float target, float coefficient) @safe nothrow
    @nogc {
    return coefficient * previous + (1 - coefficient) * target;
}

// Compile-time choice shares routing and metering, without virtual dispatch.
alias NoiseGate = Dynamics!GateParameters;
alias Compressor = Dynamics!CompressorParameters;

struct Dynamics(Parameters)
{
    private enum compressor = is(Parameters == CompressorParameters);
    private struct Channel
    {
        float envelope = compressor ? silenceDb : 0;
        float gain = 0;
    }

    private Channel[2] channels;
    private float sampleRate = 0;
    private float reduction = 0;
    private bool rightFed = true;

    void prepare(double rate) @safe nothrow @nogc {
        assert(isFinite(rate) && rate > 0);
        sampleRate = cast(float) rate;
        reset();
    }

    void reset() @safe nothrow @nogc {
        channels[] = Channel.init;
        rightFed = true;
    }
    // Audio-thread meter snapshot; the host is responsible for publishing it.
    float takeReductionDb() @safe nothrow @nogc {
        const result = reduction;
        reduction = 0;
        return result;
    }

    void process(float[] left, float[] right, bool stereo, Parameters parameters) @safe nothrow
        @nogc {
        assert(left.length == right.length && sampleRate > 0);
        if (!parameters.enabled) {
            return;
        }
        assert(isFinite(parameters.thresholdDb) && isFinite(parameters.attackMs) &&
               parameters.attackMs > 0 && isFinite(parameters.releaseMs) &&
               parameters.releaseMs > 0);
        static if (compressor) {
            assert(isFinite(parameters.ratio) && parameters.ratio >= 1 &&
                   isFinite(parameters.makeupDb));
        }
        if (stereo && !rightFed) {
            channels[1] = channels[0];
        }
        rightFed = stereo;
        const attack = exp(-1.0f / (sampleRate * parameters.attackMs * 0.001f));
        const release = exp(-1.0f / (sampleRate * parameters.releaseMs * 0.001f));
        processChannel(left, channels[0], parameters, attack, release);
        if (stereo) {
            processChannel(right, channels[1], parameters, attack, release);
        } else {
            right[] = left[];
        }
    }

    private void processChannel(float[] buffer, ref Channel state,
        Parameters parameters, float attack, float release)
        @safe nothrow @nogc {
        enum dbPerOctave = 6.0205999f;
        static if (!compressor) {
            const threshold = pow(10.0f, parameters.thresholdDb / 20);
        }
        float minimum = compressor ? 0 : 1;
        foreach (ref sample; buffer) {
            float level = abs(sample);
            static if (compressor) {
                level = level > detectorAmplitudeFloor ? dbPerOctave * log2(level) : silenceDb;
            }
            state.envelope =
                follow(state.envelope, level, level > state.envelope ? attack : release);
            static if (compressor) {
                const target =
                    state.envelope > parameters.thresholdDb
                        ? (parameters.thresholdDb - state.envelope) * (1 - 1 / parameters.ratio)
                        : 0;
                state.gain = follow(state.gain, target, target < state.gain ? attack : release);
                sample *= exp2((state.gain + parameters.makeupDb) * (1.0f / dbPerOctave));
            }
            else {
                const target = state.envelope >= threshold ? 1.0f : 0.0f;
                state.gain = follow(state.gain, target, target > state.gain ? attack : release);
                sample *= state.gain;
            }
            minimum = min(minimum, state.gain);
        }
        static if (compressor) {
            reduction = max(reduction, -minimum);
        }
        else {
            reduction = max(reduction, minimum > gateMeterFloor
                                           ? min(-20 * log10(minimum), maximumGateReductionDb)
                                           : maximumGateReductionDb);
        }
    }
}
