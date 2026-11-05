/// The D NAM models' speed against the C++ core's, on the same model and blocks.
///
///     nam_bench [--block N] [--seconds S] file.nam …     (default: the core's A1 standard and A2)
///
/// Build it optimized (LDC: -O3 -mcpu=native) to compare with the C++ core as NAM-X builds it.
module nam_bench;

import namx.interop.nam : ModelPair, Status;
import namx.nam.model : Model, read;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.getopt : getopt;
import std.math : PI, sin;
import std.path : baseName, buildPath, dirName;
import std.stdio : writefln;

void main(string[] arguments) {
    size_t block = 256;
    double seconds = 10;
    getopt(arguments, "block", &block, "seconds", &seconds);
    auto paths = arguments[1 .. $];
    if (paths.length == 0) {
        const examples = buildPath(dirName(__FILE_FULL_PATH__), "..", "..", "external",
                                   "NeuralAmpModelerCore", "example_models");
        paths = [buildPath(examples, "wavenet_a1_standard.nam"), buildPath(examples, "A2.nam")];
    }
    writefln("%-48s %10s %10s %8s", "model (block " ~ block.to!string ~ ")", "D", "C++", "D / C++");
    foreach (path; paths) {
        auto model = read(path);
        model.prepare(block);
        const signal = tone(model.sampleRate, seconds, block);
        const ours = time(signal, block, (input, output) { model.process(input, output); });

        ModelPair reference;
        char[512] error = 0;
        if (reference.load(path, model.sampleRate, cast(int) block, error[]) != Status.ok) {
            writefln("%-48s the C++ core refused it: %s", baseName(path), error.ptr);
            continue;
        }
        auto scratch = new float[block];
        const theirs = time(signal, block, (input, output) {
            scratch[] = input[]; // the core may write to its input
            reference.process(scratch, output);
        });
        reference.dispose();
        writefln("%-48s %9.1f%% %9.1f%% %8.2f", baseName(path)[0 .. $ < 48 ? $ : 48],
                 100 * ours / seconds, 100 * theirs / seconds, ours / theirs);
    }
    writefln("(percent: of one core in real time)");
}

private import std.conv : to;

/// A plucked 110 Hz tone, whole blocks.
float[] tone(double rate, double seconds, size_t block) {
    auto signal = new float[cast(size_t)(seconds * rate) / block * block];
    foreach (i, ref sample; signal) {
        const t = (i % cast(size_t) rate) / rate;
        sample = cast(float)(0.5 * sin(2 * PI * 110 * t) * (1 - t));
    }
    return signal;
}

/// Seconds `process` takes over `signal`, block by block.
double time(const(float)[] signal, size_t block, scope void delegate(const(float)[], float[]) process) {
    auto output = new float[block];
    auto watch = StopWatch(AutoStart.yes);
    for (size_t at = 0; at < signal.length; at += block) {
        process(signal[at .. at + block], output);
    }
    return watch.peek.total!"usecs" / 1e6;
}
