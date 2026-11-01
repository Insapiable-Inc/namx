#!/usr/bin/env python3
"""Fit the RV-6 types' corrections in src/dsp/Rv6Reverb.h (its FITTED block) to the study.

    python -I tools/capture/fit_rv6.py --render BINARY [--write] [--rounds N] [--build CMD]
        [--modes plate hall ...]

The targets are the study's reports (captures/boss/rv-6/2026-10-31*/fit/*.json): no audio
is needed. BINARY is tools/capture/render_reverb.cpp built against the current header.
Per mode, against the pedal:

  rt60_1k    the tank's RT60 table, scaled until the rendered decay at 1 kHz (T30, A/B
             mean) matches at each of the five Time positions;
  energy_db  the wet's energy against Time, re noon, as the pedal keeps it;
  eq         the colour: the first 2 s's 1/3-octave spectrum re 1 kHz (least squares on
             the chain's own topology: high-pass, low shelf, peak, high shelf — Spring
             high-pass, two low-passes, peak);
  gain_db    the wet's energy at Level and Time noon, re the dry.

and the Tone filter, one for every mode, from Hall's sweeps at four Tone positions. Shimmer
is left as it is: its impulse responses carry the octaves' tails into every band, so
fit_rv6_shimmer.py fits it (its VOICINGS entry and the SHIMMER block) on the Shimmer
session's held notes.
Without --write it prints the comparison; with it the block is rewritten (then run
clang-format on the header). --build CMD rebuilds BINARY between --rounds. --modes fits only
those modes and leaves the others and the Tone filter as they are.
The tanks' structure (lines, taps, diffusion, the spring's geometry, Shimmer's loop) is
set by hand in the header against the same reports and the impulse responses' early
envelopes; captures/boss/rv-6/README.md → "In NAM-X" has the comparison. Room, Hall and
Plate start with the pedal's own early response (rv6_early.py, Rv6EarlyData.h): after
refitting them run rv6_early.py again (its Time fit depends on the tank).
"""
import argparse
import json
import math
from pathlib import Path
import re
import subprocess
import sys

import numpy as np
from scipy import optimize

sys.path.insert(0, str(Path(__file__).resolve().parent))
import analyze_rv6 as rv  # noqa: E402

REPOSITORY = Path(__file__).resolve().parents[2]
HEADER = REPOSITORY / "src/dsp/Rv6Reverb.h"
STUDY = REPOSITORY / "captures/boss/rv-6"
FS = rv.FS
MODES = ["modulate", "spring", "plate", "hall", "room", "shimmer"]  # Mode order
TIME = ["7:00", "9:00", "12:00", "3:00", "5:00"]
THIRDS = [63, 125, 250, 500, 1000, 2000, 4000, 8000, 12500]
KINDS = ["NONE", "LOW_PASS", "HIGH_PASS", "PEAK", "LOW_SHELF", "HIGH_SHELF"]
DEFAULT_EQ = [("HIGH_PASS", 20.0, 0.7, 0.0), ("LOW_SHELF", 200.0, 0.7, 0.0),
              ("PEAK", 2000.0, 1.0, 0.0), ("HIGH_SHELF", 6000.0, 0.7, 0.0)]


def targets():
    first = json.loads((STUDY / "2026-10-31/fit/rv-6.json").read_text())
    second = json.loads((STUDY / "2026-10-31-followup/fit/rv-6-followup.json").read_text())
    out = {}
    for mode in MODES:
        law = second["time_law"][mode]
        out[mode] = {
            "rt": [law[p]["rt60_s"]["1000"] for p in TIME],
            "energy": [law[p].get("energy_re_noon_db", 0.0) for p in TIME],
            "spectrum": [first["character"][mode]["spectrum_re_1k_db"][str(f)] for f in THIRDS],
            "gain": first["character"][mode]["wet_energy_re_dry_db"],
        }
    tone = second["tone_law"]
    return out, np.array(tone["centres_hz"]), {p: np.array(v) for p, v in tone["re_noon_db"].items()}


# --- The header's FITTED block ---

def braces(text, start):
    """The index just past the brace block opening at text[start]."""
    depth = 0
    for i in range(start, len(text)):
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        if depth == 0:
            return i + 1
    raise ValueError("unbalanced braces")


def numbers(text):
    return [float(v) for v in re.findall(r"-?\d+(?:\.\d+)?(?:e[-+]?\d+)?", text)]


def read_block():
    text = HEADER.read_text()
    begin, end = text.index("// BEGIN FITTED"), text.index("// END FITTED")
    block = text[begin:end]
    body = block.index("{{", block.index("VOICINGS")) + 1
    voicings, i = [], body + 1
    while len(voicings) < len(MODES):
        i = block.index("{", i)
        j = braces(block, i)
        entry = block[i + 1:j - 1]
        parts, k = [], 0
        while k < len(entry):
            if entry[k] == "{":
                e = braces(entry, k)
                parts.append(entry[k:e])
                k = e
            elif entry[k].isdigit() or entry[k] == "-":
                m = re.match(r"-?\d+(\.\d+)?f?", entry[k:])
                parts.append(m.group(0))
                k += len(m.group(0))
            else:
                k += 1
        rt, energy, gain, eq = parts[0], parts[1], parts[2], parts[3]
        sections = [(kind, *numbers(rest))
                    for kind, rest in re.findall(r"FilterKind::(\w+),\s*([^}]*)", eq)]
        voicings.append({"rt": numbers(rt),
                         "energy": numbers(energy) or [0.0] * 5,
                         "gain": float(gain.rstrip("f")),
                         "eq": sections})
        i = j
    tone_text = block[block.index("ToneShape TONE{"):]
    t = numbers(tone_text)
    tone = {"freq": t[0:6], "low": t[6:11], "peak": t[11:16], "high": t[16:21]}
    return text, begin, end, voicings, tone


def f(v):
    v = 0.0 if abs(v) < 1e-6 else v
    text = f"{v:.1f}" if abs(v) >= 1000 else f"{v:.4g}"
    return (text if ("." in text or "e" in text) else text + ".0") + "f"


def write_block(text, begin, end, voicings, tone):
    lines = ["// BEGIN FITTED (tools/capture/fit_rv6.py --write rewrites this block)",
             "constexpr array<Voicing, MODE_COUNT> VOICINGS{{"]
    for v in voicings:
        eq = ", ".join(f"{{FilterKind::{k}, {f(hz)}, {f(q)}, {f(g)}}}" for k, hz, q, g in v["eq"])
        lines.append(f"    {{{{{', '.join(map(f, v['rt']))}}}, {{{', '.join(map(f, v['energy']))}}}, "
                     f"{f(v['gain'])}, {{{{{eq}}}}}}},")
    lines.append("}};")
    lines.append("")
    lines.append(f"constexpr ToneShape TONE{{{', '.join(map(f, tone['freq']))}, "
                 f"{{{', '.join(map(f, tone['low']))}}}, {{{', '.join(map(f, tone['peak']))}}}, "
                 f"{{{', '.join(map(f, tone['high']))}}}}};")
    HEADER.write_text(text[:begin] + "\n".join(lines) + "\n" + text[end:])


# --- RBJ biquads, as BiquadChain.h designs them ---

def biquad_db(kind, hz, q, gain_db, freqs):
    if kind == "NONE" or hz >= 0.49 * FS:
        return np.zeros_like(freqs)
    w = 2 * math.pi * hz / FS
    c, alpha, a = math.cos(w), math.sin(w) / (2 * q), 10 ** (gain_db / 40)
    if kind == "LOW_PASS":
        b, d = [(1 - c) / 2, 1 - c, (1 - c) / 2], [1 + alpha, -2 * c, 1 - alpha]
    elif kind == "HIGH_PASS":
        b, d = [(1 + c) / 2, -(1 + c), (1 + c) / 2], [1 + alpha, -2 * c, 1 - alpha]
    elif kind == "PEAK":
        b, d = [1 + alpha * a, -2 * c, 1 - alpha * a], [1 + alpha / a, -2 * c, 1 - alpha / a]
    elif kind == "LOW_SHELF":
        r = 2 * math.sqrt(a) * alpha
        b = [a * ((a + 1) - (a - 1) * c + r), 2 * a * ((a - 1) - (a + 1) * c), a * ((a + 1) - (a - 1) * c - r)]
        d = [(a + 1) + (a - 1) * c + r, -2 * ((a - 1) + (a + 1) * c), (a + 1) + (a - 1) * c - r]
    else:  # HIGH_SHELF
        r = 2 * math.sqrt(a) * alpha
        b = [a * ((a + 1) + (a - 1) * c + r), -2 * a * ((a - 1) + (a + 1) * c), a * ((a + 1) + (a - 1) * c - r)]
        d = [(a + 1) - (a - 1) * c + r, 2 * ((a - 1) - (a + 1) * c), (a + 1) - (a - 1) * c - r]
    z = np.exp(-1j * 2 * np.pi * np.asarray(freqs) / FS)
    h = (b[0] + b[1] * z + b[2] * z * z) / (d[0] + d[1] * z + d[2] * z * z)
    return 20 * np.log10(np.abs(h))


def chain_db(sections, freqs, unity=1000.0):
    total = np.zeros(len(freqs))
    for s in sections:
        total += biquad_db(*s, freqs) - biquad_db(*s, [unity])[0]
    return total


# --- Rendering and measuring the model ---

def render(binary, mode, time_pct, seconds):
    x = np.zeros(int(seconds * FS), np.float32)
    x[0] = 1.0
    out = subprocess.run([str(binary), str(3 + MODES.index(mode)), str(time_pct), "50", "0", "0", "50"],
                         input=x.tobytes(), capture_output=True, check=True).stdout
    y = np.frombuffer(out, np.float32).reshape(-1, 2).astype(float)
    return rv.bandlimit(y[:, 0] - x), rv.bandlimit(y[:, 1] - x)


def measure(a, b):
    n = len(a)
    noise = slice(n - int(0.6 * FS), n - int(0.1 * FS))
    rt = [rv.rt60(h, 1000, noise)[0] for h in (a, b)]
    onset = rv.onset_ms((a + b) / 2)[0] / 1000
    s = slice(int(onset * FS), int((onset + 2) * FS))
    levels = np.array([10 * np.log10(np.sum(rv.band((a + b) / 2, fc, 3)[s] ** 2)) for fc in THIRDS])
    return {"rt": float(np.mean(rt)), "energy": float(10 * np.log10((np.sum(a * a) + np.sum(b * b)) / 2)),
            "spectrum": levels - levels[THIRDS.index(1000)]}


# Where each kind of section may sit, Hz (its Q stays as written: 9 band levels can't pin
# down 12 free parameters).
EQ_RANGE = {"HIGH_PASS": (20, 400), "LOW_PASS": (2000, 16000), "LOW_SHELF": (60, 1000),
            "PEAK": (250, 10000), "HIGH_SHELF": (1500, 12000)}


def fit_eq(sections, correction_db):
    """New chain parameters: the old chain's response plus `correction_db`, least squares on
    each section's frequency and gain (a small penalty keeps the gains modest)."""
    freqs = np.array(THIRDS, float)
    goal = chain_db(sections, freqs) + correction_db
    weights = np.where(freqs < 100, 0.5, 1.0)

    def unpack(p):
        return [(k, math.exp(p[2 * i]), q, p[2 * i + 1]) for i, (k, _, q, _) in enumerate(sections)]

    def residual(p):
        gains = p[1::2]
        return np.concatenate([weights * (chain_db(unpack(p), freqs) - goal), 0.1 * gains])

    p0 = np.concatenate([[math.log(s[1]), s[3]] for s in sections])
    lo = np.concatenate([[math.log(EQ_RANGE[s[0]][0]), -18] for s in sections])
    hi = np.concatenate([[math.log(EQ_RANGE[s[0]][1]), 18] for s in sections])
    fit = optimize.least_squares(residual, np.clip(p0, lo + 1e-9, hi - 1e-9), bounds=(lo, hi))
    error = chain_db(unpack(fit.x), freqs) - goal
    return unpack(fit.x), float(np.sqrt(np.mean(error ** 2)))


def fit_tone(tone, centres, curves):
    keep = (centres >= 100) & (centres <= 12000)
    freqs = centres[keep]
    order = ["7:00", "9:00", "3:00", "5:00"]

    def unpack(p):
        freq = [math.exp(p[0]), math.exp(p[1]), math.exp(p[2]), math.exp(p[3]), math.exp(p[4]), math.exp(p[5])]
        gains = {pos: p[6 + 3 * i:9 + 3 * i] for i, pos in enumerate(order)}
        return freq, gains

    def residual(p):
        freq, gains = unpack(p)
        out = []
        for pos in order:
            g = gains[pos]
            model = (biquad_db("LOW_SHELF", freq[0], freq[1], g[0], freqs)
                     + biquad_db("PEAK", freq[2], freq[3], g[1], freqs)
                     + biquad_db("HIGH_SHELF", freq[4], freq[5], g[2], freqs))
            out.append(model - curves[pos][keep])
        return np.concatenate(out)

    index = {pos: TIME.index(pos) for pos in order}
    p0 = [math.log(v) for v in tone["freq"]] + [tone[k][index[pos]] for pos in order for k in ("low", "peak", "high")]
    lo = [math.log(60), math.log(0.3), math.log(1500), math.log(0.5), math.log(1000), math.log(0.3)] + [-24] * 12
    hi = [math.log(1500), math.log(2.0), math.log(8000), math.log(6.0), math.log(10000), math.log(2.0)] + [24] * 12
    fit = optimize.least_squares(residual, np.clip(p0, lo, hi), bounds=(lo, hi))
    freq, gains = unpack(fit.x)
    new = {"freq": freq}
    for k, key in enumerate(("low", "peak", "high")):
        new[key] = [float(gains[p][k]) if p in gains else 0.0 for p in TIME]
    return new, float(np.sqrt(np.mean(fit.fun ** 2)))


def round_once(binary, write, only=None):
    goal, centres, curves = targets()
    text, begin, end, voicings, tone = read_block()
    report = {}
    for m, mode in enumerate(MODES):
        if mode == "shimmer" or (only and mode not in only):
            continue  # Shimmer: fit_rv6_shimmer.py
        v, g = voicings[m], goal[mode]
        if not v["eq"]:
            v["eq"] = list(DEFAULT_EQ)
        rows = []
        for i, pos in enumerate(TIME):
            seconds = float(np.clip(3.0 * g["rt"][i] + 1.0, 6.0, 40.0))
            rows.append(measure(*render(binary, mode, rv.clock_fraction(pos) * 100, seconds)))
        noon = rows[2]
        report[mode] = {"rt_model": [r["rt"] for r in rows], "rt_pedal": g["rt"],
                        "energy_model": [r["energy"] - noon["energy"] for r in rows], "energy_pedal": g["energy"],
                        "spectrum_model": noon["spectrum"].round(1).tolist(), "spectrum_pedal": g["spectrum"],
                        "gain_model": noon["energy"], "gain_pedal": g["gain"]}
        v["rt"] = [old * want / got for old, want, got in zip(v["rt"], g["rt"], report[mode]["rt_model"])]
        v["energy"] = [old + want - got for old, want, got in
                       zip(v["energy"], g["energy"], report[mode]["energy_model"])]
        before = chain_db(v["eq"], np.array(THIRDS, float))
        v["eq"], eq_rms = fit_eq(v["eq"], np.array(g["spectrum"]) - noon["spectrum"])
        after = chain_db(v["eq"], np.array(THIRDS, float))
        # The new EQ changes the wet's energy too: estimate it from the band energies' shift.
        band_energy = 10 ** (noon["spectrum"] / 10)
        shift = 10 * np.log10(np.sum(band_energy * 10 ** ((after - before) / 10)) / np.sum(band_energy))
        v["gain"] = v["gain"] + g["gain"] - noon["energy"] - shift
        report[mode]["eq_fit_rms_db"] = eq_rms
    if not only:
        tone, tone_rms = fit_tone(tone, centres, curves)
        report["tone_fit_rms_db"] = tone_rms
    if write:
        write_block(text, begin, end, voicings, tone)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--render", type=Path, required=True)
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--build")
    parser.add_argument("--modes", nargs="+", choices=[m for m in MODES if m != "shimmer"])
    args = parser.parse_args()
    for r in range(args.rounds):
        report = round_once(args.render, args.write, args.modes)
        print(f"Round {r + 1}")
        for mode in MODES:
            if mode not in report:
                print(f"  {mode:9s} " + ("fitted by fit_rv6_shimmer.py" if mode == "shimmer" else "left as it is"))
                continue
            q = report[mode]
            print(f"  {mode:9s} RT 1k model/pedal " + " ".join(f"{a:.2f}/{b:.2f}" for a, b in zip(q["rt_model"], q["rt_pedal"]))
                  + f" | energy re noon " + " ".join(f"{a:+.1f}/{b:+.1f}" for a, b in zip(q["energy_model"], q["energy_pedal"]))
                  + f" | wet {q['gain_model']:+.1f}/{q['gain_pedal']:+.1f} dB | EQ fit {q['eq_fit_rms_db']:.1f} dB rms")
            print(f"  {'':9s} spectrum model/pedal " + " ".join(f"{fc}:{a:+.0f}/{b:+.0f}" for fc, a, b in
                                                              zip(THIRDS, q["spectrum_model"], q["spectrum_pedal"])))
        if "tone_fit_rms_db" in report:
            print(f"  Tone fit {report['tone_fit_rms_db']:.2f} dB rms")
        if args.build and r + 1 < args.rounds:
            subprocess.run(args.build, shell=True, check=True)


if __name__ == "__main__":
    main()
