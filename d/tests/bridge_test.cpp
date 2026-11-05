#include <array>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>

#include <NAM/get_dsp.h>

#include "nam_bridge.h"
#define CHECK(x) \
    do { \
        if (!(x)) \
            throw std::runtime_error(#x); \
    } while (0)

namespace {

// A new directory of the test's own (it removes nothing it didn't make), removed however the
// test ends: main catches every failure, so the stack unwinds to here.
struct TemporaryDirectory
{
    std::filesystem::path path =
        std::filesystem::temp_directory_path() /
        ("namx-bridge-test-" +
         std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));

    TemporaryDirectory() {
        CHECK(std::filesystem::create_directory(path));
    }
    ~TemporaryDirectory() {
        std::error_code ignored;
        std::filesystem::remove_all(path, ignored);
    }
    TemporaryDirectory(const TemporaryDirectory&) = delete;
    TemporaryDirectory& operator=(const TemporaryDirectory&) = delete;
};

void run() {
    const TemporaryDirectory directory;
    const auto path = directory.path / "linear.nam";
    std::ofstream(path)
        << R"({"version":"0.5.4","architecture":"Linear","config":{"receptive_field":2,"bias":false},"weights":[0.25,0.75],"sample_rate":48000})";
    namx_model *l = nullptr, *r = nullptr;
    char error[256];
    if (namx_model_load_pair(path.c_str(), &l, &r, error, sizeof error)) {
        throw std::runtime_error(error);
    }
    CHECK(namx_model_prepare(l, 48000, 64, error, sizeof error) == 0);
    CHECK(namx_model_prepare(r, 48000, 64, error, sizeof error) == 0);
    auto direct = nam::get_dsp(path);
    direct->Reset(48000, 64);
    std::array<float, 64> input{}, copy{}, output{}, reference{}, silence{};
    for (int block = 0; block < 10; ++block) {
        for (int i = 0; i < 64; ++i) {
            input[i] = std::sin(float(i + block * 64));
        }
        copy = input;
        float* in = copy.data();
        float* out = reference.data();
        direct->process(&in, &out, 64);
        CHECK(namx_model_process(l, input.data(), output.data(), 64) == 0);
        CHECK(output == reference);
        CHECK(namx_model_process(r, silence.data(), output.data(), 64) == 0);
        for (float value : output) {
            CHECK(value == 0);
        }
    }
    CHECK(namx_model_process(l, input.data(), output.data(), 65) == NAMX_INVALID);
    CHECK(namx_model_process(l, nullptr, nullptr, 0) == 0);
    namx_model_destroy(l);
    namx_model_destroy(r);
    std::filesystem::remove(path);
    CHECK(namx_model_load_pair(path.c_str(), &l, &r, error, sizeof error) != 0);
    CHECK(!l && !r && error[0]);
}

} // namespace

int main() {
    try {
        run();
    } catch (const std::exception& failure) {
        std::cerr << "FAILED: " << failure.what() << '\n';
        return 1;
    }
    return 0;
}
