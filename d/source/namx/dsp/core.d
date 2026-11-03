module namx.dsp.core;

import ranges = namx.dsp.constants;
import std.algorithm : clamp;
import std.math : exp, pow, isFinite;

private enum volumeGlideSeconds = 0.010f;
private enum heelAttenuationDb = -60.0f;
private enum silenceFadeTravel =
    0.02f; // Last 2% of pedal travel reaches true silence.
// Standalone DSP. State belongs to the audio thread; parameters are block snapshots.

/// How a block reaches an effect (the C++ EffectBase::process dispatch):
/// `mono` — mono in, mono out, mirrored to the right slice;
/// `stereo` — a stereo input, the effect run per channel;
/// `expand` — mono in, stereo out (the effect's Stereo switch); an effect without a
/// stereo output treats it as `mono`.
enum Routing
{
    mono,
    stereo,
    expand
}

/// Whether an effect's right-channel state is current (EffectBase::right_fed). Mono blocks
/// advance only the left state; the first stereo block after them has the effect copy the
/// left state over first. Expanded blocks leave the flag alone, as in the C++ engine.
struct RightChannel
{
    private bool fed = true;

    /// Call once per block; true when the right state must take the left's before the block.
    bool needsSync(Routing routing) @safe nothrow @nogc {
        final switch (routing) {
            case Routing.mono:
                fed = false;
                return false;
            case Routing.stereo:
                const stale = !fed;
                fed = true;
                return stale;
            case Routing.expand:
                return false;
        }
    }

    /// Both channels start over together (a reset, a reorder).
    void reset() @safe nothrow @nogc {
        fed = true;
    }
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
    float position = cast(float) ranges.volumePosition.initial;
    float midpointDb = cast(float) ranges.volumeMidpoint.initial;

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
    RightChannel right;
    assert(!right.needsSync(Routing.stereo));
    assert(!right.needsSync(Routing.mono));
    assert(!right.needsSync(Routing.expand));
    assert(right.needsSync(Routing.stereo));
    assert(!right.needsSync(Routing.stereo));
    right.needsSync(Routing.mono);
    right.reset();
    assert(!right.needsSync(Routing.stereo));
}
