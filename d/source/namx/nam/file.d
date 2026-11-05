/// A `.nam` file: what every model shares — the architecture's name and config, its weights,
/// its training rate and its metadata — before an architecture reads its own config.
module namx.nam.file;

import std.exception : enforce;
import std.json : JSONType, JSONValue, parseJSON;

/// A model file NAM-X can't load: a malformed or unsupported file, or a feature not ported yet.
class NamError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow {
        super(message, file, line);
    }
}

/// The rate a model is assumed to be trained at when its file doesn't say (as the official
/// plugin and NAM-X's C++ bridge assume).
enum double defaultSampleRate = 48_000;

/// A parsed `.nam` file (or a container's submodel, which has the same shape).
struct NamFile
{
    string architecture;
    JSONValue config;
    /// Every weight, front to back, in the order the architecture consumes them.
    float[] weights;
    /// The training rate: the file's top-level `sample_rate`, else `defaultSampleRate`.
    double sampleRate = defaultSampleRate;
    /// The metadata's `loudness`, dB, if the file has one.
    bool hasLoudness;
    double loudnessDb = 0; /// ditto

    /// Reads `path` (at most `maximumBytes`).
    static NamFile read(string path, size_t maximumBytes = 256 * 1024 * 1024) {
        import std.file : read;
        import std.utf : validate;

        auto text = cast(string) read(path, maximumBytes + 1); // read once, not sized first
        enforce!NamError(text.length <= maximumBytes, "Model exceeds 256 MiB");
        validate(text);
        return parse(parseJSON(text));
    }

    /// A file's (or a submodel's) JSON.
    static NamFile parse(JSONValue json) @safe {
        enforce!NamError(json.type == JSONType.object, "A model is a JSON object");
        foreach (key; ["version", "architecture", "config", "weights"]) {
            enforce!NamError((key in json) !is null, "The model has no " ~ key);
        }
        checkVersion(json["version"].str);
        NamFile file;
        file.architecture = json["architecture"].str;
        file.config = json["config"];
        foreach (weight; json["weights"].arrayNoRef) {
            file.weights ~= cast(float) number(weight); // as the C++: to double, then float
        }
        if (auto rate = "sample_rate" in json) {
            file.sampleRate = number(*rate);
            enforce!NamError(file.sampleRate >= 8000 && file.sampleRate <= 384_000,
                             "Invalid model sample rate");
        }
        if (auto metadata = "metadata" in json) {
            if (metadata.type == JSONType.object) {
                if (auto loudness = "loudness" in *metadata) {
                    if (loudness.type != JSONType.null_) {
                        file.loudnessDb = number(*loudness);
                        file.hasLoudness = true;
                    }
                }
            }
        }
        return file;
    }
}

/// A JSON number as a double.
double number(JSONValue json) @safe {
    switch (json.type) {
        case JSONType.float_:
            return json.floating;
        case JSONType.integer:
            return json.integer;
        case JSONType.uinteger:
            return json.uinteger;
        default:
            throw new NamError("Not a number: " ~ json.toString);
    }
}

/// The file versions the C++ core 0.6.0 reads: 0.5.0 to 0.7.x.
private void checkVersion(string text) @safe {
    import std.conv : to;
    import std.regex : ctRegex, matchFirst;
    const match = matchFirst(text, ctRegex!`^(\d+)\.(\d+)\.(\d+)$`);
    enforce!NamError(!match.empty, "Unsupported model version " ~ text);
    const major = match[1].to!uint;
    const minor = match[2].to!uint;
    enforce!NamError(major == 0 && minor >= 5 && minor <= 7, "Unsupported model version " ~ text);
}

@safe unittest {
    import std.exception : assertThrown;
    const file = NamFile.parse(parseJSON(`{"version": "0.5.4", "architecture": "WaveNet",
        "config": {}, "weights": [0.009999999776482582, 2], "sample_rate": 44100,
        "metadata": {"loudness": -18.5}}`));
    assert(file.weights == [0.01f, 2] && file.sampleRate == 44_100);
    assert(file.hasLoudness && file.loudnessDb == -18.5);
    assert(NamFile.parse(parseJSON(`{"version": "0.7.0", "architecture": "x", "config": {},
        "weights": []}`)).sampleRate == defaultSampleRate);
    assertThrown!NamError(NamFile.parse(parseJSON(`{"version": "0.8.0", "architecture": "x",
        "config": {}, "weights": []}`)));
    assertThrown!NamError(NamFile.parse(parseJSON(`{"version": "0.7.0"}`)));
}
