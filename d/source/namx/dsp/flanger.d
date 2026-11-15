module namx.dsp.flanger;

import namx.dsp.core : DelayLine, RightChannel, Routing, dbToGain, referenceDbfs, stepForCorner,
    stepForTime;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog, knobPosition;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import namx.dsp.math : pow;
import std.algorithm : clamp, max;
import std.math : abs, isFinite;

/// The Flanger: a model of a Boss BF-3 Flanger, its Standard and Ultra modes, fitted to
/// captures of a real one (captures/boss/bf-3/README.md, Bf3Flanger.h). Digital:
///
///     Standard  w    = tone( line(t − d(t)) )           read before the push
///               line = x + r(Feedback) · w              this sample's wet feeds the loop
///               out  = clip( dry · x + wet · w )
///     Ultra     two of Standard's stages in series, the first at d/2, the second at d, each
///               with its own loop at 0.755 of Standard's gain; one clip on the output
///     d(t)  = floor + swing(Depth) · s(t)^p(Depth)      (after the dry; p 2.45 to 2.62)
///     floor = (1 − b(Depth)) · Manual + b(Depth) · 0.33 ms
///     s(t)  = a 0–1 triangle at the Rate, through a one-pole low-pass at 1.655 Hz
///
/// On guitar with the delay standing still (the focused session, 2026-11-10) Standard's whole
/// output cancels against the pedal's to −32 … −35 dB, Ultra's to −23 … −26. Ultra's two
/// stages in series are the four evenly spaced, nearly equal copies the study saw (the dry,
/// d/2, d, 3d/2), the last through the tone twice. The pedal delays its dry by 0.55 ms
/// (converter latency); here the dry is undelayed and the delays are the pedal's dry-to-wet
/// spacings. Fitted at 48 kHz only (the same frequencies and Qs at other rates shift the top
/// octave).
///
/// The knobs are plain curves over the pedal's range, not its knobs' positions: Manual is the
/// flanged copy's delay with Depth at 0; Depth is linear in the swing, the floor's blend
/// following along the pedal's path; Feedback is the pedal's Res as Standard's gain per pass.
///
/// Stereo is the pedal's two outputs: the same flanger on each side (a line and a loop
/// each), the right side's sweep an eighth of a cycle ahead. A stereo input runs the mono
/// pedal on each channel, with one LFO.
enum FlangerMode : ubyte
{
    standard = 1, // preset values (flanger/type); 0 was NAM-X's own flanger
    ultra = 2,
}

struct FlangerParameters
{
    bool enabled = false;
    /// The Stereo switch: the pedal's two outputs.
    bool stereo = false;
    FlangerMode mode = FlangerMode.standard;
    /// The pedal's Rate at 7:00 and 5:00.
    @Knob("Rate", 0.0553, 10, "Hz", Taper.logarithmic) float rateHz = 0.3;
    /// Linear in the swing; the default is the pedal's 12:00.
    @Knob("Depth", 0, 100, "%") float depthPercent = 34;
    /// The gain per pass round the loop (Ultra's two: 0.755 of it); the top is the pedal's
    /// Res fully clockwise.
    @Knob("Feedback", 0, 89, "%") float feedbackPercent = 0;
    /// The flanged copy's delay with Depth at 0: the pedal's Manual from 5:00 to 7:00.
    @Knob("Manual", pedalManualMs[$ - 1], pedalManualMs[0], "ms", Taper.logarithmic)
    float manualMs = pedalManualMs[0];
}

/// The clip, 0.55 dB over the guitar's peak in the study's rig.
private enum ceilingDb = 0.55f; // re referenceDbfs, on the summed output

/// The wet's tone, re 1 kHz and then toneDb (on every pass round the loop too): three biquads
/// fitted to the complex response, so the dry/wet sum is right in the bass too.
private static immutable FilterSection[3] wetTone = [
    FilterSection(FilterKind.highPass, 148.322387f, 0.544603f),
    FilterSection(FilterKind.lowPass, 7899.7738f, 0.405237f),
    FilterSection(FilterKind.lowPass, 9995.4989f, 1.013955f),
];

/// Fitted scalars (kept out of compile-time arithmetic, which rounds differently).
private struct Fit
{
    float toneDb; // the tone's level at 1 kHz
    /// The tone's own delay, part of every measured spacing: taken off the delays so the
    /// dry-to-wet spacing stays the pedal's.
    float toneDelayMs;
    /// Levels at 1 kHz re bypass.
    float standardDryDb;
    float standardWetDb;
    /// Each of Ultra's two stages (the whole dry −1.0 dB re bypass).
    float ultraStageDryDb;
    float ultraStageWetDb;
    /// What Ultra's d/2 stage reads short of half of d.
    float ultraHalfShortMs;
    /// Ultra's loops' gain re Standard's.
    float ultraFeedbackScale;
    /// The corner of the one-pole that smooths the triangle: the cycle's shape, fitted to a
    /// probe tone's phase (the focused session; four Rates at Depth 5:00 with one law: 46 µs
    /// rms on swings of 1.6 to 13.7 ms).
    float smoothingHz;
}

private static immutable Fit fit = {
    toneDb: -0.24726f,
    toneDelayMs: 0.052985f,
    standardDryDb: -0.13f,
    standardWetDb: 1.45f,
    ultraStageDryDb: -0.50f,
    ultraStageWetDb: -0.56f,
    ultraHalfShortMs: 0.006f,
    ultraFeedbackScale: 0.755f,
    smoothingHz: 1.655f,
};

/// The pedal's Manual knob (at `clockPositions`): the delay after the dry at Depth minimum
/// (ms; log interpolation).
private static immutable float[5] pedalManualMs = [14.673f, 9.065f, 2.005f, 0.701f, 0.447f];

/// The pedal's Depth knob: how far the floor moves from Manual's delay toward lowMs, the
/// swing (as at a slow Rate; the smoothing takes some off as Rate rises) and the power the
/// smoothed triangle is raised to.
private enum lowMs = 0.33f;
private static immutable float[5] blend = [0.0f, 0.368f, 0.657f, 0.882f, 0.984f];
private static immutable float[5] swingMs = [0.0f, 1.102f, 4.867f, 10.655f, 14.406f];
private static immutable float[5] power = [2.45f, 2.45f, 2.45f, 2.55f, 2.62f];


/// Stereo: the right side's sweep this share of a cycle ahead of the left's.
private enum double stereoLead = 0.125;

/// The pedal's Res knob: Standard's gain per pass round the loop at 1 kHz.
private static immutable float[5] standardRes = [0.0f, 0.146f, 0.394f, 0.668f, 0.890f];

/// The longest delay a line holds: the longest sweep, with room.
private enum maximumDelayMs = 16.0f + 2.0f;

/// Knob changes glide over ~20 ms.
private enum glideSeconds = 0.02;

/// The sweep's floor and swing (ms after the dry, the tone's delay taken off) and its power
/// for a setting.
private struct Sweep
{
    float floorMs = 0;
    float swingMs = 0;
    float power = 2.5f;

    /// From positions on the pedal's Manual and Depth knobs.
    this(float manualPosition, float depthPosition) @safe pure nothrow @nogc {
        const b = knobMap(clockPositions, blend, depthPosition);
        floorMs = (1.0f - b) * knobMapLog(clockPositions, pedalManualMs, manualPosition) + b * lowMs -
                  fit.toneDelayMs;
        swingMs = knobMap(clockPositions, .swingMs, depthPosition);
        power = knobMap(clockPositions, .power, depthPosition);
    }
}

/// The LFO: a triangle, one-pole smoothed, to the sweep's power. The phase is a double: a
/// float's steps near 1 are 6e-8, 5 % of the slowest sweep's increment per sample.
private struct Lfo
{
    double phase = 0;
    float smoothed = 0;

    /// The sweep's position (0–1) now, then a step on.
    float next(double phaseStep, float smoothing, float power) @safe pure nothrow @nogc {
        const triangle = 1.0f - abs(2.0f * cast(float) phase - 1.0f);
        smoothed += smoothing * (triangle - smoothed);
        phase += phaseStep;
        if (phase >= 1.0) {
            phase -= 1.0;
        }
        return pow(clamp(smoothed, 0.0f, 1.0f), power);
    }
}

@Id("flanger")
struct Flanger
{
    alias Parameters = FlangerParameters;
    enum stereoOutput = StereoOutput.switchable;

    /// One flanger stage: a line with its loop, and the tone on what is read from it.
    private struct Stage
    {
        private float[] storage;
        DelayLine line;
        BiquadChainState!3 tone;

        void prepare(size_t length) @safe nothrow {
            storage = new float[length];
            line = DelayLine(storage);
        }
    }

    private struct Channel
    {
        Stage output; // the stage at d
        Stage half; // Ultra's stage at d/2

        void reset() @safe nothrow @nogc {
            output.line.clear();
            half.line.clear();
            rest();
        }

        /// The filters from rest; the lines keep their samples.
        void rest() @safe nothrow @nogc {
            output.tone = output.tone.init;
            half.tone = half.tone.init;
        }

        void copyFrom(ref const Channel left) @safe nothrow @nogc {
            output.line.copyFrom(left.output.line);
            half.line.copyFrom(left.half.line);
            output.tone = left.output.tone;
            half.tone = left.half.tone;
        }
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        Sweep target;
        float fs = 48_000;
        double phaseStep = 0;
        float ceiling = 1;
        float dry = 1;
        float wet = 1;
        float feedback = 0; // the loop's gain per pass (each of Ultra's two)
        float halfTrim = 0; // samples: what Ultra's d/2 stage reads short of half of d
        bool ultra = false;
    }

    private double sampleRate = 0;
    private BiquadChain!3 tone; // the wet's tone, its level included
    private float smoothing = 0;
    private float glide = 0;
    private Lfo lfo;
    private Lfo rightLfo; // an expanded block's right side: stereoLead ahead of `lfo`
    private Sweep sweep; // gliding toward the knobs
    private bool sweepAtKnobs = true; // after a reset or a new mode: start at the knobs' sweep
    private FlangerMode mode = FlangerMode.standard;
    private Channel[2] channels;
    private RightChannel!() rightChannel;
    /// The right side hasn't run (mono blocks) / its LFO hasn't (anything but an expanded
    /// block): the next expanded block starts them from the left's.
    private bool rightStale = false;
    private bool rightLfoStale = true;

    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        const length = cast(size_t)(maximumDelayMs * rate / 1000.0) + 4;
        foreach (ref channel; channels) {
            channel.output.prepare(length);
            channel.half.prepare(length);
        }
        tone.design(wetTone[], rate);
        tone.gain *= dbToGain(fit.toneDb);
        smoothing = stepForCorner(fit.smoothingHz, rate);
        glide = stepForTime(glideSeconds, rate);
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref channel; channels) {
            channel.reset();
        }
        rightChannel.reset();
        lfo = Lfo.init;
        rightLfo = Lfo.init;
        rightStale = false;
        rightLfoStale = true;
        sweepAtKnobs = true;
    }

    void process(float[] left, float[] right, Routing routing, in FlangerParameters parameters)
        @safe nothrow @nogc
    in (left.length == right.length && sampleRate > 0) {
        if (!parameters.enabled) {
            return;
        }
        if (rightChannel.needsSync(routing)) {
            channels[1].copyFrom(channels[0]);
        }
        const block = configure(parameters);
        final switch (routing) {
            case Routing.mono:
                rightStale = true;
                rightLfoStale = true;
                foreach (i, ref sample; left) {
                    sample = pedal(channels[0], sample, nextDelayMs(block), block);
                    right[i] = sample;
                }
                break;
            case Routing.stereo:
                // The mono pedal on each channel, one LFO.
                rightStale = false;
                rightLfoStale = true;
                foreach (i, ref sample; left) {
                    const delayMs = nextDelayMs(block);
                    sample = pedal(channels[0], sample, delayMs, block);
                    right[i] = pedal(channels[1], right[i], delayMs, block);
                }
                break;
            case Routing.expand:
                if (rightStale) {
                    channels[1].copyFrom(channels[0]);
                    rightStale = false;
                }
                if (rightLfoStale) {
                    // It settles on its own sweep within a tenth of a second.
                    rightLfo.smoothed = lfo.smoothed;
                    rightLfoStale = false;
                }
                rightLfo.phase = lfo.phase + stereoLead;
                if (rightLfo.phase >= 1.0) {
                    rightLfo.phase -= 1.0;
                }
                foreach (i, ref sample; left) {
                    const x = sample;
                    const leftMs = nextDelayMs(block);
                    const rightMs = sweep.floorMs +
                                    sweep.swingMs *
                                    rightLfo.next(block.phaseStep, smoothing, sweep.power);
                    sample = pedal(channels[0], x, leftMs, block);
                    right[i] = pedal(channels[1], x, rightMs, block);
                }
                break;
        }
    }

    private Block configure(in FlangerParameters parameters) @safe nothrow @nogc {
        if (parameters.mode != mode) {
            // A new mode starts from rest: its filters and LFO, the sweep at the knobs.
            mode = parameters.mode;
            foreach (ref channel; channels) {
                channel.rest();
            }
            lfo = Lfo.init;
            rightLfoStale = true;
            sweepAtKnobs = true;
        }
        Block block;
        block.fs = cast(float) sampleRate;
        // The knobs as positions on the pedal's own.
        const manual = knobPosition!true(clockPositions, pedalManualMs, parameters.manualMs);
        const depth = knobPosition(clockPositions, swingMs,
            clamp(parameters.depthPercent, 0.0f, 100.0f) / 100.0f * swingMs[$ - 1]);
        const res = knobPosition(clockPositions, standardRes,
            max(parameters.feedbackPercent, 0.0f) / 100.0f);
        block.ultra = mode == FlangerMode.ultra;
        block.target = Sweep(manual, depth);
        block.phaseStep = cast(double) parameters.rateHz / sampleRate;
        block.ceiling = dbToGain(referenceDbfs + ceilingDb);
        const standardFeedback = knobMap(clockPositions, standardRes, res);
        if (block.ultra) {
            block.dry = dbToGain(fit.ultraStageDryDb);
            block.wet = dbToGain(fit.ultraStageWetDb);
            block.feedback = fit.ultraFeedbackScale * standardFeedback;
            // The sweep's delay has the tone's own delay taken off once; half of it is short
            // of the d/2 stage's read by half of that.
            block.halfTrim = (0.5f * fit.toneDelayMs + fit.ultraHalfShortMs) * block.fs / 1000.0f;
        } else {
            block.dry = dbToGain(fit.standardDryDb);
            block.wet = dbToGain(fit.standardWetDb);
            block.feedback = standardFeedback;
        }
        if (sweepAtKnobs) {
            sweep = block.target;
            sweepAtKnobs = false;
        }
        return block;
    }

    /// This sample's delay (ms): the sweep glides toward the knobs, the LFO steps.
    private float nextDelayMs(ref const Block block) @safe nothrow @nogc {
        sweep.floorMs += glide * (block.target.floorMs - sweep.floorMs);
        sweep.swingMs += glide * (block.target.swingMs - sweep.swingMs);
        sweep.power = block.target.power;
        return sweep.floorMs + sweep.swingMs * lfo.next(block.phaseStep, smoothing, sweep.power);
    }

    /// One stage: the wet read `d` samples back, and the dry. This sample's wet feeds the
    /// loop: read before the push, so d − 1 behind the newest is d behind x (d is over 5
    /// samples, no instant loop).
    private float flange(ref Stage stage, float x, float d, ref const Block block) const
        @safe nothrow @nogc {
        const wet = stage.tone.process(stage.line.interpolate(d - 1.0f), tone);
        stage.line.push(x + block.feedback * wet);
        return block.dry * x + block.wet * wet;
    }

    /// The mono pedal on one channel.
    private float pedal(ref Channel channel, float x, float delayMs, ref const Block block) const
        @safe nothrow @nogc {
        const d = delayMs * block.fs / 1000.0f;
        if (block.ultra) {
            // Two flangers in series: at d/2, then at d.
            x = flange(channel.half, x, 0.5f * d - block.halfTrim, block);
        }
        return clamp(flange(channel.output, x, d, block), -block.ceiling, block.ceiling);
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
        feedbackPercent: 85,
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

@safe unittest {
    // In stereo the two sides differ: the right sweep runs an eighth of a cycle ahead.
    Flanger flanger;
    flanger.prepare(48_000);
    FlangerParameters parameters = {enabled: true, stereo: true, rateHz: 5, depthPercent: 80};
    float[4800] left = void, right = 0;
    foreach (i, ref x; left) {
        x = (i % 70) / 70.0f - 0.5f;
    }
    flanger.process(left[], right[], Routing.expand, parameters);
    assert(left != right);
}
