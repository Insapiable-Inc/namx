#!/usr/bin/env python3
"""Measure the Boss RV-6 Reverb: Room, Hall, Plate, Spring, Modulate and Shimmer, stereo.

    python -I tools/capture/analyze_rv6.py SESSION [--audio-source WAV_DIRECTORY]
        [--namx-render BINARY]

SESSION supplies the sidecars and receives fit/ (rv-6.json and the figures); the audio
source is only read. --namx-render is tools/capture/render_reverb.cpp built against
NAM-X (the command is in its header): NAM-X's Plate, Hall and Room are then rendered at
the settings matched to the pedal and measured the same way. Needs numpy, scipy,
soundfile and matplotlib. Study: captures/boss/rv-6/README.md.

The WAVs hold three channels: Output A (input 2), the loopback (input 5), Output B
(input 1). Every response is a pedal channel over the loopback across the whole take,
marker included: the marker plays through the reverb too, and at Time noon or 5:00 its
tail runs into the signal. The interface's own response and each take's latency
rounding cancel in that ratio. The dry is the bypass path exactly (Level 7:00 equals the
bypass take to the noise floor), so the wet is the ratio over the bypass take's dry
response (its impulse response windowed to -2..+8 ms) minus one.
"""
import argparse
import functools
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

os.environ.setdefault("MPLCONFIGDIR", str(Path(tempfile.gettempdir()) / "rv6-matplotlib"))
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.ticker import NullFormatter
import numpy as np
from scipy import fft, signal
from scipy.special import erfc
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parent))
import capture  # noqa: E402  (find_slips; JACK is only imported when recording)

FS = 48000
MODES = ["room", "hall", "plate", "spring", "modulate", "shimmer"]
LTI_MODES = ["room", "hall", "plate", "spring"]  # time-invariant: bursts deconvolve to IRs
OCTAVES = [125, 250, 500, 1000, 2000, 4000, 8000]
THIRDS = [63, 100, 160, 250, 400, 630, 1000, 1600, 2500, 4000, 6300, 10000]
# A burst take is a 50 ms noise burst after the marker chirp (200 Hz-10 kHz): too little
# energy for a decay below 500 Hz or above 4 kHz once the tail is 40 dB down.
BURST_OCTAVES = [500, 1000, 2000, 4000]
SWEEP_BAND = (40.0, 16000.0)  # the sweeps' 20 Hz-20 kHz, inside the taper
# NAM-X settings matched to the pedal at noon (RT60 at 1 kHz; Damping from the 8 kHz/1 kHz
# ratio; a pre-delay equal to the pedal's onset minus NAM-X's own).
NAMX_MATCH = {"room": {"type": 2, "decay_pct": 47.5, "damping_pct": 0.0},
              "plate": {"type": 0, "decay_pct": 69.1, "damping_pct": 20.0},
              "hall": {"type": 1, "decay_pct": 74.6, "damping_pct": 0.0}}


def db(x):
    return 20 * np.log10(np.maximum(np.abs(x), 1e-12))


def rms(x):
    return float(np.sqrt(np.mean(np.square(x)))) if len(x) else 0.0


def taper(f, lo, hi):
    """1 inside lo..hi, raised-cosine to 0 over the octave below lo and the quarter above hi."""
    w = ((f >= lo) & (f <= hi)).astype(float)
    a = (f > lo / 2) & (f < lo)
    w[a] = 0.5 - 0.5 * np.cos(np.pi * np.log2(f[a] * 2 / lo))
    b = (f > hi) & (f < hi * 2 ** 0.25)
    w[b] = 0.5 + 0.5 * np.cos(np.pi * np.log2(f[b] / hi) * 4)
    return w


def bandlimit(v, lo=SWEEP_BAND[0], hi=SWEEP_BAND[1]):
    n = fft.next_fast_len(len(v))
    return fft.irfft(fft.rfft(v, n) * taper(fft.rfftfreq(n, 1 / FS), lo, hi), n)[:len(v)]


def band(v, fc, per_octave=1):
    k = 2 ** (1 / (2 * per_octave))
    sos = signal.butter(4, [fc / k, min(fc * k, 23000)], "band", fs=FS, output="sos")
    return signal.sosfiltfilt(sos, v)


def rt60(h, fc, noise):
    """Schroeder decay of one octave band, noise subtracted and truncated where the 20 ms
    energy meets twice the floor; RT60 from -5 to -35 dB (T30), else -25 (T20)."""
    e = band(h, fc) ** 2
    floor = np.mean(e[noise])
    smooth = np.convolve(e, np.ones(960) / 960, "same")
    above = np.nonzero(smooth[:noise.start] > 2 * floor)[0]
    end = above[-1] if len(above) else noise.start
    curve = np.cumsum(np.maximum(e[:end] - floor, 0)[::-1])[::-1]
    curve = 10 * np.log10(curve / curve[0] + 1e-30)

    def first(level):
        i = np.nonzero(curve < level)[0]
        return i[0] if len(i) else None

    a, z, kind = first(-5), first(-35), "T30"
    if z is None:
        z, kind = first(-25), "T20"
    if a is None or z is None or z < a + 10:
        return None, None
    slope = np.polyfit(np.arange(a, z) / FS, curve[a:z], 1)[0]
    return float(-60 / slope), kind


def envelope_ms(h, length):
    """1 ms RMS envelope."""
    return np.sqrt(np.convolve(h[:length] ** 2, np.ones(48) / 48, "same"))


def onset_ms(h, below_peak_db=20, seconds=0.8):
    e = envelope_ms(h, int(seconds * FS)) ** 2
    return float(np.argmax(e > e.max() * 10 ** (-below_peak_db / 10)) / FS * 1000), float(np.argmax(e) / FS * 1000)


def echo_density(h, window_ms=20, step_ms=5):
    """Abel & Huang's normalized echo density per window (1 = Gaussian, fully dense)."""
    w, step = int(window_ms * FS / 1000), int(step_ms * FS / 1000)
    values = []
    for a in range(0, len(h) - w, step):
        seg = h[a:a + w]
        s = np.std(seg)
        values.append(np.mean(np.abs(seg) > s) / erfc(1 / np.sqrt(2)) if s > 0 else 0.0)
    return np.arange(len(values)) * step / FS + window_ms / 2000, np.array(values)


def correlation(a, b):
    return float(np.sum(a * b) / np.sqrt(np.sum(a * a) * np.sum(b * b)))


class Session:
    def __init__(self, path, audio):
        self.path, self.audio = path, audio
        self.meta = {p.stem: json.loads(p.read_text()) for p in sorted(path.glob("*.json")) if p.stem != "rig"}
        self._dry = {}

    @functools.lru_cache(maxsize=4)
    def load(self, name):
        """Played signal and the recording (A, loop, B), aligned, the whole take."""
        m = self.meta[name]
        x, rate = sf.read(self.audio / "played" / f"{name}.wav")
        y, recorded_rate = sf.read(self.audio / f"{name}.wav")
        if rate != FS or recorded_rate != FS or x.ndim != 1 or y.ndim != 2 or y.shape[1] != 3:
            raise ValueError(f"Unexpected format: {name}")
        lat = m["latency_samples"]
        n = min(len(x), len(y) - lat)
        return x[:n], y[lat:lat + n]

    def ratio(self, name, ch):
        """Pedal channel over loopback, t = 0 at the signal's start: across the whole take for
        a time-invariant mode (the marker excites it too), from the signal on for Modulate and
        Shimmer (their marker tail is another instance of a moving reverb: noise here)."""
        _, y = self.load(name)
        n = fft.next_fast_len(2 * len(y))
        start = self.meta[name]["signal_start"]
        if name.split("-")[0] in ("modulate", "shimmer"):
            y = y.copy()
            y[:start] = 0
        shifted = np.roll(np.pad(y, ((0, n - len(y)), (0, 0))), -start, axis=0)
        P, L = fft.rfft(shifted[:, ch]), fft.rfft(shifted[:, 1])
        return n, P * L.conj() / (np.abs(L) ** 2 + 1e-6 * np.max(np.abs(L)) ** 2)

    def dry(self, ch):
        """The bypass path against the loopback, windowed to -2..+8 ms (index 0 = -2 ms)."""
        if ch not in self._dry:
            n, H = self.ratio("bypass-sweep", ch)
            h = fft.irfft(H, n)
            before, after, fade = int(0.002 * FS), int(0.008 * FS), int(0.001 * FS)
            piece = np.r_[h[-before:], h[:after]]
            ramp = np.hanning(2 * fade)
            piece[:fade] *= ramp[:fade]
            piece[-fade:] *= ramp[fade:]
            self._dry[ch] = piece
        return self._dry[ch]

    def dry_spectrum(self, ch, n):
        piece, before = self.dry(ch), int(0.002 * FS)
        h = np.zeros(n)
        h[:len(piece) - before] = piece[before:]
        h[-before:] = piece[:before]
        return fft.rfft(h)

    @functools.lru_cache(maxsize=24)
    def wet_ir(self, name, ch, lo=SWEEP_BAND[0], hi=SWEEP_BAND[1], seconds=None):
        """The wet impulse response re the input (dry = 1 removed), band-limited; t = 0 at the dry."""
        n, H = self.ratio(name, ch)
        f = fft.rfftfreq(n, 1 / FS)
        h = fft.irfft((H / self.dry_spectrum(ch, n) - 1) * taper(f, lo, hi), n)
        length = int((seconds or self.valid_seconds(name)) * FS)
        return h[:length].astype(np.float32).astype(float)

    def valid_seconds(self, name):
        s = self.meta[name]["signal"]
        return s["tail"] if s["type"] == "sweep" else s["tail"] + 0.05

    def wet_signal(self, name, ch, lo=SWEEP_BAND[0], hi=SWEEP_BAND[1]):
        """The recording minus its dry (the loopback through the dry path), from the signal's start."""
        _, y = self.load(name)
        piece, before = self.dry(ch), int(0.002 * FS)
        dry = signal.fftconvolve(y[:, 1], piece)[before:before + len(y)]
        return bandlimit(y[:, ch] - dry, lo, hi)[self.meta[name]["signal_start"]:]

    def predict(self, sweep, take, ch, seconds=8.0):
        """`take` recorded and as predicted from its loopback through `sweep`'s response."""
        n, H = self.ratio(sweep, ch)
        h = fft.irfft(H, n)
        neg = int(0.05 * FS)
        kernel = np.r_[h[-neg:], h[:int(seconds * FS)]]
        _, y = self.load(take)
        predicted = signal.fftconvolve(y[:, 1], kernel)[neg:neg + len(y)]
        start = self.meta[take]["signal_start"]
        return bandlimit(y[:, ch])[start:], bandlimit(predicted)[start:]

    def noise_slice(self, name):
        end = int(self.valid_seconds(name) * FS)
        return slice(end - int(0.6 * FS), end - int(0.1 * FS))


def audit(session):
    rows = {}
    for name, m in session.meta.items():
        played, _ = sf.read(session.audio / "played" / f"{name}.wav", dtype="float32")
        x, y = session.load(name)
        slips = capture.find_slips(y[:, 1], x, 0, FS)
        rows[name] = {"played_hash_matches": hashlib.sha256(played.tobytes()).hexdigest() == m["played_sha256"],
                      "latency_samples": m["latency_samples"], "xruns": m["xruns"],
                      "loop_offsets_samples": sorted({int(o) for _, o in slips}),
                      "peaks_dbfs": m["peaks_dbfs"]}
    for name in ("bypass-sweep", "bypass-burst", "bypass-plucks"):
        _, y = session.load(name)
        start = session.meta[name]["signal_start"]
        a, b = y[start:, 0], y[start:, 2]
        rows[name]["b_minus_a_db"] = float(db(rms(b - a)) - db(rms(a)))
    return rows


def dry_path(session):
    _, y0 = session.load("bypass-sweep")
    _, y1 = session.load("hall-level-0700")
    n = min(len(y0), len(y1))
    report = {}
    for ch, out in ((0, "A"), (2, "B")):
        n_fft, H = session.ratio("hall-level-0700", ch)
        f = fft.rfftfreq(n_fft, 1 / FS)
        ratio = H / session.dry_spectrum(ch, n_fft)
        ok = (f > 50) & (f < 15000)
        wet = session.wet_ir("hall-level-0700", ch)
        report[out] = {"level_0700_minus_bypass_db": float(db(rms(y1[:n, ch] - y0[:n, ch])) - db(rms(y0[:n, ch]))),
                       "level_0700_re_dry_db_p1_p99_50_15000": [float(np.percentile(db(ratio[ok]), 1)),
                                                                float(np.percentile(db(ratio[ok]), 99))],
                       "level_0700_wet_per_sample_dbfs_0.1_2s": float(db(rms(wet[int(0.1 * FS):int(2 * FS)])))}
    return report


def invariance(session):
    """Each burst take against its prediction from the same mode's sweep take."""
    report = {}
    for mode in MODES:
        rec, pred = session.predict(f"{mode}-sweep", f"{mode}-burst", 0)
        entry = {}
        for (a, b) in ((0.07, 0.4), (0.6, 1.5)):
            s = slice(int(a * FS), int(b * FS))
            per_band = [correlation(bandlimit(rec, fc / 2 ** (1 / 6), fc * 2 ** (1 / 6))[s],
                                    bandlimit(pred, fc / 2 ** (1 / 6), fc * 2 ** (1 / 6))[s]) for fc in THIRDS]
            entry[f"{a}-{b}s"] = {"residual_db": float(db(rms(rec[s] - pred[s])) - db(rms(rec[s]))),
                                  "correlation_per_third": dict(zip(map(str, THIRDS), per_band)),
                                  "recorded_dbfs": float(db(rms(rec[s])))}
        report[mode] = entry
    return report


def decays(session):
    """RT60 per octave, A/B mean: sweeps at noon (all bands), bursts and Tone takes (500 Hz-4 kHz)."""
    report = {}
    for name in sorted(session.meta):
        if name.startswith("bypass") or name.endswith("plucks") or name.startswith("hall-level"):
            continue
        sweep = session.meta[name]["signal"]["type"] == "sweep"
        bands = OCTAVES if sweep else BURST_OCTAVES
        row = {}
        moving = name.split("-")[0] in ("modulate", "shimmer") and not sweep
        for fc in bands:
            # A moving reverb's burst: the decay of the recorded wet itself (interrupted noise).
            sources = [session.wet_signal(name, ch)[:int(session.valid_seconds(name) * FS)] if moving
                       else session.wet_ir(name, ch) for ch in (0, 2)]
            values = [rt60(v, fc, session.noise_slice(name)) for v in sources]
            if all(v[0] is not None for v in values):
                row[str(fc)] = {"rt60_s": float(np.mean([v[0] for v in values])),
                                "fit": "T30" if all(v[1] == "T30" for v in values) else "T20"}
        report[name] = row
    return report


def early(session):
    report = {}
    for mode in MODES:
        entry = {}
        for ch, out in ((0, "A"), (2, "B")):
            h = session.wet_ir(f"{mode}-sweep", ch)
            entry[f"onset_ms_{out}"], entry[f"peak_ms_{out}"] = onset_ms(h)
        if mode in LTI_MODES:
            ref = session.wet_ir(f"{mode}-burst", 0, 400, 4000)
            for time in ("0700", "0500"):
                h = session.wet_ir(f"{mode}-time-{time}", 0, 400, 4000)
                entry[f"time_{time}_onset_ms_A"] = onset_ms(h)[0]
                windows = {}
                for a, b in ((0.05, 0.1), (0.1, 0.15), (0.15, 0.25), (0.25, 0.4)):
                    s = slice(int(a * FS), int(b * FS))
                    windows[f"{a}-{b}s"] = {"correlation": correlation(h[s], ref[s]),
                                            "gain_db": float(db(rms(h[s])) - db(rms(ref[s])))}
                entry[f"time_{time}_re_noon"] = windows
                entry[f"time_{time}_total_energy_re_noon_db"] = float(10 * np.log10(np.sum(h ** 2) / np.sum(ref ** 2)))
        report[mode] = entry
    return report


def character(session):
    """Stereo coherence, A-B balance, echo density, the wet's spectrum and its energy (noon sweeps)."""
    report = {}
    for mode in MODES:
        a, b = session.wet_ir(f"{mode}-sweep", 0), session.wet_ir(f"{mode}-sweep", 2)
        onset = onset_ms((a + b) / 2)[0] / 1000
        entry = {"onset_s": onset, "coherence": {}, "a_minus_b_db": {}}
        for (t0, t1) in ((0, 0.1), (0.1, 0.5), (0.5, 2.0)):
            s = slice(int((onset + t0) * FS), int((onset + t1) * FS))
            key = f"{t0}-{t1}s"
            entry["coherence"][key] = {str(fc): correlation(band(a, fc)[s], band(b, fc)[s]) for fc in OCTAVES}
            entry["a_minus_b_db"][key] = float(db(rms(a[s])) - db(rms(b[s])))
        t, ned = echo_density(bandlimit(a[:int(1.5 * FS)], 200, 8000))
        entry["echo_density_after_onset"] = {f"{int(d * 1000)}ms": float(np.interp(onset + d, t, ned))
                                             for d in (0.02, 0.05, 0.1, 0.2, 0.5)}
        s = slice(int(onset * FS), int((onset + 2) * FS))
        levels = {fc: 10 * np.log10(np.sum(band((a + b) / 2, fc, 3)[s] ** 2))
                  for fc in [63, 125, 250, 500, 1000, 2000, 4000, 8000, 12500]}
        entry["spectrum_re_1k_db"] = {str(fc): float(v - levels[1000]) for fc, v in levels.items()}
        entry["wet_energy_re_dry_db"] = float(10 * np.log10((np.sum(a ** 2) + np.sum(b ** 2)) / 2))
        report[mode] = entry
    return report


def knob_level(session):
    report = {}
    for ch, out in ((0, "A"), (2, "B")):
        energy = {pos: float(10 * np.log10(np.sum(session.wet_ir(name, ch, seconds=7.5) ** 2)))
                  for pos, name in (("7:00", "hall-level-0700"), ("12:00", "hall-sweep"), ("5:00", "hall-level-0500"))}
        noon, top = session.wet_ir("hall-sweep", ch, seconds=7), session.wet_ir("hall-level-0500", ch, seconds=7)
        report[out] = {"wet_energy_re_dry_db": energy,
                       "5:00_re_noon_per_octave_db": {str(fc): float(10 * np.log10(np.sum(band(top, fc) ** 2) /
                                                                                np.sum(band(noon, fc) ** 2)))
                                                      for fc in OCTAVES}}
    return report


def knob_tone(session):
    """Tail spectrum (0.2-1.5 s) at Tone 7:00 and 5:00 over noon's, 1/6 octave, A/B mean."""
    centres = 1000 * 2 ** (np.arange(-14, 18) / 6)  # 200 Hz .. 7.1 kHz
    curves = {}
    for mode in ("hall", "spring"):
        for time in ("0700", "0500"):
            values = []
            for ch in (0, 2):
                s = slice(int(0.2 * FS), int(1.5 * FS))
                ref = session.wet_ir(f"{mode}-burst", ch)[s]
                h = session.wet_ir(f"{mode}-tone-{time}", ch)[s]
                f, p_ref = signal.welch(ref, FS, nperseg=8192)
                _, p = signal.welch(h, FS, nperseg=8192)
                values.append([10 * np.log10(np.sum(p[(f >= c / 2 ** (1 / 12)) & (f < c * 2 ** (1 / 12))]) /
                                             np.sum(p_ref[(f >= c / 2 ** (1 / 12)) & (f < c * 2 ** (1 / 12))]))
                               for c in centres])
            curves[f"{mode}-tone-{time}"] = np.mean(values, axis=0)
    return centres, curves


def spring(session):
    report = {}
    for ch, out in ((0, "A"), (2, "B")):
        h = session.wet_ir("spring-sweep", ch)
        f, t, S = signal.spectrogram(h[:int(0.5 * FS)], FS, nperseg=256, noverlap=248, nfft=4096)
        w = (t > 0.065) & (t < 0.125)
        freqs = [200, 500, 1000, 1500, 2000, 2500, 3000, 3300, 3600, 3900, 4200, 4500, 5000, 6000]
        report[f"first_arrival_ms_{out}"] = {str(q): float(t[w][np.argmax(S[np.argmin(abs(f - q)), w])] * 1000)
                                             for q in freqs}
        peaks = {}
        for lo, hi in ((300, 1000), (1000, 2000)):
            e = np.convolve(bandlimit(h[:int(2 * FS)], lo, hi) ** 2, np.ones(96) / 96, "same")[int(0.07 * FS):int(1.5 * FS)]
            e = e - e.mean()
            ac = np.correlate(e, e, "full")[len(e) - 1:]
            lags = np.arange(len(ac)) / FS * 1000
            ok = (lags > 5) & (lags < 80)
            found, _ = signal.find_peaks(ac[ok])
            top = sorted(sorted(found, key=lambda i: -ac[ok][i])[:3])
            peaks[f"{lo}-{hi}"] = [float(lags[ok][i]) for i in top]
        report[f"envelope_repeat_ms_{out}"] = peaks
    return report


def shimmer(session, f0=329.63, onset=9.0, frames=60):
    """Wet level at the pluck's frequency and its octaves, 50 ms frames, re the fundamental's peak."""
    report = {}
    for ch, out in ((0, "A"), (2, "B")):
        w = session.wet_signal("shimmer-plucks", ch)
        rows = {}
        for k in (1, 2, 4, 8):
            v = bandlimit(w, f0 * k / 2 ** (1 / 12), f0 * k * 2 ** (1 / 12))
            rows[k] = np.array([db(rms(v[int((onset + i * 0.05) * FS):int((onset + (i + 1) * 0.05) * FS)]))
                                for i in range(frames)])
        peak = rows[1].max()
        report[out] = {f"{k}x": (rows[k] - peak).tolist() for k in rows}
    return report


def pitch_wobble(session, f0=329.63):
    """The wet's frequency after the 9 s pluck (sd in cents): only a coarse check, since
    even a static reverb's own resonances beat in a decaying sine's tail."""
    report = {}
    for mode in MODES:
        v = bandlimit(session.wet_signal(f"{mode}-plucks", 0), 260, 400)[int(9.4 * FS):int(15 * FS)]
        z = signal.hilbert(v)
        inst = np.gradient(np.unwrap(np.angle(z))) * FS / (2 * np.pi)
        k = int(0.02 * FS)
        inst = np.convolve(inst, np.ones(k) / k, "same")[k:-k]
        amp = db(np.abs(z))[k:-k]
        ok = amp > amp.max() - 45
        cents = 1200 * np.log2(inst[ok] / f0)
        report[mode] = {"sd_cents": float(np.std(cents)), "p5_p95_cents": [float(np.percentile(cents, 5)),
                                                                           float(np.percentile(cents, 95))]}
    return report


def namx_compare(session, binary):
    import subprocess
    report = {}
    for mode, settings in NAMX_MATCH.items():
        x = np.zeros(14 * FS, np.float32)
        x[0] = 1.0
        out = subprocess.run([str(binary), str(settings["type"]), str(settings["decay_pct"]),
                              str(settings["damping_pct"]), "0", "0"], input=x.tobytes(),
                             capture_output=True, check=True).stdout
        y = np.frombuffer(out, np.float32).reshape(-1, 2).astype(float)
        a, b = bandlimit(y[:, 0]), bandlimit(y[:, 1])
        noise = slice(int(13 * FS), int(13.9 * FS))
        rts = {}
        for fc in OCTAVES:
            values = [rt60(v, fc, noise)[0] for v in (a, b)]
            rts[str(fc)] = float(np.mean(values))
        onset, peak = onset_ms((a + b) / 2)
        t, ned = echo_density(bandlimit(a[:int(1.5 * FS)], 200, 8000))
        s = slice(int(onset / 1000 * FS), int((onset / 1000 + 2) * FS))
        levels = {fc: 10 * np.log10(np.sum(band((a + b) / 2, fc, 3)[s] ** 2))
                  for fc in [63, 125, 250, 500, 1000, 2000, 4000, 8000, 12500]}
        report[mode] = {"settings": settings, "rt60_s": rts, "onset_ms": onset, "peak_ms": peak,
                        "echo_density_after_onset": {f"{int(d * 1000)}ms": float(np.interp(onset / 1000 + d, t, ned))
                                                     for d in (0.02, 0.05, 0.1, 0.2, 0.5)},
                        "spectrum_re_1k_db": {str(fc): float(v - levels[1000]) for fc, v in levels.items()},
                        "wet_energy_db_at_mix_100": float(10 * np.log10((np.sum(a ** 2) + np.sum(b ** 2)) / 2)),
                        "_ir": (a, b)}
    return report


def save_figure(fig, directory, name):
    fig.tight_layout()
    path = directory / f"{name}.svg"
    fig.savefig(path, metadata={"Date": None, "Creator": "NAM-X RV-6 analysis"})
    path.write_text("\n".join(line.rstrip() for line in path.read_text().splitlines()) + "\n")
    plt.close(fig)


def plot(directory, session, results, namx):
    # 1. The first 400 ms of every mode at noon, A and B, and Time 7:00 / 5:00 (A, 400 Hz-4 kHz).
    fig, axes = plt.subplots(3, 2, figsize=(13, 11), sharex=True)
    length, step = int(0.4 * FS), 12  # envelopes drawn every 0.25 ms
    t = np.arange(length)[::step] / FS * 1000
    for ax, mode in zip(axes.T.flat, MODES):
        for ch, label in ((0, "A"), (2, "B")):
            ax.plot(t, db(envelope_ms(session.wet_ir(f"{mode}-sweep", ch), length)[::step]), lw=.8, label=f"noon {label}")
        if mode in LTI_MODES:
            for time, style in (("0700", ":"), ("0500", "--")):
                h = session.wet_ir(f"{mode}-time-{time}", 0, 400, 4000)
                ax.plot(t, db(envelope_ms(h, length)[::step]), style, lw=.8, color="k",
                        label=f"Time {time[:2].lstrip('0')}:00 A, 0.4-4 kHz")
        if mode in namx:
            a, b = namx[mode]["_ir"]
            pedal = session.wet_ir(f"{mode}-sweep", 0)
            scale = np.sqrt(np.sum(pedal[:4 * FS] ** 2) / np.sum(a[:4 * FS] ** 2))
            ax.plot(t, db(scale * envelope_ms((a + b) / 2, length)[::step]), lw=.6, color="tab:red", alpha=.7,
                    label="NAM-X matched (same wet energy)")
        ax.set(title=f"{mode}: wet impulse response, 1 ms RMS", ylim=(-115, -35), ylabel="dB re the dry's impulse")
        ax.grid(alpha=.25)
        ax.legend(fontsize=7)
    for ax in axes[-1]:
        ax.set_xlabel("ms after the dry")
    save_figure(fig, directory, "rv-6-early")

    # 2. RT60 per octave.
    fig, axes = plt.subplots(2, 3, figsize=(14, 8))
    d = results["decay"]
    for ax, mode in zip(axes.flat, MODES):
        for name, style, label in ((f"{mode}-sweep", "o-", "noon (sweep)"), (f"{mode}-time-0700", "s:", "Time 7:00"),
                                   (f"{mode}-burst", "^:", "noon (burst)"), (f"{mode}-time-0500", "v:", "Time 5:00")):
            row = d.get(name, {})
            fcs = [fc for fc in OCTAVES if str(fc) in row]
            ax.semilogx(fcs, [row[str(fc)]["rt60_s"] for fc in fcs], style, label=label)
        if mode in namx:
            ax.semilogx(OCTAVES, [namx[mode]["rt60_s"][str(fc)] for fc in OCTAVES], "x--", color="tab:red",
                        label="NAM-X matched")
        ax.set(title=mode + (" (time-variant: sweep IR is an average)" if mode in ("modulate", "shimmer") else ""),
               xlabel="octave band, Hz", ylabel="RT60, s", yscale="log", ylim=(0.2, 20))
        ax.set_xticks(OCTAVES, [str(fc) for fc in OCTAVES])
        ax.xaxis.set_minor_formatter(NullFormatter())
        ax.grid(alpha=.25, which="both")
        ax.legend(fontsize=7)
    save_figure(fig, directory, "rv-6-decay")

    # 3. Spring: spectrogram, dispersion, spectrum.
    fig, axes = plt.subplots(1, 3, figsize=(15, 4.6), gridspec_kw={"width_ratios": [2, 1, 1]})
    h = session.wet_ir("spring-sweep", 0)
    f, tt, S = signal.spectrogram(h[:int(0.6 * FS)], FS, nperseg=512, noverlap=448, nfft=2048)
    S = 10 * np.log10(S + 1e-30)
    keep = f <= 8000
    axes[0].imshow(S[keep][::2], origin="lower", aspect="auto", cmap="magma", vmin=S.max() - 70, vmax=S.max(),
                   extent=(tt[0] * 1000, tt[-1] * 1000, 0, f[keep][-1]), interpolation="nearest", rasterized=True)
    axes[0].set(title="spring, noon, A: each echo a chirp", xlabel="ms", ylabel="Hz")
    for out in ("A", "B"):
        arrival = results["spring"][f"first_arrival_ms_{out}"]
        axes[1].plot([float(q) for q in arrival], list(arrival.values()), "o-", label=out)
    axes[1].set(title="first arrival's peak time", xlabel="Hz", ylabel="ms")
    axes[1].legend()
    for mode in ("spring", "plate", "hall"):
        spec = results["character"][mode]["spectrum_re_1k_db"]
        axes[2].semilogx([float(k) for k in spec], list(spec.values()), "o-", label=mode)
    axes[2].set(title="wet spectrum (2 s), 1/3 octave", xlabel="Hz", ylabel="dB re 1 kHz", ylim=(-55, 15))
    axes[2].legend()
    for ax in axes[1:]:
        ax.grid(alpha=.25)
    save_figure(fig, directory, "rv-6-spring")

    # 4. Knobs and invariance.
    fig, axes = plt.subplots(1, 3, figsize=(15, 4.6))
    centres, curves = results["_tone"]
    for name, curve in curves.items():
        top = 4500 if name.startswith("spring") else 7200  # the spring has nothing above ~4.5 kHz
        keep = centres <= top
        axes[0].semilogx(centres[keep], curve[keep], label=name.replace("-tone-", " Tone ").replace("0700", "7:00").replace("0500", "5:00"))
    axes[0].set(title="Tone: tail spectrum (0.2-1.5 s) re noon", xlabel="Hz", ylabel="dB", ylim=(-25, 15))
    axes[0].xaxis.set_minor_formatter(NullFormatter())
    axes[0].legend(fontsize=8)
    for out in ("A", "B"):
        row = results["level"][out]["wet_energy_re_dry_db"]
        axes[1].plot([0, 0.5, 1], list(row.values()), "o-", label=out)
    axes[1].set(title="Level: wet energy (Hall)", xlabel="knob (7:00 = 0, 5:00 = 1)", ylabel="dB re the dry")
    axes[1].legend()
    for mode in MODES:
        corr = results["invariance"][mode]["0.07-0.4s"]["correlation_per_third"]
        axes[2].semilogx([float(k) for k in corr], list(corr.values()), "o-", ms=3, label=mode)
    axes[2].set(title="burst take vs the sweep's prediction, 70-400 ms", xlabel="Hz", ylabel="correlation", ylim=(-0.4, 1.05))
    axes[2].xaxis.set_minor_formatter(NullFormatter())
    axes[2].legend(fontsize=7)
    for ax in axes:
        ax.grid(alpha=.25)
    save_figure(fig, directory, "rv-6-knobs")

    # 5. Shimmer's octaves.
    fig, axes = plt.subplots(1, 2, figsize=(13, 4.2), sharey=True)
    for ax, out in zip(axes, ("A", "B")):
        for k, values in results["shimmer"][out].items():
            ax.plot(np.arange(len(values)) * 50 + 25, values, "o-", ms=2, label=f"{k} (329.63 Hz × {k[:-1]})")
        ax.set(title=f"Shimmer, Output {out}: the wet after the 329.63 Hz pluck", xlabel="ms after the pluck",
               ylabel="dB re the fundamental's peak", ylim=(-70, 10))
        ax.grid(alpha=.25)
        ax.legend(fontsize=8)
    save_figure(fig, directory, "rv-6-shimmer")


def json_default(value):
    if isinstance(value, np.ndarray):
        return value.tolist()
    if isinstance(value, np.generic):
        return value.item()
    raise TypeError(type(value).__name__)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("session", type=Path)
    parser.add_argument("--audio-source", type=Path)
    parser.add_argument("--namx-render", type=Path)
    args = parser.parse_args()
    session = Session(args.session, args.audio_source or args.session)
    directory = args.session / "fit"
    directory.mkdir(exist_ok=True)
    steps = [("audit", audit), ("dry", dry_path), ("invariance", invariance), ("decay", decays),
             ("early", early), ("character", character), ("level", knob_level), ("spring", spring),
             ("shimmer", shimmer), ("pitch_wobble", pitch_wobble)]
    results = {}
    for key, step in steps:
        print(f"Measuring: {key}", flush=True)
        results[key] = step(session)
    results["_tone"] = knob_tone(session)
    namx = namx_compare(session, args.namx_render) if args.namx_render else {}
    centres, curves = results["_tone"]
    report = {"pedal": "Boss RV-6 Reverb, stereo (Input A -> Outputs A and B)", "session": args.session.name,
              "rate": FS, "take_count": len(session.meta),
              **{k: v for k, v in results.items() if not k.startswith("_")},
              "tone_re_noon_db": {"centres_hz": centres, **curves},
              "namx_matched": {m: {k: v for k, v in r.items() if k != "_ir"} for m, r in namx.items()},
              "method": {"response": "pedal channel / loopback over the whole take (marker included)",
                         "wet": "response / (bypass dry IR windowed -2..+8 ms) - 1, tapered to 40 Hz-16 kHz",
                         "rt60": "octave bands (4th-order Butterworth, zero-phase), Schroeder with the noise floor "
                                 "subtracted, T30 (T20 where marked); bursts only 500 Hz-4 kHz",
                         "burst_irs": "Room, Hall, Plate and Spring are time-invariant, so the burst takes "
                                      "(marker + burst) deconvolve to impulse responses"}}
    (directory / "rv-6.json").write_text(json.dumps(report, indent=1, default=json_default, allow_nan=False) + "\n")
    plot(directory, session, results, namx)
    print(f"Wrote {directory}")


if __name__ == "__main__":
    main()
