#!/usr/bin/env bash
# Builds the C++ reference cases and the D parity cases, renders the references and compares:
#   d/tests/parity/run.sh [case…]           every case, or the named ones
# Narrower builds (while one effect's port is in progress) through the environment, each a
# space-separated list:
#   PARITY_CPP     the C++ case files     (default: d/tests/parity/*.cpp but reference.cpp
#                  and the effects in `behind`, below)
#   PARITY_TESTS   the D test modules     (default: d/tests/parity/*_test.d but theirs)
#   PARITY_MODULES the D modules to build (default: d/source/namx/dsp/*.d but engine.d and
#                  amplifier.d, which need the NAM modules)
#   NAMX_D_BUILD   the build directory (default build-d/ at the repository root)
#   PARITY_OUT     where the references and binaries go (default: a fresh directory in it)
# Every D build runs twice, unoptimized and with -O -inline: both must pass.
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

out=${PARITY_OUT:-$scratch}
mkdir -p "$out"
rm -f "$out"/*.bin # a kept directory's references from an earlier, wider run aren't current

# The effects whose C++ has moved on since their D port (PORTING.txt, "Behind the C++"): their
# cases are left out until the D catches up — name their files in PARITY_CPP and PARITY_TESTS
# to run them anyway.
behind=(compressor phaser reverb rotary wah)
is_behind() {
    local stem
    stem=$(basename "$1")
    stem=${stem%.cpp}
    stem=${stem%_test.d}
    [[ " ${behind[*]} " == *" $stem "* ]]
}

if [[ -n "${PARITY_CPP:-}" ]]; then
    read -r -a cpp_cases <<< "$PARITY_CPP"
else
    cpp_cases=()
    for file in d/tests/parity/*.cpp; do
        if [[ "$file" != */reference.cpp ]] && ! is_behind "$file"; then
            cpp_cases+=("$file")
        fi
    done
fi
if [[ -n "${PARITY_TESTS:-}" ]]; then
    read -r -a d_tests <<< "$PARITY_TESTS"
else
    d_tests=()
    for file in d/tests/parity/*_test.d; do
        if ! is_behind "$file"; then
            d_tests+=("$file")
        fi
    done
fi
if [[ -n "${PARITY_MODULES:-}" ]]; then
    read -r -a d_modules <<< "$PARITY_MODULES"
else
    d_modules=()
    for file in d/source/namx/dsp/*.d; do
        if [[ "$file" != */engine.d && "$file" != */amplifier.d ]]; then
            d_modules+=("$file")
        fi
    done
fi

# The C++ effects under test (no Qt, backends or NAM core), at -O2 without the app's -march:
# the reference for the arithmetic, not the speed.
# The Reverb isn't among them while it is behind: the C++ RV-6's Shimmer (Rv6Shimmer.cpp) reads
# its measured data from a Qt resource, and this build has no Qt.
cpp_sources=(src/dsp/{Chorus,Compressor,Delay,Drive,DynamicWah,EQ,Flanger,NoiseGate,Phaser,Rotary,Tremolo,Volume}Processor.cpp
    src/dsp/Rt2Rotary.cpp)

c++ -std=c++23 -O2 -DNAM_SAMPLE_FLOAT -Isrc/dsp -Id/tests/parity \
    -isystem external/chowdsp_wdf/include -isystem external/signalsmith-stretch/include \
    -isystem external/signalsmith-linear/include \
    d/tests/parity/reference.cpp "${cpp_cases[@]}" "${cpp_sources[@]}" -o "$out/reference"
"$out/reference" "$out" "$@"

for mode in "${modes[@]}"; do
    flags_for "$mode"
    dmd -de "${flags[@]}" -Id/source -Id/tests -Jd/data -of="$out/parity-$mode" \
        d/tests/parity/main.d d/tests/parity/harness.d "${d_tests[@]}" "${d_modules[@]}"
    echo "== D, $mode"
    "$out/parity-$mode" "$out" "$@"
done
