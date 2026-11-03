import namx.dsp.engine;
import namx.interop.backend;
void main() {
    auto engine = new AudioEngine;
    scope(exit) engine.dispose();
    auto backend = new AudioBackend(engine);
    scope(exit) backend.dispose();
    assert(!backend.running);
    version(linux) {
        assert(backend.supports(Capability.routing));
        assert(!backend.supports(Capability.exclusive));
        assert(backend.devices(false).length > 0);
    }
    // No hardware/server activation: validates linking, ownership and capability calls.
}
