/// The cabinet's convolution: an impulse response read from a WAV, resampled to the engine's
/// rate, faded out past a second and normalized to unit energy, then played with no added
/// latency — the first taps sample by sample, the rest by FFT in partitions, a block ahead.
module namx.dsp.convolution;

import namx.dsp.core : maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.fft : RealFft, Spectra, Spectrum;
import namx.dsp.wav : readMono;
import std.algorithm : max, min;
import std.exception : enforce;
import std.math : PI, abs, ceil, cos, floor, isFinite, sin, sqrt;

/// IRs longer than this are cut there, faded out over `tailFadeSeconds`.
private enum maximumImpulseSeconds = 1.0;
private enum tailFadeSeconds = 0.010;
/// The rates an IR file may have.
private enum minimumFileRateHz = 1000.0;
private enum maximumFileRateHz = 768_000.0; /// ditto
/// The resampler's windowed-sinc support (input samples either side, at unity ratio).
private enum resamplerHalfWidth = 32.0;
private enum minimumSincArgument = 1e-9;
/// Below this energy an IR is left unnormalized (silence stays silence).
private enum minimumImpulseEnergy = 1e-12;
/// Input kept past the first second for the resampler's support at the edge.
private enum sourcePaddingSamples = 64;
/// The taps played directly, and the partitions' size: the FFT runs once per this many samples.
private enum headFrames = 64;
private enum transformFrames = 2 * headFrames;

/// `input` from `inputRate` to `outputRate`, at most `maximum` samples: a Blackman-windowed sinc,
/// its cutoff at the lower Nyquist.
float[] resampleSinc(const(float)[] input, double inputRate, double outputRate, size_t maximum) {
    enforce(isFinite(inputRate) && isFinite(outputRate) && inputRate > 0 && outputRate > 0);
    if (!input.length) {
        return [];
    }
    const step = inputRate / outputRate;
    const cutoff = 0.5 * min(1.0, 1 / step);
    const half = ceil(resamplerHalfWidth * max(1.0, step));
    auto result = new float[min(maximum, cast(size_t) ceil(input.length / step))];
    foreach (i, ref output; result) {
        const t = i * step;
        const first = cast(size_t) max(0.0, ceil(t - half));
        const last = min(input.length - 1, cast(size_t) floor(t + half));
        double sum = 0;
        foreach (k; first .. last + 1) {
            const u = t - k;
            const x = 2 * cutoff * u;
            const sinc = abs(x) < minimumSincArgument ? 1 : sin(PI * x) / (PI * x);
            const window = 0.42 + 0.5 * cos(PI * u / half) + 0.08 * cos(2 * PI * u / half);
            sum += input[k] * 2 * cutoff * sinc * window;
        }
        output = cast(float) sum;
    }
    return result;
}

/// An impulse response, prepared, and its two channels' histories.
///
/// The first `headFrames` taps run directly, sample by sample. The rest starts `headFrames` in,
/// in partitions of that size (uniformly partitioned overlap-save: a ring of the past input
/// blocks' spectra, one per partition), so each block's FFT work makes the next block's output,
/// on time. Replace one only with audio stopped, or publish a whole prepared one (IRLoader).
struct Convolver
{
    @disable this(this);

    private struct Channel
    {
        float[2 * headFrames] recent = 0; // the last inputs, twice over: a read never wraps
        size_t headPosition;
        float[transformFrames] frame = 0; // the previous block, then the one filling
        size_t position; // in the filling block
        float[headFrames] tail = 0; // the partitions' output over the current block
        Spectra blocks; // the last input blocks' spectra, one per partition, …
        size_t newest; // … the newest here

        /// `other`'s state (the same IR's).
        void copyFrom(ref const Channel other) @safe nothrow @nogc {
            recent = other.recent;
            headPosition = other.headPosition;
            frame = other.frame;
            position = other.position;
            tail = other.tail;
            blocks.copyFrom(other.blocks);
            newest = other.newest;
        }
    }

    private float[headFrames] taps = 0; // the first taps, reversed: the oldest input's first
    private Spectra partitions; // the rest, partition by partition
    private RealFft fft;
    private Spectrum sum; // a block's products (shared: the channels run in turn)
    private float[transformFrames] inverse = 0; // its transform
    private Channel[2] channels;
    private bool loaded;
    private bool rightFed;
    private float[] source; // the file's samples (its first second), to prepare again at …
    private double sourceRate = 0; // … another engine rate
    private size_t sourceLength;
    private double rate = 0;

    bool isLoaded() const @safe nothrow @nogc {
        return loaded;
    }

    /// The mono WAV `path`, prepared for `targetRate`. Allocates.
    void load(string path, double targetRate) {
        auto audio = readMono(path);
        prepare(audio.samples, audio.sampleRate, targetRate);
    }

    /// `samples` at `nativeRate` (from a file `originalLength` long, if cut), prepared for
    /// `targetRate`. Allocates.
    void prepare(const(float)[] samples, double nativeRate, double targetRate,
                 size_t originalLength = 0) {
        enforce(isFinite(nativeRate) && nativeRate >= minimumFileRateHz &&
                nativeRate <= maximumFileRateHz);
        enforce(samples.length > 0 && isFinite(targetRate) && targetRate >= minimumSampleRateHz &&
                targetRate <= maximumSampleRateHz);
        if (!originalLength) {
            originalLength = samples.length;
        }
        const ir = impulse(samples, nativeRate, targetRate, originalLength);

        // Everything allocated before anything is replaced.
        // The partitions after the direct taps, the last one padded: ⌈(length − head) / head⌉.
        const count = ir.length > headFrames ? (ir.length - 1) / headFrames : 0;
        fft.prepare(transformFrames);
        auto spectra = Spectra(count, fft.bins);
        float[transformFrames] frame;
        foreach (p; 0 .. count) {
            const from = headFrames * (p + 1);
            const taken = min(headFrames, ir.length - from);
            frame[] = 0;
            frame[0 .. taken] = ir[from .. from + taken];
            fft.forward(frame[], spectra[p]);
        }
        auto left = Spectra(count, fft.bins);
        auto right = Spectra(count, fft.bins);
        auto products = Spectrum(fft.bins);
        auto kept = samples[0 .. min(samples.length,
                                     cast(size_t) ceil(nativeRate) + sourcePaddingSamples)].dup;

        source = kept;
        sourceLength = originalLength;
        sourceRate = nativeRate;
        rate = targetRate;
        partitions = spectra;
        sum = products;
        channels[0].blocks = left;
        channels[1].blocks = right;
        taps[] = 0;
        foreach (i; 0 .. min(headFrames, ir.length)) {
            taps[headFrames - 1 - i] = ir[i];
        }
        loaded = true;
        reset();
    }

    /// Prepared again for `targetRate` (from the kept source). Allocates.
    void changeRate(double targetRate) {
        if (loaded) {
            prepare(source, sourceRate, targetRate, sourceLength);
        } else {
            rate = targetRate;
        }
    }

    void unload() {
        loaded = false;
        source = null;
        partitions = Spectra.init;
        foreach (ref c; channels) {
            c.blocks = Spectra.init;
        }
    }

    void reset() @safe nothrow @nogc {
        foreach (ref c; channels) {
            c.recent[] = 0;
            c.frame[] = 0;
            c.tail[] = 0;
            c.blocks.clear();
            c.headPosition = c.position = c.newest = 0;
        }
        rightFed = false;
    }

    /// The block convolved in place, `right` too if `stereo` (else it copies the left).
    void process(float[] left, float[] right, bool stereo, bool enabled = true) @safe nothrow
        @nogc {
        assert(left.length == right.length);
        if (!loaded || !enabled) {
            return;
        }
        if (stereo && !rightFed) {
            channels[1].copyFrom(channels[0]); // only the left ran until now
        }
        rightFed = stereo;
        foreach (i; 0 .. left.length) {
            left[i] = sample(channels[0], left[i]);
            right[i] = stereo ? sample(channels[1], right[i]) : left[i];
        }
    }

    private float sample(ref Channel c, float input) @safe nothrow @nogc {
        c.recent[c.headPosition] = c.recent[c.headPosition + headFrames] = input;
        float output = dot(taps, c.recent[c.headPosition + 1 .. c.headPosition + 1 + headFrames]);
        c.headPosition = (c.headPosition + 1) % headFrames;
        if (!partitions.length) {
            return output;
        }
        output += c.tail[c.position];
        c.frame[headFrames + c.position] = input;
        if (++c.position == headFrames) {
            c.position = 0;
            convolve(c);
        }
        return output;
    }

    /// One block in: its spectrum joins the ring, every partition's product with its block is
    /// summed, and the inverse's second half (overlap-save) is the next block's tail.
    private void convolve(ref Channel c) @safe nothrow @nogc {
        const count = partitions.length;
        c.newest = c.newest + 1 == count ? 0 : c.newest + 1;
        fft.forward(c.frame[], c.blocks[c.newest]);
        c.frame[0 .. headFrames] = c.frame[headFrames .. $];
        sum.clear();
        size_t block = c.newest;
        foreach (p; 0 .. count) {
            sum.addProduct(c.blocks[block], partitions[p]);
            block = block == 0 ? count - 1 : block - 1;
        }
        fft.inverse(sum, inverse[]);
        c.tail[] = inverse[headFrames .. $] * (1.0f / transformFrames); // the inverse is unscaled
    }
}

/// The taps the convolver plays: `samples` at `targetRate`, at most a second (faded out over
/// its last `tailFadeSeconds` when the file was longer), at unit energy.
private float[] impulse(const(float)[] samples, double nativeRate, double targetRate,
                        size_t originalLength) {
    const most = cast(size_t) targetRate;
    auto ir = nativeRate == targetRate ? samples[0 .. min(samples.length, most)].dup
                                       : resampleSinc(samples, nativeRate, targetRate, most);
    if (originalLength / nativeRate > maximumImpulseSeconds) {
        const fade = min(ir.length, cast(size_t)(tailFadeSeconds * targetRate));
        foreach (i; 0 .. fade) {
            ir[$ - fade + i] *= cast(float)(0.5 + 0.5 * cos(PI * (i + 1) / fade));
        }
    }
    double energy = 0;
    foreach (x; ir) {
        enforce(isFinite(x));
        energy += cast(double) x * x;
    }
    if (energy > minimumImpulseEnergy) {
        ir[] *= cast(float)(1 / sqrt(energy));
    }
    return ir;
}

/// `a` · `b` in eight interleaved partial sums: independent chains the compiler vectorizes,
/// where one running sum waits on every addition.
private float dot(const(float)[] a, const(float)[] b) @safe pure nothrow @nogc
in (a.length == b.length && a.length % 8 == 0) {
    float[8] partial = 0;
    for (size_t i = 0; i < a.length; i += 8) {
        static foreach (lane; 0 .. 8) {
            partial[lane] += a[i + lane] * b[i + lane];
        }
    }
    return ((partial[0] + partial[4]) + (partial[1] + partial[5])) +
           ((partial[2] + partial[6]) + (partial[3] + partial[7]));
}

unittest {
    float[193] ir = 0;
    ir[0] = 1;
    ir[64] = 0.5f;
    ir[192] = -0.25f;
    Convolver c;
    c.prepare(ir[], 48000, 48000);
    float[400] l = 0;
    float[400] r = 0;
    l[0] = 1;
    c.process(l[], r[], false);
    const scale = cast(float)(1 / sqrt(1.3125));
    foreach (i; 0 .. l.length) {
        const expected = i < ir.length ? ir[i] * scale : 0;
        assert(abs(l[i] - expected) < 2e-6f);
    }
    assert(l == r);
}

/// Loads IRs on the control thread and publishes them to the audio thread without blocking.
final class IRLoader
{
    import namx.dsp.publication : Publication;

    private Publication!Convolver slot;
    private string path;
    private double rate = 48000;

    this() {
        slot = new Publication!Convolver;
    }

    bool isLoaded() nothrow @nogc {
        return slot.acquire() !is null;
    }

    void load(string filename, double targetRate) {
        auto next = new Convolver;
        next.load(filename, targetRate);
        slot.publish(next);
        path = filename;
        rate = targetRate;
    }

    void changeRate(double targetRate) {
        if (path.length && targetRate != rate) {
            load(path, targetRate);
        }
        rate = targetRate;
    }

    void unload() {
        slot.publish(null);
        path = null;
    }

    void reset() nothrow @nogc {
        if (auto current = slot.acquire()) {
            current.reset();
        }
    }

    void reclaim(bool stopped = false) {
        slot.reclaim(stopped);
    }

    void dispose() {
        slot.dispose();
    }

    /// Runs the loaded IR over the block if `enabled`; returns whether it did (no IR, or
    /// disabled, leaves the block alone).
    bool process(float[] left, float[] right, bool stereo, bool enabled = true) nothrow @nogc {
        scope(exit) {
            slot.endBlock();
        }
        auto current = slot.acquire();
        if (current is null || !enabled) {
            return false;
        }
        current.process(left, right, stereo);
        return true;
    }
}

unittest {
    float[513] ir;
    float[1024] input;
    float[1024] left;
    float[1024] right;
    double energy = 0;
    foreach (i, ref x; ir) {
        x = cast(float)(cast(int)(i % 17) - 8) / 100;
        energy += cast(double) x * x;
    }
    foreach (i, ref x; input) {
        x = cast(float)(cast(int)(i % 31) - 15) / 32;
    }
    left = input;
    right = input;
    Convolver c;
    c.prepare(ir[], 48000, 48000);
    // Non-power-of-two host blocks straddle the 64-sample convolution partitions.
    for (size_t start = 0; start < input.length; start += 37) {
        const end = min(input.length, start + 37);
        c.process(left[start .. end], right[start .. end], true);
    }
    const scale = cast(float)(1 / sqrt(energy));
    foreach (i; 0 .. input.length) {
        float reference = 0;
        foreach (k; 0 .. min(i + 1, ir.length)) {
            reference += ir[k] * scale * input[i - k];
        }
        assert(abs(reference - left[i]) < 2e-5f);
        assert(left[i] == right[i]);
    }
}
