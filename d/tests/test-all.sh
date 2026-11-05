#!/usr/bin/env bash
# Everything the D port is checked against: the native bridges (ctest), the DSP's parity with
# the C++ effects and its unit tests (test-dsp.sh), the engine in debug and optimized builds,
# NAM through D, and the backend adapters' linking (no device stream is started).
set -euo pipefail
cd "$(dirname "$0")/../.."
build_dir=${NAMX_D_BUILD:-/tmp/namx-d-build}
export NAMX_D_BUILD="$build_dir"
cmake -S d -B "$build_dir" -DNAMX_D_BACKENDS=ON -DCMAKE_BUILD_TYPE=Release
cmake --build "$build_dir" -j"$(nproc)"
ctest --test-dir "$build_dir" --output-on-failure
bash d/tests/test-dsp.sh

test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
sources=(d/source/namx/dsp/*.d d/source/namx/nam/*.d d/source/namx/interop/nam.d
    d/source/namx/interop/effects.d)
links=(-L-L"$build_dir" -L-lnamx_nam -L-lnamx_effects -L-rpath="$build_dir")
for mode in debug optimized; do
    flags=()
    if [[ "$mode" == optimized ]]; then
        flags=(-O -inline)
    fi
    dmd -de "${flags[@]}" -Id/source -Jd/data -of="$test_dir/engine" d/tests/engine_test.d \
        "${sources[@]}" "${links[@]}"
    "$test_dir/engine"
done
dmd -de -Id/source -of="$test_dir/interop" d/tests/interop_test.d d/source/namx/interop/nam.d \
    "${links[@]}"
"$test_dir/interop"
dmd -de -Id/source -Jd/data -of="$test_dir/backend" d/tests/backend_test.d "${sources[@]}" \
    d/source/namx/interop/backend.d "${links[@]}" -L-lnamx_backend
"$test_dir/backend"

# The D NAM port: its unit tests, and parity with the C++ core on the core's example models.
nam_sources=(d/source/namx/nam/*.d)
for mode in debug optimized; do
    flags=()
    if [[ "$mode" == optimized ]]; then
        flags=(-O -inline)
    fi
    dmd -de "${flags[@]}" -unittest -main -Id/source -of="$test_dir/nam-units" "${nam_sources[@]}"
    echo "== NAM unit tests, $mode"
    "$test_dir/nam-units"
    dmd -de "${flags[@]}" -Id/source -of="$test_dir/nam-parity" d/tests/nam_parity.d \
        "${nam_sources[@]}" d/source/namx/interop/nam.d "${links[@]}"
    echo "== NAM parity, $mode"
    "$test_dir/nam-parity"
done
