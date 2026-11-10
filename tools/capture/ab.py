"""Listening pairs for the focused reamps: for every guitar take of a session, the pedal as recorded
and NAM-X's model of it (the take's played signal through NAM-X's own processor at the take's
settings, then through the bypass take's chain, as the pedal's recording went), written side by
side to SESSION/ab/<take>.pedal.wav and <take>.model.wav (24-bit mono, 48 kHz; git-ignored).

  ab.py [ge-7|tr-2|dd-8 …]     (default: all three)

Both files of a pair start 0.1 s before the guitar and share one gain (the louder of the two peaks
at -1 dBFS), so levels compare within a pair, not between pairs. The pedal's DC offset is removed.
TR-2: the model's LFO is set to the pedal's rate and phase as measured on the take (tr2/focused.py),
and the 9 kHz probe tone under the guitar is notched out of both. DD-8: the model's Time is the
delay measured on the take and its Level is trimmed to the pedal's first repeat (the pedal's knob was
set by eye); the marker chirp went through the pedal in that session, so its repeats
are in both files' first second.

Run from the repository root with the renderers built (the commands in render_ge7.cpp,
render_tr2.cpp and render_dd8.cpp, into build-ge7/, build-tr2/ and build-dd8/)."""
import importlib.util, json, pathlib, subprocess, sys
import numpy as np, scipy.signal, soundfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import scorecard

RATE = scorecard.RATE
SESSIONS = {"ge-7": ("captures/boss/ge-7/2026-11-09-focused-psu", "bypass-chords"),
            "tr-2": ("captures/boss/tr-2/2026-11-09-focused", "bypass-chords"),
            "dd-8": ("captures/boss/dd-8/2026-11-09-focused", "bypass-stabs")}


def module(pedal):
    """The pedal's focused.py (its render and helpers), loaded without its command line."""
    spec = importlib.util.spec_from_file_location(f"{pedal}_focused", HERE / pedal.replace("-", "") / "focused.py")
    m = importlib.util.module_from_spec(spec)
    argv, sys.argv = sys.argv, sys.argv[:1]
    spec.loader.exec_module(m)
    sys.argv = argv
    return m


def model_ge7(F, meta, played, pedal):
    return F.render(played, meta)


def model_dd8(F, meta, played, pedal):
    """Time as measured on the take, and Level trimmed so the marker's first repeat is as loud as
    the pedal's (the pedal's Level was set by eye on a steep knob: 1 dB is 5 degrees of it)."""
    dry_at, dry, first_at, first = F.arrivals(pedal, played, meta)
    s, time_ms = meta["settings"], (first_at - dry_at) / RATE * 1000
    scale = 10 ** ((F.REF_NAMX_DBFS - meta["ref_dbfs"]) / 20)

    def render(level):
        y = subprocess.run([F.RENDER, str(F.TYPES[s["Mode"]]), f"{time_ms:.4f}", f"{level:.5f}",
                            str(F.POSITION[s["Feedback"]])], input=(played * scale).astype(np.float32).tobytes(),
                           capture_output=True, check=True).stdout
        return np.frombuffer(y, dtype=np.float32).astype(np.float64) / scale

    level = F.POSITION[s["Level"]]
    for _ in range(3):
        y = render(level)
        _, m_dry, _, m_first = F.arrivals(y, played, meta)
        off_db = 20 * np.log10((m_first / m_dry) / (first / dry))
        if level >= 1.0 or abs(off_db) < 0.05:
            break
        level -= off_db / 67.0  # the Level map's slope round 12:00, dB per whole turn
    print(f"      Level trimmed {(level - F.POSITION[s['Level']]) * 300:+.1f} degrees", end="")
    return y


def model_tr2(F, meta, played, pedal):
    a, b = F.body(meta)
    probe_in = F.line(played)[a:b]
    g = F.line(pedal)[a:b] / probe_in
    if g.std() < 0.01 * g.mean():  # Depth 7:00: no cycle
        return F.render(played, meta, 5.0)
    period = F.period_of(g)
    rate_hz = asked = RATE / period
    for _ in range(2):  # the model's rate is a hair off the one asked
        asked *= rate_hz / (RATE / F.period_of(F.line(F.render(played, meta, asked))[a:b] / probe_in))
    cycle = F.fold(g, period)
    _, turn = F.align(cycle, F.fold(F.line(F.render(played, meta, asked))[a:b] / probe_in, period))
    return F.render(played, meta, asked, int(round((1.0 - turn) * period)))


MODELS = {"ge-7": model_ge7, "tr-2": model_tr2, "dd-8": model_dd8}
NOTCH = scipy.signal.iirnotch(9000, 30, RATE)


def main():
    for name in sys.argv[1:] or list(SESSIONS):
        session, bypass = SESSIONS[name]
        session = pathlib.Path(session)
        F = module(name)
        _, played, pedal, _ = scorecard.load(session, bypass)
        h = scorecard.chain_filter(played, pedal)
        out = session / "ab"
        out.mkdir(exist_ok=True)
        takes = sorted((json.loads(p.read_text()) for p in session.glob("*.json") if p.name != "rig.json"),
                       key=lambda m: m["recorded_at"])
        for meta in takes:
            if meta["bypass"] or meta["signal"]["type"] != "file":
                continue
            meta, played, pedal, pre = scorecard.load(session, meta["take"])
            pedal = pedal - np.mean(pre)
            model = scorecard.through(h, MODELS[name](F, meta, played, pedal))
            if name == "tr-2":
                pedal, model = (scipy.signal.filtfilt(*NOTCH, x) for x in (pedal, model))
            start = meta["signal_start"] - RATE // 10
            pedal, model = pedal[start:], model[start:]
            gain = 10 ** (-1 / 20) / max(np.abs(pedal).max(), np.abs(model).max())
            for kind, x in (("pedal", pedal), ("model", model)):
                soundfile.write(out / f"{meta['take']}.{kind}.wav", x * gain, RATE, subtype="PCM_24")
            level = 10 * np.log10(np.mean(model ** 2) / np.mean(pedal ** 2))
            print(f"{name}  {meta['take']:32s} {json.dumps(meta['settings'])}  model − pedal {level:+.2f} dB")
        print(f"  -> {out}/")


if __name__ == "__main__":
    main()
