module namx.dsp.transpose;

import namx.dsp.effect : Channels, Id, Knob, StereoOutput;
import namx.dsp.math : pi, atan2, cos, exp, log10, pow, sin;
import std.algorithm : clamp, max, min;
import std.complex : Complex, abs, arg, complex, conj;
import std.math : abs, isFinite, sqrt;

/// The ERB-rate scale and the bands' widths, from the gammatone auditory-filter model (Glasberg
/// & Moore): ERB-rate(f) = 21.4 · log10(1 + 0.00437 f), ERB(f) = 24.7 + f / 9.265 Hz.
private enum erbScale = 21.4;
private enum erbFrequencyScale = 0.00437;
private enum erbWidthOffsetHz = 24.7;
private enum erbWidthDivisor = 9.265;

/// The bank: two bands per ERB from 40 Hz to 20 kHz (0.45 × the rate at most), each 0.7 of a
/// gammatone's bandwidth (1.019 ERB) wide.
private enum bandsPerErb = 2.0;
private enum bandwidthScale = 0.7;
private enum gammatoneBandwidthCorrection = 1.019;
private enum lowestBandHz = 40.0;
private enum highestBandHz = 20000.0;

/// Hohmann's alignment: each band is delayed so its impulse response peaks this late (the
/// bass bands, which peak later still, aren't), and the bands sum in phase.
private enum alignmentDelaySeconds = 0.004;

/// How much of each band's impulse response is rendered to find its peak.
private enum designImpulseSeconds = 0.15;

/// The band whose peak is the reported latency: the guitar's low E, the slowest that matters.
private enum latencyReferenceHz = 82.41;

/// Passes that even out the bands' summed response at their centres.
private enum equalizationPasses = 20;

/// The partials are tracked again every this many samples.
private enum controlIntervalSamples = 16;

/// A band's rotation pulls toward its partial's over about this long.
private enum phasePullMs = 5.0f;

/// Neighbouring bands within this fraction of a frequency hold the same partial.
private enum partialFrequencyTolerance = 0.02f;

/// A rotation phasor shorter than this has lost its direction: it takes its partial's.
private enum minimumPhasorMagnitude = 1e-6f;

private alias ComplexSample = Complex!double;

private ComplexSample polar(double magnitude, double phase) @safe pure nothrow @nogc {
    return complex(magnitude * cos(phase), magnitude * sin(phase));
}

/// A polyphonic pitch shifter on a filter bank (FilterBankShifter.h): complex fourth-order
/// gammatone bands, each band's output rotated at (ratio − 1) × the frequency of the partial it
/// holds, delayed so the bands' impulse responses peak together (Hohmann) and summed with
/// equalized weights. About 20 ms of latency at the low E, 4 ms higher up. `prepare` allocates
/// and designs; nothing else allocates.
struct FilterBankShifter
{
    @disable this(this);

    private struct BandState
    {
        float poleReal = 0;
        float poleImaginary = 0;
        float gain = 0;
        float[4] realState = 0;
        float[4] imaginary = 0;
        float correlationReal = 0; // the output against itself one sample back: its frequency
        float correlationImaginary = 0;
        float energy = 0;
        float rotationReal = 1; // the shift's phasor, advanced by `step` every sample
        float rotationImaginary = 0;
        float stepReal = 1;
        float stepImaginary = 0;
    }

    private BandState[] bank;
    private float[] center; // each band's centre, in radians per sample
    private float[] energy; // smoothed per control interval
    private float[] omega; // each band's measured frequency, in radians per sample
    private float[] weightReal; // the resynthesis weights, faded out toward Nyquist
    private float[] weightImaginary;
    private float[] pendingReal; // the next rotations, while they're worked out
    private float[] pendingImaginary;
    private float[] delayReal; // the bands' outputs, `lineLength` frames of `bank.length`
    private float[] delayImaginary;
    private ComplexSample[] weights;
    private size_t[] owner; // the band holding each band's partial
    private size_t[] delay; // each band's alignment delay, in samples
    private size_t lineLength = 1;
    private size_t position = 0;
    private size_t bassLatency = 0;
    private int counter = 0;
    private double rate = 48000;
    private float ratio = 1;

    private static double erb(double hz) @safe pure nothrow @nogc {
        return erbScale * log10(1 + erbFrequencyScale * hz);
    }

    private static double hz(double e) @safe pure nothrow @nogc {
        return (pow(10.0, e / erbScale) - 1) / erbFrequencyScale;
    }

    double latencySamples() const @safe nothrow @nogc {
        return cast(double) bassLatency;
    }

    /// Designs the bank for `sampleRate` (allocates) and resets.
    void prepare(double sampleRate) @safe nothrow
    in (isFinite(sampleRate) && sampleRate > 0) {
        rate = sampleRate;
        const lo = erb(lowestBandHz);
        const hi = erb(min(highestBandHz, 0.45 * rate));
        const count = cast(size_t)((hi - lo) * bandsPerErb) + 1;
        bank = new BandState[count];
        center = new float[count];
        energy = new float[count];
        omega = new float[count];
        weightReal = new float[count];
        weightImaginary = new float[count];
        pendingReal = new float[count];
        pendingImaginary = new float[count];
        weights = new ComplexSample[count];
        owner = new size_t[count];
        delay = new size_t[count];
        auto poles = new ComplexSample[count];
        auto phases = new ComplexSample[count];
        auto gains = new double[count];
        const target = cast(size_t)(alignmentDelaySeconds * rate);
        const irLength = cast(size_t)(designImpulseSeconds * rate);
        size_t longest = 0;
        double bassHz = 0;
        foreach (k; 0 .. count) {
            const frequency = hz(lo + cast(double) k / bandsPerErb);
            const bandwidth = bandwidthScale * gammatoneBandwidthCorrection *
                              (erbWidthOffsetHz + frequency / erbWidthDivisor);
            const lambda = exp(-2 * pi * bandwidth / rate);
            const w = 2 * pi * frequency / rate;
            center[k] = cast(float) w;
            const a = polar(lambda, w);
            const g = 2 * pow(1 - lambda, 4);
            bank[k].poleReal = cast(float) a.re;
            bank[k].poleImaginary = cast(float) a.im;
            bank[k].gain = cast(float) g;
            poles[k] = a;
            gains[k] = g;
            // Assigned, not initialized: DMD 2.113's inliner skips a Complex array's initializer
            // (the array keeps the last pass's values; see PORTING.txt).
            ComplexSample[4] state;
            state[] = ComplexSample(0, 0);
            double peak = -1;
            size_t peakAt = 0;
            ComplexSample atPeak = ComplexSample(1, 0);
            foreach (n; 0 .. irLength) {
                state[0] = a * state[0] + (n == 0 ? g : 0);
                foreach (s; 1 .. 4) {
                    state[s] = a * state[s] + state[s - 1];
                }
                if (abs(state[3]) > peak) {
                    peak = abs(state[3]);
                    peakAt = n;
                    atPeak = state[3];
                }
            }
            delay[k] = peakAt < target ? target - peakAt : 0;
            if (abs(frequency - latencyReferenceHz) < abs(bassHz - latencyReferenceHz)) {
                bassHz = frequency;
                bassLatency = max(peakAt, target);
            }
            longest = max(longest, delay[k]);
            phases[k] = conj(atPeak) / abs(atPeak);
        }
        ComplexSample response(size_t k, double w) {
            const den = 1 - poles[k] * polar(1, -w);
            return gains[k] / (den * den * den * den) * polar(1, -w * delay[k]);
        }
        // Where an undelayed band meets its neighbour, its phase follows the neighbour's at
        // their crossover, from the top down.
        for (size_t k = count - 1; k-- > 0;) {
            if (delay[k] && delay[k + 1]) {
                continue;
            }
            const crossover = 0.5 * (center[k] + center[k + 1]);
            phases[k] = polar(1, arg(response(k + 1, crossover) * phases[k + 1]) -
                                     arg(response(k, crossover)));
        }
        lineLength = longest + 1;
        delayReal = new float[lineLength * count];
        delayImaginary = new float[lineLength * count];
        auto table = new ComplexSample[count * count];
        foreach (m; 0 .. count) {
            foreach (k; 0 .. count) {
                table[m * count + k] = 0.5 * response(k, center[m]) * phases[k];
            }
        }
        auto levels = new double[count];
        levels[] = 1;
        foreach (pass; 0 .. equalizationPasses) {
            foreach (m; 0 .. count) {
                ComplexSample sum = ComplexSample(0, 0);
                foreach (k; 0 .. count) {
                    sum += levels[k] * table[m * count + k];
                }
                levels[m] *= sqrt(1 / max(1e-6, abs(sum)));
            }
        }
        foreach (k; 0 .. count) {
            weights[k] = levels[k] * phases[k];
        }
        updateWeights();
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref band; bank) {
            band.realState[] = 0;
            band.imaginary[] = 0;
            band.correlationReal = band.correlationImaginary = band.energy =
                band.rotationImaginary = band.stepImaginary = 0;
            band.rotationReal = band.stepReal = 1;
        }
        energy[] = 0;
        omega[] = 0;
        delayReal[] = 0;
        delayImaginary[] = 0;
        counter = 0;
        position = 0;
    }

    /// The shift, in semitones (±12: an octave).
    void tune(float semitones) @safe nothrow @nogc {
        const next = pow(2.0f, semitones / 12);
        if (next != ratio) {
            ratio = next;
            updateWeights();
        }
    }

    /// The weights, faded out where a band's shifted centre would pass 0.9 × Nyquist.
    private void updateWeights() @safe nothrow @nogc {
        const limit = 0.9f * cast(float) pi;
        foreach (k; 0 .. bank.length) {
            const fade = clamp((limit - center[k] * ratio) / (0.05f * limit), 0.0f, 1.0f);
            weightReal[k] = cast(float) weights[k].re * fade;
            weightImaginary[k] = cast(float) weights[k].im * fade;
        }
    }

    /// Every control interval: each band's frequency from its correlation, the band holding
    /// each band's partial (climbing to the strongest neighbour within
    /// partialFrequencyTolerance), and the rotations, stepping at their partial's shift and
    /// pulled toward its phase.
    private void control() @safe nothrow @nogc {
        foreach (k, ref band; bank) {
            energy[k] = 0.5f * energy[k] + 0.5f * band.energy;
            omega[k] = atan2(band.correlationImaginary, band.correlationReal);
            band.correlationReal = band.correlationImaginary = band.energy = 0;
        }
        foreach (k; 0 .. bank.length) {
            size_t j = k;
            while (true) {
                const here = energy[j];
                const left = j > 0 ? energy[j - 1] : -1;
                const right = j + 1 < bank.length ? energy[j + 1] : -1;
                const rightOK =
                    j + 1 < bank.length &&
                    abs(omega[j + 1] - omega[j]) < partialFrequencyTolerance * abs(omega[j]);
                const leftOK = j > 0 && abs(omega[j - 1] - omega[j]) <
                                            partialFrequencyTolerance * abs(omega[j]);
                if (rightOK && right > here && (right >= left || !leftOK)) {
                    ++j;
                } else if (leftOK && left > here) {
                    --j;
                } else {
                    break;
                }
            }
            owner[k] = j;
        }
        const pull = 1 - exp(-cast(float) controlIntervalSamples /
                             (phasePullMs * 0.001f * cast(float) rate));
        foreach (k, ref band; bank) {
            const partial = owner[k];
            const step = (ratio - 1) * omega[partial];
            band.stepReal = cos(step);
            band.stepImaginary = sin(step);
            float nr = band.rotationReal;
            float ni = band.rotationImaginary;
            if (partial != k) {
                nr += pull * (bank[partial].rotationReal - nr);
                ni += pull * (bank[partial].rotationImaginary - ni);
            }
            // sqrt's operand gets a float of its own: inlined, DMD would take the expression at
            // x87 precision, where the C++ rounds it.
            const squared = nr * nr + ni * ni;
            const magnitude = sqrt(squared);
            if (magnitude > minimumPhasorMagnitude) {
                nr /= magnitude;
                ni /= magnitude;
            } else {
                nr = bank[partial].rotationReal;
                ni = bank[partial].rotationImaginary;
            }
            pendingReal[k] = nr;
            pendingImaginary[k] = ni;
        }
        foreach (k, ref band; bank) {
            band.rotationReal = pendingReal[k];
            band.rotationImaginary = pendingImaginary[k];
        }
    }

    float process(float input) @safe nothrow @nogc
    in (bank.length > 0) {
        const count = bank.length;
        foreach (k, ref band; bank) {
            const previousReal = band.realState[3];
            const previousImaginary = band.imaginary[3];
            float xr = band.gain * input;
            float xi = 0;
            foreach (stage; 0 .. 4) {
                const r = band.poleReal * band.realState[stage] -
                          band.poleImaginary * band.imaginary[stage] + xr;
                const im = band.poleReal * band.imaginary[stage] +
                           band.poleImaginary * band.realState[stage] + xi;
                band.realState[stage] = xr = r;
                band.imaginary[stage] = xi = im;
            }
            band.correlationReal += xr * previousReal + xi * previousImaginary;
            band.correlationImaginary += xi * previousReal - xr * previousImaginary;
            band.energy += xr * xr + xi * xi;
            const qr =
                band.rotationReal * band.stepReal - band.rotationImaginary * band.stepImaginary;
            const qi =
                band.rotationReal * band.stepImaginary + band.rotationImaginary * band.stepReal;
            band.rotationReal = qr;
            band.rotationImaginary = qi;
            delayReal[position * count + k] = xr * qr - xi * qi;
            delayImaginary[position * count + k] = xr * qi + xi * qr;
        }
        float output = 0;
        foreach (k; 0 .. count) {
            const read = (position + lineLength - delay[k]) % lineLength;
            output += weightReal[k] * delayReal[read * count + k] -
                      weightImaginary[k] * delayImaginary[read * count + k];
        }
        position = (position + 1) % lineLength;
        if (++counter == controlIntervalSamples) {
            counter = 0;
            control();
        }
        return output;
    }
}

/// Closer to 0 semitones than this, the Transpose passes the signal through.
private enum float unisonSemitones = 0.01f;

/// The Transpose (TransposeProcessor.h): ±12 semitones at the front of the chain, Mix blending
/// the dry signal back in (100 % = transposed only). At 0 semitones it passes the signal
/// straight through (no added latency), except in continuous mode (whammy sweeps), where the
/// shifter keeps running so a pedal passing through 0 doesn't jump between the dry and the
/// delayed path. No stereo output: a stereo input runs each channel through its own shifter.
struct TransposeParameters
{
    bool enabled = false;
    bool continuous = false; // the shifter runs at 0 semitones too
    @Knob("Semitones", -12, 12, "st") float semitones = 0;
    /// 100 % = transposed only.
    @Knob("Mix", 0, 100, "%") float mixPercent = 100;
}

@Id("transpose")
struct Transpose
{
    alias Parameters = TransposeParameters;
    enum stereoOutput = StereoOutput.none;

    mixin Channels;

    @disable this(this); // the shifters own their banks

    private struct Channel
    {
        FilterBankShifter shifter;
        bool live; // the shifter ran last block: else it holds old audio, and starts over

        void reset() @safe nothrow @nogc {
            shifter.reset();
            live = false;
        }

        /// After mono blocks the right shifter starts over, as after a reset (copying the
        /// left's could allocate; resuming would replay the last stereo stretch's audio).
        void copyFrom(ref const Channel) @safe nothrow @nogc {
            reset();
        }
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        float semitones;
        float mix; // the shifted signal's share
        bool shifting; // false: the signal passes through
    }

    private double rate = 0;

    /// Designs the shifters for `sampleRate` (allocates) and resets.
    void prepare(double sampleRate) @safe nothrow
    in (isFinite(sampleRate) && sampleRate > 0) {
        foreach (ref channel; channels) {
            channel.shifter.prepare(sampleRate);
        }
        rate = sampleRate;
    }

    /// The shifter's latency in the bass while it runs, in ms (0 while it doesn't).
    double latencyMs(in TransposeParameters parameters) const @safe nothrow @nogc {
        return parameters.enabled && shifting(parameters) && rate > 0
                   ? channels[0].shifter.latencySamples() / rate * 1000
                   : 0;
    }

    private Block configure(in TransposeParameters parameters) const @safe pure nothrow @nogc {
        return Block(parameters.semitones, parameters.mixPercent / 100, shifting(parameters));
    }

    /// One channel through its shifter, Mix blending the dry signal back in.
    private void run(ref Channel channel, float[] samples, ref const Block block)
        @safe nothrow @nogc {
        if (!block.shifting) {
            channel.live = false;
            return;
        }
        if (!channel.live) {
            channel.reset();
            channel.live = true;
        }
        channel.shifter.tune(block.semitones);
        foreach (ref sample; samples) {
            sample = sample * (1 - block.mix) + channel.shifter.process(sample) * block.mix;
        }
    }

    private static bool shifting(in TransposeParameters parameters) @safe pure nothrow @nogc {
        return abs(parameters.semitones) >= unisonSemitones || parameters.continuous;
    }
}


version (unittest) {
    import namx.dsp.core : Routing;

    private float[] tone(size_t frames, double hz) @safe pure nothrow {
        import std.math : PI, sin;

        auto x = new float[frames];
        foreach (i, ref sample; x) {
            sample = cast(float)(0.5 * sin(2 * pi * hz * i / 48_000));
        }
        return x;
    }
}

@safe unittest {
    // The right shifter starts over after mono blocks: a stereo stretch, mono, then stereo again
    // ends as if the first stretch had been mono.
    enum frames = 2048;
    const TransposeParameters parameters = {enabled: true, semitones: -5};
    Transpose both;
    Transpose monoFirst;
    both.prepare(48_000);
    monoFirst.prepare(48_000);
    auto a = tone(frames, 110);
    auto aRight = tone(frames, 165);
    auto b = a.dup;
    auto bRight = b.dup;
    both.process(a, aRight, Routing.stereo, parameters);
    monoFirst.process(b, bRight, Routing.mono, parameters);
    static void monoBlock(ref Transpose transpose, in TransposeParameters parameters) {
        auto mono = tone(frames, 220);
        auto unused = mono.dup;
        transpose.process(mono, unused, Routing.mono, parameters);
    }
    monoBlock(both, parameters);
    monoBlock(monoFirst, parameters);
    auto left = tone(frames, 147);
    auto right = tone(frames, 196);
    auto left2 = left.dup;
    auto right2 = right.dup;
    both.process(left, right, Routing.stereo, parameters);
    monoFirst.process(left2, right2, Routing.stereo, parameters);
    assert(left == left2 && right == right2);
}

@safe unittest {
    // A shifter coming back on starts over: shifting, unison (passing through), then shifting
    // again ends as if the first block had passed through too.
    enum frames = 2048;
    const TransposeParameters shifted = {enabled: true, semitones: 7};
    const TransposeParameters unison = {enabled: true, semitones: 0};
    Transpose resumed;
    Transpose fresh;
    resumed.prepare(48_000);
    fresh.prepare(48_000);
    foreach (i, parameters; [shifted, unison, shifted]) {
        auto x = tone(frames, 110 * (i + 1));
        auto xRight = x.dup;
        auto y = x.dup;
        auto yRight = x.dup;
        resumed.process(x, xRight, Routing.mono, parameters);
        fresh.process(y, yRight, Routing.mono, i == 0 ? unison : parameters);
        if (i == 2) {
            assert(x == y);
        }
    }
}
