#!/usr/bin/env bash
# The DSP's parity with the C++ effects, every case (d/tests/parity/run.sh), and the DSP and NAM
# modules' own unit tests, unoptimized and with -O -inline.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
bash d/tests/parity/run.sh
cmake --build "$build_dir" --target namx_nam -j"$(nproc)" > /dev/null
for mode in "${modes[@]}"; do
    flags_for "$mode"
    dmd -de "${flags[@]}" -unittest -main -Id/source -Jd/data -of="$scratch/units" \
        d/source/namx/dsp/*.d d/source/namx/nam/*.d d/source/namx/interop/effects.d \
        d/source/namx/interop/nam.d "${links[@]}"
    echo "== DSP unit tests, $mode"
    "$scratch/units"
done
