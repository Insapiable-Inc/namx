/// Running a model at its training rate inside an engine at another rate: the input resampled
/// to the model's rate, the model, its output resampled back — the official NAM plugin's way
/// (AudioDSPTools' ResamplingContainer around iPlug2's Lanczos resampler, a = 12), which NAM-X's
/// C++ used through the NAM bridge.
module namx.nam.resampler;

import namx.nam.model : Model;
import std.algorithm : max;
import std.math : PI, abs, ceil, floor, sin;

/// `model` as the engine at `engineRate` should play it: itself at its own rate, else resampled.
Model playing(Model model, double engineRate) {
    return abs(engineRate - model.sampleRate) <= 0.5 ? model : new Resampled(model, engineRate);
}

/// A model behind a pair of resamplers. Its latency is theirs (in engine samples).
final class Resampled : Model
{
    private Model inner;
    private double engineRate;
    private Lanczos toModel;
    private Lanczos toEngine;
    private float[] modelInput; // one block's samples at the model's rate
    private float[] modelOutput;
    private size_t latency;

    this(Model model, double rate) {
        inner = model;
        engineRate = rate;
        sampleRate = rate;
        hasLoudness = model.hasLoudness;
        loudnessDb = model.loudnessDb;
    }

    override size_t latencySamples() const @safe nothrow @nogc {
        return latency;
    }

    override size_t prewarmSamples() const {
        return 0; // the model warms itself; the resamplers warm up with silence
    }

    protected override void allocate(size_t frames) {
        const native = inner.sampleRate;
        // As NAM-X's C++: the model prepared for the most samples a block can give it.
        const modelFrames = cast(size_t) ceil(frames * native / engineRate) + 1;
        inner.prepare(modelFrames);
        toModel = Lanczos(cast(float) engineRate, cast(float) native, kernelTable);
        toEngine = Lanczos(cast(float) native, cast(float) engineRate, kernelTable);
        const middle = toEngine.required(1);
        latency = toModel.required(middle);
        const room = max(modelFrames, middle);
        modelInput = new float[room];
        modelOutput = new float[room];
        modelOutput[] = 0;

        // Warm up with silence: the resamplers primed so the first block yields a whole block.
        // The model isn't run: silence in, silence out.
        auto silence = new float[latency];
        silence[] = 0;
        toModel.push(silence);
        const populated = toModel.pop(modelInput[0 .. middle]);
        assert(populated == middle);
        toEngine.push(modelOutput[0 .. populated]);
    }

    override void process(const(float)[] input, float[] output) @safe nothrow @nogc {
        toModel.push(input);
        // At most this many model samples per call (the container's MaxEncapsulatedBlockSize).
        // Through a signed integer: DMD -O -inline crashes on this conversion straight to
        // size_t (an unsigned one goes through the x87; see PORTING.txt).
        const most = cast(size_t) cast(long) ceil(cast(double) input.length /
                                                  (engineRate / inner.sampleRate));
        while (toModel.required(1) == 0) {
            const count = toModel.pop(modelInput[0 .. most]);
            inner.process(modelInput[0 .. count], modelOutput[0 .. count]);
            toEngine.push(modelOutput[0 .. count]);
        }
        const yielded = toEngine.pop(output);
        // Not expected: the warm-up primes a whole block. Hold the last sample, as the C++ does.
        const last = yielded > 0 ? output[yielded - 1] : 0;
        output[yielded .. $] = last;
        toModel.renormalize();
        toEngine.renormalize();
    }
}

/// The Lanczos resampler (a = 12) from AudioDSPTools, one channel: input and output positions as
/// exact fractions of the two rates, each output a windowed-sinc read of the input history with
/// the kernel interpolated from a table.
private struct Lanczos
{
    enum a = 12;
    enum width = 2 * a;
    enum tablePoints = 8192;
    enum bufferSize = 131_072; // a power of two

    private immutable(float[width])[] values; // the kernel table's rows …
    private immutable(float[width])[] deltas; // … and each row's step to the next
    private float[] buffer; // every input twice, so a read never wraps
    private int writeAt;
    private long phaseIn;
    private long phaseOut;
    private long phaseInStep = 1;
    private long phaseOutStep = 1;
    private long denominator = 1;

    this(float inputRate, float outputRate, immutable(KernelTable) table) @safe pure nothrow {
        values = table.values;
        deltas = table.deltas;
        const input = cast(long) inputRate;
        const output = cast(long) outputRate;
        const divisor = gcd(input, output);
        phaseInStep = output / divisor;
        denominator = phaseInStep;
        phaseOutStep = input / divisor;
        buffer = new float[2 * bufferSize];
        buffer[] = 0;
    }

    /// The input samples needed before `outputs` more can be read.
    size_t required(size_t outputs) const @safe pure nothrow @nogc {
        const lacking = a + 1.0 - cast(double)(phaseIn - phaseOut - phaseOutStep * cast(long) outputs) /
                                  cast(double) denominator;
        return cast(size_t) cast(long) max(lacking + 1.0, 0.0); // see `most` in process
    }

    void push(const(float)[] input) @safe pure nothrow @nogc {
        foreach (sample; input) {
            buffer[writeAt] = sample;
            buffer[writeAt + bufferSize] = sample;
            writeAt = (writeAt + 1) & (bufferSize - 1);
            phaseIn += phaseInStep;
        }
    }

    /// Reads as many outputs as the input allows, up to `output.length`; returns how many.
    size_t pop(float[] output) @safe nothrow @nogc {
        size_t count = 0;
        while (count < output.length && phaseIn - phaseOut > denominator * (a + 1)) {
            output[count++] = read(cast(double)(phaseIn - phaseOut) / cast(double) denominator);
            phaseOut += phaseOutStep;
        }
        return count;
    }

    void renormalize() @safe pure nothrow @nogc {
        phaseIn -= phaseOut;
        phaseOut = 0;
    }

    /// The input `back` samples behind the newest, interpolated.
    private float read(double back) const @safe nothrow @nogc {
        const position = writeAt - back;
        int index = cast(int) floor(position);
        const fraction = 1.0 - (position - index);
        index = (index + bufferSize) & (bufferSize - 1);
        if (index <= a) {
            index += bufferSize; // the second copy, so the reads before it stay in the buffer
        }
        const tablePosition = fraction * tablePoints;
        const tableIndex = cast(int) tablePosition;
        const tableFraction = tablePosition - tableIndex;
        const row = values[tableIndex];
        const deltaRow = deltas[tableIndex];
        float sum = 0;
        foreach (i; 0 .. a) {
            const before = cast(float)(row[i] + deltaRow[i] * tableFraction);
            const after = cast(float)(row[a + i] + deltaRow[a + i] * tableFraction);
            sum += before * buffer[index - a + i] + after * buffer[index + i];
        }
        return sum;
    }
}

/// The Lanczos kernel at `tablePoints` + 1 fractional positions, and each step to the next.
private struct KernelTable
{
    float[Lanczos.width][] values;
    float[Lanczos.width][] deltas;
}

/// Built once, on first use (the first model prepared at another rate; the control thread).
private immutable(KernelTable) kernelTable() @trusted {
    import std.concurrency : initOnce;
    static __gshared KernelTable table;
    return cast(immutable) initOnce!table(buildTable());
}

private KernelTable buildTable() @safe pure nothrow {
    enum a = Lanczos.a;
    enum points = Lanczos.tablePoints;
    static double kernel(double x) @safe pure nothrow @nogc {
        if (abs(x) < 1e-7) {
            return 1;
        }
        return a * sin(PI * x) * sin(PI * x / a) / (PI * PI * x * x);
    }
    KernelTable table;
    table.values = new float[Lanczos.width][points + 1];
    table.deltas = new float[Lanczos.width][points + 1];
    foreach (t; 0 .. points + 1) {
        const start = cast(double) t / points;
        foreach (i; 0 .. Lanczos.width) {
            table.values[t][i] = cast(float) kernel(start + i - a);
        }
    }
    foreach (t; 0 .. points) {
        table.deltas[t][] = table.values[t + 1][] - table.values[t][];
    }
    table.deltas[points] = table.deltas[0];
    return table;
}

private long gcd(long x, long y) @safe pure nothrow @nogc {
    while (y != 0) {
        const remainder = x % y;
        x = y;
        y = remainder;
    }
    return x;
}
