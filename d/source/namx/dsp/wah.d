module namx.dsp.wah;

import ranges = namx.dsp.constants;
import std.math : abs, exp, pow, PI, isFinite;
import std.algorithm : clamp, min;

private enum envelopeAttackSeconds = 0.002;
private enum envelopeReleaseSeconds = 0.080;
private enum pedalGlideSeconds = 0.015f;
private enum minimumCutoffHz = 400.0f;
private enum maximumCutoffHz = 3000.0f;
private enum minimumResonanceQ = 0.5f;
private enum resonanceQSpan = 7.5f;
private enum maximumFilterStep = 0.5f; // Keep the state-variable filter stable.
struct WahParameters
{
    bool enabled = false;
    bool pedal = false;
    float sensitivityPercent = cast(float) ranges.wah_sens.initial;
    float resonancePercent = cast(float) ranges.wah_res.initial;
    float mixPercent = cast(float) ranges.wah_mix.initial;
    float positionPercent = cast(float) ranges.wah_position.initial;
}

struct Wah
{
    private struct Channel
    {
        float envelope = 0;
        float low = 0;
        float band = 0;
        float position = 0.5f;
    }

    private Channel[2] channels;
    private float rate = 0;
    private float attack = 0;
    private float release = 0;
    private bool rightFed = true;

    void prepare(double sampleRate) @safe nothrow @nogc {
        assert(isFinite(sampleRate) && sampleRate > 0);
        rate = cast(float) sampleRate;
        attack = cast(float) exp(-1.0 / (envelopeAttackSeconds * sampleRate));
        release = cast(float) exp(-1.0 / (envelopeReleaseSeconds * sampleRate));
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref channelIndex; channels) {
            channelIndex.envelope = channelIndex.low = channelIndex.band = 0;
        }
        rightFed = true;
    }

    void process(float[] left, float[] right, bool stereo, WahParameters parameters) @safe nothrow
        @nogc {
        assert(left.length == right.length && rate > 0);
        if (!parameters.enabled) {
            return;
        }
        if (stereo && !rightFed) {
            channels[1] = channels[0];
        }
        rightFed = stereo;
        channel(left, channels[0], parameters);
        if (stereo) {
            channel(right, channels[1], parameters);
        } else {
            right[] = left[];
        }
    }

    private void channel(float[] buffer, ref Channel state, WahParameters parameters)
        @safe nothrow @nogc {
        const sensitivity = parameters.sensitivityPercent / 100;
        const mix = parameters.mixPercent / 100;
        const inverseQ =
            1 / (minimumResonanceQ + parameters.resonancePercent / 100 * resonanceQSpan);
        const position = clamp(parameters.positionPercent, 0.0f, 100.0f) / 100;
        const pedalCoefficient = 1 - exp(-1.0f / (pedalGlideSeconds * rate));
        foreach (ref sample; buffer) {
            const dry = sample;
            const level = abs(dry);
            state.envelope +=
                (level - state.envelope) * (1 - (level > state.envelope ? attack : release));
            float cutoff = 0;
            if (parameters.pedal) {
                state.position += pedalCoefficient * (position - state.position);
                cutoff = minimumCutoffHz * pow(maximumCutoffHz / minimumCutoffHz, state.position);
            } else {
                cutoff = clamp(minimumCutoffHz + sensitivity * state.envelope *
                                                     (maximumCutoffHz - minimumCutoffHz),
                               minimumCutoffHz, maximumCutoffHz);
            }
            const filterStep = min(2.0f * cast(float) PI * cutoff / rate, maximumFilterStep);
            state.band += filterStep * (dry - inverseQ * state.band - state.low);
            state.low += filterStep * state.band;
            sample = state.band * mix + dry * (1 - mix);
        }
    }
}
