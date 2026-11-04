module namx.dsp.compressor;

import namx.dsp.core : RightChannel, Routing;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import std.algorithm : clamp, max;
import std.math : abs, exp, exp2, log, log2, isFinite;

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
///
/// CS-3 (refit) is the 2026-10-30 research candidate (tools/research/CS3_CROSSED_VALIDATION.html):
/// the same attack, ceiling and tone, but the detector releases in dB toward a floor far
/// below the knee and is caught again by the input on the way:
///
///     env_dB → floor + (env_dB − floor) · exp(−1/(fs·T))      while |x| < env
///     env    = max(|x|, that)
enum CompressorMode : ubyte
{
    cs3 = 1, // preset values (compressor/type); 0 was NAM-X's own compressor
    cs3Refit = 2,
}

struct CompressorParameters
{
    bool enabled = false;
    CompressorMode mode = CompressorMode.cs3;
    /// Sustain, as the input level that reaches the ceiling: the pedal's span.
    @Knob("Threshold", thresholdLowDb + referenceDbfs, thresholdHighDb + referenceDbfs, "dBFS")
    float thresholdDb = thresholdHighDb + referenceDbfs;
    /// Attack, as the gain's recovery: the pedal's span.
    @Knob("Release", recoveryMs[$ - 1], recoveryMs[0], "ms", Taper.logarithmic)
    float releaseMs = 100;
    /// Level.
    @Knob("Level", 0, 24, "dB") float makeupDb = 0;
    /// 0–100 % = 7:00–5:00.
    @Knob("Tone", 0, 100, "%") float tonePercent = 50;
}

/// A hard-played guitar's peak, as for the other pedal models: an assumption — the pedal
/// sat before the amp.
private enum referenceDbfs = -6.0f;

/// The output's ceiling at full Level (a sine's peak, re referenceDbfs) and the slope above
/// it (dB out per dB in; ~85:1). The knee is hard (fitted width 0.02 dB).
private enum ceilingDb = -14.25f;
private enum slope = 0.0117f;

/// Sustain 5:00 … 7:00 as thresholds (re referenceDbfs): the input level that reaches the
/// ceiling. Threshold is clamped to this span.
private enum thresholdLowDb = -46.83f;
private enum thresholdHighDb = -14.26f;

/// Attack at the clock positions: the gain's 63 % recovery after a 30 dB drop (ms, as
/// measured — Release's scale), and the detector's time constants that reproduce it (ms),
/// calibrated by rendering this model against the pedal's −30/0/−30 dB jumps.
private static immutable float[5] recoveryMs = [458.0f, 354.0f, 124.0f, 62.0f, 44.0f];
private static immutable float[5] attackTauMs = [1.97f, 1.82f, 1.87f, 1.68f, 1.58f];
private static immutable float[5] releaseTauMs = [189.1f, 145.9f, 49.6f, 24.3f, 16.4f];

/// The refit's release: T, the time scale of the dB relaxation (7:00 and 5:00 fitted, 9:00 …
/// 3:00 from the original jumps alone; log interpolation), and the floor it relaxes toward,
/// in dB below the knee, fitted at 7:00 and 5:00 (linear in between).
private static immutable float[5] refitReleaseMs = [1202.63f, 920.0f, 307.0f, 144.0f, 99.82f];
private enum refitFloorSlowDb = 26.84f; // Attack 7:00
private enum refitFloorFastDb = 24.38f; // Attack 5:00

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

private enum dbPerOctave = 6.0205999f; // 20·log10(2): dB from log2, cheaper than log10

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

    private struct Channel
    {
        float envelope = 0; // the peak detector, linear
        BiquadChainState!4 tone;
    }

    private double sampleRate = 0;
    private BiquadChain!4 tone;
    private float toneDesignedFor = -1; // the Tone knob `tone` is designed for
    private CompressorMode mode = CompressorMode.cs3;
    private Channel[2] channels;
    private RightChannel right;
    private float reduction = 0;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        toneDesignedFor = -1;
        reset();
    }

    void reset() @safe nothrow @nogc {
        channels[] = Channel.init;
        right.reset();
    }

    /// The deepest gain reduction (dB, ≥ 0) since the last take, for the meter.
    float takeReductionDb() @safe nothrow @nogc {
        const result = reduction;
        reduction = 0;
        return result;
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in CompressorParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0) {
        if (!parameters.enabled) {
            return;
        }
        if (parameters.mode != mode) {
            mode = parameters.mode; // a new mode starts from rest
            reset();
        }
        const route = routing == Routing.expand ? Routing.mono : routing; // no stereo out
        if (right.needsSync(route)) {
            channels[1] = channels[0];
        }
        processChannel(left, channels[0], parameters);
        if (route == Routing.stereo) {
            processChannel(rightBuffer, channels[1], parameters);
        } else {
            rightBuffer[] = left[];
        }
    }

    private void processChannel(float[] buffer, ref Channel channel,
        in CompressorParameters parameters) @safe nothrow @nogc {
        const fs = cast(float) sampleRate;
        const toneKnob = clamp(parameters.tonePercent, 0.0f, 100.0f) / 100.0f;
        if (toneKnob != toneDesignedFor) { // redesign only when the knob moved
            toneDesignedFor = toneKnob;
            const sections = toneChain(toneKnob);
            tone.design(sections[], sampleRate);
        }
        const knob = attackFraction(parameters.releaseMs);
        const attack = 1.0f - exp(-1000.0f / (fs * knobMap(clockPositions, attackTauMs, knob)));
        const release = 1.0f - exp(-1000.0f / (fs * knobMap(clockPositions, releaseTauMs, knob)));
        const threshold = clamp(parameters.thresholdDb - referenceDbfs, thresholdLowDb,
                                thresholdHighDb);
        // Levels below are re referenceDbfs.
        const sustainDb = ceilingDb - threshold;
        const makeup = parameters.makeupDb + knobMap(clockPositions, toneGainDb, toneKnob);
        // The refit's release (dBFS): toward a floor below the knee, the threshold.
        const refit = mode == CompressorMode.cs3Refit;
        const relaxation = exp(-1000.0f / (fs * knobMapLog(clockPositions, refitReleaseMs, knob)));
        const floorDbfs = threshold + referenceDbfs -
                          (refitFloorSlowDb + knob * (refitFloorFastDb - refitFloorSlowDb));
        const floorLevel = exp2(floorDbfs * (1.0f / dbPerOctave));

        float mostReduction = 0;
        foreach (ref sample; buffer) {
            const rectified = abs(sample);
            if (!refit) {
                channel.envelope += (rectified > channel.envelope ? attack : release) *
                                    (rectified - channel.envelope);
            } else {
                const caught = max(rectified, floorLevel);
                if (caught > channel.envelope) {
                    channel.envelope += attack * (caught - channel.envelope);
                } else {
                    const released =
                        floorDbfs + relaxation * (dbPerOctave * log2(channel.envelope) - floorDbfs);
                    channel.envelope = max(caught, exp2(released * (1.0f / dbPerOctave)));
                }
            }
            const envelopeDb = channel.envelope > 1e-9f
                                   ? dbPerOctave * log2(channel.envelope) - referenceDbfs
                                   : -180.0f;
            const over = max(0.0f, envelopeDb + sustainDb - ceilingDb);
            const reductionDb = (1.0f - slope) * over;
            mostReduction = max(mostReduction, reductionDb);
            const gain = exp2((sustainDb - reductionDb + makeup) * (1.0f / dbPerOctave));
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
