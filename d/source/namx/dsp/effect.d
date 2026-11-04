/// What an effect in the chain is, and how its parameters describe themselves.
///
/// An effect is a struct marked `@Id` with a nested `Parameters` struct and three methods:
/// `prepare(rate)` (allocates; the stream is stopped), `reset()` and
/// `process(left, right, routing, parameters)` on one block (`@nogc nothrow`). `isEffect`
/// checks all of it at compile time.
///
/// Parameters carry their own metadata: a `@Knob` on a float field gives its range, unit and
/// taper, and the field's initializer is its default. Validation, clamping and (later) presets
/// and the UI read it from there, so a range is written once, next to the field it bounds.
module namx.dsp.effect;

import namx.dsp.core : Routing;
import std.traits : EnumMembers, FieldNameTuple, getUDAs, hasUDA, isFloatingPoint;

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
enum bool isEffect(T) = is(T == struct) && hasUDA!(T, Id) && is(T.Parameters == struct) &&
                        is(typeof(T.stereoOutput) : const StereoOutput) &&
                        hasEnabledSwitch!(T.Parameters) &&
                        (T.stereoOutput != StereoOutput.switchable ||
                         hasStereoSwitch!(T.Parameters)) &&
                        knobsAreSound!(T.Parameters) && canRun!T;

/// `T`'s stable ID.
enum string idOf(T) = getUDAs!(T, Id)[0].value;

/// The parameters with every `@Knob` field clamped into its range, as a knob holds it.
///
/// Throws: an Exception for a value no effect may see — a nonfinite number, or an enum value
/// outside its members (a stored number cast to a mode would reach a `final switch`).
P sanitized(P)(P parameters) if (is(P == struct)) {
    import std.algorithm.comparison : among, clamp;
    import std.exception : enforce;
    import std.math : isFinite;
    static foreach (name; FieldNameTuple!P) {{
        alias Field = typeof(__traits(getMember, P, name));
        static if (is(Field == enum)) {
            enforce(__traits(getMember, parameters, name).among(EnumMembers!Field) != 0,
                    "An unknown " ~ Field.stringof ~ " in " ~ P.stringof ~ "." ~ name);
        } else static if (isFloatingPoint!Field) {
            enforce(isFinite(__traits(getMember, parameters, name)),
                    "A nonfinite " ~ P.stringof ~ "." ~ name);
            static if (hasUDA!(__traits(getMember, P, name), Knob)) {
                enum knob = getUDAs!(__traits(getMember, P, name), Knob)[0];
                __traits(getMember, parameters, name) =
                    clamp(__traits(getMember, parameters, name), knob.minimum, knob.maximum);
            }
        }
    }}
    return parameters;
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

private enum bool hasEnabledSwitch(P) = is(typeof(P.init.enabled) == bool);

private enum bool hasStereoSwitch(P) = is(typeof(P.init.stereo) == bool);

/// Every knob is on a float field, its range is ordered (and positive on a logarithmic
/// taper), and its default lies inside it.
private enum bool knobsAreSound(P) = () {
    bool sound = true;
    static foreach (name; FieldNameTuple!P) {
        static if (hasUDA!(__traits(getMember, P, name), Knob)) {{
            enum knob = getUDAs!(__traits(getMember, P, name), Knob)[0];
            enum initial = __traits(getMember, P.init, name);
            sound = sound && is(typeof(initial) == float) && knob.minimum < knob.maximum &&
                    (knob.taper != Taper.logarithmic || knob.minimum > 0) &&
                    initial >= knob.minimum && initial <= knob.maximum;
        }}
    }
    return sound;
}();

private enum bool canRun(T) = __traits(compiles, (ref T effect, float[] buffer,
                                                  in T.Parameters parameters) {
    effect.prepare(48_000.0);
    effect.reset();
    effect.process(buffer, buffer, Routing.mono, parameters);
}) && __traits(compiles, (ref T effect, float[] buffer, in T.Parameters parameters) @nogc nothrow {
    effect.reset();
    effect.process(buffer, buffer, Routing.mono, parameters);
});

@safe unittest {
    struct Parameters
    {
        bool enabled;
        @Knob("Rate", 0.5, 10, "Hz", Taper.logarithmic) float rateHz = 1;
        float untracked = 0;
    }

    Parameters wild = {rateHz: 50};
    assert(sanitized(wild).rateHz == 10);
    static assert(knobsOf!Parameters.length == 1 && knobsOf!Parameters[0].name == "rateHz");
    static assert(knobsAreSound!Parameters);

    struct Unsound
    {
        bool enabled;
        @Knob("Level", 0, 100) float level = 120;
    }

    static assert(!knobsAreSound!Unsound);
}
