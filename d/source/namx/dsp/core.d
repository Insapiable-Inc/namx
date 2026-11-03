module namx.dsp.core;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import ranges = namx.dsp.constants;
import std.algorithm : clamp;
import std.math : exp, sin, PI, pow, isFinite;

private enum volumeGlideSeconds = 0.010f;
private enum heelAttenuationDb = -60.0f;
private enum silenceFadeTravel =
    0.02f; // Last 2% of pedal travel reaches true silence.
// Standalone DSP. State belongs to the audio thread; parameters are block snapshots.

// Explicit channel semantics; mono output is mirrored to the right slice.
enum Routing
{
    mono,
    stereo,
    autoPan
}

// Caller-owned storage makes lifetime and allocation policy explicit.
struct DelayLine
{
    private float[] samples;
    private size_t next;
    @disable this(this);

    this(float[] storage) @safe nothrow @nogc {
        assert(storage.length >= 2);
        samples = storage;
        clear();
    }

    void copyFrom(ref const DelayLine other) @safe nothrow @nogc {
        assert(samples.length == other.samples.length);
        samples[] = other.samples[];
        next = other.next;
    }

    void clear() @safe nothrow @nogc {
        samples[] = 0;
        next = 0;
    }

    size_t length() const @safe nothrow @nogc {
        return samples.length;
    }

    void push(float sample) @safe nothrow @nogc {
        assert(samples.length >= 2);
        samples[next] = sample;
        next = (next + 1) % samples.length;
    }

    float oldest() const @safe nothrow @nogc {
        assert(samples.length >= 2);
        return samples[next];
    }

    float at(size_t delay) const @safe nothrow @nogc {
        assert(delay < samples.length);
        return samples[(next + samples.length - 1 - delay) % samples.length];
    }

    float interpolate(float delay) const @safe nothrow @nogc {
        assert(samples.length >= 2 && isFinite(delay));
        delay = clamp(delay, 0.0f, cast(float)(samples.length - 2));
        auto whole = cast(size_t) delay;
        return at(whole) + (at(whole + 1) - at(whole)) * (delay - whole);
    }
}

struct VolumeParameters
{
    bool enabled = false;
    float position = cast(float) ranges.volume_pos.initial;
    float midpointDb = cast(float) ranges.volume_mid.initial;

    float targetGain() const @safe nothrow @nogc {
        assert(isFinite(position) && isFinite(midpointDb));
        const travel = clamp(position, 0.0f, 100.0f) / 100;
        const mid = clamp(midpointDb, -40.0f, 0.0f);
        if (travel == 0) {
            return 0;
        }
        const db = travel < 0.5f ? heelAttenuationDb + (mid - heelAttenuationDb) * (travel / 0.5f)
                                 : mid - mid * ((travel - 0.5f) / 0.5f);
        return pow(10.0f, db / 20) * (travel < silenceFadeTravel ? travel / silenceFadeTravel : 1);
    }
}

struct Volume
{
    private float gain = 1;
    private float smoothing = 0;

    void prepare(double sampleRate) @safe nothrow @nogc {
        assert(isFinite(sampleRate) && sampleRate > 0);
        smoothing = 1 - exp(-1.0f / (volumeGlideSeconds * cast(float) sampleRate));
    }

    void reset(VolumeParameters parameters) @safe nothrow @nogc {
        gain = parameters.targetGain();
    }

    void process(float[] left, float[] right, bool stereo, VolumeParameters parameters)
        @safe nothrow @nogc {
        assert(left.length == right.length && smoothing > 0);
        if (!parameters.enabled) {
            return;
        }
        const target = parameters.targetGain();
        foreach (i, ref sample; left) {
            gain += smoothing * (target - gain);
            sample *= gain;
            if (stereo) {
                right[i] *= gain;
            } else {
                right[i] = sample;
            }
        }
    }
}

struct TremoloParameters
{
    bool enabled = false;
    float rateHz = cast(float) ranges.tremolo_rate.initial;
    float depthPercent = cast(float) ranges.tremolo_depth.initial;
}

struct Tremolo
{
    private float phase = 0;
    private float sampleRate = 0;

    void prepare(double rate) @safe nothrow @nogc {
        assert(isFinite(rate) && rate > 0);
        sampleRate = cast(float) rate;
        reset();
    }

    void reset() @safe nothrow @nogc {
        phase = 0;
    }

    void process(float[] left, float[] right, Routing routing, TremoloParameters parameters)
        @safe nothrow @nogc {
        assert(left.length == right.length && sampleRate > 0);
        if (!parameters.enabled) {
            return;
        }
        assert(isFinite(parameters.rateHz) && parameters.rateHz >= 0 &&
               parameters.rateHz < sampleRate);
        assert(isFinite(parameters.depthPercent));
        const step = parameters.rateHz / sampleRate;
        const depth = clamp(parameters.depthPercent, 0.0f, 100.0f) / 100;
        foreach (i, ref sample; left) {
            const lfo = sin(2.0f * cast(float) PI * phase);
            const gain = 1 - depth * (1 - lfo) * 0.5f;
            const dry = sample;
            sample *= gain;
            final switch (routing) {
                case Routing.mono:
                    right[i] = sample;
                    break;
                case Routing.stereo:
                    right[i] *= gain;
                    break;
                case Routing.autoPan:
                    right[i] =
                        dry *
                        (1 - depth * (1 - sin(2.0f * cast(float) PI * (phase + 0.5f))) * 0.5f);
                    break;
            }
            phase += step;
            if (phase >= 1) {
                phase -= 1;
            }
        }
    }
}

unittest {
    float[4] storage;
    auto line = DelayLine(storage[]);
    foreach (i; 1 .. 7) {
        line.push(cast(float) i);
    }
    assert(line.at(0) == 6 && line.oldest() == 3);
    assert(line.interpolate(0.5f) == 5.5f);
    assert(line.interpolate(-1) == 6);
    line.clear();
    assert(line.at(0) == 0);
}

unittest {
    import std.math : isClose;
    VolumeParameters parameters;
    parameters.position = 50;
    assert(isClose(parameters.targetGain(), pow(10.0f, -12.0f / 20)));
    parameters.enabled = true;
    parameters.position = 0;
    Volume v;
    v.prepare(48000);
    v.reset(parameters);
    float[8] l = 1;
    float[8] r = 2;
    v.process(l[], r[], false, parameters);
    assert(l == r && l[0] == 0);
}

unittest {
    import std.math : isClose;
    Tremolo a;
    Tremolo b;
    a.prepare(48000);
    b.prepare(48000);
    TremoloParameters parameters;
    parameters.enabled = true;
    float[512] l = 1;
    float[512] r = 0;
    float[512] split = 1;
    float[512] other = 0;
    a.process(l[], r[], Routing.autoPan, parameters);
    b.process(split[0 .. 137], other[0 .. 137], Routing.autoPan, parameters);
    b.process(split[137 .. $], other[137 .. $], Routing.autoPan, parameters);
    assert(l == split && r == other);
    foreach (i; 0 .. l.length) {
        assert(isClose(l[i] + r[i], 1.5f));
    }
    parameters.enabled = false;
    a.process(l[], r[], Routing.mono, parameters);
    assert(l == split && r == other);
}
