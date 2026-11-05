#!/usr/bin/env bash
# The D NAM models' speed against the C++ core's (tests/nam_bench.d), built with LDC as a release
# would be (-O3, this CPU). Arguments go to the bench: [--block N] [--seconds S] file.nam …
set -euo pipefail
cd "$(dirname "$0")/../.."
build_dir=${NAMX_D_BUILD:-$PWD/build-d}
out="$build_dir/nam-bench"
mkdir -p "$out"
ldc2 -O3 -mcpu=native -release -I=d/source -od="$out" -of="$out/nam-bench" d/tests/nam_bench.d \
    d/source/namx/nam/*.d d/source/namx/interop/nam.d \
    -L-L"$build_dir" -L-lnamx_nam -L-rpath="$build_dir"
"$out/nam-bench" "$@"
