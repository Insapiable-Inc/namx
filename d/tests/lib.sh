# Sourced by the test scripts. Runs from the repository's root; sets
#   build_dir   the C++ NAM core's build (NAMX_D_BUILD, default build-d/ at the root: git-ignored)
#   scratch     a fresh directory under it for this run's binaries and renders, removed on exit;
#               TMPDIR too, so a test's temporary files (std.file.tempDir) land there, not in /tmp
#   links       the linker flags for the C++ NAM core's bridge (the NAM parity reference)
#   modes       the D builds every test runs in: unoptimized, and -O -inline (an inliner bug once
#               showed only there); flags_for MODE sets `flags` to a mode's dmd flags.
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
build_dir=${NAMX_D_BUILD:-$PWD/build-d}
export NAMX_D_BUILD=$build_dir
mkdir -p "$build_dir"
scratch=$(mktemp -d "$build_dir/run.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR=$scratch
links=(-L-L"$build_dir" -L-lnamx_nam -L-rpath="$build_dir")
modes=(debug optimized)

flags_for() {
    flags=()
    if [[ "$1" == optimized ]]; then
        flags=(-O -inline)
    fi
}

# No test may reach a running audio server (the JACK backend's test checks the failure path).
export PIPEWIRE_REMOTE=none JACK_DEFAULT_SERVER=none JACK_NO_START_SERVER=1
