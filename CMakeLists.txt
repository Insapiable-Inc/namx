cmake_minimum_required(VERSION 3.20) # CXX_STANDARD 23
project(namx VERSION 0.0.2 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# A bare `cmake -S . -B build` is a Release build: an unset type compiles without
# optimization or SIMD, several times slower than the budget, with no warning.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type (Release, Debug, RelWithDebInfo)" FORCE)
endif()

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_AUTOUIC ON)

# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------

find_package(Qt6 REQUIRED COMPONENTS Core Widgets)

# JACK is the Linux audio backend. On Windows we use WASAPI via the system
# DLLs (ole32, mmdevapi) — no external package needed.
if(NOT WIN32)
    find_package(PkgConfig REQUIRED)
    pkg_check_modules(JACK REQUIRED jack)
    # MIDI input: the ALSA sequencer (Phase 16).
    pkg_check_modules(ALSA REQUIRED alsa)
endif()

# Code dependencies are git submodules under external/ (Qt, JACK and ALSA come from the OS).
# The NAM core brings its own: Eigen, nlohmann/json, AudioDSPTools.
set(EXTERNAL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/external")
set(NAM_ROOT "${EXTERNAL_DIR}/NeuralAmpModelerCore")
set(NAM_DEPS_PATH "${NAM_ROOT}/Dependencies")
if(NOT EXISTS "${NAM_ROOT}/NAM/dsp.h")
    message(FATAL_ERROR "Submodules missing: run  git submodule update --init --recursive")
endif()

file(GLOB_RECURSE NAM_SOURCES
    "${NAM_ROOT}/NAM/*.cpp"
    "${NAM_ROOT}/NAM/*.c"
)

# ---------------------------------------------------------------------------
# GUI sources (platform-agnostic)
# ---------------------------------------------------------------------------

set(GUI_SOURCES
    src/main.cpp
    src/ui/AppImageIntegration.cpp
    src/ui/AppImageIntegration.h
    src/ui/MainWindow.cpp
    src/ui/MainWindow.h
    src/ui/KnobWidget.cpp
    src/ui/KnobWidget.h
    src/ui/ToggleSwitch.cpp
    src/ui/ToggleSwitch.h
    src/ui/EffectShortcuts.cpp
    src/ui/EffectShortcuts.h
    src/ui/AudioStatusBar.cpp
    src/ui/AudioStatusBar.h
    src/ui/LibraryIndex.cpp
    src/ui/LibraryIndex.h
    src/ui/LibraryPanel.cpp
    src/ui/LibraryPanel.h
    resources/resources.qrc
    src/ui/ParamRegistry.h
    src/ui/PresetSerializer.cpp
    src/ui/PresetSerializer.h
    src/ui/PresetBar.cpp
    src/ui/PresetBar.h
    src/ui/NumberField.cpp
    src/ui/NumberField.h
    src/ui/TempoBar.cpp
    src/ui/TempoBar.h
    src/ui/TempoSync.h
    src/ui/MidiMappingsDialog.cpp
    src/ui/MidiMappingsDialog.h
    src/midi/MidiMessage.h
    src/midi/MidiInput.cpp
    src/midi/MidiInput.h
    src/midi/MidiMapper.cpp
    src/midi/MidiMapper.h
    src/ui/LedPaint.h
    src/ui/VUMeter.cpp
    src/ui/VUMeter.h
    src/ui/GainReductionMeter.cpp
    src/ui/GainReductionMeter.h
    src/ui/Theme.cpp
    src/ui/ThemeFile.cpp
    src/ui/ThemeFile.h
    src/ui/TunerDisplay.cpp
    src/ui/TunerDisplay.h
    src/ui/Theme.h
    src/ui/SettingsDialog.cpp
    src/ui/SettingsDialog.h
    src/dsp/AudioEngine.cpp
    src/dsp/AudioEngine.h
    src/dsp/IAudioBackend.h
    src/dsp/Log.cpp
    src/dsp/Log.h
    src/dsp/Constants.h
    src/dsp/EffectBase.h
    src/dsp/IRLoader.cpp
    src/dsp/IRLoader.h
    src/dsp/WavReader.cpp
    src/dsp/WavReader.h
    src/dsp/IRProcessor.cpp
    src/dsp/IRProcessor.h
    src/dsp/NamProcessor.cpp
    src/dsp/NamProcessor.h
    src/dsp/ModelResampler.h
    src/dsp/EQProcessor.cpp
    src/dsp/EQProcessor.h
    src/dsp/TunerProcessor.cpp
    src/dsp/TunerProcessor.h
    src/dsp/NoiseGateProcessor.cpp
    src/dsp/NoiseGateProcessor.h
    src/dsp/CompressorProcessor.cpp
    src/dsp/CompressorProcessor.h
    src/dsp/ChorusProcessor.cpp
    src/dsp/ChorusProcessor.h
    src/dsp/RotaryProcessor.cpp
    src/dsp/RotaryProcessor.h
    src/dsp/Rt2Rotary.cpp
    src/dsp/Rt2Drive.h
    src/dsp/Oversampler4x.h
    src/dsp/Rt2Rotary.h
    src/dsp/FlangerProcessor.cpp
    src/dsp/FlangerProcessor.h
    src/dsp/PhaserProcessor.cpp
    src/dsp/PhaserProcessor.h
    src/dsp/TremoloProcessor.cpp
    src/dsp/TremoloProcessor.h
    src/dsp/DelayProcessor.cpp
    src/dsp/DelayProcessor.h
    src/dsp/ReverbProcessor.cpp
    src/dsp/ReverbProcessor.h
    src/dsp/Rv6Shimmer.cpp
    src/dsp/DynamicWahProcessor.cpp
    src/dsp/DynamicWahProcessor.h
    src/dsp/Metronome.cpp
    src/dsp/DriveProcessor.cpp
    src/dsp/DriveProcessor.h
    src/dsp/VolumeProcessor.cpp
    src/dsp/VolumeProcessor.h
    src/dsp/OutputLimiter.cpp
    src/dsp/OutputLimiter.h
    src/dsp/Common.h
    src/dsp/DelayLine.h
    src/dsp/Denormals.h
    src/dsp/StretchShifter.h
    src/dsp/TubeScreamerClipper.h
    src/dsp/TransposeProcessor.h
    src/dsp/Metronome.h
)

# Per-platform backends. JackBackend.cpp (Linux) or WasapiBackend.cpp (Windows) defines
# IAudioBackend::create(driver), exactly one per build; on Windows it also makes the
# AsioBackend (Steinberg's ASIO SDK, external/asiosdk, under GPLv3).
if(WIN32)
    list(APPEND GUI_SOURCES
        src/dsp/WasapiBackend.cpp
        src/dsp/WasapiBackend.h
        src/dsp/AsioBackend.cpp
        src/dsp/AsioBackend.h
        packaging/namx.rc   # exe icon + version block
        src/midi/WinMidiInput.cpp
    )
else()
    list(APPEND GUI_SOURCES
        src/dsp/JackBackend.cpp
        src/dsp/JackBackend.h
        src/midi/AlsaMidiInput.cpp
    )
endif()

# ---------------------------------------------------------------------------
# Compile options
# ---------------------------------------------------------------------------

# Warnings (CPP_GUIDELINES.md → Types and casts) apply to our code only: third-party
# sources compiled into our targets are silenced, their headers included as SYSTEM.
# NAM_WERROR (CI and build.sh turn it on) makes them errors on GCC/Clang; off by
# default so a package built by a future compiler with new -Wall diagnostics still
# builds. MSVC stays at /W4 without /WX until a Windows build is clean.
option(NAM_WERROR "Treat compiler warnings as errors (CI)" OFF)
if(MSVC)
    set(NAM_WARNING_FLAGS /W4)
    set(NAM_THIRD_PARTY_FLAGS /w)
else()
    set(NAM_WARNING_FLAGS -Wall -Wextra -Wconversion -Wsign-conversion -Wsuggest-override)
    if(NAM_WERROR)
        list(APPEND NAM_WARNING_FLAGS -Werror)
    endif()
    set(NAM_THIRD_PARTY_FLAGS -w)
endif()

# Eigen (NAM inference + IR convolution) needs AVX2/FMA to vectorize fully;
# baseline x86-64 limits it to SSE2. NAM_NATIVE_OPT=ON (default) uses
# -march=native — fastest, but the binary is tied to the build machine's CPU.
# CI/release builds MUST use -DNAM_NATIVE_OPT=OFF, which targets portable
# AVX2+FMA (any x86-64 CPU from ~2013 on).
option(NAM_NATIVE_OPT "Optimize for the build machine's CPU (-march=native); OFF = portable -mavx2 -mfma" ON)

# Optimization, SIMD and the NAM core's switches, shared by every target that runs
# the DSP (the app, its libraries, the DSP tests and the benches), so the tests and
# the benches measure the code the app ships.
add_library(namx_build_options INTERFACE)
if(MSVC)
    # MSVC has no -march=native equivalent; /arch:AVX2 is both the fast and
    # the portable choice, so NAM_NATIVE_OPT has no effect here.
    target_compile_options(namx_build_options INTERFACE
        /permissive- /EHsc
        $<$<CONFIG:Release>:/O2>
        $<$<NOT:$<CONFIG:Debug>>:/arch:AVX2>
        $<$<CONFIG:Debug>:/Od /Zi>
    )
else()
    if(NAM_NATIVE_OPT)
        set(NAM_SIMD_FLAGS -march=native)
    else()
        set(NAM_SIMD_FLAGS -mavx2 -mfma)
    endif()
    # Every non-Debug config gets the SIMD flags (RelWithDebInfo included).
    target_compile_options(namx_build_options INTERFACE
        $<$<CONFIG:Release>:-O3>
        $<$<NOT:$<CONFIG:Debug>>:${NAM_SIMD_FLAGS}>
        $<$<CONFIG:Debug>:-Og -g>
    )
endif()
target_compile_definitions(namx_build_options INTERFACE NAM_SAMPLE_FLOAT NAM_ENABLE_A2_FAST)
if(WIN32)
    # <windows.h> reaches NamProcessor.cpp through the resampler's WDL headers: no
    # min/max macros, no rarely used APIs.
    target_compile_definitions(namx_build_options INTERFACE NOMINMAX WIN32_LEAN_AND_MEAN)
endif()

# ---------------------------------------------------------------------------
# Libraries: compiled once, linked into the app, the tests and the benches
# (each used to compile its own copy — about half of a full build's CPU time).
# OBJECT libraries add their objects to whatever links them directly, so a
# consumer of namx_dsp links nam_core too.
# ---------------------------------------------------------------------------

# The NAM core (third-party: warnings off).
add_library(nam_core OBJECT ${NAM_SOURCES})
target_include_directories(nam_core SYSTEM PUBLIC
    ${NAM_ROOT}
    ${NAM_DEPS_PATH}/eigen
    ${NAM_DEPS_PATH}/nlohmann
    # Header-only Lanczos resampler (NamProcessor: models at their training rate).
    ${NAM_DEPS_PATH}/AudioDSPTools/dsp/ResamplingContainer
)
target_compile_options(nam_core PRIVATE ${NAM_THIRD_PARTY_FLAGS})
target_link_libraries(nam_core PUBLIC namx_build_options)
set_target_properties(nam_core PROPERTIES AUTOMOC OFF AUTOUIC OFF AUTORCC OFF)

# Our DSP: every effect, the loaders and NamProcessor — src/dsp minus the engine and
# the platform backends, which only the app has.
set(DSP_SOURCES ${GUI_SOURCES})
list(FILTER DSP_SOURCES INCLUDE REGEX "^src/dsp/.*\\.cpp$")
list(FILTER DSP_SOURCES EXCLUDE REGEX "(AudioEngine|JackBackend|WasapiBackend|AsioBackend)\\.cpp$")
qt_add_resources(RV6_SHIMMER_RESOURCE resources/dsp/rv6-shimmer.qrc OPTIONS --no-compress)
add_library(namx_dsp OBJECT ${DSP_SOURCES} ${RV6_SHIMMER_RESOURCE})
target_include_directories(namx_dsp PUBLIC src/dsp)
target_include_directories(namx_dsp SYSTEM PUBLIC
    ${EXTERNAL_DIR}/signalsmith-linear/include
    ${EXTERNAL_DIR}/signalsmith-stretch/include
    ${EXTERNAL_DIR}/chowdsp_wdf/include
)
target_compile_options(namx_dsp PRIVATE ${NAM_WARNING_FLAGS})
target_link_libraries(namx_dsp PUBLIC nam_core Qt6::Core) # Log.cpp: QLoggingCategory
set_target_properties(namx_dsp PROPERTIES AUTOMOC OFF AUTOUIC OFF AUTORCC OFF)

# The capture comparison renders through the same DSP objects and embedded filters as the app.
add_executable(render_rv6 EXCLUDE_FROM_ALL tools/capture/render_rv6.cpp)
target_link_libraries(render_rv6 PRIVATE namx_dsp nam_core Qt6::Core)

# Steinberg's ASIO SDK, host side (Windows; third-party: warnings off). Vendored, not a
# submodule: Steinberg publishes it only as a zip (external/asiosdk/VENDORED.md).
if(WIN32)
    set(ASIO_SDK_DIR "${EXTERNAL_DIR}/asiosdk")
    add_library(asio_sdk OBJECT
        ${ASIO_SDK_DIR}/common/asio.cpp
        ${ASIO_SDK_DIR}/host/asiodrivers.cpp
        ${ASIO_SDK_DIR}/host/pc/asiolist.cpp
    )
    target_include_directories(asio_sdk SYSTEM PUBLIC
        ${ASIO_SDK_DIR}/common
        ${ASIO_SDK_DIR}/host
        ${ASIO_SDK_DIR}/host/pc
    )
    # Not namx_build_options: its WIN32_LEAN_AND_MEAN drops the COM headers the SDK needs.
    target_compile_options(asio_sdk PRIVATE ${NAM_THIRD_PARTY_FLAGS})
    set_target_properties(asio_sdk PROPERTIES AUTOMOC OFF AUTOUIC OFF AUTORCC OFF)
endif()

# ---------------------------------------------------------------------------
# Target
# ---------------------------------------------------------------------------

set(APP_SOURCES ${GUI_SOURCES})
list(REMOVE_ITEM APP_SOURCES ${DSP_SOURCES})
add_executable(namx ${APP_SOURCES})

# On Windows we want a GUI app (no console window). Linux ignores WIN32.
set_target_properties(namx PROPERTIES WIN32_EXECUTABLE TRUE)

target_include_directories(namx PRIVATE
    src/ui
    src/midi
)

if(NOT WIN32)
    target_include_directories(namx PRIVATE ${JACK_INCLUDE_DIRS} ${ALSA_INCLUDE_DIRS})
endif()

target_compile_definitions(namx PRIVATE
    NAM_VERSION="${PROJECT_VERSION}"
    # packaging/namx.rc builds its numeric FILEVERSION from these.
    NAM_VERSION_MAJOR=${PROJECT_VERSION_MAJOR}
    NAM_VERSION_MINOR=${PROJECT_VERSION_MINOR}
    NAM_VERSION_PATCH=${PROJECT_VERSION_PATCH}
)
target_compile_options(namx PRIVATE ${NAM_WARNING_FLAGS})

target_link_libraries(namx PRIVATE
    namx_dsp
    nam_core
    Qt6::Core
    Qt6::Widgets
)

if(WIN32)
    # WASAPI lives in these system DLLs; ASIO drivers are COM objects found in the
    # registry (ole32, advapi32), given the desktop window (user32).
    target_link_libraries(namx PRIVATE asio_sdk ole32 mmdevapi avrt winmm advapi32 user32)
else()
    target_link_libraries(namx PRIVATE ${JACK_LIBRARIES} ${ALSA_LIBRARIES})
endif()

# ---------------------------------------------------------------------------
# Install (cmake --install <build> --prefix /usr): binary + desktop integration.
# Packaging files live in packaging/, icons in resources/icons (see
# packaging/README.md). Windows deploys with windeployqt instead.
# ---------------------------------------------------------------------------
include(GNUInstallDirs)
install(TARGETS namx RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
if(UNIX AND NOT APPLE)
    set(NAM_APP_ID "io.github.Insapiable_Inc.namx")
    install(FILES packaging/${NAM_APP_ID}.desktop
            DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
    install(FILES packaging/${NAM_APP_ID}.metainfo.xml
            DESTINATION ${CMAKE_INSTALL_DATADIR}/metainfo)
    install(FILES packaging/${NAM_APP_ID}.xml
            DESTINATION ${CMAKE_INSTALL_DATADIR}/mime/packages)
    foreach(size 16 32 48 64 128 256 512)
        install(FILES resources/icons/namx-${size}.png
                DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/${size}x${size}/apps
                RENAME ${NAM_APP_ID}.png)
    endforeach()
    install(FILES resources/icons/namx.svg
            DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/scalable/apps
            RENAME ${NAM_APP_ID}.svg)
endif()

# License notices: ours plus every bundled third-party license (packaging/
# THIRD-PARTY-NOTICES.md lists them). Component "notices", so the Windows release job
# can install just these next to the windeployqt output.
if(WIN32)
    set(NAM_NOTICES_DIR licenses)
else()
    set(NAM_NOTICES_DIR ${CMAKE_INSTALL_DOCDIR})
endif()
install(FILES LICENSE LICENSE-MIT COPYRIGHT
              packaging/THIRD-PARTY-NOTICES.md
              packaging/licenses/LGPL-3.0.txt
              packaging/licenses/QtSvg-ISI-HPND.txt
              packaging/licenses/nlohmann-json-MIT.txt
        DESTINATION ${NAM_NOTICES_DIR} COMPONENT notices)
foreach(notice
        "${NAM_DEPS_PATH}/AudioDSPTools/LICENSE|AudioDSPTools-LICENSE.txt"
        "${NAM_DEPS_PATH}/eigen/COPYING.MPL2|Eigen-MPL2.txt"
        "${EXTERNAL_DIR}/signalsmith-linear/LICENSE.txt|signalsmith-linear-LICENSE.txt"
        "${EXTERNAL_DIR}/signalsmith-stretch/LICENSE.txt|signalsmith-stretch-LICENSE.txt"
        "${EXTERNAL_DIR}/chowdsp_wdf/LICENSE|chowdsp_wdf-LICENSE.txt")
    string(REPLACE "|" ";" notice "${notice}")
    list(GET notice 0 notice_src)
    list(GET notice 1 notice_name)
    install(FILES "${notice_src}" DESTINATION ${NAM_NOTICES_DIR}
            RENAME "${notice_name}" COMPONENT notices)
endforeach()
if(WIN32)
    install(FILES "${EXTERNAL_DIR}/asiosdk/LICENSE.txt" DESTINATION ${NAM_NOTICES_DIR}
            RENAME ASIO-SDK-LICENSE.txt COMPONENT notices)
    install(FILES packaging/licenses/ASIO-SDK-host-BSD.txt
            DESTINATION ${NAM_NOTICES_DIR} COMPONENT notices)
endif()

# ---------------------------------------------------------------------------
# Tests (opt-in): -DNAM_BUILD_TESTS=ON → `ctest` or run the binaries directly.
# ---------------------------------------------------------------------------
option(NAM_BUILD_TESTS "Build the test executables" OFF)
if(NAM_BUILD_TESTS)
    enable_testing()
    add_executable(MidiMapperTest
        tests/MidiMapperTest.cpp
        src/midi/MidiMapper.cpp
        src/midi/MidiMapper.h
        src/ui/KnobWidget.cpp
        src/ui/KnobWidget.h
        src/ui/ToggleSwitch.cpp
        src/ui/ToggleSwitch.h
        src/ui/Theme.cpp
        src/ui/ThemeFile.cpp
    )
    target_include_directories(MidiMapperTest PRIVATE src/midi src/ui src/dsp)
    target_compile_options(MidiMapperTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(MidiMapperTest PRIVATE Qt6::Core Qt6::Gui Qt6::Widgets)
    add_test(NAME MidiMapperTest COMMAND MidiMapperTest)

    # Set Value…'s reading of a typed readout back to a knob's value.
    add_executable(KnobWidgetTest
        tests/KnobWidgetTest.cpp
        src/ui/KnobWidget.cpp
        src/ui/KnobWidget.h
        src/ui/ToggleSwitch.cpp
        src/ui/ToggleSwitch.h
        src/ui/Theme.cpp
        src/ui/ThemeFile.cpp
    )
    target_include_directories(KnobWidgetTest PRIVATE src/ui src/dsp)
    target_compile_options(KnobWidgetTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(KnobWidgetTest PRIVATE Qt6::Core Qt6::Gui Qt6::Widgets)
    add_test(NAME KnobWidgetTest COMMAND KnobWidgetTest)

    # The IR WAV reader against hand-built good and damaged files (review 01/10/11).
    add_executable(WavReaderTest tests/WavReaderTest.cpp src/dsp/WavReader.cpp)
    target_include_directories(WavReaderTest PRIVATE src/dsp)
    target_compile_options(WavReaderTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(WavReaderTest PRIVATE Qt6::Core)
    add_test(NAME WavReaderTest COMMAND WavReaderTest)

    # The model loader's boundaries: no block size yet, far-off and absurd model rates
    # (audit 2026-10-04 items 01/02).
    add_executable(NamProcessorTest tests/NamProcessorTest.cpp)
    target_compile_options(NamProcessorTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(NamProcessorTest PRIVATE namx_dsp nam_core Qt6::Core)
    add_test(NAME NamProcessorTest COMMAND NamProcessorTest)

    # The library scan's file descriptions against hand-built WAV headers (audit 2026-10-04).
    add_executable(LibraryIndexTest tests/LibraryIndexTest.cpp src/ui/LibraryIndex.cpp
                   src/ui/LibraryIndex.h)
    target_include_directories(LibraryIndexTest PRIVATE src/ui src/dsp)
    target_compile_options(LibraryIndexTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(LibraryIndexTest PRIVATE Qt6::Core)
    add_test(NAME LibraryIndexTest COMMAND LibraryIndexTest)

    # Theme files (JSON and KDE .colors) against hand-written good and broken ones.
    add_executable(ThemeFileTest tests/ThemeFileTest.cpp src/ui/ThemeFile.cpp src/ui/ThemeFile.h)
    target_include_directories(ThemeFileTest PRIVATE src/ui src/dsp)
    target_compile_options(ThemeFileTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(ThemeFileTest PRIVATE Qt6::Core Qt6::Gui)
    add_test(NAME ThemeFileTest COMMAND ThemeFileTest)

    # Recorded effect outputs (tests/DspGoldenTest.cpp, tests/dsp-golden.txt): guards DSP refactors.
    find_package(Qt6 REQUIRED COMPONENTS Test)
    find_package(Threads REQUIRED)
    add_executable(DspGoldenTest tests/DspGoldenTest.cpp)
    target_compile_definitions(DspGoldenTest PRIVATE
                               NAM_GOLDEN_FILE="${CMAKE_CURRENT_SOURCE_DIR}/tests/dsp-golden.txt")
    target_compile_options(DspGoldenTest PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(DspGoldenTest PRIVATE namx_dsp nam_core Qt6::Core Qt6::Test
                          Threads::Threads)
    add_test(NAME DspGoldenTest COMMAND DspGoldenTest)
endif()

# ---------------------------------------------------------------------------
# Benchmark (opt-in): -DNAM_BUILD_BENCH=ON → namx-bench, the chain timer
# that checks the Phase 14 efficiency budget (see bench/NamxBench.cpp).
# ---------------------------------------------------------------------------
option(NAM_BUILD_BENCH "Build the namx-bench chain benchmark" OFF)
if(NAM_BUILD_BENCH)
    # Part of the bench's compiler line (bench/instructions.py keys baselines by it).
    if(NAM_NATIVE_OPT AND NOT MSVC)
        set(NAM_BENCH_SIMD "native")
    else()
        set(NAM_BENCH_SIMD "avx2")
    endif()
    add_executable(namx-bench bench/NamxBench.cpp)
    target_compile_definitions(namx-bench PRIVATE NAM_BENCH_SIMD="${NAM_BENCH_SIMD}")
    target_compile_options(namx-bench PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(namx-bench PRIVATE namx_dsp nam_core Qt6::Core)

    # Effect quality numbers (bench/NamxQuality.cpp): aliasing, pitch error, decay,
    # EQ response, limiter overshoot — the yardstick for Phase 22.
    add_executable(namx-quality bench/NamxQuality.cpp)
    target_compile_options(namx-quality PRIVATE ${NAM_WARNING_FLAGS})
    target_link_libraries(namx-quality PRIVATE namx_dsp nam_core Qt6::Core)
endif()
