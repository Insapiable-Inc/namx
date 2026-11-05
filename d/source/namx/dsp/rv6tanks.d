module namx.dsp.rv6tanks;

import namx.dsp.core : DelayLine;
import namx.dsp.math : floatPi, cos, exp, pow, sin, tan;
import std.algorithm : map, max, min;
import std.array : array;
import std.math : lround, sqrt, isFinite;

// The Boss RV-6 model's tanks (Rv6Reverb.h; the study is captures/boss/rv-6/README.md): the
// feedback delay network of its Room, Hall, Plate, Modulate and Shimmer modes, and Spring's
// dispersive loops. Each takes the pedal's mono input and gives its outputs A and B, one sample
// at a time; prepare() allocates, the rest doesn't. The shapes they are built from, and the
// fits, are in rv6voicings.d.

/// The wet at the pedal's outputs A and B.
struct Wet
{
    float a = 0;
    float b = 0;
}

/// π in float: the angles are computed in float, as in the C++.

/// A delay in samples, truncated as the C++'s static_cast<size_t>(float): through a signed
/// conversion, which DMD makes from the float (SSE). It converts a float expression to an
/// unsigned integer on the x87, before the expression is rounded to float: 20 ms at 44.1 kHz
/// came out 881 samples where the C++ has 882.
private size_t truncated(float samples) @safe pure nothrow @nogc
in (samples >= 0) {
    return cast(size_t) cast(long) samples;
}

/// Lattice all-pass: w = x + g·d, y = d − g·w, d being w `length` samples back
/// (ReverbAlgorithms.h). The tanks' input diffusers.
struct AllPass
{
    private DelayLine line;
    private size_t length = 1;

    void prepare(size_t delaySamples) @safe nothrow {
        length = max(size_t(1), delaySamples);
        line = DelayLine(new float[length + 1]);
    }

    void reset() @safe nothrow @nogc {
        line.clear();
    }

    float process(float x, float g) @safe nothrow @nogc {
        const d = line.at(length - 1);
        const w = x + g * d;
        line.push(w);
        return d - g * w;
    }
}

// --- The feedback delay network (Room, Hall, Plate, Modulate, Shimmer) ---

/// The feedback delay network's lines.
enum lineCount = 16;

/// A discrete first echo: from the input straight to the outputs.
struct FirstEcho
{
    float ms = 0;
    float gainA = 0;
    float gainB = 0;
}

/// A feedback delay network's design: its lines, how the input reaches them, and their loss
/// (the RT60 at 1 kHz is set apart, by Time). The modes' shapes are in rv6voicings.d.
struct TankShape
{
    float[lineCount] lineMs = 0;
    const(float)[] diffuserMs; // the input's all-passes, in order
    float diffusion = 0; // their coefficient
    float preDelayMs = 0; // the input's way into the lines
    const(FirstEcho)[] firstEchoes;
    float bDelayMs = 0; // output B later than A
    float lowHz = 250; // below it the RT60 is lowRatio × the 1 kHz one
    float lowRatio = 1;
    float highHz = 3000; // above it, highRatio ×
    float highRatio = 1;
    float midHz = 250; // a band whose RT60 is midRatio × the 1 kHz one (1: none)
    float midQ = 1;
    float midRatio = 1;
    float modulationHz = 0; // the lines' modulation (0: a static tank)
    float modulationMs = 0; // its peak, per line
    float modulationSpread = 0; // > 0: each line its own rate, modulationHz × (1 ± spread / 2)
}

/// The input's sign per line: 6 of 16 of it reaches each output on the first pass (2 of 8), so
/// the tail starts at once (a Hadamard row would cancel there and build slowly).
private static immutable float[lineCount] inputSigns = [
    1, 1, -1, -1, -1, -1, 1, -1, 1, 1, -1, -1, 1, -1, 1, -1,
];
private enum float inputGain = 0.5f;

/// 1/√lineCount: the Hadamard matrix's scale, which makes it unitary, and the outputs'.
private enum float unitary = 0.25f;

/// A feedback delay network: 16 lines fed back through a Hadamard matrix, each with a loss per
/// pass for the RT60 — its gain at 1 kHz, shelves below lowHz and above highHz, and maybe a band
/// of its own. The input reaches the lines through a pre-delay and a chain of all-passes, with
/// a sign per line; output A sums the lines with alternating signs, B with signs alternating in
/// pairs, and B can come later. Modulate and Shimmer move the lines' lengths with an LFO.
struct Tank
{
    private TankShape shape;
    private float sampleRate = 48_000;
    private DelayLine[lineCount] lines;
    private float[lineCount] lengthSamples = 0; // each line's delay
    private float[lineCount] passGain = 0; // each line's loss per pass at 1 kHz
    private float[lineCount] gain = 0; // the same × the recirculation
    private LineLoss[lineCount] losses;
    private bool midBand; // midRatio ≠ 1: the lines' own band
    private AllPass[] diffusers;
    private DelayLine input; // the pre-delay and the first echoes read it
    private size_t preDelay;
    private size_t[] echoDelays;
    private DelayLine delayedB;
    private size_t bDelay;
    private Modulation modulation;
    private float recirculation = 1;

    void prepare(double rate, TankShape newShape) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        shape = newShape;
        midBand = shape.midRatio != 1.0f;
        const ms = sampleRate / 1000.0f;
        modulation.depth = shape.modulationMs * ms;
        foreach (i, ref line; lines) {
            lengthSamples[i] = max(2.0f, shape.lineMs[i] * ms);
            line = DelayLine(new float[truncated(lengthSamples[i] + modulation.depth) + 4]);
            modulation.offset[i] = 2 * floatPi * i / lineCount;
        }
        modulation.step = 2 * floatPi * shape.modulationHz / sampleRate;
        modulation.spread = shape.modulationSpread > 0;
        foreach (i, ref lineStep; modulation.lineStep) {
            const spreadAt = cast(float) i / (lineCount - 1) - 0.5f;
            lineStep = modulation.step * (1.0f + shape.modulationSpread * spreadAt);
        }
        diffusers = new AllPass[shape.diffuserMs.length];
        foreach (i, ref diffuser; diffusers) {
            diffuser.prepare(truncated(max(1.0f, shape.diffuserMs[i] * ms)));
        }
        float longestMs = max(1.0f, shape.preDelayMs);
        foreach (echo; shape.firstEchoes) {
            longestMs = max(longestMs, echo.ms);
        }
        input = DelayLine(new float[truncated(longestMs * ms) + 2]);
        preDelay = truncated(shape.preDelayMs * ms);
        echoDelays = shape.firstEchoes.map!(echo => truncated(echo.ms * ms)).array;
        bDelay = truncated(shape.bDelayMs * ms);
        delayedB = DelayLine(new float[bDelay + 2]);
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (i, ref line; lines) {
            line.clear();
            losses[i].clear();
        }
        foreach (ref diffuser; diffusers) {
            diffuser.reset();
        }
        input.clear();
        delayedB.clear();
        modulation.reset();
    }

    /// The loss per line for an RT60 of `rt60` seconds at 1 kHz, with the shape's ratios below
    /// lowHz, above highHz and (midRatio ≠ 1) around midHz.
    void setRt60(float rt60) @safe nothrow @nogc
    in (rt60 > 0) {
        const lowK = tan(floatPi * shape.lowHz / sampleRate);
        const highK = tan(floatPi * shape.highHz / sampleRate);
        const midW = 2 * floatPi * shape.midHz / sampleRate;
        foreach (i, ref loss; losses) {
            const seconds = lengthSamples[i] / sampleRate;
            passGain[i] = pow(10.0f, -3.0f * seconds / rt60);
            const lowGain = pow(10.0f, -3.0f * seconds / (rt60 * shape.lowRatio));
            const highGain = pow(10.0f, -3.0f * seconds / (rt60 * shape.highRatio));
            loss.low.designLow(lowGain / passGain[i], lowK);
            loss.high.designHigh(highGain / passGain[i], highK);
            if (midBand) {
                // The extra loss there per pass, in dB (60 dB per RT60 of delay).
                const extraDb = -60.0f * seconds * (1.0f / (rt60 * shape.midRatio) - 1.0f / rt60);
                loss.mid.design(extraDb, midW, shape.midQ);
            }
            gain[i] = passGain[i] * recirculation;
        }
    }

    /// The share of each pass that recirculates as it is (1: all of it): Shimmer sends the rest
    /// up an octave, so it leaves the tank's own loop.
    void setRecirculation(float share) @safe nothrow @nogc {
        recirculation = share;
        foreach (i, ref lineGain; gain) {
            lineGain = passGain[i] * recirculation;
        }
    }

    /// One sample: `x` through the pre-delay and the diffusers, `extra` straight into the lines
    /// (Shimmer's octave).
    Wet process(float x, float extra) @safe nothrow @nogc {
        input.push(x);
        float into = input.at(preDelay);
        Wet echoes;
        foreach (i, echo; shape.firstEchoes) {
            const v = input.at(echoDelays[i]);
            echoes.a += echo.gainA * v;
            echoes.b += echo.gainB * v;
        }
        foreach (ref diffuser; diffusers) {
            into = diffuser.process(into, shape.diffusion);
        }
        into += extra;

        modulation.advance();
        float[lineCount] y = void;
        foreach (i, ref line; lines) {
            float v;
            if (modulation.depth > 0) {
                const read = lengthSamples[i] + modulation.depth * modulation.sine(i);
                v = line.interpolate(read - 1.0f);
            } else {
                v = line.at(truncated(lengthSamples[i]) - 1);
            }
            y[i] = losses[i].process(gain[i] * v, midBand);
        }
        float sumA = 0;
        float sumB = 0;
        foreach (i, value; y) {
            sumA += i % 2 == 0 ? value : -value;
            sumB += (i / 2) % 2 == 0 ? value : -value;
        }
        hadamard(y);
        foreach (i, ref line; lines) {
            line.push(y[i] + inputSigns[i] * into * inputGain);
        }
        delayedB.push(unitary * sumB + echoes.b);
        return Wet(unitary * sumA + echoes.a, delayedB.at(bDelay));
    }
}

/// The lines' feedback matrix: the fast Walsh–Hadamard transform, made unitary.
private void hadamard(ref float[lineCount] v) @safe pure nothrow @nogc {
    for (size_t h = 1; h < lineCount; h *= 2) {
        for (size_t i = 0; i < lineCount; i += 2 * h) {
            foreach (j; i .. i + h) {
                const p = v[j];
                const q = v[j + h];
                v[j] = p + q;
                v[j + h] = p - q;
            }
        }
    }
    v[] *= unitary;
}

/// The lines' modulation: one LFO, each line reading it at its own phase, or (a spread) one LFO
/// per line, each at its own rate.
private struct Modulation
{
    float depth = 0; // samples, peak (0: a static tank)
    float step = 0; // the shared LFO's, radians per sample
    float phase = 0;
    bool spread;
    float[lineCount] offset = 0; // each line's phase on the shared LFO, and its own LFO's start
    float[lineCount] lineStep = 0;
    float[lineCount] linePhase = 0;

    void reset() @safe pure nothrow @nogc {
        phase = 0;
        linePhase = offset;
    }

    void advance() @safe pure nothrow @nogc {
        if (depth <= 0) {
            return;
        }
        phase = wrapped(phase + step);
        if (spread) {
            foreach (i, ref p; linePhase) {
                p = wrapped(p + lineStep[i]);
            }
        }
    }

    /// The LFO as line `line` reads it now.
    float sine(size_t line) const @safe pure nothrow @nogc {
        return sin(spread ? linePhase[line] : phase + offset[line]);
    }

    private static float wrapped(float radians) @safe pure nothrow @nogc {
        return radians > 2 * floatPi ? radians - 2 * floatPi : radians;
    }
}

/// One line's loss beyond its gain: the shelves that set the RT60 below lowHz and above highHz,
/// and (a mid band) a band of its own.
private struct LineLoss
{
    Shelf low;
    Shelf high;
    Peak mid;

    float process(float x, bool midBand) @safe pure nothrow @nogc {
        const y = low.process(high.process(x));
        return midBand ? mid.process(y) : y;
    }

    void clear() @safe pure nothrow @nogc {
        low.clear();
        high.clear();
        mid.clear();
    }
}

/// First-order shelf (bilinear): y = b0·x + b1·x₁ − a1·y₁.
private struct Shelf
{
    float b0 = 1;
    float b1 = 0;
    float a1 = 0;
    float x1 = 0;
    float y1 = 0;

    /// Gain `low` at DC, 1 at Nyquist; `k` = tan(π f / fs) at the crossover.
    void designLow(float low, float k) @safe pure nothrow @nogc {
        const norm = 1.0f / (1.0f + k);
        b0 = (1.0f + low * k) * norm;
        b1 = (low * k - 1.0f) * norm;
        a1 = (k - 1.0f) * norm;
    }

    /// Gain 1 at DC, `high` at Nyquist.
    void designHigh(float high, float k) @safe pure nothrow @nogc {
        const norm = 1.0f / (1.0f + k);
        b0 = (high + k) * norm;
        b1 = (k - high) * norm;
        a1 = (k - 1.0f) * norm;
    }

    float process(float x) @safe pure nothrow @nogc {
        const y = b0 * x + b1 * x1 - a1 * y1;
        x1 = x;
        y1 = y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        x1 = 0;
        y1 = 0;
    }
}

/// Second-order peaking filter (the Audio EQ Cookbook's), designed in float, direct form I.
private struct Peak
{
    float b0 = 1;
    float b1 = 0;
    float b2 = 0;
    float a1 = 0;
    float a2 = 0;
    float x1 = 0;
    float x2 = 0;
    float y1 = 0;
    float y2 = 0;

    /// `gainDb` at the centre; `w` = 2π f / fs.
    void design(float gainDb, float w, float q) @safe pure nothrow @nogc {
        const amplitude = pow(10.0f, gainDb / 40.0f);
        const alpha = sin(w) / (2.0f * q);
        const c = cos(w);
        const a0 = 1.0f + alpha / amplitude;
        b0 = (1.0f + alpha * amplitude) / a0;
        b1 = -2.0f * c / a0;
        b2 = (1.0f - alpha * amplitude) / a0;
        a1 = -2.0f * c / a0;
        a2 = (1.0f - alpha / amplitude) / a0;
    }

    float process(float x) @safe pure nothrow @nogc {
        const y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
        x2 = x1;
        x1 = x;
        y2 = y1;
        y1 = y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        x1 = 0;
        x2 = 0;
        y1 = 0;
        y2 = 0;
    }
}

// --- The spring ---

/// One of the spring's loops: its plain delay (the chirps add to it) and its share of each
/// output.
struct SpringLoop
{
    float ms = 0;
    float toA = 0;
    float toB = 0;
}

/// Spring's design (rv6voicings.d).
struct SpringShape
{
    const(SpringLoop)[] loops;
    size_t stages = 24; // stretched all-passes per loop
    float transitionHz = 3430; // where their group delay peaks: fs / (2 K)
    float allpass = 0.6f; // their coefficient: how sharp the peak is
    float lowCutHz = 100; // first-order, in each loop: the band edges' own decay
    float highCutHz = 5000;
    float preDelayMs = 0;
}

/// A dispersive model of a spring tank: loops whose way round runs through a chain of stretched
/// all-passes, (k + z^−K) / (1 + k·z^−K), then a plain delay and a one-pole band, so every echo
/// is a chirp rising to the transition near fs / 2K (the pedal's, near 3.5 kHz).
struct Spring
{
    private struct Loop
    {
        DelayLine line;
        float[] inputs; // each stage's last K inputs, stage after stage
        float[] outputs; // and outputs
        float gain = 0;
        float feedback = 0;
        float highPassInput = 0;
        float highPassOutput = 0;
        float lowPass = 0;
    }

    private SpringShape shape;
    private float sampleRate = 48_000;
    private size_t stretch = 1; // K: each all-pass's delay
    private size_t index; // where this sample is in the K-sample cycle
    private DelayLine preDelayLine;
    private size_t preDelay;
    private Loop[] loops;
    private float highPassPole = 0;
    private float lowPassStep = 1;

    void prepare(double rate, SpringShape newShape) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        shape = newShape;
        const ms = sampleRate / 1000.0f;
        const transitionsPerPeriod = sampleRate / (2.0f * shape.transitionHz);
        stretch = cast(size_t) max(1, lround(transitionsPerPeriod));
        loops = new Loop[shape.loops.length];
        foreach (s, ref loop; loops) {
            loop.line = DelayLine(new float[truncated(shape.loops[s].ms * ms) + 2]);
            loop.inputs = new float[shape.stages * stretch];
            loop.outputs = new float[shape.stages * stretch];
        }
        preDelay = truncated(shape.preDelayMs * ms);
        preDelayLine = DelayLine(new float[preDelay + 2]);
        highPassPole = exp(-2.0f * floatPi * shape.lowCutHz / sampleRate);
        lowPassStep = 1.0f - exp(-2.0f * floatPi * shape.highCutHz / sampleRate);
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref loop; loops) {
            loop.line.clear();
            loop.inputs[] = 0;
            loop.outputs[] = 0;
            loop.feedback = 0;
            loop.highPassInput = 0;
            loop.highPassOutput = 0;
            loop.lowPass = 0;
        }
        preDelayLine.clear();
        index = 0;
    }

    /// Loop gains for an RT60 of `rt60` seconds at 1 kHz: each loop's delay there (its plain
    /// one and its chain's group delay) and its band's loss.
    void setRt60(float rt60) @safe nothrow @nogc
    in (rt60 > 0) {
        const w = 2 * floatPi * 1000.0f / sampleRate;
        const kw = stretch * w;
        const a = shape.allpass;
        const stageDelay = stretch * (1.0f - a * a) / (1.0f + 2.0f * a * cos(kw) + a * a);
        // |H| of the loop's one-pole low-pass and high-pass at 1 kHz.
        const c = cos(w);
        const lowPassPole = 1.0f - lowPassStep;
        const lowPassMagnitude =
            lowPassStep / sqrt(1.0f - 2.0f * lowPassPole * c + lowPassPole * lowPassPole);
        const highPassMagnitude =
            highPassPole * sqrt(2.0f - 2.0f * c) /
            sqrt(1.0f - 2.0f * highPassPole * c + highPassPole * highPassPole);
        foreach (s, ref loop; loops) {
            const seconds = shape.loops[s].ms / 1000.0f + shape.stages * stageDelay / sampleRate;
            loop.gain = min(0.999f, pow(10.0f, -3.0f * seconds / rt60) /
                                    (lowPassMagnitude * highPassMagnitude));
        }
    }

    Wet process(float x) @safe nothrow @nogc {
        preDelayLine.push(x);
        const delayed = preDelayLine.at(preDelay);
        const k = shape.allpass;
        Wet wet;
        foreach (s, ref loop; loops) {
            float v = delayed + loop.feedback;
            // The chirp: each stage's state is K samples back, this sample's slot in its K.
            for (size_t at = index; at < loop.inputs.length; at += stretch) {
                const y = k * v + loop.inputs[at] - k * loop.outputs[at];
                loop.inputs[at] = v;
                loop.outputs[at] = y;
                v = y;
            }
            loop.line.push(v);
            const output = loop.line.oldest();
            // The loop's band: a one-pole high-pass and low-pass.
            const highPassed =
                highPassPole * (loop.highPassOutput + output - loop.highPassInput);
            loop.highPassInput = output;
            loop.highPassOutput = highPassed;
            loop.lowPass += lowPassStep * (highPassed - loop.lowPass);
            loop.feedback = loop.gain * loop.lowPass;
            wet.a += shape.loops[s].toA * output;
            wet.b += shape.loops[s].toB * output;
        }
        index = index + 1 == stretch ? 0 : index + 1;
        return wet;
    }
}

@safe unittest {
    // The Hadamard matrix is unitary: it keeps a vector's energy.
    float[lineCount] v = 0;
    v[3] = 1;
    hadamard(v);
    float energy = 0;
    foreach (x; v) {
        assert(x == 0.25f || x == -0.25f);
        energy += x * x;
    }
    assert(energy == 1);

    // An all-pass at g = 0 is its plain delay.
    AllPass allPass;
    allPass.prepare(3);
    float[6] outputs;
    foreach (i, ref y; outputs) {
        y = allPass.process(i == 0 ? 1 : 0, 0);
    }
    assert(outputs == [0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f]);
}

@safe unittest {
    import std.math : abs;

    // An impulse through a static tank dies away as its RT60 says, at both outputs; a reset
    // tank starts over silent.
    static immutable float[4] diffusers = [1.3f, 2.1f, 3.1f, 4.3f];
    TankShape shape = {diffuserMs: diffusers[], diffusion: 0.6f, preDelayMs: 5, bDelayMs: 3};
    foreach (i, ref ms; shape.lineMs) {
        ms = 10.0f + 2 * i;
    }
    Tank tank;
    tank.prepare(48_000, shape);
    tank.setRt60(0.5f);
    float early = 0;
    float late = 0;
    foreach (n; 0 .. 48_000) {
        const wet = tank.process(n == 0 ? 1 : 0, 0);
        const energy = wet.a * wet.a + wet.b * wet.b;
        if (n < 12_000) {
            early += energy;
        } else if (n >= 36_000) {
            late += energy;
        }
    }
    assert(early > 0 && late < 1e-6f * early); // 0.5 s later: −60 dB, the energy 10⁻⁶ of it
    tank.reset();
    const silent = tank.process(0, 0);
    assert(silent.a == 0 && silent.b == 0);
}

@safe unittest {
    // The spring answers late (its pre-delay and loops), then rings; its gains stay under one.
    static immutable SpringLoop[2] loops = [SpringLoop(20, 1, 0.5f), SpringLoop(31, 0.5f, 1)];
    SpringShape shape = {loops: loops[], preDelayMs: 10, lowCutHz: 140, highCutHz: 6500};
    Spring spring;
    spring.prepare(48_000, shape);
    spring.setRt60(100); // the cap holds
    foreach (ref loop; spring.loops) {
        assert(loop.gain <= 0.999f);
    }
    spring.setRt60(1);
    float before = 0;
    float after = 0;
    foreach (n; 0 .. 9600) {
        const wet = spring.process(n == 0 ? 1 : 0);
        if (n < 480) {
            before += wet.a * wet.a + wet.b * wet.b;
        } else {
            after += wet.a * wet.a + wet.b * wet.b;
        }
    }
    assert(before == 0 && after > 0);
}
