/// The D effects' speed, measured as bench/NamxBench.cpp measures the C++'s: the chain in the
/// engine's default order, each stage timed per block on the previous stage's output (noise in,
/// the Stereo switches of the chorus, tremolo, delay and reverb on), then the output limiter,
/// against the block's real-time budget.
///
///     dsp_bench [--frames N] [--rate HZ] [--blocks N] [--only Name,Name…] [--model F] [--ir F]
///
/// Build it with LDC (-O3 -mcpu=native -release) to compare with the C++ bench built Release.
module dsp_bench;

import namx.dsp.amplifier : Amplifier;
import namx.dsp.cabinet : Cabinet;
import namx.dsp.core : Routing;
import namx.dsp.denormals : enableFlushToZero;
import namx.dsp.effect : preparesForFrames, widens;
import namx.dsp.engine : Effects;
import namx.dsp.limiter : OutputLimiter;
import std.algorithm : canFind, map, max, sort, sum;
import std.array : array, split;
import std.datetime.stopwatch : AutoStart, StopWatch;
import std.getopt : getopt;
import std.meta : staticMap;
import std.math : isFinite;
import std.stdio : writefln;
import std.uni : toLower;

void main(string[] arguments) {
    size_t frames = 128;
    double rate = 48_000;
    size_t blocks = 20_000;
    string only;
    string model;
    string ir;
    getopt(arguments, "frames", &frames, "rate", &rate, "blocks", &blocks, "only", &only,
           "model", &model, "ir", &ir);
    enableFlushToZero(); // as the audio thread runs
    const listed = only.length ? only.toLower.split(",") : null;

    // Every effect, prepared; its parameters the defaults, enabled if listed (all when none
    // are), the Stereo switches as the C++ bench has them.
    Effects effects;
    staticMap!(ParametersOf, Effects) parameters;
    static foreach (i, E; Effects) {
        static if (is(E == class)) {
            effects[i] = new E;
        }
        static if (preparesForFrames!E) {
            effects[i].prepare(rate, frames);
        } else {
            effects[i].prepare(rate);
        }
        parameters[i].enabled = listed is null || listed.canFind(benchName!E.toLower);
        static if (__traits(compiles, parameters[i].stereo = true)) {
            parameters[i].stereo = ["Chorus", "Tremolo", "Delay"].canFind(E.stringof);
        }
    }
    if (model.length) {
        effects[indexOf!Amplifier].load(model);
    } else {
        parameters[indexOf!Amplifier].enabled = false;
    }
    if (ir.length) {
        effects[indexOf!Cabinet].ir.load(ir, rate);
    } else {
        parameters[indexOf!Cabinet].enabled = false;
    }
    OutputLimiter limiter;
    limiter.prepare(rate);
    const limiterOn = listed is null || listed.canFind("limiter");

    auto left = new float[frames];
    auto right = new float[frames];
    double[][Effects.length + 1] times;
    uint noise = 1234;
    const warmup = max(50, blocks / 20);
    bool finite = true;
    foreach (b; 0 .. warmup + blocks) {
        foreach (i; 0 .. frames) {
            noise = noise * 1_664_525 + 1_013_904_223; // a fixed sequence, ±0.25
            left[i] = right[i] = (cast(int) noise >> 8) * (0.25f / (1 << 23));
        }
        bool stereo = false;
        static foreach (i, E; Effects) {{
            auto watch = StopWatch(AutoStart.yes);
            const widening = parameters[i].enabled && widens!E(parameters[i]);
            effects[i].process(left, right,
                               stereo ? Routing.stereo : widening ? Routing.expand : Routing.mono,
                               parameters[i]);
            stereo = stereo || widening;
            if (b >= warmup) {
                times[i] ~= watch.peek.total!"nsecs" / 1e3;
            }
        }}
        auto watch = StopWatch(AutoStart.yes);
        limiter.process(left, right, limiterOn);
        if (b >= warmup) {
            times[$ - 1] ~= watch.peek.total!"nsecs" / 1e3;
        }
        foreach (i; 0 .. frames) {
            finite = finite && isFinite(left[i]) && isFinite(right[i]);
        }
    }

    const budget = frames / rate * 1e6;
    writefln("dsp_bench  %d frames @ %.0f Hz  budget %.1f µs/block  %d blocks", frames, rate,
             budget, blocks);
    writefln("\n%-12s %10s %10s %10s %8s", "stage", "mean µs", "p99 µs", "max µs", "% budget");
    double total = 0;
    static foreach (i, E; Effects) {
        if (parameters[i].enabled) {
            total += report(benchName!E, times[i], budget);
        }
    }
    if (limiterOn) {
        total += report("Limiter", times[$ - 1], budget);
    }
    writefln("%-12s %10.2f %32.2f%%", "TOTAL", total, 100 * total / budget);
    if (!finite) {
        writefln("\nWARNING: non-finite samples in the output");
    }
}

/// The stage's name in the C++ bench's table.
enum string benchName(E) = E.stringof == "NoiseGate" ? "Gate"
                         : E.stringof == "Equalizer" ? "EQ"
                         : E.stringof == "Amplifier" ? "Amp"
                         : E.stringof == "Cabinet" ? "Cab" : E.stringof;

enum size_t indexOf(E) = () {
    static foreach (i, F; Effects) {
        static if (is(E == F)) {
            return i;
        }
    }
}();

private alias ParametersOf(E) = E.Parameters;

double report(string name, double[] times, double budget) {
    auto sorted = times.dup.sort.array;
    const mean = times.sum / times.length;
    writefln("%-12s %10.2f %10.2f %10.2f %7.2f%%", name, mean, sorted[$ * 99 / 100], sorted[$ - 1],
             100 * mean / budget);
    return mean;
}
