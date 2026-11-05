cmake_minimum_required(VERSION 3.20)
project(namx_d_bridge LANGUAGES C CXX)
set(NAM_ROOT "${CMAKE_CURRENT_LIST_DIR}/../external/NeuralAmpModelerCore")
file(GLOB_RECURSE NAM_SOURCES CONFIGURE_DEPENDS "${NAM_ROOT}/NAM/*.cpp")
add_library(namx_nam SHARED native/nam_bridge.cpp ${NAM_SOURCES})
target_compile_features(namx_nam PUBLIC cxx_std_23)
target_compile_definitions(namx_nam PUBLIC NAM_SAMPLE_FLOAT NAM_ENABLE_A2_FAST)
# The parity and speed reference must be the core as the app builds it (NAM_NATIVE_OPT there):
# without these, Eigen runs SSE2 and every speed comparison flatters the D port.
option(NAMX_D_NATIVE_OPT "Build the C++ references for this CPU, as the app's release does" ON)
if(NAMX_D_NATIVE_OPT AND NOT MSVC)
    target_compile_options(namx_nam PRIVATE -march=native)
endif()
target_include_directories(namx_nam PUBLIC native)
target_include_directories(namx_nam SYSTEM PUBLIC
    "${NAM_ROOT}" "${NAM_ROOT}/Dependencies/eigen"
    "${NAM_ROOT}/Dependencies/nlohmann"
    "${NAM_ROOT}/Dependencies/AudioDSPTools/dsp/ResamplingContainer")
enable_testing()
add_executable(bridge_test tests/bridge_test.cpp)
target_link_libraries(bridge_test PRIVATE namx_nam)
add_test(NAME bridge COMMAND bridge_test)
set_target_properties(namx_nam PROPERTIES WINDOWS_EXPORT_ALL_SYMBOLS ON)
add_library(namx_effects SHARED native/effects_bridge.cpp)
target_compile_features(namx_effects PRIVATE cxx_std_23)
target_include_directories(namx_effects SYSTEM PRIVATE ../external/chowdsp_wdf/include)
set_target_properties(namx_effects PROPERTIES WINDOWS_EXPORT_ALL_SYMBOLS ON)

find_program(DMD_EXECUTABLE dmd REQUIRED)
file(GLOB_RECURSE D_SOURCES CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/source/*.d")
file(GLOB D_DATA CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/data/*")
add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/libnamx_d.a"
    COMMAND "${DMD_EXECUTABLE}" -lib -O -inline -de
        "-I${CMAKE_CURRENT_SOURCE_DIR}/source" "-J${CMAKE_CURRENT_SOURCE_DIR}/data"
        "-of=${CMAKE_CURRENT_BINARY_DIR}/libnamx_d.a" ${D_SOURCES}
    DEPENDS ${D_SOURCES} ${D_DATA}
    VERBATIM)
add_custom_target(namx_d ALL DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/libnamx_d.a")
