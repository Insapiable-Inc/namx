#!/usr/bin/env bash
# Builds namx-d, the D engine through JACK (app/namx_d.d), with LDC for this CPU, into the
# build directory (NAMX_D_BUILD, default build-d/ at the repository root). Run it with --help.
set -euo pipefail
cd "$(dirname "$0")/../.."
build_dir=${NAMX_D_BUILD:-$PWD/build-d}
mkdir -p "$build_dir/namx-d.objects"
ldc2 -O3 -mcpu=native -release -I=d/source -J=d/data -od="$build_dir/namx-d.objects" \
    -of="$build_dir/namx-d" d/app/namx_d.d d/source/namx/dsp/*.d d/source/namx/nam/*.d \
    d/source/namx/audio/*.d -L-ljack
echo "$build_dir/namx-d"
