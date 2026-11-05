#!/usr/bin/env bash
# Everything the D port is checked against: the native bridges (ctest), the DSP's parity with
# the C++ effects and its unit tests (test-dsp.sh), the engine, NAM through D (unit tests, and
# parity with the C++ core on its example models), and the adapters (no device stream is
# started). Every D build runs unoptimized and with -O -inline.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
cmake -S d -B "$build_dir" -DNAMX_D_BACKENDS=ON -DCMAKE_BUILD_TYPE=Release > /dev/null
cmake --build "$build_dir" -j"$(nproc)" > /dev/null
ctest --test-dir "$build_dir" --output-on-failure
bash d/tests/test-dsp.sh

sources=(d/source/namx/dsp/*.d d/source/namx/nam/*.d d/source/namx/interop/nam.d
    d/source/namx/interop/effects.d)
nam_sources=(d/source/namx/nam/*.d)
for mode in "${modes[@]}"; do
    flags_for "$mode"
    dmd -de "${flags[@]}" -Id/source -Jd/data -of="$scratch/engine" d/tests/engine_test.d \
        "${sources[@]}" "${links[@]}"
    echo "== Engine, $mode"
    "$scratch/engine"
    dmd -de "${flags[@]}" -unittest -main -Id/source -of="$scratch/nam-units" "${nam_sources[@]}"
    echo "== NAM unit tests, $mode"
    "$scratch/nam-units"
    dmd -de "${flags[@]}" -Id/source -of="$scratch/nam-parity" d/tests/nam_parity.d \
        "${nam_sources[@]}" d/source/namx/interop/nam.d "${links[@]}"
    echo "== NAM parity, $mode"
    "$scratch/nam-parity"
done
dmd -de -Id/source -of="$scratch/interop" d/tests/interop_test.d d/source/namx/interop/nam.d \
    "${links[@]}"
echo "== Interop"
"$scratch/interop"
dmd -de -Id/source -Jd/data -of="$scratch/backend" d/tests/backend_test.d "${sources[@]}" \
    d/source/namx/interop/backend.d "${links[@]}" -L-lnamx_backend
echo "== Backend adapters"
"$scratch/backend"
