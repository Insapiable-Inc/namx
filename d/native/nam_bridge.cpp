#include "nam_bridge.h"

#include <cmath>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <type_traits>

#include <NAM/activations.h>
#include <NAM/get_dsp.h>

#include "../../src/dsp/ModelResampler.h"

static_assert(std::is_same_v<NAM_SAMPLE, float>);
struct namx_model
{
    std::unique_ptr<nam::DSP> dsp;
    namx_model_info info{};
    std::unique_ptr<namx::ModelResampler> resampler;
    int max_frames = 0;
    bool faulted = false;
};
namespace
{
void message(char* out, size_t capacity, const char* text) noexcept {
    if (!out || !capacity) {
        return;
    }
    const auto count = std::min(capacity - 1, std::strlen(text));
    std::memcpy(out, text, count);
    out[count] = 0;
}
template <class F>
int control(char* error, size_t capacity, F&& f) noexcept {
    message(error, capacity, "");
    try {
        f();
        return NAMX_OK;
    } catch (const std::exception& e) {
        message(error, capacity, e.what());
    } catch (...) {
        message(error, capacity, "Unknown NAM exception");
    }
    return NAMX_FAILURE;
}
std::unique_ptr<namx_model> wrap(std::unique_ptr<nam::DSP> dsp) {
    if (!dsp || dsp->NumInputChannels() != 1 || dsp->NumOutputChannels() != 1) {
        throw std::runtime_error("Only mono NAM models are supported");
    }
    auto m = std::make_unique<namx_model>();
    const double rate = dsp->GetExpectedSampleRate();
    if (!std::isfinite(rate) || (rate > 0 && (rate < 8000 || rate > 384000))) {
        throw std::runtime_error("Invalid model sample rate");
    }
    m->info.sample_rate = rate > 0 ? rate : 48000;
    m->info.has_loudness = dsp->HasLoudness();
    if (m->info.has_loudness) {
        m->info.loudness_db = dsp->GetLoudness();
        if (!std::isfinite(m->info.loudness_db)) {
            throw std::runtime_error("Invalid model loudness");
        }
    }
    m->dsp = std::move(dsp);
    return m;
}
} // namespace
extern "C" {
int namx_model_load_pair(const char* path, namx_model** left, namx_model** right, char* error,
                         size_t capacity) noexcept {
    if (left) {
        *left = nullptr;
    }
    if (right) {
        *right = nullptr;
    }
    if (!path || !left || !right || left == right) {
        message(error, capacity, "Invalid load arguments");
        return NAMX_INVALID;
    }
    return control(error, capacity, [&] {
        const auto file =
            std::filesystem::path(std::u8string_view(reinterpret_cast<const char8_t*>(path)));
        if (std::filesystem::file_size(file) > 256ull * 1024 * 1024) {
            throw std::runtime_error("Model exceeds 256 MiB");
        }
        static std::once_flag initialized;
        std::call_once(initialized, [] {
            nam::activations::Activation::enable_fast_tanh();
        });
        nam::dspData data;
        auto l = wrap(nam::get_dsp(file, data));
        auto r = wrap(nam::get_dsp(data));
        *left = l.release();
        *right = r.release();
    });
}
int namx_model_info_get(const namx_model* m, namx_model_info* info) noexcept {
    if (!m || !info) {
        return NAMX_INVALID;
    }
    *info = m->info;
    return NAMX_OK;
}
int namx_model_prepare(namx_model* m, double rate, int frames, char* error,
                       size_t capacity) noexcept {
    if (!m || !std::isfinite(rate) || rate < 8000 || rate > 384000 || frames <= 0) {
        message(error, capacity, "Invalid preparation arguments");
        return NAMX_INVALID;
    }
    m->max_frames = 0;
    const int status = control(error, capacity, [&] {
        const bool convert = std::abs(rate - m->info.sample_rate) > 0.5;
        const double model_frames =
            convert ? std::ceil(frames * m->info.sample_rate / rate) + 1 : frames;
        if (model_frames > std::numeric_limits<int>::max()) {
            throw std::runtime_error("Block too large");
        }
        m->dsp->Reset(convert ? m->info.sample_rate : rate, static_cast<int>(model_frames));
        if (convert) {
            auto resampler = std::make_unique<namx::ModelResampler>(m->info.sample_rate);
            resampler->Reset(rate, frames);
            m->info.latency_samples = resampler->GetLatency();
            m->resampler = std::move(resampler);
        } else {
            m->resampler.reset();
            m->info.latency_samples = 0;
        }
        m->max_frames = frames;
    });
    m->faulted = status != NAMX_OK;
    return status;
}
void namx_model_destroy(namx_model* m) noexcept {
    delete m;
}
int namx_model_process(namx_model* m, float* input, float* output, int frames) noexcept {
    if (!m || frames < 0 || m->max_frames == 0 || frames > m->max_frames) {
        return NAMX_INVALID;
    }
    if (m->faulted) {
        return NAMX_FAULTED;
    }
    if (!frames) {
        return NAMX_OK;
    }
    if (!input || !output || input == output) {
        return NAMX_INVALID;
    }
    try {
        if (m->resampler) {
            m->resampler->ProcessBlock(&input, &output, frames,
                                       [m](float** in, float** out, int n) {
                                           m->dsp->process(in, out, n);
                                       });
        } else {
            m->dsp->process(&input, &output, frames);
        }
        return NAMX_OK;
    } catch (...) {
        m->faulted = true;
        return NAMX_FAULTED;
    }
}
}
