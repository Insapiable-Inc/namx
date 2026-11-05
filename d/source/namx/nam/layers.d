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
import std.meta : AliasSeq;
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

    /// `y` (outputs) = b + W·`x` (inputs).
    void apply(const(float)[] x, float[] y) const @safe pure nothrow @nogc {
        byWidth!applyAs(outputs, this, x, y);
    }

    /// `y` += W·`x` (+ b).
    void accumulate(const(float)[] x, float[] y) const @safe pure nothrow @nogc {
        byWidth!accumulateAs(outputs, this, x, y);
    }
}

/// `y` = b + W·`x`, `width` (the outputs) and `inputs` known at compile time (0: at run time).
void applyAs(size_t width, size_t inputs = 0)(ref const Dense dense, const(float)[] x, float[] y)
    @safe pure nothrow @nogc
in (x.length == dense.inputs && y.length == dense.outputs) {
    static if (width) {
        auto sums = Sums!width(dense.bias);
        sums.add!inputs(dense.columns, x);
        y[0 .. width] = sums.total[];
    } else {
        if (dense.bias.length) {
            y[] = dense.bias[];
        } else {
            y[] = 0;
        }
        multiplyAdd(dense.columns, x, y);
    }
}

/// `y` += W·`x` (+ b), the same way.
void accumulateAs(size_t width, size_t inputs = 0)(ref const Dense dense, const(float)[] x,
    float[] y)
    @safe pure nothrow @nogc
in (x.length == dense.inputs && y.length == dense.outputs) {
    multiplyAdd!(width, inputs)(dense.columns, x, y);
    if (dense.bias.length) {
        y[] += dense.bias[];
    }
}

/// The output widths the kernels are compiled for (the layers of the models in use: A2's 3 and 8,
/// A1's 16, 12, 10, 8 and 6, 32, and the heads' 1); any other width runs the same code sized at
/// run time.
alias compiledWidths = AliasSeq!(1, 3, 6, 8, 10, 12, 16, 32);

/// `run!width(arguments)` with `width` known at compile time when it is one of `compiledWidths`,
/// else `run!0(arguments)`.
auto byWidth(alias run, Arguments...)(size_t width, auto ref Arguments arguments) {
    switch (width) {
        static foreach (compiled; compiledWidths) {
            case compiled:
                return run!compiled(arguments);
        }
        default:
            return run!0(arguments);
    }
}

/// `y` += W·`x`, W given column by column (each input's `y.length` weights together): each
/// input's column scaled and added in turn. With `width` (y's length) known at compile time the
/// loops unroll and vectorize, the sums kept in registers (`Sums`); with `inputs` known too, the
/// input loop unrolls as well.
void multiplyAdd(size_t width = 0, size_t inputs = 0)(const(float)[] columns, const(float)[] x,
    float[] y)
    @safe pure nothrow @nogc
in (columns.length == x.length * y.length) {
    static if (width) {
        auto sums = Sums!width(y);
        sums.add!inputs(columns, x);
        y[0 .. width] = sums.total[];
    } else {
        foreach (i, value; x) {
            y[] += columns[i * y.length .. (i + 1) * y.length] * value;
        }
    }
}

/// A frame's `width` sums, kept as local partial sums: nothing can alias them, so they stay in
/// registers, and several independent ones keep a narrow layer from waiting on its own
/// multiply-adds (one 8-wide sum would be a single chain of dependent FMAs). `total` adds them
/// up once, at the end. Inlined, or the sums would live in memory.
struct Sums(size_t width)
{
    enum chains = width <= 8 ? 4 : width < 16 ? 2 : 1;
    private float[width][chains] partial = 0;

    /// Starting from `start` (`width` values; empty: zero).
    pragma(inline, true)
    this(const(float)[] start) @safe pure nothrow @nogc {
        if (start.length) {
            partial[0] = start[0 .. width];
        }
    }

    /// += W·x, W column by column (x.length columns of `width`; `inputs` of them, when known at
    /// compile time).
    pragma(inline, true)
    void add(size_t inputs = 0)(const(float)[] columns, const(float)[] x) @safe pure nothrow @nogc
    in (!inputs || x.length == inputs) {
        static if (inputs) {
            static foreach (i; 0 .. inputs) {
                addColumn!(i % chains)(columns, x, i);
            }
            return;
        }
        size_t i = 0;
        for (; i + chains <= x.length; i += chains) {
            static foreach (chain; 0 .. chains) {
                addColumn!chain(columns, x, i + chain);
            }
        }
        for (; i < x.length; ++i) {
            addColumn!0(columns, x, i);
        }
    }

    pragma(inline, true)
    private void addColumn(size_t chain)(const(float)[] columns, const(float)[] x, size_t i)
        @safe pure nothrow @nogc {
        const value = x[i];
        const column = columns[i * width .. (i + 1) * width];
        foreach (o; 0 .. width) {
            partial[chain][o] += column[o] * value;
        }
    }

    pragma(inline, true)
    float[width] total() const @safe pure nothrow @nogc {
        float[width] sum = partial[0];
        foreach (chain; 1 .. chains) {
            sum[] += partial[chain][];
        }
        return sum;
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
        byWidth!processAs(outputs, this, x, y);
    }

    /// The block (inputs × frames) joins the history; then `frame` each of its frames, then
    /// `advance` past them.
    void write(const(float)[] x) @safe pure nothrow @nogc {
        history.write(x);
    }

    /// ditto
    void advance(size_t count) @safe pure nothrow @nogc {
        history.advance(count);
    }

}

/// `process`, `width` (the outputs) known at compile time (0: at run time).
void processAs(size_t width)(ref Convolution conv, const(float)[] x, float[] y)
    @safe pure nothrow @nogc {
    const count = x.length / conv.inputs;
    conv.write(x);
    foreach (t; 0 .. count) {
        frameAs!width(conv, t, y[t * conv.outputs .. (t + 1) * conv.outputs]);
    }
    conv.advance(count);
}

/// `y` = the block's frame `t` (after `write`): b + Σ_k W_k · x[t − dilation·(K − 1 − k)], `width`
/// (the outputs) and `inputs` known at compile time (0: at run time).
void frameAs(size_t width, size_t inputs = 0)(ref const Convolution conv, size_t t, float[] y)
    @safe pure nothrow @nogc
in (y.length == conv.outputs) {
    static if (width) {
        auto sums = Sums!width(conv.bias); // every tap into the same partial sums, totalled once
        foreach (k, tap; conv.taps) {
            sums.add!inputs(tap, conv.history.frame(t, conv.dilation * (conv.kernel - 1 - k)));
        }
        y[0 .. width] = sums.total[];
    } else {
        if (conv.bias.length) {
            y[] = conv.bias[];
        } else {
            y[] = 0;
        }
        foreach (k, tap; conv.taps) {
            multiplyAdd(tap, conv.history.frame(t, conv.dilation * (conv.kernel - 1 - k)), y);
        }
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
