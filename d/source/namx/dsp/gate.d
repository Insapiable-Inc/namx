module namx.dsp.gate;

import namx.dsp.core : Routing, referenceDbfs;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.math : exp, log, log10, pi, pow, tan;
import std.algorithm : clamp, max, min;
import std.math : isFinite, sqrt;

/// The Noise Gate: a model of a Boss NS-2 Noise Suppressor in its Reduction mode — its control
/// circuit, fitted to the gain read directly (2026-11-21: the signal into INPUT, a steady probe
/// into RETURN, so the output is the probe times the gain at every instant;
/// captures/boss/ns-2/README.md → The gain read directly, tools/capture/ns2/; Ns2Gate.h). Not
/// a hard gate: from closed to open the gain follows the input's level, linearly in amplitude,
/// over about 7 dB, and a louder input holds it open for a while after.
///
/// In volts above the pedal's 4.5 V reference:
///
///     u   the input → two high-passes → the Threshold amplifier (its gain; its bandwidth
///         falls as the gain rises)
///     w   |u|, clamped (the amplifier's swing), smoothed over 0.1 ms: the rectifier's output
///     v   the hold capacitor: charged at once through a diode from w less a diode's drop,
///         discharged through the Decay pot back into the rectifier's output (so only while
///         v > w: a signal that carries on slows the closing)
///     g   the gain: v / span, from the floor to 1 (the VCA is linear in its control voltage,
///         which the pedal clamps at fully open)
///
/// A loud note charges v well past the span: the gain holds at 1 until v has fallen back to it
/// (the longer, the slower Decay is), then falls with v. A quiet one settles where the diode's
/// current into the capacitor balances the pot's out of it: the gain creeps for a while after
/// each change of level, as the pedal's does.
struct GateParameters
{
    bool enabled = false;
    /// The pedal's Threshold, on the first model's scale: where that model opened, dBFS.
    @Knob("Threshold", opensLowDbfs, opensHighDbfs, "dBFS") float thresholdDb = -70;
    /// The pedal's Decay, on the first model's scale: ms.
    @Knob("Release", decayMs[0], decayMs[$ - 1], "ms", Taper.logarithmic) float releaseMs = 100;
}

/// The knobs keep the scales the first model gave them (2026-10-27), which place the pedal's
/// positions — Threshold as a level in dB re referenceDbfs (plus openDb: where that model's
/// switch opened), Decay in ms — at 7:00, 9:00, 12:00, 3:00, 5:00.
private enum openDb = 1.29f;
private static immutable float[5] thresholdDb = [-69.40f, -69.02f, -66.72f, -49.40f, -27.33f];
private static immutable float[5] decayMs = [24.6f, 63.5f, 93.0f, 145.1f, 460.3f];

/// The Threshold knob's span, dBFS.
private enum opensLowDbfs = thresholdDb[0] + openDb + referenceDbfs;
private enum opensHighDbfs = thresholdDb[$ - 1] + openDb + referenceDbfs;

/// Open, the pedal is 0.6 dB over its bypass at 1 kHz.
private enum openGainDb = 0.6f;

/// The open path's top end, re its 1 kHz gain: flat to 3 kHz, −1.3 dB at 8 kHz, −2.4 at
/// 12 kHz, −3.1 at 20 kHz (within 0.09 dB). A low shelf that the chain scales to unity at
/// 1 kHz: in effect a −3.7 dB high shelf.
private static immutable FilterSection[1] tone = [
    FilterSection(FilterKind.lowShelf, 8168.4f, 0.623f, 3.69f),
];

/// The control circuit's parts and fit (tools/capture/ns2/circuit.py). Kept in a static
/// immutable struct, not enums: the arithmetic on them must happen at run time, in double, as
/// the C++ does it.
private struct Circuit
{
    double capacitor; /// C19, farads
    double highPassHz; /// twice: the amplifier's two input networks
    double rectifierHz; /// 100 kΩ · 1 nF across the rectifier
    /// The Threshold amplifier at 12:00, 3:00, 5:00: the log of its gain (volts at the
    /// rectifier per guitar's peak) and of its bandwidth (Hz).
    double[3] logGain;
    double[3] logBandwidth;
    /// The Decay pot with its series resistor at decayMs's five positions, log ohms (5.2 k,
    /// 21 k, 38 k, 136 k, 178 k). 7:00, 12:00 and 5:00 from the session; 3:00 from the reamp of
    /// 2026-11-08; 9:00 placed between its neighbours as the first model's Decay was.
    double[5] logOhms;
    double ceiling; /// the most the rectifier gives, volts
    /// The diode into the capacitor: i = saturation · (exp(V / thermal) − 1); the drop ahead
    /// of it (the same diode at the 85 µA its load draws); the most its driver gives, amperes.
    double thermal;
    double saturation;
    double drop;
    double mostCurrent;
    double span; /// the capacitor's voltage at fully open
    double floor; /// closed: −38.4 dB
    /// The pedal's own noise at the amplifier's input, re the guitar's peak (−106 dB): at a
    /// low Threshold it keeps the gate a few dB off its floor.
    double noise;
}

private static immutable Circuit circuit = {
    capacitor: 4.7e-6,
    highPassHz: 81.4,
    rectifierHz: 1592.0,
    logGain: [8.4987, 6.6297, 4.3704],
    logBandwidth: [6.8088, 8.5378, 9.9814],
    logOhms: [8.5622, 9.9776, 10.5471, 11.8200, 12.0888],
    ceiling: 2.6488,
    thermal: 0.0985,
    saturation: 3.0150e-07,
    drop: 0.5558,
    mostCurrent: 0.02,
    span: 0.8355,
    floor: 0.012,
    noise: 4.924e-06,
};

/// The deepest attenuation the meter shows.
enum maximumReductionDb = 60.0f;

@Id("gate")
struct NoiseGate
{
    alias Parameters = GateParameters;
    enum stereoOutput = StereoOutput.none;

    mixin Channels;

    /// One channel's circuit: the two high-passes, the amplifier's low-pass, the rectifier's
    /// smoothed level and the hold capacitor's voltage; then the open path's tone.
    private struct Channel
    {
        double firstIn = 0;
        double firstOut = 0;
        double secondIn = 0;
        double secondOut = 0;
        double lowPassed = 0;
        double level = 0;
        double held = 0;
        BiquadChainState!1 tone;
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        double gain; /// the Threshold amplifier's
        double lowKeep; /// its bandwidth, as a one-pole's per-sample keep
        double discharge; /// the capacitor's per-sample loss per volt over the rectifier's
    }

    private double sampleRate = 48_000;
    private double step = 1.0 / 48_000; // one sample, seconds
    private double highB = 1; // the high-passes' bilinear one-pole
    private double highA = 0;
    private double smoothing = 1; // the rectifier's per-sample step
    private double chargeKeep = 1; // the diode's closed form over a sample
    private double ramp = 0; // the most its driver charges the capacitor in a sample, volts
    private float reference = 1; // the guitar's peak, linear
    private float openGain = 1;
    private BiquadChain!1 toneChain;
    private float reduction = 0;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        step = 1.0 / rate;
        const k = tan(pi * circuit.highPassHz / rate);
        highB = 1.0 / (1.0 + k);
        highA = (1.0 - k) / (1.0 + k);
        smoothing = 1.0 - exp(-2.0 * pi * circuit.rectifierHz / rate);
        chargeKeep = exp(-step * circuit.saturation / (circuit.capacitor * circuit.thermal));
        ramp = circuit.mostCurrent * step / circuit.capacitor;
        reference = pow(10.0f, referenceDbfs / 20.0f);
        openGain = pow(10.0f, openGainDb / 20.0f);
        toneChain.design(tone[], rate);
        reset();
    }

    /// The deepest attenuation (dB, ≥ 0) since the last take, for the meter.
    float takeReductionDb() @safe nothrow @nogc {
        const result = reduction;
        reduction = 0;
        return result;
    }

    /// Between the measured positions the amplifier's gain and bandwidth (12:00, 3:00, 5:00)
    /// and the pot's resistance are log-linear in the knob's value; under 12:00 Threshold goes
    /// on along the 12:00 to 3:00 line.
    private Block configure(in GateParameters parameters) const @safe nothrow @nogc {
        const float position = clamp(parameters.thresholdDb, opensLowDbfs, opensHighDbfs)
            - referenceDbfs - openDb;
        const double threshold = position;
        size_t i = threshold < thresholdDb[3] ? 0 : 1;
        const float width = thresholdDb[i + 3] - thresholdDb[i + 2];
        const double along = (threshold - thresholdDb[i + 2]) / width;
        Block block;
        const gains = circuit.logGain;
        const bandwidths = circuit.logBandwidth;
        block.gain = exp(gains[i] + along * (gains[i + 1] - gains[i]));
        const double bandwidth = exp(bandwidths[i] + along * (bandwidths[i + 1] - bandwidths[i]));
        block.lowKeep = exp(-2.0 * pi * min(bandwidth, 0.45 * sampleRate) / sampleRate);

        const float ms = clamp(parameters.releaseMs, decayMs[0], decayMs[$ - 1]);
        i = 0;
        while (i + 2 < decayMs.length && ms > decayMs[i + 1]) {
            ++i;
        }
        // In float, as the C++'s std::log(float) is.
        const float across = log(ms / decayMs[i]) / log(decayMs[i + 1] / decayMs[i]);
        const double fraction = across;
        const ohms = circuit.logOhms;
        const double resistance = exp(ohms[i] + fraction * (ohms[i + 1] - ohms[i]));
        block.discharge = step / (resistance * circuit.capacitor);
        return block;
    }

    private void run(ref Channel channel, float[] samples, ref const Block block)
        @safe nothrow @nogc {
        float least = 1;
        foreach (ref sample; samples) {
            const float gain = control(channel, sample / reference, block);
            least = min(least, gain);
            sample = channel.tone.process(sample * (gain * openGain), toneChain);
        }
        reduction = max(reduction, min(-20.0f * log10(least), maximumReductionDb));
    }

    /// One sample through the control circuit: x is the input, 1.0 = the guitar's peak.
    /// Returns the gain, the floor … 1.
    private float control(ref Channel channel, float x, ref const Block block)
        const @safe pure nothrow @nogc {
        const double first = highB * (x - channel.firstIn) + highA * channel.firstOut;
        channel.firstIn = x;
        channel.firstOut = first;
        const double second = highB * (first - channel.secondIn) + highA * channel.secondOut;
        channel.secondIn = first;
        channel.secondOut = second;
        channel.lowPassed = second + block.lowKeep * (channel.lowPassed - second);
        const double u = block.gain * channel.lowPassed;
        const double noise = block.gain * circuit.noise;
        channel.level += smoothing * (min(sqrt(u * u + noise * noise), circuit.ceiling)
                                      - channel.level);
        // The diode into the capacitor, solved over the sample (dv/dt = Is/C · (exp((p − v) /
        // thermal) − 1) has a closed form), its driver's current limited.
        const double from = channel.level - circuit.drop;
        if (from > channel.held) {
            const double gap = exp((channel.held - from) / circuit.thermal);
            const double z = 1.0 - (1.0 - gap) * chargeKeep;
            channel.held = min(from + circuit.thermal * log(z), channel.held + ramp);
        }
        if (channel.held > channel.level) {
            channel.held -= (channel.held - channel.level) * block.discharge;
        }
        return cast(float) clamp(channel.held / circuit.span, circuit.floor, 1.0);
    }
}

@safe unittest {
    // Split blocks change nothing; a loud note held opens it fully (after the first samples'
    // charge); silence after it closes it to the floor.
    NoiseGate whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    GateParameters parameters = {enabled: true, thresholdDb: -40};
    float[960] a = 0.5f, ar = 0, b = 0.5f, br = 0;
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 333], br[0 .. 333], Routing.mono, parameters);
    split.process(b[333 .. $], br[333 .. $], Routing.mono, parameters);
    assert(a == b && ar == br && a == ar);
    whole.takeReductionDb();

    float[960] loud = 0.5f, loudRight = 0;
    whole.process(loud[], loudRight[], Routing.mono, parameters);
    assert(whole.takeReductionDb() == 0);

    float[48_000] quiet = 1e-4f, quietRight = 0;
    whole.process(quiet[], quietRight[], Routing.mono, parameters);
    assert(whole.takeReductionDb() > 30);
}
