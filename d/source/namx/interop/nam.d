// Exclusive ownership; dispose only after audio processing has stopped using the pair.
module namx.interop.nam;

private extern(C) {
    struct Model;
    struct ModelInfo
    {
        double sampleRate;
        double loudnessDb;
        int hasLoudness;
        double latencySamples;
    }

    int namx_model_load_pair(const(char)*, Model**, Model**, char*, size_t) nothrow @nogc;
    int namx_model_prepare(Model*, double, int, char*, size_t) nothrow @nogc;
    int namx_model_info_get(const(Model)*, ModelInfo*) nothrow @nogc;
    void namx_model_destroy(Model*) nothrow @nogc;
    int namx_model_process(Model*, float*, float*, int) nothrow @nogc;
}

enum Status : int
{
    ok,
    invalid,
    failure,
    faulted
}

struct ModelPair
{
    private Model* left;
    private Model* right;
    @disable this(this);
    // No destructor: scope exit could occur on the callback. Disposal is explicit.
    void dispose() nothrow @nogc {
        namx_model_destroy(left);
        namx_model_destroy(right);
        left = right = null;
    }
    // Control thread. Failed replacement leaves the previous pair intact.
    Status load(string path, double rate, int maxFrames, char[] error) {
        import std.string : toStringz, indexOf;
        if (path.indexOf('\0') >= 0) {
            return Status.invalid;
        }
        Model* l;
        Model* r;
        auto result = namx_model_load_pair(path.toStringz, &l, &r, error.ptr, error.length);
        if (result != 0) {
            return cast(Status) result;
        }
        scope(exit) {
            namx_model_destroy(l);
            namx_model_destroy(r);
        }
        result = namx_model_prepare(l, rate, maxFrames, error.ptr, error.length);
        if (result == 0) {
            result = namx_model_prepare(r, rate, maxFrames, error.ptr, error.length);
        }
        if (result != 0) {
            return cast(Status) result;
        }
        dispose();
        left = l;
        right = r;
        l = r = null;
        return Status.ok;
    }

    double latencySamples() nothrow @nogc {
        ModelInfo info;
        return namx_model_info_get(left, &info) == 0 ? info.latencySamples : 0;
    }

    bool loaded() const nothrow @nogc {
        return left!is null;
    }
    // Native model rate and loudness, for control-thread inspection.
    bool metadata(out double rate, out double loudness, out bool hasLoudness) nothrow @nogc {
        ModelInfo info;
        if (namx_model_info_get(left, &info) != 0) {
            return false;
        }
        rate = info.sampleRate;
        loudness = info.loudnessDb;
        hasLoudness = info.hasLoudness != 0;
        return true;
    }
    // Disjoint input/output slices. Each channel has independent recurrent state.
    Status process(float[] input, float[] output, bool rightChannel = false) nothrow @nogc {
        if (input.length != output.length || input.length > int.max) {
            return Status.invalid;
        }
        // Compare address intervals to reject partial overlap as well.
        if (input.length && cast(size_t) input.ptr < cast(size_t)(output.ptr + output.length) &&
            cast(size_t) output.ptr < cast(size_t)(input.ptr + input.length)) {
            return Status.invalid;
        }
        return cast(Status) namx_model_process(rightChannel ? right : left, input.ptr, output.ptr,
                                               cast(int) input.length);
    }
}
