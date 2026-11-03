#!/usr/bin/env bash
# The DSP's parity with the C++ effects, every case (d/tests/parity/run.sh), and the DSP
# modules' own unit tests.
set -euo pipefail
cd "$(dirname "$0")/../.."
bash d/tests/parity/run.sh
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
bridge_dir=${NAMX_D_BUILD:-/tmp/namx-d-build}
dmd -de -unittest -main -Id/source -of="$test_dir/units" d/source/namx/dsp/*.d \
    d/source/namx/interop/effects.d d/source/namx/interop/nam.d \
    -L-L"$bridge_dir" -L-lnamx_effects -L-lnamx_nam -L-rpath="$bridge_dir"
"$test_dir/units"
