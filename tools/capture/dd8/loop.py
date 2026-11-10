"""The DD-8 loop session (plans/dd-8-loop.json) against NAM-X's Delay: every take's played signal
through NAM-X's processor (render_dd8) at the take's mode, the delay measured on the take, and
Level and Feedback set to what the pedal did (the repeats' level under the signal, the fade
after it), then the repeats alone (output minus the bypass chain's dry) compared as waveforms.

  dd8/loop.py [SESSION] [TAKE…]     (default captures/boss/dd-8/2026-11-10-loop, every take)

  residual   model − pedal re the pedal, repeats alone, dB (−20: the two subtract to a tenth)
  level      the model's repeats re the pedal's, dB rms, before the trims (knobs as read)
  trims      what the model's Level and Feedback were moved by, in degrees of the knob

Run from the repository root with build-dd8/render_dd8 built."""
import json, os, pathlib, subprocess, sys
import numpy as np, scipy.signal, soundfile
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import scorecard, signals

RATE = scorecard.RATE
REF_NAMX_DBFS = -6.0
RENDER = os.environ.get("RENDER_DD8", "build-dd8/render_dd8")
TYPES = {"Standard": 1, "Analog": 2, "Tape": 3, "Warm": 4, "Mod": 5}
POSITION = {"7:00": 0.0, "9:00": 0.2, "12:00": 0.5, "3:00": 0.8, "5:00": 1.0}


def load(session, name):
    """As scorecard.load, but a take with a steady tone in it (a probe, a sweep) keeps its
    samples as recorded: the slip finder reads a tone's period as slips."""
    meta = json.loads((pathlib.Path(session) / f"{name}.json").read_text())
    spec = meta["signal"]
    if spec["type"] == "sweep" or "probe" in spec:
        recorded, _ = soundfile.read(pathlib.Path(session) / f"{name}.wav", dtype="float64")
        played, _ = soundfile.read(pathlib.Path(session) / "played" / f"{name}.wav", dtype="float64")
        lat = meta["latency_samples"]
        n = min(len(played), len(recorded) - lat) - 16
        return meta, played[:n], recorded[lat:lat + n, 0].copy(), recorded[:meta["marker_start"], 0]
    return scorecard.load(session, name)


def to_pedal(meta, played):
    """What the pedal was fed: the played signal, without the marker when it went to the loopback only."""
    x = played.copy()
    if meta.get("marker_to_pedal", True) is False:
        x[:meta["signal_start"]] = 0.0
    return x


def delay_samples(wet, dry, low_ms=60, high_ms=900):
    """The first repeat's delay: the lag at which the repeats best match the dry."""
    n = 1 << int(np.ceil(np.log2(2 * len(dry))))
    c = np.fft.irfft(np.fft.rfft(wet, n) * np.conj(np.fft.rfft(dry, n)), n)
    lo, hi = int(low_ms * RATE / 1000), int(high_ms * RATE / 1000)
    return lo + int(np.argmax(np.abs(scipy.signal.hilbert(c[lo:hi]))))


def render(fed, meta, time_ms, level, feedback):
    scale = 10 ** ((REF_NAMX_DBFS - meta["ref_dbfs"]) / 20)
    y = subprocess.run([RENDER, str(TYPES[meta["settings"]["Mode"]]), f"{time_ms:.4f}", f"{level:.5f}", f"{feedback:.5f}"],
                       input=(fed * scale).astype(np.float32).tobytes(), capture_output=True, check=True).stdout
    return np.frombuffer(y, dtype=np.float32).astype(np.float64) / scale


def fade(x, start, period, floor_db, most=40):
    levels = []
    for i in range(start, len(x) - period, period):
        level = 10 * np.log10(np.mean(x[i:i + period] ** 2) + 1e-30)
        if level < floor_db + 10 or len(levels) >= most:
            break
        levels.append(level)
    return float(np.polyfit(np.arange(len(levels)), levels, 1)[0]) if len(levels) >= 3 else float("nan")


def compare(session, name, h, trim=True):
    meta, played, pedal, pre = load(session, name)
    pedal = pedal - np.mean(pre)
    fed = to_pedal(meta, played)
    dry = scorecard.through(h, fed)
    wet = pedal - dry
    period = delay_samples(wet, dry)
    s = meta["settings"]
    level, feedback = POSITION[s["Level"]], POSITION[s["Feedback"]]
    body = slice(meta["signal_start"], meta["signal_start"] + int(signals.body_seconds(meta["signal"]) * RATE))
    floor = 10 * np.log10(np.mean((pre[RATE // 10:] - np.mean(pre)) ** 2) + 1e-30)
    target = fade(wet, body.stop + RATE // 20, period, floor)
    model = scorecard.through(h, render(fed, meta, period / RATE * 1000, level, feedback)) - dry
    as_read = 10 * np.log10(np.mean(model[body] ** 2) / np.mean(wet[body] ** 2))
    if trim:
        for _ in range(3):
            off = 10 * np.log10(np.mean(model[body] ** 2) / np.mean(wet[body] ** 2))
            if level < 1.0:
                level -= off / 67.0
            got = fade(model, body.stop + RATE // 20, period, floor)
            if feedback < 1.0 and not np.isnan(target) and not np.isnan(got):
                feedback = min(1.0, feedback + (target - got) / (22.0 if feedback > 0.65 else 17.0))
            model = scorecard.through(h, render(fed, meta, period / RATE * 1000, level, feedback)) - dry
    a = meta["signal_start"]
    residual = 10 * np.log10(np.mean((model - wet)[a:] ** 2) / np.mean(wet[a:] ** 2))
    return dict(meta=meta, wet=wet, model=model, dry=dry, period=period, residual=residual, as_read=as_read,
                level_deg=(level - POSITION[s["Level"]]) * 300, feedback_deg=(feedback - POSITION[s["Feedback"]]) * 300,
                fade_pedal=target, fade_model=fade(model, body.stop + RATE // 20, period, floor))


def main():
    session = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "captures/boss/dd-8/2026-11-10-loop")
    names = sys.argv[2:]
    _, played, pedal, _ = scorecard.load(session, "bypass-stabs")
    h = scorecard.chain_filter(played, pedal)
    takes = sorted((json.loads(p.read_text()) for p in session.glob("*.json") if p.name != "rig.json"),
                   key=lambda m: m["recorded_at"])
    print(f"{'take':34s} delay ms  residual dB  level as read  trims: Level, Feedback (deg)  fade dB/repeat: pedal model")
    for meta in takes:
        if meta["bypass"] or (names and meta["take"] not in names):
            continue
        r = compare(session, meta["take"], h)
        print(f"{meta['take']:34s} {r['period'] / RATE * 1000:7.2f}  {r['residual']:9.1f}  {r['as_read']:+11.2f}"
              f"     {r['level_deg']:+6.1f} {r['feedback_deg']:+6.1f}            {r['fade_pedal']:+7.2f} {r['fade_model']:+7.2f}")


if __name__ == "__main__":
    main()
