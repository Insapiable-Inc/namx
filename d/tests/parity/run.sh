#!/usr/bin/env bash
# Builds the C++ reference cases and the D parity cases, renders the references and compares:
#   d/tests/parity/run.sh [case…]           every case, or the named ones
# Narrower builds (while one effect's port is in progress) through the environment:
#   PARITY_CPP     the C++ case files     (default: d/tests/parity/*.cpp but reference.cpp)
#   PARITY_TESTS   the D test modules     (default: d/tests/parity/*_test.d)
#   PARITY_MODULES the D modules to build (default: d/source/namx/dsp/*.d but engine.d and
#                  amplifier.d, which need the NAM bridge; plus interop/effects.d)
#   NAMX_D_BUILD   the native bridge's build directory (default /tmp/namx-d-build)
#   PARITY_OUT     where the references and binaries go (default: a fresh temporary directory)
# Every D build runs twice, unoptimized and with -O -inline: both must pass.
set -euo pipefail
cd "$(dirname "$0")/../../.."

bridge_dir=${NAMX_D_BUILD:-/tmp/namx-d-build}
out=${PARITY_OUT:-}
if [[ -z "$out" ]]; then
    out=$(mktemp -d)
    trap 'rm -rf "$out"' EXIT
fi
mkdir -p "$out"

read -r -a cpp_cases <<< "${PARITY_CPP:-$(ls d/tests/parity/*.cpp | grep -v '/reference\.cpp$' | tr '\n' ' ')}"
read -r -a d_tests <<< "${PARITY_TESTS:-$(ls d/tests/parity/*_test.d | tr '\n' ' ')}"
read -r -a d_modules <<< "${PARITY_MODULES:-$(ls d/source/namx/dsp/*.d | grep -v -e '/engine\.d$' -e '/amplifier\.d$' | tr '\n' ' ') d/source/namx/interop/effects.d}"

# The C++ effects under test, as the app compiles them (no Qt, no backends, no NAM core).
cpp_sources=(src/dsp/{Chorus,Compressor,Delay,Drive,DynamicWah,EQ,Flanger,NoiseGate,Octave,Phaser,Reverb,Rotary,Tremolo,Volume}Processor.cpp)

cmake -S d -B "$bridge_dir" -DCMAKE_BUILD_TYPE=Release > /dev/null
cmake --build "$bridge_dir" --target namx_effects -j"$(nproc)" > /dev/null

c++ -std=c++23 -O2 -DNAM_SAMPLE_FLOAT -Isrc/dsp -Id/tests/parity \
    -isystem external/chowdsp_wdf/include -isystem external/signalsmith-stretch/include \
    -isystem external/signalsmith-linear/include \
    d/tests/parity/reference.cpp "${cpp_cases[@]}" "${cpp_sources[@]}" -o "$out/reference"
"$out/reference" "$out" "$@"

for mode in debug optimized; do
    flags=()
    if [[ "$mode" == optimized ]]; then
        flags=(-O -inline)
    fi
    dmd -de "${flags[@]}" -Id/source -Id/tests -Jd/data -of="$out/parity-$mode" \
        d/tests/parity/main.d d/tests/parity/harness.d "${d_tests[@]}" "${d_modules[@]}" \
        -L-L"$bridge_dir" -L-lnamx_effects -L-rpath="$bridge_dir"
    echo "== D, $mode"
    "$out/parity-$mode" "$out" "$@"
done
