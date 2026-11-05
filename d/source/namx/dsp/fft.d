/// The FFT both convolvers run (the cabinet's IR, the RV-6's measured starts): a real frame's
/// transform as half a spectrum, DC to Nyquist — the other half of a real signal's spectrum
/// mirrors it (bin N − k is bin k's conjugate) — held as separate real and imaginary parts, so
/// that a convolver's bin-by-bin products are whole-array operations (vectorized).
module namx.dsp.fft;

import namx.dsp.math : pi, cos, sin;
import std.complex : Complex, conj;

/// A real frame's FFT: `size` samples to `size / 2 + 1` bins and back.
///
/// The frame is packed as `size / 2` complex values (even samples real, odd ones imaginary),
/// transformed at half the size, then split into the even and odd samples' spectra and
/// recombined: about half the work of a complex transform of the frame.
struct RealFft
{
    private ComplexFft packed; // the half-size transform
    private Complex!float[] twiddles; // e^(−2πik/size), k ≤ size/2
    private Complex!float[] work; // the packed frame

    void prepare(size_t size) @safe pure nothrow
    in (size >= 4 && (size & (size - 1)) == 0) {
        packed.prepare(size / 2);
        twiddles = new Complex!float[size / 2 + 1];
        foreach (k, ref twiddle; twiddles) {
            const angle = -2 * pi * k / size;
            twiddle = Complex!float(cast(float) cos(angle), cast(float) sin(angle));
        }
        work = new Complex!float[size / 2];
    }

    /// The frame's length.
    size_t size() const @safe pure nothrow @nogc {
        return 2 * work.length;
    }

    /// Its spectrum's bins.
    size_t bins() const @safe pure nothrow @nogc {
        return work.length + 1;
    }

    /// `spectrum` from `frame`.
    void forward(const(float)[] frame, Spectrum spectrum) @safe pure nothrow @nogc
    in (frame.length == size && spectrum.length == bins) {
        const half = work.length;
        foreach (n, ref value; work) {
            value = Complex!float(frame[2 * n], frame[2 * n + 1]);
        }
        packed.transform(work, false);
        foreach (k; 0 .. half + 1) {
            const z = work[k == half ? 0 : k];
            const mirrored = conj(work[k == 0 ? 0 : half - k]);
            const even = (z + mirrored) * 0.5f; // the even samples' spectrum
            const odd = (z - mirrored) * Complex!float(0, -0.5f); // the odd ones', (z − z̄)/2i
            const bin = even + twiddles[k] * odd;
            spectrum.re[k] = bin.re;
            spectrum.im[k] = bin.im;
        }
    }

    /// `frame` from `spectrum`, unscaled: `size` times the signal.
    void inverse(const Spectrum spectrum, float[] frame) @safe pure nothrow @nogc
    in (frame.length == size && spectrum.length == bins) {
        const half = work.length;
        foreach (k, ref value; work) {
            const bin = Complex!float(spectrum.re[k], spectrum.im[k]);
            const mirrored = Complex!float(spectrum.re[half - k], -spectrum.im[half - k]);
            const even = bin + mirrored; // twice the even samples' spectrum
            const odd = (bin - mirrored) * conj(twiddles[k]); // twice the odd ones'
            value = even + Complex!float(-odd.im, odd.re); // even + i odd
        }
        packed.transform(work, true); // half the size, times the doubled spectra
        foreach (n, value; work) {
            frame[2 * n] = value.re;
            frame[2 * n + 1] = value.im;
        }
    }
}

/// A spectrum's bins as separate real and imaginary parts: a view into a `Spectra`, or its own.
struct Spectrum
{
    float[] re;
    float[] im;

    /// `bins` zeroed bins of its own.
    this(size_t bins) @safe pure nothrow {
        re = new float[bins];
        im = new float[bins];
        clear();
    }

    private this(float[] re, float[] im) @safe pure nothrow @nogc {
        this.re = re;
        this.im = im;
    }

    size_t length() const @safe pure nothrow @nogc {
        return re.length;
    }

    void clear() @safe pure nothrow @nogc {
        re[] = 0;
        im[] = 0;
    }

    /// Adds `x` × `h`, bin by bin, times `weight`.
    void addProduct(const Spectrum x, const Spectrum h, float weight = 1) @safe pure nothrow
        @nogc
    in (x.length == length && h.length == length) {
        // Whole-array operations: the lengths checked once, not every bin's (an indexed loop
        // keeps @safe code's bounds checks even in a release build, and doesn't vectorize).
        re[] += weight * (x.re[] * h.re[] - x.im[] * h.im[]);
        im[] += weight * (x.re[] * h.im[] + x.im[] * h.re[]);
    }
}

/// `count` spectra of `bins` bins each, in one allocation: a convolver's partitions, or its
/// ring of past input blocks.
struct Spectra
{
    private float[] re;
    private float[] im;
    private size_t bins;

    this(size_t count, size_t bins) @safe pure nothrow {
        re = new float[count * bins];
        im = new float[count * bins];
        this.bins = bins;
        clear();
    }

    size_t length() const @safe pure nothrow @nogc {
        return bins ? re.length / bins : 0;
    }

    /// The `i`th spectrum.
    Spectrum opIndex(size_t i) @safe pure nothrow @nogc
    in (i < length) {
        return Spectrum(re[i * bins .. (i + 1) * bins], im[i * bins .. (i + 1) * bins]);
    }

    /// ditto
    const(Spectrum) opIndex(size_t i) const @trusted pure nothrow @nogc
    in (i < length) {
        return (cast() this)[i]; // a view: the const is kept by the result's type
    }

    void clear() @safe pure nothrow @nogc {
        re[] = 0;
        im[] = 0;
    }

    /// Copies `other`'s bins (the same shape).
    void copyFrom(ref const Spectra other) @safe pure nothrow @nogc
    in (other.re.length == re.length && other.bins == bins) {
        re[] = other.re[];
        im[] = other.im[];
    }
}

/// A radix-2 complex FFT, in place, its twiddles computed once.
private struct ComplexFft
{
    private Complex!float[] twiddles; // e^(−2πik/N), k < N/2

    void prepare(size_t size) @safe pure nothrow
    in (size >= 2 && (size & (size - 1)) == 0) {
        twiddles = new Complex!float[size / 2];
        foreach (k, ref twiddle; twiddles) {
            const angle = -2 * pi * k / size;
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

    // Against the transform's definition, on a frame with every bin non-zero.
    enum size = 16;
    float[size] frame;
    foreach (n, ref sample; frame) {
        sample = (n * 7 % 11) - 5.0f + 0.25f * (n % 3);
    }
    RealFft fft;
    fft.prepare(size);
    auto spectrum = Spectrum(fft.bins);
    fft.forward(frame[], spectrum);
    foreach (k; 0 .. fft.bins) {
        double re = 0;
        double im = 0;
        foreach (n, sample; frame) {
            re += sample * cos(2 * pi * k * n / size);
            im -= sample * sin(2 * pi * k * n / size);
        }
        assert(isClose(spectrum.re[k], re, 1e-5, 1e-4));
        assert(isClose(spectrum.im[k], im, 1e-5, 1e-4));
    }

    // There and back: `size` times the frame.
    float[size] back;
    fft.inverse(spectrum, back[]);
    foreach (n; 0 .. size) {
        assert(isClose(back[n], size * frame[n], 1e-5, 1e-4));
    }
}

@safe unittest {
    import std.math : abs;

    // A product of spectra is a circular convolution: an impulse at 3 shifts the frame by 3.
    enum size = 8;
    float[size] frame = [1, 2, 3, 4, 0, 0, 0, 0];
    float[size] impulse = 0;
    impulse[3] = 1;
    RealFft fft;
    fft.prepare(size);
    auto x = Spectrum(fft.bins);
    auto h = Spectrum(fft.bins);
    auto sum = Spectrum(fft.bins);
    fft.forward(frame[], x);
    fft.forward(impulse[], h);
    sum.addProduct(x, h);
    float[size] shifted;
    fft.inverse(sum, shifted[]);
    foreach (n; 0 .. size) {
        const expected = n >= 3 ? frame[n - 3] : 0;
        assert(abs(shifted[n] / size - expected) < 1e-5);
    }
}
