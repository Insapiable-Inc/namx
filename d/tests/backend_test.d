import namx.dsp.engine;
import namx.interop.backend;

/// The backend adapter links, owns its engine and answers its capability calls; no device
/// stream or audio server is started.
void main() {
    auto engine = new AudioEngine;
    scope (exit) {
        engine.dispose();
    }
    auto backend = new AudioBackend(engine);
    scope (exit) {
        backend.dispose();
    }
    assert(!backend.running);
    version (linux) {
        assert(backend.supports(Capability.routing));
        assert(!backend.supports(Capability.exclusive));
        assert(backend.devices(false).length > 0);
    }
}
