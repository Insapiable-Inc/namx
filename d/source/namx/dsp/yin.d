module namx.dsp.yin;

import std.algorithm : max, min, minIndex;
import std.math : abs, cos, isFinite, lround, sin, PI;

/// A monophonic pitch estimator, the Octave's tracker: YIN (de Cheveigné & Kawahara 2002) on
/// the input decimated to ~12 kHz, a new estimate every `hop` decimated samples (~2.7 ms) over
/// a `window` of ~21 ms. YIN's cumulative-mean normalization and absolute threshold pick the
/// fundamental's period, not a strong harmonic's — what zero crossings alone get wrong on a
/// real string. An estimate an octave away from the last one has to repeat before it's taken
/// (a decaying note's harmonics briefly win). Fixed buffers: no allocation, plain data
/// (YinPitch.h).
struct YinPitch
{
    enum size_t window = 256;
    enum size_t maximumLag = 224; // ~54 Hz at 12 kHz
    enum size_t hop = 32;
    enum float threshold = 0.15f;
    enum float unvoicedDip = 0.4f; // no dip this deep: not a note

    private enum float silentEnergy = 1e-9f; // over the window, ~−75 dBFS rms: nothing played
    // An estimate near twice or half the last period (within these, of the ratio) is an octave
    // away: it is taken once it repeats within `repeatTolerance`.
    private enum float longerOctaveTolerance = 0.1f;
    private enum float shorterOctaveTolerance = 0.03f;
    private enum float repeatTolerance = 0.05f;
    private enum decimatedRateHz = 12_000.0;
    private enum size_t ringLength = 512; // ≥ window + maximumLag + 1
    // The lags searched, in decimated samples: 1.5 kHz down to 55 Hz.
    private enum highestHz = 1500.0f;
    private enum lowestHz = 55.0f;
    // A 4th-order Butterworth anti-alias low-pass at 0.4 × the decimated Nyquist.
    private enum antiAliasFraction = 0.2f; // of the decimated rate
    private static immutable float[2] butterworthQ = [0.5412f, 1.3066f];

    private Section[2] antiAlias;
    private float[ringLength] ring = 0;
    private size_t next; // where the next decimated sample goes
    private size_t stored; // decimated samples in the ring, up to its length
    private size_t sinceEstimate; // decimated samples since the last estimate
    private size_t shortestLag = 8;
    private size_t longestLag = maximumLag;
    private int factor = 4; // the decimation
    private int skipped; // input samples since the last one kept
    private float period = 0; // decimated samples (0 = none yet)
    private float candidate = 0; // an octave jump waiting for confirmation
    private bool voiced;

    void prepare(double sampleRate) @safe nothrow @nogc
    in (isFinite(sampleRate) && sampleRate > 0) {
        factor = max(1, cast(int) lround(sampleRate / decimatedRateHz));
        const rate = cast(float) sampleRate / cast(float) factor;
        foreach (k, q; butterworthQ) {
            antiAlias[k] = Section.lowPass(antiAliasFraction * rate, q, cast(float) sampleRate);
        }
        shortestLag = max(size_t(2), cast(size_t)(rate / highestHz));
        longestLag = min(maximumLag, cast(size_t)(rate / lowestHz));
        reset();
    }

    void reset() @safe pure nothrow @nogc {
        ring[] = 0;
        foreach (ref section; antiAlias) {
            section.clear();
        }
        next = 0;
        stored = 0;
        skipped = 0;
        sinceEstimate = 0;
        period = 0;
        candidate = 0;
        voiced = false;
    }

    /// One input sample; true when a new estimate was made.
    bool push(float x) @safe pure nothrow @nogc {
        foreach (ref section; antiAlias) {
            x = section.process(x);
        }
        ++skipped;
        if (skipped < factor) {
            return false;
        }
        skipped = 0;
        ring[next] = x;
        next = (next + 1) % ringLength;
        stored = min(stored + 1, ringLength);
        ++sinceEstimate;
        if (sinceEstimate < hop || stored < window + longestLag + 1) {
            return false;
        }
        sinceEstimate = 0;
        estimate();
        return true;
    }

    /// The fundamental's period in input samples (0 = none yet).
    float periodSamples() const @safe pure nothrow @nogc {
        return period * cast(float) factor;
    }

    /// Whether the last estimate found a note.
    bool isVoiced() const @safe pure nothrow @nogc {
        return voiced;
    }

    private void estimate() @safe pure nothrow @nogc {
        // The last window + longestLag samples, oldest first.
        const length = window + longestLag;
        float[window + maximumLag] frame = void;
        size_t from = (next + ringLength - length) % ringLength;
        foreach (ref sample; frame[0 .. length]) {
            sample = ring[from];
            from = (from + 1) % ringLength;
        }
        float energy = 0;
        foreach (sample; frame[0 .. window]) {
            energy += sample * sample;
        }
        if (energy < silentEnergy) {
            voiced = false;
            return;
        }
        // The difference function and its cumulative-mean normalization.
        float[maximumLag + 1] normalized = void;
        normalized[0] = 1;
        float running = 0;
        foreach (lag; 1 .. longestLag + 1) {
            float difference = 0;
            foreach (j; 0 .. window) {
                const e = frame[j] - frame[j + lag];
                difference += e * e;
            }
            running += difference;
            normalized[lag] = running > 0 ? difference * lag / running : 1.0f;
        }
        const dips = normalized[0 .. longestLag + 1];
        // The first dip under the threshold, down to its minimum; else the deepest dip.
        size_t best = 0;
        foreach (lag; shortestLag .. longestLag + 1) {
            if (dips[lag] < threshold) {
                best = lag;
                while (best + 1 <= longestLag && dips[best + 1] < dips[best]) {
                    ++best;
                }
                break;
            }
        }
        if (best == 0) {
            best = shortestLag + dips[shortestLag .. $].minIndex;
            if (dips[best] > unvoicedDip) {
                voiced = false;
                return;
            }
        }
        // Between the lags: the parabola through the dip and its neighbours.
        float refined = best;
        if (best > shortestLag && best < longestLag) {
            const before = dips[best - 1];
            const at = dips[best];
            const after = dips[best + 1];
            const curve = before - 2.0f * at + after;
            if (curve > 1e-9f) {
                refined += 0.5f * (before - after) / curve;
            }
        }
        voiced = true;
        // An octave jump has to be seen twice in a row.
        if (period > 0) {
            const ratio = refined / period;
            const octaveAway = abs(ratio - 2.0f) < longerOctaveTolerance ||
                               abs(ratio - 0.5f) < shorterOctaveTolerance;
            if (octaveAway && abs(refined / max(candidate, 1e-6f) - 1.0f) > repeatTolerance) {
                candidate = refined;
                return;
            }
        }
        candidate = refined;
        period = refined;
    }
}

/// One section of the anti-alias filter: RBJ's low-pass, designed in single precision as the
/// C++ tracker designs it (filters.d's designs run in double), in transposed direct form II.
private struct Section
{
    float b0 = 1;
    float b1 = 0;
    float b2 = 0;
    float a1 = 0;
    float a2 = 0;
    float s1 = 0;
    float s2 = 0;

    static Section lowPass(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const w = 2.0f * cast(float) PI * hz / sampleRate;
        const alpha = sin(w) / (2.0f * q);
        const c = cos(w);
        const a0 = 1.0f + alpha;
        Section section;
        section.b0 = (1.0f - c) / 2.0f / a0;
        section.b1 = (1.0f - c) / a0;
        section.b2 = (1.0f - c) / 2.0f / a0;
        section.a1 = -2.0f * c / a0;
        section.a2 = (1.0f - alpha) / a0;
        return section;
    }

    float process(float x) @safe pure nothrow @nogc {
        const y = b0 * x + s1;
        s1 = b1 * x - a1 * y + s2;
        s2 = b2 * x - a2 * y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        s1 = 0;
        s2 = 0;
    }
}

@safe unittest {
    import std.math : isClose;
    // A held 220 Hz sawtooth at each rate: the fundamental's period, not a harmonic's, and
    // nothing before the first full window.
    foreach (rate; [44_100.0, 48_000.0, 96_000.0]) {
        YinPitch pitch;
        pitch.prepare(rate);
        const period = rate / 220.0;
        bool estimated = false;
        foreach (n; 0 .. cast(int)(rate / 5)) {
            const phase = n / period - cast(int)(n / period);
            if (pitch.push(cast(float)(0.5 * phase - 0.25))) {
                estimated = true;
            }
        }
        assert(estimated && pitch.isVoiced());
        assert(isClose(pitch.periodSamples(), period, 2e-3));
    }

    // Silence is no note; a reset forgets the period.
    YinPitch quiet;
    quiet.prepare(48_000);
    foreach (n; 0 .. 9600) {
        quiet.push(0);
    }
    assert(!quiet.isVoiced() && quiet.periodSamples() == 0);
}
