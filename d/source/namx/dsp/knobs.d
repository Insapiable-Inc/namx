module namx.dsp.knobs;

import std.algorithm : clamp;
import std.math : exp, log, pow;

/// A pedal knob read from the positions it was measured at. The fits give a value at a few
/// fractions of the rotation (most at 7:00, 9:00, 12:00, 3:00 and 5:00 — `clockPositions`);
/// in between it is interpolated linearly, or in the logarithm for times and frequencies.

/// 7:00, 9:00, 12:00, 3:00 and 5:00 as fractions of the knob's 300° rotation.
static immutable float[5] clockPositions = [0.0f, 0.2f, 0.5f, 0.8f, 1.0f];

/// The value at `fraction` of the rotation, linear between the measured `positions`
/// (rising fractions), held at the ends.
float knobMap(size_t n)(ref const float[n] positions, ref const float[n] values, float fraction)
    @safe pure nothrow @nogc
if (n >= 2) {
    const x = clamp(fraction, 0.0f, 1.0f);
    size_t i = 0;
    while (i + 2 < n && x > positions[i + 1]) {
        ++i;
    }
    const t = (x - positions[i]) / (positions[i + 1] - positions[i]);
    return values[i] + t * (values[i + 1] - values[i]);
}

/// The same, interpolating the logarithm (times, frequencies): equal travel, equal ratio.
float knobMapLog(size_t n)(ref const float[n] positions, ref const float[n] values,
    float fraction) @safe pure nothrow @nogc
if (n >= 2) {
    float[n] logs = void;
    foreach (i, value; values) {
        logs[i] = log(value);
    }
    return exp(knobMap(positions, logs, fraction));
}

float dbToGain(float db) @safe pure nothrow @nogc {
    return pow(10.0f, db / 20.0f);
}

@safe unittest {
    import std.math : isClose;
    static immutable float[5] rate = [0.25f, 0.375f, 0.858f, 2.515f, 5.934f];
    assert(knobMap(clockPositions, rate, 0.0f) == 0.25f);
    assert(knobMap(clockPositions, rate, 2.0f) == 5.934f);
    assert(isClose(knobMap(clockPositions, rate, 0.35f), (0.375f + 0.858f) / 2));
    assert(isClose(knobMapLog(clockPositions, rate, 0.5f), 0.858f));
    assert(isClose(dbToGain(-6.0206f), 0.5f, 1e-4));
}
