import namx.interop.nam;
import std.conv : text;
import std.file : mkdir, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.process : thisProcessID;

/// A model through the NAM bridge: loads, reports its metadata, processes (a Linear model of
/// weight 1 passes the input through), refuses aliased or short buffers and a missing file.
void main() {
    const directory = buildPath(tempDir, text("namx-d-interop-test-", thisProcessID));
    mkdir(directory); // a new one: the test removes nothing it didn't make
    scope (exit) {
        rmdirRecurse(directory);
    }
    const path = buildPath(directory, "linear.nam");
    write(path, `{"version":"0.5.4","architecture":"Linear",` ~
                `"config":{"receptive_field":1,"bias":false},"weights":[1.0],` ~
                `"sample_rate":48000}`);
    ModelPair pair;
    scope (exit) {
        pair.dispose();
    }
    char[256] error;
    assert(pair.load(path, 48000, 64, error[]) == Status.ok);
    double rate, loudness;
    bool hasLoudness;
    assert(pair.metadata(rate, loudness, hasLoudness) && rate == 48000);
    float[64] input = 0.5f, output = 0;
    assert(pair.process(input[], output[]) == Status.ok);
    assert(input == output);
    assert(pair.process(input[], input[]) == Status.invalid);
    assert(pair.process(input[0 .. 32], output[]) == Status.invalid);
    assert(pair.load("/missing/model.nam", 48000, 64, error[]) != Status.ok);
    assert(pair.process(input[], output[], true) == Status.ok);
    assert(input == output);
}
