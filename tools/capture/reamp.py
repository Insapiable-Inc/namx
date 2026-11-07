#!/usr/bin/env python3
"""Reamps a pedal with the guitar DI dataset (captures/di/: see README.md, Reamp takes).

  tools/capture/reamp.py PEDAL [--date YYYY-MM-DD]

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


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    ap.add_argument("pedal", choices=PEDALS)
    ap.add_argument("--date", default=datetime.date.today().isoformat())
    args = ap.parse_args()
    session = REPOSITORY / "captures/boss" / args.pedal / f"{args.date}-reamp"
    plan = HERE / "plans" / f"{args.pedal}-reamp.json"
    capture = [sys.executable, str(HERE / "capture.py")]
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
