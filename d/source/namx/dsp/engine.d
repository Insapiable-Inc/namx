module namx.dsp.engine;

import namx.dsp.amplifier;
import namx.dsp.cabinet;
import namx.dsp.chorus;
import namx.dsp.compressor;
import namx.dsp.core : Routing, maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.delay;
import namx.dsp.denormals : enableFlushToZero;
import namx.dsp.drive;
import namx.dsp.effect : StereoOutput, idOf, isEffect, preparesForFrames, sanitized, widens;
import namx.dsp.equalizer;
import namx.dsp.flanger;
import namx.dsp.gate;
import namx.dsp.limiter;
import namx.dsp.metronome;
import namx.dsp.octave;
import namx.dsp.phaser;
import namx.dsp.publication;
import namx.dsp.reverb;
import namx.dsp.rotary;
import namx.dsp.transpose;
import namx.dsp.tremolo;
import namx.dsp.tuner;
import namx.dsp.volume;
import namx.dsp.wah;
import core.atomic : atomicExchange, atomicLoad, atomicOp, atomicStore, cas;
import core.time : MonoTime;
import std.algorithm : canFind, countUntil, max, min;
import std.math : abs, exp, isFinite, pow;
import std.array : join;
import std.ascii : toLower;
import std.meta : AliasSeq, staticIndexOf, staticMap;
import std.traits : EnumMembers, FieldNameTuple;

/// The chain's effects, in their default order: the one list everything else is generated
/// from. Each one's `@Id` is what presets and sessions store; its name here is the code's.
alias Effects = AliasSeq!(Tuner, Transpose, Octave, NoiseGate, Compressor, Wah, Flanger, Phaser,
                          Drive, Amplifier, Volume, Equalizer, Chorus, Rotary, Tremolo, Delay,
                          Reverb, Cabinet);

static foreach (E; Effects) {
    static assert(isEffect!E, E.stringof ~ " doesn't meet the effect contract (effect.d)");
}

static assert(() {
    string[] ids;
    static foreach (E; Effects) {
        foreach (id; ids) {
            if (id == idOf!E) {
                return false;
            }
        }
        ids ~= idOf!E;
    }
    return true;
}(), "Two effects share an @Id: presets couldn't tell them apart");

/// An effect's name in code: its type's, in lower camel case (`NoiseGate` → `noiseGate`).
private enum string memberName(E) = toLower(E.stringof[0]) ~ E.stringof[1 .. $];

/// The chain's effects by their place in `Effects` (`Effect.noiseGate`, …).
mixin("enum Effect { " ~ [staticMap!(memberName, Effects)].join(", ") ~ " }");

enum effectCount = Effects.length;

/// The effects' stable IDs, by `Effect`.
static immutable string[effectCount] effectIds = [staticMap!(idOf, Effects)];

/// One block's settings: the chain's order and every knob, published whole
/// (`AudioEngine.publish`). Each effect's parameters sit under its name (`chorus`,
/// `noiseGate`, …); `of!E` reaches them by type.
struct EngineSettings
{
    Effect[effectCount] order = [EnumMembers!Effect];
    bool limiterEnabled = false;
    float inputDb = 0; // the gain stages around the chain
    float outputDb = 0;
    static foreach (E; Effects) {
        mixin("E.Parameters " ~ memberName!E ~ ";");
    }
    MetronomeParameters metronome;

    /// `E`'s parameters.
    ref inout(E.Parameters) of(E)() inout return {
        return __traits(getMember, this, memberName!E);
    }
}

/// The audio engine: a mono input through the input gain, the chain in the published order,
/// the output gain, the metronome and the limiter, to a stereo output; meters for the UI.
///
/// Settings are published whole and taken up at the next block boundary (`Publication`);
/// processor state never leaves the audio thread. `prepare` and `dispose` need the device
/// stream stopped.
final class AudioEngine
{
    private Effects effects;
    private Metronome metronome;
    private OutputLimiter limiter;

    private Publication!EngineSettings settings;
    private double rate = 0;
    private float[] workLeft; // the chain runs here: the caller's buffers may be shorter
    private float[] workRight;

    /// The input and output gains glide to a new setting over about this long.
    private enum gainGlideSeconds = 0.020f;
    private float gainGlide = 0; // the one-pole's coefficient at this rate
    private float inputGain = 1;
    private float outputGain = 1;

    /// The order the last block ran: an effect that moves starts from rest.
    private Effect[effectCount] lastOrder = [EnumMembers!Effect];
    /// Set after a nonfinite block: every effect starts the next one from rest.
    private bool resetPending = false;

    /// The stages that delay the signal, for the status bar's round trip
    /// (AudioEngine::processing_latency), under their names there.
    private enum Stage
    {
        transpose,
        drive,
        amplifier,
        limiter,
    }

    private static immutable string[Stage.max + 1] stageNames = [
        "Transpose", "Overdrive", "Amplifier resampling", "Output limiter",
    ];

    // Written by the audio thread, taken (read and cleared) by the UI.
    private shared float inputPeak = 0;
    private shared float[2] outputPeaks = 0;
    private shared float loadPeak = 0; // the block's processing time over its duration
    private shared uint nonfiniteBlocks = 0;
    private shared float gateReduction = 0;
    private shared float compReduction = 0;
    private shared float limiterReduction = 0;
    private shared double[Stage.max + 1] latencies = 0;
    private shared int beatNow = -1;
    private shared bool countingNow = false;

    this() {
        static foreach (i, E; Effects) {
            static if (is(E == class)) {
                effects[i] = new E;
            }
        }
        settings = new Publication!EngineSettings;
        settings.publish(new EngineSettings);
    }

    /// The chain's `E` (to load a model or an IR, or to run the tuner's analysis).
    ref E effect(E)() return {
        return effects[staticIndexOf!(E, Effects)];
    }

    /// Hands `value` to the audio thread, from the next block on.
    ///
    /// Every knob is clamped into its range, as the knob would hold it.
    ///
    /// Throws: an Exception for settings no effect may see — a nonfinite number, an enum value
    /// outside its members, an order that isn't a permutation.
    void publish(EngineSettings value) {
        import std.exception : enforce;
        validate(value);
        bool[effectCount] seen;
        foreach (effect; value.order) {
            enforce(!seen[effect], "The order must be a permutation of the effects");
            seen[effect] = true;
        }
        auto next = new EngineSettings;
        *next = value;
        static foreach (name; FieldNameTuple!EngineSettings) {
            static if (is(typeof(__traits(getMember, *next, name)) == struct)) {
                __traits(getMember, *next, name) = sanitized(__traits(getMember, *next, name));
            }
        }
        settings.publish(next);
    }

    /// The order from a preset's or a session's IDs (AudioEngine::set_chain_order's sanitizer):
    /// unknown and repeated IDs are dropped, a missing effect goes back to its default slot.
    static Effect[effectCount] orderFromIds(const(string)[] ids) {
        Effect[] order;
        foreach (id; ids) {
            const found = effectIds[].countUntil(id);
            if (found >= 0 && !order.canFind(found)) {
                order ~= cast(Effect) found;
            }
        }
        foreach (effect; EnumMembers!Effect) {
            if (!order.canFind(effect)) {
                const at = min(cast(size_t) effect, order.length);
                order = order[0 .. at] ~ effect ~ order[at .. $];
            }
        }
        Effect[effectCount] result = order;
        return result;
    }

    /// Prepares every stage for `sampleRate` and blocks of up to `maximumFrames`.
    void prepare(double sampleRate, size_t maximumFrames)
    in (isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
        sampleRate <= maximumSampleRateHz && maximumFrames > 0) {
        if (rate != sampleRate) {
            static foreach (i, E; Effects) {
                static if (!preparesForFrames!E) {
                    effects[i].prepare(sampleRate);
                }
            }
            metronome.prepare(sampleRate);
            limiter.prepare(sampleRate);
            gainGlide = exp(-1.0f / (gainGlideSeconds * cast(float) sampleRate));
            rate = sampleRate;
        }
        if (maximumFrames > workLeft.length) {
            workLeft = new float[maximumFrames];
            workRight = new float[maximumFrames];
        }
        static foreach (i, E; Effects) {
            static if (preparesForFrames!E) {
                effects[i].prepare(sampleRate, workLeft.length);
            }
        }
    }

    /// Frees retired settings, models and IRs no block can still hold (all of them once the
    /// stream is `stopped`).
    void reclaim(bool stopped = false) {
        settings.reclaim(stopped);
        static foreach (i, E; Effects) {
            static if (__traits(hasMember, E, "reclaim")) {
                effects[i].reclaim(stopped);
            }
        }
    }

    /// Frees the native resources (the model, the IR, the Drive's circuit); the engine is
    /// unusable afterwards.
    void dispose() {
        static foreach (i, E; Effects) {
            static if (__traits(hasMember, E, "dispose")) {
                effects[i].dispose();
            }
        }
        settings.dispose();
    }

    /// The Gate's deepest reduction since the last call, in dB.
    float takeGateReduction() nothrow @nogc {
        return atomicExchange(&gateReduction, 0.0f);
    }

    /// The Compressor's deepest reduction since the last call, in dB.
    float takeCompressorReduction() nothrow @nogc {
        return atomicExchange(&compReduction, 0.0f);
    }

    /// The limiter's deepest reduction since the last call, in dB.
    float takeLimiterReduction() nothrow @nogc {
        return atomicExchange(&limiterReduction, 0.0f);
    }

    /// The metronome's beat in the bar (−1: stopped).
    int currentBeat() nothrow @nogc {
        return atomicLoad(beatNow);
    }

    bool inCountIn() nothrow @nogc {
        return atomicLoad(countingNow);
    }

    struct LatencySource
    {
        string name;
        double milliseconds;
    }

    /// The stages delaying the signal now, and by how much.
    LatencySource[] processingLatency() {
        LatencySource[] sources;
        foreach (stage, name; stageNames) {
            const milliseconds = atomicLoad(latencies[stage]);
            if (milliseconds > 0) {
                sources ~= LatencySource(name, milliseconds);
            }
        }
        return sources;
    }

    /// The input's peak since the last call, after the input gain.
    float takeInputPeak() nothrow @nogc {
        return atomicExchange(&inputPeak, 0.0f);
    }

    /// The output's peak since the last call (left or right), before the metronome.
    float takeOutputPeak(bool right = false) nothrow @nogc {
        return atomicExchange(&outputPeaks[right ? 1 : 0], 0.0f);
    }

    /// The heaviest block since the last call: its processing time over its duration.
    float takeLoadPeak() nothrow @nogc {
        return atomicExchange(&loadPeak, 0.0f);
    }

    /// How many blocks came out nonfinite (and were silenced) since the last call.
    uint takeNonfiniteBlocks() nothrow @nogc {
        return atomicExchange(&nonfiniteBlocks, 0u);
    }

    /// One block: the mono `input` through the engine into `left` and `right`. Unprepared, or
    /// with a block longer than prepared, the output is silence.
    void process(const(float)[] input, float[] left, float[] right) nothrow @nogc
    in (input.length == left.length && left.length == right.length) {
        scope (exit) {
            settings.endBlock();
        }
        enableFlushToZero();
        const start = MonoTime.currTime;
        if (rate <= 0 || input.length > workLeft.length) {
            left[] = 0;
            right[] = 0;
            return;
        }
        const parameters = settings.acquire();
        auto chainLeft = workLeft[0 .. input.length];
        auto chainRight = workRight[0 .. input.length];
        feed(input, chainLeft, chainRight, parameters.inputDb);
        runChain(chainLeft, chainRight, *parameters);
        if (!deliver(chainLeft, chainRight, left, right, parameters.outputDb)) {
            resetPending = true;
            atomicOp!"+="(nonfiniteBlocks, 1u);
        }
        metronome.process(left, right, parameters.metronome);
        limiter.process(left, right, parameters.limiterEnabled);
        report(*parameters);
        if (input.length > 0) {
            const seconds = (MonoTime.currTime - start).total!"nsecs" * 1e-9;
            raise(loadPeak, cast(float)(seconds * rate / input.length));
        }
    }

    /// The input, through its gain, into both channels.
    private void feed(const(float)[] input, float[] left, float[] right, float inputDb)
        nothrow @nogc {
        const target = pow(10.0f, inputDb / 20);
        float blockPeak = 0;
        foreach (i, sample; input) {
            inputGain = gainGlide * inputGain + (1 - gainGlide) * target;
            left[i] = right[i] = sample * inputGain;
            blockPeak = max(blockPeak, abs(left[i]));
        }
        raise(inputPeak, blockPeak);
    }

    /// The chain, in the published order. An effect that moved, or every effect after a
    /// nonfinite block, starts from rest.
    private void runChain(float[] left, float[] right, ref const EngineSettings parameters)
        nothrow @nogc {
        bool stereo = false;
        foreach (index, effect; parameters.order) {
            if (resetPending || lastOrder[index] != effect) {
                reset(effect);
            }
            stereo = processEffect(effect, left, right, stereo, parameters);
        }
        lastOrder = parameters.order;
        resetPending = false;
    }

    /// The chain's output through the output gain into `left` and `right`, metered. Returns
    /// false if a sample was nonfinite: those are silenced.
    private bool deliver(const(float)[] chainLeft, const(float)[] chainRight, float[] left,
        float[] right, float outputDb) nothrow @nogc {
        const target = pow(10.0f, outputDb / 20);
        float[2] blockPeaks = 0;
        bool finite = true;
        foreach (i; 0 .. left.length) {
            outputGain = gainGlide * outputGain + (1 - gainGlide) * target;
            float[2] samples = [chainLeft[i] * outputGain, chainRight[i] * outputGain];
            foreach (channel, ref sample; samples) {
                if (!isFinite(sample)) {
                    sample = 0;
                    finite = false;
                }
                blockPeaks[channel] = max(blockPeaks[channel], abs(sample));
            }
            left[i] = samples[0];
            right[i] = samples[1];
        }
        foreach (channel, blockPeak; blockPeaks) {
            raise(outputPeaks[channel], blockPeak);
        }
        return finite;
    }

    /// The meters, the metronome's position and the latencies, for the UI.
    private void report(ref const EngineSettings parameters) nothrow @nogc {
        raise(gateReduction, effect!NoiseGate.takeReductionDb());
        raise(compReduction, effect!Compressor.takeReductionDb());
        raise(limiterReduction, limiter.takeReductionDb());
        atomicStore(beatNow, metronome.currentBeat);
        atomicStore(countingNow, metronome.counting);
        atomicStore(latencies[Stage.transpose],
                    effect!Transpose.latencyMs(parameters.transpose));
        atomicStore(latencies[Stage.drive], effect!Drive.latencyMs(parameters.drive.enabled));
        atomicStore(latencies[Stage.amplifier],
                    parameters.amplifier.enabled ? effect!Amplifier.latencyMs() : 0.0);
        atomicStore(latencies[Stage.limiter], limiter.latencyMs(parameters.limiterEnabled));
    }

    /// Raises `meter` to `value` if that is higher (the UI takes and clears it).
    private static void raise(ref shared float meter, float value) nothrow @nogc {
        float current = atomicLoad(meter);
        while (value > current && !cas(&meter, current, value)) {
            current = atomicLoad(meter);
        }
    }

    private void reset(Effect effect) nothrow @nogc {
        final switch (effect) {
            static foreach (i, E; Effects) {
                case cast(Effect) i:
                    effects[i].reset();
                    return;
            }
        }
    }

    /// Runs one effect on the block; returns whether the signal is stereo after it.
    private bool processEffect(Effect effect, float[] left, float[] right, bool stereo,
        ref const EngineSettings parameters) nothrow @nogc {
        final switch (effect) {
            static foreach (i, E; Effects) {
                case cast(Effect) i:
                    return run!E(effects[i], left, right, stereo, parameters.of!E);
            }
        }
    }

    /// EffectBase::process's routing: a stereo input stays stereo; a mono one comes out in
    /// stereo from an enabled effect that widens it.
    private static bool run(E)(ref E effect, float[] left, float[] right, bool stereo,
        ref const E.Parameters parameters) nothrow @nogc {
        static if (E.stereoOutput == StereoOutput.dynamic) {
            return effect.process(left, right, stereo ? Routing.stereo : Routing.mono,
                                  parameters);
        } else {
            const widening = parameters.enabled && widens!E(parameters);
            const routing = stereo ? Routing.stereo : widening ? Routing.expand : Routing.mono;
            effect.process(left, right, routing, parameters);
            return stereo || widening;
        }
    }
}

/// Refuses settings no effect may see: a nonfinite number, or an enum value outside its members
/// (a stored number cast to a mode would reach a final switch).
private void validate(T)(const T value) {
    import std.algorithm.comparison : among;
    import std.exception : enforce;
    import std.traits : FieldNameTuple, isFloatingPoint, isStaticArray;
    static if (is(T == enum)) {
        enforce(value.among(EnumMembers!T) != 0, "An unknown " ~ T.stringof ~ " value");
    } else static if (isFloatingPoint!T) {
        enforce(isFinite(value), "A nonfinite setting");
    } else static if (isStaticArray!T) {
        foreach (element; value) {
            validate(element);
        }
    } else static if (is(T == struct)) {
        static foreach (name; FieldNameTuple!T) {
            validate(__traits(getMember, value, name));
        }
    }
}
