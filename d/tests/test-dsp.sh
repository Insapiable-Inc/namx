#!/usr/bin/env bash
# The DSP's parity with the C++ effects, every case (d/tests/parity/run.sh), and the DSP
# modules' own unit tests, unoptimized and with -O -inline (an inliner bug once showed only in
# the second).
set -euo pipefail
cd "$(dirname "$0")/../.."
bridge_dir=${NAMX_D_BUILD:-/tmp/namx-d-build}
export NAMX_D_BUILD="$bridge_dir"
bash d/tests/parity/run.sh
cmake --build "$bridge_dir" --target namx_nam -j"$(nproc)" > /dev/null
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
for mode in debug optimized; do
    flags=()
    if [[ "$mode" == optimized ]]; then
        flags=(-O -inline)
    fi
    dmd -de "${flags[@]}" -unittest -main -Id/source -Jd/data -of="$test_dir/units" d/source/namx/dsp/*.d \
        d/source/namx/nam/*.d \
        d/source/namx/interop/effects.d d/source/namx/interop/nam.d \
        -L-L"$bridge_dir" -L-lnamx_effects -L-lnamx_nam -L-rpath="$bridge_dir"
    echo "== DSP unit tests, $mode"
    "$test_dir/units"
done
