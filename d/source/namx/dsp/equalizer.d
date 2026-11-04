module namx.dsp.equalizer;

import namx.dsp.core : RightChannel, Routing;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import std.algorithm : clamp, max, min;
import std.math : abs, cos, pow, sin, tan, PI, isFinite;

/// The GE-7's sliders: seven bands — 100, 200, 400, 800 Hz, 1.6, 3.2 and 6.4 kHz — then Level.
enum bandCount = 7;
enum sliderCount = bandCount + 1;

/// The sliders' travel: the pedal's printed scale, flat at 0.
private enum float lowestMark = -15;
private enum float highestMark = 15; /// ditto

/// The cuts' spans; at the outer end each is off.
private enum float lowCutOffHz = 20;
private enum float lowestHighCutHz = 2000; /// ditto
private enum float highCutOffHz = 20_000; /// ditto

/// The Equalizer: a model of a Boss GE-7 Equalizer — its seven sliders and Level on the
/// pedal's printed scale — then a Low Cut and a High Cut (2nd-order Butterworth, the Audio EQ
/// Cookbook's; 20 Hz / 20 kHz = off), in that order (EQProcessor.h, Ge7Eq.h). No stereo
/// output: a stereo input runs each channel through its own state, anything else is mono.
/// The filters are designed again only when a setting changes.
struct EqualizerParameters
{
    bool enabled = true; // on in a new session, as in the app
    /// On the printed scale: the bands from 100 Hz up, then Level.
    @Knob("Slider", lowestMark, highestMark) double[sliderCount] sliders = 0;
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

/// 100 Hz … 3.2 kHz as fitted: each resonance within 10 % of its label, nearly equal parts.
private static immutable Resonator[6] resonators = [
    Resonator(91.073, 0.103959, 0.0350521),
    Resonator(195.793, 0.104971, 0.0354248),
    Resonator(369.663, 0.114781, 0.0355095),
    Resonator(728.969, 0.123768, 0.0368241),
    Resonator(1529.48, 0.100821, 0.0355075),
    Resonator(3280.54, 0.121532, 0.0375891),
];

/// The 6.4 kHz slider's RC in place of a resonator (a high shelf): its corner relative to its
/// own resistance, and that resistance.
private enum double shelfHz = 3889.31;
private enum double shelfResistance = 0.0831582;

/// The printed marks and what each one is, fitted to the marks session (the study's "The
/// sliders' law": the marks aren't the dB they say, and boosts move faster than cuts): the
/// band sliders' wiper (0 the cut end, 1 the boost end; one law for all seven) and Level's dB.
private static immutable double[9] marks = [-15.0, -10.0, -7.5, -5.0, 0.0, 5.0, 7.5, 10.0, 15.0];
private static immutable double[9] bandWipers = [
    0.0, 0.035153, 0.059777, 0.130915, 0.5, 0.92429, 0.965621, 0.984501, 1.0,
];
private static immutable double[9] levelDb = [
    -14.74, -13.41, -11.5, -10.77, 0.0, 8.63, 11.67, 12.75, 14.73,
];

/// The wiper never quite reaches a pot's end, as in the fit (tools/capture/analyze_ge7.py).
private enum double wiperMargin = 1e-6;

/// Level's top end: the op-amp's gain-bandwidth over the stage's noise gain.
private enum double levelGainBandwidthHz = 105_543.0;

/// Every stage clips at one ceiling, +1.8 dB over the guitar's peak whatever the sliders and
/// Level — re an assumed −6 dBFS post-amp guitar peak, like the other pedal models.
private enum double referenceDbfs = -6.0;
private enum double ceilingDb = 1.8;
/// The soft clip's exponent: nearly hard, rounded.
private enum double clipKnee = 10.0;

/// The bilinear prewarp's tangent stays finite: a corner at or past Nyquist (at a low rate)
/// stops just below it.
private enum double prewarpLimit = 0.49 * PI;

/// The cuts' Q: a Butterworth's 1/√2, rounded as in the C++.
private enum double butterworthQ = 0.7071;

/// A cut at its knob's end is off (with the app's slack for its "Off" label).
private enum double lowCutBypassHz = lowCutOffHz + 0.5;
private enum double highCutBypassHz = highCutOffHz - 1.0;

/// `values` at a slider's `mark`, linear between the printed marks.
private double atMark(ref const double[9] values, double mark) @safe pure nothrow @nogc {
    const m = clamp(mark, marks[0], marks[$ - 1]);
    size_t i = 1;
    while (i < marks.length - 1 && m > marks[i]) {
        ++i;
    }
    const t = (m - marks[i - 1]) / (marks[i] - marks[i - 1]);
    return values[i - 1] + t * (values[i] - values[i - 1]);
}

private double wiper(double mark) @safe pure nothrow @nogc {
    return clamp(atMark(bandWipers, mark), wiperMargin, 1.0 - wiperMargin);
}

private double dbToLinear(double db) @safe pure nothrow @nogc {
    return pow(10.0, db / 20.0);
}

/// The bilinear transform's prewarped gain g for a corner at `hz`.
private double prewarp(double hz, double sampleRate) @safe pure nothrow @nogc {
    return tan(min(PI * hz / sampleRate, prewarpLimit));
}

/// The rounded clip toward ±ceiling; exact (to 0.0004 dB) under half of it.
private double clip(double v, double ceiling) @safe pure nothrow @nogc {
    const a = abs(v) / ceiling;
    if (a < 0.5) {
        return v;
    }
    return v / pow(1.0 + pow(a, clipKnee), 1.0 / clipKnee);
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

    static Band design(ref const Resonator resonator, double x, double sampleRate)
        @safe pure nothrow @nogc {
        Band band;
        const r = resonator.resistance + x * (1.0 - x);
        band.k = r / resonator.impedance;
        const g = prewarp(resonator.hz, sampleRate);
        band.a1 = 1.0 / (1.0 + g * (g + band.k));
        band.a2 = g * band.a1;
        band.a3 = g * band.a2;
        band.cut = feedResistance * (1.0 - x) / r;
        band.boost = feedResistance * x / r;
        return band;
    }
}

/// The 6.4 kHz slider's branch: the RC's high-pass (the input less a one-pole low-pass) and
/// the slider's two arms.
private struct Shelf
{
    double gain = 0; // the one-pole's g / (1 + g)
    double cut = 0;
    double boost = 0;

    static Shelf design(double x, double sampleRate) @safe pure nothrow @nogc {
        Shelf shelf;
        const r = shelfResistance + x * (1.0 - x);
        const g = prewarp(shelfHz * shelfResistance / r, sampleRate);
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
/// tools/capture/analyze_ge7.py — 60 sweeps within 0.23 dB rms).
///
/// The pedal is the classic one-op-amp graphic EQ: seven slider pots between the op-amp's two
/// inputs, each wiper into a series resonator to ground. With the inputs at one voltage V,
///
///     Vin  = V · (1 + R · Σ (1 − x) · B(V))
///     Vout = V · (1 + R · Σ x · B(V))
///
/// x = a slider's wiper (0 = the cut end, 1 = the boost end), B = 1 / (Z + x(1 − x)) its
/// branch's admittance. For the six LC bands B is a band-pass whose Q falls with x(1 − x) —
/// the bands narrow as they're pushed; the 6.4 kHz slider has an RC instead (a high shelf).
/// The bands interact through the shared V, as in the pedal.
///
/// Each B is a zero-delay-feedback filter (Simper's SVF, the shelf a one-pole), so its output
/// is affine in the current V: the loop is solved per sample in closed form, then the filters
/// advance. Digital warping of the bands' skirts: within 0.4 dB of the circuit below 5 kHz,
/// up to ~1.4 dB at 8–12 kHz with mixed settings.
///
/// Then Level (its dB per printed mark, measured; its top end rolls off over GBW / gain) and
/// the ceiling, after each stage.
private struct Ge7
{
    Band[resonators.length] bands;
    Shelf shelf;
    double level = 1;
    double levelLowPass = 1; // the one-pole's g / (1 + g); 1: off
    double ceiling = 1;

    /// The pedal with its `sliders` on the printed scale.
    static Ge7 design(ref const double[sliderCount] sliders, double sampleRate)
        @safe pure nothrow @nogc {
        Ge7 pedal;
        foreach (i, ref band; pedal.bands) {
            band = Band.design(resonators[i], wiper(sliders[i]), sampleRate);
        }
        pedal.shelf = Shelf.design(wiper(sliders[bandCount - 1]), sampleRate);
        pedal.level = dbToLinear(atMark(levelDb, sliders[bandCount]));
        const levelHz = levelGainBandwidthHz / max(1.0, pedal.level); // over its noise gain
        if (levelHz < 0.45 * sampleRate) {
            const g = prewarp(levelHz, sampleRate);
            pedal.levelLowPass = g / (1.0 + g);
        }
        pedal.ceiling = dbToLinear(referenceDbfs + ceilingDb);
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
        const step = (v - channel.shelf) * shelf.gain;
        const low = step + channel.shelf;
        channel.shelf = low + step;
        output += shelf.boost * (v - low);

        output = clip(output, ceiling) * level;
        if (levelLowPass < 1.0) {
            const levelStep = (output - channel.levelLowPass) * levelLowPass;
            const lowPassed = levelStep + channel.levelLowPass;
            channel.levelLowPass = lowPassed + levelStep;
            output = lowPassed;
        }
        return cast(float) clip(output, ceiling);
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
    CutHistory[2] history;
    bool on = false; // the cut changes the signal; an open one is skipped

    /// Designs it at `hz`; a cut turning on starts from silence.
    void design(CutKind kind, double hz, double sampleRate) @safe pure nothrow @nogc {
        const f = clamp(hz, 10.0, 0.45 * sampleRate);
        const double w0 = 2.0 * PI * f / sampleRate;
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
        if (active && !on) {
            history[] = CutHistory.init;
        }
        on = active;
    }

    float process(float input, size_t channel) @safe pure nothrow @nogc {
        ref h = history[channel];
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

    private double sampleRate = 0;
    private Ge7 pedal;
    private Ge7Channel[2] channels;
    private Cut lowCut;
    private Cut highCut;
    private EqualizerParameters applied; // what the filters are designed for
    private bool designed = false; // at this rate
    private RightChannel right;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        designed = false;
        reset();
    }

    void reset() @safe nothrow @nogc {
        channels[] = Ge7Channel.init;
        lowCut.history[] = CutHistory.init;
        highCut.history[] = CutHistory.init;
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in EqualizerParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0) {
        if (!parameters.enabled) {
            return;
        }
        apply(parameters);
        // No stereo output: only a stereo input keeps two channels (`expand` is mono here).
        const stereo = routing == Routing.stereo;
        if (right.needsSync(stereo ? Routing.stereo : Routing.mono)) {
            channels[1] = channels[0];
            lowCut.history[1] = lowCut.history[0];
            highCut.history[1] = highCut.history[0];
        }
        foreach (i, ref sample; left) {
            sample = equalize(sample, 0);
            rightBuffer[i] = stereo ? equalize(rightBuffer[i], 1) : sample;
        }
    }

    /// Designs the filters for new settings, or a new rate.
    private void apply(in EqualizerParameters parameters) @safe nothrow @nogc {
        if (designed && parameters.sliders == applied.sliders &&
            parameters.lowCutHz == applied.lowCutHz && parameters.highCutHz == applied.highCutHz) {
            return;
        }
        pedal = Ge7.design(parameters.sliders, sampleRate);
        lowCut.design(CutKind.low, parameters.lowCutHz, sampleRate);
        highCut.design(CutKind.high, parameters.highCutHz, sampleRate);
        applied = parameters;
        designed = true;
    }

    /// One sample of `channel` through the pedal, then the Low Cut, then the High Cut.
    private float equalize(float sample, size_t channel) @safe nothrow @nogc {
        sample = pedal.process(sample, channels[channel]);
        if (lowCut.on) {
            sample = lowCut.process(sample, channel);
        }
        if (highCut.on) {
            sample = highCut.process(sample, channel);
        }
        return sample;
    }
}

@safe unittest {
    // Flat, the circuit is transparent (each slider's arms are equal, so the loop gives back
    // its input): under the clip the output is the input, to rounding. `expand` is mono.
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
