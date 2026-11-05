#!/usr/bin/env bash
# Everything the D port is checked against: the native bridges (ctest), the DSP's parity with
# the C++ effects and its unit tests (test-dsp.sh), the engine, NAM through D (unit tests, and
# parity with the C++ core on its example models), and the JACK backend (no server is
# reached). Every D build runs unoptimized and with -O -inline.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
cmake -S d -B "$build_dir" -DCMAKE_BUILD_TYPE=Release > /dev/null
cmake --build "$build_dir" -j"$(nproc)" > /dev/null
ctest --test-dir "$build_dir" --output-on-failure
bash d/tests/test-dsp.sh

sources=(d/source/namx/dsp/*.d d/source/namx/nam/*.d)
nam_sources=(d/source/namx/nam/*.d)
for mode in "${modes[@]}"; do
    flags_for "$mode"
    dmd -de "${flags[@]}" -Id/source -Jd/data -of="$scratch/engine" d/tests/engine_test.d \
        "${sources[@]}"
    echo "== Engine, $mode"
    "$scratch/engine"
    dmd -de "${flags[@]}" -unittest -main -Id/source -of="$scratch/nam-units" "${nam_sources[@]}"
    echo "== NAM unit tests, $mode"
    "$scratch/nam-units"
    dmd -de "${flags[@]}" -Id/source -Id/tests -of="$scratch/nam-parity" d/tests/nam_parity.d \
        "${nam_sources[@]}" d/tests/reference/nam.d "${links[@]}"
    echo "== NAM parity, $mode"
    "$scratch/nam-parity"
done
dmd -de -Id/tests -of="$scratch/reference" d/tests/reference_test.d d/tests/reference/nam.d \
    "${links[@]}"
echo "== The C++ NAM core's bridge"
"$scratch/reference"
dmd -de -Id/source -Jd/data -of="$scratch/backend" d/tests/backend_test.d "${sources[@]}" \
    d/source/namx/audio/*.d -L-ljack
echo "== JACK backend"
"$scratch/backend"
dmd -de -Id/source -Jd/data -of="$scratch/namx-d" d/app/namx_d.d "${sources[@]}" \
    d/source/namx/audio/*.d -L-ljack
echo "== namx-d (no server: it must say so and fail)"
"$scratch/namx-d" --help > /dev/null
if "$scratch/namx-d" 2> "$scratch/namx-d.log"; then
    echo "namx-d ran without a JACK server" && exit 1
fi
grep -q "No JACK server is running" "$scratch/namx-d.log"
