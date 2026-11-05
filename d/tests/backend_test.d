import namx.audio.jack;
import namx.dsp.engine : AudioEngine;

/// The JACK backend with no server to reach (lib.sh makes every audio server unreachable):
/// starting fails with a reason and leaves nothing open, and the engine stays usable.
void main() {
    auto engine = new AudioEngine;
    scope (exit) {
        engine.dispose();
    }
    auto backend = new JackBackend(engine);
    assert(!backend.start());
    assert(backend.lastError.length > 0 && !backend.running);
    assert(backend.connections(JackBackend.Port.input) is null && backend.sources is null);
    assert(backend.connect(JackBackend.Port.outputLeft, ["system:playback_1"]) ==
           ["system:playback_1"]);
    assert(!backend.hasPort("system:capture_1") && backend.latencyFrames == -1);
    backend.stop(); // nothing to stop

    float[64] input = 0, left = 0, right = 0;
    engine.prepare(48_000, input.length);
    engine.process(input[], left[], right[]);
}
