#include "backend_bridge.h"

#include <algorithm>
#include <atomic>
#include <cstring>

#include "../../src/dsp/IAudioBackend.h"
struct namx_backend : namx::IAudioBackend::Callback
{
    std::unique_ptr<namx::IAudioBackend> backend;
    void* context = nullptr;
    namx_audio_callback audio = nullptr;
    namx_prepare_callback prepare = nullptr;
    std::atomic<bool> ready{false};
    void on_audio(const float* in, float* l, float* r, size_t n) override {
        if (ready.load() && audio) {
            audio(context, in, l, r, n);
        } else {
            std::fill_n(l, n, 0);
            std::fill_n(r, n, 0);
        }
    }
    void on_buffer_size_changed(int frames) override {
        ready.store(prepare && prepare(context, backend->get_sample_rate(), frames) == 0);
    }
};
extern "C" {
namx_backend* namx_backend_create(const char* driver) {
    try {
        auto result = std::make_unique<namx_backend>();
        result->backend = namx::IAudioBackend::create(driver ? driver : "");
        return result->backend ? result.release() : nullptr;
    } catch (...) {
        return nullptr;
    }
}
void namx_backend_destroy(namx_backend* p) {
    if (p) {
        p->backend->stop();
        delete p;
    }
}
int namx_backend_start(namx_backend* p, const char* name, const char* input, const char* output,
                       void* context, namx_audio_callback audio, namx_prepare_callback prepare) {
    if (!p || !name || !audio || !prepare) {
        return 1;
    }
    try {
        p->context = context;
        p->audio = audio;
        p->prepare = prepare;
        return p->backend->start_with_devices(name, p, input ? input : "", output ? output : "") &&
                       p->ready.load()
                   ? 0
                   : (p->backend->stop(), 1);
    } catch (...) {
        p->backend->stop();
        return 1;
    }
}
void namx_backend_stop(namx_backend* p) {
    if (p) {
        p->backend->stop();
    }
}
double namx_backend_rate(namx_backend* p) {
    return p->backend->get_sample_rate();
}
int namx_backend_buffer(namx_backend* p) {
    return p->backend->get_buffer_size();
}
int namx_backend_running(namx_backend* p) {
    return p->backend->is_running();
}
int namx_backend_xruns(namx_backend* p) {
    return p->backend->xrun_count();
}
void namx_backend_reset_xruns(namx_backend* p) {
    p->backend->reset_xruns();
}
int namx_backend_latency(namx_backend* p) {
    return p->backend->io_latency_frames();
}
void namx_backend_exclusive(namx_backend* p, int on) {
    p->backend->set_exclusive_mode(on != 0);
}
int namx_backend_capability(namx_backend* p, int capability) {
    switch (capability) {
        case 0:
            return p->backend->supports_port_routing();
        case 1:
            return p->backend->supports_exclusive_mode();
        case 2:
            return p->backend->exclusive_active();
        case 3:
            return p->backend->has_control_panel();
        default:
            return 0;
    }
}
void namx_backend_panel(namx_backend* p) {
    p->backend->open_control_panel();
}
int namx_backend_restart(namx_backend* p) {
    return p->backend->take_restart_request();
}
void namx_backend_devices(namx_backend* p, int output, void* context,
                          namx_string_callback callback) {
    try {
        for (const auto& device : output ? p->backend->enumerate_output_devices()
                                         : p->backend->enumerate_input_devices()) {
            callback(context, device.id.c_str(), device.name.c_str());
        }
    } catch (...) {
    }
}
void namx_backend_connections(namx_backend* p, int port, void* context,
                              namx_string_callback callback) {
    try {
        auto c = p->backend->current_connections();
        const auto& list = port == 0   ? c.input_sources
                           : port == 1 ? c.output_l_dests
                                       : c.output_r_dests;
        for (const auto& name : list) {
            callback(context, name.c_str(), name.c_str());
        }
    } catch (...) {
    }
}
void namx_backend_connect(namx_backend* p, int port, const char* const* names, size_t n) {
    try {
        auto c = p->backend->current_connections();
        auto& list = port == 0 ? c.input_sources : port == 1 ? c.output_l_dests : c.output_r_dests;
        list.clear();
        for (size_t i = 0; i < n; ++i) {
            list.emplace_back(names[i]);
        }
        p->backend->apply_connections(c);
    } catch (...) {
    }
}
int namx_backend_has_port(namx_backend* p, const char* name) {
    try {
        return p->backend->has_port(name);
    } catch (...) {
        return 0;
    }
}
void namx_backend_status(namx_backend* p, char* buffer, size_t size) {
    if (!buffer || !size) {
        return;
    }
    buffer[0] = 0;
    try {
        const auto text = p->backend->status_string();
        const auto n = std::min(size - 1, text.size());
        std::memcpy(buffer, text.data(), n);
        buffer[n] = 0;
    } catch (...) {
    }
}
}
