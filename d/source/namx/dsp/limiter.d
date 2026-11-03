module namx.dsp.limiter;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import std.math : abs, exp, log10, isFinite;
import std.algorithm : min, max;

// Lookahead spans five attack time constants before a peak reaches the output.
private enum lookaheadSeconds = 0.001;
private enum releaseSeconds = 0.080f;
private enum attackTimeConstants = 5.0f;
private enum meterGainFloor = 1e-4f; // Clamp meter readings to 80 dB of reduction.

// Stereo-linked 1 ms lookahead; prepare allocates, process/reset do not.
struct OutputLimiter
{
    @disable this(this);
    enum ceiling = 0.96605f;
    private struct Entry
    {
        float gain = 1;
        ulong at = 0;
    }

    private float[] leftDelay;
    private float[] rightDelay;
    private Entry[] queue;
    private size_t queueHead = 0;
    private size_t queueCount = 0;
    private size_t position = 0;
    private ulong sampleIndex = 0;
    private float gain = 1;
    private float release = 0;
    private float attack = 0;
    private float reduction = 0;
    private double rate = 0;
    private bool wasEnabled = false;

    void prepare(double sampleRate) {
        assert(isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
               sampleRate <= maximumSampleRateHz);
        rate = sampleRate;
        const lookaheadFrames = max(size_t(1), cast(size_t)(sampleRate * lookaheadSeconds));
        leftDelay = new float[lookaheadFrames];
        rightDelay = new float[lookaheadFrames];
        queue = new Entry[lookaheadFrames + 1];
        release = exp(-1.0f / (releaseSeconds * cast(float) sampleRate));
        attack = 1 - exp(-attackTimeConstants / cast(float) lookaheadFrames);
        reset();
    }

    double latencyMs(bool enabled) const @safe nothrow @nogc {
        return enabled && rate > 0 ? leftDelay.length / rate * 1000 : 0;
    }

    void reset() @safe nothrow @nogc {
        leftDelay[] = 0;
        rightDelay[] = 0;
        queueHead = queueCount = position = 0;
        sampleIndex = 0;
        gain = 1;
    }

    float takeReductionDb() @safe nothrow @nogc {
        const value = reduction;
        reduction = 0;
        return value;
    }

    void process(float[] left, float[] right, bool enabled) @safe nothrow @nogc {
        assert(left.length == right.length && rate > 0);
        if (!enabled) {
            if (wasEnabled) {
                reset();
            }
            wasEnabled = false;
            return;
        }
        wasEnabled = true;
        float minimumGain = 1;
        foreach (i; 0 .. left.length) {
            const peak = max(abs(left[i]), abs(right[i]));
            const requiredGain = peak > ceiling ? ceiling / peak : 1;
            const delayedLeft = leftDelay[position];
            const delayedRight = rightDelay[position];
            leftDelay[position] = left[i];
            rightDelay[position] = right[i];
            position = (position + 1) % leftDelay.length;
            while (queueCount &&
                   queue[(queueHead + queueCount - 1) % queue.length].gain >= requiredGain) {
                --queueCount;
            }
            queue[(queueHead + queueCount) % queue.length] = Entry(requiredGain, sampleIndex);
            ++queueCount;
            if (sampleIndex >= leftDelay.length &&
                queue[queueHead].at <= sampleIndex - leftDelay.length) {
                queueHead = (queueHead + 1) % queue.length;
                --queueCount;
            }
            ++sampleIndex;
            const target = queue[queueHead].gain;
            gain = target < gain ? gain + attack * (target - gain)
                                 : target + release * (gain - target);
            const appliedGain =
                min(gain, ceiling / max(abs(delayedLeft), abs(delayedRight), ceiling));
            left[i] = delayedLeft * appliedGain;
            right[i] = delayedRight * appliedGain;
            minimumGain = min(minimumGain, appliedGain);
        }
        reduction = max(reduction, -20 * log10(max(minimumGain, meterGainFloor)));
    }
}
