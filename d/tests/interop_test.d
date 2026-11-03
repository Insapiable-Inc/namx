import namx.interop.nam;
import std.file : write, remove;
void main() {
    enum path = "/tmp/namx-d-interop-test.nam";
    write(path, `{"version":"0.5.4","architecture":"Linear","config":{"receptive_field":1,"bias":false},"weights":[1.0],"sample_rate":48000}`);
    scope(exit) remove(path);
    ModelPair pair;
    scope(exit) pair.dispose();
    char[256] error;
    assert(pair.load(path, 48000, 64, error[]) == Status.ok);
    double rate, loudness;
    bool hasLoudness;
    assert(pair.metadata(rate, loudness, hasLoudness) && rate == 48000);
    float[64] input = 0.5f, output = 0;
    assert(pair.process(input[], output[]) == Status.ok);
    assert(input == output);
    assert(pair.process(input[], input[]) == Status.invalid);
    assert(pair.process(input[0..32], output[]) == Status.invalid);
    assert(pair.load("/missing/model.nam", 48000, 64, error[]) != Status.ok);
    assert(pair.process(input[], output[], true) == Status.ok);
    assert(input == output);
}
