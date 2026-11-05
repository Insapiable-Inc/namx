/// Audio through JACK (jackd, or PipeWire's JACK): a client with one mono input and a stereo
/// output, every period through the engine on JACK's process thread. The control thread
/// starts, routes and stops it; the server's rate and period, and any change of them,
/// prepare the engine.
module namx.audio.jack;

import namx.audio.libjack;
import namx.dsp.core : maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.engine : AudioEngine;
import core.atomic : atomicExchange, atomicLoad, atomicOp, atomicStore;
import core.stdc.config : c_ulong;
import core.thread : Thread, thread_attachThis, thread_detachThis;
import std.algorithm : filter, startsWith;
import std.array : array;
import std.format : format;
import std.string : fromStringz, toStringz;

/// The engine played through a JACK client. Keep it referenced until `stop` returns: JACK's
/// threads call into it.
final class JackBackend
{
    /// The client's ports, as JACK names them under the client (`NAM-X-D:input` …).
    enum Port
    {
        input,
        outputLeft,
        outputRight,
    }

    private static immutable string[Port.max + 1] portNames = ["input", "output_L", "output_R"];

    private AudioEngine engine;
    private jack_client_t* client;
    private jack_port_t*[Port.max + 1] ports;
    private shared bool active; // processing; a server shutdown clears it
    private shared uint rate; // the server's, as last reported
    private shared uint period;
    private shared bool ready; // the engine prepared for both
    private shared uint xrunCount;

    /// Why the last `start` failed.
    string lastError;

    this(AudioEngine engine) {
        this.engine = engine;
    }

    /// Opens a client named `name` on the running server, prepares the engine for its rate and
    /// period and starts processing, the ports unconnected. Returns false, with `lastError`,
    /// when no server answers or a step fails; nothing stays open then.
    bool start(string name = "NAM-X-D") {
        stop();
        JackStatus status;
        client = jack_client_open(name.toStringz, JackOptions.noStartServer, &status);
        if (client is null) {
            return fail(describe(status));
        }
        foreach (port, portName; portNames) {
            const flags = port == Port.input ? JackPortFlags.isInput : JackPortFlags.isOutput;
            ports[port] = jack_port_register(client, portName.toStringz, defaultAudioType,
                                             flags, 0);
            if (ports[port] is null) {
                return fail(format("JACK refused the port %s", portName));
            }
        }
        jack_set_process_callback(client, &process, cast(void*) this);
        jack_set_buffer_size_callback(client, &periodChanged, cast(void*) this);
        jack_set_sample_rate_callback(client, &rateChanged, cast(void*) this);
        jack_set_xrun_callback(client, &xrun, cast(void*) this);
        jack_on_shutdown(client, &shutdown, cast(void*) this);

        // Prepared here, before any period runs; later changes come through the callbacks.
        atomicStore(rate, jack_get_sample_rate(client));
        atomicStore(period, jack_get_buffer_size(client));
        prepareEngine();
        if (!prepared) {
            return fail(format("The engine can't run at %s Hz in periods of %s frames",
                               sampleRate, periodFrames));
        }
        atomicStore(xrunCount, 0);
        if (jack_activate(client) != 0) {
            return fail("JACK didn't activate the client");
        }
        atomicStore(active, true);
        return true;
    }

    /// Stops processing and closes the client (also after the server shut down), then frees
    /// what the engine retired. Nothing to do when it isn't open.
    void stop() {
        if (client is null) {
            return;
        }
        if (atomicExchange(&active, false)) {
            jack_deactivate(client);
        }
        jack_client_close(client);
        client = null;
        ports[] = null;
        engine.reclaim(true);
    }

    /// Whether periods are being processed (false once the server shuts down).
    bool running() const nothrow @nogc {
        return client !is null && atomicLoad(active);
    }

    /// Whether the engine is prepared for the server's current rate and period (a change it
    /// couldn't be prepared for leaves it unprepared, and silent).
    bool prepared() const nothrow @nogc {
        return atomicLoad(ready);
    }

    double sampleRate() const nothrow @nogc {
        return atomicLoad(rate);
    }

    uint periodFrames() const nothrow @nogc {
        return atomicLoad(period);
    }

    /// How many periods the server missed since the last call.
    uint takeXruns() nothrow @nogc {
        return atomicExchange(&xrunCount, 0u);
    }

    /// The round trip through the server in frames (into the input, out of the left output),
    /// or −1 while unknown: not running, or nothing connected.
    int latencyFrames() {
        if (!running) {
            return -1;
        }
        jack_latency_range_t captured, played;
        jack_port_get_latency_range(ports[Port.input], JackLatencyMode.capture, &captured);
        jack_port_get_latency_range(ports[Port.outputLeft], JackLatencyMode.playback, &played);
        return captured.max == 0 && played.max == 0 ? -1 : captured.max + played.max;
    }

    /// Other clients' audio ports the input can take from, as JACK lists them: the sound
    /// cards' captures among them, or only those (`physical`).
    string[] sources(bool physical = false) {
        return others(JackPortFlags.isOutput | (physical ? JackPortFlags.isPhysical : 0));
    }

    /// Other clients' audio ports the outputs can feed: the sound cards' playbacks among them,
    /// or only those (`physical`).
    string[] destinations(bool physical = false) {
        return others(JackPortFlags.isInput | (physical ? JackPortFlags.isPhysical : 0));
    }

    /// The ports `port` is connected to.
    string[] connections(Port port) {
        return client is null ? null : taken(jack_port_get_connections(ports[port]));
    }

    /// Connects `port` to exactly `peers`, its other connections dropped. Returns the peers
    /// JACK refused (a port that's gone, say).
    string[] connect(Port port, const(string)[] peers) {
        if (client is null) {
            return peers.dup;
        }
        jack_port_disconnect(client, ports[port]);
        const ours = jack_port_name(ports[port]);
        string[] refused;
        foreach (peer; peers) {
            const result = port == Port.input ? jack_connect(client, peer.toStringz, ours)
                                              : jack_connect(client, ours, peer.toStringz);
            if (result != 0) {
                refused ~= peer;
            }
        }
        return refused;
    }

    /// Whether the server has a port called `name` (a saved connection's peer, say).
    bool hasPort(string name) {
        return client !is null && jack_port_by_name(client, name.toStringz) !is null;
    }

    private bool fail(string message) {
        if (client !is null) {
            jack_client_close(client);
        }
        client = null;
        ports[] = null;
        lastError = message;
        return false;
    }

    /// The audio ports with `flags` that aren't this client's.
    private string[] others(c_ulong flags) {
        if (client is null) {
            return null;
        }
        const ours = fromStringz(jack_get_client_name(client)).idup ~ ":";
        return taken(jack_get_ports(client, null, defaultAudioType, flags))
            .filter!(name => !name.startsWith(ours))
            .array;
    }

    /// The engine prepared for the server's rate and period, on whichever thread reports them
    /// (attached to the D runtime meanwhile: preparing allocates). JACK runs no period
    /// meanwhile.
    private void prepareEngine() nothrow {
        const sampleRate = atomicLoad(rate);
        const frames = atomicLoad(period);
        if (sampleRate < minimumSampleRateHz || sampleRate > maximumSampleRateHz || frames == 0) {
            atomicStore(ready, false);
            return;
        }
        try {
            const attached = Thread.getThis() is null;
            if (attached) {
                thread_attachThis();
            }
            scope (exit) {
                if (attached) {
                    thread_detachThis();
                }
            }
            engine.prepare(sampleRate, frames);
            atomicStore(ready, true);
        } catch (Exception) {
            atomicStore(ready, false); // an IR that can't be read again at the new rate, say
        }
    }

    private extern (C) static int process(jack_nframes_t frames, void* context) nothrow @nogc {
        auto self = cast(JackBackend) context;
        auto input = cast(const(float)*) jack_port_get_buffer(self.ports[Port.input], frames);
        auto left = cast(float*) jack_port_get_buffer(self.ports[Port.outputLeft], frames);
        auto right = cast(float*) jack_port_get_buffer(self.ports[Port.outputRight], frames);
        if (!atomicLoad(self.ready)) {
            left[0 .. frames] = 0;
            right[0 .. frames] = 0;
            return 0;
        }
        try {
            self.engine.process(input[0 .. frames], left[0 .. frames], right[0 .. frames]);
        } catch (Throwable) {
            // A failed check mustn't unwind through libjack: this period is silent.
            left[0 .. frames] = 0;
            right[0 .. frames] = 0;
        }
        return 0;
    }

    private extern (C) static int periodChanged(jack_nframes_t frames, void* context) nothrow {
        auto self = cast(JackBackend) context;
        atomicStore(self.period, frames);
        self.prepareEngine();
        return 0;
    }

    private extern (C) static int rateChanged(jack_nframes_t newRate, void* context) nothrow {
        auto self = cast(JackBackend) context;
        atomicStore(self.rate, newRate);
        self.prepareEngine();
        return 0;
    }

    private extern (C) static int xrun(void* context) nothrow @nogc {
        auto self = cast(JackBackend) context;
        atomicOp!"+="(self.xrunCount, 1);
        return 0;
    }

    private extern (C) static void shutdown(void* context) nothrow @nogc {
        atomicStore((cast(JackBackend) context).active, false); // stop() still closes the client
    }
}

/// Why `jack_client_open` failed.
private string describe(JackStatus status) {
    if (status & JackStatus.serverFailed) {
        return "No JACK server is running (jackd, or PipeWire's JACK)";
    }
    if (status & JackStatus.versionError) {
        return "The JACK server speaks another protocol version";
    }
    return format("JACK refused the client (status 0x%x)", cast(int) status);
}

/// A list of port names JACK allocated, as D strings; the list freed.
private string[] taken(const(char)** names) {
    if (names is null) {
        return null;
    }
    scope (exit) {
        jack_free(cast(void*) names);
    }
    string[] result;
    for (auto name = names; *name !is null; ++name) {
        result ~= fromStringz(*name).idup;
    }
    return result;
}
