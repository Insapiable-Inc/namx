#!/usr/bin/env bash
# The D effects' speed per stage (tests/dsp_bench.d), built with LDC as a release would be (-O3,
# this CPU), to set beside the C++'s namx-bench (bench/NamxBench.cpp, a Release build). Arguments
# go to the bench: [--frames N] [--rate HZ] [--blocks N] [--only Name,…] [--model F] [--ir F]
set -euo pipefail
source "$(dirname "$0")/lib.sh"
cmake --build "$build_dir" --target namx_nam namx_effects -j"$(nproc)" > /dev/null
ldc2 -O3 -mcpu=native -release -I=d/source -J=d/data -od="$scratch" -of="$scratch/dsp-bench" \
    d/tests/dsp_bench.d d/source/namx/dsp/*.d d/source/namx/nam/*.d \
    d/source/namx/interop/effects.d d/source/namx/interop/nam.d "${links[@]}"
"$scratch/dsp-bench" "$@"
