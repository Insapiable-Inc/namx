module namx.dsp.delay;

import namx.dsp.core : DelayLine, RightChannel, Routing, dbToGain, referenceDbfs,
    stepForCorner;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection, butterworthQ;
import namx.dsp.knobs : clockPositions, knobMap;
import namx.dsp.math : floatPi, exp, pow, sin;
import std.algorithm : clamp, min;
import std.math : abs, isFinite;
import std.traits : EnumMembers;

/// The DD-8's MODE knob, the modes NAM-X models. The values are the preset's (delay/type),
/// append only: 0 was NAM-X's own digital delay, removed 2026-11-03 for the DD-8 (a preset
/// with it loads as Standard).
enum DelayMode : ubyte
{
    standard = 1,
    analog,
    tape,
    warm,
    mod,
}

/// The Delay: models of a Boss DD-8 Digital Delay's Standard, Analog, Tape, Warm and Mod
/// modes, as voicings of one engine, fitted to captures of a real one (2026-10-26/27; the
/// study and its data are in captures/boss/dd-8/README.md — its "The four voicings side by
/// side" is the voicings below; Dd8Delay.h, DelayProcessor.h). Per line:
///
///     r    = cuts(loop chain(the line read at the delay time ± the voicing's modulation))
///     wet  = Level · out chain(r)                  Level: the DD-8's taper + repeat gain
///     line ← clip(input + Feedback · loop low-pass(r))
///     out  = dry + wet                             the dry path is untouched (analog)
///
/// The loop chain acts on every pass (Analog: a steep 2.8 kHz low-pass, each repeat
/// darker); the out chain only shapes what is heard (Standard's 10 kHz wall, Tape's band,
/// Warm's tilt); the loop low-pass is the small extra high cut per pass measured in
/// Standard. Only Standard's and Analog's filter placement was measured: Tape's band and
/// Warm's tilt sit on the output, where a boost can't build up over the repeats. The Low and
/// High Cut are NAM-X's, in the loop too, so each repeat is thinner and darker than the last.
///
/// The clip is before the line, as in the pedal (after the feedback sum, before Level):
/// fitted to the repeats' gain loss against the input level (0.1–0.2 dB); a static curve
/// can't also match the pedal's third harmonic, which it overstates by 3–6 dB.
///
/// Mono, one line at Time. In stereo (the `expand` routing) two independent echoes of the
/// mono input, left at Time and right at R Time. A stereo input runs a line per channel, the
/// right one at R Time only with the Stereo switch on.
struct DelayParameters
{
    bool enabled = false;
    /// The Stereo switch, on in the app: the engine routes a mono input as `expand`, and a
    /// stereo input's right line runs at R Time instead of Time.
    bool stereo = true;
    DelayMode mode = DelayMode.standard;
    /// The left (or only) line.
    @Knob("Time", minimumTimeMs, maximumTimeMs, "ms", Taper.logarithmic) float timeMs = 250;
    /// R Time: off Time by default, so stereo isn't mono.
    @Knob("R Time", minimumTimeMs, maximumTimeMs, "ms", Taper.logarithmic)
    float rightTimeMs = 375;
    /// 0–90 % = the pedal's 7:00–5:00.
    @Knob("Feedback", 0, fullFeedbackPercent, "%") float feedbackPercent = 40;
    /// The DD-8's Level (the card's Mix knob): the dry stays at unity.
    @Knob("Level", 0, 100, "%") float levelPercent = 30;
    /// In the loop: each repeat thinner (20 Hz = off) …
    @Knob("Low Cut", 20, 1000, "Hz", Taper.logarithmic) float lowCutHz = 20;
    /// … and darker (20 kHz = off).
    @Knob("High Cut", 1000, 20_000, "Hz", Taper.logarithmic) float highCutHz = 20_000;
}

/// The Time knobs' span.
private enum float minimumTimeMs = 20;
private enum float maximumTimeMs = 3000; /// ditto

/// The Feedback knob fully clockwise: the pedal's 5:00.
private enum float fullFeedbackPercent = 90;

/// A line holds the longest Time plus headroom for the voicings' modulation (Mod's ±0.62 ms
/// at most), and a few spare samples past the interpolated read.
private enum lineHeadroomMs = 100.0;
private enum lineMs = maximumTimeMs + lineHeadroomMs;
private enum lineSpareSamples = 4;

/// The read delay's glide toward a new Time (its time constant): a Time change bends the
/// repeats like tape instead of jumping the read position (a click). The pedal slides too
/// (the study's "Turning Time while playing").
private enum glideSeconds = 0.08f;

/// Where the knob maps were measured: 9:00, 12:00, 3:00 and 5:00. At 7:00 both Level and
/// Feedback are off.
private static immutable float[4] knobPositions = clockPositions[1 .. $];

/// Level at knobPositions, dB re 5:00: an audio taper, the same in every mode within ~1 dB.
private static immutable float[4] levelTaperDb = [-33.6f, -13.4f, -2.6f, 0.0f];

/// The most biquads in a voicing's chain.
private enum chainLength = 4;

private enum modeCount = DelayMode.max - DelayMode.min + 1;

private enum float twoPi = 2 * floatPi;

/// One mode's sound: the first repeat's level and clip, the Feedback map, the tone and the
/// modulation.
private struct Voicing
{
    float repeatDb = 0; // the first repeat over the dry, at Level 5:00
    float ceilingDb = 0; // the clip, re referenceDbfs
    float knee = 0; // 0: a hard clip; else the soft clip's n in x / (1 + |x/c|ⁿ)^(1/n)
    float[4] feedbackDb = 0; // each repeat against the one before, at 1 kHz, at knobPositions
    FilterSection[chainLength] loop; // on every pass
    FilterSection[chainLength] output; // on what is heard only
    float loopLowPassHz = 0; // first order, on the feedback path (0: none)
    float lfoHz = 0; // a sine on the delay time (Mod's LFO, Tape's wow)
    float lfoMs = 0; // its depth, ± ms
    float flutterHz = 0; // a second sine (Tape's flutter)
    float flutterMs = 0;
}

/// Standard's first repeat, re 1 kHz: flat to 4 kHz, −2.2 dB at 8 kHz, −28.9 dB at 16 kHz,
/// +1.9 dB at 63 Hz (within 0.07 dB per third octave). The chains were refitted 2026-10-29
/// (tools/capture/fit_voicings.py) when the study's dry reference was corrected.
private static immutable FilterSection[chainLength] standardTone = [
    FilterSection(FilterKind.lowPass, 13_461.9f, 0.300f),
    FilterSection(FilterKind.lowPass, 8461.5f, 1.311f),
    FilterSection(FilterKind.peak, 59.7f, 0.796f, 1.89f),
    FilterSection.init,
];

/// Standard's extra high cut per pass: −1.4 dB at 8 kHz (Tape, Warm and Mod share it).
private enum standardLoopLowPassHz = 13_000.0f;

private static immutable Voicing standard = {
    repeatDb: 4.46f,
    ceilingDb: -4.10f,
    feedbackDb: [-12.23f, -7.07f, -0.6f, 0.02f],
    output: standardTone,
    loopLowPassHz: standardLoopLowPassHz,
};

/// Analog's loop: a 6th-order Butterworth low-pass at 2.78 kHz — flat to 2 kHz, −19 dB at
/// 4 kHz, −55 dB at 8 kHz (measured −19 / −50). No peak above its 1 kHz gain, so it can sit
/// in the loop without a band running away at high Feedback.
private static immutable FilterSection[chainLength] analogLoop = [
    FilterSection(FilterKind.lowPass, 2780.0f, butterworthQ!6[0]),
    FilterSection(FilterKind.lowPass, 2780.0f, butterworthQ!6[1]),
    FilterSection(FilterKind.lowPass, 2780.0f, butterworthQ!6[2]),
    FilterSection.init,
];

/// Darker on every pass, repeats 1.6 dB hotter, a soft knee; Feedback 5:00 runs away slowly
/// (+0.4 dB per repeat), held by the clip.
private static immutable Voicing analog = {
    repeatDb: 6.03f,
    ceilingDb: -6.12f,
    knee: 26.9f,
    feedbackDb: [-12.0f, -7.9f, -1.40f, 0.4f],
    loop: analogLoop,
};

/// A ~150 Hz – 5 kHz band (−15 / −9.2 dB at 31.5 / 63 Hz, +1.4 dB at 250 Hz, −14.0 dB at
/// 8 kHz, −36.5 dB at 16 kHz; within 0.2 dB), wow (0.53 Hz, 1.65 cents rms) and flutter
/// (6.7 Hz, 0.48 cents rms) — as delay swings, 1.65 cents rms at 0.53 Hz is ±0.40 ms
/// (corrected 2026-10-29: the study's band rms read 22 % high). The measured 2.4 dB level
/// wobble is left out (its phase against the wow is unknown).
private static immutable Voicing tape = {
    repeatDb: 7.9f,
    ceilingDb: -7.75f,
    feedbackDb: [-10.8f, -6.65f, -0.04f, 0.003f],
    output: [
        FilterSection(FilterKind.highPass, 49.0f, 0.300f),
        FilterSection(FilterKind.lowPass, 13_737.2f, 0.976f),
        FilterSection(FilterKind.lowPass, 3746.2f, 0.900f),
        FilterSection(FilterKind.peak, 287.3f, 0.625f, 3.78f),
    ],
    loopLowPassHz: standardLoopLowPassHz,
    lfoHz: 0.53f,
    lfoMs: 0.405f,
    flutterHz: 6.7f,
    flutterMs: 0.0093f,
};

/// Standard with a warm tilt: +2.4–3.5 dB below 250 Hz, −2.1 dB at 4 kHz, −4.8 dB at 8 kHz,
/// −17.6 dB at 16 kHz (within 0.3 dB), 1.6 dB quieter, the clip 1.6 dB later.
private static immutable Voicing warm = {
    repeatDb: 2.85f,
    ceilingDb: -2.46f,
    feedbackDb: [-11.6f, -7.46f, -0.82f, 0.06f],
    output: [
        FilterSection(FilterKind.lowShelf, 649.4f, 0.389f, 4.62f),
        FilterSection(FilterKind.lowPass, 10_615.1f, 0.536f),
        FilterSection(FilterKind.lowPass, 20_503.9f, 0.396f),
        FilterSection.init,
    ],
    loopLowPassHz: standardLoopLowPassHz,
};

/// Standard plus a 1.51 Hz sine of ±0.62 ms on the delay (the same at every Time). Its tone
/// couldn't be measured (the LFO smears the sweeps): Standard's, as everything else matches
/// Standard.
private static immutable Voicing mod = {
    repeatDb: 4.47f,
    ceilingDb: -4.10f,
    feedbackDb: [-12.2f, -7.45f, -0.84f, 0.02f],
    output: standardTone,
    loopLowPassHz: standardLoopLowPassHz,
    lfoHz: 1.51f,
    lfoMs: 0.62f,
};

private ref immutable(Voicing) voicingOf(DelayMode mode) @safe pure nothrow @nogc {
    final switch (mode) {
        case DelayMode.standard:
            return standard;
        case DelayMode.analog:
            return analog;
        case DelayMode.tape:
            return tape;
        case DelayMode.warm:
            return warm;
        case DelayMode.mod:
            return mod;
    }
}

/// `mode`'s place in per-mode tables.
private size_t slot(DelayMode mode) @safe pure nothrow @nogc {
    return mode - DelayMode.min;
}

/// A knob at `fraction` of its rotation through a map in dB at knobPositions, linear in dB
/// in between; below 9:00 the gain falls linearly to nothing at 7:00.
private float knobGain(ref const float[4] db, float fraction) @safe pure nothrow @nogc {
    const x = clamp(fraction, 0.0f, 1.0f);
    if (x < knobPositions[0]) {
        return x / knobPositions[0] * dbToGain(db[0]);
    }
    return dbToGain(knobMap(knobPositions, db, x));
}

/// The clip before the line, its ceiling a linear amplitude: hard, or soft with exponent
/// `knee`.
private float clip(float x, float ceiling, float knee) @safe pure nothrow @nogc {
    if (knee <= 0) {
        return clamp(x, -ceiling, ceiling);
    }
    const u = abs(x) / ceiling;
    if (u < 0.5f) {
        return x; // (1/2)ⁿ is below float precision for the fitted knees
    }
    return x / pow(1.0f + pow(u, knee), 1.0f / knee);
}

/// A voicing's filters at one sample rate.
private struct VoicingFilters
{
    BiquadChain!chainLength loop;
    BiquadChain!chainLength output;
    float loopLowPass = 1; // the one-pole's step (1: a pass-through)

    void design(ref const Voicing voicing, double sampleRate) @safe pure nothrow @nogc {
        loop.design(voicing.loop[], sampleRate);
        output.design(voicing.output[], sampleRate);
        loopLowPass = voicing.loopLowPassHz > 0
            ? stepForCorner(voicing.loopLowPassHz, sampleRate)
            : 1.0f;
    }
}

/// One block's settings, from the knobs and the voicing.
private struct Block
{
    float feedback = 0; // the loop's gain
    float level = 0; // the wet's
    float ceiling = 1; // the clip's, linear
    float knee = 0;
    float lfoStep = 0; // the modulation's phase steps, per sample
    float flutterStep = 0;
    float lfoDepth = 0; // its depths, in samples
    float flutterDepth = 0;
    float highPass = 0; // the Low Cut's coefficient
    float lowPassStep = 1; // the High Cut's
    float leftDelay = 1; // the lines' read delays, in samples
    float rightDelay = 1;
    float rightSwing = -1; // the right line's share of the modulation: −1 (inverted) in stereo
    float glideStep = 1; // their per-sample step toward a new Time
}

/// The Low and High Cut on a line's repeats, inside the loop: a first-order high-pass,
/// y = a·(y₁ + x − x₁), then a one-pole low-pass.
private struct Cuts
{
    float highPassInput = 0;
    float highPassOutput = 0;
    float lowPass = 0;

    float process(float x, float highPass, float lowPassStep) @safe pure nothrow @nogc {
        highPassOutput = highPass * (highPassOutput + x - highPassInput);
        highPassInput = x;
        lowPass += lowPassStep * (highPassOutput - lowPass);
        return lowPass;
    }
}

/// What one pass of a line gives: the wet it adds to the output, and what goes back into the
/// loop.
private struct Tap
{
    float wet;
    float back;
}

/// A delay line and what acts on its repeats.
private struct Line
{
    DelayLine samples;
    BiquadChainState!chainLength loopChain; // the voicing's filters
    BiquadChainState!chainLength outputChain;
    float loopLowPass = 0;
    Cuts cuts;
    /// The read delay in use, in samples, gliding toward Time (exactly there once it has
    /// arrived). Negative until the first block, which starts at Time.
    float delay = -1;

    void reset() @safe nothrow @nogc {
        samples.clear();
        restVoicing();
        cuts = Cuts.init;
        delay = -1;
    }

    /// The voicing's filters from rest (a new mode); the repeats stay.
    void restVoicing() @safe pure nothrow @nogc {
        loopChain.reset();
        outputChain.reset();
        loopLowPass = 0;
    }

    /// Takes the other line's repeats, filter state and read delay.
    void follow(ref const Line other) @safe nothrow @nogc {
        samples.copyFrom(other.samples);
        loopChain = other.loopChain;
        outputChain = other.outputChain;
        loopLowPass = other.loopLowPass;
        cuts = other.cuts;
        delay = other.delay;
    }

    /// The next pass: the read delay a glide step closer to `target`, moved by the
    /// modulation's `offset`. The read comes before this sample's push, so "d samples ago" is
    /// d − 1 behind the newest.
    Tap next(float target, float offset, ref const VoicingFilters filters,
        ref const Block block) @safe nothrow @nogc {
        delay = delay < 0 ? target : delay + (target - delay) * block.glideStep;
        const read = samples.interpolate(delay + offset - 1);
        const repeat = cuts.process(loopChain.process(read, filters.loop), block.highPass,
                                    block.lowPassStep);
        loopLowPass += filters.loopLowPass * (repeat - loopLowPass);
        return Tap(block.level * outputChain.process(repeat, filters.output), loopLowPass);
    }

    /// Writes the next sample, through the clip.
    void feed(float x, ref const Block block) @safe nothrow @nogc {
        samples.push(clip(x, block.ceiling, block.knee));
    }
}

/// A phase (0–1) one step on.
private float advance(float phase, float step) @safe pure nothrow @nogc {
    phase += step;
    if (phase >= 1) {
        phase -= 1;
    }
    return phase;
}

/// The voicing's pitch wander on the read delay, in samples: a slow sine (Mod's LFO, Tape's
/// wow) plus a fast one (Tape's flutter). A second line takes it inverted in stereo.
private struct Modulation
{
    float lfoPhase = 0;
    float flutterPhase = 0;

    /// This sample's offset; then both phases advance.
    float next(ref const Block block) @safe pure nothrow @nogc {
        if (block.lfoDepth <= 0 && block.flutterDepth <= 0) {
            return 0;
        }
        const offset = block.lfoDepth * sin(twoPi * lfoPhase) +
                       block.flutterDepth * sin(twoPi * flutterPhase);
        lfoPhase = advance(lfoPhase, block.lfoStep);
        flutterPhase = advance(flutterPhase, block.flutterStep);
        return offset;
    }
}

@Id("delay")
struct Delay
{
    alias Parameters = DelayParameters;
    enum stereoOutput = StereoOutput.switchable;

    private float sampleRate = 0;
    private float glideStep = 0; // the read delays' per-sample step toward Time
    private VoicingFilters[modeCount] voicingFilters; // every mode's, at this rate
    private DelayMode activeMode = DelayMode.standard; // whose filters and modulation run
    private Modulation modulation;
    // [0] the left (or only) line; the right one runs in stereo.
    private Line[2] lines;
    private RightChannel right;

    /// Allocates the lines for `rate` and resets.
    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        const length = cast(size_t)(lineMs * rate / 1000.0) + lineSpareSamples;
        foreach (ref line; lines) {
            if (line.samples.length != length) {
                line.samples = DelayLine(new float[length]);
            }
        }
        glideStep = 1.0f - exp(-1.0f / (glideSeconds * sampleRate));
        foreach (mode; EnumMembers!DelayMode) {
            voicingFilters[slot(mode)].design(voicingOf(mode), rate);
        }
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref line; lines) {
            line.reset();
        }
        modulation = Modulation.init;
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in DelayParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0)
    in (parameters.mode >= DelayMode.min && parameters.mode <= DelayMode.max)
    in (isFinite(parameters.timeMs) && isFinite(parameters.rightTimeMs)) {
        if (!parameters.enabled) {
            return;
        }
        if (right.needsSync(routing)) {
            // The right line takes the left's history (the repeats keep going) and glides
            // from there to its own delay time.
            lines[1].follow(lines[0]);
        }
        if (parameters.mode != activeMode) {
            // A new voicing starts its filters and modulation from rest; the repeats stay.
            foreach (ref line; lines) {
                line.restVoicing();
            }
            modulation = Modulation.init;
            activeMode = parameters.mode;
        }
        const block = settings(parameters, routing);
        ref filters = voicingFilters[slot(activeMode)];

        final switch (routing) {
            case Routing.mono:
                foreach (i, ref sample; left) {
                    const pass = lines[0].next(block.leftDelay, modulation.next(block), filters,
                                               block);
                    lines[0].feed(sample + block.feedback * pass.back, block);
                    sample += pass.wet;
                    rightBuffer[i] = sample;
                }
                break;
            case Routing.stereo:
                // A line per channel, no cross-feed.
                foreach (i, ref sample; left) {
                    const offset = modulation.next(block);
                    const leftPass = lines[0].next(block.leftDelay, offset, filters, block);
                    const rightPass = lines[1].next(block.rightDelay, block.rightSwing * offset,
                                                    filters, block);
                    lines[0].feed(sample + block.feedback * leftPass.back, block);
                    lines[1].feed(rightBuffer[i] + block.feedback * rightPass.back, block);
                    sample += leftPass.wet;
                    rightBuffer[i] += rightPass.wet;
                }
                break;
            case Routing.expand:
                // Two independent echoes of the left input, at Time and R Time.
                foreach (i, ref sample; left) {
                    const x = sample;
                    const offset = modulation.next(block);
                    const leftPass = lines[0].next(block.leftDelay, offset, filters, block);
                    const rightPass = lines[1].next(block.rightDelay, block.rightSwing * offset,
                                                    filters, block);
                    lines[0].feed(x + block.feedback * leftPass.back, block);
                    lines[1].feed(x + block.feedback * rightPass.back, block);
                    sample = x + leftPass.wet;
                    rightBuffer[i] = x + rightPass.wet;
                }
                break;
        }
    }

    /// The block's settings: the knobs through the running voicing.
    private Block settings(in DelayParameters parameters, Routing routing) const
        @safe nothrow @nogc {
        ref voicing = voicingOf(activeMode);
        const rate = sampleRate;
        Block block;
        // Feedback 0–90 % is the pedal's knob, 7:00–5:00; Level 0–100 % its Level.
        block.feedback = knobGain(
            voicing.feedbackDb,
            parameters.feedbackPercent / fullFeedbackPercent);
        float[4] levelDb = levelTaperDb;
        levelDb[] += voicing.repeatDb;
        block.level = knobGain(levelDb, parameters.levelPercent / 100.0f);
        block.ceiling = dbToGain(referenceDbfs + voicing.ceilingDb);
        block.knee = voicing.knee;
        block.lfoStep = voicing.lfoHz / rate;
        block.flutterStep = voicing.flutterHz / rate;
        block.lfoDepth = voicing.lfoMs * rate / 1000.0f;
        block.flutterDepth = voicing.flutterMs * rate / 1000.0f;
        block.highPass = exp(-twoPi * parameters.lowCutHz / rate);
        block.lowPassStep =
            1.0f - exp(-twoPi * min(parameters.highCutHz, 0.45f * rate) / rate);
        // The reads stay inside the line with the modulation on top.
        const depth = (voicing.lfoMs + voicing.flutterMs) * rate / 1000.0f;
        const longest = cast(float) lines[0].samples.length - 2.0f - depth;
        block.leftDelay = clamp(parameters.timeMs * rate / 1000.0f, 1.0f + depth, longest);
        // With the Stereo switch off R Time is unused (the app dims it): a stereo input runs
        // both lines at Time, modulated alike (a mono pedal per side).
        const spread = routing == Routing.expand || parameters.stereo;
        block.rightDelay = spread
            ? clamp(parameters.rightTimeMs * rate / 1000.0f, 1.0f + depth, longest)
            : block.leftDelay;
        block.rightSwing = spread ? -1 : 1;
        block.glideStep = glideStep;
        return block;
    }
}

@safe unittest {
    // Split blocks change nothing (Tape: the modulation runs across the split), in stereo
    // and in mono; disabled, the buffers are untouched.
    Delay whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    DelayParameters parameters = {
        enabled: true, mode: DelayMode.tape, timeMs: 20, rightTimeMs: 30, feedbackPercent: 80,
        levelPercent: 100,
    };
    float[2400] a = 0, ar = 0, b = 0, br = 0;
    foreach (i; 0 .. 480) {
        a[i] = b[i] = (i % 48 < 24 ? 0.5f : -0.5f);
    }
    foreach (routing; [Routing.expand, Routing.mono]) {
        whole.process(a[], ar[], routing, parameters);
        split.process(b[0 .. 701], br[0 .. 701], routing, parameters);
        split.process(b[701 .. $], br[701 .. $], routing, parameters);
        assert(a == b && ar == br);
    }
    assert(a == ar);

    parameters.enabled = false;
    float[4] untouched = 0.25f, other = 0;
    whole.process(untouched[], other[], Routing.stereo, parameters);
    assert(untouched == [0.25f, 0.25f, 0.25f, 0.25f] && other == [0.0f, 0.0f, 0.0f, 0.0f]);
}

@safe unittest {
    // A click comes back after Time (Feedback 7:00: the loop is off), and nothing before; at
    // Level 7:00 only the dry path is left.
    Delay delay;
    delay.prepare(48_000);
    DelayParameters parameters = {enabled: true, timeMs: 10, feedbackPercent: 0, levelPercent: 100};
    float[1440] left = 0, right = 0;
    left[0] = 0.5f;
    delay.process(left[], right[], Routing.mono, parameters);
    assert(left[0] == 0.5f && left == right);
    foreach (sample; left[1 .. 480]) {
        assert(sample == 0);
    }
    assert(left[480] != 0);

    delay.reset();
    parameters.levelPercent = 0;
    float[1440] dry = 0, unused = 0;
    foreach (i, ref sample; dry) {
        sample = (cast(int)(i % 97) - 48) / 64.0f;
    }
    float[1440] played = dry;
    delay.process(played[], unused[], Routing.mono, parameters);
    assert(played == dry);
}

@safe unittest {
    // A new Time glides (in float it settles a fraction of a sample short, where its step
    // rounds away); a new mode keeps the repeats already in the line.
    Delay delay;
    delay.prepare(48_000);
    DelayParameters parameters = {enabled: true, timeMs: 10, levelPercent: 100};
    float[48] left = 0, right = 0;
    left[0] = 0.5f;
    delay.process(left[], right[], Routing.mono, parameters);
    assert(delay.lines[0].delay == 480);

    parameters.timeMs = 20;
    parameters.mode = DelayMode.analog;
    float[432] rest = 0, restRight = 0;
    delay.process(rest[], restRight[], Routing.mono, parameters);
    assert(delay.lines[0].delay > 480 && delay.lines[0].delay < 960);
    float[48_000] later = 0, laterRight = 0;
    delay.process(later[], laterRight[], Routing.mono, parameters);
    assert(abs(delay.lines[0].delay - 960) < 0.2f);
    float energy = 0;
    foreach (sample; later[0 .. 4800]) {
        energy += sample * sample;
    }
    assert(energy > 0);
}

@safe unittest {
    // After mono blocks the right line takes the left's repeats: with the Stereo switch off a
    // stereo input hears the same echo on both sides.
    Delay delay;
    delay.prepare(48_000);
    DelayParameters parameters = {enabled: true, stereo: false, timeMs: 10, levelPercent: 100};
    float[240] left = 0, right = 0;
    left[0] = 0.5f;
    delay.process(left[], right[], Routing.mono, parameters);
    float[480] stereoLeft = 0, stereoRight = 0;
    delay.process(stereoLeft[], stereoRight[], Routing.stereo, parameters);
    assert(stereoLeft == stereoRight && stereoLeft[240] != 0);
}

@safe unittest {
    // With the Stereo switch off the modulated voicings treat both sides alike too: the same
    // input on each gives the same output (the C++ inverts the right line's wander).
    foreach (mode; [DelayMode.tape, DelayMode.mod]) {
        Delay delay;
        delay.prepare(48_000);
        DelayParameters parameters = {enabled: true, mode: mode, stereo: false, timeMs: 10,
                                      levelPercent: 100};
        float[4800] dry = 0;
        foreach (i; 0 .. dry.length) {
            dry[i] = i % 97 == 0 ? 0.5f : 0;
        }
        float[4800] left = dry, right = dry;
        delay.process(left[], right[], Routing.stereo, parameters);
        assert(left == right && left != dry);
    }
}
