// Golden-output test for the DSP effects: every effect renders a fixed synthetic
// signal with fixed settings, and a signature of the output must match the one
// recorded in tests/dsp-golden.txt. It guards refactors that must not change the sound
// (Phase 20: DelayLine, size_t indices, renames).
//
// The signature, per quarter second and channel: RMS, and the level and phase at
// 440.5 Hz (the test signal's main partial) and 2 kHz. Values must match within 0.1 %
// of that window's RMS. Not bit-exact on purpose: system math libraries round sinf,
// tanf… differently between versions (glibc 2.39 vs 2.44 changed tanf), which moves
// the output by ~1e-7 — while a one-sample shift moves the 440 Hz phase by ~6 %.
//
// When a change is MEANT to alter the sound, re-record the file (from the repo root):
//   NAM_GOLDEN_PRINT=1 build-test/DspGoldenTest | sed -n 's/^golden: //p' > tests/dsp-golden.txt
//
// Deterministic by construction: the input is a sum of sines with fixed envelopes,
// the IR is a fixed decaying cosine, and nothing reads the clock or random sources.
// The only file written is the IR, inside a QTemporaryDir.

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <format>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <numbers>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

#include <QFile>
#include <QTemporaryDir>
#include <QTest>

#include "ChorusProcessor.h"
#include "Common.h"
#include "CompressorProcessor.h"
#include "DelayProcessor.h"
#include "Denormals.h"
#include "DriveProcessor.h"
#include "DynamicWahProcessor.h"
#include "EQProcessor.h"
#include "FlangerProcessor.h"
#include "IRProcessor.h"
#include "NoiseGateProcessor.h"
#include "OutputLimiter.h"
#include "PhaserProcessor.h"
#include "ReverbProcessor.h"
#include "RotaryProcessor.h"
#include "Rt2Drive.h"
#include "TransposeProcessor.h"
#include "TremoloProcessor.h"
#include "TunerProcessor.h"
#include "VolumeProcessor.h"

namespace namx
{

static constexpr double SAMPLE_RATE = 48000.0;
static constexpr size_t TOTAL_FRAMES = 96000; // 2 s
// Irregular block sizes, cycled: exercises partial blocks and chunking.
static constexpr size_t BLOCK_SIZES[] = {128, 64, 37, 256, 1, 200};

// The signature: per window, per channel (L then R), these values.
static constexpr size_t WINDOWS = 8; // quarter seconds
static constexpr size_t WINDOW_FRAMES = TOTAL_FRAMES / WINDOWS;
static constexpr double PROBE_HZ[] = {440.5, 2000.0};
static constexpr size_t VALUES_PER_CHANNEL = 1 + 2 * std::size(PROBE_HZ); // RMS, re/im…
static constexpr size_t VALUES_PER_WINDOW = 2 * VALUES_PER_CHANNEL;
using Signature = vector<double>; // WINDOWS × VALUES_PER_WINDOW

// Allowed difference: 0.1 % of the window's RMS, and never below -120 dBFS (silence).
static constexpr double RELATIVE_TOLERANCE = 1e-3;
static constexpr double ABSOLUTE_TOLERANCE = 1e-6;

// Guitar-like test signal: plucks every 0.5 s on two partials, silent for the last
// quarter of each second (so the gate and the reverb/delay tails get exercised).
static float input_left(size_t frame) {
    const double t = static_cast<double>(frame) / SAMPLE_RATE;
    const double in_second = std::fmod(t, 1.0);
    if (in_second >= 0.75) {
        return 0.0f;
    }
    const double since_pluck = std::fmod(t, 0.5);
    const double envelope = std::exp(-since_pluck * 6.0);
    const double two_pi = 2.0 * std::numbers::pi;
    const double x = 0.3 * std::sin(two_pi * 110.0 * t) + 0.15 * std::sin(two_pi * 440.5 * t);
    return static_cast<float>(envelope * x);
}

// A different right channel, for the stereo-input cases.
static float input_right(size_t frame) {
    const double t = static_cast<double>(frame) / SAMPLE_RATE;
    const double two_pi = 2.0 * std::numbers::pi;
    return static_cast<float>(0.25 * std::sin(two_pi * 165.0 * t) * std::exp(-std::fmod(t, 0.7)));
}

// Running sums for one window of one channel.
struct WindowSums
{
    double squares = 0.0;
    array<double, std::size(PROBE_HZ)> re{}, im{};

    void add(const float* samples, size_t first_frame, size_t count) {
        for (size_t i = 0; i < count; ++i) {
            const double x = samples[i];
            const double t = static_cast<double>(first_frame + i) / SAMPLE_RATE;
            squares += x * x;
            for (size_t k = 0; k < std::size(PROBE_HZ); ++k) {
                const double phase = 2.0 * std::numbers::pi * PROBE_HZ[k] * t;
                re[k] += x * std::cos(phase);
                im[k] += x * std::sin(phase);
            }
        }
    }

    // RMS, then each probe's re/im as an amplitude (a full-scale sine there → 1).
    void append_to(Signature& signature) const {
        const auto frames = static_cast<double>(WINDOW_FRAMES);
        signature.push_back(std::sqrt(squares / frames));
        for (size_t k = 0; k < std::size(PROBE_HZ); ++k) {
            signature.push_back(2.0 * re[k] / frames);
            signature.push_back(2.0 * im[k] / frames);
        }
    }
};

// Runs `process` over the whole signal in irregular blocks and returns the signature.
// Halfway through, `on_halfway` runs (used to exercise reset()).
static Signature render(bool stereo_input,
                        const std::function<void(float*, float*, size_t)>& process,
                        const std::function<void()>& on_halfway = {}) {
    Signature signature;
    WindowSums sums_left, sums_right;
    vector<float> left(256);
    vector<float> right(256);
    size_t frame = 0;
    size_t block = 0;
    bool halfway_done = false;
    while (frame < TOTAL_FRAMES) {
        const size_t frames =
            std::min(BLOCK_SIZES[block % std::size(BLOCK_SIZES)], TOTAL_FRAMES - frame);
        for (size_t i = 0; i < frames; ++i) {
            left[i] = input_left(frame + i);
            right[i] = stereo_input ? input_right(frame + i) : left[i];
        }
        process(left.data(), right.data(), frames);
        // Blocks may straddle a window boundary: split them there.
        for (size_t done = 0; done < frames;) {
            const size_t start = frame + done;
            const size_t chunk = std::min(frames - done, WINDOW_FRAMES - start % WINDOW_FRAMES);
            sums_left.add(left.data() + done, start, chunk);
            sums_right.add(right.data() + done, start, chunk);
            done += chunk;
            if ((start + chunk) % WINDOW_FRAMES == 0) {
                sums_left.append_to(signature);
                sums_right.append_to(signature);
                sums_left = {};
                sums_right = {};
            }
        }
        frame += frames;
        ++block;
        if (!halfway_done && frame >= TOTAL_FRAMES / 2) {
            halfway_done = true;
            if (on_halfway) {
                on_halfway();
            }
        }
    }
    return signature;
}

// Renders one effect, with a reset() halfway through.
static Signature render_effect(EffectBase& fx, bool stereo_input) {
    fx.set_sample_rate(SAMPLE_RATE);
    fx.set_enabled(true);
    return render(
        stereo_input,
        [&fx, stereo_input](float* left, float* right, size_t frames) {
            fx.process(left, right, frames, stereo_input);
        },
        [&fx] {
            fx.reset();
        });
}

// 16-bit mono WAV with a fixed decaying-cosine impulse response.
static bool write_ir(const QString& path, double decay_samples, double frequency) {
    constexpr std::uint32_t LENGTH = 2048;
    vector<std::int16_t> samples(LENGTH);
    for (std::uint32_t n = 0; n < LENGTH; ++n) {
        const double value =
            (n == 0 ? 0.5 : 0.0) + 0.4 * std::exp(-n / decay_samples) * std::cos(frequency * n);
        samples[n] = static_cast<std::int16_t>(std::lround(value * 32767.0));
    }
    QFile file(path);
    if (!file.open(QIODevice::WriteOnly)) {
        return false;
    }
    auto put_u32 = [&file](std::uint32_t v) {
        file.write(reinterpret_cast<const char*>(&v), 4); // little-endian hosts only
    };
    auto put_u16 = [&file](std::uint16_t v) {
        file.write(reinterpret_cast<const char*>(&v), 2);
    };
    const std::uint32_t data_bytes = LENGTH * 2;
    file.write("RIFF", 4);
    put_u32(36 + data_bytes);
    file.write("WAVEfmt ", 8);
    put_u32(16);
    put_u16(1); // PCM
    put_u16(1); // mono
    put_u32(48000);
    put_u32(48000 * 2);
    put_u16(2);
    put_u16(16);
    file.write("data", 4);
    put_u32(data_bytes);
    file.write(reinterpret_cast<const char*>(samples.data()), data_bytes);
    return true;
}

// Effect configurations rendered by the cases below.
// The NS-2: opening near the top of its range so the test signal's quiet parts close it,
// Decay about 3:00.
static unique_ptr<NoiseGateProcessor> make_gate_ns2() {
    auto fx = make_unique<NoiseGateProcessor>();
    fx->set_threshold(-40.0f);
    fx->set_release(220.0f);
    return fx;
}

// The CS-3 type: Sustain about 12:00, a fast Attack (short recovery), Tone brighter, some
// Level; the test signal's swells cross the ceiling.
static unique_ptr<CompressorProcessor> make_compressor_cs3() {
    auto fx = make_unique<CompressorProcessor>();
    fx->set_threshold(-38.0f);
    fx->set_release(cs3::release_from_recovery(62.0f)); // the pedal's Attack at 3:00
    fx->set_tone_pct(70.0f);
    fx->set_makeup(10.0f);
    return fx;
}

// The AW-3 types: Sens 3:00, Manual 12:00, Decay a little short of noon.
static unique_ptr<DynamicWahProcessor> make_wah_aw3(int type) {
    auto fx = make_unique<DynamicWahProcessor>();
    fx->set_type(type);
    fx->set_sensitivity_pct(80.0f);
    fx->set_position_pct(50.0f);
    fx->set_decay_pct(40.0f);
    return fx;
}

// The BF-3 types: Standard at the pedal's 12:00 Depth with Res up; Ultra with Manual long, Depth
// and Res high and a fast Rate (the smoothing at work); the test signal reaches the clip. The
// knobs at pedal positions, through the conversions.
static unique_ptr<FlangerProcessor> make_flanger_bf3(int type, bool fast) {
    auto fx = make_unique<FlangerProcessor>();
    fx->set_type(type);
    fx->set_depth_pct(100.0f * bf3::depth_from_pedal(0.5f));
    fx->set_feedback_pct(100.0f * bf3::feedback_from_pedal(80.0f / 99.0f));
    if (fast) {
        fx->set_rate_hz(2.0f);
        fx->set_depth_pct(100.0f * bf3::depth_from_pedal(0.9f));
        fx->set_manual_ms(bf3::manual_ms_from_pedal(0.2f));
        fx->set_feedback_pct(100.0f * bf3::feedback_from_pedal(95.0f / 99.0f));
    }
    return fx;
}

// The PH-3 types, one per code path: 8 Stage with Res (the loop through the parked
// section), 12 Stage (the twin passes), Rise in stereo (the ladder, half a spacing apart),
// Step at a fast Rate (several holds in the signal).
static unique_ptr<PhaserProcessor> make_phaser_ph3(int type, bool stereo) {
    auto fx = make_unique<PhaserProcessor>();
    fx->set_type(type);
    fx->set_stereo_mode(stereo);
    fx->set_rate_hz(type == PhaserProcessor::PH3_STEP ? 4.0f : 1.0f);
    fx->set_depth_pct(100.0f * ph3::depth_from_pedal(0.8f)); // the pedal's Depth at 3:00
    const bool res = type == PhaserProcessor::PH3_4_STAGE || type == PhaserProcessor::PH3_8_STAGE;
    const ph3::Voicing& v = ph3::voicing(type - PhaserProcessor::FIRST_TYPE);
    fx->set_feedback_pct(res ? 100.0f * ph3::feedback_from_pedal(v, 70.0f / 90.0f) : 0.0f);
    return fx;
}

// The rotary speaker (the RT-2): Mode I slow in stereo (both microphones) and fast in mono
// (the Doppler at its widest), and Modes II and III with Drive at 12:00 in stereo (the Drive
// with its low-pass after the curve, and round it).
static unique_ptr<RotaryProcessor>
make_rotary(bool fast, bool stereo, int type = RotaryProcessor::MODE_I, float drive = 0.0f) {
    auto fx = make_unique<RotaryProcessor>();
    fx->set_fast(fast);
    fx->set_stereo_mode(stereo);
    fx->set_type(type);
    fx->set_drive_pct(drive);
    return fx;
}

static unique_ptr<DriveProcessor> make_drive() {
    auto fx = make_unique<DriveProcessor>();
    fx->set_drive_pct(70.0f);
    // Recorded with these two (the constructor's defaults at the time; they now
    // follow Constants.h, like the card).
    fx->set_tone_pct(50.0f);
    fx->set_level(0.0f);
    return fx;
}

// The GE-7: a mixed setting (boosts, cuts, the top shelf down, Level up, two bands moved) and
// the Low Cut.
static unique_ptr<EQProcessor> make_eq_ge7() {
    auto fx = make_unique<EQProcessor>();
    const std::array<double, 8> sliders{-5.0, 10.0, 0.0, -10.0, 5.0, 15.0, -15.0, 5.0};
    for (size_t i = 0; i < sliders.size(); ++i) {
        fx->set_slider(i, sliders[i]);
    }
    fx->set_frequency(1, 250.0);
    fx->set_frequency(4, 1100.0);
    fx->set_cut(EQProcessor::Cut::LOW, 80.0);
    return fx;
}

// The CE-5 type: mono mode with the filters open, and stereo mode (the right side's sweep half
// a cycle behind) with both filters part-way down, deeper and faster; the test signal reaches
// both clips. Depth and Level at the pedal's 12:00 / 3:00 and 5:00.
static unique_ptr<ChorusProcessor> make_chorus_ce5(bool stereo) {
    auto fx = make_unique<ChorusProcessor>();
    fx->set_stereo_mode(stereo);
    fx->set_level_db(ce5::level_db_from_pedal(1.0f));
    fx->set_depth_pct(100.0f * ce5::depth_from_pedal(0.5f));
    if (stereo) {
        fx->set_rate_hz(2.0f);
        fx->set_depth_pct(100.0f * ce5::depth_from_pedal(0.8f));
        fx->set_low_cut_hz(ce5::low_hz_from_pedal(0.5f));
        fx->set_high_cut_hz(ce5::high_hz_from_pedal(0.4f));
    }
    return fx;
}

static unique_ptr<TremoloProcessor> make_tremolo_tr2(bool stereo) {
    auto fx = make_unique<TremoloProcessor>();
    // Wave up with Depth short of full: the dip's floor and the squareness at this rate.
    fx->set_rate_hz(7.0f);
    fx->set_depth_pct(60.0f);
    fx->set_wave_pct(85.0f);
    fx->set_stereo_mode(stereo);
    return fx;
}

// A DD-8 type, high Feedback and Level so the voicing's loop, clip and LFO all show; the
// test signal's peaks (~-7 dBFS) reach the clip.
static unique_ptr<DelayProcessor> make_delay_dd8(int type, bool stereo) {
    auto fx = make_unique<DelayProcessor>();
    fx->set_type(type);
    fx->set_stereo_mode(stereo);
    fx->set_time(180.0f);
    fx->set_right_time(270.0f);
    fx->set_feedback_pct(65.0f);
    fx->set_level_db(0.0f);
    return fx;
}

// An RV-6 type, Stereo on (A and B), Level, Tone and Time off noon so their laws count.
static unique_ptr<ReverbProcessor> make_reverb_rv6(ReverbProcessor::Type type) {
    auto fx = make_unique<ReverbProcessor>();
    fx->set_type(static_cast<int>(type));
    fx->set_stereo_mode(true);
    fx->set_mix_pct(70.0f);
    fx->set_damping_pct(35.0f);
    fx->set_room_size_pct(60.0f);
    return fx;
}

static unique_ptr<TransposeProcessor> make_transpose_down() {
    auto fx = make_unique<TransposeProcessor>();
    fx->set_semitones(-2.0f);
    return fx;
}

static unique_ptr<TransposeProcessor> make_transpose_up() {
    auto fx = make_unique<TransposeProcessor>();
    fx->set_semitones(12.0f);
    fx->set_mix_pct(50.0f);
    return fx;
}

static unique_ptr<VolumeProcessor> make_volume() {
    auto fx = make_unique<VolumeProcessor>();
    fx->set_position_pct(40.0f);
    return fx;
}

// Both cabinet slots loaded with the generated IRs; null if a load fails.
static unique_ptr<IRProcessor> make_cabinet(const QString& ir_a, const QString& ir_b) {
    auto fx = make_unique<IRProcessor>();
    fx->set_sample_rate(SAMPLE_RATE);
    const bool loaded = fx->load(ir_a.toStdString()) && fx->load_b(ir_b.toStdString());
    fx->reclaim_retired(true);
    fx->set_blend_pct(35.0f);
    fx->set_pan(1, 60.0f);
    return loaded ? std::move(fx) : nullptr;
}

// The limiter fed 18 dB hot, so it actually limits.
static void drive_and_limit(OutputLimiter& limiter, float* left, float* right, size_t frames) {
    for (size_t i = 0; i < frames; ++i) {
        left[i] *= 8.0f;
        right[i] *= 8.0f;
    }
    limiter.process(left, right, frames);
}

static Signature render_limiter() {
    OutputLimiter limiter;
    limiter.set_sample_rate(SAMPLE_RATE);
    limiter.set_enabled(true);
    return render(false, [&limiter](float* left, float* right, size_t frames) {
        drive_and_limit(limiter, left, right, frames);
    });
}

// One line per case: the name, then the signature's values.
static std::map<string, Signature> read_golden(const char* path) {
    std::map<string, Signature> table;
    std::ifstream file(path);
    string line;
    while (std::getline(file, line)) {
        std::istringstream fields(line);
        string name;
        fields >> name;
        Signature values;
        for (double value = 0.0; fields >> value;) {
            values.push_back(value);
        }
        if (!name.empty()) {
            table[name] = std::move(values);
        }
    }
    return table;
}

class DspGoldenTest : public QObject
{
    Q_OBJECT

private slots:
    void initTestCase();
    void effects_data();
    void effects();
    void mono_to_stereo_edge();
    void shimmer_streaming();
    void tuner_detects_pitch();
    void rotary_drive_leaves_clean_quietly();

private:
    using Case = std::function<Signature()>;
    std::map<string, Case> cases;
    std::map<string, Signature> golden; // from tests/dsp-golden.txt
    QTemporaryDir temp_dir;
    bool print_mode = false;
};

void DspGoldenTest::initTestCase() {
    enable_flush_to_zero(); // same MXCSR as the backends' audio threads
    print_mode = qEnvironmentVariableIsSet("NAM_GOLDEN_PRINT");
    golden = read_golden(NAM_GOLDEN_FILE);
    QVERIFY2(print_mode || !golden.empty(), "no golden signatures in " NAM_GOLDEN_FILE);
    QVERIFY(temp_dir.isValid());
    const QString ir_a = temp_dir.filePath("ir_a.wav");
    const QString ir_b = temp_dir.filePath("ir_b.wav");
    QVERIFY(write_ir(ir_a, 120.0, 0.21));
    QVERIFY(write_ir(ir_b, 300.0, 0.05));

    // Each effect: once with mono input, once with stereo input.
    auto both = [this](const string& name, auto make) {
        for (const bool stereo_input : {false, true}) {
            cases[name + (stereo_input ? "/stereo" : "/mono")] = [make, stereo_input, name] {
                auto fx = make();
                if (!fx) {
                    qFatal("%s: the effect could not be built (an IR failed to load?)",
                           name.c_str());
                }
                return render_effect(*fx, stereo_input);
            };
        }
    };

    both("gate-ns2", &make_gate_ns2);
    both("compressor-cs3", &make_compressor_cs3);
    both("wah-aw3-up", [] {
        return make_wah_aw3(DynamicWahProcessor::AW3_UP);
    });
    both("wah-aw3-down", [] {
        return make_wah_aw3(DynamicWahProcessor::AW3_DOWN);
    });
    both("wah-aw3-sharp", [] {
        return make_wah_aw3(DynamicWahProcessor::AW3_SHARP);
    });
    both("wah-aw3-pedal", [] {
        return make_wah_aw3(DynamicWahProcessor::AW3_PEDAL);
    });
    both("flanger-bf3-standard", [] {
        return make_flanger_bf3(FlangerProcessor::BF3_STANDARD, false);
    });
    both("flanger-bf3-ultra-fast", [] {
        return make_flanger_bf3(FlangerProcessor::BF3_ULTRA, true);
    });
    both("flanger-bf3-stereo", [] {
        auto fx = make_flanger_bf3(FlangerProcessor::BF3_STANDARD, true);
        fx->set_stereo_mode(true);
        return fx;
    });
    both("phaser-ph3-4-res", [] {
        return make_phaser_ph3(PhaserProcessor::PH3_4_STAGE, false);
    });
    both("phaser-ph3-8-res", [] {
        return make_phaser_ph3(PhaserProcessor::PH3_8_STAGE, false);
    });
    both("phaser-ph3-12", [] {
        return make_phaser_ph3(PhaserProcessor::PH3_12_STAGE, false);
    });
    both("phaser-ph3-rise-stereo", [] {
        return make_phaser_ph3(PhaserProcessor::PH3_RISE, true);
    });
    both("phaser-ph3-step", [] {
        return make_phaser_ph3(PhaserProcessor::PH3_STEP, false);
    });
    both("rotary-slow-stereo", [] {
        return make_rotary(false, true);
    });
    both("rotary-fast", [] {
        return make_rotary(true, false);
    });
    both("rotary-m2-drive", [] {
        return make_rotary(false, true, RotaryProcessor::MODE_II, 50.0f);
    });
    both("rotary-m3-drive", [] {
        return make_rotary(false, true, RotaryProcessor::MODE_III, 50.0f);
    });
    both("drive", &make_drive);
    both("eq-ge7", &make_eq_ge7);
    both("chorus-ce5", [] {
        return make_chorus_ce5(false);
    });
    both("chorus-ce5-stereo-filters", [] {
        return make_chorus_ce5(true);
    });
    both("tremolo-tr2", [] {
        return make_tremolo_tr2(false);
    });
    both("tremolo-tr2-stereo", [] {
        return make_tremolo_tr2(true);
    });
    for (int type = DelayProcessor::FIRST_TYPE; type <= DelayProcessor::LAST_TYPE; ++type) {
        both("delay-dd8-" + std::to_string(type), [type] {
            return make_delay_dd8(type, false);
        });
    }
    both("delay-dd8-tape-stereo", [] {
        return make_delay_dd8(DelayProcessor::DD8_TAPE, true);
    });
    for (int type = ReverbProcessor::FIRST_TYPE; type <= ReverbProcessor::LAST_TYPE; ++type) {
        both("reverb-rv6-" + std::to_string(type), [type] {
            return make_reverb_rv6(static_cast<ReverbProcessor::Type>(type));
        });
    }
    both("transpose-down", &make_transpose_down);
    both("transpose-up", &make_transpose_up);
    both("volume", &make_volume);
    both("cabinet", [ir_a, ir_b] {
        return make_cabinet(ir_a, ir_b);
    });

    cases["limiter"] = &render_limiter;
}

void DspGoldenTest::effects_data() {
    QTest::addColumn<QString>("name");
    for (const auto& [name, run] : cases) {
        QTest::newRow(name.c_str()) << QString::fromStdString(name);
    }
}

void DspGoldenTest::effects() {
    QFETCH(QString, name);
    const Signature actual = cases.at(name.toStdString())();
    QCOMPARE(actual.size(), WINDOWS * VALUES_PER_WINDOW);
    if (print_mode) {
        // std::format, not printf: always a decimal point, whatever the locale.
        string line = "golden: " + name.toStdString();
        for (const double value : actual) {
            line += std::format(" {:.9g}", value);
        }
        std::printf("%s\n", line.c_str());
        return;
    }
    const auto expected = golden.find(name.toStdString());
    QVERIFY2(expected != golden.end(), "no golden signature recorded for this case");
    QCOMPARE(expected->second.size(), actual.size());
    for (size_t i = 0; i < actual.size(); ++i) {
        const size_t window = i / VALUES_PER_WINDOW;
        const size_t channel = i % VALUES_PER_WINDOW / VALUES_PER_CHANNEL; // 0 = L, 1 = R
        const size_t value = i % VALUES_PER_CHANNEL; // 0 = RMS, then probe re/im
        const size_t rms_index = i - value;
        const double tolerance =
            ABSOLUTE_TOLERANCE + RELATIVE_TOLERANCE * expected->second[rms_index];
        const double difference = std::abs(actual[i] - expected->second[i]);
        QVERIFY2(difference <= tolerance,
                 qPrintable(QString("window %1, %2, value %3: %4, recorded %5")
                                .arg(window)
                                .arg(channel == 0 ? "L" : "R")
                                .arg(value)
                                .arg(actual[i], 0, 'g', 9)
                                .arg(expected->second[i], 0, 'g', 9)));
    }
}

// The measured model runs its filters on a 48 kHz clock, including when a host block
// ends inside a partition. Changing knob cells during a release must be repeatable
// after reset at the same sample, regardless of the host's callback sizes.
void DspGoldenTest::shimmer_streaming() {
    auto fx = make_reverb_rv6(ReverbProcessor::Type::RV6_SHIMMER);
    fx->set_enabled(true);
    for (const int rate : {44100, 48000, 96000}) {
        fx->set_sample_rate(rate);
        const size_t frames = static_cast<size_t>(rate / 2) + 37;
        const size_t change = frames / 3;
        auto render = [&](bool irregular) {
            std::array<vector<float>, 2> audio{vector<float>(frames), vector<float>(frames)};
            for (size_t i = 0; i < 2000; ++i) {
                audio[0][i] = input_left(i);
            }
            fx->set_mix_pct(65);
            fx->set_room_size_pct(35);
            fx->set_damping_pct(64);
            fx->process(audio[0].data(), audio[1].data(), 0, false);
            fx->reset();
            for (size_t i = 0, block = 0; i < frames; ++block) {
                if (i == change) {
                    fx->set_room_size_pct(81);
                    fx->set_damping_pct(17);
                }
                const size_t n =
                    std::min(irregular ? BLOCK_SIZES[block % std::size(BLOCK_SIZES)] : size_t{256},
                             (i < change ? change : frames) - i);
                fx->process(audio[0].data() + i, audio[1].data() + i, n, false);
                i += n;
            }
            return audio;
        };
        const auto uniform = render(false);
        QVERIFY(uniform == render(true));
        QVERIFY(uniform[0] != uniform[1]);
        for (const auto& side : uniform) {
            QVERIFY(
                std::any_of(side.begin() + static_cast<ptrdiff_t>(change), side.end(), [](float x) {
                    return std::abs(x) > 0.00001f;
                }));
        }
        fx->set_mix_pct(0);
        float left = .25f, right = -.125f;
        fx->process(&left, &right, 0, true);
        fx->reset();
        fx->process(&left, &right, 1, true);
        QCOMPARE(left, .25f);
        QCOMPARE(right, -.125f);
        fx->set_type(static_cast<int>(ReverbProcessor::Type::RV6_PLATE));
        fx->process(&left, &right, 1, true);
        fx->set_type(static_cast<int>(ReverbProcessor::Type::RV6_SHIMMER));
        fx->set_mix_pct(100);
        std::array<float, 4096> l{}, r{}, silence{};
        fx->process(l.data(), r.data(), l.size(), false);
        QVERIFY(l == silence && r == silence);
    }
}

// The tuner's output is a passthrough; what matters is its pitch readout. Its
// detector runs on a worker thread, so wait (bounded) for a steady reading. A
// 5-string bass's low B and E (below the old 50 Hz floor) and a guitar's A, each
// with harmonics over the fundamental like a string, at 48 and 96 kHz.
void DspGoldenTest::tuner_detects_pitch() {
    struct Case
    {
        double rate;
        double hz;
    };
    for (const Case c : {Case{SAMPLE_RATE, 30.868}, Case{SAMPLE_RATE, 41.203},
                         Case{SAMPLE_RATE, 110.0}, Case{96000.0, 30.868}, Case{96000.0, 110.0}}) {
        TunerProcessor tuner;
        tuner.set_sample_rate(c.rate);
        tuner.set_enabled(true);
        vector<float> block(256);
        size_t frame = 0;
        float pitch = 0.0f;
        const auto cents = [&] {
            return pitch > 0.0f ? 1200.0 * std::log2(pitch / c.hz) : 1e9;
        };
        for (int attempt = 0; attempt < 200 && std::abs(cents()) > 1.0; ++attempt) {
            for (int b = 0; b < 20; ++b) {
                for (float& sample : block) {
                    const double phase =
                        2.0 * std::numbers::pi * c.hz * static_cast<double>(frame++) / c.rate;
                    sample =
                        static_cast<float>(0.15 * std::sin(phase) + 0.12 * std::sin(2 * phase) +
                                           0.08 * std::sin(3 * phase));
                }
                tuner.process(block.data(), block.data(), block.size(), false);
            }
            QTest::qWait(10);
            pitch = tuner.get_last_pitch();
        }
        QVERIFY2(std::abs(cents()) <= 1.0,
                 qPrintable(QString("%1 Hz at %2: read %3").arg(c.hz).arg(c.rate).arg(pitch)));
    }
}

// Modes I and II take the Rotary's Drive out of the path at 7:00. Turning the knob up from
// there must not burst: the clean path once shared the Drive's oversampler, and the clean
// signal held in it came out of the Drive's +30 dB at 0.1 (a peak of 10 on a 0.5 tone).
void DspGoldenTest::rotary_drive_leaves_clean_quietly() {
    for (const int mode : {0, 1}) {
        rt2::Drive drive;
        drive.prepare(SAMPLE_RATE);
        float peak = 0.0f;
        size_t frame = 0;
        for (int block = 0; block < 40; ++block) {
            drive.set(mode, block < 20 ? 0.0f : 0.1f);
            for (int i = 0; i < 256; ++i) {
                const double t = static_cast<double>(frame++) / SAMPLE_RATE;
                const float x =
                    static_cast<float>(0.5 * std::sin(2.0 * std::numbers::pi * 110.0 * t));
                peak = std::max(peak, std::abs(drive.process(x)));
            }
        }
        QVERIFY2(peak < 0.55f, qPrintable(QString("mode %1: peak %2").arg(mode).arg(peak)));
    }
}

// Review item 19: after mono blocks (only the left channel's state advanced), the
// first stereo block must find the right channel in line with the left — for the
// effects whose state is copied exactly, identical L and R input then give identical
// output, not a cold or stale right channel.
void DspGoldenTest::mono_to_stereo_edge() {
    const std::map<string, std::function<unique_ptr<EffectBase>()>> makers = {
        {"gate-ns2", make_gate_ns2},
        {"compressor", make_compressor_cs3},
        {"wah",
         [] {
             return make_wah_aw3(DynamicWahProcessor::AW3_UP);
         }},
        {"flanger",
         [] {
             return make_flanger_bf3(FlangerProcessor::BF3_STANDARD, false);
         }},
        {"phaser",
         [] {
             return make_phaser_ph3(PhaserProcessor::PH3_8_STAGE, false);
         }},
        {"eq-ge7", make_eq_ge7},
        {"chorus",
         [] {
             return make_chorus_ce5(false);
         }},
        {"transpose", make_transpose_up}, // BUGS.md 06
        {"delay",
         [] {
             return make_delay_dd8(DelayProcessor::DD8_STANDARD, false);
         }},
    };
    constexpr size_t FRAMES = 128;
    constexpr size_t STEREO_BLOCKS = 30; // a right channel of its own first: a tail to go stale
    constexpr size_t MONO_BLOCKS = 60; // 160 ms: tails and envelopes well under way
    vector<float> left(FRAMES), right(FRAMES);
    for (const auto& [name, make] : makers) {
        unique_ptr<EffectBase> fx = make();
        fx->set_sample_rate(SAMPLE_RATE);
        fx->set_enabled(true);
        fx->set_stereo_mode(false);
        size_t frame = 0;
        for (size_t b = 0; b < STEREO_BLOCKS; ++b, frame += FRAMES) {
            for (size_t i = 0; i < FRAMES; ++i) {
                left[i] = input_left(frame + i);
                right[i] = 3.0f * input_right(frame + i);
            }
            fx->process(left.data(), right.data(), FRAMES, true);
        }
        for (size_t b = 0; b < MONO_BLOCKS; ++b, frame += FRAMES) {
            for (size_t i = 0; i < FRAMES; ++i) {
                left[i] = input_left(frame + i);
            }
            fx->process(left.data(), right.data(), FRAMES, false);
        }
        for (size_t i = 0; i < FRAMES; ++i) {
            left[i] = right[i] = input_left(frame + i);
        }
        fx->process(left.data(), right.data(), FRAMES, true);
        float worst = 0.0f;
        for (size_t i = 0; i < FRAMES; ++i) {
            worst = std::max(worst, std::abs(left[i] - right[i]));
        }
        QVERIFY2(worst < 1e-5f,
                 qPrintable(QString("%1: L and R differ by %2 on the first stereo block")
                                .arg(name.c_str())
                                .arg(static_cast<double>(worst))));
    }

    // Stereo turned back on (mono in, stereo out) after mono blocks: the right side starts
    // from the left's state, not an old tail (BUGS.md 05). The Delay with equal times repeats
    // the same on both sides, so L and R must match.
    auto fx = make_delay_dd8(DelayProcessor::DD8_STANDARD, false);
    fx->set_right_time(180.0f);
    fx->set_sample_rate(SAMPLE_RATE);
    fx->set_enabled(true);
    size_t frame = 0;
    for (size_t b = 0; b < STEREO_BLOCKS; ++b, frame += FRAMES) {
        for (size_t i = 0; i < FRAMES; ++i) {
            left[i] = input_left(frame + i);
            right[i] = 3.0f * input_right(frame + i);
        }
        fx->process(left.data(), right.data(), FRAMES, true);
    }
    for (size_t b = 0; b < MONO_BLOCKS; ++b, frame += FRAMES) {
        for (size_t i = 0; i < FRAMES; ++i) {
            left[i] = input_left(frame + i);
        }
        fx->process(left.data(), right.data(), FRAMES, false);
    }
    fx->set_stereo_mode(true);
    float worst = 0.0f;
    for (size_t b = 0; b < 10; ++b, frame += FRAMES) {
        for (size_t i = 0; i < FRAMES; ++i) {
            left[i] = right[i] = input_left(frame + i); // mono input: the same on both
        }
        fx->process(left.data(), right.data(), FRAMES, false);
        for (size_t i = 0; i < FRAMES; ++i) {
            worst = std::max(worst, std::abs(left[i] - right[i]));
        }
    }
    QVERIFY2(worst < 1e-5f, qPrintable(QString("delay: Stereo back on, L and R differ by %1")
                                           .arg(static_cast<double>(worst))));
}

} // namespace namx

QTEST_GUILESS_MAIN(namx::DspGoldenTest)
#include "DspGoldenTest.moc"
