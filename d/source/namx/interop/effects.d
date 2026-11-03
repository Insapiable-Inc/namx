module namx.interop.effects;

private extern(C) {
    void* namx_stretch_create(double, float);
    void namx_stretch_destroy(void*) nothrow @nogc;
    void namx_stretch_reset(void*) nothrow @nogc;
    size_t namx_stretch_latency(void*) nothrow @nogc;
    int namx_stretch_process(void*, float, float*) nothrow @nogc;
    void* namx_clipper_create(double);
    void namx_clipper_destroy(void*) nothrow @nogc;
    void namx_clipper_reset(void*) nothrow @nogc;
    void namx_clipper_drive(void*, float) nothrow @nogc;
    float namx_clipper_process(void*, float) nothrow @nogc;
}
// Explicit control-thread disposal; no finalizers on audio-owned handles.
struct StretchShifter
{
    @disable this(this);
    private void* handle;
    private bool faulted = false;

    void prepare(double rate, float semitones = 12) {
        import std.exception : enforce;
        auto next = namx_stretch_create(rate, semitones);
        enforce(next!is null, "Could not prepare Signalsmith shifter");
        dispose();
        handle = next;
        faulted = false;
    }

    void dispose() nothrow @nogc {
        namx_stretch_destroy(handle);
        handle = null;
    }

    void reset() nothrow @nogc {
        if (handle) {
            namx_stretch_reset(handle);
        }
        faulted = false;
    }

    size_t latencySamples() nothrow @nogc {
        return handle ? namx_stretch_latency(handle) : 0;
    }

    bool failed() const nothrow @nogc {
        return faulted;
    }

    float process(float input) nothrow @nogc {
        assert(handle);
        if (faulted) {
            return 0;
        }
        float output = 0;
        faulted = namx_stretch_process(handle, input, &output) != 0;
        return output;
    }
}

struct Clipper
{
    @disable this(this);
    private void* handle;
    enum latencySamples = 22.5;

    void prepare(double rate) {
        import std.exception : enforce;
        auto next = namx_clipper_create(rate);
        enforce(next!is null, "Could not prepare WDF clipper");
        dispose();
        handle = next;
    }

    void dispose() nothrow @nogc {
        namx_clipper_destroy(handle);
        handle = null;
    }

    void reset() nothrow @nogc {
        if (handle) {
            namx_clipper_reset(handle);
        }
    }

    void drive(float value) nothrow @nogc {
        assert(handle);
        namx_clipper_drive(handle, value);
    }

    float process(float input) nothrow @nogc {
        assert(handle);
        return namx_clipper_process(handle, input);
    }
}
