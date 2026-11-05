module namx.dsp.chorus;

import namx.dsp.core : DelayLine, Routing, dbToGain, referenceDbfs, stepForCorner;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog;
import std.algorithm : clamp, max, min;
import std.math : exp, log, pow, PI, isFinite;

/// The Chorus: a model of a Boss CE-5 Chorus Ensemble, fitted to captures of a real one
/// (2026-10-27; captures/boss/ce-5/README.md, Ce5Chorus.h). A digital chorus:
///
///     x'   = clip(x)                                 the input converter, dry and wet
///     dry  = dryGain · x'
///     wet  = High · Low · Tone( clipWet( E(E.Level) · x'(t − d(t)) ) )
///     d(t) = centre − swing/2 + swing · u^bend       u: a 0–1 triangle, 1 at the top
///     mono out = dry + wet;  stereo out = wet | dry  (the pedal's Output A | Output B)
///
/// Depth sets the delay's centre, swing and bend (measured at Rate 12:00); the swing shrinks
/// as Rate goes up. The pedal delays its dry by 0.98 ms (converter latency); here the dry is
/// undelayed and the wet's delays are taken relative to it. Low (outer knob) is a resonant
/// low shelf, High (inner) a first-order low-pass, both on the chorus sound only.
struct ChorusParameters
{
    bool enabled = false;
    /// The Stereo switch: the pedal's two outputs, chorus left and dry right.
    bool stereo = false;
    /// The pedal's Rate at 7:00 and 5:00.
    @Knob("Rate", 0.25, 5.934, "Hz", Taper.logarithmic) float rateHz = 1;
    @Knob("Depth", 0, 100, "%") float depthPercent = 50;
    /// E.Level, the wet's level (the card's Mix knob): 0 % still leaves the wet in.
    @Knob("Level", 0, 100, "%") float levelPercent = 50;
    /// The filter knobs on the chorus sound: 100 % = fully clockwise, open.
    @Knob("Low", 0, 100, "%") float lowPercent = 100;
    @Knob("High", 0, 100, "%") float highPercent = 100; /// ditto
}


private enum dryGainDb = 0.35f;
private enum dryLatencyMs = 0.98f;
/// The tone chain's own group delay at 1–5 kHz (the pedal's wall is linear-phase, its delay
/// part of the measured ones): taken off the wet's delays so the spacing stays the pedal's.
private enum toneDelayMs = 0.07f;
private enum inputCeilingDb = 1.18f; // re referenceDbfs
/// After E.Level: 1.02 dB under the wet's level at E.Level 5:00 with the reference in.
private enum wetCeilingDb = 2.70f - 1.02f;

/// E.Level: the wet at 1 kHz re the input (mono output); 7:00 doesn't mute it.
private static immutable float[5] eLevelDb = [-20.85f, -16.80f, -10.47f, -2.67f, 2.70f];

/// Depth, at Rate 12:00 (0.86 Hz): the delay's minimum and swing (ms, re the input) and the
/// triangle's bend.
private static immutable float[5] delayMinimumMs = [6.368f, 6.078f, 5.835f, 5.737f, 5.713f];
private static immutable float[5] swingMs = [0.033f, 0.621f, 1.44f, 2.133f, 2.422f];
private static immutable float[5] bend = [1.0f, 1.07f, 1.17f, 1.25f, 1.27f];

/// The swing against the LFO rate, re 0.86 Hz (log-Hz interpolation, flat outside).
private static immutable float[5] swingRateHz = [0.25f, 0.375f, 0.86f, 2.515f, 5.93f];
private static immutable float[5] swingScale = [1.135f, 1.09f, 1.0f, 0.915f, 0.867f];

/// The wet's tone, re 1 kHz: a ~60 Hz low cut with a small bump above it, flat, and a steep
/// wall above 10 kHz (−2.7 dB at 8 kHz, −11 at 12, −25 at 14, −40 at 16; within 0.7 dB).
private static immutable FilterSection[7] wetTone = [
    FilterSection(FilterKind.highPass, 133.2f, 0.714f),
    FilterSection(FilterKind.peak, 75.7f, 0.879f, 8.0f),
    FilterSection(FilterKind.peak, 12_000.0f, 0.812f, -8.0f),
    FilterSection(FilterKind.lowPass, 16_000.0f, 0.4f),
    FilterSection(FilterKind.lowPass, 16_000.0f, 0.4f),
    FilterSection(FilterKind.lowPass, 9642.9f, 1.12f),
    FilterSection(FilterKind.lowPass, 12_021.1f, 2.563f),
];

/// Low: a low shelf, Q 1.12 at every position (the floor deepens and the corner rises as the
/// knob turns down). Fully clockwise it's flat; the last quarter barely changes it.
private enum lowQ = 1.12f;
private static immutable float[5] lowHz = [314.5f, 298.0f, 188.7f, 102.9f, 102.9f];
private static immutable float[5] lowGainDb = [-40.9f, -40.7f, -26.6f, -6.0f, 0.0f];

/// High: a first-order low-pass and a small broadband drop. Fully clockwise it's flat;
/// between 3:00 and 5:00 the corner rises to 24 kHz.
private static immutable float[5] highHz = [639.2f, 1241.1f, 3418.8f, 9463.4f, 24_000.0f];
private static immutable float[5] highGainDb = [-1.78f, -0.90f, -0.17f, 0.01f, 0.0f];

/// The longest delay the sweep reads, with room: the deepest swing's top is ~8.1 ms.
private enum maximumDelayMs = 30.0f;

private float swingAtRate(float rateHz) @safe pure nothrow @nogc {
    const x = log(max(rateHz, 1e-3f));
    if (x <= log(swingRateHz[0])) {
        return swingScale[0];
    }
    foreach (i; 0 .. swingRateHz.length - 1) {
        const a = log(swingRateHz[i]);
        const b = log(swingRateHz[i + 1]);
        if (x <= b) {
            return swingScale[i] + (x - a) / (b - a) * (swingScale[i + 1] - swingScale[i]);
        }
    }
    return swingScale[$ - 1];
}

/// The delay (ms, re the dry) at an LFO phase, for one Depth and Rate.
private struct Sweep
{
    float lowMs = 0; // the bottom of the swing
    float swingMs = 0;
    float bend = 1;

    this(float depthFraction, float rateHz) @safe pure nothrow @nogc {
        const swing = knobMap(clockPositions, .swingMs, depthFraction);
        const centre = knobMap(clockPositions, delayMinimumMs, depthFraction) + swing / 2.0f;
        swingMs = swing * swingAtRate(rateHz);
        lowMs = centre - swingMs / 2.0f - dryLatencyMs - toneDelayMs;
        bend = knobMap(clockPositions, .bend, depthFraction);
    }

    float delayMs(float phase) const @safe pure nothrow @nogc {
        const u = 1.0f - 2.0f * min(phase, 1.0f - phase); // 1 at 0, 0 at 0.5
        return lowMs + swingMs * pow(u, bend);
    }
}

/// The wet's filters at one sample rate: the fixed tone, then Low and High as set.
private struct Tone
{
    BiquadChain!7 tone;
    BiquadChain!1 low;
    float highCoefficient = 1; // one-pole; 1 = flat
    float highGain = 1;
    float lowDesignedFor = -1; // the knob positions `low` / highCoefficient are set for
    float highDesignedFor = -1;

    void prepare(double sampleRate) @safe nothrow @nogc {
        tone.design(wetTone[], sampleRate);
        lowDesignedFor = -1;
        highDesignedFor = -1;
    }

    /// Redesigns only what a knob moved (audio thread, allocation-free).
    void setKnobs(float lowKnob, float highKnob, double sampleRate) @safe nothrow @nogc {
        if (lowKnob != lowDesignedFor) {
            lowDesignedFor = lowKnob;
            const FilterSection[1] shelf = [
                FilterSection(FilterKind.lowShelf, knobMapLog(clockPositions, lowHz, lowKnob),
                              lowQ, knobMap(clockPositions, lowGainDb, lowKnob)),
            ];
            // Unity far above the shelf, so its floor and resonance stay where measured.
            low.design(shelf[], sampleRate, 16_000);
        }
        if (highKnob != highDesignedFor) {
            highDesignedFor = highKnob;
            highCoefficient = highKnob >= 1
                                  ? 1.0f
                                  : stepForCorner(knobMapLog(clockPositions, highHz, highKnob),
                                                  sampleRate);
            highGain = dbToGain(knobMap(clockPositions, highGainDb, highKnob));
        }
    }
}

/// One channel's wet-filter state.
private struct ToneState
{
    BiquadChainState!7 tone;
    BiquadChainState!1 low;
    float high = 0;

    float process(float x, ref const Tone filters) @safe pure nothrow @nogc {
        const shaped = low.process(tone.process(x, filters.tone), filters.low);
        high += filters.highCoefficient * (shaped - high);
        return filters.highGain * high;
    }
}

@Id("chorus")
struct Chorus
{
    alias Parameters = ChorusParameters;
    enum stereoOutput = StereoOutput.switchable;

    mixin Channels;

    private struct Channel
    {
        private float[] storage;
        DelayLine line;
        ToneState tone;

        void prepare(size_t length) @safe nothrow {
            storage = new float[length];
            line = DelayLine(storage);
        }

        void reset() @safe nothrow @nogc {
            line.clear();
            tone = ToneState.init;
        }

        void copyFrom(ref const Channel left) @safe nothrow @nogc {
            line.copyFrom(left.line);
            tone = left.tone;
        }
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        Sweep sweep;
        float level;
        float inputCeiling;
        float wetCeiling;
        float dryGain;
        float phaseStep;
        float fs;
    }

    /// A sample's two halves: the dry (after the input clip) and the wet.
    private struct Output
    {
        float dry;
        float wet;
    }

    private double sampleRate = 0;
    private float lfoPhase = 0; // one LFO for both channels
    private Tone tone;

    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        const length = cast(size_t)(maximumDelayMs * rate / 1000.0f) + 4;
        foreach (ref channel; channels) {
            channel.prepare(length);
        }
        tone.prepare(rate);
        reset();
    }

    void reset() @safe nothrow @nogc {
        resetChannels();
        lfoPhase = 0;
    }

    private Block configure(in ChorusParameters parameters) @safe nothrow @nogc {
        Block block;
        block.fs = cast(float) sampleRate;
        block.sweep = Sweep(parameters.depthPercent / 100.0f, parameters.rateHz);
        block.phaseStep = parameters.rateHz / block.fs;
        block.level = dbToGain(knobMap(clockPositions, eLevelDb, parameters.levelPercent / 100.0f));
        block.inputCeiling = dbToGain(referenceDbfs + inputCeilingDb);
        block.wetCeiling = dbToGain(referenceDbfs + wetCeilingDb);
        block.dryGain = dbToGain(dryGainDb);
        tone.setKnobs(parameters.lowPercent / 100.0f, parameters.highPercent / 100.0f, sampleRate);
        return block;
    }

    /// The LFO's phase for this sample; then it advances.
    private float next(ref const Block block) @safe pure nothrow @nogc {
        const phase = lfoPhase;
        lfoPhase += block.phaseStep;
        if (lfoPhase >= 1) {
            lfoPhase -= 1;
        }
        return phase;
    }

    /// The mono pedal on one channel: dry and wet together.
    private float tick(ref Channel channel, float x, ref const Block block, float phase)
        @safe nothrow @nogc {
        const output = outputs(channel, x, block, phase);
        return output.dry + output.wet;
    }

    /// The pedal's two outputs: A (left) the chorus alone, B (right) the dry alone.
    private void widen(float[] left, float[] right, ref const Block block) @safe nothrow @nogc {
        foreach (i, ref sample; left) {
            const output = outputs(channels[0], sample, block, next(block));
            sample = output.wet;
            right[i] = output.dry;
        }
    }

    /// One sample through the pedal on `channel`: its dry and wet apart.
    private Output outputs(ref Channel channel, float x, ref const Block block, float phase)
        @safe nothrow @nogc {
        const input = clamp(x, -block.inputCeiling, block.inputCeiling);
        channel.line.push(input);
        const delayed =
            channel.line.interpolate(block.sweep.delayMs(phase) * block.fs / 1000.0f);
        const wet = clamp(block.level * delayed, -block.wetCeiling, block.wetCeiling);
        return Output(block.dryGain * input, channel.tone.process(wet, tone));
    }
}

@safe unittest {
    // Split blocks change nothing; Low and High fully clockwise leave the wet's tone alone.
    Chorus whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    ChorusParameters parameters = {enabled: true, rateHz: 2, depthPercent: 80};
    float[600] a = void, ar = 0, b = void, br = 0;
    foreach (i, ref x; a) {
        x = (i % 50) / 50.0f - 0.5f;
    }
    b[] = a[];
    whole.process(a[], ar[], Routing.expand, parameters);
    split.process(b[0 .. 250], br[0 .. 250], Routing.expand, parameters);
    split.process(b[250 .. $], br[250 .. $], Routing.expand, parameters);
    assert(a == b && ar == br);
}
