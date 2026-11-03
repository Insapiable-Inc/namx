module namx.dsp.tanks;

import namx.dsp.core : DelayLine;
import std.math : sin, cos, sqrt, pow, round, PI;
import std.algorithm : min, max, clamp;

// Dattorro's plate lengths are samples at 29,761 Hz; scale them at preparation.
private enum plateReferenceRateHz = 29761.0f;
private immutable size_t[4] plateDiffuserSamples = [ 142, 107, 379, 277 ];
private immutable size_t[2] plateModulatedSamples = [ 672, 908 ];
private immutable size_t[2] plateLongDelaySamples = [ 4453, 4217 ];
private immutable size_t[2] plateDecayDiffuserSamples = [ 1800, 2656 ];
private immutable size_t[2] plateEndDelaySamples = [ 3720, 3163 ];
private enum plateExcursionSamples = 16.0f;
private enum plateBandwidthCoefficient = 0.9995f;
private enum plateDecayDiffusion = 0.70f;
private enum plateOutputGain = 0.6f;
// Seven signed output taps per side, in the paper's summation order.
private immutable size_t[7] plateLeftOutputTaps = [ 266, 2974, 1913, 1996, 1990, 187, 1066 ];
private immutable size_t[7] plateRightOutputTaps = [ 353, 3627, 1228, 2673, 2111, 335, 121 ];
private enum maximumFdnLines = 16;
private enum hallLineCount = 8;
private enum roomLineCount = 16;
private enum fdnOutputGain = 0.35f;
private enum fdnInputGain = 0.5f;
private enum earlyReflectionGain = 0.25f;
// Dattorro plate and Hadamard feedback delay networks; tunings retain the
// reference design in src/dsp/ReverbAlgorithms.h.

struct TankOutput
{
    float left = 0;
    float right = 0;
}

private struct TapDelay
{
    DelayLine line;
    size_t length = 1;

    void prepare(size_t n) {
        length = max(size_t(1), n);
        line = DelayLine(new float[length + 1]);
    }

    void reset() @safe nothrow @nogc {
        line.clear();
    }

    float delay(float x) @safe nothrow @nogc {
        const d = line.at(length - 1);
        line.push(x);
        return d;
    }

    float allpass(float x, float g) @safe nothrow @nogc {
        const d = line.at(length - 1);
        const w = x + g * d;
        line.push(w);
        return d - g * w;
    }

    float tap(size_t n) const @safe nothrow @nogc {
        return line.at(min(n, length - 1));
    }
}

struct Plate
{
    @disable this(this);
    private TapDelay[4] diffusers;
    private TapDelay[2] longDelay;
    private TapDelay[2] decayAp;
    private TapDelay[2] endDelay;
    private DelayLine[2] mod;
    private float[2] damp = 0;
    private float[2] halfOut = 0;
    private float rate = 48000;
    private float scale = 1;
    private float excursion = 16;
    private float halfSeconds = 0.36f;
    private float decay = 0.5f;
    private float diffusion = 0.5f;
    private float damping = 0.0005f;
    private float bandwidth = 0;
    private float phase = 0;
    private float step = 0;

    private size_t length(size_t n) const @safe nothrow @nogc {
        return max(size_t(1), cast(size_t) round(cast(float) n * scale));
    }

    void prepare(double sampleRate) {
        rate = cast(float) sampleRate;
        scale = rate / plateReferenceRateHz;
        foreach (i, n; plateDiffuserSamples) {
            diffusers[i].prepare(length(n));
        }
        excursion = plateExcursionSamples * scale;
        mod[0] =
            DelayLine(new float[length(plateModulatedSamples[0]) + cast(size_t) excursion + 6]);
        mod[1] =
            DelayLine(new float[length(plateModulatedSamples[1]) + cast(size_t) excursion + 6]);
        longDelay[0].prepare(length(plateLongDelaySamples[0]));
        longDelay[1].prepare(length(plateLongDelaySamples[1]));
        decayAp[0].prepare(length(plateDecayDiffuserSamples[0]));
        decayAp[1].prepare(length(plateDecayDiffuserSamples[1]));
        endDelay[0].prepare(length(plateEndDelaySamples[0]));
        endDelay[1].prepare(length(plateEndDelaySamples[1]));
        halfSeconds =
            cast(float)(length(plateModulatedSamples[0]) + length(plateLongDelaySamples[0]) +
                        length(plateDecayDiffuserSamples[0]) + length(plateEndDelaySamples[0]) +
                        length(plateModulatedSamples[1]) + length(plateLongDelaySamples[1]) +
                        length(plateDecayDiffuserSamples[1]) + length(plateEndDelaySamples[1])) /
            (2 * rate);
        step = 2.0f * cast(float) PI / rate;
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref d; diffusers) {
            d.reset();
        }
        foreach (h; 0 .. 2) {
            mod[h].clear();
            longDelay[h].reset();
            decayAp[h].reset();
            endDelay[h].reset();
        }
        damp[] = 0;
        halfOut[] = 0;
        bandwidth = phase = 0;
    }

    void configure(float seconds, float dampingAmount) @safe nothrow @nogc {
        decay = min(pow(10.0f, -3 * halfSeconds / (2 * seconds)), 0.9999f);
        diffusion = clamp(decay + 0.15f, 0.25f, 0.5f);
        damping = clamp(dampingAmount, 0.0f, 1.0f) * 0.7f + 0.0005f;
    }

    TankOutput process(float left, float right) @safe nothrow @nogc {
        bandwidth += plateBandwidthCoefficient * (0.5f * (left + right) - bandwidth);
        float d = bandwidth;
        foreach (i; 0 .. 4) {
            d = diffusers[i].allpass(d, i < 2 ? 0.75f : 0.625f);
        }
        phase += step;
        if (phase > 2.0f * cast(float) PI) {
            phase -= 2.0f * cast(float) PI;
        }
        float[2] lfo = [ sin(phase), cos(phase) ];
        float[2] next = 0;
        foreach (h; 0 .. 2) {
            float t = d + decay * halfOut[1 - h];
            const len =
                cast(float) length(plateModulatedSamples[h]) + excursion * (0.5f + 0.5f * lfo[h]);
            const delayed = mod[h].interpolate(len - 1);
            const w = t - plateDecayDiffusion * delayed;
            mod[h].push(w);
            t = longDelay[h].delay(delayed + plateDecayDiffusion * w);
            damp[h] += (1 - damping) * (t - damp[h]);
            next[h] = endDelay[h].delay(decayAp[h].allpass(damp[h] * decay, diffusion));
        }
        halfOut = next;
        return TankOutput(plateOutputGain * (longDelay[1].tap(length(plateLeftOutputTaps[0])) +
                                             longDelay[1].tap(length(plateLeftOutputTaps[1])) -
                                             decayAp[1].tap(length(plateLeftOutputTaps[2])) +
                                             endDelay[1].tap(length(plateLeftOutputTaps[3])) -
                                             longDelay[0].tap(length(plateLeftOutputTaps[4])) -
                                             decayAp[0].tap(length(plateLeftOutputTaps[5])) -
                                             endDelay[0].tap(length(plateLeftOutputTaps[6]))),
                          plateOutputGain * (longDelay[0].tap(length(plateRightOutputTaps[0])) +
                                             longDelay[0].tap(length(plateRightOutputTaps[1])) -
                                             decayAp[0].tap(length(plateRightOutputTaps[2])) +
                                             endDelay[0].tap(length(plateRightOutputTaps[3])) -
                                             longDelay[1].tap(length(plateRightOutputTaps[4])) -
                                             decayAp[1].tap(length(plateRightOutputTaps[5])) -
                                             endDelay[1].tap(length(plateRightOutputTaps[6]))));
    }
}

enum RoomShape
{
    hall,
    room
}

// FDN tunings from the reference hall/room designs. All delay lengths are
// milliseconds; the right diffuser is stretched to decorrelate the channels.
private enum fdnModulationBaseHz = 0.31f;
private enum fdnModulationSpacingHz = 0.13f;
private enum fdnPhaseSpacingRadians = 0.785f;
private enum rightDiffuserLengthRatio = 1.13f;

private struct FdnTuning
{
    float[maximumFdnLines] lineLengthsMs;
    float[4] diffusionLengthsMs;
    float[12] earlyLengthsMs;
    float diffusion;
    float modulationDepthMs;
    float earlyLevel;
}

private immutable FdnTuning roomTuning = {
    lineLengthsMs: [
        11.3f, 13.1f, 14.9f, 16.7f, 18.9f, 21.1f, 23.3f, 25.7f,
        27.9f, 30.7f, 33.1f, 35.9f, 38.9f, 41.9f, 44.9f, 47.9f
    ],
    diffusionLengthsMs: [2.1f, 1.7f, 4.3f, 3.1f],
    earlyLengthsMs: [
        2.3f, 3.7f, 5.3f, 6.7f, 8.9f, 10.7f, 12.1f, 14.3f, 16.9f, 19.3f, 22.1f, 25.7f
    ],
    diffusion: 0.60f,
    modulationDepthMs: 0.50f,
    earlyLevel: 0.55f
};

private immutable FdnTuning hallTuning = {
    lineLengthsMs: [
        43.7f, 51.3f, 59.9f, 67.1f, 77.3f, 87.1f, 97.9f, 109.3f,
        0, 0, 0, 0, 0, 0, 0, 0
    ],
    diffusionLengthsMs: [4.7f, 3.6f, 12.7f, 9.3f],
    earlyLengthsMs: [11.0f, 17, 23, 29, 37, 43, 51, 59, 67, 73, 83, 97],
    diffusion: 0.70f,
    modulationDepthMs: 0.60f,
    earlyLevel: 0.35f
};

struct Fdn
{
    @disable this(this);
    private DelayLine[maximumFdnLines] lines;
    private DelayLine early;
    private TapDelay[4][2] diffusers;
    private float[maximumFdnLines] base = 0;
    private float[maximumFdnLines] phase = 0;
    private float[maximumFdnLines] step = 0;
    private float[maximumFdnLines] shelfA = 0;
    private float[maximumFdnLines] shelfB = 0;
    private float[maximumFdnLines] shelfState = 0;
    private size_t[12] taps = 0;
    private size_t count = hallLineCount;
    private float rate = 48000;
    private float depth = 0;
    private float diffusion = 0.7f;
    private float earlyLevel = 0.35f;

    void prepare(double sampleRate, RoomShape shape) {
        rate = cast(float) sampleRate;
        const ms = rate / 1000;
        const room = shape == RoomShape.room;
        count = room ? roomLineCount : hallLineCount;
        const tuning = room ? roomTuning : hallTuning;
        diffusion = tuning.diffusion;
        depth = tuning.modulationDepthMs * ms;
        earlyLevel = tuning.earlyLevel;
        foreach (i; 0 .. count) {
            base[i] = tuning.lineLengthsMs[i] * ms;
            lines[i] = DelayLine(new float[cast(size_t)(base[i] + depth) + 4]);
            step[i] = 2.0f * cast(float) PI * (fdnModulationBaseHz + fdnModulationSpacingHz * cast(float) i) / rate;
            phase[i] = cast(float) i * fdnPhaseSpacingRadians;
        }
        foreach (i; 0 .. 4) {
            diffusers[0][i].prepare(cast(size_t)(tuning.diffusionLengthsMs[i] * ms));
            diffusers[1][i].prepare(cast(size_t)(tuning.diffusionLengthsMs[i] * rightDiffuserLengthRatio * ms));
        }
        early = DelayLine(new float[cast(size_t)(tuning.earlyLengthsMs[$ - 1] * ms) + 2]);
        foreach (i; 0 .. taps.length) {
            taps[i] = cast(size_t)(tuning.earlyLengthsMs[i] * ms);
        }
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref line; lines) {
            line.clear();
        }
        foreach (ch; 0 .. 2) {
            foreach (i; 0 .. 4) {
                diffusers[ch][i].reset();
            }
        }
        early.clear();
        shelfState[] = 0;
    }

    void configure(float seconds, float damping) @safe nothrow @nogc {
        const high = seconds * (1 - 0.9f * clamp(damping, 0.0f, 1.0f));
        foreach (i; 0 .. count) {
            const dc = pow(10.0f, -3 * base[i] / (rate * seconds));
            const hf = pow(10.0f, -3 * base[i] / (rate * high));
            shelfA[i] = (dc - hf) / (dc + hf);
            shelfB[i] = dc * (1 - shelfA[i]);
        }
    }

    TankOutput process(float left, float right) @safe nothrow @nogc {
        early.push(0.5f * (left + right));
        float[2] reflection = 0;
        foreach (i; 0 .. taps.length) {
            reflection[i % 2] += (1 - cast(float) i / 14) * early.at(taps[i]);
        }
        foreach (ref d; diffusers[0]) {
            left = d.allpass(left, diffusion);
        }
        foreach (ref d; diffusers[1]) {
            right = d.allpass(right, diffusion);
        }
        float[maximumFdnLines] y = 0;
        foreach (i; 0 .. count) {
            phase[i] += step[i];
            if (phase[i] > 2.0f * cast(float) PI) {
                phase[i] -= 2.0f * cast(float) PI;
            }
            const len = base[i] + depth * (0.5f + 0.5f * sin(phase[i]));
            shelfState[i] = shelfB[i] * lines[i].interpolate(len - 1) + shelfA[i] * shelfState[i];
            y[i] = shelfState[i];
        }
        float sumL = 0;
        float sumR = 0;
        foreach (i; 0 .. count) {
            sumL += i % 2 == 0 ? y[i] : -y[i];
            sumR += (i / 2) % 2 == 0 ? y[i] : -y[i];
        }
        const level = fdnOutputGain * sqrt(cast(float) hallLineCount / cast(float) count);
        const output = TankOutput(level * sumL + earlyLevel * reflection[0] * earlyReflectionGain,
                                  level * sumR + earlyLevel * reflection[1] * earlyReflectionGain);
        for (size_t h = 1; h < count; h *= 2) {
            for (size_t i = 0; i < count; i += 2 * h) {
                foreach (j; i .. i + h) {
                    const a = y[j];
                    const b = y[j + h];
                    y[j] = a + b;
                    y[j + h] = a - b;
                }
            }
        }
        const norm = 1 / sqrt(cast(float) count);
        foreach (i; 0 .. count) {
            lines[i].push(y[i] * norm + (i % 2 == 0 ? left : right) * fdnInputGain);
        }
        return output;
    }
}
