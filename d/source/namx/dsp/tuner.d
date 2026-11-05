module namx.dsp.tuner;

import namx.dsp.core : Routing, maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.effect : Id, StereoOutput;
import core.atomic : atomicLoad, atomicStore, cas;
import std.algorithm : clamp, max, min;
import std.math : abs, sqrt;

struct TunerParameters
{
    bool enabled = false;
    /// Silences the output while the tuner runs.
    bool mute = true;
}

/// The Tuner: the audio thread keeps the last `snapshotSamples` of the input; a worker
/// (`analyse`, ~10 Hz) takes a copy and finds its pitch (McLeod's normalized square
/// difference, the first strong lobe). The copy passes through a mailbox, so the audio thread
/// never waits: it hands over a new snapshot only when the worker has taken the last one.
/// Keep it at a stable address (the worker reaches it there).
@Id("tuner")
struct Tuner
{
    @disable this(this);

    alias Parameters = TunerParameters;
    enum stereoOutput = StereoOutput.none;

    /// Where the snapshot is between the two threads.
    private enum Mailbox : int
    {
        empty, // the audio thread may fill it
        filling,
        full, // the worker may take it
        analysing,
    }

    private float[snapshotSamples] ring = 0;
    private float[snapshotSamples] snapshot = 0;
    private float[snapshotSamples] nsdf = 0;
    private size_t position = 0;
    private shared Mailbox mailbox = Mailbox.empty;
    private shared float lastPitch = 0;
    private shared bool running = false; // the tuner was on in the last block
    private float snapshotRate = 0;
    private float sampleRate = 0;

    void prepare(double rate)
    in (rate >= minimumSampleRateHz && rate <= maximumSampleRateHz) {
        sampleRate = cast(float) rate;
        reset();
    }

    void reset() nothrow @nogc {
        ring[] = 0;
        position = 0;
    }

    /// The last pitch found, in Hz (0: none, or the tuner is off).
    float pitch() const nothrow @nogc {
        return atomicLoad(running) ? atomicLoad(lastPitch) : 0;
    }

    void process(float[] left, float[] right, Routing routing, in TunerParameters parameters)
        nothrow @nogc
    in (left.length == right.length && sampleRate > 0) {
        if (!parameters.enabled) {
            atomicStore(running, false);
            return;
        }
        if (!atomicLoad(running)) {
            reset(); // what it heard before it was off is stale
            atomicStore(lastPitch, 0.0f);
            atomicStore(running, true);
        }
        const stereo = routing == Routing.stereo;
        foreach (i; 0 .. left.length) {
            ring[position] = stereo ? 0.5f * (left[i] + right[i]) : left[i];
            position = (position + 1) % ring.length;
        }
        if (cas(&mailbox, Mailbox.empty, Mailbox.filling)) {
            foreach (i; 0 .. ring.length) {
                snapshot[i] = ring[(position + i) % ring.length];
            }
            snapshotRate = sampleRate;
            atomicStore(mailbox, Mailbox.full);
        }
        if (parameters.mute) {
            left[] = 0;
            right[] = 0;
        } else if (!stereo) {
            right[] = left[];
        }
    }

    /// The worker's step: finds the pitch of a waiting snapshot. Returns whether there was one.
    bool analyse() nothrow @nogc {
        if (!cas(&mailbox, Mailbox.full, Mailbox.analysing)) {
            return false;
        }
        scope (exit) {
            atomicStore(mailbox, Mailbox.empty);
        }
        atomicStore(lastPitch, detect(snapshot[], snapshotRate, nsdf[]));
        return true;
    }
}

/// The snapshot, and the window the lags are compared over.
private enum snapshotSamples = 4096;
private enum windowSamples = 1024;

/// The notes looked for.
private enum lowestHz = 50.0f;
private enum highestHz = 1400.0f; /// ditto

/// Under this RMS the snapshot is silence.
private enum silenceRms = 5e-4;

/// A lobe counts if it reaches this correlation; the first lobe within keyPeakRatio of the
/// strongest is the period (not one of its multiples).
private enum minimumCorrelation = 0.4f;
private enum keyPeakRatio = 0.8f; /// ditto
private enum maximumLobes = 64;

/// The pitch of `samples` (snapshotSamples long) at `sampleRate`, in Hz; 0 if none. `nsdf` is
/// scratch of the same length.
float detect(const(float)[] samples, float sampleRate, float[] nsdf) @safe nothrow @nogc
in (samples.length == snapshotSamples && nsdf.length >= snapshotSamples) {
    double energy = 0;
    foreach (sample; samples) {
        energy += sample * sample;
    }
    if (sqrt(energy / samples.length) < silenceRms) {
        return 0;
    }
    const shortestLag = max(size_t(2), cast(size_t)(sampleRate / highestHz));
    const longestLag =
        min(cast(size_t)(sampleRate / lowestHz), samples.length - windowSamples - 1);
    if (longestLag <= shortestLag) {
        return 0;
    }
    normalizedDifference(samples, nsdf[0 .. longestLag + 2]);
    const lag = keyLag(nsdf, shortestLag, longestLag);
    if (lag == 0) {
        return 0;
    }
    // A parabola through the lobe's top and its neighbours places it between samples.
    const before = nsdf[lag - 1];
    const after = nsdf[lag + 1];
    const curvature = 2 * (2 * nsdf[lag] - before - after);
    const offset = abs(curvature) > 1e-6f ? clamp((after - before) / curvature, -1.0f, 1.0f) : 0;
    return sampleRate / (cast(float) lag + offset);
}

/// McLeod's normalized square difference of the window against itself at each lag of `nsdf`
/// (1 at lag 0, near 1 at the period).
private void normalizedDifference(const(float)[] samples, float[] nsdf) @safe nothrow @nogc {
    double windowEnergy = 0;
    foreach (sample; samples[0 .. windowSamples]) {
        windowEnergy += sample * sample;
    }
    nsdf[0] = 1;
    foreach (lag; 1 .. nsdf.length) {
        double correlation = 0;
        double laggedEnergy = 0;
        foreach (i; 0 .. windowSamples) {
            correlation += samples[i] * samples[i + lag];
            laggedEnergy += samples[i + lag] * samples[i + lag];
        }
        const energy = windowEnergy + laggedEnergy;
        nsdf[lag] = energy > 1e-12 ? cast(float)(2 * correlation / energy) : 0;
    }
}

/// The period's lag: the positive lobes after the first zero crossing, the first one within
/// keyPeakRatio of the strongest (0: none strong enough).
private size_t keyLag(const(float)[] nsdf, size_t shortestLag, size_t longestLag)
    @safe nothrow @nogc {
    struct Lobe
    {
        size_t lag;
        float value = 0;
    }

    Lobe[maximumLobes] lobes;
    size_t count = 0;
    float strongest = -1;
    size_t lag = 1;
    while (lag <= longestLag && nsdf[lag] > 0) {
        ++lag;
    }
    while (lag <= longestLag && count < lobes.length) {
        while (lag <= longestLag && nsdf[lag] <= 0) {
            ++lag;
        }
        if (lag > longestLag) {
            break;
        }
        Lobe lobe = Lobe(lag, nsdf[lag]);
        while (lag <= longestLag && nsdf[lag] > 0) {
            if (nsdf[lag] > lobe.value) {
                lobe = Lobe(lag, nsdf[lag]);
            }
            ++lag;
        }
        if (lobe.lag >= shortestLag) {
            lobes[count++] = lobe;
            strongest = max(strongest, lobe.value);
        }
    }
    if (strongest < minimumCorrelation) {
        return 0;
    }
    foreach (lobe; lobes[0 .. count]) {
        if (lobe.value >= keyPeakRatio * strongest) {
            return lobe.lag;
        }
    }
    return 0;
}

@safe unittest {
    import std.math : PI, sin;
    float[snapshotSamples] samples;
    float[snapshotSamples] scratch;
    foreach (i, ref x; samples) {
        x = cast(float) sin(2 * PI * 110 * i / 48_000);
    }
    assert(abs(detect(samples[], 48_000, scratch[]) - 110) < 0.1);
    samples[] = 0;
    assert(detect(samples[], 48_000, scratch[]) == 0);
}
