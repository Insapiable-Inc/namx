module namx.dsp.filters;

import std.math : cos, sin, sqrt, pow, hypot, PI;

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
        const w = 2.0 * PI * section.hz / sampleRate;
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
            case FilterKind.none:
                break;
        }
        return Biquad(cast(float)(nb0 / na0), cast(float)(nb1 / na0), cast(float)(nb2 / na0),
                      cast(float)(na1 / na0), cast(float)(na2 / na0));
    }

    /// |H| at `hz`.
    double magnitude(double hz, double sampleRate) const @safe pure nothrow @nogc {
        const w = 2.0 * PI * hz / sampleRate;
        const numeratorRe = b0 + b1 * cos(w) + b2 * cos(2.0 * w);
        const numeratorIm = -(b1 * sin(w) + b2 * sin(2.0 * w));
        const denominatorRe = 1.0 + a1 * cos(w) + a2 * cos(2.0 * w);
        const denominatorIm = -(a1 * sin(w) + a2 * sin(2.0 * w));
        return hypot(numeratorRe, numeratorIm) / hypot(denominatorRe, denominatorIm);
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
            const y = b.b0 * x + z1[i];
            z1[i] = b.b1 * x - b.a1 * y + z2[i];
            z2[i] = b.b2 * x - b.a2 * y;
            x = y;
        }
        return x * chain.gain;
    }

    void reset() @safe pure nothrow @nogc {
        z1[] = 0;
        z2[] = 0;
    }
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
