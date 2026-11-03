module namx.dsp.engine;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import namx.dsp.core;
import namx.dsp.denormals : enableFlushToZero;
import namx.dsp.dynamics;
import namx.dsp.equalizer;
import namx.dsp.modulation;
import namx.dsp.phaser;
import namx.dsp.wah;
import namx.dsp.drive;
import namx.dsp.delay;
import namx.dsp.reverb;
import namx.dsp.transpose;
import namx.dsp.cabinet;
import namx.dsp.amplifier;
import namx.dsp.tuner;
import namx.dsp.metronome;
import namx.dsp.limiter;
import namx.dsp.publication;
import std.math : exp, pow, abs, isFinite;
import std.algorithm : max;
import core.atomic : atomicLoad, atomicStore, atomicExchange, atomicOp;
import core.time : MonoTime;

enum Effect
{
    tuner,
    transpose,
    gate,
    comp,
    wah,
    flanger,
    phaser,
    drive,
    nam,
    volume,
    eq,
    chorus,
    tremolo,
    delay,
    reverb,
    ir
}

enum effectIds = [
    "tuner", "transpose", "gate", "comp", "wah", "flanger", "phaser", "drive", "nam", "volume",
    "eq", "chorus", "tremolo", "delay", "reverb", "ir"
];
struct EngineSettings
{
    Effect[effectIds.length] order = [
        Effect.tuner, Effect.transpose, Effect.gate, Effect.comp, Effect.wah, Effect.flanger,
        Effect.phaser, Effect.drive, Effect.nam, Effect.volume, Effect.eq, Effect.chorus,
        Effect.tremolo, Effect.delay, Effect.reverb, Effect.ir
    ];
    bool tunerEnabled = false;
    bool tunerMute = true;
    bool limiterEnabled = false;
    bool chorusStereo = false;
    bool flangerStereo = false;
    bool phaserStereo = false;
    bool tremoloStereo = false;
    float inputDb = 0;
    float outputDb = 0;
    TransposeParameters transpose;
    GateParameters gate;
    CompressorParameters comp;
    WahParameters wah;
    FlangerParameters flanger;
    PhaserParameters phaser;
    DriveParameters drive;
    AmplifierParameters nam;
    VolumeParameters volume;
    EqualizerParameters eq = EqualizerParameters(true);
    ChorusParameters chorus;
    TremoloParameters tremolo;
    DelayParameters delay = DelayParameters(false, true);
    ReverbParameters reverb;
    CabinetParameters ir = CabinetParameters(true);
    MetronomeParameters metronome;
}
// Entire settings snapshots are published at block boundaries. Processor state never
// leaves the audio thread. prepare/dispose require the device stream to be stopped.
final class AudioEngine
{
    Tuner tuner;
    Amplifier amplifier;
    Cabinet cabinet;
    private Transpose transpose;
    private NoiseGate gate;
    private Compressor comp;
    private Wah wah;
    private Flanger flanger;
    private Phaser phaser;
    private Drive drive;
    private Volume volume;
    private Equalizer eq;
    private Chorus chorus;
    private Tremolo tremolo;
    private Delay delay;
    private Reverb reverb;
    private Metronome metronome;
    private OutputLimiter limiter;
    private Publication!EngineSettings settings;
    private float[] workL;
    private float[] workR;
    private enum gainGlideSeconds = 0.020f;
    private float inputGain = 1;
    private float outputGain = 1;
    private float smoothing = 0;
    private double rate = 0;
    private shared float inputPeak = 0;
    private shared float outputPeakL = 0;
    private shared float outputPeakR = 0;
    private shared float loadPeak = 0;
    private shared uint nonfinite = 0;
    private shared float gateReduction = 0;
    private shared float compReduction = 0;
    private shared float limiterReduction = 0;
    private shared double[4] latencies = 0;
    private shared int beatNow = -1;
    private shared bool countingNow = false;
    private bool resetPending = false;
    this() {
        tuner = new Tuner;
        amplifier = new Amplifier;
        settings = new Publication!EngineSettings;
        settings.publish(new EngineSettings);
    }

    void publish(EngineSettings value) {
        import std.exception : enforce;
        validateFinite(value);
        enforce(value.gate.attackMs > 0 && value.gate.releaseMs > 0);
        enforce(value.comp.attackMs > 0 && value.comp.releaseMs > 0 && value.comp.ratio >= 1);
        enforce(cast(uint) value.reverb.type <= 2 && cast(uint) value.chorus.mode <= 3);
        enforce(value.chorus.rateHz >= 0 && value.chorus.rateHz < minimumSampleRateHz);
        enforce(value.flanger.rateHz >= 0 && value.flanger.rateHz < minimumSampleRateHz);
        enforce(value.phaser.rateHz >= 0 && value.phaser.rateHz < minimumSampleRateHz);
        enforce(value.tremolo.rateHz >= 0 && value.tremolo.rateHz < minimumSampleRateHz);
        enforce(abs(value.flanger.feedbackPercent) < 100);
        bool[16] seen;
        foreach (id; value.order) {
            enforce(cast(size_t) id < 16 && !seen[id], "Order must be a permutation");
            seen[id] = true;
        }
        auto next = new EngineSettings;
        *next = value;
        settings.publish(next);
    }
    // Sanitize preset IDs: ignore unknown/duplicate IDs, restore missing defaults.
    static Effect[effectIds.length] orderFromIds(const(string)[] ids) {
        import std.algorithm : canFind;
        Effect[] order;
        foreach (id; ids) {
            foreach (i, known; effectIds) {
                if (id == known && !order.canFind(cast(Effect) i)) {
                    order ~= cast(Effect) i;
                }
            }
        }
        foreach (i; 0 .. 16) {
            if (!order.canFind(cast(Effect) i)) {
                const at = i < order.length ? i : order.length;
                order = order[0 .. at] ~cast(Effect) i ~order[at .. $];
            }
        }
        Effect[16] result;
        result[] = order[];
        return result;
    }

    void prepare(double sampleRate, size_t maximum) {
        assert(isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
               sampleRate <= maximumSampleRateHz && maximum > 0);
        if (rate != sampleRate) {
            tuner.prepare(sampleRate);
            transpose.prepare(sampleRate);
            gate.prepare(sampleRate);
            comp.prepare(sampleRate);
            wah.prepare(sampleRate);
            flanger.prepare(sampleRate);
            phaser.prepare(sampleRate);
            drive.prepare(sampleRate);
            volume.prepare(sampleRate);
            eq.prepare(sampleRate);
            chorus.prepare(sampleRate);
            tremolo.prepare(sampleRate);
            delay.prepare(sampleRate);
            reverb.prepare(sampleRate);
            cabinet.prepare(sampleRate);
            metronome.prepare(sampleRate);
            limiter.prepare(sampleRate);
            smoothing = exp(-1.0f / (gainGlideSeconds * cast(float) sampleRate));
            rate = sampleRate;
        }
        if (maximum > workL.length) {
            workL = new float[maximum];
            workR = new float[maximum];
        }
        amplifier.prepare(sampleRate, workL.length);
    }

    void reclaim(bool stopped = false) {
        settings.reclaim(stopped);
        amplifier.reclaim(stopped);
        cabinet.reclaim(stopped);
    }

    void dispose() {
        amplifier.dispose();
        cabinet.dispose();
        drive.dispose();
        delay.dispose();
        reverb.dispose();
        settings.dispose();
    }

    float takeGateReduction() nothrow @nogc {
        return atomicExchange(&gateReduction, 0.0f);
    }

    float takeCompressorReduction() nothrow @nogc {
        return atomicExchange(&compReduction, 0.0f);
    }

    float takeLimiterReduction() nothrow @nogc {
        return atomicExchange(&limiterReduction, 0.0f);
    }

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

    LatencySource[] processingLatency() {
        enum names = [ "Transpose", "Overdrive", "Amplifier resampling", "Output limiter" ];
        LatencySource[] result;
        foreach (i; 0 .. 4) {
            const value = atomicLoad(latencies[i]);
            if (value > 0) {
                result ~= LatencySource(names[i], value);
            }
        }
        return result;
    }

    float takeInputPeak() nothrow @nogc {
        return atomicExchange(&inputPeak, 0.0f);
    }

    float takeOutputPeak(bool right = false) nothrow @nogc {
        return right ? atomicExchange(&outputPeakR, 0.0f) : atomicExchange(&outputPeakL, 0.0f);
    }

    float takeLoadPeak() nothrow @nogc {
        return atomicExchange(&loadPeak, 0.0f);
    }

    uint takeNonfiniteBlocks() nothrow @nogc {
        return atomicExchange(&nonfinite, 0u);
    }

    private static void peak(ref shared float meter, float value) nothrow @nogc {
        import core.atomic : cas;
        float previous = atomicLoad(meter);
        while (value > previous && !cas(&meter, previous, value)) {
            previous = atomicLoad(meter);
        }
    }

    private void reset(Effect effect, ref const EngineSettings parameters) nothrow
        @nogc {
        final switch (effect) {
            case Effect.tuner:
                tuner.reset();
                break;
            case Effect.transpose:
                transpose.reset();
                break;
            case Effect.gate:
                gate.reset();
                break;
            case Effect.comp:
                comp.reset();
                break;
            case Effect.wah:
                wah.reset();
                break;
            case Effect.flanger:
                flanger.reset();
                break;
            case Effect.phaser:
                phaser.reset();
                break;
            case Effect.drive:
                drive.reset();
                break;
            case Effect.nam:
                amplifier.reset();
                break;
            case Effect.volume:
                volume.reset(parameters.volume);
                break;
            case Effect.eq:
                eq.reset();
                break;
            case Effect.chorus:
                chorus.reset();
                break;
            case Effect.tremolo:
                tremolo.reset();
                break;
            case Effect.delay:
                delay.reset();
                break;
            case Effect.reverb:
                reverb.reset();
                break;
            case Effect.ir:
                cabinet.reset();
                break;
        }
    }

    private static Routing routing(bool stereo, bool expand) nothrow @nogc {
        return stereo ? Routing.stereo : expand ? Routing.autoPan : Routing.mono;
    }

    private bool processEffect(Effect effect, float[] left, float[] right, bool stereo,
        ref const EngineSettings parameters) nothrow @nogc {
        final switch (effect) {
            case Effect.tuner:
                tuner.process(left, right, stereo, parameters.tunerEnabled, parameters.tunerMute);
                break;
            case Effect.transpose:
                transpose.process(left, right, stereo, parameters.transpose);
                break;
            case Effect.gate:
                gate.process(left, right, stereo, parameters.gate);
                break;
            case Effect.comp:
                comp.process(left, right, stereo, parameters.comp);
                break;
            case Effect.wah:
                wah.process(left, right, stereo, parameters.wah);
                break;
            case Effect.drive:
                drive.process(left, right, stereo, parameters.drive);
                break;
            case Effect.nam:
                amplifier.process(left, right, stereo, parameters.nam);
                break;
            case Effect.volume:
                volume.process(left, right, stereo, parameters.volume);
                break;
            case Effect.eq:
                eq.process(left, right, stereo, parameters.eq);
                break;
            case Effect.ir:
                stereo = cabinet.process(left, right, stereo, parameters.ir);
                break;
            case Effect.flanger:
                flanger.process(left, right, routing(stereo, parameters.flangerStereo),
                                parameters.flanger);
                stereo |= parameters.flanger.enabled && parameters.flangerStereo;
                break;
            case Effect.phaser:
                phaser.process(left, right, routing(stereo, parameters.phaserStereo),
                               parameters.phaser);
                stereo |= parameters.phaser.enabled && parameters.phaserStereo;
                break;
            case Effect.chorus:
                chorus.process(left, right, routing(stereo, parameters.chorusStereo),
                               parameters.chorus);
                stereo |= parameters.chorus.enabled && parameters.chorusStereo;
                break;
            case Effect.tremolo:
                tremolo.process(left, right, routing(stereo, parameters.tremoloStereo),
                                parameters.tremolo);
                stereo |= parameters.tremolo.enabled && parameters.tremoloStereo;
                break;
            case Effect.delay:
                delay.process(left, right, routing(stereo, parameters.delay.stereoMode),
                              parameters.delay);
                stereo |= parameters.delay.enabled && parameters.delay.stereoMode;
                break;
            case Effect.reverb:
                reverb.process(left, right, routing(stereo, true), parameters.reverb);
                stereo |= parameters.reverb.enabled;
                break;
        }
        return stereo;
    }

    void process(const(float)[] input, float[] left, float[] right) nothrow @nogc {
        scope(exit) {
            settings.endBlock();
        }
        assert(input.length == left.length && left.length == right.length);
        enableFlushToZero();
        const start = MonoTime.currTime;
        if (rate <= 0 || input.length > workL.length) {
            left[] = 0;
            right[] = 0;
            return;
        }
        auto parameters = settings.acquire();
        auto l = workL[0 .. input.length];
        auto r = workR[0 .. input.length];
        const targetIn = pow(10.0f, parameters.inputDb / 20);
        const targetOut = pow(10.0f, parameters.outputDb / 20);
        float inPeak = 0;
        foreach (i, sample; input) {
            inputGain = smoothing * inputGain + (1 - smoothing) * targetIn;
            l[i] = r[i] = sample * inputGain;
            inPeak = max(inPeak, abs(l[i]));
        }
        peak(inputPeak, inPeak);
        bool stereo = false;
        foreach (index, effect; parameters.order) {
            if (resetPending || (haveOrder && lastOrder[index] != effect)) {
                reset(effect, *parameters);
            }
            stereo = processEffect(effect, l, r, stereo, *parameters);
        }
        // Copy order, not a retired settings pointer, for the next block.
        lastOrder = parameters.order;
        haveOrder = true;
        resetPending = false;
        float peakL = 0;
        float peakR = 0;
        bool invalid = false;
        foreach (i; 0 .. input.length) {
            outputGain = smoothing * outputGain + (1 - smoothing) * targetOut;
            left[i] = l[i] * outputGain;
            right[i] = r[i] * outputGain;
            if (!isFinite(left[i])) {
                left[i] = 0;
                invalid = true;
            }
            if (!isFinite(right[i])) {
                right[i] = 0;
                invalid = true;
            }
            peakL = max(peakL, abs(left[i]));
            peakR = max(peakR, abs(right[i]));
        }
        peak(outputPeakL, peakL);
        peak(outputPeakR, peakR);
        if (invalid) {
            resetPending = true;
            atomicOp!"+="(nonfinite, 1u);
        }
        metronome.process(left, right, parameters.metronome);
        limiter.process(left, right, parameters.limiterEnabled);
        peak(gateReduction, gate.takeReductionDb());
        peak(compReduction, comp.takeReductionDb());
        peak(limiterReduction, limiter.takeReductionDb());
        atomicStore(beatNow, metronome.currentBeat);
        atomicStore(countingNow, metronome.counting);
        atomicStore(latencies[0], transpose.latencyMs(parameters.transpose));
        atomicStore(latencies[1], drive.latencyMs(parameters.drive.enabled));
        atomicStore(latencies[2], parameters.nam.enabled ? amplifier.latencyMs() : 0.0);
        atomicStore(latencies[3], limiter.latencyMs(parameters.limiterEnabled));
        if (input.length) {
            peak(loadPeak, cast(float)((MonoTime.currTime - start).total!"nsecs" * 1e-9 * rate /
                                       input.length));
        }
    }

    private Effect[effectIds.length] lastOrder;
    private bool haveOrder = false;
}

private void validateFinite(T)(const T value) {
    import std.traits : isFloatingPoint, isStaticArray, FieldNameTuple;
    import std.exception : enforce;
    static if (isFloatingPoint!T) {
        enforce(isFinite(value), "Nonfinite DSP parameter");
    }
    else static if (isStaticArray!T) {
        foreach (element; value) {
            validateFinite(element);
        }
    }
    else static if (is(T == struct)) {
        static foreach (name; FieldNameTuple!T) {
            validateFinite(__traits(getMember, value, name));
        }
    }
}
