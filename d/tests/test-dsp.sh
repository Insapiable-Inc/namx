#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
bridge_dir=${NAMX_D_BUILD:-/tmp/namx-d-build}
cmake -S d -B "$bridge_dir" -DCMAKE_BUILD_TYPE=Release
cmake --build "$bridge_dir" --target namx_effects -j2
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
c++ -std=c++23 -O2 -Isrc/dsp -Iexternal/chowdsp_wdf/include -Iexternal/signalsmith-stretch/include -Iexternal/signalsmith-linear/include d/tests/dsp_reference.cpp     src/dsp/NoiseGateProcessor.cpp src/dsp/CompressorProcessor.cpp     src/dsp/EQProcessor.cpp src/dsp/DynamicWahProcessor.cpp src/dsp/ChorusProcessor.cpp src/dsp/FlangerProcessor.cpp src/dsp/PhaserProcessor.cpp src/dsp/DriveProcessor.cpp src/dsp/DelayProcessor.cpp src/dsp/ReverbProcessor.cpp src/dsp/VolumeProcessor.cpp src/dsp/TremoloProcessor.cpp -o "$test_dir/reference"
"$test_dir/reference" "$test_dir/reference.bin"
for optimization in debug optimized; do
    flags=()
    if [[ "$optimization" == optimized ]]; then flags=(-O -inline); fi
    dmd -de "${flags[@]}" -Id/source -of="$test_dir/parity"         d/tests/dsp_parity.d d/source/namx/dsp/{core,dynamics,equalizer,modulation,wah,phaser,limiter,drive,delay,reverb,tanks,transpose}.d         d/source/namx/interop/effects.d -L-L"$bridge_dir" -L-lnamx_effects -L-rpath="$bridge_dir"
    "$test_dir/parity" "$test_dir/reference.bin"
done
dmd -de -unittest -main -Id/source -of="$test_dir/core" d/source/namx/dsp/core.d
"$test_dir/core"
