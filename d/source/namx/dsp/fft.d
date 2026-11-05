/// The FFT both convolvers run (the cabinet's IR, the RV-6's measured starts).
module namx.dsp.fft;

import std.complex : Complex, conj;
import std.math : PI, cos, sin;

/// A radix-2 complex FFT, in place, its twiddles computed once.
struct Fft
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
