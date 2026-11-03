module namx.dsp.volume;

import namx.dsp.core : Routing, dbToGain;
import ranges = namx.dsp.constants;
import std.algorithm : clamp;
import std.math : exp, isFinite;

/// The Volume pedal, first in the effects loop (VolumeProcessor.*): the gain follows the
/// pedal's travel in dB along two straight lines — from `heelDb` at the heel to the Mid-point
/// halfway, then to unity at the toe — and fades to true silence over the last 2 % of the
/// travel. It glides (~10 ms), so a sweep never zippers. No stereo output: a stereo input takes
/// the same gain on both sides.
struct VolumeParameters
{
    bool enabled = false;
    float position = cast(float) ranges.volumePosition.initial; // 0–100 %: heel to toe
    float midpointDb = cast(float) ranges.volumeMidpoint.initial; // the gain halfway

    /// The gain at this position.
    float targetGain() const @safe nothrow @nogc
    in (isFinite(position) && isFinite(midpointDb)) {
        const travel = clamp(position, cast(float) ranges.volumePosition.minimum,
                             cast(float) ranges.volumePosition.maximum) / 100;
        if (travel == 0) {
            return 0;
        }
        const mid = clamp(midpointDb, cast(float) ranges.volumeMidpoint.minimum,
                          cast(float) ranges.volumeMidpoint.maximum);
        const db = travel < 0.5f ? heelDb + (mid - heelDb) * (travel / 0.5f)
                                 : mid - mid * ((travel - 0.5f) / 0.5f);
        return dbToGain(db) * (travel < silenceTravel ? travel / silenceTravel : 1);
    }
}

/// The gain at the heel, before the last stretch fades it out.
private enum float heelDb = -60.0f;

/// The last stretch of travel (as a fraction), over which the gain fades to silence.
private enum float silenceTravel = 0.02f;

/// The gain glides to a new position over about this long.
private enum float glideSeconds = 0.010f;

struct Volume
{
    private float gain = 1;
    private float glide = 0; // the one-pole's step per sample
    private bool settled = false; // false after a reset: the next block starts at its target

    void prepare(double sampleRate) @safe nothrow @nogc
    in (isFinite(sampleRate) && sampleRate > 0) {
        glide = 1 - exp(-1.0f / (glideSeconds * cast(float) sampleRate));
        reset();
    }

    /// The gain starts at the next block's target, as the C++ reset() snaps it to the current
    /// one.
    void reset() @safe nothrow @nogc {
        settled = false;
    }

    void process(float[] left, float[] right, Routing routing, in VolumeParameters parameters)
        @safe nothrow @nogc
    in (left.length == right.length && glide > 0) {
        if (!parameters.enabled) {
            return;
        }
        const target = parameters.targetGain();
        if (!settled) {
            gain = target;
            settled = true;
        }
        const stereo = routing == Routing.stereo;
        foreach (i, ref sample; left) {
            gain += glide * (target - gain);
            sample *= gain;
            if (stereo) {
                right[i] *= gain;
            } else {
                right[i] = sample;
            }
        }
    }
}

@safe unittest {
    import std.math : isClose;
    VolumeParameters parameters = {enabled: true, position: 50};
    assert(isClose(parameters.targetGain(), dbToGain(-12)));
    parameters.position = 0;
    Volume volume;
    volume.prepare(48_000);
    float[8] left = 1;
    float[8] right = 2;
    volume.process(left[], right[], Routing.mono, parameters);
    assert(left == right && left[0] == 0);
}
