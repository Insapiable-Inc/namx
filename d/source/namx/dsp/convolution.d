/// The cabinet's convolution: an impulse response read from a WAV, resampled to the engine's
/// rate, faded out past a second and normalized to unit energy, then played with no added
/// latency — the first taps sample by sample, the rest by FFT in partitions, a block ahead.
module namx.dsp.convolution;

import namx.dsp.core : ExpandedBlocks, RightChannel, Routing, maximumSampleRateHz,
    minimumSampleRateHz;
import namx.dsp.fft : RealFft, Spectra, Spectrum;
import namx.dsp.math : pi, cos, sin;
import namx.dsp.wav : maximumFileRateHz, minimumFileRateHz, readMono;
import std.algorithm : max, min;
import std.exception : enforce;
import std.math : abs, ceil, floor, isFinite, sqrt;

/// IRs longer than this are cut there, faded out over `tailFadeSeconds`.
private enum maximumImpulseSeconds = 1.0;
private enum tailFadeSeconds = 0.010;
/// The resampler's windowed-sinc support (input samples either side, at unity ratio).
private enum resamplerHalfWidth = 32.0;
private enum minimumSincArgument = 1e-9;
/// Below this energy an IR is left unnormalized (silence stays silence).
private enum minimumImpulseEnergy = 1e-12;
/// The taps played directly, and the partitions' size: the FFT runs once per this many samples.
private enum headFrames = 64;
private enum transformFrames = 2 * headFrames;

/// `input` from `inputRate` to `outputRate`, at most `maximum` samples: a Blackman-windowed sinc,
/// its cutoff at the lower Nyquist.
float[] resampleSinc(const(float)[] input, double inputRate, double outputRate, size_t maximum) {
    enforce(isFinite(inputRate) && isFinite(outputRate) && inputRate > 0 && outputRate > 0,
            "Resampling needs finite, positive rates");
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
            const sinc = abs(x) < minimumSincArgument ? 1 : sin(pi * x) / (pi * x);
            sum += input[k] * 2 * cutoff * sinc * blackman(u / half);
        }
        output = cast(float) sum;
    }
    return result;
}

/// The Blackman window at `x` of its half-width (0 its centre, ±1 its ends).
private double blackman(double x) @safe pure nothrow @nogc {
    return 0.42 + 0.5 * cos(pi * x) + 0.08 * cos(2 * pi * x);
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
    private RightChannel!(ExpandedBlocks.skipRight) rightState; // only stereo blocks feed it

    /// The mono WAV `path`, prepared for `targetRate`. Allocates.
    void load(string path, double targetRate) {
        auto audio = readMono(path);
        prepare(audio.samples, audio.sampleRate, targetRate);
    }

    /// `samples` at `nativeRate`, prepared for `targetRate`. Allocates.
    void prepare(const(float)[] samples, double nativeRate, double targetRate) {
        enforce(samples.length > 0, "An impulse response needs samples");
        enforce(isFinite(nativeRate) && nativeRate >= minimumFileRateHz &&
                nativeRate <= maximumFileRateHz, "An impulse response's rate is out of range");
        enforce(isFinite(targetRate) && targetRate >= minimumSampleRateHz &&
                targetRate <= maximumSampleRateHz, "The engine's rate is out of range");
        const ir = impulse(samples, nativeRate, targetRate);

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

    void reset() @safe nothrow @nogc {
        foreach (ref c; channels) {
            c.recent[] = 0;
            c.frame[] = 0;
            c.tail[] = 0;
            c.blocks.clear();
            c.headPosition = c.position = c.newest = 0;
        }
        rightState.reset();
    }

    /// The block convolved in place, `right` too in stereo (else it copies the left).
    void process(float[] left, float[] right, Routing routing) @safe nothrow @nogc
    in (left.length == right.length) {
        if (!loaded) {
            return;
        }
        if (rightState.needsSync(routing)) {
            channels[1].copyFrom(channels[0]); // only the left ran until now
        }
        const stereo = routing == Routing.stereo;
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

/// The taps the convolver plays: `samples` at `targetRate`, at most `maximumImpulseSeconds`
/// (faded out over the last `tailFadeSeconds` when they were longer), at unit energy.
private float[] impulse(const(float)[] samples, double nativeRate, double targetRate) {
    const most = cast(size_t)(maximumImpulseSeconds * targetRate);
    auto ir = nativeRate == targetRate ? samples[0 .. min(samples.length, most)].dup
                                       : resampleSinc(samples, nativeRate, targetRate, most);
    if (samples.length / nativeRate > maximumImpulseSeconds) {
        const fade = min(ir.length, cast(size_t)(tailFadeSeconds * targetRate));
        foreach (i; 0 .. fade) {
            ir[$ - fade + i] *= cast(float)(0.5 + 0.5 * cos(pi * (i + 1) / fade));
        }
    }
    double energy = 0;
    foreach (x; ir) {
        enforce(isFinite(x), "An impulse response's samples must be finite");
        energy += cast(double) x * x;
    }
    if (energy > minimumImpulseEnergy) {
        ir[] *= cast(float)(1 / sqrt(energy));
    }
    return ir;
}

/// `a` · `b` in eight interleaved partial sums: independent chains the compiler vectorizes,
/// where one running sum waits on every addition. Eight at a time, as static arrays: one bounds
/// check per eight (an indexed loop checks every element, even in a release build).
private float dot(const(float)[] a, const(float)[] b) @safe pure nothrow @nogc
in (a.length == b.length && a.length % 8 == 0) {
    float[8] partial = 0;
    for (size_t i = 0; i < a.length; i += 8) {
        const float[8] x = a[i .. i + 8];
        const float[8] y = b[i .. i + 8];
        partial[] += x[] * y[];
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
    c.process(l[], r[], Routing.mono);
    const scale = cast(float)(1 / sqrt(1.3125));
    foreach (i; 0 .. l.length) {
        const expected = i < ir.length ? ir[i] * scale : 0;
        assert(abs(l[i] - expected) < 2e-6f);
    }
    assert(l == r);
}

/// Loads IRs on the control thread and publishes them to the audio thread without blocking.
struct IRLoader
{
    @disable this(this);

    import namx.dsp.publication : Publication;

    private Publication!Convolver slot;
    private string path; // the file playing, to prepare again at another rate
    private double rate = 0; // the engine's (0 until prepared)

    /// Reads and prepares `filename` for `targetRate`, then publishes it. Allocates; throws on
    /// an unreadable or invalid file (the IR playing stays).
    void load(string filename, double targetRate) {
        auto next = new Convolver;
        next.load(filename, targetRate);
        slot.publish(next);
        path = filename;
        rate = targetRate;
    }

    /// The engine now runs at `targetRate`: the file playing is prepared again for it.
    void changeRate(double targetRate) {
        if (path.length && targetRate != rate) {
            load(path, targetRate);
        }
        rate = targetRate;
    }

    /// No IR: the cabinet passes the signal through.
    void unload() {
        slot.publish(null);
        path = null;
    }

    /// The audio thread's: clears the playing IR's histories.
    void reset() nothrow @nogc {
        if (auto current = slot.acquire()) {
            current.reset();
        }
    }

    /// Frees the IRs no block can still hold (all of them once the stream is `stopped`).
    void reclaim(bool stopped = false) {
        slot.reclaim(stopped);
    }

    /// Unloads and frees everything (the stream stopped).
    void dispose() {
        slot.dispose();
    }

    /// Runs the loaded IR over the block if `enabled`; returns whether it did (no IR, or
    /// disabled, leaves the block alone).
    bool process(float[] left, float[] right, Routing routing, bool enabled) nothrow @nogc {
        scope(exit) {
            slot.endBlock();
        }
        auto current = slot.acquire();
        if (current is null || !enabled) {
            return false;
        }
        current.process(left, right, routing);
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
        c.process(left[start .. end], right[start .. end], Routing.stereo);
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
