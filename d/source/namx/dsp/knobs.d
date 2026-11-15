module namx.dsp.knobs;

import namx.dsp.math : exp, log;
import std.algorithm : clamp;

/// A pedal knob read from the positions it was measured at. The fits give a value at a few
/// fractions of the rotation (most at 7:00, 9:00, 12:00, 3:00 and 5:00 — `clockPositions`);
/// in between it is interpolated linearly, or in the logarithm for times and frequencies.

/// 7:00, 9:00, 12:00, 3:00 and 5:00 as fractions of the knob's 300° rotation.
static immutable float[5] clockPositions = [0.0f, 0.2f, 0.5f, 0.8f, 1.0f];

/// The value at `fraction` of the rotation, linear between the measured `positions`
/// (rising), held at the ends. (Any table of rising positions: a slider's printed marks too.)
T knobMap(T, size_t n)(ref const T[n] positions, ref const T[n] values, T fraction)
    @safe pure nothrow @nogc
if (n >= 2) {
    const x = clamp(fraction, positions[0], positions[n - 1]);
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

/// The other way: the fraction of the rotation where a knob measured at `positions` gives
/// `value` (`values` rising or falling; the value held inside them), linear between the
/// measured points or, with `logarithmic`, in the logarithm.
float knobPosition(bool logarithmic = false, size_t n)(ref const float[n] positions,
    ref const float[n] values, float value) @safe pure nothrow @nogc
if (n >= 2) {
    import std.algorithm : max, min;
    const rising = values[n - 1] > values[0];
    const v = clamp(value, min(values[0], values[n - 1]), max(values[0], values[n - 1]));
    size_t i = 0;
    while (i + 2 < n && (rising ? v > values[i + 1] : v < values[i + 1])) {
        ++i;
    }
    static if (logarithmic) {
        const t = (log(v) - log(values[i])) / (log(values[i + 1]) - log(values[i]));
    } else {
        const t = (v - values[i]) / (values[i + 1] - values[i]);
    }
    return positions[i] + t * (positions[i + 1] - positions[i]);
}

/// y at `x` on a table of rising positive `xs`, interpolated in the logarithm of x (rates,
/// frequencies) and, with `logY`, of y too; x is held at the table's ends.
float logInterpolate(bool logY = false, size_t n)(ref const float[n] xs, ref const float[n] ys,
    float x) @safe pure nothrow @nogc
if (n >= 2) {
    const logX = log(clamp(x, xs[0], xs[n - 1]));
    size_t i = 0;
    while (i + 2 < n && logX > log(xs[i + 1])) {
        ++i;
    }
    const t = (logX - log(xs[i])) / (log(xs[i + 1]) - log(xs[i]));
    static if (logY) {
        return exp(log(ys[i]) + t * (log(ys[i + 1]) - log(ys[i])));
    } else {
        return ys[i] + t * (ys[i + 1] - ys[i]);
    }
}

@safe unittest {
    import std.math : isClose;
    static immutable float[5] rate = [0.25f, 0.375f, 0.858f, 2.515f, 5.934f];
    assert(knobMap(clockPositions, rate, 0.0f) == 0.25f);
    assert(knobMap(clockPositions, rate, 2.0f) == 5.934f);
    assert(isClose(knobMap(clockPositions, rate, 0.35f), (0.375f + 0.858f) / 2));
    assert(isClose(knobMapLog(clockPositions, rate, 0.5f), 0.858f));
    assert(knobPosition(clockPositions, rate, 0.858f) == 0.5f);
    assert(knobPosition!true(clockPositions, rate, 99.0f) == 1.0f);
    static immutable float[5] falling = [14.0f, 9.0f, 2.0f, 0.7f, 0.4f];
    assert(isClose(knobPosition(clockPositions, falling, 11.5f), 0.1f));
}
