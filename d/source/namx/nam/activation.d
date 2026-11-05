/// The activations NAM models use, read from a config (a name, or an object with parameters).
///
/// `Tanh` is NAM's fast rational approximation, not tanhf: NAM-X turns the core's fast tanh on
/// before loading any model, which swaps it in for every `Tanh` layer.
module namx.nam.activation;

import namx.nam.file : NamError, number;
import std.json : JSONType, JSONValue;
import std.math : abs, exp;

enum ActivationKind
{
    tanh, /// the fast approximation (also "Fasttanh")
    hardTanh,
    relu,
    leakyRelu,
    leakyHardTanh,
    sigmoid,
    silu,
    hardSwish,
    softsign,
}

/// One activation with its parameters.
struct Activation
{
    ActivationKind kind = ActivationKind.tanh;
    float negativeSlope = 0.01f; // LeakyReLU
    float minimum = -1; // LeakyHardtanh: where its two outer slopes start …
    float maximum = 1;
    float minimumSlope = 0.01f; // … and the slopes
    float maximumSlope = 0.01f;

    /// From a config: `"Tanh"`, or `{"type": "LeakyReLU", "negative_slope": 0.01}`.
    static Activation parse(JSONValue json) @safe {
        const type = json.type == JSONType.object ? json["type"].str : json.str;
        Activation activation;
        switch (type) {
            case "Tanh":
            case "Fasttanh":
                activation.kind = ActivationKind.tanh;
                break;
            case "Hardtanh":
                activation.kind = ActivationKind.hardTanh;
                break;
            case "ReLU":
                activation.kind = ActivationKind.relu;
                break;
            case "LeakyReLU":
                activation.kind = ActivationKind.leakyRelu;
                activation.negativeSlope = parameter(json, "negative_slope", 0.01f);
                break;
            case "LeakyHardtanh":
            case "LeakyHardTanh":
                activation.kind = ActivationKind.leakyHardTanh;
                activation.minimum = parameter(json, "min_val", -1);
                activation.maximum = parameter(json, "max_val", 1);
                activation.minimumSlope = parameter(json, "min_slope", 0.01f);
                activation.maximumSlope = parameter(json, "max_slope", 0.01f);
                break;
            case "Sigmoid":
                activation.kind = ActivationKind.sigmoid;
                break;
            case "SiLU":
                activation.kind = ActivationKind.silu;
                break;
            case "Hardswish":
                activation.kind = ActivationKind.hardSwish;
                break;
            case "Softsign":
                activation.kind = ActivationKind.softsign;
                break;
            default:
                throw new NamError("Activation not supported: " ~ type);
        }
        return activation;
    }
}

private float parameter(JSONValue json, string key, float otherwise) @safe {
    if (json.type == JSONType.object) {
        if (auto value = key in json) {
            return cast(float) number(*value);
        }
    }
    return otherwise;
}

/// `activation` over `values`, in place.
void apply(ref const Activation activation, float[] values) @safe pure nothrow @nogc {
    final switch (activation.kind) {
        static foreach (kind; __traits(allMembers, ActivationKind)) {
            case __traits(getMember, ActivationKind, kind):
                apply!(__traits(getMember, ActivationKind, kind))(activation, values);
                return;
        }
    }
}

/// The same, the kind known at compile time (so the loop inlines it).
void apply(ActivationKind kind)(ref const Activation activation, float[] values)
    @safe pure nothrow @nogc {
    foreach (ref x; values) {
        x = activate!kind(activation, x);
    }
}

/// One value through `kind`.
float activate(ActivationKind kind)(ref const Activation activation, float x)
    @safe pure nothrow @nogc {
    static if (kind == ActivationKind.tanh) {
        return fastTanh(x);
    } else static if (kind == ActivationKind.hardTanh) {
        const t = x < -1 ? -1 : x;
        return t > 1 ? 1 : t;
    } else static if (kind == ActivationKind.relu) {
        return x > 0 ? x : 0;
    } else static if (kind == ActivationKind.leakyRelu) {
        return x > 0 ? x : activation.negativeSlope * x;
    } else static if (kind == ActivationKind.leakyHardTanh) {
        return x < activation.minimum
                   ? (x - activation.minimum) * activation.minimumSlope + activation.minimum
                   : x > activation.maximum
                         ? (x - activation.maximum) * activation.maximumSlope + activation.maximum
                         : x;
    } else static if (kind == ActivationKind.sigmoid) {
        return sigmoid(x);
    } else static if (kind == ActivationKind.silu) {
        return x * sigmoid(x);
    } else static if (kind == ActivationKind.hardSwish) {
        const t = x + 3;
        const clipped = t < 0 ? 0 : (t > 6 ? 6 : t);
        return (x * clipped) * (1.0f / 6.0f);
    } else static if (kind == ActivationKind.softsign) {
        return x / (1.0f + abs(x));
    }
}

/// NAM's fast tanh: a rational approximation (activations.h), within ~1e-4 of tanh.
float fastTanh(float x) @safe pure nothrow @nogc {
    const ax = abs(x);
    const x2 = x * x;
    const numerator =
        x * (2.45550750702956f + 2.45550750702956f * ax +
             (0.893229853513558f + 0.821226666969744f * ax) * x2);
    const denominator =
        2.44506634652299f + (2.44506634652299f + x2) * abs(x + 0.814642734961073f * x * ax);
    return numerator / denominator;
}

private float sigmoid(float x) @safe pure nothrow @nogc {
    return 1.0f / (1.0f + exp(-x));
}

@safe unittest {
    import std.json : parseJSON;
    import std.math : isClose, tanh;
    foreach (x; [-3.0f, -0.5f, 0.0f, 0.25f, 2.0f]) {
        assert(isClose(fastTanh(x), tanh(x), 0, 2e-3));
    }
    const leaky = Activation.parse(parseJSON(`{"type": "LeakyReLU", "negative_slope": 0.2}`));
    float[3] values = [-1, 0, 2];
    apply(leaky, values[]);
    assert(values == [-0.2f, 0, 2]);
}
