/// A NAM model as the host sees it: load a `.nam` file, prepare for a block size, process mono
/// blocks at the model's training rate (the host resamples), plus its loudness for the host's
/// normalization.
///
/// The architectures are one compile-time list (`Architectures`); each is a class marked with
/// its file's `architecture` name and a `create` from a parsed file, and `read` is generated
/// from the list.
module namx.nam.model;

import namx.nam.file : NamError, NamFile, number;
import std.exception : enforce;
import std.json : JSONType;
import std.meta : AliasSeq;
import std.traits : getUDAs;

/// The `architecture` name a model class reads.
struct Architecture
{
    string name;
}

/// A loaded model: mono in, mono out.
abstract class Model
{
    /// The rate it was trained at: feed it audio at this rate.
    double sampleRate;
    /// Its measured loudness (dB), when the file has one: the host normalizes by it.
    bool hasLoudness;
    double loudnessDb = 0; /// ditto

    private size_t maximumFrames;

    /// Ready for blocks of up to `frames`: the state cleared, then warmed with silence, in whole
    /// blocks until at least `prewarmSamples` went through (as the C++ core does). Allocates.
    final void prepare(size_t frames)
    in (frames > 0) {
        maximumFrames = frames;
        allocate(frames);
        auto silence = new float[frames]; // D fills new floats with NaN
        silence[] = 0;
        auto discarded = new float[frames];
        for (size_t fed = 0; fed < prewarmSamples; fed += frames) {
            process(silence, discarded);
        }
    }

    /// One block (at most the prepared size): `output` from `input`.
    abstract void process(const(float)[] input, float[] output) @safe nothrow @nogc;

    /// How much silence brings the state to rest.
    abstract size_t prewarmSamples() const;

    /// How late the output is, in samples at the rate it is fed (a resampled model's resamplers).
    size_t latencySamples() const @safe nothrow @nogc {
        return 0;
    }

    /// Sizes the state for blocks of `frames` and clears it.
    protected abstract void allocate(size_t frames);
}

/// The model in `path`.
///
/// Throws: NamError (a malformed or unsupported file), or a JSON or file error.
Model read(string path) {
    const file = NamFile.read(path);
    return create(file);
}

/// The model a parsed file describes, its metadata applied. An architecture is anything marked
/// `@Architecture` with a `static Model create(ref const NamFile)`.
Model create(ref const NamFile file) {
    switch (file.architecture) {
        static foreach (A; Architectures) {
            case getUDAs!(A, Architecture)[0].name:
                return withMetadata(A.create(file), file);
        }
        default:
            throw new NamError("Model architecture not supported: " ~ file.architecture);
    }
}

private Model withMetadata(Model model, ref const NamFile file) @safe pure nothrow @nogc {
    model.sampleRate = file.sampleRate;
    model.hasLoudness = file.hasLoudness;
    model.loudnessDb = file.loudnessDb;
    return model;
}

/// Every architecture `create` reads.
import namx.nam.linear : Linear;
import namx.nam.wavenet : WaveNet;
alias Architectures = AliasSeq!(WaveNet, Linear, Container);

/// A slimmable container: complete models, each up to a size (`max_value`), the host picking one
/// by its CPU budget. Without such a control the largest plays, as in the C++ core; the others
/// aren't built.
@Architecture("SlimmableContainer")
struct Container
{
    static Model create(ref const NamFile file) {
        const submodels = file.config["submodels"].arrayNoRef;
        enforce!NamError(submodels.length > 0, "A container has at least one submodel");
        size_t largest = 0;
        foreach (i, submodel; submodels) {
            if (number(submodel["max_value"]) > number(submodels[largest]["max_value"])) {
                largest = i;
            }
        }
        const model = submodels[largest]["model"];
        enforce!NamError(model.type == JSONType.object, "A submodel is a model");
        const submodel = NamFile.parse(model);
        return .create(submodel); // the container's metadata then replaces its own
    }
}
