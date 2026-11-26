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
    private float[scratchSamples] decimated = 0;
    private float[scratchSamples] nsdf = 0;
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
        atomicStore(lastPitch, detect(snapshot[], snapshotRate, decimated[], nsdf[]));
        return true;
    }
}

/// The notes looked for: from a 5-string bass's low B (30.87 Hz; drop A, 27.5, included) up.
/// Until 2026-11-26 the floor was 50 Hz, and the bass's B and E showed no note (the C++'s
/// TunerProcessor had the same and was fixed the same day).
private enum lowestHz = 25.0f;
private enum highestHz = 1400.0f; /// ditto

/// Above about 44.1/48 kHz the snapshot is averaged down to it first (in groups of
/// `decimation` samples: plenty of anti-aliasing for a tuner), so the work doesn't grow with
/// the rate.
private enum detectionRateHz = 44_100.0f;

/// The window the lags are compared over: at least one period of the lowest note.
private enum shortestWindow = 1024;

/// The snapshot: the window plus the longest lag at any rate the engine takes (at 384 kHz,
/// decimated by 8, 30 736 samples). The scratch: the same after decimation, at its largest
/// just under 88.2 kHz, where there is none yet (about 7 020).
private enum snapshotSamples = 32_768;
private enum scratchSamples = 8192;

/// Under this RMS the snapshot is silence.
private enum silenceRms = 5e-4;

/// A lobe counts if it reaches this correlation; the first lobe within keyPeakRatio of the
/// strongest is the period (not one of its multiples).
private enum minimumCorrelation = 0.4f;
private enum keyPeakRatio = 0.8f; /// ditto
private enum maximumLobes = 64;

/// The pitch of `samples` (snapshotSamples long, oldest first) at `sampleRate`, in Hz; 0 if
/// none. `decimated` and `nsdf` are scratch, scratchSamples long.
float detect(const(float)[] samples, float sampleRate, float[] decimated, float[] nsdf)
    @safe nothrow @nogc
in (samples.length == snapshotSamples && decimated.length >= scratchSamples
    && nsdf.length >= scratchSamples) {
    const decimation = max(size_t(1), cast(size_t)(sampleRate / detectionRateHz + 0.01f));
    const rate = sampleRate / decimation;
    const shortestLag = max(size_t(2), cast(size_t)(rate / highestHz));
    const longestLag = cast(size_t)(rate / lowestHz);
    const window = max(size_t(shortestWindow), longestLag);
    const needed = window + longestLag + 2;
    if (longestLag <= shortestLag || needed * decimation > samples.length
        || needed > decimated.length) {
        return 0;
    }

    // The most recent `needed` groups, each averaged.
    const start = samples.length - needed * decimation;
    foreach (i; 0 .. needed) {
        float sum = 0;
        foreach (k; 0 .. decimation) {
            sum += samples[start + i * decimation + k];
        }
        decimated[i] = sum / decimation;
    }
    const recent = decimated[0 .. needed];

    double energy = 0;
    foreach (sample; recent) {
        energy += sample * sample;
    }
    if (sqrt(energy / recent.length) < silenceRms) {
        return 0;
    }
    normalizedDifference(recent, window, nsdf[0 .. longestLag + 2]);
    const lag = keyLag(nsdf, shortestLag, longestLag);
    if (lag == 0) {
        return 0;
    }
    // A parabola through the lobe's top and its neighbours places it between samples.
    const before = nsdf[lag - 1];
    const after = nsdf[lag + 1];
    const curvature = 2 * (2 * nsdf[lag] - before - after);
    const offset = abs(curvature) > 1e-6f ? clamp((after - before) / curvature, -1.0f, 1.0f) : 0;
    return rate / (cast(float) lag + offset);
}

/// McLeod's normalized square difference of the first `window` samples against themselves at
/// each lag of `nsdf` (1 at lag 0, near 1 at the period). The lagged window's energy is a
/// running sum: one sample leaves it, one enters.
private void normalizedDifference(const(float)[] samples, size_t window, float[] nsdf)
    @safe nothrow @nogc
in (samples.length >= window + nsdf.length - 1) {
    double windowEnergy = 0;
    foreach (sample; samples[0 .. window]) {
        windowEnergy += sample * sample;
    }
    nsdf[0] = 1;
    double laggedEnergy = windowEnergy;
    foreach (lag; 1 .. nsdf.length) {
        const double leaving = samples[lag - 1];
        const double entering = samples[lag - 1 + window];
        laggedEnergy += entering * entering - leaving * leaving;
        double correlation = 0;
        foreach (i; 0 .. window) {
            correlation += samples[i] * samples[i + lag];
        }
        const energy = windowEnergy + max(0.0, laggedEnergy);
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
    // A 5-string bass's low B and E (under the old 50 Hz floor) and a guitar's A, each with
    // harmonics over the fundamental like a string, at 48 and 96 kHz: within a cent. Silence:
    // none.
    import std.math : PI, log2, sin;
    static float[snapshotSamples] samples;
    static float[scratchSamples] decimated;
    static float[scratchSamples] scratch;
    static immutable float[2][5] cases = [
        [48_000, 30.868], [48_000, 41.203], [48_000, 110], [96_000, 30.868], [96_000, 110],
    ];
    foreach (c; cases) {
        foreach (i, ref x; samples) {
            const phase = 2 * PI * c[1] * i / c[0];
            x = cast(float)(0.15 * sin(phase) + 0.12 * sin(2 * phase) + 0.08 * sin(3 * phase));
        }
        const found = detect(samples[], c[0], decimated[], scratch[]);
        assert(found > 0 && abs(1200 * log2(found / c[1])) < 1);
    }
    samples[] = 0;
    assert(detect(samples[], 48_000, decimated[], scratch[]) == 0);
}
