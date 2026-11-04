module namx.dsp.flanger;

import namx.dsp.core : DelayLine, RightChannel, Routing, dbToGain;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import std.algorithm : clamp;
import std.math : abs, exp, pow, PI, isFinite;

/// The Flanger: a model of a Boss BF-3 Flanger, its Standard and Ultra modes, fitted to
/// captures of a real one (2026-10-27; captures/boss/bf-3/README.md, Bf3Flanger.h). Digital:
///
///     Standard  line = x + r(Res) · y               y = Tone( line(t − d(t)) )
///               out  = clip( dry · x + wet · y )
///     Ultra     v    = x + ρ(Res) · Tone( v(t − d) )          the loop re-enters before
///               out  = clip( dry · v + Tone( Σ G_k · c_k(Res) · v(t − k·d/2) ) ), k = 1..3
///     d(t)  = floor + swing(Depth) · s(t)^2.5        (after the dry)
///     floor = (1 − b(Depth)) · m(Manual) + b(Depth) · 0.33 ms
///     s(t)  = a 0–1 triangle at the Rate, through a one-pole low-pass at 1.53 Hz
///
/// Ultra is four evenly spaced copies — the dry and taps at d/2, d, 3d/2 — with Standard's
/// sweep on the middle one; its Res wiring is the study's best reading. Standard (refit) is
/// the 2026-10-30 research candidate: a 3-biquad wet tone fitted to the complex response,
/// its own delay compensation, and the loop fed from this sample's wet:
///
///     w = RefitTone( line(t − d) )      read before the push
///     line = x + r(Res) · w
///
/// The pedal is mono: a stereo input runs it on each channel, with one LFO.
enum FlangerMode : ubyte
{
    standard = 1, // preset values (flanger/type); 0 was NAM-X's own flanger
    ultra = 2,
    standardRefit = 3,
}

struct FlangerParameters
{
    bool enabled = false;
    FlangerMode mode = FlangerMode.standard;
    /// The pedal's Rate at 7:00 and 5:00.
    @Knob("Rate", 0.0553, 10, "Hz", Taper.logarithmic) float rateHz = 0.3;
    @Knob("Depth", 0, 100, "%") float depthPercent = 50;
    /// Res (the card's Feedback knob).
    @Knob("Feedback", 0, fullResPercent, "%") float resPercent = 0;
    /// Manual (the card's Range knob): 100 % = 7:00.
    @Knob("Range", 0, 100, "%") float manualPercent = 100;
}

/// A hard-played guitar's peak, as for the DD-8 and CE-5: an assumption — the clip sits
/// 0.55 dB over the guitar's peak in the study's rig.
private enum referenceDbfs = -6.0f;
private enum ceilingDb = 0.55f; // re referenceDbfs, on the summed output

/// The tone's own delay (phase slope at 300 Hz–5 kHz), part of every measured spacing:
/// taken off the delays so the dry-to-wet spacing stays the pedal's.
private enum toneDelayMs = 0.068f;

/// The wet's tone, re 1 kHz (within 0.12 dB rms, 100 Hz–16 kHz); also each pass round the
/// loop.
private static immutable FilterSection[4] wetTone = [
    FilterSection(FilterKind.highPass, 205.4f, 0.573f),
    FilterSection(FilterKind.highPass, 97.3f, 1.784f),
    FilterSection(FilterKind.lowPass, 6824.1f, 0.481f),
    FilterSection(FilterKind.lowPass, 18_401.4f, 0.817f),
];

/// The refit's wet tone, re 1 kHz and then refitToneDb (on every pass round the loop too),
/// and its own delay compensation (in place of toneDelayMs).
private static immutable FilterSection[3] refitTone = [
    FilterSection(FilterKind.highPass, 148.322387f, 0.544603f),
    FilterSection(FilterKind.lowPass, 7899.7738f, 0.405237f),
    FilterSection(FilterKind.lowPass, 9995.4989f, 1.013955f),
];
private enum refitToneDb = -0.24726f;
private enum refitDelayMs = 0.052985f;

/// Levels at 1 kHz re bypass.
private enum standardDryDb = -0.13f;
private enum standardWetDb = 1.45f;
private enum ultraDryDb = -1.00f;
private static immutable float[3] ultraTapDb = [-1.22f, -1.35f, -1.58f]; // at d/2, d, 3d/2

/// Manual: the delay after the dry at Depth minimum (ms; log interpolation).
private static immutable float[5] manualMs = [14.673f, 9.065f, 2.005f, 0.701f, 0.447f];

/// Depth: how far the floor moves from Manual's delay toward lowMs, and the swing (as at a
/// slow Rate; the smoothing takes some off as Rate rises).
private enum lowMs = 0.33f;
private static immutable float[5] blend = [0.0f, 0.368f, 0.657f, 0.882f, 0.984f];
private static immutable float[5] swingMs = [0.0f, 1.102f, 4.867f, 10.655f, 14.582f];

private enum smoothingHz = 1.53f;
private enum sweepPower = 2.5f;

/// Res: Standard's gain per pass round the loop at 1 kHz (−16.7, −8.1, −3.5, −1.4 dB).
private static immutable float[5] standardRes = [0.0f, 0.146f, 0.394f, 0.668f, 0.849f];
/// Ultra: the loop's gain (re the dry) and the second and third taps' levels, calibrated by
/// rendering this model against the pedal's echo levels at 1 kHz.
private static immutable float[5] ultraRes = [0.0f, 0.153f, 0.393f, 0.678f, 0.894f];
private static immutable float[5] ultraSecondTap = [1.0f, 0.91f, 0.80f, 0.74f, 0.76f];
private static immutable float[5] ultraThirdTap = [1.0f, 0.85f, 0.66f, 0.57f, 0.61f];

/// The longest delay any tap reads: 3/2 of the longest sweep, with room.
private enum maximumDelayMs = 1.5f * 16.0f + 2.0f;

/// Knob changes glide over ~20 ms.
private enum glideSeconds = 0.02;

/// The sweep's floor and swing (ms after the dry, the tone's delay taken off) for a setting.
private struct Sweep
{
    float floorMs = 0;
    float swingMs = 0;

    this(float manualFraction, float depthFraction, float toneDelay) @safe pure nothrow @nogc {
        const b = knobMap(clockPositions, blend, depthFraction);
        floorMs = (1.0f - b) * knobMapLog(clockPositions, manualMs, manualFraction) + b * lowMs -
                  toneDelay;
        swingMs = knobMap(clockPositions, .swingMs, depthFraction);
    }
}

/// The LFO: a triangle, one-pole smoothed, to sweepPower.
private struct Lfo
{
    float phase = 0;
    float smoothed = 0;

    /// The sweep's position (0–1) now, then a step on.
    float next(float phaseStep, float smoothing) @safe pure nothrow @nogc {
        const triangle = 1.0f - abs(2.0f * phase - 1.0f);
        smoothed += smoothing * (triangle - smoothed);
        phase += phaseStep;
        if (phase >= 1) {
            phase -= 1;
        }
        return pow(clamp(smoothed, 0.0f, 1.0f), sweepPower);
    }
}

/// The Feedback knob fully clockwise: the pedal's Res at 5:00.
private enum float fullResPercent = 99;

@Id("flanger")
struct Flanger
{
    alias Parameters = FlangerParameters;
    enum stereoOutput = StereoOutput.none;

    private struct Channel
    {
        BiquadChainState!4 outTone;
        BiquadChainState!4 loopTone;
        float feedback = 0; // the loop's last output
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        Sweep target;
        float fs = 48_000;
        float phaseStep = 0;
        float ceiling = 1;
        float dry = 1;
        float wet = 1; // Standard
        float res = 0; // Standard's per pass, Ultra's loop (re the dry)
        float[3] taps = 0; // Ultra's d/2, d, 3d/2 levels with Res's trim
        bool ultra = false;
        bool refit = false;
    }

    private double sampleRate = 0;
    private float[] leftStorage;
    private float[] rightStorage;
    private DelayLine[2] lines;
    private BiquadChain!4 tone;
    private BiquadChain!4 refitChain; // refitToneDb included
    private float smoothing = 0;
    private float glide = 0;
    private Lfo lfo;
    private Sweep sweep; // gliding toward the knobs
    private bool sweepAtKnobs = true; // after a reset or a new mode: start at the knobs' sweep
    private Channel[2] channels;
    private FlangerMode mode = FlangerMode.standard;
    private RightChannel right;

    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        const length = cast(size_t)(maximumDelayMs * rate / 1000.0) + 4;
        leftStorage = new float[length];
        rightStorage = new float[length];
        lines[0] = DelayLine(leftStorage);
        lines[1] = DelayLine(rightStorage);
        tone.design(wetTone[], rate);
        refitChain.design(refitTone[], rate);
        refitChain.gain *= dbToGain(refitToneDb);
        smoothing = cast(float)(1.0 - exp(-2.0 * PI * smoothingHz / rate));
        glide = cast(float)(1.0 - exp(-1.0 / (glideSeconds * rate)));
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref line; lines) {
            line.clear();
        }
        lfo = Lfo.init;
        channels[] = Channel.init;
        right.reset();
        sweepAtKnobs = true;
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in FlangerParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0)
    in (isFinite(parameters.rateHz) && parameters.rateHz >= 0) {
        if (!parameters.enabled) {
            return;
        }
        if (parameters.mode != mode) {
            // A new mode starts from rest: its loop, filters and LFO, the sweep at the knobs.
            mode = parameters.mode;
            channels[] = Channel.init;
            lfo = Lfo.init;
            sweepAtKnobs = true;
        }
        const block = settings(parameters);
        if (sweepAtKnobs) {
            sweep = block.target;
            sweepAtKnobs = false;
        }
        const route = routing == Routing.expand ? Routing.mono : routing; // no stereo out
        if (right.needsSync(route)) {
            lines[1].copyFrom(lines[0]);
            channels[1] = channels[0];
        }
        if (route == Routing.stereo) {
            foreach (i, ref sample; left) {
                const delayMs = nextDelayMs(block);
                sample = processSample(lines[0], channels[0], sample, delayMs, block);
                rightBuffer[i] = processSample(lines[1], channels[1], rightBuffer[i], delayMs, block);
            }
        } else {
            foreach (i, ref sample; left) {
                sample = processSample(lines[0], channels[0], sample, nextDelayMs(block), block);
                rightBuffer[i] = sample;
            }
        }
    }

    private Sweep targetSweep(float manualPercent, float depthPercent) const @safe pure nothrow
        @nogc {
        const manual = 1.0f - clamp(manualPercent, 0.0f, 100.0f) / 100.0f;
        const depth = clamp(depthPercent, 0.0f, 100.0f) / 100.0f;
        return Sweep(manual, depth, mode == FlangerMode.standardRefit ? refitDelayMs : toneDelayMs);
    }

    private Block settings(in FlangerParameters parameters) const @safe nothrow @nogc {
        Block block;
        block.fs = cast(float) sampleRate;
        const res = clamp(parameters.resPercent / fullResPercent,
                          0.0f, 1.0f);
        block.refit = mode == FlangerMode.standardRefit;
        block.target = targetSweep(parameters.manualPercent, parameters.depthPercent);
        block.phaseStep = parameters.rateHz / block.fs;
        block.ceiling = dbToGain(referenceDbfs + ceilingDb);
        block.ultra = mode == FlangerMode.ultra;
        if (block.ultra) {
            block.dry = dbToGain(ultraDryDb);
            const middle = dbToGain(ultraTapDb[1]);
            block.res = knobMap(clockPositions, ultraRes, res) * middle / block.dry;
            block.taps[0] = dbToGain(ultraTapDb[0]);
            block.taps[1] = middle * knobMap(clockPositions, ultraSecondTap, res);
            block.taps[2] = dbToGain(ultraTapDb[2]) * knobMap(clockPositions, ultraThirdTap, res);
        } else {
            block.dry = dbToGain(standardDryDb);
            block.wet = dbToGain(standardWetDb);
            block.res = knobMap(clockPositions, standardRes, res);
        }
        return block;
    }

    private float nextDelayMs(ref const Block block) @safe nothrow @nogc {
        sweep.floorMs += glide * (block.target.floorMs - sweep.floorMs);
        sweep.swingMs += glide * (block.target.swingMs - sweep.swingMs);
        return sweep.floorMs + sweep.swingMs * lfo.next(block.phaseStep, smoothing);
    }

    private float processSample(ref DelayLine line, ref Channel channel, float x, float delayMs,
        ref const Block block) @safe nothrow @nogc {
        const d = delayMs * block.fs / 1000.0f;
        if (block.refit) {
            // This sample's wet feeds the loop: read before the push, so d − 1 behind the
            // newest is d behind x (d is over 12 samples, no instant loop).
            const wet = channel.outTone.process(line.interpolate(d - 1.0f), refitChain);
            line.push(x + block.res * wet);
            return clamp(block.dry * x + block.wet * wet, -block.ceiling, block.ceiling);
        }
        const input = x + block.res * channel.feedback;
        line.push(input);
        float output;
        if (block.ultra) {
            // The dry and three taps, evenly spaced; the loop on the middle one, re-entering
            // ahead of the dry.
            const middle = line.interpolate(d);
            channel.feedback = channel.loopTone.process(middle, tone);
            const taps = block.taps[0] * line.interpolate(0.5f * d) + block.taps[1] * middle +
                         block.taps[2] * line.interpolate(1.5f * d);
            output = block.dry * input + channel.outTone.process(taps, tone);
        } else {
            channel.feedback = channel.outTone.process(line.interpolate(d), tone);
            output = block.dry * x + block.wet * channel.feedback;
        }
        return clamp(output, -block.ceiling, block.ceiling);
    }
}

@safe unittest {
    // Split blocks change nothing; the output never leaves the clip's ceiling.
    Flanger whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    FlangerParameters parameters = {
        enabled: true,
        mode: FlangerMode.ultra,
        rateHz: 2,
        resPercent: 95,
    };
    float[700] a = void, ar = 0, b = void, br = 0;
    foreach (i, ref x; a) {
        x = (i % 70) / 35.0f - 1.0f;
    }
    b[] = a[];
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 333], br[0 .. 333], Routing.mono, parameters);
    split.process(b[333 .. $], br[333 .. $], Routing.mono, parameters);
    assert(a == b && ar == br && a == ar);
    const ceiling = dbToGain(referenceDbfs + ceilingDb);
    foreach (x; a) {
        assert(abs(x) <= ceiling);
    }
}
