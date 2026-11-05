/// namx-d: the D engine played through JACK from a terminal. Loads a model and an IR, connects
/// to the sound card (its first capture, its first two playbacks) or to the ports named, and
/// prints the levels, the DSP load and any xruns once a second until Ctrl+C. The effects keep
/// their defaults (the amplifier, the EQ and the cabinet on); the output limiter is on.
///
///     namx-d [--model F.nam] [--ir F.wav] [--name CLIENT] [--input PORT] [--output L,R]
module namx_d;

import namx.audio.jack : JackBackend;
import namx.dsp.amplifier : Amplifier;
import namx.dsp.cabinet : Cabinet;
import namx.dsp.engine : AudioEngine, EngineSettings;
import core.atomic : atomicLoad, atomicStore;
import core.stdc.signal : SIGINT, SIGTERM, signal;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : map;
import std.array : join;
import std.format : format;
import std.getopt : arraySep, defaultGetoptPrinter, getopt;
import std.math : log10;
import std.stdio : stderr, writefln, writeln;

private shared bool interrupted;

private extern (C) void interrupt(int) nothrow @nogc {
    atomicStore(interrupted, true);
}

int main(string[] arguments) {
    string model, ir, input;
    string name = "NAM-X-D";
    string[] outputs;
    arraySep = ","; // --output L,R
    auto options = getopt(arguments,
        "model", "the amplifier's model (.nam)", &model,
        "ir", "the cabinet's impulse response (.wav)", &ir,
        "name", "the JACK client's name (default NAM-X-D)", &name,
        "input", "the port to play from (default: the sound card's first capture)", &input,
        "output", "the ports for left and right, comma-separated (default: the sound card's "
            ~ "first two playbacks)", &outputs);
    if (options.helpWanted) {
        defaultGetoptPrinter("namx-d: the D engine through JACK, until Ctrl+C.", options.options);
        return 0;
    }

    auto engine = new AudioEngine;
    scope (exit) {
        engine.dispose();
    }
    auto backend = new JackBackend(engine);
    if (!backend.start(name)) {
        stderr.writeln("namx-d: ", backend.lastError);
        return 1;
    }
    scope (exit) {
        backend.stop();
    }
    try {
        if (model.length) {
            engine.effect!Amplifier.load(model);
        }
        if (ir.length) {
            engine.effect!Cabinet.ir.load(ir, backend.sampleRate);
        }
    } catch (Exception error) {
        stderr.writeln("namx-d: ", error.msg);
        return 1;
    }
    EngineSettings settings;
    settings.limiterEnabled = true;
    engine.publish(settings);
    route(backend, input, outputs);
    writefln("%s: %s Hz, %s-frame periods. Ctrl+C stops.", name, backend.sampleRate,
             backend.periodFrames);

    signal(SIGINT, &interrupt);
    signal(SIGTERM, &interrupt);
    auto report = MonoTime.currTime + 1.seconds;
    while (!atomicLoad(interrupted) && backend.running) {
        Thread.sleep(100.msecs);
        engine.reclaim();
        if (MonoTime.currTime >= report) {
            report += 1.seconds;
            writeln(status(engine, backend));
        }
    }
    if (!backend.running) {
        stderr.writeln("namx-d: the JACK server shut down");
        return 1;
    }
    return 0;
}

/// The ports named, or the sound card's; says what didn't connect.
private void route(JackBackend backend, string input, string[] outputs) {
    alias Port = JackBackend.Port;
    const captures = backend.sources(true);
    const playbacks = backend.destinations(true);
    const from = input.length ? [input] : captures.length ? [captures[0]] : null;
    string[2] to;
    if (outputs.length) {
        to[0] = outputs[0];
        to[1] = outputs.length > 1 ? outputs[1] : outputs[0];
    } else if (playbacks.length) {
        to[0] = playbacks[0];
        to[1] = playbacks.length > 1 ? playbacks[1] : playbacks[0];
    }
    string[] refused = backend.connect(Port.input, from);
    foreach (i, port; [Port.outputLeft, Port.outputRight]) {
        if (to[i].length) {
            refused ~= backend.connect(port, [to[i]]);
        }
    }
    if (!from.length || !to[0].length) {
        stderr.writeln("namx-d: no sound card ports found; connect the client's yourself");
    }
    if (refused.length) {
        stderr.writeln("namx-d: couldn't connect ", refused.join(", "));
    }
}

/// The last second: the peaks (dBFS), the heaviest block's load, the xruns.
private string status(AudioEngine engine, JackBackend backend) {
    static string dbfs(float peak) {
        return peak > 0 ? format("%6.1f", 20 * log10(peak)) : "  -inf";
    }

    return format("in %s  out %s %s dBFS  load %3.0f %%  xruns %s",
                  dbfs(engine.meters.input.take()), dbfs(engine.meters.output[0].take()),
                  dbfs(engine.meters.output[1].take()), 100 * engine.meters.load.take(),
                  backend.takeXruns());
}
