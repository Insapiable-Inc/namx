module namx.dsp.wah;

import namx.dsp.core : RightChannel, Routing;
import namx.dsp.knobs : clockPositions, dbToGain, knobMap;
import ranges = namx.dsp.constants;
import std.algorithm : clamp, max, min;
import std.math : exp, isFinite, lround, pow, sqrt, tan, PI;

/// The Wah: a model of a Boss AW-3 Dynamic Wah in its Up, Down and Sharp modes, fitted to
/// captures of the real pedal (2026-10-31; the study is captures/boss/aw-3/README.md, Up's fit
/// tools/capture/analyze_aw3.py; Aw3Wah.h).
///
/// Detector (shared by the modes): the input, high-passed twice (one pole each, so the treble
/// moves the filter more than the bass), is measured as RMS over 1 ms, limited, and followed
/// twice — a fast stage, then Decay's. The level opens a control u that sets the filter's
/// frequency:
///
///     Up, Sharp  f = min(top, floor + (offset + Sens · envelope)^power)   Manual sets the rest
///                (the offset), the level pulls it up to a common 2.25 kHz top
///     Down       f = floor′ + max(0, offset − Sens · envelope)^power      Manual parks it high
///                (840 Hz–4 kHz), the level pulls it down to a common ~400 Hz floor
///
/// Up and Down share one frequency-indexed resonator (low·LP + gain·k·BP + high·HP, its Q
/// falling from 14 at 194 Hz to 2.6 at 4 kHz, +14 dB at the peak). Sharp's filter is its own:
/// two equal resonances (Q 5.4) with a cubic numerator — taller (+17 dB), steeper above the peak
/// than below, and the same shape at every frequency. That structure is a fit of the measured
/// response (1.1 dB rms), not the pedal's identified circuit or code. The output clips at a
/// fixed asymmetric ceiling (+4.3/+3.9 dB over the guitar's peak). Not modelled: the pedal's
/// 0.56 ms latency, its ~21 kHz wall, an input-side limit above the guitar's peak.
///
/// The pedal is mono: a stereo input runs it per channel, and the Stereo switch does nothing.
struct WahParameters
{
    bool enabled = false;
    WahMode mode = WahMode.up;
    float sensitivityPercent = cast(float) ranges.wahSensitivity.initial; // Sens
    float manualPercent = cast(float) ranges.wahPosition.initial; // where the filter rests
    float decayPercent = cast(float) wahDecay.initial;
    float mixPercent = cast(float) ranges.wahMix.initial; // below 100 blends the dry signal in
}

/// The AW-3 modes NAM-X models. The values are the presets' (dynamicWah/type, append only; 0 was
/// NAM-X's own envelope wah, removed 2026-11-03, and loads as Up).
enum WahMode : ubyte
{
    up = 1,
    down = 2,
    sharp = 3,
}

// Decay's travel and default (the C++ registry's dynamicWah/aw3Decay, 50 % = 12:00); it belongs
// in constants.d beside wahPosition. Sens, Manual and Decay all run 0–100 % = 7:00–5:00.
private enum wahDecay = ranges.ParameterRange(0.0, 100.0, 50.0);

private enum float pi = PI; // the designs run in float, as the C++'s

/// A hard-played guitar's peak, as for the other pedal models: an assumption — the pedal sat
/// before the amp. The fits' level unit (1.0 = the guitar's peak) maps here.
private enum float referenceDbfs = -6.0f;

/// The model's shared quantities (the study's grey-box model; Down's floor from its own
/// staircases). Fields of an immutable rather than enums: DMD folds a constant float expression
/// (1 / power here) from its literals' decimal values, not their float roundings, which moved
/// it an ulp from the C++'s.
private struct Fit
{
    float[2] detectorHighPassHz; // the detector's treble weighting, one pole each
    float attackSeconds; // both followers'
    float fastReleaseSeconds; // the first follower's release
    float levelLimit; // the weighted 1 ms RMS's ceiling, before Sens (−35 dB re the peak)
    float floorHz; // Up and Sharp: f = min(top, floor + u^power)
    float power;
    float topHz;
    float downFloorHz; // Down: f = floor′ + max(0, u)^power
    float ceilingPositive; // the output's clip, re the guitar's peak (+4.3 / +3.9 dB)
    float ceilingNegative;
}

private static immutable Fit fit = {
    detectorHighPassHz: [1168.34f, 9046.79f],
    attackSeconds: 0.0028159f,
    fastReleaseSeconds: 0.0166994f,
    levelLimit: 0.0178814f,
    floorHz: 191.338f,
    power: 3.222556f,
    topHz: 2249.33f,
    downFloorHz: 393.0f,
    ceilingPositive: 1.64f,
    ceilingNegative: 1.57f,
};

/// Sharp's filter: H(s) = (α + β·s + γ·s²)(1 + δ·s) / (s² + s/Q + 1)², s normalized to the
/// control frequency — the cubic 0.27356 + 0.17002 s + 0.01724 s² + 0.14706 s³ fitted jointly
/// to the three parked sweeps (1.1 dB rms), factored for two cascaded state-variable filters.
/// Its right-half-plane zero pair gives the measured extra ~270° of phase.
private struct SharpFit
{
    float q;
    float alpha;
    float beta;
    float gamma;
    float delta;
}

private static immutable SharpFit sharpFit = {
    q: 5.355f, alpha: 0.27356f, beta: -0.117085f, gamma: 0.140122f, delta: 1.049513f
};

/// One point of the resonator's calibration: low·LP + gain·k·BP + high·HP, k = 1/Q, at a pole
/// frequency.
private struct ResonatorPoint
{
    float hz;
    float q;
    float gain; // the band-pass's
    float lowFeed; // the low-pass's weight
    float highFeed; // the high-pass's
}

/// The resonator by its pole frequency (Up's noise and sweep fits; the last two points and
/// 840 Hz are Down's parked sweeps, its top two gains set by rendering to its measured
/// +14.4/+14.6 dB peaks), interpolated linearly in Hz, as fitted.
private static immutable ResonatorPoint[10] resonatorPoints = [
    ResonatorPoint(194, 14.38f, 5.165f, 0.03f, 0.0444f),
    ResonatorPoint(229, 13.11f, 5.18f, 0.035f, 0.0499f),
    ResonatorPoint(524, 7.49f, 5.21f, 0.069f, 0.103f),
    ResonatorPoint(631, 6.48f, 5.13f, 0.08f, 0.126f),
    ResonatorPoint(840, 5.27f, 5.01f, 0.11f, 0.19f),
    ResonatorPoint(1180, 3.6f, 5.05f, 0.14f, 0.27f),
    ResonatorPoint(1370, 3.2f, 5.05f, 0.16f, 0.33f),
    ResonatorPoint(2222, 2.9f, 5.08f, 0.18f, 0.47f),
    ResonatorPoint(2534, 2.76f, 5.1f, 0.153f, 0.526f),
    ResonatorPoint(4013, 2.62f, 5.15f, 0.153f, 0.725f),
];

private enum hourPoints = 11; // a knob read at every hour from 7:00 to 5:00

/// Sens at every hour → the envelope's gain into the control (constrained monotonic; the weakly
/// excited positions are interpolation anchors, not pot calibrations).
private static immutable float[hourPoints] sensGains = [
    0.0f, 35.218f, 196.629f, 197.480f, 201.347f, 541.335f, 651.964f, 1110.229f, 2039.480f,
    3138.365f, 3810.880f,
];

/// Manual at every hour → Up's (and Sharp's) rest: the pole frequency, in Hz.
private static immutable float[hourPoints] upManualHz = [
    193.74f, 195.24f, 209.40f, 217.98f, 228.92f, 228.91f, 233.21f, 253.60f, 295.46f, 387.83f,
    523.62f,
];

/// Down: Manual at 7:00, 12:00 and 5:00 → its rest (its parked sweeps), interpolated in log
/// frequency.
private static immutable float[3] downManualHz = [840.0f, 2534.0f, 4013.0f];

/// Decay at 7:00, 9:00, 12:00, 3:00 and 5:00 (`clockPositions`) → the second follower's release,
/// in seconds.
private static immutable float[5] decayReleaseSeconds = [
    0.26437f, 0.28912f, 0.29577f, 0.70780f, 1.35567f
];

/// The value at `fraction` of the rotation (0 = 7:00, 1 = 5:00) on a table read every hour,
/// linear in between.
private float hourly(ref const float[hourPoints] values, float fraction) @safe pure nothrow @nogc {
    const x = clamp(fraction, 0.0f, 1.0f) * (hourPoints - 1);
    const i = min(cast(int) x, hourPoints - 2);
    return values[i] + (x - i) * (values[i + 1] - values[i]);
}

private float lerp(float from, float to, float t) @safe pure nothrow @nogc {
    return from + t * (to - from);
}

/// pow on float arguments, as the C++'s powf takes them. Inlined under DMD -O, Phobos' pow (which
/// computes in real) takes the arguments' expressions at extended precision instead, a different
/// result for most inputs; kept out of line, it gets them rounded to float.
pragma(inline, false)
private float powf(float base, float exponent) @safe pure nothrow @nogc {
    return pow(base, exponent);
}

/// The resonator's calibration at `hz`: linear between the points, held past the ends.
private ResonatorPoint resonatorAt(float hz) @safe pure nothrow @nogc {
    if (hz <= resonatorPoints[0].hz) {
        return resonatorPoints[0];
    }
    foreach (i; 1 .. resonatorPoints.length) {
        const below = resonatorPoints[i - 1];
        const above = resonatorPoints[i];
        if (hz <= above.hz) {
            const t = (hz - below.hz) / (above.hz - below.hz);
            return ResonatorPoint(hz, lerp(below.q, above.q, t), lerp(below.gain, above.gain, t),
                                  lerp(below.lowFeed, above.lowFeed, t),
                                  lerp(below.highFeed, above.highFeed, t));
        }
    }
    return resonatorPoints[$ - 1];
}

/// What one block needs from the knobs.
private struct Settings
{
    WahMode mode = WahMode.up;
    float manualOffset = 0; // the control at rest
    float sensGain = 0; // the envelope's gain into the control
    float attackStep = 0; // the followers' steps per 1 ms tick
    float fastReleaseStep = 0;
    float decayStep = 0;

    this(WahMode wahMode, float manualFraction, float sensFraction, float decayFraction)
        @safe pure nothrow @nogc {
        mode = wahMode;
        const manual = clamp(manualFraction, 0.0f, 1.0f);
        final switch (mode) {
            case WahMode.down: {
                const half = manual < 0.5f ? 0 : 1;
                const t = manual < 0.5f ? 2.0f * manual : 2.0f * manual - 1.0f;
                const restHz =
                    downManualHz[half] * powf(downManualHz[half + 1] / downManualHz[half], t);
                manualOffset = powf(restHz - fit.downFloorHz, 1.0f / fit.power);
                break;
            }
            case WahMode.up:
            case WahMode.sharp:
                manualOffset =
                    powf(max(hourly(upManualHz, manual) - fit.floorHz, 0.0f), 1.0f / fit.power);
                break;
        }
        sensGain = hourly(sensGains, sensFraction);
        attackStep = 1.0f - exp(-0.001f / fit.attackSeconds);
        fastReleaseStep = 1.0f - exp(-0.001f / fit.fastReleaseSeconds);
        const decaySeconds =
            knobMap(clockPositions, decayReleaseSeconds, clamp(decayFraction, 0.0f, 1.0f));
        decayStep = 1.0f - exp(-0.001f / decaySeconds);
    }

    /// The filter's frequency at an envelope.
    float frequency(float envelope) const @safe pure nothrow @nogc {
        final switch (mode) {
            case WahMode.down:
                return fit.downFloorHz +
                       powf(max(0.0f, manualOffset - sensGain * envelope), fit.power);
            case WahMode.up:
            case WahMode.sharp:
                return min(fit.topHz,
                           fit.floorHz + powf(manualOffset + sensGain * envelope, fit.power));
        }
    }
}

/// The swept filter's coefficients, or their per-sample steps toward the next tick's.
private struct Coefficients
{
    float g = 0; // tan(π·f/fs), the integrators' gain
    float k = 0; // 1/Q, the damping
    float band = 0; // the outputs' weights (Up and Down; Sharp's are its own)
    float low = 0;
    float high = 0;

    void opOpAssign(string op : "+")(const Coefficients steps) @safe pure nothrow @nogc {
        static foreach (i; 0 .. Coefficients.tupleof.length) {
            this.tupleof[i] += steps.tupleof[i];
        }
    }

    /// The per-sample steps from `from` to `to` in `samples` samples.
    static Coefficients ramp(const Coefficients from, const Coefficients to, int samples)
        @safe pure nothrow @nogc {
        const perSample = 1.0f / samples;
        Coefficients steps;
        static foreach (i; 0 .. Coefficients.tupleof.length) {
            steps.tupleof[i] = (to.tupleof[i] - from.tupleof[i]) * perSample;
        }
        return steps;
    }
}

/// A trapezoidal state-variable filter: band = s/D, low = 1/D, D = s² + k·s + 1, s normalized
/// to the control frequency.
private struct StateVariable
{
    float s1 = 0;
    float s2 = 0;

    static struct Outputs
    {
        float band;
        float low;
    }

    Outputs process(float x, float g, float k) @safe pure nothrow @nogc {
        const band = (s1 + g * (x - s2)) / (1.0f + g * (g + k));
        const low = s2 + g * band;
        s1 = 2.0f * band - s1;
        s2 = 2.0f * low - s2;
        return Outputs(band, low);
    }
}

/// The level detector: the input high-passed twice, its RMS over a tick, limited, then followed
/// twice.
private struct Detector
{
    float[2] highPassStates = 0; // the one-poles' integrators (TPT)
    float sumOfSquares = 0;
    int count = 0; // samples into the tick
    float fast = 0; // the first follower …
    float envelope = 0; // … and Decay's

    /// Takes one sample; true when it ended a tick (the envelope moved).
    bool take(float x, ref const float[2] weighting, int samplesPerTick,
        ref const Settings settings) @safe pure nothrow @nogc {
        float h = x;
        foreach (j, ref state; highPassStates) {
            const v = (h - state) * weighting[j];
            const lowPass = v + state;
            state = lowPass + v;
            h -= lowPass;
        }
        sumOfSquares += h * h;
        if (++count < samplesPerTick) {
            return false;
        }
        const level = min(sqrt(sumOfSquares / samplesPerTick), fit.levelLimit);
        sumOfSquares = 0;
        count = 0;
        fast += (level - fast) * (level > fast ? settings.attackStep : settings.fastReleaseStep);
        envelope +=
            (fast - envelope) * (fast > envelope ? settings.attackStep : settings.decayStep);
        return true;
    }
}

/// One channel's state. The control moves every 1 ms tick (as fitted); the filter's
/// coefficients ramp linearly to each new value over the next tick.
private struct Channel
{
    Detector detector;
    Coefficients coefficients;
    Coefficients steps;
    StateVariable[2] stages; // Up and Down run the first; Sharp cascades both
    bool primed = false; // the coefficients have been set once

    /// One sample through the swept filter, then a step of the ramp.
    float filter(float x, WahMode mode) @safe pure nothrow @nogc {
        const wet = mode == WahMode.sharp ? sharpen(x) : resonate(x);
        coefficients += steps;
        return wet;
    }

    /// Up and Down: low·LP + gain·k·BP + high·HP.
    private float resonate(float x) @safe pure nothrow @nogc {
        const y = stages[0].process(x, coefficients.g, coefficients.k);
        const highPass = x - coefficients.k * y.band - y.low;
        return coefficients.low * y.low + coefficients.band * y.band +
               coefficients.high * highPass;
    }

    /// Sharp: the numerator's quadratic on the first resonance's outputs, through the second
    /// resonance, then its linear factor.
    private float sharpen(float x) @safe pure nothrow @nogc {
        const first = stages[0].process(x, coefficients.g, coefficients.k);
        const highPass = x - coefficients.k * first.band - first.low;
        const shaped = sharpFit.alpha * first.low + sharpFit.beta * first.band +
                       sharpFit.gamma * highPass;
        const second = stages[1].process(shaped, coefficients.g, coefficients.k);
        return second.low + sharpFit.delta * second.band;
    }
}

struct Wah
{
    private float sampleRate = 0;
    private int samplesPerTick = 0; // the control's 1 ms tick
    private float[2] weighting = 0; // the detector's one-pole gains
    private float reference = 0; // the guitar's peak, the fits' 1.0
    private float inverseReference = 0;
    private WahMode mode = WahMode.up; // the mode the channels' state belongs to
    // [0] the left (or mono) channel, [1] the right.
    private Channel[2] channels;
    private RightChannel right;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        samplesPerTick = max(1, cast(int) lround(rate / 1000.0));
        foreach (i, hz; fit.detectorHighPassHz) {
            const g = tan(pi * hz / sampleRate);
            weighting[i] = g / (1.0f + g);
        }
        reference = dbToGain(referenceDbfs);
        inverseReference = 1.0f / reference;
        reset();
    }

    void reset() @safe nothrow @nogc {
        channels[] = Channel.init;
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing, in WahParameters parameters)
        @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0)
    in (parameters.mode >= WahMode.min && parameters.mode <= WahMode.max)
    in (isFinite(parameters.sensitivityPercent) && isFinite(parameters.manualPercent) &&
        isFinite(parameters.decayPercent) && isFinite(parameters.mixPercent)) {
        if (!parameters.enabled) {
            return;
        }
        // The mono pedal: a mono input stays mono, the Stereo switch on or off.
        const stereo = routing == Routing.stereo;
        if (right.needsSync(stereo ? Routing.stereo : Routing.mono)) {
            channels[1] = channels[0];
        }
        if (parameters.mode != mode) {
            // A new mode starts from rest.
            mode = parameters.mode;
            channels[] = Channel.init;
        }
        const settings = Settings(mode, parameters.manualPercent / 100.0f,
                                  parameters.sensitivityPercent / 100.0f,
                                  parameters.decayPercent / 100.0f);
        const mix = clamp(parameters.mixPercent, 0.0f, 100.0f) / 100.0f;
        render(left, settings, mix, channels[0]);
        if (stereo) {
            render(rightBuffer, settings, mix, channels[1]);
        } else {
            rightBuffer[] = left[];
        }
    }

    /// The pedal on one channel's samples.
    private void render(float[] buffer, ref const Settings settings, float mix, ref Channel channel)
        @safe nothrow @nogc {
        if (!channel.primed) {
            channel.coefficients = design(settings, settings.frequency(channel.detector.envelope));
            channel.primed = true;
        }
        foreach (ref sample; buffer) {
            const dry = sample;
            const x = dry * inverseReference;
            if (channel.detector.take(x, weighting, samplesPerTick, settings)) {
                const target = design(settings, settings.frequency(channel.detector.envelope));
                channel.steps = Coefficients.ramp(channel.coefficients, target, samplesPerTick);
            }
            const wet = channel.filter(x, settings.mode);
            const clipped = clamp(wet, -fit.ceilingNegative, fit.ceilingPositive) * reference;
            sample = mix * clipped + (1.0f - mix) * dry;
        }
    }

    /// The filter's coefficients at `hz` (held below 0.45 × the rate).
    private Coefficients design(ref const Settings settings, float hz) const
        @safe pure nothrow @nogc {
        const limitedHz = min(hz, 0.45f * sampleRate);
        Coefficients coefficients;
        coefficients.g = tan(pi * limitedHz / sampleRate);
        final switch (settings.mode) {
            case WahMode.sharp:
                coefficients.k = 1.0f / sharpFit.q;
                break;
            case WahMode.up:
            case WahMode.down: {
                const point = resonatorAt(limitedHz);
                coefficients.k = 1.0f / point.q;
                coefficients.band = point.gain * coefficients.k;
                coefficients.low = point.lowFeed;
                coefficients.high = point.highFeed;
                break;
            }
        }
        return coefficients;
    }
}

@safe unittest {
    // Disabled leaves the buffers alone; blocks split anywhere render as one; the Stereo switch
    // changes nothing.
    WahParameters parameters = {
        enabled: false, mode: WahMode.sharp, sensitivityPercent: 80, manualPercent: 30,
        decayPercent: 20, mixPercent: 70
    };
    Wah whole, split, expanded;
    whole.prepare(48_000);
    split.prepare(48_000);
    expanded.prepare(48_000);
    float[480] a = void;
    foreach (i, ref x; a) {
        x = (i % 97) / 64.0f - 0.75f;
    }
    float[480] b = a;
    float[480] e = a;
    float[480] ar = 0;
    float[480] br = 0;
    float[480] er = 0;
    whole.process(a[], ar[], Routing.stereo, parameters);
    assert(a == b && ar == br);

    parameters.enabled = true;
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 173], br[0 .. 173], Routing.mono, parameters);
    split.process(b[173 .. $], br[173 .. $], Routing.mono, parameters);
    expanded.process(e[], er[], Routing.expand, parameters);
    assert(a == b && ar == br && a == ar && e == a && er == a);
}

@safe unittest {
    // Mix 0 is the dry signal, untouched.
    const WahParameters parameters = {enabled: true, mode: WahMode.down, mixPercent: 0};
    Wah wah;
    wah.prepare(96_000);
    float[300] left = void;
    float[300] right = void;
    foreach (i; 0 .. left.length) {
        left[i] = (i % 97) / 64.0f - 0.75f;
        right[i] = (i % 53) / 32.0f - 0.8f;
    }
    const float[300] dryLeft = left;
    const float[300] dryRight = right;
    wah.process(left[], right[], Routing.stereo, parameters);
    assert(left == dryLeft && right == dryRight);
}
