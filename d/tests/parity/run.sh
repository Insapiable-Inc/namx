#!/usr/bin/env bash
# Builds the C++ reference cases and the D parity cases, renders the references and compares:
#   d/tests/parity/run.sh [case…]           every case, or the named ones
# Narrower builds (while one effect's port is in progress) through the environment, each a
# space-separated list:
#   PARITY_CPP     the C++ case files     (default: d/tests/parity/*.cpp but reference.cpp)
#   PARITY_TESTS   the D test modules     (default: d/tests/parity/*_test.d)
#   PARITY_MODULES the D modules to build (default: d/source/namx/dsp/*.d but engine.d and
#                  amplifier.d, which need the NAM bridge; plus interop/effects.d)
#   NAMX_D_BUILD   the native bridge's build directory (default build-d/ at the repository root)
#   PARITY_OUT     where the references and binaries go (default: a fresh directory in it)
# Every D build runs twice, unoptimized and with -O -inline: both must pass.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

out=${PARITY_OUT:-$scratch}
mkdir -p "$out"
rm -f "$out"/*.bin # a kept directory's references from an earlier, wider run aren't current

if [[ -n "${PARITY_CPP:-}" ]]; then
    read -r -a cpp_cases <<< "$PARITY_CPP"
else
    cpp_cases=()
    for file in d/tests/parity/*.cpp; do
        if [[ "$file" != */reference.cpp ]]; then
            cpp_cases+=("$file")
        fi
    done
fi
if [[ -n "${PARITY_TESTS:-}" ]]; then
    read -r -a d_tests <<< "$PARITY_TESTS"
else
    d_tests=(d/tests/parity/*_test.d)
fi
if [[ -n "${PARITY_MODULES:-}" ]]; then
    read -r -a d_modules <<< "$PARITY_MODULES"
else
    d_modules=(d/source/namx/interop/effects.d)
    for file in d/source/namx/dsp/*.d; do
        if [[ "$file" != */engine.d && "$file" != */amplifier.d ]]; then
            d_modules+=("$file")
        fi
    done
fi

# The C++ effects under test (no Qt, backends or NAM core), at -O2 without the app's -march:
# the reference for the arithmetic, not the speed.
cpp_sources=(src/dsp/{Chorus,Compressor,Delay,Drive,DynamicWah,EQ,Flanger,NoiseGate,Octave,Phaser,Reverb,Rotary,Tremolo,Volume}Processor.cpp)

cmake -S d -B "$build_dir" -DCMAKE_BUILD_TYPE=Release > /dev/null
cmake --build "$build_dir" --target namx_effects -j"$(nproc)" > /dev/null

c++ -std=c++23 -O2 -DNAM_SAMPLE_FLOAT -Isrc/dsp -Id/tests/parity \
    -isystem external/chowdsp_wdf/include -isystem external/signalsmith-stretch/include \
    -isystem external/signalsmith-linear/include \
    d/tests/parity/reference.cpp "${cpp_cases[@]}" "${cpp_sources[@]}" -o "$out/reference"
"$out/reference" "$out" "$@"

for mode in "${modes[@]}"; do
    flags_for "$mode"
    dmd -de "${flags[@]}" -Id/source -Id/tests -Jd/data -of="$out/parity-$mode" \
        d/tests/parity/main.d d/tests/parity/harness.d "${d_tests[@]}" "${d_modules[@]}" \
        -L-L"$build_dir" -L-lnamx_effects -L-rpath="$build_dir"
    echo "== D, $mode"
    "$out/parity-$mode" "$out" "$@"
done
