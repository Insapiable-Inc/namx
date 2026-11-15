module namx.dsp.core;

import namx.dsp.math : floatPi, pi, exp, pow;
import std.algorithm : clamp, min;
import std.math : floor, isFinite;

/// What the effects share: how a block reaches them (`Routing`), the right channel's
/// bookkeeping (`RightChannel`), a delay line, and float math as the C++ does it. An effect's
/// state belongs to the audio thread; its parameters are block snapshots.

/// How a block reaches an effect (the C++ EffectBase::process dispatch):
/// `mono` — mono in, mono out, mirrored to the right slice;
/// `stereo` — a stereo input, the effect run per channel;
/// `expand` — mono in, stereo out (the effect's Stereo switch); an effect without a
/// stereo output treats it as `mono`.
enum Routing
{
    mono,
    stereo,
    expand,
}

/// What an expanded block (a mono input made stereo) does to an effect's right state.
enum ExpandedBlocks
{
    /// Nothing: the right state is neither fed nor left behind (the C++ engine's rule).
    leaveRight,
    /// Run it, as the phaser's right voice: left behind by mono blocks, it takes the left's
    /// state first (and still does at the next stereo block, as the C++).
    runRight,
    /// Skip it, so it falls behind as on a mono block: the rotary's right input, the
    /// amplifier's right model, the cabinet's right channel.
    skipRight,
}

/// Whether an effect's right-channel state is current (EffectBase::right_fed). Mono blocks
/// advance only the left state; the first block after them that runs the right state has the
/// effect copy the left state over first. Which blocks run it is `expanded`'s to say.
struct RightChannel(ExpandedBlocks expanded = ExpandedBlocks.leaveRight)
{
    private bool fed = true; // a stereo block since the last mono one
    private bool fedExpanded = true; // a stereo or expanded one (runRight)

    /// Call once per block; true when the right state must take the left's before the block.
    bool needsSync(Routing routing) @safe nothrow @nogc {
        final switch (routing) {
            case Routing.mono:
                fed = fedExpanded = false;
                return false;
            case Routing.stereo:
                const stale = !fed;
                fed = fedExpanded = true;
                return stale;
            case Routing.expand:
                static if (expanded == ExpandedBlocks.runRight) {
                    const stale = !fedExpanded;
                    fedExpanded = true;
                    return stale;
                } else {
                    static if (expanded == ExpandedBlocks.skipRight) {
                        fed = false;
                    }
                    return false;
                }
        }
    }

    /// Both channels start over together (a reset, a reorder).
    void reset() @safe nothrow @nogc {
        fed = fedExpanded = true;
    }
}

/// The latest samples, in storage the caller owns (so lifetime and allocation stay the
/// caller's): `push` the newest, read a whole delay back (`at`) or between two (`interpolate`).
struct DelayLine
{
    private float[] samples;
    private size_t next; // where the next push goes: the oldest sample

    @disable this(this);

    this(float[] storage) @safe nothrow @nogc
    in (storage.length >= 2) {
        samples = storage;
        clear();
    }

    /// Takes `other`'s samples and position (a line of the same length).
    void copyFrom(ref const DelayLine other) @safe nothrow @nogc
    in (samples.length == other.samples.length) {
        samples[] = other.samples[];
        next = other.next;
    }

    void clear() @safe nothrow @nogc {
        samples[] = 0;
        next = 0;
    }

    size_t length() const @safe pure nothrow @nogc {
        return samples.length;
    }

    void push(float sample) @safe nothrow @nogc {
        samples[next] = sample;
        ++next;
        if (next == samples.length) {
            next = 0;
        }
    }

    /// The sample about to be overwritten, `length` pushes back.
    float oldest() const @safe nothrow @nogc {
        return samples[next];
    }

    /// The sample `delay` pushes before the newest (0: the newest).
    float at(size_t delay) const @safe nothrow @nogc
    in (delay < samples.length) {
        const back = delay + 1;
        return samples[next >= back ? next - back : next + samples.length - back];
    }

    /// Linear interpolation between whole delays; the delay is held inside the line.
    float interpolate(float delay) const @safe nothrow @nogc
    in (isFinite(delay)) {
        delay = clamp(delay, 0.0f, cast(float)(samples.length - 2));
        const whole = cast(size_t) delay;
        const newer = at(whole);
        return newer + (at(whole + 1) - newer) * (delay - whole);
    }

    /// As `interpolate`, through the four neighbouring samples (third-order Lagrange): a read
    /// between samples loses far less treble (half a sample: −0.1 dB at 6 kHz of 48, where
    /// the straight line loses 0.7), which matters where the read is inside a loop. On a
    /// whole delay it is that sample. The delay is held between 1 and length − 3.
    float interpolateCubic(float delay) const @safe nothrow @nogc
    in (isFinite(delay) && samples.length >= 5) {
        delay = clamp(delay, 1.0f, cast(float)(samples.length - 3));
        const float whole = floor(delay);
        const f = delay - whole;
        const i = cast(size_t) cast(long) whole;
        const a = at(i - 1);
        const b = at(i);
        const c = at(i + 1);
        const d = at(i + 2);
        return a * (-f * (f - 1.0f) * (f - 2.0f) / 6.0f) +
               b * ((f + 1.0f) * (f - 1.0f) * (f - 2.0f) / 2.0f) +
               c * (-(f + 1.0f) * f * (f - 2.0f) / 2.0f) + d * ((f + 1.0f) * f * (f - 1.0f) / 6.0f);
    }
}

/// A hard-played guitar's peak: the level every pedal model's fit is relative to (the fits'
/// 1.0). An assumption — the pedals sat before the amp in their studies; NAM-X runs them
/// after a loudness-normalized model, where a hard pick peaks around here.
enum float referenceDbfs = -6;

/// 20·log10(2): dB per doubling of amplitude, to go between dB and log2/exp2 (cheaper than
/// log10/pow).
enum float decibelsPerDoubling = 6.0205999f;

/// A one-pole's step per sample toward its target, 1 − e^(−1/(τ·rate)), for a time constant
/// of `seconds`. Designed in double, or in float where the C++ designs it in float
/// (`stepForTime!float`: the rounding differs); never inferred from the arguments.
float stepForTime(T = double)(double seconds, double rate) @safe pure nothrow @nogc
if (is(T == float) || is(T == double)) {
    return cast(float)(1 - exp(-1 / (cast(T) seconds * cast(T) rate)));
}

/// The same for a corner at `hz`: 1 − e^(−2π·hz/rate).
float stepForCorner(T = double)(double hz, double rate) @safe pure nothrow @nogc
if (is(T == float) || is(T == double)) {
    return cast(float)(1 - poleForCorner!T(hz, rate));
}

/// A one-pole's pole for a corner at `hz`, e^(−2π·hz/rate) (a first-order high-pass's
/// coefficient); in double or float as above.
T poleForCorner(T = double)(double hz, double rate) @safe pure nothrow @nogc
if (is(T == float) || is(T == double)) {
    enum T twoPi = 2 * (is(T == float) ? floatPi : pi);
    return exp(-twoPi * cast(T) hz / cast(T) rate);
}

/// A corner held under 0.45 × the rate, where the float designs stop tracking their target.
float limitedCorner(float hz, float rate) @safe pure nothrow @nogc {
    return min(hz, 0.45f * rate);
}

/// A phase (0–1) `step` on, wrapped.
float advance(float phase, float step) @safe pure nothrow @nogc {
    phase += step;
    if (phase >= 1) {
        phase -= 1;
    }
    return phase;
}

/// The sample rates the engine runs at.
enum minimumSampleRateHz = 8000;
enum maximumSampleRateHz = 384_000; /// ditto

/// A level in dB as a gain.
float dbToGain(float db) @safe pure nothrow @nogc {
    return pow(10.0f, db / 20.0f);
}

@safe unittest {
    import std.math : isClose;
    assert(isClose(dbToGain(-6.0206f), 0.5f, 1e-4));
}

@safe unittest {
    float[4] storage;
    auto line = DelayLine(storage[]);
    foreach (i; 1 .. 7) {
        line.push(cast(float) i);
    }
    assert(line.at(0) == 6 && line.at(3) == 3 && line.oldest() == 3);
    assert(line.interpolate(0.5f) == 5.5f);
    assert(line.interpolate(-1) == 6);
    float[8] longer;
    auto cubic = DelayLine(longer[]);
    foreach (i; 1 .. 9) {
        cubic.push(cast(float) i * i);
    }
    assert(cubic.interpolateCubic(2) == cubic.at(2));
    assert(cubic.interpolateCubic(2.5f) == 30.25f); // a parabola is read exactly: 5.5²
    line.clear();
    assert(line.at(0) == 0);
}

@safe unittest {
    // The C++ engine's rule: an expanded block leaves the right state as it is.
    RightChannel!() right;
    assert(!right.needsSync(Routing.stereo));
    assert(!right.needsSync(Routing.mono));
    assert(!right.needsSync(Routing.expand));
    assert(right.needsSync(Routing.stereo));
    assert(!right.needsSync(Routing.stereo));
    right.needsSync(Routing.mono);
    right.reset();
    assert(!right.needsSync(Routing.stereo));
    // An expanded block skipping the right state leaves it behind, as a mono one does.
    RightChannel!(ExpandedBlocks.skipRight) skipping;
    assert(!skipping.needsSync(Routing.expand));
    assert(skipping.needsSync(Routing.stereo));
    // One running it catches it up after mono blocks — and so does the next stereo block.
    RightChannel!(ExpandedBlocks.runRight) running;
    running.needsSync(Routing.mono);
    assert(running.needsSync(Routing.expand));
    assert(!running.needsSync(Routing.expand));
    assert(running.needsSync(Routing.stereo));
    assert(!running.needsSync(Routing.expand));
}
