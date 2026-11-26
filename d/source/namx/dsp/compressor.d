module namx.dsp.compressor;

import namx.dsp.core : Routing, decibelsPerDoubling, referenceDbfs;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput, Taper;
import namx.dsp.math : exp, exp2, log, log2;
import std.algorithm : clamp, max;
import std.math : abs, isFinite;

/// The Compressor: a model of a Boss CS-3 Compression Sustainer, fitted to captures of a
/// real one (2026-10-27; captures/boss/cs-3/README.md, Cs3Compressor.h). Analog: a VCA and a
/// peak detector.
///
///     env   = peak detector on |x| (charges at the attack rate, discharges at the release)
///     gain  = G − (1 − slope) · max(0, env + G − ceiling)       (dB; a hard knee)
///     out   = Tone( x · gain )
///
/// G is Sustain, read from Threshold as the input level that reaches the ceiling
/// (G = ceiling − threshold). The ceiling is the pedal's output at full Level; Level adds to
/// it. The pedal's Attack knob mostly sets the release, so it's read from Release (the gain's
/// 63 % recovery after a loud part); its clamp-down follows from the same knob position.
struct CompressorParameters
{
    bool enabled = false;
    // The knobs in the card's order (the user, 2026-11-26): Level, Tone, Attack, Sustain.
    /// Level.
    @Knob("Level", 0, 24, "dB") float makeupDb = 0;
    /// 0–100 % = 7:00–5:00.
    @Knob("Tone", 0, 100, "%") float tonePercent = 50;
    /// Attack, as the gain's recovery: the pedal's span.
    @Knob("Release", recoveryMs[$ - 1], recoveryMs[0], "ms", Taper.logarithmic)
    float releaseMs = 100;
    /// Sustain, as the input level that reaches the ceiling: the pedal's span.
    @Knob("Threshold", thresholdLowDb + referenceDbfs, thresholdHighDb + referenceDbfs, "dBFS")
    float thresholdDb = thresholdHighDb + referenceDbfs;
}

/// The output's ceiling at full Level (a sine's peak, re referenceDbfs) and the slope above
/// it (dB out per dB in; ~85:1). The knee is hard (fitted width 0.02 dB).
private enum ceilingDb = -14.25f;
private enum slope = 0.0117f;

/// Sustain 5:00 … 7:00 as thresholds (re referenceDbfs): the input level that reaches the
/// ceiling: the Threshold knob's span.
private enum thresholdLowDb = -46.83f;
private enum thresholdHighDb = -14.26f;

/// Attack at the clock positions: the gain's 63 % recovery after a 30 dB drop (ms, as
/// measured — Release's scale), and the detector's time constants that reproduce it (ms),
/// calibrated by rendering this model against the pedal's −30/0/−30 dB jumps.
private static immutable float[5] recoveryMs = [458.0f, 354.0f, 124.0f, 62.0f, 44.0f];
private static immutable float[5] attackTauMs = [1.97f, 1.82f, 1.87f, 1.68f, 1.58f];
private static immutable float[5] releaseTauMs = [189.1f, 145.9f, 49.6f, 24.3f, 16.4f];

/// Tone, after the VCA (by the schematic): a 38 Hz low cut and an 18 kHz roll-off, fixed, and
/// two low shelves whose gains follow the knob — a tilt around 1 kHz. The chain is unity at
/// 1 kHz; the knob also moves the level there (toneGainDb, re 12:00).
private enum shelfLowHz = 655.8f;
private enum shelfLowQ = 0.480f;
private enum shelfHighHz = 5456.4f;
private enum shelfHighQ = 0.661f;
private static immutable float[5] shelfLowDb = [9.85f, 6.63f, 0.57f, -5.41f, -9.21f];
private static immutable float[5] shelfHighDb = [2.67f, 1.29f, 1.95f, 2.81f, 1.43f];
private static immutable float[5] toneGainDb = [-6.1f, -4.3f, 0.0f, 4.4f, 6.7f];

/// The Attack knob's position for a recovery time (log interpolation, clamped to the span).
private float attackFraction(float recovery) @safe pure nothrow @nogc {
    const x = log(clamp(recovery, recoveryMs[$ - 1], recoveryMs[0]));
    foreach (i; 0 .. recoveryMs.length - 1) {
        const a = log(recoveryMs[i]);
        const b = log(recoveryMs[i + 1]);
        if (x >= b) {
            return clockPositions[i] +
                   (a - x) / (a - b) * (clockPositions[i + 1] - clockPositions[i]);
        }
    }
    return 1;
}

private FilterSection[4] toneChain(float fraction) @safe pure nothrow @nogc {
    return [
        FilterSection(FilterKind.highPass, 38.3f, 0.467f),
        FilterSection(FilterKind.lowPass, 18_000.0f, 0.482f),
        FilterSection(FilterKind.lowShelf, shelfLowHz, shelfLowQ,
                      knobMap(clockPositions, shelfLowDb, fraction)),
        FilterSection(FilterKind.lowShelf, shelfHighHz, shelfHighQ,
                      knobMap(clockPositions, shelfHighDb, fraction)),
    ];
}

@Id("comp")
struct Compressor
{
    alias Parameters = CompressorParameters;
    enum stereoOutput = StereoOutput.none;

    mixin Channels;

    private struct Channel
    {
        float envelope = 0; // the peak detector, linear
        BiquadChainState!4 tone;
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        float attack; // the detector's steps
        float release;
        float sustainDb; // G, re referenceDbfs
        float makeupDb; // Level and Tone's level
    }

    private double sampleRate = 0;
    private BiquadChain!4 tone;
    private float toneDesignedFor = -1; // the Tone knob `tone` is designed for
    private float reduction = 0;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        toneDesignedFor = -1;
        reset();
    }

    /// The deepest gain reduction (dB, ≥ 0) since the last take, for the meter.
    float takeReductionDb() @safe nothrow @nogc {
        const result = reduction;
        reduction = 0;
        return result;
    }

    private Block configure(in CompressorParameters parameters) @safe nothrow @nogc {
        const fs = cast(float) sampleRate;
        const toneKnob = parameters.tonePercent / 100.0f;
        if (toneKnob != toneDesignedFor) {
            toneDesignedFor = toneKnob;
            const sections = toneChain(toneKnob);
            tone.design(sections[], sampleRate);
        }
        const knob = attackFraction(parameters.releaseMs);
        Block block;
        block.attack = 1.0f - exp(-1000.0f / (fs * knobMap(clockPositions, attackTauMs, knob)));
        block.release = 1.0f - exp(-1000.0f / (fs * knobMap(clockPositions, releaseTauMs, knob)));
        block.sustainDb = ceilingDb - (parameters.thresholdDb - referenceDbfs);
        block.makeupDb = parameters.makeupDb + knobMap(clockPositions, toneGainDb, toneKnob);
        return block;
    }

    private void run(ref Channel channel, float[] samples, ref const Block block)
        @safe nothrow @nogc {
        float mostReduction = 0;
        foreach (ref sample; samples) {
            const rectified = abs(sample);
            channel.envelope += (rectified > channel.envelope ? block.attack : block.release) *
                                (rectified - channel.envelope);
            // Levels re referenceDbfs.
            const envelopeDb = channel.envelope > 1e-9f
                                   ? decibelsPerDoubling * log2(channel.envelope) - referenceDbfs
                                   : -180.0f;
            const over = max(0.0f, envelopeDb + block.sustainDb - ceilingDb);
            const reductionDb = (1.0f - slope) * over;
            mostReduction = max(mostReduction, reductionDb);
            const gain = exp2((block.sustainDb - reductionDb + block.makeupDb) *
                              (1.0f / decibelsPerDoubling));
            sample = channel.tone.process(sample * gain, tone);
        }
        reduction = max(reduction, mostReduction);
    }
}

@safe unittest {
    // A loud input is held at the ceiling; split blocks change nothing.
    Compressor whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    CompressorParameters parameters = {enabled: true, thresholdDb: -40};
    float[960] a = 0.5f, ar = 0, b = 0.5f, br = 0;
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 400], br[0 .. 400], Routing.mono, parameters);
    split.process(b[400 .. $], br[400 .. $], Routing.mono, parameters);
    assert(a == b && ar == br && a == ar);
    assert(whole.takeReductionDb() > 20 && whole.takeReductionDb() == 0);
}
