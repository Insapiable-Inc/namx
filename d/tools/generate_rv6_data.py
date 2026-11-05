#!/usr/bin/env python3
"""Writes the Boss RV-6's measured early responses for the D Reverb, from the C++ data in
src/dsp/Rv6EarlyData.h (which tools/capture/rv6_early.py --write measures from the captures):

    d/data/rv6-early.bin    every kernel's taps, int16 little-endian: A's, then B's, mode by mode
    d/data/rv6-early.json   where each mode's taps start, how many there are, and the rest of
                            its kernel (namx.dsp.rv6early reads both while compiling)

Regenerate whenever that header changes, from anywhere:

    python3 -I d/tools/generate_rv6_data.py

The kernels are copied as they are, in the C++ Mode order (Modulate, Spring, Plate, Hall, Room,
Shimmer; the modes without one are left out); numbers are written as the shortest decimal that
reads back as the same float. Never edit the outputs by hand. Standard library only.
"""
import re
import struct
import sys
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[2]
SOURCE = REPOSITORY / "src/dsp/Rv6EarlyData.h"
TAPS = REPOSITORY / "d/data/rv6-early.bin"
LAYOUT = REPOSITORY / "d/data/rv6-early.json"

# The C++ rv6::Mode order: EARLY has one entry per mode, empty where a mode has no kernel.
MODES = ["modulate", "spring", "plate", "hall", "room", "shimmer"]

ARRAY = re.compile(r"std::array<int16_t,\s*(\d+)>\s*(\w+)\s*\{\{(.*?)\}\};", re.S)
TABLE = re.compile(r"std::array<EarlyKernel,\s*(\d+)>\s*EARLY\s*\{\s*\{(.*?)\}\s*\};", re.S)
FLOAT = r"(-?[\d.]+(?:e[-+]?\d+)?)f"
KERNEL = re.compile(
    r"EarlyKernel\{\s*(\w+)\.data\(\),\s*(\w+)\.data\(\),\s*(\d+),\s*(\d+),\s*(\d+),\s*(\d+),"
    rf"\s*{FLOAT},\s*{FLOAT},\s*{FLOAT},\s*\{{([^}}]*)\}}\s*\}}", re.S)
EMPTY = re.compile(r"EarlyKernel\{\s*\}")


def fail(message):
    sys.exit(f"generate_rv6_data.py: {message}")


def arrays(text):
    found = {}
    for size, name, body in ARRAY.findall(text):
        values = [int(v) for v in body.replace("\n", "").split(",") if v.strip()]
        if len(values) != int(size):
            fail(f"{name} declares {size} taps and lists {len(values)}")
        if not all(-32768 <= v <= 32767 for v in values):
            fail(f"{name} has a tap outside int16")
        found[name] = values
    return found


def kernels(text, taps):
    table = TABLE.search(text)
    if not table or int(table.group(1)) != len(MODES):
        fail(f"no EARLY table of {len(MODES)} entries")
    entries = re.findall(r"EarlyKernel\{(?:[^{}]|\{[^{}]*\})*\}", table.group(2))
    if len(entries) != len(MODES):
        fail(f"EARLY lists {len(entries)} kernels, not {len(MODES)}")
    result = {}
    for mode, entry in zip(MODES, entries):
        if EMPTY.fullmatch(entry):
            continue
        match = KERNEL.fullmatch(entry)
        if not match:
            fail(f"cannot read {mode}'s kernel: {entry[:60]}…")
        (a, b, length, offset, fade_in, fade_out, scale, rate, decay_from,
         levels) = match.groups()
        for name in (a, b):
            if name not in taps or len(taps[name]) != int(length):
                fail(f"{mode}'s kernel names {name}, which isn't {length} taps")
        level_db = [v.strip().removesuffix("f") for v in levels.split(",")]
        if len(level_db) != 5:
            fail(f"{mode}'s kernel has {len(level_db)} Time levels, not 5")
        result[mode] = dict(a=taps[a], b=taps[b], offset=offset, fade_in=fade_in,
                            fade_out=fade_out, scale=scale, rate=rate, decay_from=decay_from,
                            level_db=level_db)
    return result


def as_float(text):
    """The float32 a C++ float literal holds."""
    return struct.unpack("<f", struct.pack("<f", float(text)))[0]


def number(text):
    """The shortest decimal that reads back as the same float32 (as the D exporter wrote them)."""
    value = as_float(text)
    if value == 0 or abs(value) >= 1e-3:
        for decimals in range(12):
            candidate = f"{value:.{decimals}f}"
            if as_float(candidate) == value:
                return candidate
    for precision in range(1, 18):
        candidate = f"{value:.{precision}g}"
        if as_float(candidate) == value:
            return candidate
    fail(f"{text} doesn't round-trip")


def write(found):
    entries, at = [], 0
    with TAPS.open("wb") as taps:
        for mode, k in found.items():
            for side in ("a", "b"):
                taps.write(struct.pack(f"<{len(k[side])}h", *k[side]))
            levels = ", ".join(number(v) for v in k["level_db"])
            entries.append(
                f'  {{"mode": "{mode}", "tapsFrom": {at}, "taps": {len(k["a"])}, '
                f'"offsetSamples": {k["offset"]}, "fadeInSamples": {k["fade_in"]}, '
                f'"fadeOutSamples": {k["fade_out"]}, "scale": {number(k["scale"])}, '
                f'"rateHz": {number(k["rate"])}, "decayFromMs": {number(k["decay_from"])}, '
                f'"levelDb": [{levels}]}}')
            at += 2 * len(k["a"])
    LAYOUT.write_text("[\n" + ",\n".join(entries) + "\n]\n")


def main():
    text = SOURCE.read_text()
    found = kernels(text, arrays(text))
    if not found:
        fail("no kernels found")
    write(found)
    print(f"Wrote {TAPS.relative_to(REPOSITORY)} and {LAYOUT.relative_to(REPOSITORY)}: " +
          ", ".join(f"{mode} ({len(k['a'])} taps)" for mode, k in found.items()))


if __name__ == "__main__":
    main()
