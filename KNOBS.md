# Knob curves review

Reviewed 2026-11-04 against `pedals/all` at `6619b1c` (`src/` identical on `port/d-core-dsp`).
Nothing here is implemented yet — this is the list to review.

## The principle (user, 2026-11-04)

A knob's curve should be **predictable**: a plain linear or log law whose ends agree with
the pedal's range. It does **not** have to put the pedal's value at the pedal's clock
position. If the pedal gives X Hz at 9:00, the model only has to sound like the pedal at
X Hz, wherever on NAM-X's knob X Hz lands. Labels and units should mean what they say (a
"Mix" at 12:00 is expected near 50 %).

Applies to knobs that set **one physical quantity** (a rate, a time, a level, a corner
frequency). Knobs that move **several quantities together** (Depth = delay minimum + swing
+ bend, …) keep their measured tables: the table is the path the pedal's pot takes through
those settings, i.e. the sound itself; only the spacing along it could change.

Already done this way, the model to follow: the **NS-2 Gate** (Threshold in dBFS over the
pedal's span, Release in ms, log) and the **CS-3 Compressor** (Threshold in dBFS, Release
in ms, log). Their tables only turn units back into the pedal's behaviour internally.

## How the knobs work today

- Most pedal knobs store **% of travel** (0 % = 7:00, 50 % = 12:00, 100 % = 5:00) and the
  DSP maps that through a five-point table measured at 7:00, 9:00, 12:00, 3:00, 5:00
  (`KNOB_AT`), linear (or log) between the points.
- The Chorus and Flanger Rate store **Hz**; only the knob's taper follows the pedal's table
  (`KnobWidget::set_taper`, piecewise log). The DSP uses the Hz directly (the CE-5's swing
  correction depends on Hz, not on the knob).
- **Preset impact:** changing the taper of a knob that stores real units (Hz, ms, dB) moves
  only where values sit on the dial — presets and sound unchanged. Changing the curve of a
  knob that stores % changes what a saved % sounds like (slightly, mid-travel): an A/B
  before merging (approved sounds are frozen unless the user says otherwise).
- **Tooltips quote clock positions** ("about 1 kHz at 9:00", "most of the change comes after
  2:00" — `MainWindow.cpp` around 760). Any curve change must update them.

## Bugs

### B1 — Phaser Rate is linear, and stops at half the pedal's range

`MainWindow.cpp:334` lists `knob_ph_rate` among the log-taper knobs, but
`KnobWidget::set_log_taper` (`KnobWidget.cpp:442`) silently does nothing when the minimum
is ≤ 0, and the Phaser's minimum is 0 (= Stop). Result: linear 0–10 Hz, 12:00 = 5 Hz, every
slow rate in the first fifth of the turn.

The PH-3 measures Stop at 7:00, then 0.047 Hz (8:00) … **21.5 Hz** (5:00)
(`captures/boss/ph-3/README.md:121`). NAM-X's maximum is 10 Hz.

Proposal: the bottom of the knob = Stop, then log 0.047–21.5 Hz. Needs a taper that can
hold a "Stop" end (log can't reach 0). Stores Hz, so presets are unaffected (a saved rate
above 10 Hz can't exist yet). Check the sync/tempo path still works with the new range.

### B2 — Tremolo Rate range doesn't match the pedal

Knob: 0.5–15 Hz (log). TR-2 measured 1.09–13.6 Hz (`captures/boss/tr-2/README.md:87`).
Only the range, not the sound; but the TR-2 is **frozen** (user, 2026-10-26) — ask.

## Single-quantity knobs → a plain curve

| Knob | Quantity | Now | Proposal | Presets |
|---|---|---|---|---|
| Chorus Rate | Hz | piecewise-log taper through the CE-5's 5 points (kinks at 9, 12, 3) | log 0.25–5.93 Hz (a log-quadratic fits the points within 0.2 %, if pedal feel is wanted) | unchanged (stores Hz) |
| Flanger Rate | Hz | piecewise-log taper; 7:00–12:00 nearly flat (0.055 → 0.33 Hz), then a jump to 2.5 Hz by 3:00 | log 0.055–10 Hz (no smooth curve fits the BF-3's points — 17 % — and by the principle it doesn't need to) | unchanged |
| Wah Sens | envelope gain | 11 hour-step points; 9:00–11:00 nearly dead (196.6 → 201.3) | log (dB) over the pedal's span, 7:00 = off | % → shifts |
| Wah Manual | resting Hz | Up: 7:00–1:00 moves only 194 → 233 Hz, the rest in the last 40 %; Down: two log pieces 840 / 2534 / 4013 Hz | log, Up 194–524 Hz, Down 840–4013 Hz — **see the Wah section** | % → shifts |
| Wah Decay | release (s) | 7:00–12:00 nearly dead (264 → 296 ms), then → 1356 ms | log 264–1356 ms, shown in ms | % → shifts |
| Reverb Time | RT60 per mode | five-point log table; 7:00–9:00 nearly dead in every mode (e.g. Plate 0.85 → 1.08 s, of 15 s) | log between each mode's shortest and longest RT60, value shown in seconds (range follows the Type) | % → shifts |
| Flanger Range | delay (ms) = notch position | log table, uneven slopes (−2.4 / −5.0 / −3.5 / −2.2 per turn in log ms) | log 14.7 → 0.45 ms | % → shifts slightly |
| GE-7 Level | dB | slider marks aren't dB: ±5 already gives −10.8 / +8.6 dB, ±15 gives ±14.7 — nearly a switch around 0 | linear dB ±14.7, shown in dB | → shifts |

## Labels and units that don't mean what they say

### Chorus "Mix" is the CE-5's E.Level

Not a mix: the dry never changes, and 0 % still leaves the wet at −20.9 dB (`ELEVEL_DB`:
−20.85 / −16.80 / −10.47 / −2.67 / +2.70). Proposal: rename **Level**, show dB, linear in
dB −20.9 → +2.7 (a line misses the points by up to 0.85 dB). Stores % → shifts.

### Delay "Mix" is the DD-8's Level

The dry stays at unity; 7:00 mutes the wet. Measured `LEVEL_DB` −33.6 / −13.4 / −2.6 / 0 at
9:00 / 12:00 / 3:00 / 5:00. A power law wet = travel^2.3 is within 2 dB of every point
(x² is within 5.6 dB at 9:00, 1.4 at 12:00). Proposal: rename **Level**, one formula.

### Feedback knobs: arbitrary maximums, % that isn't feedback

All three show "% " whose top means "the pedal's 5:00", not a feedback amount:

| Knob | Range shown | Pedal's loop gain | Proposal |
|---|---|---|---|
| Flanger Feedback (BF-3 Res) | 0–99 % | Standard 0 / .146 / .394 / .668 / .849 — **linear in travel already** (within 0.03) | show the real loop gain, 0–85 %, same dial: no sound change (Ultra's loop + tap trims stay tabled) |
| Phaser Feedback (PH-3 Res) | 0–90 % | `RES_K` 0 / .245 / .443 / .634 / .698 (≈ 0.7 · travel^0.6, noted at `Ph3Phaser.h:203`) | 0–100 % travel or the real gain; use the formula instead of the table |
| Delay Feedback (DD-8) | 0–90 % | per repeat −12.2 / −7.1 / −0.6 / +0.02 dB (Standard; other modes within ~1.5 dB); 3:00–5:00 all near runaway | linear repeat gain 0–100 % (within ~2–3 dB of the DD-8 in every mode); "50 % = each repeat half as loud"; 100 % = the pedal's runaway |

### Octave levels (Direct, −1 Oct, +1 Oct, −2/Range's level)

One measured audio taper, dB re 12:00: −76 / −9.7 / 0 / +4.6 / +6.1. Linear amplitude
(gain = 2 × travel, 50 % = unity, 100 % = +6 dB) is within 1.7 dB (power 1.1: within 1 dB).

### GE-7 bands

The printed scale already reads close to dB (800 Hz: ±5 → +5.9 / −4.0, ±15 → ±13.4; the
6.4 kHz shelf ±10.1 at the ends). Showing real dB would be cosmetic: low priority. Note
the bands interact (one shared loop), so "dB" would mean a band on its own.

### Compressor Level

0–24 dB of make-up; the CS-3's own Level only turns down from full. Kept on purpose (it
makes up the pedal's quiet output). Minor, no change proposed.

## Wah: needs more care (expression pedal)

The Manual knob is the expression pedal's target (MIDI-mappable, with a **Reverse** switch,
`MainWindow.cpp:1315`), so its curve is the rocker's feel, not just a dial:

- **Today the rocker is mostly dead.** In Up mode, 60 % of the travel (heel → 1:00) moves the
  rest point only 194 → 233 Hz (~3 semitones); everything happens in the last 40 %. On a
  pedal that reads as "nothing, then all at once".
- **The range is narrow for pedal use.** Up's Manual spans 194–524 Hz (the AW-3's rest
  point; the envelope opens it upward to ~2.2 kHz). As a rocker wah, someone may expect the
  heel-to-toe sweep of a real wah (~400 Hz–2 kHz). That's a product decision, not a curve
  fix: keep the AW-3's span (it's what the pedal does), or widen Manual's range when it's
  pedal-driven. Ask.
- **Log in Hz is the natural sweep** (equal pitch steps per degree), as a wah's sweep
  sounds. Down mode is already log in two pieces; one log line would put 12:00 at 1.84 kHz
  instead of the measured 2.53 kHz.
- **Zipper / smoothness:** the control updates every 1 ms with the filter coefficients ramped
  linearly over the next millisecond (`Aw3Wah.h`), so a fast pedal sweep should be clean —
  re-check by ear with a real expression pedal after any curve change. MIDI CC is 7-bit
  (128 steps): on a log 194–524 Hz curve that's ~0.13 semitone per step, fine; over a wider
  pedal range, steps grow — check, or smooth the CC.
- **Expression pedals have their own taper** (some send log or uneven CC). A plain log curve
  on our side is the predictable baseline; any per-pedal correction belongs in the MIDI
  mapping (range / curve), not in the knob.
- **Sens and Decay** (see the table above) are dials, not pedal targets — the plain log
  curves apply as is.
- **Tooltips** quote "most of the change comes after 2:00", "about 1 kHz at 9:00",
  "630 Hz at 9:00" — rewrite with the new curves.

## Fine as they are

- **Multi-quantity knobs** (tables stay; 50 % = the pedal's 12:00, ends = the pedal's ends):
  Chorus Depth (delay min + swing + bend), Flanger Depth (blend + swing), Phaser Depth (a,
  b), Tremolo Depth / Wave (frozen), Compressor Tone (two shelves + level), Chorus Low
  (corner + gain) / High (corner + gain), Reverb Tone, Octave Range.
  - Side notes, no change proposed: Chorus Low is flat 7:00–9:00 and High barely changes
    3:00–5:00 (the corner rises past hearing); the CS-3 Tone's high shelf wobbles
    (2.67 / 1.29 / 1.95 / 2.81 / 1.43 dB) — likely fit noise traded against the level;
    approved by ear.
- **Real mixes** (50 % = half and half): Wah Mix, Transpose Mix, Rotary Mix.
- **Simple curves in their own units:** Rotary Balance / Width, Volume (Position + Mid),
  Drive (Drive, Tone 600 Hz·10^x, Level dB), NAM Input / Level, IR Level, Gate and
  Compressor Threshold / Release, Delay Time (log 20–3000 ms), Delay Low / High Cut (log).
- **Reverb Level**: already one formula (travel², 12:00 = the pedal's level, 7:00 mutes).

## Open questions

1. **One convention for level knobs?** Reverb Level (travel²), Delay Level (≈ travel^2.3),
   Chorus Level (dB-linear), Octave (≈ linear amplitude) each follow their pedal. One rule
   for all (e.g. dB shown, 7:00 = off unless the pedal can't mute, 12:00 = the pedal's
   12:00), or each pedal's own law, simplified?
2. **Wah Manual for an expression pedal:** keep the AW-3's span on a log curve, or widen it?
3. **Tremolo Rate range** (frozen pedal): bring to 1.09–13.6 Hz?
4. **Order of work** (suggested): the two Rate tapers + the Phaser Rate bug (no preset
   impact) → the Feedback knobs → Wah / Reverb Time / GE-7 Level / level knobs (preset
   shifts, A/B). Each on a `ui/` branch to try before merging.
5. **The D port** (`d/`) mirrors these maps; whatever changes in C++ changes there too, with
   its parity cases.
