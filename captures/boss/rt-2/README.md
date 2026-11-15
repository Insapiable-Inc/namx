# Boss RT-2 Rotary Ensemble

Measured 2026-11-07 on a 9 V supply, mono in (Input A), both outputs recorded (Output A on
input 2, Output B on input 1), factory settings (stereo output mode, noise suppressor off,
pedal switch Type 1):

| Session | Takes | What it gives |
|---|---|---|
| [`2026-11-07/`](2026-11-07/) | 62 (`plans/rt-2.json`) | speeds per knob position, the Rise/Fall ramps, Level and Balance, Drive per Mode with the rotors turning (441 Hz steps), the three Modes at both speeds (chord, noise, clicks), the low-E DI |
| [`2026-11-07-followup/`](2026-11-07-followup/) | 34 (`plans/rt-2-followup.json`) | each rotor alone per Mode — **ran at Drive 5:00 from its second take** (see *The follow-up's Drive*), superseded; the mono output; stop ↔ 10 Hz |
| [`2026-11-07-isolated/`](2026-11-07-isolated/) | 10 (`plans/rt-2-isolated.json`) | **each rotor alone per Mode, clean** (Balance 5:00 = the horn, 7:00 = the drum, 12:00 both; 45–60 s of white noise at Slow 9:00), every take checked as it landed: the model's data |
| [`2026-11-07-reamp3/`](2026-11-07-reamp3/) | 19 (`plans/rt-2-reamp.json`) | the guitar DI dataset through the pedal (`tools/capture/reamp.py`): the A/B against the model (*Reamps*; two earlier runs went wrong) |

The controls: two concentric knobs — Level (inner) and Drive/Balance (outer: a toggle on top
picks which stored value the ring sets; both act all the time), Fast (inner) and Slow (outer)
— and on top the Mode (I/II/III), Rise/Fall Time (SLOW/FAST) and Drive Knob toggles. Holding
the pedal switches the rotors between Slow and Fast (LED green/red). **The Drive Knob toggle
is easy to leave on the wrong side, and nothing on the pedal shows it**: three runs went wrong
that way. A ring move with the toggle on DRIVE stores Drive and leaves Balance alone, and the
reverse.

Fit: `tools/capture/fit_rt2.py` (paths, filters, tone, `--write` → `src/dsp/Rt2RotaryData.h`;
its results in [`2026-11-07-isolated/fit/`](2026-11-07-isolated/fit/); the follow-up's
`fit/` is the first model's). The C++ engine (`src/dsp/Rt2Rotary.h`) rendered offline:
`tools/capture/render_rt2.cpp`. The analyses behind the numbers below: `tools/capture/rt2/` (the rates:
`rotor_rates.py`; Level and Balance: `balance_modes.py`; Drive: `drive_harmonics.py`, `drive_fit.py`; the engine:
`check_engine.py`; the reamps and the first session: `reamp_ab.py`, `session1_modes.py`).

## The model

```
x  → hard clip at +2.25 dB re the guitar's peak → Drive (L·tanh(G·x + b)/…, per Mode)
   → crossover: high-pass (4th-order Butterworth, 470–530 Hz) to the horn, low-pass (2.5–2.9 kHz) to the drum
   → horn:  the microphone's direct path      d(θh) = a V over each turn (a table)
            ~28 reflections off the room     d(θh) = T − S·cos 2π(θh − φ)
   → drum:  one path                          d(θd) = a V
   each path read at its delay, split into angle components 1, cos, sin … of θ − φ, each
   through its own measured filter; plus a fixed filter per rotor
   → the horn's high shelf (per output) → Balance → Level
```

θ is each rotor's angle in turns. The pedal is digital (48 kHz per the manual) and the model
is linear in the signal after Drive.

## The rotors

The speed knobs set the horn; the drum turns a fixed ratio slower (horn ÷ drum = **1.0870**
fast, **1.0270** slow, the same within 0.04 % at every position and in every Mode). Every
turn repeats exactly (a held tone's demodulated pattern correlates 1.000 after 8 turns): no
speed wander.

| Knob | 7:00 | 9:00 | 12:00 | 3:00 | 5:00 |
|---|---|---|---|---|---|
| Slow (horn, Hz) | **stop** | 0.2445 | 0.80–0.82 | 1.959 | 2.500 |
| Fast (horn, Hz) | 2.500 | 4.099 | 6.81–6.88 | 9.024 | 10.000 |

(12:00 read twice, the knob set again in between; Slow 9:00 set by hand again in the
isolated session gave 0.2567 Hz in every Mode.) The ends are round numbers: probably the
design's 2.5 and 10 Hz.

**Rise/Fall.** Tracked by matching each moment of a held tone to its pattern over one turn
(Viterbi over 512 angle states):
- FAST: the horn changes speed within ~1 s, the drum in ~2 s (up to 5.4 Hz at once, then
  creeping to 6.3 over ~5 s);
- SLOW: the horn in ~3 s each way (~2 Hz/s); the drum **coasts down** — its speed decays
  towards 0 (≈9 s time constant, the speed's ratio per second constant) until it meets the slow
  speed and is caught there — and spins up exponentially (τ ≈ 13.6 s; the take ended at 90 %).

NAM-X: horn FAST exponential τ 0.25 s, SLOW slew 2 Hz/s; drum FAST τ 1 s each way (coasting
down), SLOW coast τ 9 s, spin-up τ 13.6 s. Not yet fitted: the stop ↔ 10 Hz take.

## The horn and the drum

Per angle bin (white noise, cross-correlation), the responses show the structure directly
(figures in the analysis scripts' output):

- **The horn's direct path** per microphone: its delay is a **V** over the turn — 0.77 ms at
  the nearest point, rising nearly linearly to ~1.9 ms half a turn later (Mode I; II
  0.72–1.83, III 0.83–1.90) — the distance from a point on a ~22 cm circle to a microphone
  almost touching it; fitted as that shape (a free Fourier series rang around the tip, where
  the path is strongest). Its level swings 20–22 dB (Modes I, II), 10–11 dB (Mode III).
  **Outputs A and B are two microphones 0.17 turn (~60°) apart** (0.168, 0.166, 0.180 by
  Mode): that's the stereo. Mode III has a second arrival of about the same strength crossing
  the direct one; the V runs between them.
- **A fixed path** at ~0.85 ms on both outputs: part of the horn's sound doesn't move.
- **Reflections**: ridges at 3–15 ms, each a cosine curve of its own (T, S ≈ 0.5–0.7 ms, φ);
  most are nearest the horn at ~0.45–0.56 turn (behind it) and they sit at the same delays
  and phases on both outputs — image sources in the room (28, 28, 25 found by Mode).
- **The drum**: one moving path, a V (the scoop passing the microphone, 0.6–0.8 ms of swing),
  then a fixed tail; **identical on both outputs** (correlation 1.000).
- **The crossover**: alone, the pedal's horn has almost nothing under 300 Hz (−57 dB at 125 Hz,
  −35 at 250 re 1 kHz) and its drum almost nothing over 3 kHz (−50 dB at 4 kHz). Fitted without
  one, the horn's short filters leaked −15 to −20 dB of low end and the drum's a little treble;
  as filters after the model they fixed the spectrum but turned the phase in the band (the
  horn's waveform error went from −5 to 0 dB). Ahead of the rotors, in the fit and in the
  engine, the filters absorb its phase.
- **Mono** (Output B unplugged): Output A carries one microphone — the same as stereo A, level
  within 0.35 dB. NAM-X's mono is Output A.

**Fit quality** (held-out NMSE on each isolated take, all bands; least squares over the first
20 s, the rest scores): the horn −5.2/−4.6 dB (Mode I A/B), −4.4/−4.3 (II), −5.0/−4.9 (III);
the drum −14.6 (I), −14.9 (II), −10.9 (III) — the clean takes lifted the drum by 3 dB (−11.9,
−11.8, −7.4 before), the horn little. The horn loses most above 6 kHz (−1 to −2 dB there): least
squares shrinks what it can't place, ~2–3 dB of its top in Modes I and II, 5–8 dB in Mode III. A
high shelf per output puts it back (+1.9/+2.0 dB from ~650 Hz in Mode I, +3.0 from ~1.2 kHz in
II, +6.3/+7.0 from ~3.2 kHz in III; `fit_rt2.py tone`), which trades ~0.7 dB of waveform error
(−4.5/−3.9 in Mode I) for the pedal's spectrum. The horn alone then follows the pedal within
±1.5 dB from 630 Hz to 10 kHz; its low-end leak is down to +12–15 dB over the pedal's own at
100 Hz in Mode I (II and III within 4 dB) and +8–22 at 160–315 Hz (the pedal's is 35–57 dB under
its 1 kHz there). The drum alone is within 0.6 dB up to 630 Hz, −1.4 at 1 kHz, −4 at 1.6 kHz, and
+7 to +12 dB over 3 kHz, where the pedal's is 50 dB down. The C++ engine
matches the fitted model to −64 dB (horn) and −76 dB (drum) at 48 kHz.

## Level and Balance

From the first session's chord tones (fast, Mode I), dB re 12:00:

| Knob | 7:00 | 9:00 | 12:00 | 3:00 | 5:00 |
|---|---|---|---|---|---|
| Level | mute | −10.5 | 0 | +5.25 | +6.74 |
| Balance: horn | off (−40…−49) | −10.3 | 0 | +4.3 | +5.9 |
| Balance: drum | +7.3 | +5.8 | 0 | −8.1 | off (−46…−59) |

Level is flat within 0.1 dB across the tones. Balance is a plain gain per rotor. In the
isolated session the both-rotor take is the power sum of the horn alone −6.2 dB and the drum
alone −5.8 dB, within 0.3 dB in every octave and Mode: that session's 12:00 (the ring set by
hand) had 1.5 dB more drum and 0.3 dB less horn than the first session's. NAM-X takes the
isolated session's 12:00 (the model's), the first session's law around it: horn −10.0, 0,
+4.6, +6.2; drum +5.8, +4.3, 0, −9.6.

## Drive

**The input clips** (hard) between 0 and +3 dB re the guitar's peak: clean (harmonics −68
dB) up to 0 dB, ~3 % THD at +3 dB; NAM-X: +2.25 dB.

**Drive**, from the first session's steps (441 Hz, rotors turning, each step over exactly two
turns, re the same Mode at Drive 7:00): a level-compensated clipper — soft notes keep about
their level, loud ones saturate into a near-square wave.

| Mode I | 9:00 | 12:00 | 3:00 | 5:00 |
|---|---|---|---|---|
| gain into the clipper | ~+9 dB | +16.7 | +24 | +26.4 |
| soft notes | −1.1 dB | −1.6 | +2.8 | +4.5 |

Mode III is hotter: already ~Mode I's 9:00 at 7:00, saturating from 9:00 (+30–33 dB into the
clipper) with a 2nd harmonic (−14 to −30 dB) Mode I lacks at loud levels (NAM-X: a bias of
0.25). Mode II was measured at 7:00 only (NAM-X uses Mode I's law).

**The clipper's harmonics** (the steps' harmonics with the rotors' own response divided out,
from the same session's noise takes): saturated, the pedal puts out nearly a square wave — the
3rd, 5th, 7th, 9th at −9…−12, −13…−17, −17…−22, −20…−28 dB re the fundamental (a square: −9.5,
−14, −17, −19) — and it gets there early: Mode III at 7:00, −18 to −12 dB in, has its 5th–9th
16–45 dB under the fundamental where tanh gives 46–140. Under −18 dB the pedal's Drive does
something no static clipper does: a strong 2nd harmonic (−11 to −18 dB) and the fundamental held
back 1–4 dB, gone a step later. A refit of the clipper's gain and level (tanh, or v/(1+|v|^p)^(1/p))
scores 40–50 % better on the steps but trades the soft notes' level against the harmonics; not
adopted. That is the model's Mode III on guitar: 7–17 dB short at 3–5 kHz (*Reamps*), though
within 1.5 dB on noise.

## The follow-up's Drive

The follow-up's isolated takes are what the first model was fitted on. Its second take
(`m2-horn-noise`, meant to be Balance 5:00) came out as both rotors — the ring moved with the
toggle on DRIVE, storing Drive 5:00 — so Mode II's "horn alone" was both rotors and every
later take ran at Drive 5:00 (the toggle then stayed on BALANCE, so the Balance changes
worked). Against the isolated session: the same at 125 Hz–2 kHz, its Mode I 4.4 dB short at 8
kHz, its Mode III 4.1 dB hot throughout. That made the first model's Mode II horn 6–9 dB quiet
(its stereo nearly mono: A↔B correlation 0.9 where the pedal has 0.6–0.7) and dulled Modes I
and III. Its stopped-rotor Drive block is unusable too.

## Reamps

The guitar DI dataset (`captures/di/`, `tools/capture/README.md`) through the pedal, the
model rendered from each take's played signal at its settings (`tools/capture/rt2/reamp_ab.py`):

- [`2026-11-07-reamp/`](2026-11-07-reamp/): the Drive Knob toggle on BALANCE and Drive at 5:00
  (left by the follow-up's last take): its `DRIVE 7:00` takes are the drum alone (Balance 7:00),
  its `drive-0300` ones Balance 3:00, all driven.
- [`2026-11-07-reamp2/`](2026-11-07-reamp2/): the toggle on BALANCE again: the drum alone, this
  time with Drive at 7:00 by every sign (no compression at the peaks) — kept as a clean
  drum-alone reamp.
- [`2026-11-07-reamp3/`](2026-11-07-reamp3/): right (both rotors on every take; `run` now flags
  Outputs A and B coming out the same).

Against reamp3 (model − pedal, third octaves, both outputs):

- **Mode I, Slow**: level within ±0.6 dB; tone within ±1.5 dB from 80 Hz to 3.15 kHz on most
  bands, ±2.5 at worst (the stabs, the neck pickup), +1.8 to −4.7 dB at 5 kHz.
- **Mode I, Fast**: level +1.5 dB; +3.5 to +3.9 dB at 315 Hz — the pedal's drum has less
  250–400 Hz at Fast (its noise takes too: 2.6 dB under Slow's at 250 Hz); not modelled.
- **Mode II**: level within 0.1 dB, tone within ±2 dB from 80 Hz to 5 kHz (the first model:
  6–11 dB short from 800 Hz).
- **Mode III**: level +1.3 dB, tone within ±3.1 dB up to 1.25 kHz, then 7–17 dB short at 3–5
  kHz — its Drive (*Drive*).
- **Stereo**: the model's A↔B correlation 0.65–0.92 where the pedal's is 0.49–0.91: a little
  narrower.
- Over 6 kHz the guitar takes are within 3–20 dB of the pedal's own hiss (some 90 dB under the
  music): no tone to compare; on noise (the first session) the model is within ±1 dB to 10 kHz.

WAV pairs (pedal, model) for listening: `2026-11-07-reamp3/ab/` (git-ignored; `reamp_ab.py` makes
them).

## Next

- The by-ear A/B (`2026-11-07-reamp3/ab/`).
- Drive: the clipper's harmonics and its low-level behaviour (*Drive*); Mode II's law; a
  stopped-rotor Drive block, the toggle used toggle-first.
- The drum's low-mids at Fast.
- The horn: least squares leaves ~5 dB of its error to a per-angle model; its low-end leak
  (an 8th-order crossover, or the filters held at the crossover).
- The stop ↔ 10 Hz take for the inertia laws.

## A blind test (2026-11-11)

`../mystery/2026-11-11-mystery-4` (`../mystery/README.md`), in no fit: Mode III, Fast on, Fast 8:00, Slow
11:00, Rise/Fall SLOW, Level 1:00, the Drive Knob toggle on DRIVE with the ring at 10:00. Read: Mode III
(the drum's tone fits the model's Mode III to 0.5 dB rms, Modes I and II to 1.1–1.2; a second harmonic
at −40 dB on a 440 Hz tone), Fast on with Fast at 7:30 (the drum turns at 2.646 Hz, the horn then at
2.88), Level about 12:00, and **Balance fully to the drum**: the horn was 50 dB down at 4 kHz. With the
toggle on DRIVE the ring had left Balance where it was last stored, most likely at the isolated-rotor
session's drum-alone takes: the pedal had been without its horn since, and nothing on it shows that.

- **Drive in Mode III is too strong in the model on the drum:** at Drive 10:00 the pedal compresses
  loud noise by 1.3 / 3.2 / 4.8 / 3.8 dB at −18 / −12 / −6 / 0 dB; the model by about 3 / 7 / 11 / 17,
  and matches only with Drive nearly off (7:30–8:00, which is how it was read). Open.
- The drum's pattern repeats once a turn, as the study has it (the speed rings were first reported the
  other way round: the inner knob is Fast).
