module namx.interop.effects;

private extern(C) {
    void* namx_clipper_create(double);
    void namx_clipper_destroy(void*) nothrow @nogc;
    void namx_clipper_reset(void*) nothrow @nogc;
    void namx_clipper_drive(void*, float) nothrow @nogc;
    float namx_clipper_process(void*, float) nothrow @nogc;
}
// Explicit control-thread disposal; no finalizers on audio-owned handles.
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
