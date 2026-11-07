# Boss RT-2 Rotary Ensemble

Measured 2026-11-07 on a 9 V supply, mono in (Input A), both outputs recorded (Output A on
input 2, Output B on input 1), factory settings (stereo output mode, noise suppressor off,
pedal switch Type 1), in two sessions:

| Session | Takes | What it gives |
|---|---|---|
| [`2026-11-07/`](2026-11-07/) | 62 (`plans/rt-2.json`) | speeds per knob position, the Rise/Fall ramps, Level and Balance, Drive per Mode with the rotors turning (441 Hz bursts), the three Modes at both speeds (chord, noise, clicks), the low-E DI |
| [`2026-11-07-followup/`](2026-11-07-followup/) | 34 (`plans/rt-2-followup.json`) | **each rotor alone** (Balance 5:00 = the horn, 7:00 = the drum) per Mode, 45–60 s of noise at Slow 9:00; the mono output; stop ↔ 10 Hz; with the rotors stopped, Drive per Mode (see *Drive* — that block is unusable) |

The controls: two concentric knobs — Level (inner) and Drive/Balance (outer: a toggle on top
picks which stored value the ring sets; both act all the time), Fast (inner) and Slow (outer)
— and on top the Mode (I/II/III), Rise/Fall Time (SLOW/FAST) and Drive Knob toggles. Holding
the pedal switches the rotors between Slow and Fast (LED green/red).

Fit: `tools/capture/fit_rt2.py` (paths, filters, `--write` → `src/dsp/Rt2RotaryData.h`; its
results in [`2026-11-07-followup/fit/`](2026-11-07-followup/fit/)). The C++ engine
(`src/dsp/Rt2Rotary.h`) rendered offline: `tools/capture/render_rt2.cpp`.

## The model

```
x  → hard clip at +2.25 dB re the guitar's peak → Drive (L·tanh(G·x + b)/…, per Mode)
   → horn:  the microphone's direct path      d(θh) = a V over each turn (a table)
            ~30 reflections off the room     d(θh) = T − S·cos 2π(θh − φ)
   → drum:  one path                          d(θd) = a V
   each path read at its delay, split into angle components 1, cos, sin … of θ − φ, each
   through its own measured filter; plus a fixed filter → Balance → Level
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

(12:00 read twice, the knob set again in between.) The ends are round numbers: probably the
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

- **The horn's direct path** per microphone: its delay is a **V** over the turn — 0.82 ms at
  the nearest point, rising nearly linearly to ~1.8 ms half a turn later (Mode I) — the
  distance from a point on a ~22 cm circle (1.3 ms of swing) to a microphone almost touching
  it. Its level swings 20–22 dB (Modes I, II), 10–11 dB (Mode III). **Outputs A and B are two
  microphones 0.172 turn (62°) apart** (0.164 in Mode III): that's the stereo.
- **A fixed path** at ~0.85 ms on both outputs: part of the horn's sound doesn't move.
- **Reflections**: ridges at 3–15 ms, each a cosine curve of its own (T, S ≈ 0.5–0.7 ms, φ);
  most are nearest the horn at ~0.45–0.56 turn (behind it) and they sit at the same delays
  and phases on both outputs — image sources in the room. Undoing one shared rear tap
  straightens only ~⅓ of the late energy: they need taps of their own (30 per Mode).
- **The drum**: one moving path, a V too (the scoop passing the microphone, ~1 ms of swing),
  then a fixed tail; **identical on both outputs** (within 0.1 dB in every chord tone).
- **The modes** share the structure: Mode II's direct path is 6 dB stronger and closer
  (0.73–1.88 ms), Mode III's reflections 15–20 dB down (drier) with half the swing in level.
- **Mono** (Output B unplugged): Output A carries one microphone — the same as stereo A, level
  within 0.35 dB. NAM-X's mono is Output A.

**Fit quality** (held-out NMSE on each isolated take, all bands): the horn −4.8/−4.6 dB
(Mode I A/B), −4.3/−4.1 (II), −4.2/−4.9 (III); the drum −11.9 (I), −11.8 (II), −7.4 (III).
The ceiling for any model that follows the horn's angle alone, per-bin responses with 64
bins, is −10.4 dB on the same data: the paths' curves and the reflections not found leave
~5 dB on the table. The C++ engine matches the fitted model to −50 dB at 48 kHz.

**Its tone** (third-octave power re the pedal, held-out; `fit_rt2.py check`): the horn 1–3 dB
under the pedal from 630 Hz to 6.3 kHz in Modes I and II — what least squares leaves out at
−4.8 dB of error (it keeps 1 − 10^−0.48 of the power: −1.75 dB) — and Mode III's also −3.5 to
−7.5 dB from 6.3 kHz up; Mode I's top (10–12.5 kHz), where the pedal falls away fast, 2–11 dB
loud. Alone, the model's horn leaks low end the pedal's crossover removes: −19…−23 dB re its
1 kHz band at 100–250 Hz (Mode I; −14…−17 Mode III) where the pedal's is −42…−65 — the 48-tap
reflection filters can't follow a crossover; at Balance 12:00 the drum covers it (within
1.5 dB). The drum is within 0.5 dB up to 630 Hz (−1.5 at 1 kHz); above 2.5 kHz, where the
pedal's drum is 50–70 dB down, the model's is 7–18 dB louder.

**The sessions' top ends differ.** Mode I's horn alone (Balance 5:00) measured brighter in the
first session than in the follow-up the model is fitted on — +1 dB at 3.15 kHz, +2 at 5 kHz,
+3.8 at 6.3 kHz, +7.5 at 10 kHz — at the same Mode, Level and input; Balance is a plain gain in
both (5:00 − 12:00 = 5.8–6.5 dB in every band from 1 kHz up) and the speed doesn't matter (the
first session's slow and fast agree). Against the first session (Slow 12:00 and Fast 12:00,
Drive 7:00) the engine is −2 to −3 dB at 1.6–3.15 kHz and −3.4 to −6.3 dB at 4–10 kHz. Which
top end is the pedal's at Drive 7:00 — the follow-up's stored Drive is in doubt (see *Drive*)
— the redone reamps tell.

## Level and Balance

From the chord's 11 tones (fast, Mode I), dB re 12:00:

| Knob | 7:00 | 9:00 | 12:00 | 3:00 | 5:00 |
|---|---|---|---|---|---|
| Level | mute | −10.5 | 0 | +5.25 | +6.74 |
| Balance: horn | off (−40…−49) | −10.3 | 0 | +4.3 | +5.9 |
| Balance: drum | +7.3 | +5.8 | 0 | −8.1 | off (−46…−59) |

Level is flat within 0.1 dB across the tones. Balance's ends isolate each rotor, which the
follow-up uses; the crossover sits around 500–700 Hz.

## Drive

**The input clips** (hard) between 0 and +3 dB re the guitar's peak: clean (harmonics −68
dB) up to 0 dB, ~3 % THD at +3 dB; NAM-X: +2.25 dB.

**Drive**, from the first session's bursts (rotors turning, each step over exactly two turns,
re the same Mode at Drive 7:00): a level-compensated clipper — soft notes keep about their
level, loud ones saturate into a near-square wave.

| Mode I | 9:00 | 12:00 | 3:00 | 5:00 |
|---|---|---|---|---|
| gain into the clipper | ~+9 dB | +16.7 | +24 | +26.4 |
| soft notes | −1.1 dB | −1.6 | +2.8 | +4.5 |

Mode III is hotter: already ~Mode I's 9:00 at 7:00, saturating from 9:00 (+30–33 dB into the
clipper) with a 2nd harmonic (−14 to −30 dB) Mode I lacks at loud levels (NAM-X: a bias of
0.25). Mode II was measured at 7:00 only (NAM-X uses Mode I's law). Open: Mode I's soft notes
at Drive 9:00–12:00 carry an almost pure 2nd harmonic (−13 dB at −30 dB in) that vanishes from
−12 dB up — real, not the measurement window; not modelled.

**The follow-up's stopped-rotor Drive block is unusable**: the pedal was driven throughout
(the chord before it shows −19 dB intermodulation where the first session had −80), Drive
9:00 and 5:00 came out identical, and the Mode III takes ran 4.6 dB hot. Most likely the Drive
ring was turned before the toggle was flipped to BALANCE (take 4), storing Drive near maximum.
The isolated-rotor takes' geometry is unaffected; Modes I and II match the first session's
level within 0.2 dB; Mode III's filters are scaled −4.6 dB back to Drive 7:00.

## Reamps

[`2026-11-07-reamp/`](2026-11-07-reamp/) — the guitar DI dataset through the pedal — **ran with the Drive Knob
toggle on BALANCE and Drive at 5:00**, left there by the follow-up's last take
(`m2-stop-drive0500-noisesteps`): the ring set Balance, not Drive. The takes marked `DRIVE 7:00` are
really **Balance 7:00, the drum alone** (A and B identical), the two `drive-0300` ones **Balance
3:00** — all at Drive 5:00. The guitar's own hum and hiss (the `noise` take, small enough for the
clipper to stay linear) comes out 5–5.6 dB over the model at Drive 7:00 and within 1 dB of it at
Drive 5:00 (soft-note gain +4.5); and the Balance 3:00 takes carry more 3–5 kHz than the DI itself
(chords +10 dB, chugs up to +21), which only the clipper adds. Rendered at Drive 5:00 the model
follows the drum-alone takes within 0–3 dB up to 3.15 kHz, and the Balance 3:00 ones within 2 dB
from 250 Hz to 1 kHz (+3.5 at 100 Hz: the horn's low-end leak), 2–3 dB dull at 1.6–2.5 kHz, 3–7 at
3–5 kHz, 8.5 at 6.3 kHz — most of it the model's own top end (*Fit quality*: −2 to −5 dB there), the
rest the clipper's harmonics. The clipper does sit before the rotors: the clean model followed by it
puts 16–36 dB too much 1.6–5 kHz into the drum-alone takes. (Read first as Drive 7:00, these takes
made the model look 12–21 dB dull at 4–6 kHz: that was the distortion.) Redone with the ring reset
(toggle to BALANCE, ring 12:00; toggle to DRIVE, ring 7:00) in its own session.

## Next

- The by-ear A/B: the guitar DI dataset through the pedal (`tools/capture/reamp.py rt-2`).
- A Drive block with the rotors stopped, the toggle used toggle-first.
- More of the horn: the ceiling is ~5 dB better than the model.
- The horn's top end: which session's is the pedal at Drive 7:00 (the redone reamps); then a fixed
  tone on each output's horn for what's left (least squares' −2 dB included).
- The horn's low end: a crossover high-pass ahead of the horn (the pedal's: −25 dB at 400 Hz, −42
  at 250 re 1 kHz) instead of the filters' leak.
- The stop ↔ 10 Hz take for the inertia laws.
