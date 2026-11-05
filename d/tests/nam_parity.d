/// The D NAM models against the C++ core's (through the NAM bridge), on the same audio.
///
///     nam_parity                  the core's example models
///     nam_parity file.nam …       those files
///     --rate R                    only at engine rate R (default: each model's own rate, then
///                                 44.1 kHz, which runs the resamplers on both sides)
///
/// Each model renders a deterministic guitar-like signal (plucked harmonic notes at several
/// levels, chords, silence) in blocks of uneven sizes, both ways, at the model's own rate. The
/// paths can't agree to the bit — Eigen sums its matrix products in its own blocked order, with
/// FMA — so the largest difference is reported against the output's peak and checked against a
/// tolerance. A model the D port doesn't read yet is listed as skipped.
module nam_parity;

import namx.interop.nam : ModelPair, Status;
import namx.nam.file : NamError;
import namx.nam.model : Model, read;
import namx.nam.resampler : playing;
import std.format : format;
import std.getopt : getopt;
import std.algorithm : max, min;
import std.math : PI, abs, exp, isFinite, sin;
import std.path : baseName, buildPath, dirName;
import std.stdio : writefln;

/// The largest difference allowed, relative to the output's peak. The paths sum their matrix
/// products in different orders, and a high-gain model amplifies the last-bit differences: in
/// the most sensitive model checked (a GP1000 into a GPDist, 2026-11-04), reversing the order
/// of the D port's own sums moved its output by 7.3e-5 of peak, and the C++ was 9.4e-5 away. A
/// real error (a weight out of order, a missed bias) is orders of magnitude above this.
enum relativeTolerance = 5e-4;

/// The blocks the signal is cut into, in turn (the largest is the prepared size).
static immutable size_t[] blockSizes = [64, 512, 7, 300, 128, 1, 511, 256, 33];
enum maximumFrames = 512;

int main(string[] arguments) {
    double onlyRate = 0;
    getopt(arguments, "rate", &onlyRate);
    auto paths = arguments[1 .. $];
    if (paths.length == 0) {
        const examples = buildPath(dirName(__FILE_FULL_PATH__), "..", "..", "external",
                                   "NeuralAmpModelerCore", "example_models");
        foreach (name; ["wavenet.nam", "wavenet_a1_standard.nam", "A2.nam",
                        "slimmable_container.nam", "lstm.nam", "slimmable_wavenet.nam",
                        "wavenet_condition_dsp.nam", "wavenet_a2_feature_test.nam"]) {
            paths ~= buildPath(examples, name);
        }
    }
    size_t failures = 0;
    size_t skipped = 0;
    size_t runs = 0;
    foreach (path; paths) {
        foreach (rate; onlyRate > 0 ? [onlyRate] : [0.0, 44_100.0]) {
            const verdict = compare(path, rate);
            failures += verdict == Verdict.failed;
            skipped += verdict == Verdict.skipped;
            ++runs;
        }
    }
    writefln("%d run(s), %d failed, %d skipped", runs, failures, skipped);
    return failures > 0;
}

enum Verdict
{
    passed,
    failed,
    skipped,
}

/// One model at the engine rate `rate` (0: its own).
Verdict compare(string path, double rate) {
    Model model;
    try {
        model = read(path);
    } catch (NamError error) {
        writefln("%-56s skipped: %s", baseName(path)[0 .. min($, 56)], error.msg);
        return Verdict.skipped;
    }
    if (rate == 0) {
        rate = model.sampleRate;
    }
    const name = format("%s @%g", baseName(path)[0 .. min($, 48)], rate);
    model = playing(model, rate);
    model.prepare(maximumFrames);

    ModelPair reference;
    char[512] error = 0;
    if (reference.load(path, rate, maximumFrames, error[]) != Status.ok) {
        writefln("%-56s the C++ core refused it: %s", name[0 .. min($, 56)], error.ptr);
        return Verdict.failed;
    }
    scope (exit) {
        reference.dispose();
    }

    const signal = stimulus(rate);
    auto ours = new float[signal.length];
    auto theirs = new float[signal.length];
    auto scratch = new float[maximumFrames];
    size_t at = 0;
    for (size_t turn = 0; at < signal.length; ++turn) {
        const end = min(signal.length, at + blockSizes[turn % blockSizes.length]);
        model.process(signal[at .. end], ours[at .. end]);
        scratch[0 .. end - at] = signal[at .. end]; // the core may write to its input
        reference.process(scratch[0 .. end - at], theirs[at .. end]);
        at = end;
    }

    float peak = 0;
    float largest = 0;
    size_t where = 0;
    foreach (i; 0 .. signal.length) {
        if (!isFinite(ours[i]) || !isFinite(theirs[i])) {
            writefln("%-56s not finite at %d (ours %s, theirs %s)  FAILED", name[0 .. min($, 56)], i,
                     ours[i], theirs[i]);
            return Verdict.failed;
        }
        peak = max(peak, abs(theirs[i]));
        const difference = abs(ours[i] - theirs[i]);
        if (difference > largest) {
            largest = difference;
            where = i;
        }
    }
    const relative = peak > 0 ? largest / peak : largest;
    const passed = relative <= relativeTolerance;
    writefln("%-56s %.2e of peak %.3f (at %d)%s", name[0 .. min($, 56)], relative, peak, where,
             passed ? "" : "  FAILED");
    return passed ? Verdict.passed : Verdict.failed;
}

/// Two seconds: plucked notes (decaying harmonics) from soft to hard, a chord, silence, a hard
/// low note.
float[] stimulus(double rate) {
    const length = cast(size_t)(2 * rate);
    auto signal = new float[length];
    signal[] = 0; // new floats are NaN
    static immutable double[4] notesHz = [82.41, 146.83, 220.0, 329.63];
    static immutable double[4] levels = [0.05, 0.2, 0.5, 0.9];
    const noteLength = length / 8;
    foreach (n; 0 .. 4) {
        pluck(signal[n * noteLength .. (n + 1) * noteLength], rate, notesHz[n], levels[n]);
    }
    foreach (hz; notesHz) {
        pluck(signal[4 * noteLength .. 6 * noteLength], rate, hz, 0.3);
    }
    pluck(signal[7 * noteLength .. $], rate, 61.74, 1.0); // after a stretch of silence
    return signal;
}

void pluck(float[] samples, double rate, double hz, double level) {
    foreach (i, ref sample; samples) {
        const t = i / rate;
        double value = 0;
        foreach (h; 1 .. 9) {
            value += sin(2 * PI * hz * h * t) * exp(-t * (2.0 + h)) / h;
        }
        sample += cast(float)(level * value);
    }
}
