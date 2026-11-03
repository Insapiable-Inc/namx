module namx.dsp.modulation;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import ranges = namx.dsp.constants;
import namx.dsp.core : DelayLine, Routing;
import std.math : sin, exp, floor, abs, PI, isFinite;
import std.algorithm : clamp, max;

private enum chorusBaseDelayMs = 20.0f;
private enum chorusDepthMs = 5.0f;
private enum chorusStorageMs = 30.0;
private enum flangerStorageMs = 19.0;
private enum flangerMinimumSweepMs = 1.5f;
private enum flangerSweepSpanMs = 5.5f;
private enum vintageLowPassHz = 3200.0f;

enum ChorusMode
{
    normal,
    tri,
    vintage,
    spatial
}

struct ChorusParameters
{
    bool enabled = false;
    float rateHz = cast(float) ranges.chorus_rate.initial;
    float depthPercent = cast(float) ranges.chorus_depth.initial;
    float mixPercent = cast(float) ranges.chorus_mix.initial;
    ChorusMode mode = ChorusMode.normal;
}

struct FlangerParameters
{
    bool enabled = false;
    float rateHz = cast(float) ranges.flanger_rate.initial;
    float depthPercent = cast(float) ranges.flanger_depth.initial;
    float mixPercent = cast(float) ranges.flanger_mix.initial;
    float feedbackPercent = cast(float) ranges.flanger_feedback.initial;
    float rangePercent = cast(float) ranges.flanger_range.initial;
}
alias Chorus = ModulatedDelay!ChorusParameters;
alias Flanger = ModulatedDelay!FlangerParameters;

// Owned delay storage is allocated only during prepare; instances cannot be copied.
struct ModulatedDelay(P)
{
    @disable this(this);
    private enum chorus = is(P == ChorusParameters);
    private DelayLine[2] lines;
    private float[2] toneState = 0;
    private float[2] feedback = 0;
    private float phase = 0;
    private float sampleRate = 0;
    private bool rightFed = true;

    void prepare(double rate) {
        assert(isFinite(rate) && rate >= minimumSampleRateHz && rate <= maximumSampleRateHz);
        sampleRate = cast(float) rate;
        const length =
            cast(size_t)((chorus ? chorusStorageMs : flangerStorageMs) * rate / 1000) + 4;
        foreach (ref line; lines) {
            line = DelayLine(new float[length]);
        }
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref line; lines) {
            line.clear();
        }
        toneState[] = 0;
        feedback[] = 0;
        phase = 0;
        rightFed = true;
    }

    private float tap(ref const DelayLine line, float oscillatorPhase, float depth,
        ChorusMode mode) const @safe nothrow @nogc {
        const lfo = mode == ChorusMode.vintage
                        ? 4 * abs(oscillatorPhase - floor(oscillatorPhase) - 0.5f) - 1
                        : sin(2.0f * cast(float) PI * oscillatorPhase);
        return line.interpolate(
            max(1.0f, (chorusBaseDelayMs + depth * chorusDepthMs * lfo) * sampleRate / 1000));
    }

    private float sample(float input, size_t channel, float oscillatorPhase,
        P parameters, float toneCoefficient) @safe nothrow @nogc {
        const depth = parameters.depthPercent / 100;
        const mix = parameters.mixPercent / 100;
        float wet = 0;
        static if (chorus) {
            lines[channel].push(input);
            wet = tap(lines[channel], oscillatorPhase, depth, parameters.mode);
            if (parameters.mode == ChorusMode.tri) {
                wet =
                    (wet + tap(lines[channel], oscillatorPhase + 1.0f / 3, depth, parameters.mode) +
                     tap(lines[channel], oscillatorPhase + 2.0f / 3, depth, parameters.mode)) *
                    (1.0f / 3);
            }
            if (parameters.mode == ChorusMode.vintage) {
                toneState[channel] += toneCoefficient * (wet - toneState[channel]);
                wet = toneState[channel];
            }
            if (channel == 1 && parameters.mode == ChorusMode.spatial && spatial) {
                wet = -wet;
            }
        }
        else {
            const range = clamp(parameters.rangePercent, 0.0f, 100.0f) / 100;
            const base = flangerMinimumSweepMs + flangerSweepSpanMs * range;
            const lfo = sin(2.0f * cast(float) PI * oscillatorPhase);
            lines[channel].push(input + (parameters.feedbackPercent / 100) * feedback[channel]);
            wet = lines[channel].interpolate(
                max(1.0f, (base + depth * base * lfo) * sampleRate / 1000));
            feedback[channel] = wet;
        }
        return input * (1 - mix) + wet * mix;
    }

    private bool spatial = false;

    void process(float[] left, float[] right, Routing routing, P parameters) @safe nothrow @nogc {
        assert(left.length == right.length && sampleRate > 0);
        if (!parameters.enabled) {
            return;
        }
        assert(isFinite(parameters.rateHz) && parameters.rateHz >= 0 &&
               parameters.rateHz < sampleRate);
        assert(isFinite(parameters.depthPercent) && parameters.depthPercent >= 0 &&
               parameters.depthPercent <= 100);
        assert(isFinite(parameters.mixPercent) && parameters.mixPercent >= 0 &&
               parameters.mixPercent <= 100);
        static if (!chorus) {
            assert(isFinite(parameters.feedbackPercent) && abs(parameters.feedbackPercent) < 100);
        }
        if (routing == Routing.stereo && !rightFed) {
            lines[1].copyFrom(lines[0]);
            toneState[1] = toneState[0];
            feedback[1] = feedback[0];
        }
        rightFed = routing != Routing.mono;
        spatial = routing == Routing.autoPan;
        float offset = 0.5f;
        static if (chorus) {
            if (parameters.mode == ChorusMode.spatial) {
                offset = 0.25f;
            }
        }
        const toneCoefficient = 1 - exp(-2.0f * cast(float) PI * vintageLowPassHz / sampleRate);
        foreach (i, ref value; left) {
            const dry = value;
            value = sample(dry, 0, phase, parameters, toneCoefficient);
            if (routing == Routing.mono) {
                right[i] = value;
            } else {
                right[i] = sample(routing == Routing.autoPan ? dry : right[i], 1,
                                  phase + (spatial ? offset : 0), parameters, toneCoefficient);
            }
            phase += parameters.rateHz / sampleRate;
            if (phase >= 1) {
                phase -= 1;
            }
        }
    }
}
