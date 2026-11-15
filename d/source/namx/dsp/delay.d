module namx.dsp.delay;

import namx.dsp.core : DelayLine, RightChannel, Routing, advance, dbToGain, referenceDbfs,
    stepForCorner, stepForTime;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.math : floatPi, pi, cos, exp, pow, sin;
import std.algorithm : clamp, max, min;
import std.math : abs, isFinite, lround, round, sqrt;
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
/// modes, as voicings of one engine, fitted to captures of a real one (the study and its data
/// are in captures/boss/dd-8/README.md; Dd8Delay.h, DelayProcessor.h). Per line:
///
///     r    = loop chain( the line read at the delay time (± the voicing's modulation) )
///     wet  = Level · post chain( clip( repeat gain · out chain(r) ) )
///     line ← limit( input + Feedback · feedback chain( loop low-pass(r) ), a little late )
///     out  = dry + wet                             the dry path is untouched (analog)
///
/// The loop chain acts on every pass, the first repeat included; the out chain and the mode's
/// repeat gain shape what is heard, ahead of the clip; the feedback chain and the loop
/// low-pass act from the second repeat on.
///
/// One clip for every mode (the loop session, 2026-11-11): a hard ceiling on each repeat as it
/// leaves the line, after the mode's own tone and gain and before Level — so a mode with
/// hotter repeats clips sooner, and Warm's bass lift clips low notes sooner than high ones.
/// The line holds the signal whole up to its own limit (Analog's a soft saturation lower
/// down). The levels are re `referenceDbfs`.
///
/// The knobs are plain curves over the pedal's range, not its knobs' positions: Level is the
/// first repeat re the dry at 1 kHz, the same in every mode; Feedback is the gain per round at
/// the loop's loudest frequency, the same in every mode — 100 % holds, nothing grows (the
/// pedal's last stretch over unity is left out).
///
/// Mono, one line at Time. In stereo (the `expand` routing) the DD-8's own stereo: one loop,
/// heard twice — a repeat comes on the left Time after the input and on the right R Time
/// after it (the same repeat: the same level and tone), and Feedback, the loop's filters and
/// the clip act once per round, the round as long as the longer time. R Time = twice Time is
/// the pedal: the repeats alternate sides in equal pairs. A stereo input runs a line per
/// channel, the right one at R Time only with the Stereo switch on.
struct DelayParameters
{
    bool enabled = false;
    /// The Stereo switch, on in the app: the engine routes a mono input as `expand`, and a
    /// stereo input's right line runs at R Time instead of Time.
    bool stereo = true;
    DelayMode mode = DelayMode.standard;
    /// When the left (or only) side repeats.
    @Knob("Time", minimumTimeMs, maximumTimeMs, "ms", Taper.logarithmic) float timeMs = 250;
    /// When the right side repeats; twice Time is the DD-8's even ping-pong.
    @Knob("R Time", minimumTimeMs, maximumTimeMs, "ms", Taper.logarithmic)
    float rightTimeMs = 500;
    /// The gain per round at the loop's loudest frequency: 100 % holds.
    @Knob("Feedback", 0, 100, "%") float feedbackPercent = 40;
    /// The first repeat re the dry (which stays at unity); the bottom is off.
    @Knob("Level", levelOffDb, 6, "dB") float levelDb = -12;
}

/// The Time knobs' span.
private enum float minimumTimeMs = 20;
private enum float maximumTimeMs = 3000; /// ditto

/// Level at its bottom: no repeats.
private enum float levelOffDb = -30;

/// A line holds the longest Time plus headroom for the voicings' modulation, and a few spare
/// samples past the interpolated read.
private enum lineHeadroomMs = 100.0;
private enum lineMs = maximumTimeMs + lineHeadroomMs;
private enum lineSpareSamples = 4;

/// The read delay's glide toward a new Time (its time constant): a Time change bends the
/// repeats like tape instead of jumping the read position (a click). The pedal slides too
/// (the study's "Turning Time while playing").
private enum glideSeconds = 0.08f;

/// What every mode shares (fitted scalars, kept out of compile-time arithmetic, which rounds
/// differently).
private struct Fit
{
    /// The clip on every repeat: a hard ceiling, re referenceDbfs, on the repeat at its
    /// mode's gain, before Level.
    float outCeilingDb;
    /// Every pass round the loop takes this much longer than the first repeat's delay (the
    /// pedal's feedback path's own latency: 16.5 samples at 48 kHz, at every Time and in every
    /// mode). Without it the later repeats run ahead and overlap each other and the dry
    /// differently.
    float feedbackDelayMs;
    /// Tape's wow (a held tone's repeat, 28 s): not a sine. Every tick the pedal takes a new
    /// pitch offset and holds it, the change over ~15 ms (the one-pole below: 10–90 % in
    /// ~13 ms). Each offset is a slope of the delay, so the delay itself wanders; the pedal's
    /// stayed within ±0.75 ms, which a free walk wouldn't: a share of the way back per tick
    /// keeps it there, and wanderMaxMs is the stop.
    float wanderTickSeconds;
    float wanderEdgeMs;
    float wanderReturn;
    float wanderMaxMs;
    float ln2;
}

private static immutable Fit fit = {
    outCeilingDb: 1.2f,
    feedbackDelayMs: 0.339f,
    wanderTickSeconds: 0.18586f,
    wanderEdgeMs: 6.0f,
    wanderReturn: 0.2f,
    wanderMaxMs: 1.5f,
    ln2: 0x1.62e43p-1f,
};

/// Tape's pitch offsets, cents: 16 equally likely values, the measured ones' quantiles
/// (1.68 cents rms), one draw independent of the last.
private static immutable float[16] wanderCents = [
    -3.22f, -2.82f, -2.37f, -1.37f, -0.48f, 0.0f, 0.0f, 0.0f,
    0.38f, 0.48f, 0.89f, 0.95f, 1.28f, 1.78f, 2.09f, 2.35f,
];
/// The draws' fixed sequence starts here: the same every run.
private enum uint wanderSeed = 0x2545F491u;

/// The most biquads in a voicing's chain.
private enum chainLength = 4;

private enum modeCount = DelayMode.max - DelayMode.min + 1;

private enum float twoPi = 2 * floatPi;

/// One mode's sound: the first repeat's level, the line's limit, the tone and the modulation.
private struct Voicing
{
    float repeatDb = 0; // the first repeat over the dry, before Level
    float lineDb = 2; // the line's limit on the way in, re referenceDbfs
    float lineKnee = 0; // 0: hard; else the soft clip's n in x / (1 + |x/c|ⁿ)^(1/n)
    float advanceMs = 0; // the line read this much early: the pedal makes up for its filters
    FilterSection[chainLength] loop; // on every pass
    FilterSection[chainLength] output; // on what is heard only, ahead of the clip
    FilterSection[chainLength] post; // on what is heard only, after the clip
    FilterSection[chainLength] feedback; // on the way back into the line only
    float loopLowPassHz = 0; // first order, on the feedback path (0: none)
    float lfoHz = 0; // a sine on the delay time (Mod)
    float lfoMs = 0; // its depth, ± ms
    bool wander = false; // Tape's wow: pitch steps
}

/// Standard's first repeat, re 1 kHz: +0.3 dB below 150 Hz, flat to 3 kHz, −0.6 dB at 5 kHz,
/// −2.1 dB at 8 kHz, −5.5 dB at 10 kHz (within 0.05 dB, 45 Hz – 10 kHz; read through a 170 ms
/// window).
private static immutable FilterSection[chainLength] standardTone = [
    FilterSection(FilterKind.lowPass, 9038.2f, 0.5663f),
    FilterSection(FilterKind.lowPass, 10_163.7f, 1.0718f),
    FilterSection(FilterKind.lowShelf, 651.5f, 0.5f, 0.37f),
    FilterSection.init,
];

/// Standard's extra high cut per pass: −1.4 dB at 8 kHz (Warm and Mod share it).
private enum standardLoopLowPassHz = 13_000.0f;

private static immutable Voicing standard = {
    repeatDb: 4.46f,
    output: standardTone,
    loopLowPassHz: standardLoopLowPassHz,
};

/// Analog's low-pass after the clip (on what is heard, and on the way back). The clip sits
/// inside Analog's filter: the shelf and the resonant section ahead of it, this one after —
/// the pedal's first repeat of a clipped chirp keeps harmonics at 4–9 kHz that the whole
/// filter after the clip would remove and the whole filter before it would leave too strong.
private enum analogAfter = FilterSection(FilterKind.lowPass, 2987.6f, 0.7675f);

/// Darker on every pass (the first repeat −4.6 dB at 2.5 kHz, −19 at 4 kHz, with a +1.1 dB
/// hump at 1.6 kHz: the mids outlast the rest at high Feedback, as on the pedal), repeats
/// 1.6 dB hotter, the line a soft saturation; every pass also loses bass (a first-order
/// high-pass at 103 Hz on the way back).
private static immutable Voicing analog = {
    repeatDb: 6.03f,
    lineDb: -2.0f,
    lineKnee: 4.3f,
    advanceMs: 0.2444f,
    loop: [
        FilterSection(FilterKind.lowShelf, 2773.0f, 0.5f, 2.01f),
        FilterSection(FilterKind.lowPass, 2005.8f, 1.2808f),
        FilterSection.init,
        FilterSection.init,
    ],
    post: [analogAfter, FilterSection.init, FilterSection.init, FilterSection.init],
    feedback: [
        analogAfter,
        FilterSection(FilterKind.highPass1, 102.7f),
        FilterSection(FilterKind.lowShelf, 1100.0f, 0.7f, -0.08f), // the tail: 0.08 dB a pass
        FilterSection.init,
    ],
};

/// A band: the first repeat −14.2 / −8.4 / −1.9 dB at 63 / 100 / 200 Hz, flat to 2 kHz,
/// −4.7 dB at 4 kHz, −14.1 dB at 8 kHz (the low cut on the output, the high cut in the loop),
/// and every pass narrower. Its wow is the pitch steps of `Fit`. The measured 2.4 dB level
/// wobble is left out (its phase against the wow is unknown).
private static immutable Voicing tape = {
    repeatDb: 7.9f,
    loop: [
        FilterSection(FilterKind.lowPass, 3957.9f, 0.5941f),
        FilterSection.init,
        FilterSection.init,
        FilterSection.init,
    ],
    output: [
        FilterSection(FilterKind.highPass, 136.1f, 0.5476f),
        FilterSection(FilterKind.lowPass, 12_046.9f, 0.7520f),
        FilterSection.init,
        FilterSection.init,
    ],
    feedback: [
        FilterSection(FilterKind.peak, 1228.7f, 0.7816f, 2.36f),
        FilterSection(FilterKind.highPass1, 46.4f),
        FilterSection(FilterKind.lowPass1, 6900.3f),
        FilterSection.init,
    ],
    wander: true,
};

/// Standard with a warm tilt ahead of the clip (so low notes clip sooner than high ones, as
/// the pedal's ladders show): +1.8 dB below 200 Hz, −2.1 dB at 4 kHz, −4.8 dB at 8 kHz
/// (within 0.05 dB), 1.6 dB quieter. Its loop is Standard's: the tilt isn't in it.
private static immutable Voicing warm = {
    repeatDb: 2.85f,
    output: [
        FilterSection(FilterKind.lowShelf, 913.7f, 0.4933f, 3.29f),
        FilterSection(FilterKind.lowPass, 9895.1f, 0.5390f),
        FilterSection(FilterKind.lowPass, 23_520.0f, 0.4006f),
        FilterSection.init,
    ],
    loopLowPassHz: standardLoopLowPassHz,
};

/// Standard plus a 1.51 Hz sine of ±0.63 ms on the delay (the same at every Time). Its tone
/// couldn't be measured (the LFO smears the sweeps): Standard's, as everything else matches
/// Standard.
private static immutable Voicing mod = {
    repeatDb: 4.47f,
    output: standardTone,
    loopLowPassHz: standardLoopLowPassHz,
    lfoHz: 1.514f,
    lfoMs: 0.63f,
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

/// A clip, its ceiling a linear amplitude: hard, or soft with exponent `knee`.
private float clip(float x, float ceiling, float knee) @safe pure nothrow @nogc {
    if (knee <= 0) {
        return clamp(x, -ceiling, ceiling);
    }
    const u = abs(x) / ceiling;
    if (knee > 24.0f && u < 0.5f) {
        return x; // (1/2)ⁿ is below float precision for a knee that sharp
    }
    return x / pow(1.0f + pow(u, knee), 1.0f / knee);
}

/// A voicing's filters at one sample rate.
private struct VoicingFilters
{
    BiquadChain!chainLength loop;
    BiquadChain!chainLength output;
    BiquadChain!chainLength post;
    BiquadChain!chainLength feedback;
    float loopLowPass = 1; // the one-pole's step (1: a pass-through)
    /// The loop's gain at its loudest frequency, re 1 kHz (Analog's hump, Tape's mid peak;
    /// the lows elsewhere): Feedback is the gain per round there, so 100 % holds and nothing
    /// grows.
    float loopPeak = 1;

    void design(ref const Voicing voicing, double sampleRate) @safe pure nothrow @nogc {
        loop.design(voicing.loop[], sampleRate);
        output.design(voicing.output[], sampleRate);
        feedback.design(voicing.feedback[], sampleRate);
        post.design(voicing.post[], sampleRate);
        loopLowPass = voicing.loopLowPassHz > 0
            ? stepForCorner(voicing.loopLowPassHz, sampleRate)
            : 1.0f;
        double peak = 0.0;
        for (double hz = 30.0; hz < 0.45 * sampleRate; hz *= 1.02) {
            const w = 2.0 * pi * hz / sampleRate;
            const double pole = 1.0 - loopLowPass;
            const onePole = loopLowPass / sqrt(1.0 - 2.0 * pole * cos(w) + pole * pole);
            peak = max(peak,
                loop.magnitude(hz, sampleRate) * feedback.magnitude(hz, sampleRate) * onePole);
        }
        loopPeak = cast(float) peak;
    }
}

/// One block's settings, from the knobs and the voicing.
private struct Block
{
    float feedback = 0; // the loop's gain
    float level = 0; // the wet's, after the clip
    float repeat = 1; // the mode's repeat gain, before it
    float ceiling = 1; // the clip's, linear
    float lineLimit = 1; // the line's, linear
    float lineKnee = 0;
    float lfoStep = 0; // the sine's phase step, per sample
    float lfoDepth = 0; // its depth, in samples
    int wanderTick = 0; // samples (0: no wander)
    float wanderEdge = 0; // the pitch steps' one-pole
    float wanderMax = 0; // samples
    float leftDelay = 1; // the read delays, in samples
    float rightDelay = 1;
    float rightSwing = -1; // the right read's share of the modulation: −1 (inverted) in stereo
    size_t feedbackDelay = 0; // the feedback path's latency, in samples
    float glideStep = 1; // the read delays' per-sample step toward a new Time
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
    BiquadChainState!chainLength postChain;
    BiquadChainState!chainLength feedbackChain;
    float loopLowPass = 0;
    /// The feedback path's own latency: a short ring.
    float[256] late = 0;
    size_t lateAt = 0;
    /// The read delay in use, in samples, gliding toward Time (exactly there once within
    /// half a sample). Negative until the first block, which starts at Time.
    float delay = -1;

    void reset() @safe nothrow @nogc {
        samples.clear();
        restVoicing();
        late[] = 0;
        lateAt = 0;
        delay = -1;
    }

    /// The voicing's filters from rest (a new mode); the repeats stay.
    void restVoicing() @safe pure nothrow @nogc {
        loopChain.reset();
        outputChain.reset();
        postChain.reset();
        feedbackChain.reset();
        loopLowPass = 0;
    }

    /// Takes the other line's repeats, filter state and read delay.
    void follow(ref const Line other) @safe nothrow @nogc {
        samples.copyFrom(other.samples);
        loopChain = other.loopChain;
        outputChain = other.outputChain;
        postChain = other.postChain;
        feedbackChain = other.feedbackChain;
        loopLowPass = other.loopLowPass;
        late = other.late;
        lateAt = other.lateAt;
        delay = other.delay;
    }

    /// The read delay a glide step closer to `target`. Within half a sample it has arrived:
    /// left to the one-pole it would stall a few samples short (the step falls under a
    /// float's resolution) and read between samples for good.
    float glide(float target, ref const Block block) @safe pure nothrow @nogc {
        delay = delay < 0.0f || abs(target - delay) < 0.5f
            ? target
            : delay + (target - delay) * block.glideStep;
        return delay;
    }

    /// The line `delay` samples ago. Read before this sample's push, so that is delay − 1
    /// behind the newest sample in the line.
    float read(float delay) const @safe nothrow @nogc {
        return samples.interpolateCubic(delay - 1.0f);
    }

    /// `x`, `block.feedbackDelay` samples late.
    float delayed(float x, ref const Block block) @safe pure nothrow @nogc {
        late[lateAt] = x;
        const y = late[(lateAt + late.length - block.feedbackDelay) % late.length];
        lateAt = (lateAt + 1) % late.length;
        return y;
    }

    /// A repeat on its way out: the mode's tone and gain, the clip, then Level.
    float heard(float repeat, ref const VoicingFilters filters, ref const Block block)
        @safe pure nothrow @nogc {
        const shaped = block.repeat * outputChain.process(repeat, filters.output);
        return block.level * postChain.process(clip(shaped, block.ceiling, 0.0f), filters.post);
    }

    /// What goes back into the line: `repeat` through the loop low-pass and the feedback
    /// chain, late.
    float back(float repeat, ref const VoicingFilters filters, ref const Block block)
        @safe pure nothrow @nogc {
        loopLowPass += filters.loopLowPass * (repeat - loopLowPass);
        return delayed(feedbackChain.process(loopLowPass, filters.feedback), block);
    }

    /// The next pass, read `delay` samples ago.
    Tap next(float delay, ref const VoicingFilters filters, ref const Block block)
        @safe nothrow @nogc {
        const repeat = loopChain.process(read(delay), filters.loop);
        const sent = back(repeat, filters, block);
        return Tap(heard(repeat, filters, block), sent);
    }

    /// Writes the next sample, through the line's own limit (hard, or Analog's soft
    /// saturation).
    void feed(float x, ref const Block block) @safe nothrow @nogc {
        samples.push(clip(x, block.lineLimit, block.lineKnee));
    }
}

/// The voicing's movement of the read delay, in samples: Mod's sine, Tape's wander. A second
/// read takes it inverted in stereo.
private struct Modulation
{
    float lfoPhase = 0;
    /// Tape's wander: the delay's offset (samples), its slope now and the one it is heading
    /// for (samples per sample), the samples left in this tick, and the draws.
    float offset = 0;
    float slope = 0;
    float target = 0;
    int left = 0;
    uint seed = wanderSeed;

    /// This sample's offset; then it advances.
    float next(ref const Block block) @safe pure nothrow @nogc {
        if (block.lfoDepth <= 0.0f && block.wanderTick == 0) {
            return 0.0f;
        }
        const moved = block.lfoDepth * sin(twoPi * lfoPhase) + wander(block);
        lfoPhase = advance(lfoPhase, block.lfoStep);
        return moved;
    }

    private float wander(ref const Block block) @safe pure nothrow @nogc {
        if (block.wanderTick == 0) {
            return 0.0f;
        }
        if (--left <= 0) {
            // A new pitch offset for this tick: one of the 16, from a fixed sequence, and a
            // share of the way back to the centre. A pitch c cents up is the delay shrinking
            // by ln 2 / 1200 · c samples per sample.
            left = block.wanderTick;
            seed = seed * 1_664_525u + 1_013_904_223u;
            const cents = wanderCents[seed >> 28];
            const float perCent = fit.ln2 / 1200.0f;
            target = -cents * perCent -
                     fit.wanderReturn * offset / cast(float) block.wanderTick;
        }
        slope += block.wanderEdge * (target - slope);
        offset = clamp(offset + slope, -block.wanderMax, block.wanderMax);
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
    // [0] the left (or only) line. The right one runs on a stereo input; on an expanded block
    // it only lends the right tap its filters and its read delay.
    private Line[2] lines;
    private RightChannel!() rightState;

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
        glideStep = stepForTime!float(glideSeconds, sampleRate);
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
        rightState.reset();
    }

    void process(float[] left, float[] right, Routing routing,
        in DelayParameters parameters) @safe nothrow @nogc
    in (left.length == right.length && sampleRate > 0)
    in (parameters.mode >= DelayMode.min && parameters.mode <= DelayMode.max)
    in (isFinite(parameters.timeMs) && isFinite(parameters.rightTimeMs)) {
        if (!parameters.enabled) {
            return;
        }
        if (rightState.needsSync(routing)) {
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
        const block = configure(parameters, routing);
        ref filters = voicingFilters[slot(activeMode)];

        final switch (routing) {
            case Routing.mono:
                foreach (i, ref sample; left) {
                    const delay = lines[0].glide(block.leftDelay, block) + modulation.next(block);
                    const pass = lines[0].next(delay, filters, block);
                    lines[0].feed(sample + block.feedback * pass.back, block);
                    sample += pass.wet;
                    right[i] = sample;
                }
                break;
            case Routing.stereo:
                // A line per channel, no cross-feed.
                foreach (i, ref sample; left) {
                    const moved = modulation.next(block);
                    const leftPass = lines[0].next(lines[0].glide(block.leftDelay, block) + moved,
                        filters, block);
                    const rightPass = lines[1].next(
                        lines[1].glide(block.rightDelay, block) + block.rightSwing * moved,
                        filters, block);
                    lines[0].feed(sample + block.feedback * leftPass.back, block);
                    lines[1].feed(right[i] + block.feedback * rightPass.back, block);
                    sample += leftPass.wet;
                    right[i] += rightPass.wet;
                }
                break;
            case Routing.expand:
                // One loop, heard twice: the same repeat on the left Time after the input and
                // on the right R Time after it; the later of the two is what Feedback sends
                // back, so the loop is as long as the longer time.
                const rightLast = block.rightDelay >= block.leftDelay;
                foreach (i, ref sample; left) {
                    const x = sample;
                    const moved = modulation.next(block);
                    // The loop chain on each tap: the same filter on the same signal.
                    const onLeft = lines[0].loopChain.process(
                        lines[0].read(lines[0].glide(block.leftDelay, block) + moved),
                        filters.loop);
                    const onRight = lines[1].loopChain.process(
                        lines[0].read(lines[1].glide(block.rightDelay, block) - moved),
                        filters.loop);
                    const back = lines[0].back(rightLast ? onRight : onLeft, filters, block);
                    lines[0].feed(x + block.feedback * back, block);
                    sample = x + lines[0].heard(onLeft, filters, block);
                    right[i] = x + lines[1].heard(onRight, filters, block);
                }
                break;
        }
    }

    /// The block's settings: the knobs through the running voicing.
    private Block configure(in DelayParameters parameters, Routing routing) const
        @safe nothrow @nogc {
        ref voicing = voicingOf(activeMode);
        ref filters = voicingFilters[slot(activeMode)];
        const rate = sampleRate;
        Block block;
        block.feedback = clamp(parameters.feedbackPercent / 100.0f, 0.0f, 1.0f) / filters.loopPeak;
        block.repeat = dbToGain(voicing.repeatDb);
        block.level = parameters.levelDb <= levelOffDb
            ? 0.0f
            : dbToGain(parameters.levelDb) / block.repeat;
        block.ceiling = dbToGain(referenceDbfs + fit.outCeilingDb);
        block.lineLimit = dbToGain(referenceDbfs + voicing.lineDb);
        block.lineKnee = voicing.lineKnee;
        block.lfoStep = voicing.lfoHz / rate;
        block.lfoDepth = voicing.lfoMs * rate / 1000.0f;
        block.wanderTick = voicing.wander ? cast(int) lround(fit.wanderTickSeconds * rate) : 0;
        block.wanderEdge = 1.0f - exp(-1000.0f / (fit.wanderEdgeMs * rate));
        block.wanderMax = fit.wanderMaxMs * rate / 1000.0f;
        // The reads stay inside the line with the modulation on top.
        const depth = (voicing.lfoMs + (voicing.wander ? fit.wanderMaxMs : 0.0f)) * rate / 1000.0f;
        const longest = cast(float) lines[0].samples.length - 2.0f - depth;
        const early = voicing.advanceMs * rate / 1000.0f;
        block.feedbackDelay = min(size_t(255),
            cast(size_t) lround(fit.feedbackDelayMs * rate / 1000.0f));
        block.leftDelay = clamp(parameters.timeMs * rate / 1000.0f - early, 1.0f + depth, longest);
        // With the Stereo switch off R Time is unused (the app dims it): a stereo input runs
        // both lines at Time, modulated alike (a mono pedal per side).
        const spread = routing == Routing.expand || parameters.stereo;
        block.rightDelay = spread
            ? clamp(parameters.rightTimeMs * rate / 1000.0f - early, 1.0f + depth, longest)
            : block.leftDelay;
        block.rightSwing = spread ? -1 : 1;
        if (depth == 0.0f) {
            // A steady delay is a whole number of samples: nothing is read between samples,
            // so a repeat loses no treble to the reading however many times it goes round.
            block.leftDelay = round(block.leftDelay);
            block.rightDelay = round(block.rightDelay);
        }
        block.glideStep = glideStep;
        return block;
    }
}

@safe unittest {
    // Split blocks change nothing (Tape: the wander runs across the split), in stereo and in
    // mono; disabled, the buffers are untouched.
    Delay whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    DelayParameters parameters = {
        enabled: true, mode: DelayMode.tape, timeMs: 20, rightTimeMs: 30, feedbackPercent: 80,
        levelDb: 6,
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
    // A click comes back after Time (Feedback 0: the loop is off), and nothing before; with
    // Level at its bottom only the dry path is left.
    Delay delay;
    delay.prepare(48_000);
    DelayParameters parameters = {enabled: true, timeMs: 10, feedbackPercent: 0, levelDb: 6};
    float[1440] left = 0, right = 0;
    left[0] = 0.5f;
    delay.process(left[], right[], Routing.mono, parameters);
    assert(left[0] == 0.5f && left == right);
    foreach (sample; left[1 .. 480]) {
        assert(sample == 0);
    }
    assert(left[480] != 0);

    delay.reset();
    parameters.levelDb = levelOffDb;
    float[1440] dry = 0, unused = 0;
    foreach (i, ref sample; dry) {
        sample = (cast(int)(i % 97) - 48) / 64.0f;
    }
    float[1440] played = dry;
    delay.process(played[], unused[], Routing.mono, parameters);
    assert(played == dry);
}

@safe unittest {
    // In stereo the same click repeats on the left after Time and on the right after R Time,
    // at the same level; with Feedback up the round is the longer of the two.
    Delay delay;
    delay.prepare(48_000);
    DelayParameters parameters = {
        enabled: true, timeMs: 10, rightTimeMs: 20, feedbackPercent: 50, levelDb: 0,
    };
    float[2400] left = 0, right = 0;
    left[0] = 0.25f;
    delay.process(left[], right[], Routing.expand, parameters);
    assert(left[480] != 0 && right[480] == 0);
    assert(right[960] != 0 && right[960] == left[480]);
    // Once the filters' ringing is over the left stays quiet until the next round, which
    // starts R Time after the click (and a little late).
    foreach (sample; left[700 .. 1400]) {
        assert(abs(sample) < 1e-5f);
    }
    float later = 0;
    foreach (sample; left[1400 .. 1500]) {
        later = max(later, abs(sample));
    }
    assert(later > 1e-3f);
}

@safe unittest {
    // A new Time glides, then arrives exactly; a new mode keeps the repeats already in the
    // line.
    Delay delay;
    delay.prepare(48_000);
    DelayParameters parameters = {enabled: true, timeMs: 10, levelDb: 6};
    float[48] left = 0, right = 0;
    left[0] = 0.5f;
    delay.process(left[], right[], Routing.mono, parameters);
    assert(delay.lines[0].delay == 480);

    parameters.timeMs = 20;
    parameters.mode = DelayMode.warm;
    float[432] rest = 0, restRight = 0;
    delay.process(rest[], restRight[], Routing.mono, parameters);
    assert(delay.lines[0].delay > 480 && delay.lines[0].delay < 960);
    float[48_000] later = 0, laterRight = 0;
    delay.process(later[], laterRight[], Routing.mono, parameters);
    assert(delay.lines[0].delay == 960);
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
    DelayParameters parameters = {enabled: true, stereo: false, timeMs: 10, levelDb: 6};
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
                                      levelDb: 6};
        float[4800] dry = 0;
        foreach (i; 0 .. dry.length) {
            dry[i] = i % 97 == 0 ? 0.5f : 0;
        }
        float[4800] left = dry, right = dry;
        delay.process(left[], right[], Routing.stereo, parameters);
        assert(left == right && left != dry);
    }
}
