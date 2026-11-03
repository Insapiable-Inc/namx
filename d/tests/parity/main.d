module parity.main;

import parity.harness;
import std.algorithm : canFind, sort;
import std.file : exists, read;
import std.path : buildPath;
import std.stdio : writefln;

/// Runs every registered D case (or the ones named after the directory) against the C++
/// output reference.cpp wrote there: `parity <directory> [name…]`. Exit status 1 when a case
/// is past its tolerance or has no C++ output.
int main(string[] args) {
    if (args.length < 2) {
        writefln("usage: parity <directory> [case…]");
        return 2;
    }
    const directory = args[1];
    const wanted = args[2 .. $];
    auto chosen = cases.dup;
    chosen.sort!((a, b) => a.name < b.name);
    int failures = 0;
    int run = 0;
    foreach (c; chosen) {
        if (wanted.length && !wanted.canFind(c.name)) {
            continue;
        }
        const path = buildPath(directory, c.name ~ ".bin");
        if (!path.exists) {
            writefln("%-36s no C++ output (%s)", c.name, path);
            ++failures;
            continue;
        }
        const error = c.render(cast(const(float)[]) read(path));
        const passed = error <= c.tolerance;
        writefln("%-36s %.3g (tolerance %.0g)%s", c.name, error, c.tolerance,
                 passed ? "" : "  FAILED");
        failures += !passed;
        ++run;
    }
    writefln("%d case(s), %d failed", run, failures);
    return failures || !run ? 1 : 0;
}
