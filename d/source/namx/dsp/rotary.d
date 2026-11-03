module namx.dsp.rotary;

import namx.dsp.core : DelayLine, RightChannel, Routing;
import std.algorithm : clamp, max, min;
import std.math : cos, exp, floor, isFinite, pow, sin, PI, SQRT2;

/// The Rotary: a rotary speaker after a Leslie 122-style cabinet. A crossover splits the
/// signal between a treble horn and a bass drum rotor, turning in opposite directions. For
/// each microphone:
///
///     horn  delay  = base + swing · cos(θh − mic)        Doppler: the mouth moves to/from it
///           level  = 1 + levelSwing · cos(θh − mic)      louder facing the mic …
///           tone   = a one-pole low-pass from 2.5 kHz (facing away) to 14 kHz (facing it)
///     drum  delay  = base + swing · cos(θd − mic),  level = 1 + levelSwing · cos(θd − mic)
///
/// The rotors' speeds glide between Slow (chorale) and Fast (tremolo) with each rotor's own
/// inertia: the light horn gets there in about a second, the heavy drum takes several, which
/// is the classic smear of a speed change. Mono: one microphone in front. Stereo (and a
/// stereo input): two microphones Width × 90° either side. Mix blends the dry signal back in.
///
/// Not a measured model (no cabinet to capture): speeds and inertia are the commonly quoted
/// 122 figures, the Doppler swing comes from the horn's ~15 cm radius; no amplifier drive, no
/// cabinet resonance. (RotaryProcessor.h)
///
/// The knobs are 0–100 %, at the Rotary card's defaults (MainWindow.cpp; Constants.h has no
/// entry for them).
struct RotaryParameters
{
    bool enabled = false;
    bool fast = false; // the rotors at tremolo speed; off: chorale
    float mixPercent = 100; // the speaker against the dry signal: 100 % = the speaker only
    float balancePercent = 50; // 0 % = the drum only, 50 % = both, 100 % = the horn only
    float widthPercent = 70; // the stereo microphones: 0 % = both in front, 100 % = 90° aside
}

private enum pi = cast(float) PI;

// Where cos takes a computed angle, the angle gets a float of its own first: inlined, DMD
// evaluates such an operand at x87 extended precision, where the C++ rounds it.

private enum crossoverHz = 800.0f;
private enum baseMs = 1.5f; // the Doppler delay's centre
private enum hornDullHz = 2500.0f; // the horn's tone facing away from the microphone …
private enum hornBrightHz = 14_000.0f; // … and facing it
private enum drumStartTurns = 0.25f; // a quarter turn from the horn: they don't swing in step

/// A rotor: its speeds in turns per second (chorale and tremolo), its inertia (time constants
/// speeding up and slowing down), its Doppler swing either side of `baseMs` and its level
/// swing (a cos weight).
private struct RotorDesign
{
    float slowHz;
    float fastHz;
    float upSeconds;
    float downSeconds;
    float swingMs;
    float levelSwing;
}

/// The horn: a 122's 48/400 rpm; its mouth on a ~15 cm radius swings the delay ≈ 0.44 ms.
private static immutable RotorDesign hornDesign = {
    slowHz: 0.8f,
    fastHz: 6.7f,
    upSeconds: 0.45f,
    downSeconds: 0.8f,
    swingMs: 0.42f,
    levelSwing: 0.6f,
};

/// The drum: 40/340 rpm; its baffle moves the sound less.
private static immutable RotorDesign drumDesign = {
    slowHz: 0.67f,
    fastHz: 5.7f,
    upSeconds: 1.8f,
    downSeconds: 2.8f,
    swingMs: 0.2f,
    levelSwing: 0.3f,
};

struct Rotary
{
    @disable this(this); // the delay lines share one allocation

    private Input[2] inputs; // [0] the left (or mono) input's
    private float[2] hornTones = 0; // each microphone's horn tone: a one-pole low-pass
    private Rotor horn;
    private Rotor drum;
    // A reset leaves the speeds to the next block, which starts the rotors at its switch's
    // speed with no glide (the C++ reset reads the switch).
    private bool spinning;
    private float sampleRate = 0;
    private float base = 0; // samples
    private float hornSwing = 0;
    private float drumSwing = 0;
    private RightChannel right;
    // Mono and expanded blocks feed only the left input; EffectBase lines the right one up
    // after mono blocks only (BUGS.md 05), so this effect tracks expanded ones itself.
    private bool rightBehind;

    /// Allocates the delay lines; resets.
    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        base = baseMs * sampleRate / 1000.0f;
        hornSwing = hornDesign.swingMs * sampleRate / 1000.0f;
        drumSwing = drumDesign.swingMs * sampleRate / 1000.0f;
        const length = cast(size_t)(base + max(hornSwing, drumSwing)) + 4;
        auto storage = new float[4 * length];
        inputs[0].horn = DelayLine(storage[0 .. length]);
        inputs[0].drum = DelayLine(storage[length .. 2 * length]);
        inputs[1].horn = DelayLine(storage[2 * length .. 3 * length]);
        inputs[1].drum = DelayLine(storage[3 * length .. $]);
        // Two Butterworths in a row: a Linkwitz-Riley crossover, the bands summing flat.
        const lowPass = Section.lowPass(crossoverHz, sampleRate);
        const highPass = Section.highPass(crossoverHz, sampleRate);
        foreach (index; 0 .. inputs.length) {
            inputs[index].low[] = lowPass;
            inputs[index].high[] = highPass;
        }
        reset();
    }

    void reset() @safe nothrow @nogc {
        inputs[0].clear();
        inputs[1].clear();
        hornTones[] = 0;
        horn = Rotor(0, 0);
        drum = Rotor(drumStartTurns, 0);
        spinning = false;
        rightBehind = false;
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in RotaryParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0) {
        if (!spinning) {
            // The reset's last step, disabled or not: the switch as it stands now.
            horn.speed = parameters.fast ? hornDesign.fastHz : hornDesign.slowHz;
            drum.speed = parameters.fast ? drumDesign.fastHz : drumDesign.slowHz;
            spinning = true;
        }
        if (!parameters.enabled) {
            return;
        }
        const behind = right.needsSync(routing);
        const block = settings(parameters);
        final switch (routing) {
            case Routing.mono:
                // One microphone in front.
                rightBehind = true;
                foreach (i, ref sample; left) {
                    const x = sample;
                    inputs[0].split(x);
                    sample = block.dry * x + block.wet * listen(inputs[0], hornTones[0], 0, block);
                    rightBuffer[i] = sample;
                    turn(block);
                }
                break;
            case Routing.expand:
                // One speaker, two microphones: both hear the left input's lines; the right
                // input's aren't fed.
                rightBehind = true;
                foreach (i, ref sample; left) {
                    const x = sample;
                    inputs[0].split(x);
                    sample = block.dry * x +
                             block.wet * listen(inputs[0], hornTones[0], -block.spread, block);
                    rightBuffer[i] = block.dry * x +
                                     block.wet * listen(inputs[0], hornTones[1], block.spread, block);
                    turn(block);
                }
                break;
            case Routing.stereo:
                if (behind || rightBehind) {
                    syncRight();
                }
                // Each side through its own speaker, heard by its own microphone; one pair of
                // rotors.
                foreach (i, ref sample; left) {
                    const xl = sample;
                    const xr = rightBuffer[i];
                    inputs[0].split(xl);
                    inputs[1].split(xr);
                    sample = block.dry * xl +
                             block.wet * listen(inputs[0], hornTones[0], -block.spread, block);
                    rightBuffer[i] = block.dry * xr +
                                     block.wet * listen(inputs[1], hornTones[1], block.spread, block);
                    turn(block);
                }
                break;
        }
    }

    /// The knobs, and the rotors' glides: speeding up or slowing down, from where they are.
    private Block settings(in RotaryParameters parameters) const @safe pure nothrow @nogc {
        Block block;
        const balance = clamp(parameters.balancePercent / 100.0f, 0.0f, 1.0f);
        block.hornGain = min(1.0f, 2.0f * balance);
        block.drumGain = min(1.0f, 2.0f * (1.0f - balance));
        const mix = clamp(parameters.mixPercent / 100.0f, 0.0f, 1.0f);
        block.wet = mix;
        block.dry = 1.0f - mix;
        block.spread = 0.25f * clamp(parameters.widthPercent / 100.0f, 0.0f, 1.0f); // 90° at 100 %
        block.hornTarget = parameters.fast ? hornDesign.fastHz : hornDesign.slowHz;
        block.drumTarget = parameters.fast ? drumDesign.fastHz : drumDesign.slowHz;
        block.hornGlide = glide(block.hornTarget > horn.speed ? hornDesign.upSeconds
                                                              : hornDesign.downSeconds, sampleRate);
        block.drumGlide = glide(block.drumTarget > drum.speed ? drumDesign.upSeconds
                                                              : drumDesign.downSeconds, sampleRate);
        return block;
    }

    /// One microphone at `angle` (turns) hearing `input`'s rotors; `tone` is its horn tone.
    private float listen(ref const Input input, ref float tone, float angle,
        ref const Block block) @safe nothrow @nogc {
        const hornRadians = 2.0f * pi * (horn.angle - angle);
        const drumRadians = 2.0f * pi * (drum.angle - angle);
        const facingHorn = cos(hornRadians);
        const facingDrum = cos(drumRadians);
        // Facing the microphone, the horn's mouth is nearest: the shortest delay.
        float treble = input.horn.interpolate(base - hornSwing * facingHorn);
        // Its tone: duller facing away (a one-pole low-pass, its cutoff swept in log frequency).
        const bright = 0.5f * (1.0f + facingHorn);
        const hz = hornDullHz * pow(hornBrightHz / hornDullHz, bright);
        const a = 1.0f - exp(-2.0f * pi * min(hz, 0.45f * sampleRate) / sampleRate);
        tone += a * (treble - tone);
        treble = tone * (1.0f + hornDesign.levelSwing * facingHorn);
        const bass = input.drum.interpolate(base - drumSwing * facingDrum) *
                     (1.0f + drumDesign.levelSwing * facingDrum);
        return block.hornGain * treble + block.drumGain * bass;
    }

    /// The speeds glide toward their targets; the rotors turn a sample's worth, the drum the
    /// other way round.
    private void turn(ref const Block block) @safe pure nothrow @nogc {
        horn.speed += block.hornGlide * (block.hornTarget - horn.speed);
        drum.speed += block.drumGlide * (block.drumTarget - drum.speed);
        horn.angle += horn.speed / sampleRate;
        horn.angle -= floor(horn.angle);
        drum.angle -= drum.speed / sampleRate;
        drum.angle -= floor(drum.angle);
    }

    /// A stereo input after blocks that fed only the left input: the right takes its state
    /// (plain state and same-length lines: allocation-free).
    private void syncRight() @safe nothrow @nogc {
        inputs[1].low = inputs[0].low;
        inputs[1].high = inputs[0].high;
        inputs[1].horn.copyFrom(inputs[0].horn);
        inputs[1].drum.copyFrom(inputs[0].drum);
        hornTones[1] = hornTones[0];
        rightBehind = false;
    }
}

/// One block's settings.
private struct Block
{
    float hornGain = 1;
    float drumGain = 1;
    float wet = 1;
    float dry = 0;
    float spread = 0; // turns: the stereo microphones at ∓spread
    float hornTarget = 0; // turns per second
    float drumTarget = 0;
    float hornGlide = 0; // the speeds' glide per sample
    float drumGlide = 0;
}

/// A rotor turning: its angle (turns) and speed (turns per second).
private struct Rotor
{
    float angle = 0;
    float speed = 0;
}

/// One input channel: its crossover and its rotors' delay lines.
private struct Input
{
    Section[2] low; // the drum's band
    Section[2] high; // the horn's
    DelayLine horn;
    DelayLine drum;

    void split(float x) @safe nothrow @nogc {
        drum.push(low[1].process(low[0].process(x)));
        horn.push(high[1].process(high[0].process(x)));
    }

    void clear() @safe nothrow @nogc {
        foreach (ref section; low) {
            section.clear();
        }
        foreach (ref section; high) {
            section.clear();
        }
        horn.clear();
        drum.clear();
    }
}

/// A Butterworth section of the crossover (Q = 1/√2), designed in single precision as the C++
/// effect designs it (filters.d's designs run in double), in transposed direct form II.
private struct Section
{
    float b0 = 1;
    float b1 = 0;
    float b2 = 0;
    float a1 = 0;
    float a2 = 0;
    float s1 = 0;
    float s2 = 0;

    static Section lowPass(float hz, float sampleRate) @safe pure nothrow @nogc {
        const w = 2.0f * pi * hz / sampleRate;
        const alpha = sin(w) / cast(float) SQRT2;
        const c = cos(w);
        const a0 = 1.0f + alpha;
        Section section;
        section.b0 = (1.0f - c) / 2.0f / a0;
        section.b1 = (1.0f - c) / a0;
        section.b2 = section.b0;
        section.a1 = -2.0f * c / a0;
        section.a2 = (1.0f - alpha) / a0;
        return section;
    }

    static Section highPass(float hz, float sampleRate) @safe pure nothrow @nogc {
        const w = 2.0f * pi * hz / sampleRate;
        const alpha = sin(w) / cast(float) SQRT2;
        const c = cos(w);
        const a0 = 1.0f + alpha;
        Section section;
        section.b0 = (1.0f + c) / 2.0f / a0;
        section.b1 = -(1.0f + c) / a0;
        section.b2 = section.b0;
        section.a1 = -2.0f * c / a0;
        section.a2 = (1.0f - alpha) / a0;
        return section;
    }

    float process(float x) @safe pure nothrow @nogc {
        const y = b0 * x + s1;
        s1 = b1 * x - a1 * y + s2;
        s2 = b2 * x - a2 * y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        s1 = 0;
        s2 = 0;
    }
}

/// A glide's step per sample toward its target, for a time constant of `seconds`.
private float glide(float seconds, float sampleRate) @safe pure nothrow @nogc {
    return 1.0f - exp(-1.0f / (seconds * sampleRate));
}

@safe unittest {
    float[960] input = void;
    foreach (i, ref sample; input) {
        sample = 0.5f * sin(2.0f * pi * 330.0f * i / 48_000.0f);
    }

    // Split blocks change nothing, in mono and expanded; a mono block is mirrored to the right.
    foreach (routing; [Routing.mono, Routing.expand]) {
        Rotary whole, split;
        whole.prepare(48_000);
        split.prepare(48_000);
        const RotaryParameters parameters = {enabled: true, fast: true, balancePercent: 65};
        float[960] a = input, ar = input, b = input, br = input;
        whole.process(a[], ar[], routing, parameters);
        split.process(b[0 .. 333], br[0 .. 333], routing, parameters);
        split.process(b[333 .. $], br[333 .. $], routing, parameters);
        assert(a == b && ar == br);
        assert((a == ar) == (routing == Routing.mono));
    }

    Rotary rotary;
    rotary.prepare(44_100);
    // Width 0: both microphones in front, one image.
    RotaryParameters parameters = {enabled: true, widthPercent: 0};
    float[960] left = input, right = input;
    rotary.process(left[], right[], Routing.expand, parameters);
    assert(left == right && left != input);

    // Mix 0: the dry signal.
    parameters.mixPercent = 0;
    left = input;
    right = input;
    rotary.process(left[], right[], Routing.stereo, parameters);
    assert(left == input && right == input);

    // Disabled, nothing is touched.
    parameters.enabled = false;
    float[4] untouched = 0.25f, other = 0;
    rotary.process(untouched[], other[], Routing.stereo, parameters);
    assert(untouched == [0.25f, 0.25f, 0.25f, 0.25f] && other == [0.0f, 0.0f, 0.0f, 0.0f]);
}
