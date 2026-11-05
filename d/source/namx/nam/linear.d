/// NAM's Linear model: an impulse response as a model — a causal FIR,
///
///     y[n] = bias + Σ_m h[m] · x[n − m]        h[0] on the current sample.
///
/// Mono only, and only the direct form: the C++ core switches to a partitioned FFT above 1024
/// taps for speed (the same result), so a very long one runs slower here.
module namx.nam.linear;

import namx.nam.file : NamError, NamFile, number;
import namx.nam.layers : History, Weights;
import namx.nam.model : Architecture, Model;
import std.exception : enforce;
import std.json : JSONType;

@Architecture("Linear")
final class Linear : Model
{
    private float[] taps; // h[m], the current sample's first
    private float bias = 0;
    private History history;

    static Model create(ref const NamFile file) {
        const config = file.config;
        foreach (key; ["in_channels", "out_channels"]) {
            if (auto channels = key in config) {
                enforce!NamError(number(*channels) == 1, "Only mono Linear models are supported");
            }
        }
        const length = number(config["receptive_field"]);
        enforce!NamError(length >= 1 && length == cast(size_t) length, "Invalid receptive field");
        auto model = new Linear;
        model.taps = new float[cast(size_t) length];
        auto source = Weights(file.weights);
        foreach (ref tap; model.taps) {
            tap = source.next();
        }
        if (config["bias"].type == JSONType.true_) {
            model.bias = source.next();
        }
        source.expectEnd();
        model.history = History(1, model.taps.length - 1);
        return model;
    }

    override size_t prewarmSamples() const {
        return 0;
    }

    protected override void allocate(size_t frames) {
        history.prepare(frames);
    }

    override void process(const(float)[] input, float[] output) @safe nothrow @nogc {
        history.write(input);
        foreach (t, ref y; output) {
            float sum = bias;
            foreach (m, tap; taps) {
                sum += tap * history.frame(t, m)[0];
            }
            y = sum;
        }
        history.advance(input.length);
    }
}

unittest {
    import std.json : parseJSON;
    const file = NamFile.parse(parseJSON(`{"version": "0.5.4", "architecture": "Linear",
        "config": {"receptive_field": 2, "bias": true}, "weights": [1, 0.5, 0.25]}`));
    auto model = Linear.create(file);
    model.prepare(4);
    float[4] y;
    model.process([1, 0, 0, 0], y[]);
    assert(y == [1.25f, 0.75f, 0.25f, 0.25f]);
}
