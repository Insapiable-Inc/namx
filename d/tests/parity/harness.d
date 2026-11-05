module parity.harness;

import namx.dsp.core : Routing;
import std.algorithm : max;
import std.exception : enforce;
import std.math : abs, isFinite;

/// Parity cases, D side: each case renders one configured D effect over the stimulus of
/// parity.hpp and returns its largest sample difference from the C++ case of the same name.
/// A test module (one per effect, e.g. tremolo_test.d) registers its cases in a module
/// constructor:
///
///     shared static this() {
///         register("tremolo-tr2", rounding, (expected) {
///             Tremolo tremolo;
///             TremoloParameters parameters = {enabled: true, rateHz: 7};
///             return largestError(tremolo, parameters, expected);
///         });
///     }

/// Tolerances, on the largest sample difference relative to full scale. A case that needs more
/// names its own, with the reason (most often a Phobos function's last bit, which glibc
/// rounds the other way, grown by feedback).
enum float exact = 0; /// bit for bit, in both builds
enum float rounding = 2e-5f; /// last-bit differences that don't grow (a reordered sum)

static immutable double[3] rates = [44_100.0, 48_000.0, 96_000.0];
enum blocks = 128;
enum frames = 257;

float leftInput(int block, int i) @safe pure nothrow @nogc {
    return cast(float)((i + block * frames) % 97 - 48) / 64.0f;
}

float rightInput(int block, int i) @safe pure nothrow @nogc {
    return cast(float)((i + block * frames) % 53 - 26) / 64.0f;
}

bool isStereoBlock(int block) @safe pure nothrow @nogc {
    return block >= 4 && block < 9;
}

/// With `dynamic`, the input's level per block, in runs of 16 blocks: full, −40 dB, full,
/// −70 dB — so gates close, compressors recover and followers fall (parity.hpp's).
float dynamicLevel(int block) @safe pure nothrow @nogc {
    switch ((block / 16) % 4) {
        case 1:
            return 0.01f;
        case 3:
            return 0.0003f;
        default:
            return 1.0f;
    }
}

alias Render = float function(const(float)[] expected);

struct Case
{
    string name;
    float tolerance;
    Render render;
}

__gshared Case[] cases;

/// Adds a case; a name already taken is an error (the second would never run).
void register(string name, float tolerance, Render render) {
    import std.algorithm : canFind;

    if (cases.canFind!(c => c.name == name)) {
        throw new Error("duplicate parity case " ~ name);
    }
    cases ~= Case(name, tolerance, render);
}

/// Renders `effect` over the stimulus the way parity.hpp's render() runs the C++ effect —
/// prepared (so reset) at each rate, then every block, routed as the C++ engine would, the
/// input scaled by dynamicLevel() when `dynamic` — and returns the largest difference from
/// `expected`, which it must use up exactly.
float largestError(Effect, Parameters)(ref Effect effect, auto ref Parameters parameters,
    const(float)[] expected, bool expand = false, bool dynamic = false) {
    float worst = 0;
    foreach (rate; rates) {
        effect.prepare(rate);
        foreach (block; 0 .. blocks) {
            float[frames] left = void;
            float[frames] right = void;
            const level = dynamic ? dynamicLevel(block) : 1.0f;
            foreach (i; 0 .. frames) {
                left[i] = level * leftInput(block, i);
                right[i] = level * rightInput(block, i);
            }
            const stereo = isStereoBlock(block);
            if (expand && !stereo) {
                right[] = left[];
            }
            const routing = stereo ? Routing.stereo : expand ? Routing.expand : Routing.mono;
            effect.process(left[], right[], routing, parameters);
            enforce(expected.length >= 2 * frames, "the C++ case rendered fewer blocks");
            foreach (i; 0 .. frames) {
                enforce(isFinite(left[i]) && isFinite(right[i]), "a nonfinite sample");
                worst = max(worst, abs(left[i] - expected[i]), abs(right[i] - expected[frames + i]));
            }
            expected = expected[2 * frames .. $];
        }
    }
    enforce(expected.length == 0, "the C++ case rendered more blocks");
    return worst;
}
