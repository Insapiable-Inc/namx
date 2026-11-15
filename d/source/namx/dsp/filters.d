module namx.dsp.filters;

import namx.dsp.core : limitedCorner;
import namx.dsp.math : floatPi, pi, cos, hypot, pow, sin, tan;
import std.math : sqrt;

/// RBJ biquads (the Audio EQ Cookbook's designs) for the pedal voicings fitted to captures:
/// a voicing describes its filters as data, they are designed once per sample rate and run
/// allocation-free on the audio thread (BiquadChain.h).

enum FilterKind : ubyte
{
    none,
    lowPass,
    highPass,
    peak,
    lowShelf,
    highShelf,
    lowPass1, /// first-order (q and gainDb unused)
    highPass1, /// ditto
}

/// One biquad of a chain, as a voicing describes it.
struct FilterSection
{
    FilterKind kind = FilterKind.none;
    float hz = 0;
    float q = 0.707f;
    float gainDb = 0;
}

/// Normalized coefficients (a0 = 1). The design runs in double and stores float, as the C++.
struct Biquad
{
    float b0 = 1, b1 = 0, b2 = 0, a1 = 0, a2 = 0;

    /// `none`, or a corner past 0.49 × the rate, stays a pass-through.
    static Biquad design(FilterSection section, double sampleRate) @safe pure nothrow @nogc {
        if (section.kind == FilterKind.none || section.hz >= 0.49 * sampleRate) {
            return Biquad.init;
        }
        const w = 2.0 * pi * section.hz / sampleRate;
        const c = cos(w);
        const alpha = sin(w) / (2.0 * section.q);
        const a = pow(10.0, section.gainDb / 40.0);
        double nb0 = 1, nb1 = 0, nb2 = 0, na0 = 1, na1 = 0, na2 = 0;
        final switch (section.kind) {
            case FilterKind.lowPass:
                nb0 = nb2 = (1.0 - c) / 2.0;
                nb1 = 1.0 - c;
                na0 = 1.0 + alpha;
                na1 = -2.0 * c;
                na2 = 1.0 - alpha;
                break;
            case FilterKind.highPass:
                nb0 = nb2 = (1.0 + c) / 2.0;
                nb1 = -(1.0 + c);
                na0 = 1.0 + alpha;
                na1 = -2.0 * c;
                na2 = 1.0 - alpha;
                break;
            case FilterKind.peak:
                nb0 = 1.0 + alpha * a;
                nb1 = -2.0 * c;
                nb2 = 1.0 - alpha * a;
                na0 = 1.0 + alpha / a;
                na1 = -2.0 * c;
                na2 = 1.0 - alpha / a;
                break;
            case FilterKind.lowShelf: {
                const root = 2.0 * sqrt(a) * alpha;
                nb0 = a * ((a + 1.0) - (a - 1.0) * c + root);
                nb1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * c);
                nb2 = a * ((a + 1.0) - (a - 1.0) * c - root);
                na0 = (a + 1.0) + (a - 1.0) * c + root;
                na1 = -2.0 * ((a - 1.0) + (a + 1.0) * c);
                na2 = (a + 1.0) + (a - 1.0) * c - root;
                break;
            }
            case FilterKind.highShelf: {
                const root = 2.0 * sqrt(a) * alpha;
                nb0 = a * ((a + 1.0) + (a - 1.0) * c + root);
                nb1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * c);
                nb2 = a * ((a + 1.0) + (a - 1.0) * c - root);
                na0 = (a + 1.0) - (a - 1.0) * c + root;
                na1 = 2.0 * ((a - 1.0) - (a + 1.0) * c);
                na2 = (a + 1.0) - (a - 1.0) * c - root;
                break;
            }
            case FilterKind.lowPass1: {
                const k = tan(w / 2.0);
                nb0 = nb1 = k;
                na0 = 1.0 + k;
                na1 = k - 1.0;
                na2 = 0.0;
                break;
            }
            case FilterKind.highPass1: {
                const k = tan(w / 2.0);
                nb0 = 1.0;
                nb1 = -1.0;
                na0 = 1.0 + k;
                na1 = k - 1.0;
                na2 = 0.0;
                break;
            }
            case FilterKind.none:
                break;
        }
        return Biquad(cast(float)(nb0 / na0), cast(float)(nb1 / na0), cast(float)(nb2 / na0),
                      cast(float)(na1 / na0), cast(float)(na2 / na0));
    }

    /// RBJ's low-pass designed in float, as the C++ effects that design their filters in float
    /// do (the YIN tracker, the rotary's crossover), the corner held under 0.45 × the rate.
    static Biquad lowPass(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const d = FloatDesign(hz, q, sampleRate);
        return d.normalized((1.0f - d.c) / 2.0f, 1.0f - d.c);
    }

    /// RBJ's high-pass, the same way.
    static Biquad highPass(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const d = FloatDesign(hz, q, sampleRate);
        return d.normalized((1.0f + d.c) / 2.0f, -(1.0f + d.c));
    }

    /// RBJ's band-pass (0 dB at `hz`), the same way.
    static Biquad bandPass(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const d = FloatDesign(hz, q, sampleRate);
        auto design = d.normalized(d.alpha, 0);
        design.b2 = -design.b0;
        return design;
    }

    /// |H| at `hz`.
    double magnitude(double hz, double sampleRate) const @safe pure nothrow @nogc {
        const w = 2.0 * pi * hz / sampleRate;
        const numeratorRe = b0 + b1 * cos(w) + b2 * cos(2.0 * w);
        const numeratorIm = -(b1 * sin(w) + b2 * sin(2.0 * w));
        const denominatorRe = 1.0 + a1 * cos(w) + a2 * cos(2.0 * w);
        const denominatorIm = -(a1 * sin(w) + a2 * sin(2.0 * w));
        return hypot(numeratorRe, numeratorIm) / hypot(denominatorRe, denominatorIm);
    }
}

/// What RBJ's float designs share: the corner's angle, α and cos ω, and the denominator.
private struct FloatDesign
{
    float alpha;
    float c; // cos ω
    float a0;

    this(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const w = 2.0f * floatPi * limitedCorner(hz, sampleRate) / sampleRate;
        alpha = sin(w) / (2.0f * q);
        c = cos(w);
        a0 = 1.0f + alpha;
    }

    /// The design with numerator b0, b1 and b2 = b0, normalized by a0.
    Biquad normalized(float b0, float b1) const @safe pure nothrow @nogc {
        Biquad design;
        design.b0 = b0 / a0;
        design.b1 = b1 / a0;
        design.b2 = design.b0;
        design.a1 = -2.0f * c / a0;
        design.a2 = (1.0f - alpha) / a0;
        return design;
    }
}

/// The pole pairs' Qs of an `order`-th-order Butterworth, the lowest first, to four places (as
/// the fits and the C++ spell them).
template butterworthQ(size_t order)
if (order == 2 || order == 4 || order == 6 || order == 8) {
    static if (order == 2) {
        static immutable float[1] butterworthQ = [0.7071f];
    } else static if (order == 4) {
        static immutable float[2] butterworthQ = [0.5412f, 1.3066f];
    } else static if (order == 6) {
        static immutable float[3] butterworthQ = [0.5176f, 0.7071f, 1.9319f];
    } else {
        static immutable float[4] butterworthQ = [0.5098f, 0.6013f, 0.9000f, 2.5629f];
    }
}

/// One sample through `b` in transposed direct form II, its state `z1` and `z2`.
private float step(ref const Biquad b, ref float z1, ref float z2, float x)
    @safe pure nothrow @nogc {
    const y = b.b0 * x + z1;
    z1 = b.b1 * x - b.a1 * y + z2;
    z2 = b.b2 * x - b.a2 * y;
    return y;
}

/// One biquad running: its coefficients and its state, in transposed direct form II (as the
/// chains run).
struct BiquadFilter
{
    Biquad coefficients;
    private float z1 = 0;
    private float z2 = 0;

    this(Biquad design) @safe pure nothrow @nogc {
        coefficients = design;
    }

    float process(float x) @safe pure nothrow @nogc {
        return step(coefficients, z1, z2, x);
    }

    void reset() @safe pure nothrow @nogc {
        z1 = 0;
        z2 = 0;
    }
}

/// A chain's coefficients at one sample rate, scaled to unity at `unityHz` (the voicing
/// fits are relative to 1 kHz, where their levels were measured). `capacity` sections at
/// most; the ones in use are packed from the front.
struct BiquadChain(size_t capacity)
{
    Biquad[capacity] sections;
    size_t count;
    float gain = 1;

    void design(scope const FilterSection[] chain, double sampleRate, double unityHz = 1000)
        @safe pure nothrow @nogc
    in (chain.length <= capacity) {
        count = 0;
        foreach (section; chain) {
            if (section.kind != FilterKind.none) {
                sections[count++] = Biquad.design(section, sampleRate);
            }
        }
        double magnitude = 1;
        foreach (ref section; active) {
            magnitude *= section.magnitude(unityHz, sampleRate);
        }
        gain = cast(float)(1.0 / magnitude);
    }

    /// |H| of the whole chain at `hz`.
    double magnitude(double hz, double sampleRate) const @safe pure nothrow @nogc {
        double result = gain;
        foreach (ref section; active) {
            result *= section.magnitude(hz, sampleRate);
        }
        return result;
    }

    inout(Biquad)[] active() inout return @safe pure nothrow @nogc {
        return sections[0 .. count];
    }
}

/// One channel's state for a chain (transposed direct form II, per section).
struct BiquadChainState(size_t capacity)
{
    float[capacity] z1 = 0;
    float[capacity] z2 = 0;

    float process(float x, ref const BiquadChain!capacity chain) @safe pure nothrow @nogc {
        foreach (i, ref b; chain.active) {
            x = step(b, z1[i], z2[i], x);
        }
        return x * chain.gain;
    }

    void reset() @safe pure nothrow @nogc {
        z1[] = 0;
        z2[] = 0;
    }
}

/// A first-order section in direct form I, y = b0·x + b1·x₁ − a1·y₁: the bilinear shelves
/// and high-passes the voicings design themselves.
struct FirstOrderSection
{
    float b0 = 1;
    float b1 = 0;
    float a1 = 0;
    private float x1 = 0;
    private float y1 = 0;

    this(float b0, float b1, float a1) @safe pure nothrow @nogc {
        this.b0 = b0;
        this.b1 = b1;
        this.a1 = a1;
    }

    float process(float x) @safe pure nothrow @nogc {
        const y = b0 * x + b1 * x1 - a1 * y1;
        x1 = x;
        y1 = y;
        return y;
    }

    void reset() @safe pure nothrow @nogc {
        x1 = 0;
        y1 = 0;
    }
}

/// A first-order high-pass, y = a·(y₁ + x − x₁), a just under 1 (`poleForCorner`'s pole, or
/// the tremolo's 1 / (1 + 2π·f/rate)).
struct OnePoleHighPass
{
    private float previousInput = 0;
    private float previousOutput = 0;

    float process(float x, float pole) @safe pure nothrow @nogc {
        previousOutput = pole * (previousOutput + x - previousInput);
        previousInput = x;
        return previousOutput;
    }
}

/// A band of two one-poles: the high-pass, then a low-pass y += k·(x − y), its step k from
/// `stepForCorner`.
struct OnePoleBand
{
    private OnePoleHighPass highPass;
    private float lowPass = 0;

    float process(float x, float pole, float step) @safe pure nothrow @nogc {
        const highPassed = highPass.process(x, pole);
        lowPass += step * (highPassed - lowPass);
        return lowPass;
    }
}

/// One step of a topology-preserving (trapezoidal) one-pole low-pass: its output for `x`,
/// `state` updated; `g` = G / (1 + G), G its prewarped gain.
T tptLowPass(T)(ref T state, T x, T g) @safe pure nothrow @nogc {
    const v = (x - state) * g;
    const lowPassed = v + state;
    state = lowPassed + v;
    return lowPassed;
}

@safe unittest {
    import std.math : isClose;
    enum FilterSection[3] voicing = [
        FilterSection(FilterKind.highPass, 100, 0.707f),
        FilterSection(FilterKind.none),
        FilterSection(FilterKind.peak, 3000, 1.0f, 6.0f),
    ];
    BiquadChain!3 chain;
    chain.design(voicing[], 48_000);
    assert(chain.count == 2);
    double atUnity = chain.gain;
    foreach (ref section; chain.active) {
        atUnity *= section.magnitude(1000, 48_000);
    }
    assert(isClose(atUnity, 1.0, 1e-6));
    assert(Biquad.design(FilterSection(FilterKind.lowPass, 30_000), 48_000) == Biquad.init);

    BiquadChainState!3 state;
    float settled = 0;
    foreach (n; 0 .. 48_000) {
        settled = state.process(n % 48 < 24 ? 0.5f : -0.5f, chain); // a 1 kHz square wave
    }
    assert(settled != 0);
    state.reset();
    assert(state.process(0, chain) == 0);
}
