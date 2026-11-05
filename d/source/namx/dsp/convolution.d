module namx.dsp.convolution;

import namx.dsp.core : maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.wav : readMono;
import std.math : PI, sin, cos, ceil, floor, abs, sqrt, isFinite;
import std.algorithm : min, max;
import std.complex : Complex, complex;
import std.exception : enforce;

private enum maximumImpulseSeconds = 1.0;
private enum tailFadeSeconds = 0.010;
private enum resamplerHalfWidth = 32.0; // Blackman-windowed sinc support.
private enum minimumSincArgument = 1e-9;
private enum minimumImpulseEnergy = 1e-12;
private enum sourcePaddingSamples = 64; // Preserve the resampler's edge support.
private alias ComplexSample = Complex!float;
private enum partitionFrames = 64;
private enum transformFrames = partitionFrames * 2;

// Small fixed-size FFT. Full spectra keep the representation independent of a library ABI.
private void fft(ref ComplexSample[transformFrames] values, bool inverse) @safe nothrow
    @nogc {
    size_t j = 0;
    foreach (i; 1 .. transformFrames) {
        size_t bit = transformFrames / 2;
        for (; j & bit; bit >>= 1) {
            j ^= bit;
        }
        j ^= bit;
        if (i < j) {
            const x = values[i];
            values[i] = values[j];
            values[j] = x;
        }
    }
    for (size_t n = 2; n <= transformFrames; n *= 2) {
        const angle = cast(float)((inverse ? 2 : -2) * PI / n);
        const step = complex(cos(angle), sin(angle));
        for (size_t start = 0; start < transformFrames; start += n) {
            ComplexSample w = ComplexSample(1, 0);
            foreach (k; 0 .. n / 2) {
                const a = values[start + k];
                const b = w * values[start + k + n / 2];
                values[start + k] = a + b;
                values[start + k + n / 2] = a - b;
                w *= step;
            }
        }
    }
    if (inverse) {
        foreach (ref value; values) {
            value /= cast(float) transformFrames;
        }
    }
}
float[] resampleSinc(const(float)[] input, double inputRate, double outputRate, size_t maximum) {
    enforce(isFinite(inputRate) && isFinite(outputRate) && inputRate > 0 && outputRate > 0);
    if (!input.length) {
        return [];
    }
    const step = inputRate / outputRate;
    const cutoff = 0.5 * min(1.0, 1 / step);
    const half = ceil(resamplerHalfWidth * max(1.0, step));
    auto result = new float[min(maximum, cast(size_t) ceil(input.length / step))];
    foreach (i, ref output; result) {
        const t = i * step;
        const first = cast(size_t) max(0.0, ceil(t - half));
        const last = min(input.length - 1, cast(size_t) floor(t + half));
        double sum = 0;
        foreach (k; first .. last + 1) {
            const u = t - k;
            const x = 2 * cutoff * u;
            const sinc = abs(x) < minimumSincArgument ? 1 : sin(PI * x) / (PI * x);
            const window = 0.42 + 0.5 * cos(PI * u / half) + 0.08 * cos(2 * PI * u / half);
            sum += input[k] * 2 * cutoff * sinc * window;
        }
        output = cast(float) sum;
    }
    return result;
}
// A prepared kernel and its two channel histories. Replace only with audio stopped,
// or publish an entire prepared instance through the engine's reclamation protocol.
struct Convolver
{
    @disable this(this);
    private struct Channel
    {
        float[partitionFrames * 2] recent = 0;
        float[partitionFrames * 2] frame = 0;
        float[partitionFrames] tail = 0;
        ComplexSample[] spectra;
        size_t headPosition = 0;
        size_t position = 0;
        size_t newest = 0;
    }

    private float[partitionFrames] taps = 0;
    private ComplexSample[] partitions;
    private Channel[2] channels;
    private bool loaded = false;
    private bool rightFed = false;
    private float[] source;
    private double sourceRate = 0;
    private double rate = 0;
    private size_t sourceLength = 0;

    bool isLoaded() const @safe nothrow @nogc {
        return loaded;
    }

    void load(string path, double targetRate) {
        auto audio = readMono(path);
        prepare(audio.samples, audio.sampleRate, targetRate);
    }

    void prepare(const(float)[] samples, double nativeRate, double targetRate,
                 size_t originalLength = 0) {
        enforce(isFinite(nativeRate) && nativeRate >= 1000 && nativeRate <= 768000);
        if (!originalLength) {
            originalLength = samples.length;
        }
        enforce(samples.length > 0 && isFinite(targetRate) && targetRate >= minimumSampleRateHz &&
                targetRate <= maximumSampleRateHz);
        auto ir = nativeRate == targetRate
                      ? samples[0 .. min(samples.length, cast(size_t) targetRate)].dup
                      : resampleSinc(samples, nativeRate, targetRate, cast(size_t) targetRate);
        if (originalLength / nativeRate > maximumImpulseSeconds) {
            const fade = min(ir.length, cast(size_t)(tailFadeSeconds * targetRate));
            foreach (i; 0 .. fade) {
                ir[$ - fade + i] *= cast(float)(0.5 + 0.5 * cos(PI * (i + 1) / fade));
            }
        }
        double energy = 0;
        foreach (x; ir) {
            enforce(isFinite(x));
            energy += cast(double) x * x;
        }
        if (energy > minimumImpulseEnergy) {
            const scale = cast(float)(1 / sqrt(energy));
            foreach (ref x; ir) {
                x *= scale;
            }
        }
        const count = ir.length > partitionFrames
                          ? (ir.length - partitionFrames + partitionFrames - 1) / partitionFrames
                          : 0;
        auto spectra = new ComplexSample[count * transformFrames];
        spectra[] = ComplexSample(0, 0);
        foreach (p; 0 .. count) {
            // Assigned, not initialized: DMD 2.113's inliner skips a Complex array's initializer
            // (see PORTING.txt).
            ComplexSample[transformFrames] frame;
            frame[] = ComplexSample(0, 0);
            foreach (i;
                     0 .. min(partitionFrames, ir.length - partitionFrames - p * partitionFrames)) {
                frame[i] = ComplexSample(ir[partitionFrames + p * partitionFrames + i], 0);
            }
            fft(frame, false);
            spectra[p * transformFrames .. (p + 1) * transformFrames] = frame[];
        }
        // Allocation completes before replacing the active data.
        auto left = new ComplexSample[count * transformFrames];
        auto right = new ComplexSample[count * transformFrames];
        source =
            samples[0 .. min(samples.length, cast(size_t) ceil(nativeRate) + sourcePaddingSamples)]
                .dup;
        sourceLength = originalLength;
        sourceRate = nativeRate;
        rate = targetRate;
        partitions = spectra;
        channels[0].spectra = left;
        channels[1].spectra = right;
        taps[] = 0;
        foreach (i; 0 .. min(partitionFrames, ir.length)) {
            taps[partitionFrames - 1 - i] = ir[i];
        }
        loaded = true;
        reset();
    }

    void changeRate(double targetRate) {
        if (loaded) {
            prepare(source, sourceRate, targetRate, sourceLength);
        } else {
            rate = targetRate;
        }
    }

    void unload() {
        loaded = false;
        source = null;
        partitions = null;
        foreach (ref c; channels) {
            c.spectra = null;
        }
    }

    void reset() @safe nothrow @nogc {
        foreach (ref c; channels) {
            c.recent[] = 0;
            c.frame[] = 0;
            c.tail[] = 0;
            c.spectra[] = ComplexSample(0, 0);
            c.headPosition = c.position = c.newest = 0;
        }
        rightFed = false;
    }

    private float sample(ref Channel c, float input) @safe nothrow @nogc {
        c.recent[c.headPosition] = c.recent[c.headPosition + partitionFrames] = input;
        float output = 0;
        foreach (i; 0 .. partitionFrames) {
            output += taps[i] * c.recent[c.headPosition + 1 + i];
        }
        c.headPosition = (c.headPosition + 1) % partitionFrames;
        const count = partitions.length / transformFrames;
        if (!count) {
            return output;
        }
        output += c.tail[c.position];
        c.frame[partitionFrames + c.position] = input;
        if (++c.position == partitionFrames) {
            c.position = 0;
            c.newest = (c.newest + 1) % count;
            // Assigned, not initialized: DMD 2.113's inliner skips a Complex array's initializer
            // (see PORTING.txt).
            ComplexSample[transformFrames] frame;
            ComplexSample[transformFrames] sum;
            frame[] = ComplexSample(0, 0);
            sum[] = ComplexSample(0, 0);
            foreach (i; 0 .. transformFrames) {
                frame[i] = ComplexSample(c.frame[i], 0);
            }
            fft(frame, false);
            c.spectra[c.newest * transformFrames .. (c.newest + 1) * transformFrames] = frame[];
            c.frame[0 .. partitionFrames] = c.frame[partitionFrames .. $];
            foreach (p; 0 .. count) {
                const slot = (c.newest + count - p) % count;
                foreach (i; 0 .. transformFrames) {
                    sum[i] +=
                        partitions[p * transformFrames + i] * c.spectra[slot * transformFrames + i];
                }
            }
            fft(sum, true);
            foreach (i; 0 .. partitionFrames) {
                c.tail[i] = sum[partitionFrames + i].re;
            }
        }
        return output;
    }

    void process(float[] left, float[] right, bool stereo, bool enabled = true) @safe nothrow
        @nogc {
        assert(left.length == right.length);
        if (!loaded || !enabled) {
            return;
        }
        if (stereo && !rightFed) {
            channels[1].recent = channels[0].recent;
            channels[1].frame = channels[0].frame;
            channels[1].tail = channels[0].tail;
            channels[1].spectra[] = channels[0].spectra[];
            channels[1].headPosition = channels[0].headPosition;
            channels[1].position = channels[0].position;
            channels[1].newest = channels[0].newest;
        }
        rightFed = stereo;
        foreach (i; 0 .. left.length) {
            left[i] = sample(channels[0], left[i]);
            right[i] = stereo ? sample(channels[1], right[i]) : left[i];
        }
    }
}
unittest {
    float[193] ir = 0;
    ir[0] = 1;
    ir[64] = 0.5f;
    ir[192] = -0.25f;
    Convolver c;
    c.prepare(ir[], 48000, 48000);
    float[400] l = 0;
    float[400] r = 0;
    l[0] = 1;
    c.process(l[], r[], false);
    const scale = cast(float)(1 / sqrt(1.3125));
    foreach (i; 0 .. l.length) {
        const expected = i < ir.length ? ir[i] * scale : 0;
        assert(abs(l[i] - expected) < 2e-6f);
    }
    assert(l == r);
}

// Control-thread loader with nonblocking publication to one audio reader.
final class IRLoader
{
    import namx.dsp.publication : Publication;
    private Publication!Convolver slot;
    private string path;
    private double rate = 48000;
    this() {
        slot = new Publication!Convolver;
    }

    bool isLoaded() nothrow @nogc {
        return slot.acquire() !is null;
    }

    void load(string filename, double targetRate) {
        auto next = new Convolver;
        next.load(filename, targetRate);
        slot.publish(next);
        path = filename;
        rate = targetRate;
    }

    void changeRate(double targetRate) {
        if (path.length && targetRate != rate) {
            load(path, targetRate);
        }
        rate = targetRate;
    }

    void unload() {
        slot.publish(null);
        path = null;
    }

    void reset() nothrow @nogc {
        if (auto current = slot.acquire()) {
            current.reset();
        }
    }

    void reclaim(bool stopped = false) {
        slot.reclaim(stopped);
    }

    void dispose() {
        slot.dispose();
    }

    /// Runs the loaded IR over the block if `enabled`; returns whether it did (no IR, or
    /// disabled, leaves the block alone).
    bool process(float[] left, float[] right, bool stereo, bool enabled = true) nothrow @nogc {
        scope(exit) {
            slot.endBlock();
        }
        auto current = slot.acquire();
        if (current is null || !enabled) {
            return false;
        }
        current.process(left, right, stereo);
        return true;
    }
}
unittest {
    float[513] ir;
    float[1024] input;
    float[1024] left;
    float[1024] right;
    double energy = 0;
    foreach (i, ref x; ir) {
        x = cast(float)(cast(int)(i % 17) - 8) / 100;
        energy += cast(double) x * x;
    }
    foreach (i, ref x; input) {
        x = cast(float)(cast(int)(i % 31) - 15) / 32;
    }
    left = input;
    right = input;
    Convolver c;
    c.prepare(ir[], 48000, 48000);
    // Non-power-of-two host blocks straddle the 64-sample convolution partitions.
    for (size_t start = 0; start < input.length; start += 37) {
        const end = min(input.length, start + 37);
        c.process(left[start .. end], right[start .. end], true);
    }
    const scale = cast(float)(1 / sqrt(energy));
    foreach (i; 0 .. input.length) {
        float reference = 0;
        foreach (k; 0 .. min(i + 1, ir.length)) {
            reference += ir[k] * scale * input[i - k];
        }
        assert(abs(reference - left[i]) < 2e-5f);
        assert(left[i] == right[i]);
    }
}
