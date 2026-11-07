#!/usr/bin/env python3
"""Reamps a pedal with the guitar DI dataset (captures/di/: see README.md, Reamp takes).

  tools/capture/reamp.py di [--redo NAME ...]       record the dataset's missing segments, in order (and redo
                                                    the named ones); after each, Enter keeps it, r retakes it
  tools/capture/reamp.py PEDAL [--date YYYY-MM-DD]  reamp a pedal

Creates the day's session on first use — captures/boss/PEDAL/DATE-reamp, from the rig as calibrated
(same interface, cables, input gains and pads), recording Output B on input 1 for the stereo pedals
(CE-5, RV-6, RT-2) — and runs its plan, tools/capture/plans/PEDAL-reamp.json. Run it again to resume:
takes already recorded are skipped.
"""
import argparse, datetime, json, os, pathlib, subprocess, sys

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = HERE.parents[1]
RIG_FROM = REPOSITORY / "captures/boss/rt-2/2026-11-07-followup"
STEREO = {"ce-5", "rv-6", "rt-2"}
PEDALS = sorted(p.name[:-len("-reamp.json")] for p in (HERE / "plans").glob("*-reamp.json"))
# The DI dataset: (file, seconds, click bpm or 0, what to play). Bridge humbucker unless said, as in the
# calibration. The click is in the headphones only.
DATASET = [
    ("noise", 10, 0, "Guitar volume up, hands off the strings: its hum and hiss."),
    ("notes", 90, 60, "Each string, low to high: open, 5th, 7th, 12th fret, picked medium: a note every 3 clicks."),
    ("dynamics", 40, 60, "One note in three registers (low E 3rd fret, D 7th, high E 12th), picked very soft to very "
                         "hard in six steps: a pick every 2 clicks."),
    ("chords", 60, 60, "Open chords (E, A, D, G, C, Em) strummed and let ring, a chord every 4 clicks; then the same "
                       "arpeggiated."),
    ("riffs", 60, 100, "A palm-muted power-chord riff with stops, funk 16ths with muted scratches, single stabs with "
                       "~2 s of silence after."),
    ("lead", 60, 100, "A single-note line across the neck: bends, vibrato, slides, a fast run, a held note at the end."),
    ("neck", 60, 100, "The NECK pickup: chords, then a lead line."),
]


def record_dataset(capture, redo=()):
    """The dataset's missing files (and the ones named in `redo`), in order, each through the calibrated
    rig; after each, Enter keeps it and r records it again."""
    for name, seconds, bpm, what in DATASET:
        out = REPOSITORY / "captures/di" / f"{name}.wav"
        if out.exists() and name not in redo:
            print(f"{name}: already recorded ({out.relative_to(REPOSITORY)}); --redo {name} records it again.")
            continue
        while True:
            for old in (out, out.with_suffix(".json")):
                old.unlink(missing_ok=True)
            click = f" Click at {bpm} bpm in the headphones." if bpm else ""
            print(f"\n=== {name} ({seconds} s): {what}{click}\n    Start playing after a second of silence.")
            extra = ["--click", str(bpm)] if bpm else []
            subprocess.run(capture + ["di", str(RIG_FROM), str(out), "--seconds", str(seconds), "--note", what] + extra,
                           check=True)
            if input(f"{name}: Enter = keep, r = retake: ").strip().lower() != "r":
                break


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    ap.add_argument("pedal", choices=PEDALS + ["di"])
    ap.add_argument("--date", default=datetime.date.today().isoformat())
    ap.add_argument("--redo", nargs="+", default=[], choices=[name for name, *_ in DATASET],
                    help="with di: record these segments again, though they exist")
    args = ap.parse_args()
    session = REPOSITORY / "captures/boss" / args.pedal / f"{args.date}-reamp"
    plan = HERE / "plans" / f"{args.pedal}-reamp.json"
    capture = [sys.executable, str(HERE / "capture.py")]
    if args.pedal == "di":
        record_dataset(capture, set(args.redo))
        return
    if not (session / "rig.json").exists():
        stereo = args.pedal in STEREO
        note = (f"Boss {args.pedal.upper()} on its 9 V adapter: the guitar DI dataset. Input from interface out 3; "
                + ("OUTPUT A -> input 2, OUTPUT B -> input 1" if stereo else "OUTPUT -> input 2")
                + "; INST, AIR off, pad on, gain fully counter-clockwise.")
        subprocess.run(capture + ["init", str(session), "--from", str(RIG_FROM), "--note", note], check=True)
        rig_path = session / "rig.json"
        rig = json.loads(rig_path.read_text())
        for stale in ("capture_tools_source_commit", "capture_plan_sha256"):
            rig.pop(stale, None)
        if not stereo:
            rig.pop("pedal_in_b", None)
        rig_path.write_text(json.dumps(rig, indent=2) + "\n")
        print(f"Session {session.relative_to(REPOSITORY)} ({'stereo' if stereo else 'mono'}).")
    os.execv(sys.executable, capture + ["run", str(session), str(plan)])


if __name__ == "__main__":
    main()
