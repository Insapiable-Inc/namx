/// The Drive's clipping stage: the Tube Screamer's (TS808/TS9) op-amp and diode circuit as a
/// wave digital filter, run at 4× the sample rate. The WDF elements and the diode pair's
/// closed-form solution are chowdsp_wdf's (BSD-3; D'Angelo's Wright-ω approximations, MIT),
/// ported for this one circuit (TubeScreamerClipper.h).
///
/// The clipper is a non-inverting op-amp stage: the inverting input follows the input voltage
/// Vin, so the current through the 4.7 kΩ + 47 nF leg to ground, I = Vin · sC / (1 + sRC) (a
/// 720 Hz high-pass over 4.7 kΩ), all flows through the feedback network — 51 kΩ plus the
/// 500 kΩ Drive pot, in parallel with 51 pF and two antiparallel 1N914 diodes — and the output
/// is Vin plus the voltage across it. So only what's above ~720 Hz gets the gain (21–41 dB) and
/// the diodes' soft clipping, and the clean signal is added back: the TS's mid hump and tight
/// lows. As a WDF: that current is a current source with the feedback resistance beside it,
/// the 51 pF in parallel, and the diode pair at the root.
module namx.dsp.tubescreamer;

import namx.dsp.math : pi, log, tan;

/// The feedback leg: 51 kΩ and the 500 kΩ log pot (≈ quadratic in Drive), 51 pF.
private static immutable float seriesOhms = 51.0e3f;
private static immutable float potOhms = 500.0e3f; /// ditto
private static immutable float feedbackFarads = 51.0e-12f; /// ditto
/// The leg to ground, a high-pass at 1 / (2π · 4.7 kΩ · 47 nF) ≈ 720 Hz.
private static immutable float legOhms = 4.7e3f;
private static immutable double legFarads = 47.0e-9; /// ditto
/// The 1N914: saturation current, thermal voltage and ideality factor (Yeh 2007).
private static immutable float diodeAmps = 2.52e-9f;
private static immutable float thermalVolts = 25.85e-3f; /// ditto
private static immutable float ideality = 1.752f; /// ditto

/// The oversampling: two 2× stages each way, through half-band FIRs of this many taps.
private enum taps = 31;

/// One circuit (per channel), volts in and out (the caller scales full scale to volts).
/// Nothing here allocates.
struct ClippingStage
{
    /// The oversampling filters' delay, in base-rate samples: each half-band FIR delays
    /// (taps − 1) / 2 samples at its own rate, up and down, at 2× and 4×.
    enum double latencySamples = 2.0 * ((taps - 1) / 2.0 / 2.0 + (taps - 1) / 2.0 / 4.0);

    private Circuit circuit;
    private float highPassIn = 1; // the leg's high-pass: y = in · (x − x₁) + back · y₁
    private float highPassBack = 0;
    private float previousInput = 0;
    private float previousCurrent = 0;
    private HalfBand up2;
    private HalfBand up4;
    private HalfBand down4;
    private HalfBand down2;

    /// For `sampleRate` (the circuit runs at 4×); resets.
    void prepare(double sampleRate) @safe nothrow @nogc {
        const oversampledRate = 4.0 * sampleRate;
        circuit.prepare(cast(float) oversampledRate);
        const highPassHz = 1.0 / (2.0 * pi * legOhms * legFarads);
        const k = tan(pi * highPassHz / oversampledRate); // bilinear, at the oversampled rate
        highPassIn = cast(float)(1.0 / (1.0 + k));
        highPassBack = cast(float)((1.0 - k) / (1.0 + k));
        reset();
    }

    void reset() @safe nothrow @nogc {
        circuit.reset();
        previousInput = previousCurrent = 0;
        up2 = HalfBand.init;
        up4 = HalfBand.init;
        down4 = HalfBand.init;
        down2 = HalfBand.init;
    }

    /// Drive, 0–1: the pot's resistance.
    void drive(float amount) @safe nothrow @nogc
    in (amount >= 0 && amount <= 1) {
        circuit.feedbackOhms(seriesOhms + potOhms * amount * amount);
    }

    /// One sample through: up to 4× (zero-stuffed and filtered twice, each stage's gain 2
    /// restoring the level), the circuit, and back down (filtered, every other sample kept).
    float process(float volts) @safe nothrow @nogc {
        float[2] twice = [2.0f * up2.filter(volts), 2.0f * up2.filter(0.0f)];
        float[4] fourTimes;
        foreach (i, x; twice) {
            fourTimes[2 * i] = 2.0f * up4.filter(x);
            fourTimes[2 * i + 1] = 2.0f * up4.filter(0.0f);
        }
        float[2] decimated;
        foreach (i, ref y; decimated) {
            y = down4.filter(step(fourTimes[2 * i]));
            down4.filter(step(fourTimes[2 * i + 1]));
        }
        const output = down2.filter(decimated[0]);
        down2.filter(decimated[1]);
        return output;
    }

    /// One oversampled step: the leg's current drives the feedback network; the output is the
    /// input plus the voltage across it.
    private float step(float volts) @safe nothrow @nogc {
        const current = highPassIn * (volts - previousInput) + highPassBack * previousCurrent;
        previousInput = volts;
        previousCurrent = current;
        return volts + circuit.solve(current / legOhms);
    }
}

/// The feedback network as a wave digital filter: the current source with the feedback
/// resistance (port 1) and the capacitor (port 2) on a parallel adaptor, the diode pair at
/// the root. Waves: a incident, b reflected; a port's voltage is (a + b) / 2. The adaptor's
/// and the diodes' constants follow the ports' impedances (R, and G = 1 / R).
private struct Circuit
{
    private float sourceOhms = seriesOhms; // port 1: R; it reflects R · I
    private float sourceConductance = 0;
    private float sourceIncident = 0;
    private float sourceReflected = 0;
    private float capacitorConductance = 0; // port 2: R = 1 / (2 C fs); it reflects its last a
    private float capacitorIncident = 0;
    private float capacitorReflected = 0;
    private float stored = 0; // the capacitor's state
    private float adaptorOhms = 1; // the parallel adaptor, seen from the root
    private float port1Share = 1; // G₁ / G
    private float portDifference = 0; // b₂ − b₁
    private float adaptorReflected = 0;
    private DiodePair diodes;
    private float sampleRate = 48_000;

    void prepare(float rate) @safe nothrow @nogc {
        sampleRate = rate;
        adapt();
        reset();
    }

    void reset() @safe nothrow @nogc {
        stored = 0;
    }

    void feedbackOhms(float ohms) @safe nothrow @nogc {
        if (ohms != sourceOhms) {
            sourceOhms = ohms;
            adapt();
        }
    }

    /// The voltage across the network with `amps` from the source.
    float solve(float amps) @safe nothrow @nogc {
        // Up from the leaves: each port's reflection, the adaptor's toward the root.
        sourceReflected = sourceOhms * amps;
        capacitorReflected = stored;
        portDifference = capacitorReflected - sourceReflected;
        adaptorReflected = capacitorReflected - port1Share * portDifference;
        // The root's answer, back down.
        const down = diodes.reflect(adaptorReflected);
        const b2 = adaptorReflected - capacitorReflected + down;
        sourceIncident = b2 + portDifference;
        capacitorIncident = b2;
        stored = b2;
        return (capacitorIncident + capacitorReflected) * 0.5f;
    }

    /// The impedances after a change of resistance or rate, up to the root.
    private void adapt() @safe nothrow @nogc {
        sourceConductance = 1.0f / sourceOhms;
        const capacitorOhms = 1.0f / (2.0f * feedbackFarads * sampleRate);
        capacitorConductance = 1.0f / capacitorOhms;
        const conductance = sourceConductance + capacitorConductance;
        adaptorOhms = 1.0f / conductance;
        port1Share = sourceConductance / conductance;
        diodes.adapt(adaptorOhms);
    }
}

/// Two antiparallel diodes at the root, solved in closed form (Werner et al., "An Improved and
/// Generalized Diode Clipper Model for Wave Digital Filters", eq. 39; chowdsp's "Best").
private struct DiodePair
{
    private float thermal = 1; // n · Vt
    private float twoThermal = 2;
    private float overThermal = 1;
    private float logScaled = 0; // ln(R · Is / Vt)

    /// For a port of `ohms`.
    void adapt(float ohms) @safe nothrow @nogc {
        thermal = thermalVolts * ideality;
        twoThermal = 2.0f * thermal;
        overThermal = 1.0f / thermal;
        const scaled = ohms * diodeAmps;
        logScaled = log(scaled * overThermal);
    }

    /// The wave reflected for incident `a`.
    float reflect(float a) @safe nothrow @nogc {
        const lambda = cast(float)((0.0f < a) - (a < 0.0f));
        const over = lambda * a * overThermal;
        return a - twoThermal * lambda * (omega4(logScaled + over) - omega4(logScaled - over));
    }
}

/// Wright's ω (ω + ln ω = x), D'Angelo's fourth-order approximation: the third order's, one
/// Newton-like step refined.
private float omega4(float x) @safe pure nothrow @nogc {
    const y = omega3(x);
    return y - (y - expApproximation(x - y)) / (y + 1.0f);
}

private float omega3(float x) @safe pure nothrow @nogc {
    static immutable float low = -3.341459552768620; // below it, 0; from `high` on, x − ln x
    static immutable float high = 8.0;
    static immutable float[4] fit = [-1.314293149877800e-3, 4.775931364975583e-2,
                                     3.631952663804445e-1, 6.313183464296682e-1];
    // Both pieces computed and one selected, as chowdsp does: no branch on the signal to
    // mispredict.
    const polynomial = cubic(fit, x);
    const asymptote = x - logApproximation(x);
    const y = x < high ? polynomial : asymptote;
    return x < low ? 0.0f : y;
}

/// ln x from the exponent's bits and a cubic in the mantissa (fitted on [1, 2]).
private float logApproximation(float x) @safe pure nothrow @nogc {
    static immutable float[4] log2Fit = [0.1640425613334452, -1.098865286222744,
                                         3.148297929334117, -2.213475204444817];
    static immutable float ln2 = 0.693147180559945f;
    FloatBits v = {value: x};
    const exponentBits = v.bits & 0x7f80_0000;
    const exponent = (exponentBits >> 23) - 127;
    v.bits = (v.bits - exponentBits) | 0x3f80_0000; // the mantissa, in [1, 2)
    return ln2 * (cast(float) exponent + cubic(log2Fit, v.value));
}

/// e^x as 2^(x log₂ e): the integer part into the exponent's bits, a cubic for the rest
/// (fitted on [0, 1]).
private float expApproximation(float x) @safe pure nothrow @nogc {
    static immutable float[4] pow2Fit = [0.07944154167983575, 0.2274112777602189,
                                         0.6931471805599453, 1.0];
    static immutable float log2e = 1.442695040888963f;
    const scaled = log2e * x;
    const y = -126.0f < scaled ? scaled : -126.0f;
    const truncated = cast(int) y;
    const whole = y < 0.0f ? truncated - 1 : truncated;
    FloatBits power = {bits: (whole + 127) << 23};
    return power.value * cubic(pow2Fit, y - cast(float) whole);
}

/// c₀x³ + c₁x² + c₂x + c₃ by Estrin's scheme, as chowdsp evaluates it (the order matters to
/// the last bit).
private float cubic(ref const float[4] c, float x) @safe pure nothrow @nogc {
    return (c[3] + c[2] * x) + (c[1] + c[0] * x) * (x * x);
}

private union FloatBits
{
    float value;
    int bits;
}

/// The half-band low-pass (a quarter of the rate): a windowed sinc (Kaiser, β = 8), unit DC
/// gain. Symmetric, so it needn't be reversed for the convolution. Computed at run time: CTFE
/// rounds some taps differently from the C++'s (IEEE double) design.
private immutable float[taps] halfBand;

shared static this() {
    // I₀, the modified Bessel function, by its series.
    static double besselI0(double x) {
        double sum = 1.0, term = 1.0;
        foreach (k; 1 .. 30) {
            term *= (x / (2.0 * k)) * (x / (2.0 * k));
            sum += term;
        }
        return sum;
    }

    import std.algorithm : max;
    import std.math : sqrt;

    enum middle = (taps - 1) / 2;
    enum double beta = 8.0;
    float[taps] h;
    double total = 0.0;
    foreach (n; 0 .. taps) {
        const m = n - middle;
        // sin(π m / 2) / (π m): ½ at 0, 0 for even m, ±1 / (π m) for odd.
        double sinc = 0.5;
        if (m != 0) {
            sinc = m % 2 == 0 ? 0.0 : (m % 4 == 1 || m % 4 == -3 ? 1.0 : -1.0) / (pi * m);
        }
        const r = cast(double) m / middle;
        const window = besselI0(beta * sqrt(max(0.0, 1.0 - r * r))) / besselI0(beta);
        h[n] = cast(float)(sinc * window);
        total += sinc * window;
    }
    foreach (ref tap; h) {
        tap = cast(float)(tap / total);
    }
    halfBand = h;
}

/// A half-band FIR over a history kept twice (2 × taps), so the last `taps` inputs are
/// always contiguous.
private struct HalfBand
{
    private float[2 * taps] history = 0;
    private size_t position;

    float filter(float x) @safe nothrow @nogc {
        history[position] = x;
        history[position + taps] = x;
        const window = history[position + 1 .. position + 1 + taps]; // oldest first
        float sum = 0;
        foreach (k, tap; halfBand) {
            sum += tap * window[k];
        }
        position = position + 1 == taps ? 0 : position + 1;
        return sum;
    }
}

@safe unittest {
    import std.algorithm : equal;
    import std.range : retro;

    assert(halfBand[].equal(halfBand[].retro)); // symmetric, as HalfBand.filter assumes
}

@safe unittest {
    // Pushed, a 1 V, 1 kHz tone clips: unclipped the network's ~41 dB would put ~100 V
    // across it; the diodes hold that to about a volt over the input.
    ClippingStage stage;
    stage.prepare(48_000);
    stage.drive(1);
    float peak = 0;
    foreach (i; 0 .. 4800) {
        import namx.dsp.math : sin;

        const y = stage.process(cast(float)(sin(2 * pi * 1000 * i / 48_000.0)));
        if (i > 480) {
            peak = y > peak ? y : peak;
        }
    }
    assert(peak > 1.2f && peak < 2.0f);
}
