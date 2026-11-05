module namx.dsp.gate;

import namx.dsp.core : Routing, decibelsPerDoubling, referenceDbfs;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.math : exp, exp2, log2;
import std.algorithm : max, min;
import std.math : abs, isFinite;

/// The Noise Gate: a model of a Boss NS-2 Noise Suppressor in its Reduction mode, fitted to
/// captures of a real one (2026-10-27; captures/boss/ns-2/README.md, Ns2Gate.h). Not a hard
/// gate: a switch that opens at once, and a slow expander under it.
///
///     L      the input's level (a peak envelope; dB re referenceDbfs)
///     E      fast level: rises with L at once, falls toward it exponentially in dB (Decay)
///     V      slow level: the same, falling slowRatio times slower
///     switch opens once E > T + openDb, closes once E < T + openDb − hysteresisDb
///     G      0 dB while open; closed, it sinks toward −jumpDb (Decay × closeRatio)
///     gain   = openGainDb + G − slope · max(0, T − V)
///
/// So a note opens it fully at once; as the note dies the switch holds while E falls (Decay),
/// then the gain slides down — first jumpDb, then deeper as V sinks under the threshold.
struct GateParameters
{
    bool enabled = false;
    /// Where it opens: the pedal's Threshold span.
    @Knob("Threshold", opensLowDbfs, opensHighDbfs, "dBFS") float thresholdDb = -70;
    /// The pedal's Decay: the fast level's fall.
    @Knob("Release", decayMs[0], decayMs[$ - 1], "ms", Taper.logarithmic) float releaseMs = 100;
}

// The fit.
private enum jumpDb = 7.56f;
private enum openDb = 1.29f;
private enum hysteresisDb = 10.47f;
private enum closeRatio = 4.42f; // the switch's fall, re Decay
private enum slope = 0.889f;
private enum slowRatio = 7.94f; // the slow level's fall, re Decay
private enum openGainDb = 0.6f;

/// The open path's top end, re its 1 kHz gain: flat to 3 kHz, −1.3 dB at 8 kHz, −2.4 at
/// 12 kHz, −3.1 at 20 kHz (within 0.09 dB). A low shelf that the chain scales to unity at
/// 1 kHz: in effect a −3.7 dB high shelf.
private static immutable FilterSection[1] tone = [
    FilterSection(FilterKind.lowShelf, 8168.4f, 0.623f, 3.69f),
];

/// Threshold and Decay at 7:00, 9:00, 12:00, 3:00, 5:00: T (dB re referenceDbfs) and the
/// fast level's fall (ms). Threshold does little below 12:00.
private static immutable float[5] thresholdDb = [-69.40f, -69.02f, -66.72f, -49.40f, -27.33f];
private static immutable float[5] decayMs = [24.6f, 63.5f, 93.0f, 145.1f, 460.3f];

/// The Threshold knob is where the gate opens, in dBFS: the pedal's span.
private enum opensLowDbfs = thresholdDb[0] + openDb + referenceDbfs;
private enum opensHighDbfs = thresholdDb[$ - 1] + openDb + referenceDbfs;

/// The input's level: a peak follower whose 50 ms fall keeps a low E's ripple to ~2 dB.
private enum peakReleaseMs = 50.0f;
private enum floorDb = -140.0f;

/// The deepest attenuation the meter shows.
enum maximumReductionDb = 60.0f;

@Id("gate")
struct NoiseGate
{
    alias Parameters = GateParameters;
    enum stereoOutput = StereoOutput.none;

    mixin Channels;

    private struct Channel
    {
        float peak = 0; // the input's peak follower, linear
        float fastDb = floorDb;
        float slowDb = floorDb;
        float switchDb = -jumpDb; // G: 0 open, sinking toward −jumpDb closed
        bool open = false;
        BiquadChainState!1 tone;
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        float threshold; // T, re referenceDbfs
        float fastFall; // the fast level's, the slow level's and the switch's steps
        float slowFall;
        float closing;
        float peakFall; // the peak follower's per-sample factor
    }

    private float sampleRate = 0;
    private BiquadChain!1 toneChain;
    private float reduction = 0;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        toneChain.design(tone[], rate);
        reset();
    }

    /// The deepest attenuation (dB, ≥ 0) since the last take, for the meter.
    float takeReductionDb() @safe nothrow @nogc {
        const result = reduction;
        reduction = 0;
        return result;
    }

    private Block configure(in GateParameters parameters) const @safe nothrow @nogc {
        const decay = parameters.releaseMs;
        return Block(parameters.thresholdDb - referenceDbfs - openDb, falling(decay),
                     falling(decay * slowRatio), falling(decay * closeRatio),
                     exp(-1.0f / (sampleRate * peakReleaseMs * 0.001f)));
    }

    private void run(ref Channel channel, float[] samples, ref const Block block)
        @safe nothrow @nogc {
        const opensAt = block.threshold + openDb;
        const closesAt = opensAt - hysteresisDb;
        float deepestDb = 0;
        foreach (ref sample; samples) {
            channel.peak = max(abs(sample), channel.peak * block.peakFall);
            const level = channel.peak > 1e-7f
                              ? decibelsPerDoubling * log2(channel.peak) - referenceDbfs
                              : floorDb;
            channel.fastDb = follow(channel.fastDb, level, block.fastFall);
            channel.slowDb = follow(channel.slowDb, level, block.slowFall);
            if (channel.fastDb > opensAt) {
                channel.open = true;
            } else if (channel.fastDb < closesAt) {
                channel.open = false;
            }
            channel.switchDb = channel.open
                                   ? 0.0f
                                   : channel.switchDb + (-jumpDb - channel.switchDb) * block.closing;
            const reductionDb =
                channel.switchDb - slope * max(0.0f, block.threshold - channel.slowDb);
            deepestDb = min(deepestDb, reductionDb);
            const gain =
                exp2((openGainDb + max(reductionDb, floorDb)) * (1.0f / decibelsPerDoubling));
            sample = channel.tone.process(sample * gain, toneChain);
        }
        reduction = max(reduction, min(-deepestDb, maximumReductionDb));
    }

    /// The per-sample step of a fall with time constant `ms` (in float, as the C++).
    private float falling(float ms) const @safe pure nothrow @nogc {
        return 1.0f - exp(-1.0f / (sampleRate * ms * 0.001f));
    }

    /// Rises with the level at once, falls toward it by `fall` per sample.
    private static float follow(float current, float level, float fall) @safe pure nothrow
        @nogc {
        return level > current ? level : current + (level - current) * fall;
    }
}

@safe unittest {
    // A loud note opens it at once (at most the open gain and the tone's top end move it);
    // silence after it sinks into the reduction; split blocks change nothing.
    NoiseGate whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    GateParameters parameters = {enabled: true, thresholdDb: -40};
    float[960] a = 0, ar = 0, b = 0, br = 0;
    a[0 .. 480] = 0.5f;
    b[0 .. 480] = 0.5f;
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 333], br[0 .. 333], Routing.mono, parameters);
    split.process(b[333 .. $], br[333 .. $], Routing.mono, parameters);
    assert(a == b && ar == br && a == ar);
    assert(whole.takeReductionDb() == 0 && whole.takeReductionDb() == 0);

    float[48_000] quiet = 1e-4f, quietRight = 0;
    whole.process(quiet[], quietRight[], Routing.mono, parameters);
    assert(whole.takeReductionDb() > jumpDb);
}
