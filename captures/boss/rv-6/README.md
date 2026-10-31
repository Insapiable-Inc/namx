# Boss RV-6 Reverb

Recorded 2026-10-31, **not analysed yet**: this file is the session record and the
instructions for the analysis session.

Modes (user, 2026-10-31): **Modulate, Spring, Plate, Hall, Room, Shimmer**, in the Mode
knob's order; Dynamic and +Delay left out. Knobs: Level, Tone, Time, Mode. 9 V adapter,
**stereo**: Input A → Outputs A and B; Input B and EXP empty.

| Session | Plan | What it gives |
|---|---|---|
| [`2026-10-31/`](2026-10-31/) | [`rv-6.json`](../../../tools/capture/plans/rv-6.json) | 39 takes, 8.7 min: bypass (sweep, burst, plucks); per mode at noon a 50 ms noise burst (−12 dB), a −24 dB sweep and plucks, then bursts at Time 7:00 and 5:00 (tails 4 / 8 / 15 s); Tone 7:00/5:00 bursts in Spring and Hall; Level 7:00/5:00 sweeps in Hall |

## The recordings

- **Three channels per WAV:** Output A (input 2), the loopback (input 5), Output B
  (input 1) — `capture.py`'s new `pedal_in_b` (tools/capture/README.md → Stereo pedals).
  `analyze_aw3.Session.load` returns them as `y[:, 0]`, `y[:, 1]`, `y[:, 2]`; it checks
  for **two** channels, so the analysis script needs its own loader (or a relaxed check).
- **Input 1 against input 2:** on a 5 s noise test (pedal bypassed, cable still) B read
  +0.03 dB re A from 40 Hz to 6 kHz, 0.00 at 12–18 kHz, coherence 1.0000, 0 samples
  apart. In the session's bypass takes B − A is −51 to −68 dB. Treat the two inputs as
  identical; still divide each channel by its own bypass where it matters.
- **Cables:** both crackle when moved (a wiggle test, before the session); the user kept
  them still. A scan of every take found no click and no one-channel dropout — the only
  flags were the marker chirp and the slow start of a sweep, in both channels and in the
  bypass takes too.
- No problems reported, no xruns, no slip flagged (`capture.py` checks every take). One
  take was redone during the run (the log keeps both attempts; the WAV is the second).
- From the run log: Level 7:00 leaves the dry at bypass level (Hall: −36.8 dBFS, as the
  bypass sweep) — the dry path stays at unity and Level is the wet's level; Level 5:00
  raises the sweep's peak 7.7 dB over 12:00. Shimmer's plucks peak 2 dB higher on B.

## Next session: the analysis

Write `tools/capture/analyze_rv6.py` (like `analyze_aw3.py`: a `Session` for three
channels, published findings in a table at the top, `fit/` with JSON and figures).

1. **Audit.** Played hashes, latency per take from the loopback, `capture.find_slips` on
   the loopback, the B/A bypass ratio per take.
2. **Dry path.** Deconvolve `hall-level-0700` (Level 7:00 = dry only?) against
   `bypass-sweep`, A and B, keeping negative times: delay (digital dry, or an analog
   bypass-style dry around a digital wet?), level, any tone. If Level 7:00 still leaks
   wet, the dry is the response's first few ms.
3. **Wet impulse responses (Room, Hall, Plate, Spring).** Deconvolve each noon sweep per
   output; subtract the dry path (step 2) → the wet IR, A and B. Check time-invariance:
   convolve the burst's played signal with the sweep IR and compare it with the recorded
   burst (residual per 50 ms frame). Where it holds, the IR is the mode at noon.
4. **Per mode and Time:** from the bursts (7:00, noon, 5:00) and the IRs —
   - energy decay per octave band (Schroeder integration of the band-passed tail,
     RT60 from −5 to −35 dB, noise floor removed), and how Time scales it;
   - pre-delay (first wet energy after the dry) and early reflections (the first 80 ms of
     the IR: discrete taps, their times and levels);
   - echo density over time and the tail's spectrum (tilt, high-frequency damping);
   - stereo: A/B coherence per band over time, and their level balance.
5. **Tone** (Spring, Hall): the tail spectrum at 7:00 / noon / 5:00 — a shelf or tilt on
   the wet only? on the early part too?
6. **Level:** wet gain at 7:00 / noon / 5:00 (Hall sweeps) → the knob's law (three points;
   more need the follow-up below).
7. **Spring:** a spectrogram of its IR — a spring tank's chirped echoes (high frequencies
   first, dispersion), the repetition time, the drip on the plucks. Modelling needs
   dispersive all-pass chains (a different algorithm from the others).
8. **Modulate:** compare repeated bursts' tails (only one burst per take here: use the
   three Time takes and the sweep) — pitch wobble in a band-passed tail (instantaneous
   frequency of a narrow band), its rate and depth; whether the modulation is in the tail
   only.
9. **Shimmer:** the octave-up build-up: energy at 2× (and 4×) the input's frequencies over
   time in the plucks and the sweep tail; how fast it climbs; B louder than A?
10. **Against NAM-X's Reverb.** Render NAM-X's Plate/Hall/Room (and its Shimmer knob) over
    the same signals (a harness like the AW-3 one in the session scratchpad: link the
    DSP, feed the played file) and compare RT60 per band, pre-delay, density and
    spectrum. Decide per mode: a voicing of an existing algorithm (fitted FDN parameters),
    measured early reflections joined to a fitted tail, or a new algorithm (Spring).
11. Write the study (this README) and a captures/README.md status row; nothing in NAM-X
    until the user chooses (an RV-6 Type on the Reverb, like the other pedals' types).

## Possible follow-up captures (only if the analysis asks for them)

- Time at 9:00 and 3:00 per mode (its law from five points, not three); Tone at the five
  positions in one mode; Level at 9:00 and 3:00.
- Modulate: a held sine (e.g. 1 kHz, −24 dB, 10 s) to read the modulation's rate and depth
  directly; three repeated bursts per take.
- Plucks at two more levels (−12 / +3 dB re the guitar's peak) for any level dependence
  or an output clip.
- Input B (true stereo in) — not recorded; the user plays mono into it.
