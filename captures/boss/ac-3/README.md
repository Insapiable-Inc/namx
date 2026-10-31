# Boss AC-3 Acoustic Simulator — first look

Measured 2026-10-31, a quick first look (user: is it simple enough to model?), 9 V
adapter, mono: Input → Guitar Amp output, Line Out empty. Plan:
[`ac-3.json`](../../../tools/capture/plans/ac-3.json), 24 takes; the same rig and
calibration as the other pedals (guitar peak −13.5 dBFS at the recording input). Numbers
below come from exploratory scripts (not kept), not an analysis script.

**Verdict: modelable.** Fixed per-mode filters, two knob-weighted paths, an output
ceiling and a short reverb — no dynamics found so far. The plan's −24 dB sweeps and
white-noise staircases ran into the ceiling in the treble, so a modelling session needs
quieter signals (below).

## What it does

- **Unpowered it passes nothing**, even bypassed (the first three takes, discarded).
- **Below about −30 dB (re the guitar's peak) it is linear** (coherence 0.9–1.0 on the
  −48/−42 dB noise steps). Response re bypass, Body/Top/Level at 12:00, Reverb off:

  | Hz | 50 | 100 | 200 | 300 | 500 | 1k | 1.5k | 3k | 5k | 8k | 12k | 16k |
  |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
  | Standard | −19 | −2 | +6 | +1 | +1 | 0 | −9 | −13 | −3 | +25 | +32 | +33 |
  | Jumbo | −21 | −2 | +3 | −6 | −5 | −5 | −4 | −7 | +3 | +28 | +36 | +36 |
  | Enhance | −20 | −5 | +4 | 0 | +1 | +4 | −3 | −12 | +2 | +25 | +32 | +33 |
  | Piezo | −5 | +3 | 0 | +2 | −6 | −5 | −3 | −9 | −4 | +18 | +25 | +22 |

  A body peak near 200 Hz, a deep bass cut below ~80 Hz (not in Piezo), a scooped
  1.5–3 kHz, and a very large treble lift (+25 to +36 dB at 8–16 kHz): it rebuilds the
  top a magnetic pickup doesn't have.
- **An output ceiling near the guitar's peak level** (±0.20 in the recording, the guitar
  peak being 0.21): white noise above −30 dB, its treble lifted 30 dB, saturates — crest
  factor 13 → 8 dB, the peaks creeping 0.137 → 0.208 over 27 dB — and the lows/mids lose
  coherence to the distortion. Every −24 dB sweep peaks at −14.1…−14.9 dBFS whatever the
  knobs, because the lifted treble reaches it. Below ~5 kHz the sweeps stay linear.
  Static clipper or fast limiter: not yet told apart (no jump take).
- **Body and Top look like the levels of two paths.** From the sweeps (valid below
  ~5 kHz): Body 5:00 = +6 dB from 50 Hz to 3 kHz and nothing at 5 kHz; Body 7:00 = −8 to
  −13 dB over the same band. Top 7:00 removes the top (−25 dB at 5 kHz); Top 5:00 adds
  +9 dB at 5 kHz and takes ~4 dB from 100–150 Hz.
- **Level:** 7:00 mutes (−60 dB); 5:00 = +6 dB over 12:00 where the sweep is unclipped.
- **Reverb: a short room.** After a sweep, the tail falls ~5–6 dB per 100 ms at 12:00
  (RT60 ≈ 0.7 s; the first 100 ms 30 dB over the dry-only tail) and ~4 dB per 100 ms at
  5:00 (RT60 ≈ 1.2 s, 6 dB louder). On plucked notes it adds only 1–2 dB of ambience.

## For a modelling session

- Sweeps at −48 dB (and a −42 dB noise step) per mode, Body and Top at the five
  positions, so the whole band is measured under the ceiling; Body × Top crossings
  (the two paths' phase decides how they sum).
- A −48/0/−48 jump and a pluck at a few levels: clipper or limiter, and its shape.
- Reverb at 9:00/12:00/3:00/5:00 with a click or short burst; Level at 9:00 and 3:00.
- The Line Out against the Guitar Amp output, if wanted.

In NAM-X it would be a new effect (no Acoustic counterpart; it would sit before the amp
or replace it).
