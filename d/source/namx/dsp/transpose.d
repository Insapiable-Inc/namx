module namx.dsp.transpose;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import std.complex : Complex, complex, conj, abs, arg;
import std.math : abs, exp, pow, log10, sin, cos, sqrt, atan2, PI;
import std.algorithm : clamp, min, max;

// ERB-rate scale and bandwidth from the gammatone auditory-filter model.
private enum erbScale = 21.4;
private enum erbFrequencyScale = 0.00437;
private enum erbWidthOffsetHz = 24.7;
private enum erbWidthDivisor = 9.265;
private enum bandsPerErb = 2.0;
private enum bandwidthScale = 0.7;
private enum gammatoneBandwidthCorrection = 1.019;
private enum lowestBandHz = 40.0;
private enum highestBandHz = 20000.0;
private enum alignmentDelaySeconds = 0.004;
private enum designImpulseSeconds = 0.15;
private enum latencyReferenceHz =
    82.41; // Guitar low E; slowest musically relevant band.
private enum equalizationPasses = 20;
private enum controlIntervalSamples = 16;
private enum phasePullMs = 5.0f;
private enum partialFrequencyTolerance = 0.02f;
private enum minimumPhasorMagnitude = 1e-6f;
private alias ComplexSample = Complex!double;
private ComplexSample polar(double magnitude, double phase) {
    return complex(magnitude * cos(phase), magnitude * sin(phase));
}

// Gammatone bank with per-partial rotation and Hohmann delay alignment.
// Preparation computes the resynthesis weights; the callback owns all state.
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
        float correlationReal = 0;
        float correlationImaginary = 0;
        float energy = 0;
        float rotationReal = 1;
        float rotationImaginary = 0;
        float stepReal = 1;
        float stepImaginary = 0;
    }

    private BandState[] bank;
    private float[] center;
    private float[] energy;
    private float[] omega;
    private float[] weightReal;
    private float[] weightImaginary;
    private float[] pendingReal;
    private float[] pendingImaginary;
    private float[] delayReal;
    private float[] delayImaginary;
    private ComplexSample[] weights;
    private size_t[] owner;
    private size_t[] delay;
    private size_t lineLength = 1;
    private size_t position = 0;
    private size_t bassLatency = 0;
    private int counter = 0;
    private double rate = 48000;
    private float ratio = 1;

    private static double erb(double hz) {
        return erbScale * log10(1 + erbFrequencyScale * hz);
    }

    private static double hz(double e) {
        return (pow(10.0, e / erbScale) - 1) / erbFrequencyScale;
    }

    double latencySamples() const nothrow @nogc {
        return cast(double) bassLatency;
    }

    void prepare(double sampleRate) {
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
            const lambda = exp(-2 * PI * bandwidth / rate);
            const w = 2 * PI * frequency / rate;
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

    void reset() nothrow @nogc {
        foreach (ref b; bank) {
            b.realState[] = 0;
            b.imaginary[] = 0;
            b.correlationReal = b.correlationImaginary = b.energy = b.rotationImaginary =
                b.stepImaginary = 0;
            b.rotationReal = b.stepReal = 1;
        }
        energy[] = 0;
        omega[] = 0;
        delayReal[] = 0;
        delayImaginary[] = 0;
        counter = 0;
        position = 0;
    }

    void semitones(float value) nothrow @nogc {
        const next = pow(2.0f, value / 12);
        if (next != ratio) {
            ratio = next;
            updateWeights();
        }
    }

    private void updateWeights() nothrow @nogc {
        const limit = 0.9f * cast(float) PI;
        foreach (k; 0 .. bank.length) {
            const fade = clamp((limit - center[k] * ratio) / (0.05f * limit), 0.0f, 1.0f);
            weightReal[k] = cast(float) weights[k].re * fade;
            weightImaginary[k] = cast(float) weights[k].im * fade;
        }
    }

    private void control() nothrow @nogc {
        foreach (k, ref b; bank) {
            energy[k] = 0.5f * energy[k] + 0.5f * b.energy;
            omega[k] = atan2(b.correlationImaginary, b.correlationReal);
            b.correlationReal = b.correlationImaginary = b.energy = 0;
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
        foreach (k, ref b; bank) {
            const p = owner[k];
            const step = (ratio - 1) * omega[p];
            b.stepReal = cos(step);
            b.stepImaginary = sin(step);
            float nr = b.rotationReal;
            float ni = b.rotationImaginary;
            if (p != k) {
                nr += pull * (bank[p].rotationReal - nr);
                ni += pull * (bank[p].rotationImaginary - ni);
            }
            const magnitude = sqrt(nr * nr + ni * ni);
            if (magnitude > minimumPhasorMagnitude) {
                nr /= magnitude;
                ni /= magnitude;
            } else {
                nr = bank[p].rotationReal;
                ni = bank[p].rotationImaginary;
            }
            pendingReal[k] = nr;
            pendingImaginary[k] = ni;
        }
        foreach (k, ref b; bank) {
            b.rotationReal = pendingReal[k];
            b.rotationImaginary = pendingImaginary[k];
        }
    }

    float process(float input) nothrow @nogc {
        const count = bank.length;
        assert(count);
        foreach (k, ref b; bank) {
            const oldR = b.realState[3];
            const oldI = b.imaginary[3];
            float xr = b.gain * input;
            float xi = 0;
            foreach (stage; 0 .. 4) {
                const r =
                    b.poleReal * b.realState[stage] - b.poleImaginary * b.imaginary[stage] + xr;
                const im =
                    b.poleReal * b.imaginary[stage] + b.poleImaginary * b.realState[stage] + xi;
                b.realState[stage] = xr = r;
                b.imaginary[stage] = xi = im;
            }
            b.correlationReal += xr * oldR + xi * oldI;
            b.correlationImaginary += xi * oldR - xr * oldI;
            b.energy += xr * xr + xi * xi;
            const qr = b.rotationReal * b.stepReal - b.rotationImaginary * b.stepImaginary;
            const qi = b.rotationReal * b.stepImaginary + b.rotationImaginary * b.stepReal;
            b.rotationReal = qr;
            b.rotationImaginary = qi;
            delayReal[position * count + k] = xr * qr - xi * qi;
            delayImaginary[position * count + k] = xr * qi + xi * qr;
        }
        float output = 0;
        foreach (k; 0 .. count) {
            const pos = (position + lineLength - delay[k]) % lineLength;
            output += weightReal[k] * delayReal[pos * count + k] -
                      weightImaginary[k] * delayImaginary[pos * count + k];
        }
        position = (position + 1) % lineLength;
        if (++counter == controlIntervalSamples) {
            counter = 0;
            control();
        }
        return output;
    }
}

struct TransposeParameters
{
    bool enabled = false;
    bool continuous = false;
    float semitones = 0;
    float mixPercent = 100;
}

struct Transpose
{
    @disable this(this);
    private FilterBankShifter[2] shifts;
    private double rate = 0;

    void prepare(double sampleRate) {
        // Explicit channels avoid a DMD 2.113 -O -inline failure observed with
        // ref foreach over these noncopyable, allocation-owning shifters.
        shifts[0].prepare(sampleRate);
        shifts[1].prepare(sampleRate);
        rate = sampleRate;
    }

    void reset() nothrow @nogc {
        shifts[0].reset();
        shifts[1].reset();
    }

    double latencyMs(TransposeParameters p) const nothrow @nogc {
        return p.enabled && (abs(p.semitones) >= 0.01f || p.continuous) && rate > 0
                   ? shifts[0].latencySamples() / rate * 1000
                   : 0;
    }

    void process(float[] left, float[] right, bool stereo, ref const TransposeParameters p) nothrow
        @nogc {
        assert(left.length == right.length && rate > 0);
        if (!p.enabled) {
            return;
        }
        if (abs(p.semitones) >= 0.01f || p.continuous) {
            foreach (ch; 0 .. (stereo ? 2 : 1)) {
                shifts[ch].semitones(p.semitones);
                foreach (ref sample; ch == 0 ? left : right) {
                    sample = sample * (1 - p.mixPercent / 100) +
                             shifts[ch].process(sample) * (p.mixPercent / 100);
                }
            }
        }
        if (!stereo) {
            right[] = left[];
        }
    }
}
