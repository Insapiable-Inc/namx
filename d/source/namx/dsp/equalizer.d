module namx.dsp.equalizer;

import namx.dsp.core : Routing;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : tptLowPass;
import namx.dsp.math : pi, cos, hypot, log10, pow, sin, tan;
import std.algorithm : clamp, max, min;
import std.math : abs, isFinite;

/// The GE-7's sliders: seven bands — six peaks, then the shelf — then Level.
enum bandCount = 7;
enum sliderCount = bandCount + 1;
private enum shelfBand = bandCount - 1;

/// The sliders' travel, dB; flat at 0.
private enum float lowestDb = -15;
private enum float highestDb = 15; /// ditto

/// How far a band's frequency moves from the pedal's: an octave either way.
private enum double frequencySpan = 2.0;

/// The cuts' spans; at the outer end each is off.
private enum float lowCutOffHz = 20;
private enum float lowestHighCutHz = 2000; /// ditto
private enum float highCutOffHz = 20_000; /// ditto

/// The Equalizer: a model of a Boss GE-7 Equalizer — its seven bands and Level in dB, each
/// band's frequency movable an octave either way — then a Low Cut and a High Cut (2nd-order
/// Butterworth, the Audio EQ Cookbook's; 20 Hz / 20 kHz = off), in that order (EQProcessor.h,
/// Ge7Eq.h). No stereo output: a stereo input runs each channel through its own state,
/// anything else is mono. The filters are designed again only when a setting changes.
struct EqualizerParameters
{
    bool enabled = true; // on in a new session, as in the app
    /// dB: the bands from the lowest up, then Level. A band's is what it does at its own
    /// frequency (the shelf: far above it) with the others at 0.
    @Knob("Slider", lowestDb, highestDb) double[sliderCount] sliders = 0;
    /// The bands' frequencies: the pedal's by default, each held within an octave of its own.
    @Knob("Frequency", defaultBandHz[0] / frequencySpan,
        defaultBandHz[shelfBand] * frequencySpan, "Hz",
        Taper.logarithmic)
    double[bandCount] frequenciesHz = defaultBandHz;
    @Knob("Low Cut", lowCutOffHz, 500, "Hz", Taper.logarithmic) double lowCutHz = lowCutOffHz;
    @Knob("High Cut", lowestHighCutHz, highCutOffHz, "Hz", Taper.logarithmic)
    double highCutHz = highCutOffHz;
}

/// R: the resistor into each end of the slider pots (from the input on one side, from the
/// output on the other). Impedances here are relative to a pot.
private enum double feedResistance = 0.336477;

/// An LC band (a gyrator in the pedal).
private struct Resonator
{
    double hz;
    double impedance; // √(L / C)
    double resistance; // in series
}

/// The six LC bands as fitted (each resonance within 10 % of the pedal's label, nearly equal
/// parts), but for the series resistance: the pedal's bands reach 12.5–15.6 dB (0.035–0.038
/// fitted), and each is set here so the slider's end is 15 dB. Up to ±12 dB a band stays
/// within 0.1 dB of the pedal's circuit at every frequency.
private static immutable Resonator[6] resonators = [
    Resonator(91.073, 0.103959, 0.0377153),
    Resonator(195.793, 0.104971, 0.0319805),
    Resonator(369.663, 0.114781, 0.0298748),
    Resonator(728.969, 0.123768, 0.0291675),
    Resonator(1529.48, 0.100821, 0.0299833),
    Resonator(3280.54, 0.121532, 0.0326445),
];

/// The top slider's RC in place of a resonator (a high shelf): its reactance is
/// shelfReactanceHz / f with the frequency at shelfHz — the pedal's slider says 6.4 kHz, and
/// that is where the shelf reaches half its dB — and its series resistance (the pedal's:
/// 0.0832).
private enum double shelfHz = 6400.0;
private enum double shelfReactanceHz = 323.428;
private enum double shelfResistance = 0.0727768;

/// The bands' frequencies on the pedal.
private enum double[bandCount] defaultBandHz = [
    resonators[0].hz, resonators[1].hz, resonators[2].hz, resonators[3].hz,
    resonators[4].hz, resonators[5].hz, shelfHz,
];
private static immutable double[bandCount] bandHz = defaultBandHz; /// ditto

/// The wiper never quite reaches a pot's end.
private enum double wiperMargin = 1e-6;

/// Level's top end: the op-amp's gain-bandwidth over the stage's noise gain.
private enum double levelGainBandwidthHz = 105_543.0;

/// The bilinear prewarp's tangent stays finite: a corner at or past Nyquist (at a low rate)
/// stops just below it.
private enum double prewarpLimit = 0.49 * pi;

/// The cuts' Q: a Butterworth's 1/√2, rounded as in the C++.
private enum double butterworthQ = 0.7071;

/// A cut at its knob's end is off (with the app's slack for its "Off" label).
private enum double lowCutBypassHz = lowCutOffHz + 0.5;
private enum double highCutBypassHz = highCutOffHz - 1.0;

/// A complex number, for the circuit's impedances (std.complex divides in another order
/// than the C++'s runtime, and the sliders' scale is solved from these).
private struct Phasor
{
    double re = 0;
    double im = 0;

    double size() const @safe pure nothrow @nogc {
        return hypot(re, im);
    }

    /// `numerator / this`, Smith's way.
    Phasor under(double numerator) const @safe pure nothrow @nogc {
        if (abs(re) < abs(im)) {
            const ratio = re / im;
            const denominator = re * ratio + im;
            return Phasor(numerator * ratio / denominator, -numerator / denominator);
        }
        const ratio = im / re;
        const denominator = im * ratio + re;
        return Phasor(numerator / denominator, -(numerator * ratio) / denominator);
    }
}

/// The circuit in the frequency domain, for the sliders' dB scale: what a band does at its
/// own frequency with the other wipers centred.
private struct Circuit
{
    double[bandCount] hz;

    /// The bands at `frequenciesHz`, each held within an octave of the pedal's.
    this(ref const double[bandCount] frequenciesHz) @safe pure nothrow @nogc {
        foreach (band, ref frequency; hz) {
            frequency = clamp(frequenciesHz[band], bandHz[band] / frequencySpan,
                bandHz[band] * frequencySpan);
        }
    }

    static double resistance(size_t band) @safe pure nothrow @nogc {
        return band == shelfBand ? shelfResistance : resonators[band].resistance;
    }

    /// A branch's series impedance at f.
    Phasor impedance(size_t band, double f) const @safe pure nothrow @nogc {
        if (band == shelfBand) {
            return Phasor(shelfResistance, -shelfReactanceHz * hz[band] / shelfHz / f);
        }
        return Phasor(resonators[band].resistance,
            resonators[band].impedance * (f / hz[band] - hz[band] / f));
    }

    /// 1 + what the other branches, centred, add to both sides at `band`'s own frequency (the
    /// shelf's is far above every band: nothing).
    Phasor others(size_t band) const @safe pure nothrow @nogc {
        auto sum = Phasor(1.0, 0.0);
        if (band == shelfBand) {
            return sum;
        }
        foreach (other; 0 .. bandCount) {
            if (other != band) {
                auto branch = impedance(other, hz[band]);
                branch.re += 0.25;
                const added = branch.under(0.5 * feedResistance);
                sum.re += added.re;
                sum.im += added.im;
            }
        }
        return sum;
    }

    /// The band's gain (dB) at its own frequency with its wiper at x, given `others(band)`.
    static double gainDb(size_t band, double x, Phasor rest) @safe pure nothrow @nogc {
        const b = feedResistance / (resistance(band) + x * (1.0 - x));
        const boosted = Phasor(rest.re + x * b, rest.im).size;
        const cut = Phasor(rest.re + (1.0 - x) * b, rest.im).size;
        return 20.0 * log10(boosted / cut);
    }

    /// The wiper that gives `db`: the gain rises with x and mirrors about the centre.
    double wiper(size_t band, double db) const @safe pure nothrow @nogc {
        const rest = others(band);
        const target = abs(db);
        double low = 0.5;
        double high = 1.0 - wiperMargin;
        foreach (_; 0 .. 40) {
            const middle = 0.5 * (low + high);
            if (gainDb(band, middle, rest) < target) {
                low = middle;
            } else {
                high = middle;
            }
        }
        return db < 0.0 ? 1.0 - low : low;
    }
}

private double dbToLinear(double db) @safe pure nothrow @nogc {
    return pow(10.0, db / 20.0);
}

/// The bilinear transform's prewarped gain g for a corner at `hz`.
private double prewarp(double hz, double sampleRate) @safe pure nothrow @nogc {
    return tan(min(pi * hz / sampleRate, prewarpLimit));
}

/// A band's branch: Simper's state-variable filter, whose band-pass is k·v1, and the slider's
/// two arms.
private struct Band
{
    double k = 1; // 1 / Q
    double a1 = 1;
    double a2 = 0;
    double a3 = 0;
    double cut = 0; // R(1 − x)/r: into the loop
    double boost = 0; // R·x/r: to the output

    static Band design(ref const Resonator resonator, double x, double hz, double sampleRate)
        @safe pure nothrow @nogc {
        Band band;
        const r = resonator.resistance + x * (1.0 - x);
        band.k = r / resonator.impedance;
        const g = prewarp(hz, sampleRate);
        band.a1 = 1.0 / (1.0 + g * (g + band.k));
        band.a2 = g * band.a1;
        band.a3 = g * band.a2;
        band.cut = feedResistance * (1.0 - x) / r;
        band.boost = feedResistance * x / r;
        return band;
    }
}

/// The top slider's branch: the RC's high-pass (the input less a one-pole low-pass) and
/// the slider's two arms.
private struct Shelf
{
    double gain = 0; // the one-pole's g / (1 + g)
    double cut = 0;
    double boost = 0;

    static Shelf design(double x, double hz, double sampleRate) @safe pure nothrow @nogc {
        Shelf shelf;
        const r = shelfResistance + x * (1.0 - x);
        const g = prewarp(shelfReactanceHz * hz / shelfHz / r, sampleRate);
        shelf.gain = g / (1.0 + g);
        shelf.cut = feedResistance * (1.0 - x) / r;
        shelf.boost = feedResistance * x / r;
        return shelf;
    }
}

/// A band's state: Simper's integrators (ic1eq, ic2eq).
private struct BandState
{
    double ic1 = 0;
    double ic2 = 0;
}

/// One channel's state through the pedal.
private struct Ge7Channel
{
    BandState[resonators.length] bands;
    double shelf = 0;
    double levelLowPass = 0;
}

/// The GE-7, fitted to captures of the real pedal (captures/boss/ge-7/README.md,
/// tools/capture/analyze_ge7.py — 60 sweeps within 0.23 dB rms; on guitar 0.1–0.3 dB, against
/// 0.14 for the pedal twice: tools/capture/ge7/).
///
/// The pedal is the classic one-op-amp graphic EQ: seven slider pots between the op-amp's two
/// inputs, each wiper into a series resonator to ground. With the inputs at one voltage V,
///
///     Vin  = V · (1 + R · Σ (1 − x) · B(V))
///     Vout = V · (1 + R · Σ x · B(V))
///
/// x = a slider's wiper (0 = the cut end, 1 = the boost end), B = 1 / (Z + x(1 − x)) its
/// branch's admittance. For the six LC bands B is a band-pass whose Q falls with x(1 − x) —
/// the bands narrow as they're pushed; the top slider has an RC instead (a high shelf).
/// The bands interact through the shared V, as in the pedal.
///
/// The controls aren't the pedal's panel (its printed marks aren't the dB they say, and most
/// of a slider's effect sits next to its centre): a band's slider is in dB, and `design`
/// finds the wiper that gives it; every band reaches ±15; Level is its gain in dB.
///
/// Each B is a zero-delay-feedback filter (Simper's SVF, the shelf a one-pole), so its output
/// is affine in the current V: the loop is solved per sample in closed form, then the filters
/// advance. Digital warping of the bands' skirts: within 0.4 dB of the circuit below 5 kHz,
/// up to ~1.4 dB at 8–12 kHz with mixed settings.
///
/// Then Level (its top end rolls off over GBW / gain). The pedal's ceiling isn't modelled:
/// its op-amps clip a little over a guitar's peak, a 9 V supply's limit and not the
/// equalizer's sound.
private struct Ge7
{
    Band[resonators.length] bands;
    Shelf shelf;
    double level = 1;
    double levelLowPass = 1; // the one-pole's g / (1 + g); 1: off

    /// The pedal with its `sliders` in dB and its bands at `frequenciesHz`.
    static Ge7 design(ref const double[sliderCount] sliders,
        ref const double[bandCount] frequenciesHz, double sampleRate) @safe pure nothrow @nogc {
        Ge7 pedal;
        const circuit = Circuit(frequenciesHz);
        double wiper(size_t band) {
            return circuit.wiper(band, clamp(sliders[band], cast(double) lowestDb,
                cast(double) highestDb));
        }
        foreach (i, ref band; pedal.bands) {
            band = Band.design(resonators[i], wiper(i), circuit.hz[i], sampleRate);
        }
        pedal.shelf = Shelf.design(wiper(shelfBand), circuit.hz[shelfBand], sampleRate);
        pedal.level = dbToLinear(clamp(sliders[bandCount], cast(double) lowestDb,
            cast(double) highestDb));
        const levelHz = levelGainBandwidthHz / max(1.0, pedal.level); // over its noise gain
        if (levelHz < 0.45 * sampleRate) {
            const g = prewarp(levelHz, sampleRate);
            pedal.levelLowPass = g / (1.0 + g);
        }
        return pedal;
    }

    float process(float input, ref Ge7Channel channel) const @safe pure nothrow @nogc {
        // The loop: every branch's output is G·V + S (S from its state); solve for V.
        double numerator = input;
        double denominator = 1.0;
        foreach (i, ref const band; bands) {
            const state = channel.bands[i];
            numerator -= band.cut * band.k * (band.a1 * state.ic1 - band.a2 * state.ic2);
            denominator += band.cut * band.k * band.a2;
        }
        numerator += shelf.cut * (1.0 - shelf.gain) * channel.shelf;
        denominator += shelf.cut * (1.0 - shelf.gain);
        const v = numerator / denominator;

        // The filters advance; the boost arms make the output.
        double output = v;
        foreach (i, ref const band; bands) {
            ref state = channel.bands[i];
            const v3 = v - state.ic2;
            const v1 = band.a1 * state.ic1 + band.a2 * v3;
            const v2 = state.ic2 + band.a2 * state.ic1 + band.a3 * v3;
            state.ic1 = 2.0 * v1 - state.ic1;
            state.ic2 = 2.0 * v2 - state.ic2;
            output += band.boost * band.k * v1;
        }
        output += shelf.boost * (v - tptLowPass(channel.shelf, v, shelf.gain));

        output *= level;
        if (levelLowPass < 1.0) {
            output = tptLowPass(channel.levelLowPass, output, levelLowPass);
        }
        return cast(float) output;
    }
}

private enum CutKind : ubyte
{
    low,
    high,
}

/// A cut's direct-form history.
private struct CutHistory
{
    double x1 = 0;
    double x2 = 0;
    double y1 = 0;
    double y2 = 0;
}

/// The Low Cut or the High Cut: a 2nd-order Butterworth (the Audio EQ Cookbook's), designed
/// and run in double (direct form I), its history per channel.
private struct Cut
{
    double b0 = 1;
    double b1 = 0;
    double b2 = 0;
    double a1 = 0;
    double a2 = 0;
    bool on = false; // the cut changes the signal; an open one is skipped

    /// Designs it at `hz`; returns whether it just turned on (its history then starts from
    /// silence).
    bool design(CutKind kind, double hz, double sampleRate) @safe pure nothrow @nogc {
        const f = clamp(hz, 10.0, 0.45 * sampleRate);
        const double w0 = 2.0 * pi * f / sampleRate;
        const cw = cos(w0);
        const alpha = sin(w0) / (2.0 * butterworthQ);
        const a0 = 1 + alpha;
        final switch (kind) {
            case CutKind.low:
                b0 = (1 + cw) / 2 / a0;
                b1 = -(1 + cw) / a0;
                b2 = (1 + cw) / 2 / a0;
                break;
            case CutKind.high:
                b0 = (1 - cw) / 2 / a0;
                b1 = (1 - cw) / a0;
                b2 = (1 - cw) / 2 / a0;
                break;
        }
        a1 = -2 * cw / a0;
        a2 = (1 - alpha) / a0;
        const active = kind == CutKind.low ? hz > lowCutBypassHz
                                           : hz < highCutBypassHz && hz < 0.45 * sampleRate;
        const turnedOn = active && !on;
        on = active;
        return turnedOn;
    }

    float process(float input, ref CutHistory h) const @safe pure nothrow @nogc {
        const double x = input;
        const y = b0 * x + b1 * h.x1 + b2 * h.x2 - a1 * h.y1 - a2 * h.y2;
        h.x2 = h.x1;
        h.x1 = x;
        h.y2 = h.y1;
        h.y1 = y;
        return cast(float) y;
    }
}

@Id("eq")
struct Equalizer
{
    alias Parameters = EqualizerParameters;
    enum stereoOutput = StereoOutput.none;

    mixin Channels;

    private struct Channel
    {
        Ge7Channel pedal;
        CutHistory lowCut;
        CutHistory highCut;
    }

    /// Nothing per block: the filters are designed in `configure` when a setting changes.
    private struct Block
    {
    }

    private double sampleRate = 0;
    private Ge7 pedal;
    private Cut lowCut;
    private Cut highCut;
    private EqualizerParameters applied; // what the filters are designed for
    private bool designed = false; // at this rate

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        designed = false;
        reset();
    }

    /// Designs the filters for new settings, or a new rate; a cut turning on starts from
    /// silence.
    private Block configure(in EqualizerParameters parameters) @safe nothrow @nogc {
        if (designed && parameters.sliders == applied.sliders &&
            parameters.frequenciesHz == applied.frequenciesHz &&
            parameters.lowCutHz == applied.lowCutHz && parameters.highCutHz == applied.highCutHz) {
            return Block();
        }
        pedal = Ge7.design(parameters.sliders, parameters.frequenciesHz, sampleRate);
        if (lowCut.design(CutKind.low, parameters.lowCutHz, sampleRate)) {
            foreach (ref channel; channels) {
                channel.lowCut = CutHistory.init;
            }
        }
        if (highCut.design(CutKind.high, parameters.highCutHz, sampleRate)) {
            foreach (ref channel; channels) {
                channel.highCut = CutHistory.init;
            }
        }
        applied = parameters;
        designed = true;
        return Block();
    }

    /// One channel through the pedal, then the Low Cut, then the High Cut.
    private void run(ref Channel channel, float[] samples, ref const Block) @safe nothrow @nogc {
        foreach (ref sample; samples) {
            sample = pedal.process(sample, channel.pedal);
            if (lowCut.on) {
                sample = lowCut.process(sample, channel.lowCut);
            }
            if (highCut.on) {
                sample = highCut.process(sample, channel.highCut);
            }
        }
    }
}

@safe unittest {
    // Flat, the circuit is transparent (each slider's arms are equal, so the loop gives back
    // its input): the output is the input, to rounding. `expand` is mono.
    Equalizer eq;
    eq.prepare(48_000);
    EqualizerParameters flat;
    float[960] input = void, left = void, right = 0;
    foreach (i, ref sample; input) {
        sample = (cast(int)(i * 37 % 101) - 50) / 200.0f;
    }
    left = input;
    eq.process(left[], right[], Routing.expand, flat);
    assert(left == right);
    foreach (i, sample; left) {
        assert(abs(sample - input[i]) < 1e-6f);
    }
}

@safe unittest {
    // Split blocks change nothing, in stereo; disabled, the buffers are untouched.
    Equalizer whole, split;
    whole.prepare(44_100);
    split.prepare(44_100);
    EqualizerParameters parameters = {
        sliders: [15, -10, 5, -5, 10, -15, 7.5, 10], lowCutHz: 120, highCutHz: 6000,
    };
    float[600] a = void, ar = void, b = void, br = void;
    foreach (int i; 0 .. cast(int) a.length) {
        a[i] = b[i] = (i % 97 - 48) / 64.0f;
        ar[i] = br[i] = (i % 53 - 26) / 64.0f;
    }
    whole.process(a[], ar[], Routing.stereo, parameters);
    split.process(b[0 .. 257], br[0 .. 257], Routing.stereo, parameters);
    split.process(b[257 .. $], br[257 .. $], Routing.stereo, parameters);
    assert(a == b && ar == br && a != ar);

    parameters.enabled = false;
    float[4] untouched = 0.25f, other = 0;
    whole.process(untouched[], other[], Routing.stereo, parameters);
    assert(untouched == [0.25f, 0.25f, 0.25f, 0.25f] && other == [0.0f, 0.0f, 0.0f, 0.0f]);
}
