module namx.interop.backend;

import namx.dsp.engine : AudioEngine;
import namx.dsp.tuner : Tuner;
import std.string : toStringz, fromStringz;
import std.exception : enforce;
import core.thread : Thread, thread_attachThis, thread_detachThis;
import core.atomic : atomicLoad, atomicStore;
import core.time : dur;

private extern(C) {
    struct Handle;
    alias Audio = void function(void*, const(float)*, float*, float*, size_t) nothrow @nogc;
    alias Prepare = int function(void*, double, int) nothrow;
    alias StringCallback = void function(void*, const(char)*, const(char)*) nothrow;
    Handle* namx_backend_create(const(char)*);
    void namx_backend_destroy(Handle*);
    int namx_backend_start(Handle*, const(char)*, const(char)*, const(char)*, void*, Audio,
                           Prepare);
    void namx_backend_stop(Handle*);
    double namx_backend_rate(Handle*);
    int namx_backend_buffer(Handle*);
    int namx_backend_running(Handle*);
    int namx_backend_xruns(Handle*);
    void namx_backend_reset_xruns(Handle*);
    int namx_backend_latency(Handle*);
    void namx_backend_exclusive(Handle*, int);
    int namx_backend_capability(Handle*, int);
    void namx_backend_panel(Handle*);
    int namx_backend_restart(Handle*);
    void namx_backend_devices(Handle*, int, void*, StringCallback);
    void namx_backend_connections(Handle*, int, void*, StringCallback);
    void namx_backend_connect(Handle*, int, const(char*)*, size_t);
    int namx_backend_has_port(Handle*, const(char)*);
    void namx_backend_status(Handle*, char*, size_t);
}

struct Device
{
    string id, name;
}

enum Capability
{
    routing,
    exclusive,
    exclusiveActive,
    controlPanel
}
// Platform implementation stays behind a C ABI. Retain this owner until stop()
// returns; D processing callbacks use only rooted state and do not allocate.
final class AudioBackend
{
    private Handle* handle;
    private AudioEngine engine;
    private Thread tunerWorker;
    private shared bool stopWorker = true;
    string lastError;
    this(AudioEngine engine, string driver = "") {
        this.engine = engine;
        handle = namx_backend_create(driver.toStringz);
        enforce(handle!is null, "Could not create audio backend");
    }

    void dispose() {
        stop();
        namx_backend_destroy(handle);
        handle = null;
    }

    bool start(string name = "NAM-X-D", string input = "", string output = "",
               bool exclusive = false) {
        enforce(handle!is null);
        stop();
        namx_backend_exclusive(handle, exclusive);
        if (namx_backend_start(handle, name.toStringz, input.toStringz, output.toStringz,
                               cast(void*) this, &audio, &prepare) != 0) {
            return false;
        }
        atomicStore(stopWorker, false);
        tunerWorker = new Thread({
            while (!atomicLoad(stopWorker)) {
                engine.effect!Tuner.analyse();
                Thread.sleep(dur!"msecs"(100));
            }
        });
        tunerWorker.start();
        return true;
    }

    void stop() {
        if (handle) {
            namx_backend_stop(handle);
        }
        atomicStore(stopWorker, true);
        if (tunerWorker!is null) {
            tunerWorker.join();
            tunerWorker = null;
        }
        engine.reclaim(true);
    }

    static string[] drivers() {
        version(Windows) {
            return [ "WASAPI", "ASIO" ];
        }
        else {
            return ["JACK"];
        }
    }

    bool running() {
        return handle && namx_backend_running(handle) != 0;
    }

    double sampleRate() {
        return namx_backend_rate(handle);
    }

    int bufferSize() {
        return namx_backend_buffer(handle);
    }

    int xruns() {
        return namx_backend_xruns(handle);
    }

    void resetXruns() {
        namx_backend_reset_xruns(handle);
    }

    int latencyFrames() {
        return namx_backend_latency(handle);
    }

    bool supports(Capability capability) {
        return namx_backend_capability(handle, capability) != 0;
    }

    void openControlPanel() {
        namx_backend_panel(handle);
    }

    bool takeRestartRequest() {
        return namx_backend_restart(handle) != 0;
    }

    string status() {
        char[1024] text;
        namx_backend_status(handle, text.ptr, text.length);
        return fromStringz(text.ptr).idup;
    }

    private extern(C) static void collect(void* context, const(char) * id,
        const(char) * name) nothrow {
        try {
            *cast(Device[]*) context ~= Device(fromStringz(id).idup, fromStringz(name).idup);
        } catch (Throwable) {
        } // Never unwind through the C boundary.
    }

    Device[] devices(bool output) {
        Device[] result;
        namx_backend_devices(handle, output, &result, &collect);
        return result;
    }

    string[] connections(int port) {
        enforce(port >= 0 && port < 3);
        Device[] values;
        namx_backend_connections(handle, port, &values, &collect);
        string[] result;
        foreach (value; values) {
            result ~= value.id;
        }
        return result;
    }

    void connect(int port, string[] names) {
        enforce(port >= 0 && port < 3);
        const(char)*[] pointers;
        foreach (name; names) {
            pointers ~= name.toStringz;
        }
        namx_backend_connect(handle, port, pointers.ptr, pointers.length);
    }

    bool hasPort(string name) {
        return namx_backend_has_port(handle, name.toStringz) != 0;
    }

    private extern(C) static int prepare(void* context, double rate,
        int frames) nothrow {
        const attach = Thread.getThis() is null;
        try {
            if (attach) {
                thread_attachThis();
            }
            scope(exit) {
                if (attach) {
                    thread_detachThis();
                }
            }
            auto self = cast(AudioBackend) context;
            if (frames <= 0) {
                return 1;
            }
            self.engine.prepare(rate, cast(size_t) frames);
            return 0;
        } catch (Throwable error) {
            (cast(AudioBackend) context).lastError = error.msg;
            return 1;
        }
    }

    private extern(C) static void audio(void* context, const(float) * input,
        float* left, float* right,
                                                     size_t frames) nothrow @nogc {
        // No D GC allocation, TLS state, or escaping exception on a foreign callback.
        try {
            (cast(AudioBackend) context)
                .engine.process(input[0 .. frames], left[0 .. frames], right[0 .. frames]);
        } catch (Throwable) {
            left[0 .. frames] = 0;
            right[0 .. frames] = 0;
        }
    }
}
