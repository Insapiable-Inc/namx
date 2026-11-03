#include "effects_bridge.h"
// Only third-party-backed primitives live here; effect routing and mixing are D.
#include <cmath>
#include <memory>

#include "../../src/dsp/TubeScreamerClipper.h"
extern "C" {
void* namx_clipper_create(double rate) noexcept {
    if (!std::isfinite(rate) || rate < 8000 || rate > 384000) {
        return nullptr;
    }
    try {
        auto p = std::make_unique<namx::TubeScreamerClipper>();
        p->prepare(rate);
        return p.release();
    } catch (...) {
        return nullptr;
    }
}
void namx_clipper_destroy(void* p) noexcept {
    delete static_cast<namx::TubeScreamerClipper*>(p);
}
void namx_clipper_reset(void* p) noexcept {
    static_cast<namx::TubeScreamerClipper*>(p)->reset();
}
void namx_clipper_drive(void* p, float drive) noexcept {
    static_cast<namx::TubeScreamerClipper*>(p)->set_drive(drive);
}
float namx_clipper_process(void* p, float input) noexcept {
    return static_cast<namx::TubeScreamerClipper*>(p)->process(input);
}
}
#include "../../src/dsp/Denormals.h"
extern "C" void namx_enable_flush_to_zero() noexcept {
    namx::enable_flush_to_zero();
}
