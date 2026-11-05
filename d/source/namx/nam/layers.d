/// The building blocks every NAM architecture is made of — a dense (1×1) layer and a dilated
/// causal convolution with its history — and how a model's weights reach them.
///
/// A model is one flat array of weights, consumed front to back. A layer declares the tensors
/// it reads as `@weights` fields, in the order the file stores them; `load` walks those fields,
/// so the struct is the file's layout and can't drift from it. Matrices are stored column by
/// column (each input's column of weights contiguous), so a layer runs as a sum of scaled
/// columns: vectorizable whatever its size.
module namx.nam.layers;

import namx.nam.file : NamError;
import std.exception : enforce;
import std.traits : FieldNameTuple, hasUDA, isDynamicArray;

/// The model's weights, front to back.
struct Weights
{
    private const(float)[] remaining;

    this(const(float)[] all) @safe pure nothrow @nogc {
        remaining = all;
    }

    float next() @safe {
        enforce!NamError(remaining.length > 0, "The model has fewer weights than its config needs");
        const value = remaining[0];
        remaining = remaining[1 .. $];
        return value;
    }

    /// Every weight was used.
    void expectEnd() @safe {
        enforce!NamError(remaining.length == 0, "The model has more weights than its config needs");
    }
}

/// Marks a field whose values come from the weights, in declaration order.
enum weights;

/// Reads `layer`'s `@weights` fields from `source`, in declaration order: a float, anything with
/// its own `load(ref Weights)` (a Dense, a Convolution), an array of those, or a struct with
/// `@weights` fields of its own.
void load(T)(ref T layer, ref Weights source) {
    static foreach (name; FieldNameTuple!T) {
        static if (hasUDA!(__traits(getMember, T, name), weights)) {
            loadField(__traits(getMember, layer, name), source);
        }
    }
}

private void loadField(F)(ref F field, ref Weights source) {
    static if (is(F == float)) {
        field = source.next();
    } else static if (__traits(hasMember, F, "load")) {
        field.load(source);
    } else static if (isDynamicArray!F) {
        foreach (ref element; field) {
            loadField(element, source);
        }
    } else static if (is(F == struct)) {
        load(field, source);
    } else {
        static assert(false, "No weights for a " ~ F.stringof);
    }
}

/// A dense layer applied to each frame: out = W·in (+ b). Stored as PyTorch writes it: W row by
/// row (for each output, every input), then the biases.
struct Dense
{
    size_t inputs;
    size_t outputs;
    private float[] columns; // W[o, i] at i * outputs + o
    private float[] bias; // empty: none

    this(size_t inputCount, size_t outputCount, bool withBias) @safe pure nothrow {
        inputs = inputCount;
        outputs = outputCount;
        columns = new float[inputs * outputs];
        bias = withBias ? new float[outputs] : null;
    }

    void load(ref Weights source) @safe {
        foreach (o; 0 .. outputs) {
            foreach (i; 0 .. inputs) {
                columns[i * outputs + o] = source.next();
            }
        }
        foreach (ref b; bias) {
            b = source.next();
        }
    }

    /// `y` (outputs) = W·`x` (inputs) + b.
    void apply(const(float)[] x, float[] y) const @safe pure nothrow @nogc
    in (x.length == inputs && y.length == outputs) {
        y[] = 0;
        foreach (i, value; x) {
            y[] += columns[i * outputs .. (i + 1) * outputs] * value;
        }
        if (bias.length) {
            y[] += bias[];
        }
    }

    /// `y` += W·`x` + b.
    void accumulate(const(float)[] x, float[] y) const @safe pure nothrow @nogc
    in (x.length == inputs && y.length == outputs) {
        foreach (i, value; x) {
            y[] += columns[i * outputs .. (i + 1) * outputs] * value;
        }
        if (bias.length) {
            y[] += bias[];
        }
    }
}

/// The frames a convolution has seen: `channels` per frame, the newest block after the last
/// `lookback` frames, rewound (the lookback copied to the front) when the next block wouldn't fit.
struct History
{
    private size_t channels;
    private size_t lookback;
    private float[] frames;
    private size_t writeAt; // the frame the next block starts at

    this(size_t channelCount, size_t lookbackFrames) @safe pure nothrow {
        channels = channelCount;
        lookback = lookbackFrames;
    }

    /// Room for blocks of up to `maximumFrames`; all silence.
    void prepare(size_t maximumFrames) @safe pure nothrow {
        frames = new float[channels * (2 * lookback + maximumFrames)];
        clear();
    }

    void clear() @safe pure nothrow @nogc {
        frames[] = 0;
        writeAt = lookback;
    }

    /// The block's frames join the history (`block` is `channels` × frames, frame by frame).
    void write(const(float)[] block) @safe pure nothrow @nogc
    in (block.length % channels == 0) {
        const count = block.length / channels;
        if ((writeAt + count) * channels > frames.length) {
            frames[0 .. lookback * channels] =
                frames[(writeAt - lookback) * channels .. writeAt * channels];
            writeAt = lookback;
        }
        frames[writeAt * channels .. (writeAt + count) * channels] = block[];
    }

    /// The frame `lag` frames before the block's frame `t` (after `write`, before `advance`).
    const(float)[] frame(size_t t, size_t lag) const @safe pure nothrow @nogc
    in (lag <= lookback) {
        const at = writeAt + t - lag;
        return frames[at * channels .. (at + 1) * channels];
    }

    void advance(size_t count) @safe pure nothrow @nogc {
        writeAt += count;
    }
}

/// A dilated causal convolution: y[t] = b + Σ_k W_k · x[t − dilation·(K − 1 − k)] — tap 0 is the
/// oldest. Stored as PyTorch writes it: for each output, each input, each tap; then the biases.
struct Convolution
{
    size_t inputs;
    size_t outputs;
    size_t kernel;
    size_t dilation;
    private float[][] taps; // per tap, W_k[o, i] at i * outputs + o
    private float[] bias; // empty: none
    private History history;

    this(size_t inputCount, size_t outputCount, size_t kernelSize, size_t dilationFrames,
        bool withBias) @safe pure nothrow {
        inputs = inputCount;
        outputs = outputCount;
        kernel = kernelSize;
        dilation = dilationFrames;
        taps = new float[][kernel];
        foreach (ref tap; taps) {
            tap = new float[inputs * outputs];
        }
        bias = withBias ? new float[outputs] : null;
        history = History(inputs, receptiveField);
    }

    /// How many frames back the oldest tap reads.
    size_t receptiveField() const @safe pure nothrow @nogc {
        return dilation * (kernel - 1);
    }

    void load(ref Weights source) @safe {
        foreach (o; 0 .. outputs) {
            foreach (i; 0 .. inputs) {
                foreach (k; 0 .. kernel) {
                    taps[k][i * outputs + o] = source.next();
                }
            }
        }
        foreach (ref b; bias) {
            b = source.next();
        }
    }

    void prepare(size_t maximumFrames) @safe pure nothrow {
        history.prepare(maximumFrames);
    }

    void clear() @safe pure nothrow @nogc {
        history.clear();
    }

    /// `y` (outputs × frames) from `x` (inputs × frames), the history carried on.
    void process(const(float)[] x, float[] y) @safe pure nothrow @nogc
    in (x.length % inputs == 0 && y.length == x.length / inputs * outputs) {
        const count = x.length / inputs;
        history.write(x);
        foreach (t; 0 .. count) {
            auto frame = y[t * outputs .. (t + 1) * outputs];
            frame[] = 0;
            foreach (k, tap; taps) {
                const source = history.frame(t, dilation * (kernel - 1 - k));
                foreach (i, value; source) {
                    frame[] += tap[i * outputs .. (i + 1) * outputs] * value;
                }
            }
            if (bias.length) {
                frame[] += bias[];
            }
        }
        history.advance(count);
    }
}

@safe unittest {
    // A dense layer's weights, row by row; a convolution's tap 0 is the oldest.
    float[] all = [1, 2, 3, 4, 5, 6, 0.5f]; // W = [[1, 2], [3, 4], [5, 6]], then nothing
    auto source = Weights(all[0 .. 6]);
    auto dense = Dense(2, 3, false);
    dense.load(source);
    source.expectEnd();
    float[3] y;
    dense.apply([1, 10], y[]);
    assert(y == [21, 43, 65]);

    auto taps = Weights([1, 10, 0.5f]); // one input, one output, K = 2: W_0 = 1, W_1 = 10, b
    auto convolution = Convolution(1, 1, 2, 3, true);
    convolution.load(taps);
    convolution.prepare(8);
    float[5] x = [1, 0, 0, 0, 0];
    float[5] y5;
    convolution.process(x[], y5[]);
    assert(y5 == [10.5f, 0.5f, 0.5f, 1.5f, 0.5f]); // the newest tap now, the oldest 3 frames later
}
