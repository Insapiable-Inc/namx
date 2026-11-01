#!/usr/bin/env python3
"""Fit the RV-6 Shimmer (src/dsp/Rv6Reverb.h: the SHIMMER block and Shimmer's VOICINGS entry)
to the Shimmer session by simulation.

    python -I tools/capture/fit_rv6_shimmer.py --render BINARY --audio WAV_DIRECTORY
        [--block-ms 20 40 ...] [--forward-delay-ms 0 40 ...] [--write] [--evaluate]
        [--report JSON] [--figure SVG]

BINARY is tools/capture/render_rv6.cpp built against the current header; WAV_DIRECTORY holds
the session's recordings and played/ files (captures/boss/rv-6/2026-11-01-shimmer: only the
sidecars and fit/rv-6-shimmer.json are in git). NAM-X renders each held note and the 82 Hz
pluck at the take's knob settings, from the played file (silence where the marker went to the
loopback only), and is measured by analyze_rv6's own line code (note_lines, pluck_lines_of)
against the pedal's numbers in the session's rv-6-shimmer.json:

  steady   each line's held level re the dry note, A and B averaged in power, where the
           pedal's is 20 dB over its floor;
  decay    each line's fall after the note, re its held level, 0.2-2.5 s after the stop,
           where the pedal's is 10 dB over its floor;
  pluck    the 82 Hz pluck's 1x-8x re the dry pluck's peak, its first 4 s, and each line's
           peak on its own.

Onsets aren't fitted (10 ms steps): the shifter's block (each pass up an octave) and the
forward octave's delay (the first) set them, so each pair of --block-ms and
--forward-delay-ms gets its own fit and the report compares their onsets. Free: the forward gain and the shifted
share at Tone noon and 5:00 (7:00 is none of either), the shared recirculation's gain, the
the share of it the loop loses, the climb's, the forward octave's and the 1x's bands, the
longer tank's level, the tank's RT60 at 1 kHz with nothing shifted at Time 7:00,
noon and 5:00 (9:00 and 3:00 follow the pedal's 1 kHz law), the wet's gain and its energy
at Time 7:00 and 5:00. --write rewrites the header with the best block's fit (then run
clang-format); --evaluate only measures the header as it stands. --figure draws the pedal's
lines (thin) and NAM-X's (thick) for the held notes, A and B in power.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
from pathlib import Path
import re
import subprocess
import sys

import numpy as np
from scipy import optimize
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parent))
import analyze_rv6 as rv  # noqa: E402
import fit_rv6  # noqa: E402

REPOSITORY = Path(__file__).resolve().parents[2]
HEADER = REPOSITORY / "src/dsp/Rv6Reverb.h"
SESSION = REPOSITORY / "captures/boss/rv-6/2026-11-01-shimmer"
FS = rv.FS
SHIMMER_MODE = 5
# The pedal's RT60 at 1 kHz across Time (2026-10-31 bursts): 9:00 and 3:00 follow it.
PEDAL_RT_LAW = [2.7, 2.9, 8.5, 11.8, 14.9]
PLUCK_F0 = 82.41
NAMES = ["forward_noon", "forward_5", "share_noon", "share_5", "back_gain", "share_loss", "shift_hp",
         "shift_lp", "forward_hp", "forward_lp", "band_hp", "band_lp", "long_gain", "rt_noon", "rt_7_ratio",
         "rt_5_ratio", "gain_db", "energy_7", "energy_5"]
LOG = {"forward_noon", "forward_5", "back_gain", "shift_hp", "shift_lp", "forward_hp", "forward_lp", "band_hp",
       "band_lp", "long_gain", "rt_noon", "rt_7_ratio", "rt_5_ratio"}
BOUNDS = {"forward_noon": (0.02, 10), "forward_5": (0.02, 12), "share_noon": (0.0, 0.45),
          "share_5": (0.0, 0.5), "back_gain": (0.1, 12), "share_loss": (0.0, 1.0), "shift_hp": (40, 500), "shift_lp": (800, 14000),
          "forward_hp": (40, 600), "forward_lp": (1000, 16000), "long_gain": (0.01, 3.0),
          "band_hp": (40, 800), "band_lp": (300, 8000), "rt_noon": (0.8, 40), "rt_7_ratio": (0.05, 1.2),
          "rt_5_ratio": (0.9, 4.0), "gain_db": (-50, 10), "energy_7": (-12, 12), "energy_5": (-12, 12)}


def power_mean(a, b):
    return 10 * np.log10((10 ** (np.asarray(a) / 10) + 10 ** (np.asarray(b) / 10)) / 2)


def clock_fraction(position):
    return rv.clock_fraction(position)


def takes():
    """The session's Shimmer takes this fit uses: held single notes and the plucks."""
    meta = {p.stem: json.loads(p.read_text()) for p in SESSION.glob("*.json") if p.stem != "rig"}
    used = {}
    for name, m in meta.items():
        spec = m["signal"]
        if m["settings"].get("Mode") != "Shimmer":
            continue
        if (spec["type"] == "sine" and not isinstance(spec["freq"], list)) or name == "shimmer-plucks":
            used[name] = m
    return used


def tables(p):
    fn, f5, sn, s5 = p["forward_noon"], p["forward_5"], p["share_noon"], p["share_5"]
    rn = p["rt_noon"]
    r7, r5 = rn * p["rt_7_ratio"], rn * p["rt_5_ratio"]
    nine = r7 * PEDAL_RT_LAW[1] / PEDAL_RT_LAW[0]
    three = rn * (r5 / rn) ** (math.log(PEDAL_RT_LAW[3] / PEDAL_RT_LAW[2]) /
                               math.log(PEDAL_RT_LAW[4] / PEDAL_RT_LAW[2]))
    e7, e5 = p["energy_7"], p["energy_5"]
    return {"forward": [0.0, 0.4 * fn, fn, fn + 0.6 * (f5 - fn), f5],
            "share": [0.0, 0.4 * sn, sn, sn + 0.6 * (s5 - sn), s5],
            "rt60": [r7, nine, rn, three, r5],
            "energy": [e7, 0.6 * e7, 0.0, 0.6 * e5, e5]}


def overrides(p, block_ms, delay_ms):
    t = tables(p)
    out = [f"{k}={','.join(f'{v:.6g}' for v in t[k])}" for k in ("forward", "share", "rt60", "energy")]
    out += [f"{k}={p[k]:.6g}" for k in ("back_gain", "share_loss", "shift_hp", "shift_lp", "forward_hp",
                                         "forward_lp", "band_hp", "band_lp", "long_gain", "gain_db")]
    return out + [f"block_ms={block_ms:g}", f"forward_delay_ms={delay_ms:g}"]


def render_take(binary, audio, name, m, args):
    played, _ = sf.read(audio / "played" / f"{name}.wav", dtype="float32")
    x = played.copy()
    x[:m["signal_start"]] = 0.0  # the marker went to the loopback only
    s = m["settings"]
    knobs = [str(SHIMMER_MODE)] + [f"{clock_fraction(s[k]):.6g}" for k in ("Time", "Tone", "Level")]
    out = subprocess.run([str(binary), *knobs, *args], input=x.tobytes(), capture_output=True, check=True).stdout
    y = np.frombuffer(out, np.float32).reshape(-1, 2).astype(float)
    dry = x.astype(float)
    offset = m["signal_start"] / FS
    return [(rv.bandlimit(y[:, ch] - dry), rv.bandlimit(dry), offset) for ch in (0, 1)]


def measure_take(binary, audio, name, m, args):
    outs = render_take(binary, audio, name, m, args)
    spec = m["signal"]
    if name == "shimmer-plucks":
        return {out: rv.pluck_lines_of(*parts, PLUCK_F0, 0.0) for out, parts in zip("AB", outs)}
    return {out: rv.note_lines(*parts, spec["seconds"], spec["freq"]) for out, parts in zip("AB", outs)}


def measure_all(binary, audio, used, args):
    with ThreadPoolExecutor(max_workers=len(used)) as pool:
        futures = {name: pool.submit(measure_take, binary, audio, name, m, args) for name, m in used.items()}
        return {name: f.result() for name, f in futures.items()}


def pedal_numbers():
    report = json.loads((SESSION / "fit/rv-6-shimmer.json").read_text())
    pedal = {}
    for key, entry in report["held"].items():
        name, out = key.rsplit("_", 1)
        pedal.setdefault(name, {})[out] = entry
    pedal["shimmer-plucks"] = {out: report["plucks"][f"82_{out}"] for out in "AB"}
    return pedal


def compare(pedal, model, used, details=False):
    """The residual vector (dB, weighted) and, with details, a per-take table."""
    residual, table = [], {}
    for name, m in used.items():
        p, q = pedal[name], model[name]
        rows = {}
        if name == "shimmer-plucks":
            for k in ("1x", "2x", "4x", "8x"):
                a = power_mean(p["A"]["lines"][k]["trajectory_100ms"], p["B"]["lines"][k]["trajectory_100ms"])
                b = power_mean(q["A"]["lines"][k]["trajectory_100ms"], q["B"]["lines"][k]["trajectory_100ms"])
                n = min(len(a), len(b), 42)  # -0.2 to 4 s
                keep = a[:n] > np.max(a) - 40
                d = (b[:n] - a[:n])[keep]
                residual.extend(d / 3 / math.sqrt(max(1, len(d)) / 5))
                residual.append(float(np.max(b[:n]) - np.max(a)))  # the peak itself: the low E's octave
                rows[k] = {"pedal_peak_db": float(np.max(a)), "model_peak_db": float(np.max(b[:n])),
                           "rms_db": float(np.sqrt(np.mean(d ** 2))) if len(d) else None}
            table[name] = rows
            continue
        seconds = m["signal"]["seconds"]
        for k, pa in p["A"]["lines"].items():
            pb = p["B"]["lines"][k]
            ma, mb = q["A"]["lines"][k], q["B"]["lines"][k]
            floor = max(pa["floor_db"], pb["floor_db"])
            held = float(power_mean(pa["steady_db"], pb["steady_db"]))
            model_held = float(power_mean(ma["steady_db"], mb["steady_db"]))
            row = {"pedal_db": round(held, 1), "model_db": round(model_held, 1)}
            if held > floor + 20:
                residual.append(model_held - held)
                tp = power_mean(pa["trajectory_100ms"], pb["trajectory_100ms"]) - held
                tm = power_mean(ma["trajectory_100ms"], mb["trajectory_100ms"]) - model_held
                t = -0.2 + 0.1 * np.arange(min(len(tp), len(tm)))
                span = (t >= seconds + 0.2) & (t <= seconds + 2.5) & (tp[:len(t)] > floor + 10 - held)
                d = (tm[:len(t)] - tp[:len(t)])[span]
                if len(d):
                    residual.extend(d / 4 / math.sqrt(len(d) / 5))
                    row["decay_rms_db"] = round(float(np.sqrt(np.mean(d ** 2))), 1)
                for side, a, b in (("A", pa, ma), ("B", pb, mb)):
                    if a.get("onset_ms") is not None and b.get("onset_ms") is not None:
                        row[f"onset_{side}"] = [round(a["onset_ms"]), round(b["onset_ms"])]
            elif model_held > floor + 10:
                residual.append((model_held - floor - 10) / 2)  # an octave the pedal hasn't
            rows[k] = row
        table[name] = rows
    residual = np.array(residual)
    return (residual, table) if details else residual


def to_vector(p):
    return np.array([math.log(p[k]) if k in LOG else p[k] for k in NAMES])


def from_vector(v):
    return {k: (math.exp(x) if k in LOG else float(x)) for k, x in zip(NAMES, v)}


def bounds():
    lo = [math.log(BOUNDS[k][0]) if k in LOG else BOUNDS[k][0] for k in NAMES]
    hi = [math.log(BOUNDS[k][1]) if k in LOG else BOUNDS[k][1] for k in NAMES]
    return np.array(lo), np.array(hi)


FIGURE_TAKES = ["shimmer-tone-0082", "shimmer-tone-0165", "shimmer-tone-0330", "shimmer-tone-0659",
                "shimmer-tone-1319", "shimmer-tone-2637", "shimmer-tone-0330-tone-0700",
                "shimmer-tone-0330-tone-0500", "shimmer-tone-0330-time-0700", "shimmer-tone-0330-time-0500"]


def figure(path, pedal, model, title):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    colours = {"1x": "black", "2x": "tab:blue", "4x": "tab:orange", "8x": "tab:green", "16x": "tab:red"}
    fig, axes = plt.subplots(2, 5, figsize=(22, 8.5), sharey=True)
    for ax, name in zip(axes.flat, FIGURE_TAKES):
        for k, colour in colours.items():
            if k not in pedal[name]["A"]["lines"]:
                continue
            for source, width in ((pedal[name], 0.7), (model[name], 1.8)):
                y = power_mean(source["A"]["lines"][k]["trajectory_100ms"], source["B"]["lines"][k]["trajectory_100ms"])
                ax.plot(-0.2 + 0.1 * np.arange(len(y)), y, color=colour, lw=width,
                        label=k if width > 1 else None)
        ax.axvspan(0, 4, color="0.93")
        ax.set_title(name.replace("shimmer-tone-", "") + " (pedal thin, NAM-X thick)", fontsize=9)
        ax.set_ylim(-90, 15)
        ax.set_xlim(-0.2, 12)
        ax.set_xlabel("s")
        ax.grid(alpha=0.3)
    axes[0, 0].set_ylabel("dB re the dry note, A and B in power")
    axes[0, 0].legend(fontsize=8)
    fig.suptitle(title)
    rv.save_figure(fig, path.parent, path.stem)


# --- The header ---

def read_shape():
    text = HEADER.read_text()
    block = text[text.index("// BEGIN FITTED SHIMMER"):text.index("// END FITTED SHIMMER")]
    v = fit_rv6.numbers(block[block.index("SHIMMER{"):])
    forward, share = v[0:5], v[5:10]
    shape = dict(zip(["back_gain", "shift_hp", "shift_lp", "band_hp", "band_lp", "block_ms", "delay_ms",
                      "share_loss", "forward_hp", "forward_lp", "long_gain"], v[10:21]))
    _, _, _, voicings, _ = fit_rv6.read_block()
    s = voicings[SHIMMER_MODE]
    p = {"forward_noon": forward[2] or 0.02, "forward_5": forward[4] or 0.02, "share_noon": share[2],
         "share_5": share[4],
         **{k: shape[k] for k in ("back_gain", "share_loss", "shift_hp", "shift_lp", "forward_hp", "forward_lp",
                                  "band_hp", "band_lp")},
         "long_gain": max(shape["long_gain"], 0.01),
         "rt_noon": s["rt"][2], "rt_7_ratio": s["rt"][0] / s["rt"][2], "rt_5_ratio": s["rt"][4] / s["rt"][2],
         "gain_db": s["gain"], "energy_7": s["energy"][0], "energy_5": s["energy"][4]}
    return p, shape["block_ms"], shape["delay_ms"]


def write_shape(p, block_ms, delay_ms):
    t = tables(p)
    f = fit_rv6.f
    text, begin, end, voicings, tone = fit_rv6.read_block()
    v = voicings[SHIMMER_MODE]
    v["rt"], v["energy"], v["gain"], v["eq"] = t["rt60"], t["energy"], p["gain_db"], []
    fit_rv6.write_block(text, begin, end, voicings, tone)
    text = HEADER.read_text()
    begin, end = text.index("// BEGIN FITTED SHIMMER"), text.index("// END FITTED SHIMMER")
    body = (f"// BEGIN FITTED SHIMMER (tools/capture/fit_rv6_shimmer.py --write rewrites this block)\n"
            f"constexpr ShimmerShape SHIMMER{{{{{', '.join(map(f, t['forward']))}}}, "
            f"{{{', '.join(map(f, t['share']))}}}, "
            + ", ".join(f(p[k]) for k in ("back_gain", "shift_hp", "shift_lp", "band_hp", "band_lp"))
            + f", {f(block_ms)}, {f(delay_ms)}, "
            + ", ".join(f(p[k]) for k in ("share_loss", "forward_hp", "forward_lp", "long_gain")) + "};\n")
    HEADER.write_text(text[:begin] + body + text[end:])


def fit(binary, audio, used, pedal, start, block_ms, delay_ms, max_nfev):
    lo, hi = bounds()
    calls = [0]

    def residual(v):
        calls[0] += 1
        return compare(pedal, measure_all(binary, audio, used, overrides(from_vector(v), block_ms, delay_ms)),
                       used)

    x0 = np.clip(to_vector(start), lo + 1e-6, hi - 1e-6)
    result = optimize.least_squares(residual, x0, bounds=(lo, hi), diff_step=0.03, loss="soft_l1",
                                    f_scale=3.0, max_nfev=max_nfev, verbose=0)
    return from_vector(result.x), float(np.sqrt(np.mean(result.fun ** 2))), calls[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--render", type=Path, required=True)
    parser.add_argument("--audio", type=Path, required=True)
    parser.add_argument("--block-ms", type=float, nargs="+")
    parser.add_argument("--forward-delay-ms", type=float, nargs="+")
    parser.add_argument("--max-nfev", type=int, default=40)
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--evaluate", action="store_true")
    parser.add_argument("--report", type=Path, help="write the comparison here (JSON)")
    parser.add_argument("--figure", type=Path, help="draw the best fit against the pedal here (SVG)")
    args = parser.parse_args()
    used, pedal = takes(), pedal_numbers()
    start, header_block, header_delay = read_shape()
    results = {}
    for block_ms in (args.block_ms or [header_block]):
        for delay_ms in (args.forward_delay_ms or [header_delay]):
            if args.evaluate:
                p, calls = start, 0
            else:
                p, _, calls = fit(args.render, args.audio, used, pedal, start, block_ms, delay_ms, args.max_nfev)
            r, table = compare(pedal, measure_all(args.render, args.audio, used, overrides(p, block_ms, delay_ms)),
                               used, True)
            rms = float(np.sqrt(np.mean(r ** 2)))
            results[(block_ms, delay_ms)] = {"block_ms": block_ms, "forward_delay_ms": delay_ms, "params": p,
                                             "tables": tables(p), "residual_rms": rms, "evaluations": calls,
                                             "takes": table}
            print(f"block {block_ms:g} ms, forward delay {delay_ms:g} ms: residual rms {rms:.3f} "
                  f"({calls} evaluations)", flush=True)
            print("  " + ", ".join(f"{k} {v:.4g}" for k, v in p.items()), flush=True)
    best = min(results, key=lambda b: results[b]["residual_rms"])
    if args.figure:
        model = measure_all(args.render, args.audio, used, overrides(results[best]["params"], *best))
        figure(args.figure, pedal, model, f"RV-6 Shimmer against NAM-X's (block {best[0]:g} ms, "
                                          f"forward delay {best[1]:g} ms): residual {results[best]['residual_rms']:.2f}")
    if args.report:
        args.report.write_text(json.dumps(list(results.values()), indent=1) + "\n")
    if args.write and not args.evaluate:
        write_shape(results[best]["params"], *best)
        print(f"Wrote the fit at block {best[0]:g} ms, forward delay {best[1]:g} ms into {HEADER}")


if __name__ == "__main__":
    main()
