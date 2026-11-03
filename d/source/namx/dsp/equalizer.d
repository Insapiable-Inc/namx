module namx.dsp.equalizer;

import std.algorithm : clamp;
import std.math : PI, cos, sin, pow, sqrt, abs, isFinite;

enum Band
{
    lowCut,
    bass,
    middle,
    highMid,
    treble,
    highCut
}

struct EqualizerParameters
{
    bool enabled = false;
    double[6] gains = 0;
    double[6] frequencies = [ 20, 250, 1000, 3000, 4000, 20000 ];
}

struct Coefficients
{
    double b0 = 1;
    double b1 = 0;
    double b2 = 0;
    double a1 = 0;
    double a2 = 0;
}
private struct History
{
    double x1 = 0;
    double x2 = 0;
    double y1 = 0;
    double y2 = 0;

    float process(float input, Coefficients c) @safe nothrow @nogc {
        double output = c.b0 * input + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2;
        x2 = x1;
        x1 = input;
        y2 = y1;
        y1 = output;
        return cast(float) output;
    }
}
// Pure coefficient design, separate from per-channel sample history.
Coefficients design(Band band, double gain, double frequency, double sampleRate) @safe nothrow
    @nogc {
    assert(isFinite(sampleRate) && sampleRate >= 100 && isFinite(gain) && isFinite(frequency));
    const double fs = sampleRate;
    const double f = clamp(frequency, 10.0, 0.45 * fs);
    const double w0 = 2.0 * PI * f / fs;
    const double cw = cos(w0);
    const double sw = sin(w0);
    double b0;
    double b1;
    double b2;
    double a0;
    double a1;
    double a2;

    switch (band) {
        case Band.lowCut:
        case Band.highCut: {
            const double alpha = sw / (2.0 * 0.7071); // Butterworth Q
            if (band == Band.lowCut) {
                b0 = (1 + cw) / 2;
                b1 = -(1 + cw);
                b2 = (1 + cw) / 2;
            } else {
                b0 = (1 - cw) / 2;
                b1 = (1 - cw);
                b2 = (1 - cw) / 2;
            }
            a0 = 1 + alpha;
            a1 = -2 * cw;
            a2 = 1 - alpha;
            break;
        }
        case Band.middle:
        case Band.highMid: {
            const double a = pow(10.0, gain / 40.0);
            const double alpha = sw / (2.0 * (band == Band.middle ? 0.707 : 1.0));
            b0 = 1 + alpha * a;
            b1 = -2 * cw;
            b2 = 1 - alpha * a;
            a0 = 1 + alpha / a;
            a1 = -2 * cw;
            a2 = 1 - alpha / a;
            break;
        }
        case Band.bass:
        case Band.treble:
        default: {
            const double a = pow(10.0, gain / 40.0);
            const double alpha = sw / 2.0 * sqrt(2.0); // shelf slope S = 1
            const double s_a = 2.0 * sqrt(a) * alpha;
            if (band == Band.bass) {
                b0 = a * ((a + 1) - (a - 1) * cw + s_a);
                b1 = 2 * a * ((a - 1) - (a + 1) * cw);
                b2 = a * ((a + 1) - (a - 1) * cw - s_a);
                a0 = (a + 1) + (a - 1) * cw + s_a;
                a1 = -2 * ((a - 1) + (a + 1) * cw);
                a2 = (a + 1) + (a - 1) * cw - s_a;
            } else {
                b0 = a * ((a + 1) + (a - 1) * cw + s_a);
                b1 = -2 * a * ((a - 1) + (a + 1) * cw);
                b2 = a * ((a + 1) + (a - 1) * cw - s_a);
                a0 = (a + 1) - (a - 1) * cw + s_a;
                a1 = 2 * ((a - 1) - (a + 1) * cw);
                a2 = (a + 1) - (a - 1) * cw - s_a;
            }
            break;
        }
    }

    return Coefficients(b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0);
}

struct Equalizer
{
    private double sampleRate = 0;
    private Coefficients[6] coefficients;
    private History[6][2] history;
    private bool[6] active;
    private EqualizerParameters previous;
    private bool dirty = true;
    private bool rightFed = true;

    void prepare(double rate) @safe nothrow @nogc {
        assert(isFinite(rate) && rate >= 100);
        sampleRate = rate;
        dirty = true;
        reset();
    }

    void reset() @safe nothrow @nogc {
        history = typeof(history).init;
        rightFed = true;
    }

    void process(float[] left, float[] right, bool stereo, EqualizerParameters p) @safe nothrow
        @nogc {
        assert(left.length == right.length && sampleRate > 0);
        if (!p.enabled) {
            return;
        }
        if (dirty || previous.gains != p.gains || previous.frequencies != p.frequencies) {
            foreach (i; 0 .. 6) {
                const band = cast(Band) i;
                coefficients[i] = design(band, p.gains[i], p.frequencies[i], sampleRate);
                const on = band == Band.lowCut ? p.frequencies[i] > 20.5
                           : band == Band.highCut
                               ? p.frequencies[i] < 19999 && p.frequencies[i] < 0.45 * sampleRate
                               : abs(p.gains[i]) > 0.01;
                if (on && !active[i]) {
                    history[0][i] = history[1][i] = History.init;
                }
                active[i] = on;
            }
            previous = p;
            dirty = false;
        }
        if (stereo && !rightFed) {
            history[1] = history[0];
        }
        rightFed = stereo;
        foreach (band; 0 .. 6) {
            if (!active[band]) {
                continue;
            }
            foreach (ref sample; left) {
                sample = history[0][band].process(sample, coefficients[band]);
            }
            if (stereo) {
                foreach (ref sample; right) {
                    sample = history[1][band].process(sample, coefficients[band]);
                }
            }
        }
        if (!stereo) {
            right[] = left[];
        }
    }
}
