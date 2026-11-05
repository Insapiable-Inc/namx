module namx.dsp.grainshifter;

import namx.dsp.core : DelayLine;
import namx.dsp.math : floatPi, sin;
import std.algorithm : max;
import std.math : isFinite;

/// Octave-up shifter in the time domain, the classic delay-line kind (GrainShifter.h): two taps
/// read a delay line whose delay falls one sample per sample — so they read at twice the
/// speed, an octave up — through a grain, then jumps back; each tap's grain is faded in and out
/// with a Hann window, the taps half a grain apart, so the two windows sum to one. Unlike an
/// STFT shifter it doesn't need to part a note from its octave, and its latency is half a grain
/// on average; its sound has the grains in it — the octave's level and phase move at the grain
/// rate, spreading it into side lines a grain rate apart (what the RV-6's Shimmer octave does).
/// For content below a quarter of the sample rate (twice that after the shift). Mono, one
/// sample at a time; prepare() allocates, the rest doesn't.
struct GrainShifter
{
    private DelayLine line;
    private float grain = 4800; // samples
    private float step = 1.0f / 4800; // the grains' phase per sample
    private float phase = 0;

    void prepare(double sampleRate, float grainMs) @safe nothrow
    in (isFinite(sampleRate) && sampleRate > 0 && grainMs > 0) {
        grain = max(8.0f, grainMs * 0.001f * cast(float) sampleRate);
        step = 1.0f / grain;
        line = DelayLine(new float[cast(size_t) grain + 4]);
        reset();
    }

    void reset() @safe nothrow @nogc {
        line.clear();
        phase = 0;
    }

    float process(float x) @safe nothrow @nogc {
        line.push(x);
        phase += step;
        if (phase >= 1) {
            phase -= 1;
        }
        float output = 0;
        foreach (offset; tapOffsets) {
            float p = phase + offset;
            if (p >= 1) {
                p -= 1;
            }
            // The delay falls from a grain to none while p goes 0 → 1: a read at speed 2.
            const delay = 1.0f + grain * (1.0f - p);
            const window = sin(floatPi * p);
            output += window * window * line.interpolate(delay);
        }
        return output;
    }
}

/// The two taps' places in the grain.
private static immutable float[2] tapOffsets = [0.0f, 0.5f];

/// π in float, as the C++ computes the windows.

@safe unittest {
    import std.math : abs;

    // The windows sum to one: once the line holds a grain, a constant comes out as it went in.
    GrainShifter shifter;
    shifter.prepare(48_000, 10);
    foreach (n; 0 .. 2000) {
        const y = shifter.process(0.5f);
        if (n > 500) {
            assert(abs(y - 0.5f) < 1e-5f);
        }
    }
    shifter.reset();
    assert(shifter.process(0) == 0);
}
