module namx.dsp.tuner;

import namx.dsp.core : Routing, maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.effect : Id, StereoOutput;
import std.math : sqrt, abs, log2, pow, round;
import std.algorithm : min, max, clamp;
import core.atomic : atomicLoad, atomicStore, cas;

private enum analysisWindowSamples = 1024;
private enum snapshotSamples = 4096;
private enum minimumPitchHz = 50.0f;
private enum maximumPitchHz = 1400.0f;
private enum silenceRms = 5e-4;
private enum maximumKeyPeaks = 64;
private enum minimumCorrelation = 0.4f;
private enum keyPeakRatio =
    0.8f; // Prefer the first strong lobe over period multiples.
private enum concertA4Hz = 440.0f;
private enum concertA4Midi = 69;
private enum semitonesPerOctave = 12;
private enum centsPerOctave = 1200;

// Fixed mailbox: producer never waits; worker owns a published snapshot until release.
// Keep this object at a stable address. Call analyse from a worker at ~10 Hz.
struct TunerParameters
{
    bool enabled = false;
    /// Silences the output while the tuner runs.
    bool mute = true;
}

@Id("tuner")
final class Tuner
{
    alias Parameters = TunerParameters;
    enum stereoOutput = StereoOutput.none;

    private float[snapshotSamples] ring = 0;
    private float[snapshotSamples] snapshot = 0;
    private float[snapshotSamples] nsdf = 0;
    private size_t position = 0;
    private shared int state = 0; // 0 empty, 1 writer, 2 ready, 3 reader
    private shared float lastPitch = 0;
    private float snapshotRate = 44100;
    private float rate = 44100;

    void prepare(double sr) {
        rate = cast(float) sr;
        reset();
    }

    void reset() nothrow @nogc {
        ring[] = 0;
        position = 0;
    }

    float pitch() const nothrow @nogc {
        return atomicLoad(lastPitch);
    }

    void process(float[] left, float[] right, Routing routing, in TunerParameters parameters)
        nothrow @nogc {
        assert(left.length == right.length);
        const stereo = routing == Routing.stereo;
        if (!parameters.enabled) {
            atomicStore(lastPitch, 0.0f);
            return;
        }
        foreach (i; 0 .. left.length) {
            ring[position] = stereo ? 0.5f * (left[i] + right[i]) : left[i];
            position = (position + 1) % ring.length;
        }
        if (cas(&state, 0, 1)) {
            foreach (i; 0 .. ring.length) {
                snapshot[i] = ring[(position + i) % ring.length];
            }
            snapshotRate = rate;
            atomicStore(state, 2);
        }
        if (parameters.mute) {
            left[] = 0;
            right[] = 0;
        } else if (!stereo) {
            right[] = left[];
        }
    }

    bool analyse() {
        if (!cas(&state, 2, 3)) {
            return false;
        }
        scope(exit) {
            atomicStore(state, 0);
        }
        atomicStore(lastPitch, detect(snapshot[], snapshotRate, nsdf[]));
        return true;
    }
}
// McLeod normalized square difference with first strong positive-lobe selection.
float detect(const(float)[] samples, float rate, float[] nsdf) @safe nothrow @nogc {
    assert(samples.length == snapshotSamples && nsdf.length >= snapshotSamples);
    double energy = 0;
    foreach (sample; samples) {
        energy += sample * sample;
    }
    if (sqrt(energy / samples.length) < silenceRms) {
        return 0;
    }
    const minLag = max(size_t(2), cast(size_t)(rate / maximumPitchHz));
    const maxLag =
        min(cast(size_t)(rate / minimumPitchHz), samples.length - analysisWindowSamples - 1);
    if (maxLag <= minLag) {
        return 0;
    }

    double r0 = 0;
    foreach (i; 0 .. analysisWindowSamples) {
        r0 += samples[i] * samples[i];
    }
    nsdf[] = 0;
    nsdf[0] = 1;
    foreach (lag; 1 .. maxLag + 2) {
        double r = 0;
        double mk = 0;
        foreach (i; 0 .. analysisWindowSamples) {
            r += samples[i] * samples[i + lag];
            mk += samples[i + lag] * samples[i + lag];
        }
        nsdf[lag] = r0 + mk > 1e-12 ? cast(float)(2 * r / (r0 + mk)) : 0;
    }

    size_t lag = 1;
    while (lag <= maxLag && nsdf[lag] > 0) {
        ++lag;
    }
    struct Peak
    {
        size_t lag;
        float value = 0;
    }

    Peak[maximumKeyPeaks] peaks;
    size_t count = 0;
    float best = -1;
    while (lag <= maxLag && count < peaks.length) {
        while (lag <= maxLag && nsdf[lag] <= 0) {
            ++lag;
        }
        if (lag > maxLag) {
            break;
        }
        Peak peak = Peak(lag, nsdf[lag]);
        while (lag <= maxLag && nsdf[lag] > 0) {
            if (nsdf[lag] > peak.value) {
                peak = Peak(lag, nsdf[lag]);
            }
            ++lag;
        }
        if (peak.lag < minLag) {
            continue;
        }
        peaks[count++] = peak;
        best = max(best, peak.value);
    }
    if (!count || best < minimumCorrelation) {
        return 0;
    }
    foreach (peak; peaks[0 .. count]) {
        if (peak.value >= keyPeakRatio * best) {
            const y0 = nsdf[peak.lag - 1];
            const y2 = nsdf[peak.lag + 1];
            const denominator = 2 * (2 * peak.value - y0 - y2);
            const delta =
                abs(denominator) > 1e-6f ? clamp((y2 - y0) / denominator, -1.0f, 1.0f) : 0;
            return rate / (cast(float) peak.lag + delta);
        }
    }
    return 0;
}
int frequencyToMidi(float frequency, float reference = concertA4Hz) @safe nothrow @nogc {
    return frequency <= 0
               ? -1
               : cast(int) round(concertA4Midi + semitonesPerOctave * log2(frequency / reference));
}
string midiName(int note) {
    import std.conv : to;
    if (note < 0 || note > 127) {
        return "--";
    }
    enum names = [ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" ];
    return names[note % 12] ~to!string(note / 12 - 1);
}
float centsOffset(float frequency, float reference = concertA4Hz) @safe nothrow @nogc {
    if (frequency <= 0) {
        return 0;
    }
    const note = frequencyToMidi(frequency, reference);
    const target = reference * pow(2.0f, cast(float)(note - concertA4Midi) / semitonesPerOctave);
    return clamp(centsPerOctave * log2(frequency / target), -50.0f, 50.0f);
}
unittest {
    import std.math : PI, sin;
    float[snapshotSamples] samples;
    float[snapshotSamples] scratch;
    foreach (i, ref x; samples) {
        x = cast(float) sin(2 * PI * 110 * i / 48000);
    }
    assert(abs(detect(samples[], 48000, scratch[]) - 110) < 0.1);
    assert(frequencyToMidi(440) == 69 && midiName(69) == "A4");
}
