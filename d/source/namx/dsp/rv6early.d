module namx.dsp.rv6early;

import namx.dsp.core : dbToGain;
import namx.dsp.data : load;
import namx.dsp.knobs : clockPositions, knobMap;
import namx.dsp.rv6tanks : Wet;
import std.algorithm : countUntil, max, min;
import std.complex : Complex, conj;
import std.math : abs, ceil, cos, exp, floor, sin, PI, isFinite;

/// A measured early response: the Boss RV-6's wet over its first few hundred milliseconds
/// (tools/capture/rv6_early.py; captures/boss/rv-6/README.md → In NAM-X), re the dry at Level
/// and Time noon, as int16 taps times `scale`, outputs A and B. Already windowed: zero before
/// the offset, a raised-cosine fade in over fadeInSamples and out over the last fadeOutSamples.
/// Each mode's is data (`measuredStart`).
struct EarlyKernel
{
    immutable(short)[] a; // the taps from offsetSamples on
    immutable(short)[] b;
    size_t offsetSamples; // the first stored tap's delay
    size_t fadeInSamples;
    size_t fadeOutSamples;
    float scale = 0;
    float rateHz = 48_000; // the taps' rate (the samples above are at it)
    float decayFromMs = 0; // where Time's extra decay starts
    float[5] levelDb = 0; // its level at the Time knob's positions (noon 0), fitted

    bool empty() const @safe pure nothrow @nogc {
        return a.length == 0;
    }

    /// How long the engine renders its own response for the kernel at `sampleRate`: the
    /// kernel's span, and the resampler's reach after it.
    size_t spanFrames(double sampleRate) const @safe pure nothrow @nogc {
        const seconds = cast(double)(offsetSamples + a.length) / cast(double) rateHz;
        return cast(size_t) ceil(seconds * sampleRate) + 2 * resamplerHalfWidth;
    }
}

/// Where a mode's measured start sits: its taps in rv6-early.bin (int16, little-endian; A's
/// `taps`, then B's, from `tapsFrom`) and the kernel's other fields, as rv6-early.json lists
/// them (both written by d/tools/generate_rv6_data.py).
private struct StoredStart
{
    string mode;
    size_t tapsFrom;
    size_t taps;
    size_t offsetSamples;
    size_t fadeInSamples;
    size_t fadeOutSamples;
    float scale = 0;
    float rateHz = 0;
    float decayFromMs = 0;
    float[5] levelDb = 0;
}

private static immutable StoredStart[] storedStarts = load!(StoredStart[], "rv6-early.json")();
private static immutable string startBytes = import("rv6-early.bin");

/// Every mode's taps, decoded at startup.
private immutable short[] startTaps;

shared static this() {
    auto taps = new short[startBytes.length / 2];
    foreach (i, ref tap; taps) {
        tap = cast(short)(startBytes[2 * i] | startBytes[2 * i + 1] << 8);
    }
    startTaps = cast(immutable) taps;
}

/// `mode`'s measured start (Spring, Plate, Hall, Room); an empty kernel for the others.
EarlyKernel measuredStart(string mode) @safe nothrow {
    foreach (ref stored; storedStarts) {
        if (stored.mode == mode) {
            const b = stored.tapsFrom + stored.taps;
            return EarlyKernel(startTaps[stored.tapsFrom .. b], startTaps[b .. b + stored.taps],
                               stored.offsetSamples, stored.fadeInSamples, stored.fadeOutSamples,
                               stored.scale, stored.rateHz, stored.decayFromMs, stored.levelDb);
        }
    }
    return EarlyKernel.init;
}

/// 3 ln 10: the nepers an RT60 decays by (60 dB).
private enum float nepersPerRt60 = 6.9078f;

/// The early response played by convolution: the kernel is the measured response (over the
/// mode's gain, as the tank's output is before it) less the engine's own tank over the same
/// window, at the engine's rate — tank plus kernel is the pedal there, and the tank alone
/// after. Uniformly partitioned (blocks of 256 samples, transforms of twice that): each
/// block's work makes the next block's output, on time because the kernel's first block is
/// silent (its wet starts tens of milliseconds in); leading silent partitions are skipped.
/// Time reshapes the kernel by partition: each one weighted by exp(−Δα (t − decayFrom)), Δα
/// the faster (or slower) decay the tank gets at that Time, and by the kernel's own level
/// there, so the measured start follows the knob as the pedal's does. Mono in, A and B out,
/// one sample at a time; prepare() allocates, the rest doesn't.
struct EarlyResponse
{
    private enum blockFrames = 256;
    private enum bins = blockFrames + 1; // a real block's spectrum, DC to Nyquist

    private Fft fft;
    private Spectra[2] kernelSpectra; // per output: each partition's bins
    private Spectra inputSpectra; // the last `ring` input blocks' bins, the newest at `newest`
    private Spectra[2] sums; // per output: the next block's bins
    private Complex!float[] work; // a transform's frame
    private float[] frame; // the last two input blocks
    private float[][2] outputs; // per output: the block being played
    private float[] weights; // per partition: Time's
    private float[] partSeconds; // per partition: its taps' centre
    private size_t parts; // the kernel's partitions, from the first that isn't silent
    private size_t lead; // the silent partitions skipped
    private size_t ring = 1;
    private size_t newest;
    private size_t position; // in the block
    private float decayFromSeconds = 0;
    private float[5] levelDb = 0;

    /// `tankA`, `tankB`: the mode's own (coloured) impulse response at `sampleRate`, at noon,
    /// over at least the kernel's span. `wetGain`: the mode's gain, which the measured response
    /// includes and the tank's doesn't.
    void prepare(double sampleRate, ref const EarlyKernel kernel, float wetGain,
        const(float)[] tankA, const(float)[] tankB) @safe nothrow
    in (isFinite(sampleRate) && sampleRate > 0 && wetGain > 0) {
        parts = 0;
        lead = 0;
        ring = 1;
        if (kernel.empty) {
            weights = null;
            reset();
            return;
        }
        float[][2] taps = [resampled(kernel, kernel.a, sampleRate),
                           resampled(kernel, kernel.b, sampleRate)];
        subtractTank(taps[0], tankA, kernel, sampleRate, wetGain);
        subtractTank(taps[1], tankB, kernel, sampleRate, wetGain);

        size_t first = taps[0].length;
        foreach (side; taps) {
            const nonzero = side.countUntil!(v => v != 0);
            if (nonzero >= 0) {
                first = min(first, cast(size_t) nonzero);
            }
        }
        // The output is a block late: the first block of taps must be silent.
        assert(first >= blockFrames, "an early kernel that starts in its first block");
        const length = max(taps[0].length, taps[1].length);
        // Partition j holds taps [256 (1 + lead + j), 256 (2 + lead + j)).
        lead = first >= 2 * blockFrames ? first / blockFrames - 1 : 0;
        const start = blockFrames * (1 + lead);
        parts = length > start ? (length - start + blockFrames - 1) / blockFrames : 0;
        ring = max(parts + lead, 1);

        fft.prepare(2 * blockFrames);
        work = new Complex!float[2 * blockFrames];
        foreach (side, ref spectra; kernelSpectra) {
            spectra = Spectra(parts * bins);
            foreach (p; 0 .. parts) {
                const from = start + blockFrames * p;
                work[] = Complex!float(0, 0);
                foreach (i; 0 .. blockFrames) {
                    if (from + i < taps[side].length) {
                        work[i] = Complex!float(taps[side][from + i], 0);
                    }
                }
                fft.transform(work, false);
                spectra.store(p, work[0 .. bins]);
            }
            sums[side] = Spectra(bins);
            outputs[side] = new float[blockFrames];
        }
        inputSpectra = Spectra(ring * bins);
        frame = new float[2 * blockFrames];
        weights = new float[parts];
        weights[] = 1;
        partSeconds = new float[parts];
        foreach (p, ref seconds; partSeconds) {
            seconds = cast(float)(blockFrames * (lead + p) + blockFrames * 3 / 2) /
                      cast(float) sampleRate;
        }
        decayFromSeconds = kernel.decayFromMs / 1000.0f;
        levelDb = kernel.levelDb;
        reset();
    }

    void reset() @safe nothrow @nogc {
        inputSpectra.clear();
        frame[] = 0;
        foreach (side; outputs) {
            side[] = 0;
        }
        newest = 0;
        position = 0;
    }

    bool empty() const @safe pure nothrow @nogc {
        return parts == 0;
    }

    /// Time at `time` (a fraction of the knob's turn), where the tank's RT60 at 1 kHz is
    /// `rt60` against `noonRt60` at noon, when the kernel was measured: its decay re its own
    /// that much faster (or slower), its level the fitted one there.
    void setTime(float time, float rt60, float noonRt60) @safe nothrow @nogc {
        const extra = nepersPerRt60 * (1.0f / rt60 - 1.0f / noonRt60); // nepers per second
        const gain = dbToGain(knobMap(clockPositions, levelDb, time));
        foreach (p, ref weight; weights) {
            weight = gain * exp(-extra * max(0.0f, partSeconds[p] - decayFromSeconds));
        }
    }

    Wet process(float x) @safe nothrow @nogc
    in (!empty) {
        const wet = Wet(outputs[0][position], outputs[1][position]);
        frame[blockFrames + position] = x;
        if (++position == blockFrames) {
            convolve();
            position = 0;
        }
        return wet;
    }

    /// One block in: its spectrum joins the ring; every partition's product, weighted, is
    /// summed per output; the inverse transforms' second halves are the next block.
    private void convolve() @safe nothrow @nogc {
        newest = newest + 1 == ring ? 0 : newest + 1;
        foreach (i, ref value; work) {
            value = Complex!float(frame[i], 0);
        }
        fft.transform(work, false);
        inputSpectra.store(newest, work[0 .. bins]);
        frame[0 .. blockFrames] = frame[blockFrames .. $];

        foreach (ref sum; sums) {
            sum.clear();
        }
        size_t index = (newest + ring - lead % ring) % ring;
        foreach (p; 0 .. parts) {
            // Every bin's complex product, weighted: whole arrays at a time (vectorized).
            const weight = weights[p];
            const xRe = inputSpectra.re[index * bins .. (index + 1) * bins];
            const xIm = inputSpectra.im[index * bins .. (index + 1) * bins];
            foreach (side, ref sum; sums) {
                const hRe = kernelSpectra[side].re[p * bins .. (p + 1) * bins];
                const hIm = kernelSpectra[side].im[p * bins .. (p + 1) * bins];
                sum.re[] += weight * (xRe[] * hRe[] - xIm[] * hIm[]);
                sum.im[] += weight * (xRe[] * hIm[] + xIm[] * hRe[]);
            }
            index = index == 0 ? ring - 1 : index - 1;
        }
        foreach (side, ref sum; sums) {
            // The other half of a real block's spectrum mirrors this one.
            foreach (k; 0 .. bins) {
                work[k] = Complex!float(sum.re[k], sum.im[k]);
            }
            foreach (k; 1 .. blockFrames) {
                work[2 * blockFrames - k] = conj(work[k]);
            }
            fft.transform(work, true);
            foreach (i, ref sample; outputs[side]) {
                sample = work[blockFrames + i].re * (1.0f / (2 * blockFrames));
            }
        }
    }
}

/// Spectra as separate real and imaginary parts, so that whole-array operations do the products:
/// `bins`-long runs, one per block.
private struct Spectra
{
    float[] re;
    float[] im;

    this(size_t length) @safe pure nothrow {
        re = new float[length];
        im = new float[length];
        clear();
    }

    void clear() @safe pure nothrow @nogc {
        re[] = 0;
        im[] = 0;
    }

    /// `bins` as run number `run`.
    void store(size_t run, const(Complex!float)[] bins) @safe pure nothrow @nogc {
        foreach (k, bin; bins) {
            re[run * bins.length + k] = bin.re;
            im[run * bins.length + k] = bin.im;
        }
    }
}

/// The measured taps over the mode's gain, less the tank's own response through the same
/// window (the stored one: zero before the offset, the fades), at the engine's rate.
private void subtractTank(float[] taps, const(float)[] tank, ref const EarlyKernel kernel,
    double sampleRate, float wetGain) @safe pure nothrow @nogc {
    const ratio = sampleRate / cast(double) kernel.rateHz;
    const start = cast(double) kernel.offsetSamples * ratio;
    const end = cast(double)(kernel.offsetSamples + kernel.a.length) * ratio;
    const rise = max(1.0, cast(double) kernel.fadeInSamples * ratio);
    const fall = max(1.0, cast(double) kernel.fadeOutSamples * ratio);
    foreach (i, ref tap; taps) {
        const n = cast(double) i;
        double window = 0;
        if (n >= start && n < end) {
            window = 1;
            if (n < start + rise) {
                window = 0.5 - 0.5 * cos(PI * (n - start) / rise);
            } else if (n >= end - fall) {
                window = 0.5 + 0.5 * cos(PI * (n - (end - fall)) / fall);
            }
        }
        const own = i < tank.length ? tank[i] : 0.0f;
        tap = tap / wetGain - cast(float) window * own;
    }
}

/// π in double: the windows and the resampler compute in double, as in the C++.

/// The resampler's windowed sinc: zero crossings each side, and table points per crossing.
private enum resamplerHalfWidth = 32;
private enum resamplerSteps = 512;

/// One output's kernel at `sampleRate`: windowed-sinc interpolation, Blackman-windowed and
/// tabulated (read with linear interpolation); low-passed at the lower rate's Nyquist when
/// going down. A discrete impulse response scales by the rates' ratio: its taps are the
/// response's samples over the rate.
private float[] resampled(ref const EarlyKernel kernel, immutable(short)[] data,
    double sampleRate) @safe pure nothrow {
    const ratio = sampleRate / cast(double) kernel.rateHz;
    const total = kernel.offsetSamples + data.length;
    auto source = new float[total];
    source[0 .. kernel.offsetSamples] = 0;
    foreach (i, value; data) {
        source[kernel.offsetSamples + i] = kernel.scale * cast(float) value;
    }
    if (abs(ratio - 1.0) < 1e-9) {
        return source;
    }
    auto table = new float[resamplerHalfWidth * resamplerSteps + 2];
    table[] = 0;
    foreach (j; 0 .. resamplerHalfWidth * resamplerSteps + 1) {
        const d = cast(double) j / resamplerSteps;
        const sinc = j == 0 ? 1.0 : sin(PI * d) / (PI * d);
        const window = 0.42 + 0.5 * cos(PI * d / resamplerHalfWidth) +
                       0.08 * cos(2.0 * PI * d / resamplerHalfWidth);
        table[j] = cast(float)(sinc * window);
    }
    const cutoff = min(1.0, ratio); // re the source's Nyquist
    const length = cast(size_t) ceil(cast(double) total * ratio) + 2 * resamplerHalfWidth;
    auto result = new float[length];
    const reach = cast(long) ceil(resamplerHalfWidth / cutoff);
    foreach (n, ref output; result) {
        const u = cast(double) n / ratio; // the position in source samples
        const centre = cast(long) floor(u);
        double sum = 0;
        foreach (i; max(0L, centre - reach + 1) .. min(cast(long) total - 1, centre + reach) + 1) {
            const x = source[cast(size_t) i];
            if (x == 0) {
                continue;
            }
            const position = abs(u - cast(double) i) * cutoff * resamplerSteps;
            const j = cast(size_t) cast(long) position; // signed: DMD truncates it in SSE
            if (j >= resamplerHalfWidth * resamplerSteps) {
                continue;
            }
            const f = position - cast(double) j;
            const interpolated = table[j] + f * (table[j + 1] - table[j]);
            sum += cast(double) x * interpolated * cutoff;
        }
        output = cast(float)(sum / ratio);
    }
    return result;
}

/// A radix-2 complex FFT, in place, its twiddles computed once.
private struct Fft
{
    private Complex!float[] twiddles; // e^(−2πik/N), k < N/2

    void prepare(size_t size) @safe pure nothrow
    in (size >= 2 && (size & (size - 1)) == 0) {
        twiddles = new Complex!float[size / 2];
        foreach (k, ref twiddle; twiddles) {
            const angle = -2 * PI * k / size;
            twiddle = Complex!float(cast(float) cos(angle), cast(float) sin(angle));
        }
    }

    /// Forward (e^−), or the inverse (e^+, unscaled: N times the signal).
    void transform(Complex!float[] values, bool inverse) const @safe pure nothrow @nogc
    in (values.length == 2 * twiddles.length) {
        const n = values.length;
        for (size_t i = 1, j = 0; i < n; ++i) {
            size_t bit = n / 2;
            for (; j & bit; bit >>= 1) {
                j ^= bit;
            }
            j ^= bit;
            if (i < j) {
                const swapped = values[i];
                values[i] = values[j];
                values[j] = swapped;
            }
        }
        for (size_t size = 2; size <= n; size *= 2) {
            const half = size / 2;
            const stride = n / size;
            for (size_t start = 0; start < n; start += size) {
                foreach (k; 0 .. half) {
                    const twiddle = inverse ? conj(twiddles[k * stride]) : twiddles[k * stride];
                    const a = values[start + k];
                    const b = values[start + k + half] * twiddle;
                    values[start + k] = a + b;
                    values[start + k + half] = a - b;
                }
            }
        }
    }
}

@safe unittest {
    import std.math : isClose;

    // Bin 0 is the signal's sum; the transform there and back is N times the signal.
    Fft fft;
    fft.prepare(16);
    Complex!float[16] values;
    float sum = 0;
    foreach (i, ref value; values) {
        value = Complex!float(i % 5 - 2.0f, i % 3);
        sum += value.re;
    }
    const original = values;
    fft.transform(values[], false);
    assert(isClose(values[0].re, sum, 1e-6, 1e-6));
    fft.transform(values[], true);
    foreach (i, value; values) {
        assert(isClose(value.re, 16 * original[i].re, 1e-5, 1e-5));
        assert(isClose(value.im, 16 * original[i].im, 1e-5, 1e-5));
    }
}

@safe unittest {
    import std.math : isClose;

    // The partitioned convolution is the kernel's plain convolution: a kernel at the engine's
    // rate (no resampling), no tank to subtract, Time at noon.
    static immutable short[700] a = () {
        short[700] taps;
        foreach (n, ref tap; taps) {
            const i = cast(int) n;
            tap = cast(short)((i * 37 % 101 - 50) * (700 - i) / 7);
        }
        return taps;
    }();
    static immutable short[700] b = () {
        short[700] taps;
        foreach (n, ref tap; taps) {
            const i = cast(int) n;
            tap = cast(short)((i * 53 % 89 - 44) * (700 - i) / 9);
        }
        return taps;
    }();
    const kernel = EarlyKernel(a[], b[], 600, 0, 0, 1e-4f, 48_000, 0);
    EarlyResponse early;
    early.prepare(48_000, kernel, 1, null, null);
    early.setTime(0.5f, 2, 2);
    enum frames = 2000;
    float[frames] x;
    foreach (i, ref sample; x) {
        sample = (i * 7 % 23) / 11.0f - 1.0f;
    }
    foreach (n; 0 .. frames) {
        const wet = early.process(x[n]);
        double expectedA = 0;
        double expectedB = 0;
        foreach (i; 0 .. a.length) {
            const delay = kernel.offsetSamples + i;
            if (delay <= n) {
                expectedA += 1e-4f * a[i] * x[n - delay];
                expectedB += 1e-4f * b[i] * x[n - delay];
            }
        }
        assert(isClose(wet.a, expectedA, 1e-4, 1e-5) && isClose(wet.b, expectedB, 1e-4, 1e-5));
    }
}
