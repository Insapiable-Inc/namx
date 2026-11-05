#!/usr/bin/env bash
# The D NAM models' speed against the C++ core's (tests/nam_bench.d), built with LDC as a release
# would be (-O3, this CPU). Arguments go to the bench: [--block N] [--seconds S] file.nam …
set -euo pipefail
source "$(dirname "$0")/lib.sh"
cmake --build "$build_dir" --target namx_nam -j"$(nproc)" > /dev/null
ldc2 -O3 -mcpu=native -release -I=d/source -I=d/tests -od="$scratch" -of="$scratch/nam-bench" \
    d/tests/nam_bench.d d/source/namx/nam/*.d d/tests/reference/nam.d "${links[@]}"
"$scratch/nam-bench" "$@"
