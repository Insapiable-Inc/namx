/// The output limiter, outside the chain (after the output gain, before the metronome): a
/// stereo-linked look-ahead peak limiter that keeps the output under −0.3 dBFS.
module namx.dsp.limiter;

import namx.dsp.core : maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.math : exp, log10;
import std.algorithm : max, min;
import std.math : abs, isFinite;

/// The look-ahead: the output is this late, and the gain reaches a peak's within it.
private enum double lookaheadSeconds = 0.001;
/// The attack spans this many time constants of the look-ahead, so it has all but arrived when
/// the peak does (e^−5: 0.7 % of the way left).
private enum float attackTimeConstants = 5;
/// The release's time constant.
private enum float releaseSeconds = 0.080f;
/// The meter reads at most 80 dB of reduction.
private enum float meterGainFloor = 1e-4f;

/// Both channels delayed by the look-ahead and scaled by one gain, which falls toward what the
/// loudest sample within the look-ahead needs (an exponential attack over it) and recovers over
/// the release; a final clamp catches what the attack's exponential leaves over the ceiling.
/// `prepare` allocates; `process` and `reset` don't.
struct OutputLimiter
{
    @disable this(this);

    /// −0.3 dBFS.
    enum ceiling = 0.96605f;

    private float[] leftDelay;
    private float[] rightDelay;
    private size_t position; // in the delay lines
    private SlidingMinimum needed; // the gain each sample within the look-ahead needs
    private float gain = 1;
    private float attackStep = 0; // per sample, toward a lower gain
    private float releaseFactor = 0; // per sample, of the way still to recover
    private float reduction = 0; // the most since the meter read it, in dB
    private double rate = 0;
    private bool wasEnabled;

    void prepare(double sampleRate) @safe nothrow
    in (isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
        sampleRate <= maximumSampleRateHz) {
        rate = sampleRate;
        const lookaheadFrames = max(size_t(1), cast(size_t)(sampleRate * lookaheadSeconds));
        leftDelay = new float[lookaheadFrames];
        rightDelay = new float[lookaheadFrames];
        needed.prepare(lookaheadFrames);
        releaseFactor = exp(-1.0f / (releaseSeconds * cast(float) sampleRate));
        attackStep = 1 - exp(-attackTimeConstants / cast(float) lookaheadFrames);
        reset();
    }

    /// How late the output is, in ms (0 while disabled).
    double latencyMs(bool enabled) const @safe nothrow @nogc {
        return enabled && rate > 0 ? leftDelay.length / rate * 1000 : 0;
    }

    void reset() @safe nothrow @nogc {
        leftDelay[] = 0;
        rightDelay[] = 0;
        position = 0;
        needed.reset();
        gain = 1;
        reduction = 0;
    }

    /// The most reduction since the last call, in dB (for the meter).
    float takeReductionDb() @safe nothrow @nogc {
        const value = reduction;
        reduction = 0;
        return value;
    }

    /// The block limited in place if `enabled`; disabled, it's left alone (and the state
    /// cleared, so the next enable doesn't play stale samples).
    void process(float[] left, float[] right, bool enabled) @safe nothrow @nogc
    in (left.length == right.length && rate > 0) {
        if (!enabled) {
            if (wasEnabled) {
                reset();
            }
            wasEnabled = false;
            return;
        }
        wasEnabled = true;
        float smallestGain = 1;
        foreach (i; 0 .. left.length) {
            const peak = max(abs(left[i]), abs(right[i]));
            const delayedLeft = leftDelay[position];
            const delayedRight = rightDelay[position];
            leftDelay[position] = left[i];
            rightDelay[position] = right[i];
            position = (position + 1) % leftDelay.length;
            const target = needed.push(peak > ceiling ? ceiling / peak : 1);
            gain = target < gain ? gain + attackStep * (target - gain)
                                 : target + releaseFactor * (gain - target);
            const applied =
                min(gain, ceiling / max(abs(delayedLeft), abs(delayedRight), ceiling));
            left[i] = delayedLeft * applied;
            right[i] = delayedRight * applied;
            smallestGain = min(smallestGain, applied);
        }
        reduction = max(reduction, -20 * log10(max(smallestGain, meterGainFloor)));
    }
}

/// The smallest of the last `window` values pushed: a monotonic queue, where a value waits only
/// while nothing smaller has come after it (amortized constant time per push). `prepare`
/// allocates; nothing else does.
private struct SlidingMinimum
{
    private struct Entry
    {
        float value = 1;
        ulong index; // when it was pushed
    }

    private Entry[] ring; // the queue, `count` entries from `head`, rising
    private size_t head;
    private size_t count;
    private ulong pushed;
    private size_t window;

    void prepare(size_t length) @safe nothrow
    in (length > 0) {
        window = length;
        ring = new Entry[length + 1];
        reset();
    }

    void reset() @safe nothrow @nogc {
        head = count = 0;
        pushed = 0;
    }

    /// Adds `value`; returns the smallest of the last `window` values, `value` among them.
    float push(float value) @safe nothrow @nogc {
        while (count && ring[(head + count - 1) % ring.length].value >= value) {
            --count; // never the minimum again: `value` is smaller and stays longer
        }
        ring[(head + count) % ring.length] = Entry(value, pushed);
        ++count;
        if (pushed >= window && ring[head].index <= pushed - window) {
            head = (head + 1) % ring.length; // left the window
            --count;
        }
        ++pushed;
        return ring[head].value;
    }
}

@safe unittest {
    SlidingMinimum minimum;
    minimum.prepare(3);
    float[] seen;
    foreach (value; [5.0f, 3, 4, 6, 7, 8, 1, 2]) {
        seen ~= minimum.push(value);
    }
    assert(seen == [5.0f, 3, 3, 3, 4, 6, 1, 1]);
}
