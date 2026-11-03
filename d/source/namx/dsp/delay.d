module namx.dsp.delay;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import ranges = namx.dsp.constants;
import namx.dsp.core : DelayLine, Routing;
import namx.interop.effects : StretchShifter;
import std.math : exp, sin, PI, isFinite;
import std.algorithm : clamp, min;

private enum maximumDelayMs = 3100.0; // 3 s control range plus modulation headroom.
private enum timeGlideSeconds = 0.08f;
private enum modulationDepthSeconds = 0.003f;
private enum modulationRateHz = 0.55f;
private enum maximumFeedback = 0.99f;
// Pade approximation to tanh, bounded where its slope reaches zero.
private enum saturationLimit = 3.0f;
private enum saturationNumerator = 27.0f;
private enum saturationDenominator = 9.0f;
struct DelayParameters
{
    bool enabled = false;
    bool stereoMode = false;
    float timeMs = cast(float) ranges.delay_time.initial;
    float rightMs = cast(float) ranges.delay_right_time_default;
    float feedbackPercent = cast(float) ranges.delay_feedback.initial;
    float mixPercent = cast(float) ranges.delay_mix.initial;
    float crossPercent = cast(float) ranges.delay_cross.initial;
    float lowCutHz = cast(float) ranges.low_cut.initial;
    float highCutHz = cast(float) ranges.high_cut.initial;
    float saturationPercent = cast(float) ranges.delay_sat.initial;
    float modulationPercent = cast(float) ranges.delay_mod.initial;
    float shimmerPercent = 0;
}

struct Delay
{
    @disable this(this);
    private DelayLine[2] lines;
    private StretchShifter[2] shifters;
    private float[2] highPassInput = 0;
    private float[2] highPassOutput = 0;
    private float[2] lowPassState = 0;
    private float[2] delayNow = -1;
    private float rate = 0;
    private float phase = 0;
    private float glideCoefficient = 1;
    private bool rightFed = true;
    private bool shimmerOn = false;

    void prepare(double sampleRate) {
        assert(isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
               sampleRate <= maximumSampleRateHz);
        rate = cast(float) sampleRate;
        foreach (ref line; lines) {
            line = DelayLine(new float[cast(size_t)(maximumDelayMs * sampleRate / 1000) + 4]);
        }
        foreach (ref shift; shifters) {
            shift.prepare(sampleRate);
        }
        glideCoefficient = 1 - exp(-1.0f / (timeGlideSeconds * rate));
        reset();
    }

    void dispose() nothrow @nogc {
        foreach (ref shift; shifters) {
            shift.dispose();
        }
    }

    void reset() nothrow @nogc {
        foreach (ref line; lines) {
            line.clear();
        }
        foreach (ref shift; shifters) {
            shift.reset();
        }
        highPassInput[] = 0;
        highPassOutput[] = 0;
        lowPassState[] = 0;
        delayNow[] = -1;
        phase = 0;
        rightFed = true;
    }

    private float filtered(size_t channel, float x, float highPassCoefficient,
        float lowPassCoefficient) nothrow @nogc {
        const high = highPassCoefficient * (highPassOutput[channel] + x - highPassInput[channel]);
        highPassInput[channel] = x;
        highPassOutput[channel] = high;
        lowPassState[channel] += lowPassCoefficient * (high - lowPassState[channel]);
        return lowPassState[channel];
    }

    private float feedback(size_t channel, float x, float delay, float shimmer) nothrow
        @nogc {
        if (shimmer <= 0) {
            return x;
        }
        const early = delay - cast(float) shifters[channel].latencySamples();
        return x + shimmer * (shifters[channel].process(
                                  early >= 1 ? lines[channel].interpolate(early - 1) : x) -
                              x);
    }

    private static float saturate(float x, float amount) nothrow @nogc {
        if (amount <= 0) {
            return x;
        }
        const v = clamp(x, -saturationLimit, saturationLimit);
        return x + amount * (v * (saturationNumerator + v * v) /
                                 (saturationNumerator + saturationDenominator * v * v) -
                             x);
    }

    void process(float[] left, float[] right, Routing routing, DelayParameters parameters) nothrow
        @nogc {
        assert(left.length == right.length && rate > 0);
        if (!parameters.enabled) {
            return;
        }
        if (routing == Routing.stereo && !rightFed) {
            lines[1].copyFrom(lines[0]);
            highPassInput[1] = highPassInput[0];
            highPassOutput[1] = highPassOutput[0];
            lowPassState[1] = lowPassState[0];
            delayNow[1] = delayNow[0];
            shifters[1].reset();
        }
        rightFed = routing != Routing.mono;
        const feedbackAmount = min(parameters.feedbackPercent / 100, maximumFeedback);
        const mix = parameters.mixPercent / 100;
        const cross = clamp(parameters.crossPercent, 0.0f, 100.0f) / 100;
        const highPassCoefficient =
            exp(-2.0f * cast(float) PI * clamp(parameters.lowCutHz, 20.0f, 2000.0f) / rate);
        const lowPassCoefficient =
            1 -
            exp(-2.0f * cast(float) PI * clamp(parameters.highCutHz, 500.0f, 0.45f * rate) / rate);
        const saturation = clamp(parameters.saturationPercent, 0.0f, 100.0f) / 100;
        const depth =
            modulationDepthSeconds * rate * clamp(parameters.modulationPercent, 0.0f, 100.0f) / 100;
        const shimmer = clamp(parameters.shimmerPercent, 0.0f, 100.0f) / 100;
        if (shimmer > 0 && !shimmerOn) {
            foreach (ref shift; shifters) {
                shift.reset();
            }
        }
        shimmerOn = shimmer > 0;
        const maximum = cast(float) lines[0].length - 2 - depth;
        float[2] target;
        target[0] = clamp(parameters.timeMs * rate / 1000, 1 + depth, maximum);
        target[1] = parameters.stereoMode
                        ? clamp(parameters.rightMs * rate / 1000, 1 + depth, maximum)
                        : target[0];
        foreach (i; 0 .. left.length) {
            const modulation = depth * sin(2.0f * cast(float) PI * phase);
            phase += modulationRateHz / rate;
            if (phase >= 1) {
                phase -= 1;
            }
            float[2] dry = [ left[i], routing == Routing.autoPan ? left[i] : right[i] ];
            float[2] wet = 0;
            float[2] feedbackSamples = 0;
            foreach (channel; 0 .. (routing == Routing.mono ? 1 : 2)) {
                delayNow[channel] =
                    delayNow[channel] < 0
                        ? target[channel]
                        : delayNow[channel] +
                              (target[channel] - delayNow[channel]) * glideCoefficient;
                const readDelay = delayNow[channel] + (channel == 0 ? modulation : -modulation);
                wet[channel] = filtered(channel, lines[channel].interpolate(readDelay - 1),
                                        highPassCoefficient, lowPassCoefficient);
                feedbackSamples[channel] = feedback(channel, wet[channel], readDelay, shimmer);
            }
            if (routing == Routing.autoPan) {
                lines[0].push(saturate(dry[0] + feedbackAmount * ((1 - cross) * feedbackSamples[0] +
                                                                  cross * feedbackSamples[1]),
                                       saturation));
                lines[1].push(saturate((1 - cross) * dry[0] +
                                           feedbackAmount * ((1 - cross) * feedbackSamples[1] +
                                                             cross * feedbackSamples[0]),
                                       saturation));
            } else {
                lines[0].push(saturate(dry[0] + feedbackAmount * feedbackSamples[0], saturation));
                if (routing == Routing.stereo) {
                    lines[1].push(
                        saturate(dry[1] + feedbackAmount * feedbackSamples[1], saturation));
                }
            }
            left[i] = dry[0] * (1 - mix) + wet[0] * mix;
            right[i] = routing == Routing.mono ? left[i] : dry[1] * (1 - mix) + wet[1] * mix;
        }
    }
}
