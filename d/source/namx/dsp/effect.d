/// What an effect in the chain is, and how its parameters describe themselves.
///
/// An effect is a struct marked `@Id` (kept where it is: one that owns what another thread
/// reaches disables copying), with a `Parameters` struct, a `stereoOutput`, and three methods:
/// `prepare(rate)` or `prepare(rate, maximumFrames)` (allocates; the stream is stopped),
/// `reset()` and `process(left, right, routing, parameters)` on one block (`@nogc nothrow`).
/// `isEffect` checks all of it at compile time.
///
/// Parameters carry their own metadata: a `@Knob` on a floating-point field (or on a static
/// array of them, bounding every element) gives its range, unit and taper, and the field's
/// initializer is its default. Validation and clamping (and later presets and the UI) read it
/// from there, so a range is written once, next to the field it bounds.
///
/// The compile-time machinery lives here and in the engine's wiring only: an effect just
/// declares.
module namx.dsp.effect;

import namx.dsp.core : Routing;
import std.traits : EnumMembers, FieldNameTuple, getUDAs, hasUDA, isFloatingPoint, isStaticArray;

/// An effect's stable ID: what presets and sessions store. Never change one.
struct Id
{
    string value;
}

/// How a knob's travel maps to its value.
enum Taper
{
    linear,
    /// Equal travel, equal ratio: times and frequencies. Needs a positive range.
    logarithmic,
}

/// A continuous parameter: its label, range and unit. Its default is the field's initializer.
struct Knob
{
    string label;
    float minimum;
    float maximum;
    string unit = "";
    Taper taper = Taper.linear;
}

/// Whether an effect makes a mono input stereo.
enum StereoOutput
{
    /// Never: a mono input stays mono.
    none,
    /// When its Parameters' `stereo` switch is on.
    switchable,
    /// Always.
    always,
}

/// Whether `T` is an effect: see the module's description.
enum bool isEffect(T) = is(T == struct) && hasUDA!(T, Id) &&
                        is(T.Parameters == struct) &&
                        is(typeof(T.stereoOutput) : const StereoOutput) &&
                        hasEnabledSwitch!(T.Parameters) &&
                        (T.stereoOutput != StereoOutput.switchable ||
                         hasStereoSwitch!(T.Parameters)) &&
                        knobsAreSound!(T.Parameters) && canPrepare!T && canRun!T;

/// `T`'s stable ID.
enum string idOf(T) = getUDAs!(T, Id)[0].value;

/// Whether `T.prepare` also takes the longest block it will be given.
enum bool preparesForFrames(T) = __traits(compiles, (T effect) {
    effect.prepare(48_000.0, size_t(256));
});

/// Whether an effect with these parameters makes a mono input stereo.
bool widens(T)(ref const T.Parameters parameters) @safe pure nothrow @nogc {
    static if (T.stereoOutput == StereoOutput.switchable) {
        return parameters.stereo;
    } else {
        return T.stereoOutput == StereoOutput.always;
    }
}

/// The plumbing of an effect whose channels each run the same code: `mixin Channels;` in the
/// effect generates its `process` (and a `reset` it may replace) from what it declares —
///
///     struct Channel                        its state on one channel
///     Block configure(in Parameters)        once per block: the knobs read, shared designs
///     void run(ref Channel, float[] samples, ref const Block)        one channel, in place
///
/// or, for channels that share a clock advancing once per sample (an LFO), in place of `run`:
///
///     Frame next(ref const Block)           once per sample, before the channels
///     float tick(ref Channel, float x, ref const Block, ref const Frame)
///
/// and, for an effect with a stereo output:
///
///     void widen(float[] left, float[] right, ref const Block)     the mono input in `left`
///
/// A channel's rest state is `Channel.init` unless it has `reset()`. On the first stereo
/// block after mono ones the right channel takes the left's state (EffectBase's right_fed
/// rule): by plain copy unless it has `copyFrom(ref const Channel)`.
mixin template Channels()
{
    import namx.dsp.core : RightChannel, Routing;
    import namx.dsp.effect : StereoOutput;

    private Channel[2] channels;
    private RightChannel!() rightChannel;

    /// Both channels back to rest.
    void resetChannels()() {
        foreach (ref channel; channels) {
            static if (__traits(hasMember, Channel, "reset")) {
                channel.reset();
            } else {
                channel = Channel.init;
            }
        }
        rightChannel.reset();
    }

    void reset()() {
        resetChannels();
    }

    void process()(float[] left, float[] right, Routing routing, in Parameters parameters)
    in (left.length == right.length) {
        if (!parameters.enabled) {
            return;
        }
        const block = configure(parameters);
        static if (stereoOutput == StereoOutput.none) {
            if (routing == Routing.expand) {
                routing = Routing.mono;
            }
        }
        if (rightChannel.needsSync(routing)) {
            static if (__traits(hasMember, Channel, "copyFrom")) {
                channels[1].copyFrom(channels[0]);
            } else {
                channels[1] = channels[0];
            }
        }
        final switch (routing) {
            case Routing.mono:
                runChannels(left, null, block);
                right[] = left[];
                break;
            case Routing.stereo:
                runChannels(left, right, block);
                break;
            case Routing.expand:
                static if (stereoOutput != StereoOutput.none) {
                    widen(left, right, block);
                }
                break;
        }
    }

    /// `left` through the left channel and, unless it's null, `right` through the right.
    private void runChannels(Block)(float[] left, float[] right, ref const Block block) {
        static if (__traits(hasMember, typeof(this), "tick")) {
            if (right is null) {
                foreach (ref sample; left) {
                    const frame = next(block);
                    sample = tick(channels[0], sample, block, frame);
                }
            } else {
                foreach (i, ref sample; left) {
                    const frame = next(block);
                    sample = tick(channels[0], sample, block, frame);
                    right[i] = tick(channels[1], right[i], block, frame);
                }
            }
        } else {
            run(channels[0], left, block);
            if (right !is null) {
                run(channels[1], right, block);
            }
        }
    }
}

/// The parameters with every `@Knob` value clamped into its range, as a knob holds it.
///
/// Throws: an Exception for a value no effect may see — a nonfinite number, or an enum value
/// outside its members (a stored number cast to a mode would reach a `final switch`).
P sanitized(P)(P parameters) if (is(P == struct)) {
    import std.algorithm.comparison : among;
    import std.exception : enforce;
    static foreach (name; FieldNameTuple!P) {{
        alias Field = typeof(__traits(getMember, P, name));
        static if (is(Field == enum)) {
            enforce(__traits(getMember, parameters, name).among(EnumMembers!Field) != 0,
                    "An unknown " ~ Field.stringof ~ " in " ~ P.stringof ~ "." ~ name);
        } else static if (isFloatingPoint!Field) {
            __traits(getMember, parameters, name) =
                tamed!(P, name)(__traits(getMember, parameters, name));
        } else static if (isFloatingArray!Field) {
            foreach (ref value; __traits(getMember, parameters, name)) {
                value = tamed!(P, name)(value);
            }
        }
    }}
    return parameters;
}

/// One value of `P.name`: refused if nonfinite, clamped into its knob's range if it has one.
private V tamed(P, string name, V)(V value) {
    import std.algorithm.comparison : clamp;
    import std.exception : enforce;
    import std.math : isFinite;
    enforce(isFinite(value), "A nonfinite " ~ P.stringof ~ "." ~ name);
    static if (hasUDA!(__traits(getMember, P, name), Knob)) {
        enum knob = getUDAs!(__traits(getMember, P, name), Knob)[0];
        return clamp(value, knob.minimum, knob.maximum);
    } else {
        return value;
    }
}

/// The parameters' knobs, by field name, in declaration order.
struct KnobField
{
    string name;
    Knob knob;
}

/// ditto
enum KnobField[] knobsOf(P) = () {
    KnobField[] knobs;
    static foreach (name; FieldNameTuple!P) {
        static if (hasUDA!(__traits(getMember, P, name), Knob)) {
            knobs ~= KnobField(name, getUDAs!(__traits(getMember, P, name), Knob)[0]);
        }
    }
    return knobs;
}();

private template isFloatingArray(T) {
    static if (isStaticArray!T) {
        enum isFloatingArray = isFloatingPoint!(typeof(T.init[0]));
    } else {
        enum isFloatingArray = false;
    }
}

private enum bool hasEnabledSwitch(P) = is(typeof(P.init.enabled) == bool);

private enum bool hasStereoSwitch(P) = is(typeof(P.init.stereo) == bool);

/// Every knob is on a floating-point field (or array), its range is finite and ordered (and
/// positive on a logarithmic taper), and its default lies inside it.
private enum bool knobsAreSound(P) = () {
    import std.math : isFinite;
    bool sound = true;
    static foreach (name; FieldNameTuple!P) {
        static if (hasUDA!(__traits(getMember, P, name), Knob)) {{
            enum knob = getUDAs!(__traits(getMember, P, name), Knob)[0];
            alias Field = typeof(__traits(getMember, P, name));
            sound = sound && (isFloatingPoint!Field || isFloatingArray!Field) &&
                    isFinite(knob.minimum) && isFinite(knob.maximum) &&
                    knob.minimum < knob.maximum &&
                    (knob.taper != Taper.logarithmic || knob.minimum > 0);
            static if (isFloatingPoint!Field) {
                const initial = [__traits(getMember, P.init, name)];
            } else static if (isFloatingArray!Field) {
                const initial = __traits(getMember, P.init, name)[];
            } else {
                const float[] initial = [];
            }
            foreach (value; initial) {
                sound = sound && value >= knob.minimum && value <= knob.maximum;
            }
        }}
    }
    return sound;
}();

private enum bool canPrepare(T) = __traits(compiles, (T effect) {
    effect.prepare(48_000.0);
}) || preparesForFrames!T;

/// `reset` and `process` compile, `@nogc nothrow`.
private enum bool canRun(T) = __traits(compiles, (ref T effect, float[] buffer,
                                                  in T.Parameters parameters) @nogc nothrow {
    effect.reset();
    effect.process(buffer, buffer, Routing.mono, parameters);
});

@safe unittest {
    struct Parameters
    {
        bool enabled;
        @Knob("Rate", 0.5, 10, "Hz", Taper.logarithmic) float rateHz = 1;
        @Knob("Slider", -15, 15) double[3] sliders = 0;
        float untracked = 0;
    }

    Parameters wild = {rateHz: 50, sliders: [-20, 3, 99]};
    const tamed = sanitized(wild);
    assert(tamed.rateHz == 10 && tamed.sliders == [-15, 3, 15]);
    static assert(knobsOf!Parameters.length == 2 && knobsOf!Parameters[0].name == "rateHz");
    static assert(knobsAreSound!Parameters);

    struct Unsound
    {
        bool enabled;
        @Knob("Level", 0, 100) float level = 120;
    }

    static assert(!knobsAreSound!Unsound);

    struct Unbounded
    {
        bool enabled;
        @Knob("Rate", 1, float.infinity) float rateHz = 5;
    }

    static assert(!knobsAreSound!Unbounded);

    enum Mode
    {
        first = 1,
        second,
    }

    struct Moded
    {
        bool enabled;
        Mode mode = Mode.first;
    }

    import std.exception : assertThrown;
    Moded stored = {mode: cast(Mode) 0}; // a preset's number from before the modes moved
    assertThrown(sanitized(stored));
    Parameters infinite = {rateHz: float.infinity};
    assertThrown(sanitized(infinite));
}
