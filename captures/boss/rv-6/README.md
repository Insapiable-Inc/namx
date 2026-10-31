# Boss RV-6 Reverb

Recorded and analysed 2026-10-31. Modes (user): **Modulate, Spring, Plate, Hall, Room,
Shimmer**, in the Mode knob's order; Dynamic and +Delay left out. Knobs: Level, Tone,
Time, Mode. 9 V adapter, **stereo**: Input A → Outputs A and B; Input B and EXP empty.

| Session | Plan | What it gives |
|---|---|---|
| [`2026-10-31/`](2026-10-31/) | [`rv-6.json`](../../../tools/capture/plans/rv-6.json) | 39 takes, 8.7 min: bypass (sweep, burst, plucks); per mode at noon a 50 ms noise burst (−12 dB), a −24 dB sweep and plucks, then bursts at Time 7:00 and 5:00 (tails 4 / 8 / 15 s); Tone 7:00/5:00 bursts in Spring and Hall; Level 7:00/5:00 sweeps in Hall |
| proposed | [`rv-6-followup.json`](../../../tools/capture/plans/rv-6-followup.json) | 31 takes, 9.7 min — see [Follow-up](#follow-up-captures) |

Analysis: [`analyze_rv6.py`](../../../tools/capture/analyze_rv6.py) →
[`fit/rv-6.json`](2026-10-31/fit/rv-6.json) and the five figures below (75 s).

```sh
python -I tools/capture/analyze_rv6.py captures/boss/rv-6/2026-10-31 \
  --audio-source "$RV6_AUDIO" --namx-render ./render_reverb
```

`--audio-source` is the folder with the WAVs (only read); `--namx-render` is
[`render_reverb.cpp`](../../../tools/capture/render_reverb.cpp) built against NAM-X (the
command is in its header) — without it the comparison with NAM-X is skipped.

## Summary

The dry is the analog bypass path: unity gain, no delay. The wet is digital and added to
it. Level is the wet's gain and nothing else; Tone a treble filter after the tank; Time
the tank's decay, **with the wet's total energy held constant**. Room, Hall, Plate and
Spring are time-invariant — a measured impulse response *is* the mode at that setting —
and Time leaves their first 100–250 ms unchanged but for a gain.

| at noon | Room | Hall | Plate | Spring | Modulate | Shimmer |
|---|---:|---:|---:|---:|---:|---:|
| time-invariant | yes | yes | yes | yes | no (> 250 Hz) | no |
| wet onset A / B, ms (−20 dB re its peak) | 58 / 61 | 26 / 42 | 57 / 62 | 75 (first) / 75 | 22 / 23 | — |
| wet peak A / B, ms | 71 / 76 | 245 / 240 | 121 / 132 | 91 / 99 | 151 / 155 | — |
| RT60 at 125 / 1k / 8k Hz, s | 1.52 / 1.30 / 1.01 | 4.91 / 3.82 / 2.85 | 3.13 / 3.07 / 2.59 | 0.87 / 2.80 / 0.91 | 4.99 / 5.26 / 2.91 | — |
| RT60 at 1 kHz, Time 7:00 / noon / 5:00, s | 0.38 / 1.30 / 5.09 | 0.60 / 3.82 / 9.61 | 0.66 / 3.07 / 11.10 | 1.14 / 2.80 / 6.74 | 0.82 / 5.26 / 13.53 | — |
| wet energy re the dry, dB | −16.0 | −21.1 | −16.6 | −22.8 | −14.8 | −23.1 |
| wet spectrum at 125 Hz / 8 kHz re 1 kHz, dB | −9 / +3 | −8 / 0 | −21 / +6 | −14 / −28 | −9 / −1 | — |
| A/B coherence (250 Hz–8 kHz) | ~0 | ~0 | ~0 | ~0.45 | ~0 | ~0 |
| echo density (normalized) 50 / 200 ms after onset | 0.75 / 0.99 | 0.58 / 0.65 | 0.75 / 0.91 | 0.39 / 0.86 (chirps) | 0.94 / 0.96 | — |

Modulate's and Shimmer's numbers come from a time-variant system's sweep and are averages;
Shimmer's decay isn't a single RT60 (octaves regenerate, below).

## The recordings

- **Three channels per WAV:** Output A (input 2), the loopback (input 5), Output B
  (input 1) — `capture.py`'s `pedal_in_b` (tools/capture/README.md → Stereo pedals).
- **Input 1 against input 2:** on a 5 s noise test (pedal bypassed, cable still) B read
  +0.03 dB re A from 40 Hz to 6 kHz, 0.00 at 12–18 kHz, coherence 1.0000, 0 samples
  apart; over the bypass takes B − A is −42 to −50 dB. The two inputs are treated as
  identical, and each channel is still divided by its own bypass.
- **Cables:** both crackle when moved (a wiggle test, before the session); the user kept
  them still. A scan of every take found no click and no one-channel dropout.
- **Audit** (`audit` in the JSON): all 39 played files match their hashes, no xruns, and
  no slip — the loopback reads 0 or 1 sample off the marker's latency all through every
  take (1 in two sweeps: the marker's rounding). One take was redone during the run (the
  log keeps both attempts; the WAV is the second).

## Method: the whole take, marker included

Every response is a pedal channel over the loopback, deconvolved across the **whole
take**. The marker chirp (0 dB, 200 Hz–10 kHz, 0.55 s before the signal) plays through the
reverb too: at Time noon or 5:00 its tail is still loud when the burst or sweep starts. A
first pass that cut the takes at the signal's start read that tail as part of the burst's
response — it showed the "mids" (250 Hz–4 kHz, the marker's band) of every mode as
changing between takes. With the marker in, the same comparison is clean (next section).
Over the loopback, the interface's response and each take's latency rounding cancel.

The wet is that response over the **dry path** (the bypass take's response, windowed to
−2…+8 ms so it carries no noise) minus one, tapered to 40 Hz–16 kHz (the sweeps cover
20 Hz–20 kHz; outside it the division blows up). For Modulate and Shimmer only the
signal's part of a take is used: their marker tail is another instance of a moving
reverb, so it can only be noise there.

Burst takes give impulse responses too (the time-invariant modes): marker + burst excite
200 Hz–10 kHz well, but below 500 Hz and above 4 kHz the tail sinks into the hum within
~40 dB, so decay from bursts is reported for **500 Hz–4 kHz only**. RT60: octave bands,
Schroeder integration with the noise floor subtracted, −5 to −35 dB (T30).

## Dry path and Level

Level 7:00 is the bypass: the two takes differ by −64 dB re the signal (the noise), the
response is within ±0.04 dB of the bypass from 50 Hz to 15 kHz (1st–99th percentile),
and no wet comes out (−113 dBFS per sample from 0.1 to 2 s). So the dry is the analog
bypass buffer, at unity and with no delay, in every mode; the RV-6 adds its wet to it.

Level is a pure gain on the wet: **5:00 is +12.0 dB over noon in every octave**, A and B
alike (Hall sweeps). Three points don't give its law; the follow-up adds 9:00 and 3:00.

## Time-invariance

![Early responses, Time, NAM-X](2026-10-31/fit/rv-6-early.svg)

Each burst take, predicted from its loopback through the same mode's sweep response
(another take), against what was recorded, 70–400 ms (`invariance`):

| | Room | Hall | Plate | Spring | Modulate | Shimmer |
|---|---:|---:|---:|---:|---:|---:|
| residual, dB | −32.9 | −42.5 | −40.4 | −36.9 | +3.3 | +0.2 |
| correlation per third-octave | 1.00 at every band | 1.00 | 1.00 | 1.00 (0.95 at 10 kHz) | 1.0 to 160 Hz, ~0 from 400 Hz | 1.0 to 100 Hz, ~0 from 1 kHz |

Room, Hall, Plate and Spring are linear and time-invariant: no modulation in the tank.
(Room's later window, 0.6–1.5 s, reads −3 dB only because its tail is down at −90 dBFS
there, at the noise.) Modulate and Shimmer change from take to take above a few hundred
hertz — a moving delay and a pitch shifter.

## Decay and Time

![RT60 per octave](2026-10-31/fit/rv-6-decay.svg)

- **Frequency shape at noon:** Room flat (1.0–1.5 s), Plate flat (2.6–3.1 s), Hall
  longer in the bass (125 Hz 4.9 s, 1 kHz 3.8 s, 8 kHz 2.9 s), Spring a hump (0.87 s at
  125 Hz, 2.8 s at 1 kHz, 0.91 s at 8 kHz), Modulate ~5.3 s falling to 2.9 s at 8 kHz.
- **Time scales the whole band alike** (500 Hz–4 kHz, re 1 kHz): Hall 1.07/1/0.88/0.82
  at 7:00, 1.20/1/0.86/0.79 at noon, 1.18/1/0.87/0.79 at 5:00; Room, Plate and Modulate
  the same way. Spring's top doesn't follow: 4 kHz is 0.89 of 1 kHz at 7:00, 0.45 at 5:00.
- **The law, three points:** Room and Spring are close to exponential in the knob (RT60
  rises 0.53/0.59 and 0.39/0.38 decades per half turn), Plate a little less (0.67/0.56),
  Hall and Modulate clearly concave (0.80 then 0.40: most of the range in the first half).
  Five points need the follow-up.
- **The start doesn't move:** onsets and peaks are the same at 7:00, noon and 5:00 (Room
  58 ms, Plate 60, Hall 26, Spring 89 on A), and the first 100 ms is the *same waveform*
  (correlation 0.99–1.00 at 50–100 ms), only louder at 7:00 (+2.3 to +4.9 dB) and quieter
  at 5:00 (−3.4 to −5.3 dB).
- **The wet's energy stays put:** the whole response's energy at 7:00 and 5:00 against
  noon is −0.2/+0.1 dB (Room), −1.7/+0.2 (Hall), 0.0/0.0 (Plate), +1.1/−2.7 (Spring).
  Time sets the tank's feedback and scales the wet to keep its energy: a longer tail
  starts quieter. (In NAM-X's Reverb the wet's energy grows with Decay; its trims level
  the types at one decay.)

## Character: stereo, density, spectrum

- **Stereo:** A and B are decorrelated tails (coherence within ±0.1 above 250 Hz from the
  onset on) at matched levels (±0.6 dB), in every mode but Spring, where they are
  half-correlated (~0.45 at every band) — one tank heard at two pickups. The onsets differ
  per side (Hall 26/42 ms, Plate 57/62, Room 58/61).
- **Build-up:** Room and Plate start abruptly at ~58 ms and are dense within ~100–150 ms;
  Hall rises slowly from 26 ms to its peak at ~245 ms and stays sparse (normalized echo
  density 0.6–0.7) for 200 ms — a granular swell, not a wall; Modulate starts at 22 ms
  with a few discrete early reflections (27, 35 ms) and is dense by 50 ms.
- **Spectrum** of the first 2 s (1/3 octave, re 1 kHz): Room, Hall, Modulate roll off below
  500 Hz (−8/−9 dB at 125 Hz) and are flat to slightly bright above; Plate cuts the bass
  hard (−21 dB at 125 Hz, −14 at 250) and rises on top (+6 at 8 kHz, +8 at 12.5 kHz);
  Spring is a band, 125 Hz–4 kHz (−28 dB at 8 kHz).
- A steady ~3 kHz line runs ~50 dB under the wet in every response: a whine from the
  pedal's digital side (it deconvolves into every IR at all times).

## Tone

![Tone, Level, invariance](2026-10-31/fit/rv-6-knobs.svg)

The same treble filter in Hall and Spring, on the wet only and outside the tank (the
early part and the tail change alike, and the RT60s don't move: Hall 4 kHz 2.86 / 2.93 /
2.92 s at 7:00 / noon / 5:00). Tail spectrum (0.2–1.5 s) re noon, dB:

| Tone | 1.1 kHz | 1.6 kHz | 2.2 kHz | 3.2 kHz | 4.5 kHz |
|---|---:|---:|---:|---:|---:|
| 7:00 | −1.7 / −2.2 | −4.6 / −5.0 | −7.2 / −7.8 | −10.3 / −11.3 | −13.6 / −15.0 |
| 5:00 | +1.5 / +1.5 | +3.5 / +3.6 | +6.0 / +6.0 | +7.8 / +7.8 | +8.9 / +8.9 |

(Hall / Spring.) Flat below ~800 Hz, except Hall at 7:00, +2…+3.5 dB below 300 Hz (not
in Spring; the bursts are weak there). 5:00 is a shelf, +9.7 dB by 6.3 kHz (Hall); 7:00
cuts deeper than 5:00 boosts and dips to −16/−19 dB near 4.5 kHz — above that the bursts
can't say. The follow-up's sweeps at four Tone positions settle the curve and its law.

## Spring

![Spring](2026-10-31/fit/rv-6-spring.svg)

A spring-tank model: every echo is a dispersive chirp. The first arrival's peak time
(`spring.first_arrival_ms`) is ~89 ms at 1 kHz on A, rises to ~102 ms at 3.6 kHz and falls
back to ~89 ms above 4.5 kHz — the group-delay peak of a spring's transition frequency,
near **3.7 kHz** (B: 97 → 112 → 96 ms). Before that main arrival a weaker one comes at
75 ms. The echoes repeat at ~41.5 / 60 / 79 ms on A and ~23.6 / 53 / 77 ms on B (envelope
autocorrelation, the same at 300 Hz–1 kHz and 1–2 kHz): more than one spring, mixed
differently per output. The wet is a band, 125 Hz–4 kHz.

## Modulate

Not pinned down by these takes. The tail is time-variant above ~250 Hz (above), so its
sweep "IR" is an average: RT60 ~5.3 s at noon, decorrelated A/B, onset 22 ms. The plucks
can't give the modulation's rate and depth: even a static mode's wet, after a decaying
sine, wobbles ±8–10 cents (its own resonances beat); Modulate wobbles more (sd 15.6
cents against Hall's 7.7, a hint of ~2.6 Hz) but not cleanly. A held tone is needed (the
follow-up).

## Shimmer

![Shimmer](2026-10-31/fit/rv-6-shimmer.svg)

A feedback shimmer: the wet after the 329.63 Hz pluck carries the **octave up at the
fundamental's own level** within ~300 ms, then outlasts it (3.5 s after the pluck: the
fundamental −47 dB, the octave −29 dB, A); two octaves up settles at about −15 dB and
three octaves at about −28 dB, each ~50–100 ms later than the one below — every pass
through the shifter loses ~14 dB and goes back into the tank. No octave down. B shows
the same pattern (the run log had its pluck peaks 2 dB over A's). Its build-up from a
held tone is in the follow-up.

## Against NAM-X's Reverb

NAM-X's Plate, Hall and Room rendered with
[`render_reverb`](../../../tools/capture/render_reverb.cpp) (wet only, Mix 100 %), Decay set
to the pedal's RT60 at 1 kHz, Damping to its 8 kHz/1 kHz ratio (`namx_matched`):

| | RV-6 Room | NAM-X Room 47.5 % / 0 | RV-6 Plate | NAM-X Plate 69.1 % / 20 | RV-6 Hall | NAM-X Hall 74.6 % / 0 |
|---|---:|---:|---:|---:|---:|---:|
| RT60 125 / 1k / 8k Hz, s | 1.52 / 1.30 / 1.01 | 1.31 / 1.28 / 0.85 | 3.13 / 3.07 / 2.59 | 3.41 / 3.12 / 2.60 | 4.91 / 3.82 / 2.85 | 3.60 / 3.72 / 2.39 |
| onset / peak, ms | 58 / 71 | 2 / 3 | 57 / 121 | 8 / 135 | 26 / 245 | 10 / 82 |
| echo density 50 ms after onset | 0.75 | 0.99 | 0.75 | 0.82 | 0.58 | 0.57 |
| spectrum 125 Hz / 8 kHz re 1 kHz, dB | −9 / +3 | −11 / +6 | −21 / +6 | −12 / +7 | −8 / 0 | −8 / +7 |
| wet energy, dB | −16.0 (re the dry) | −3.9 (Mix 100 %) | −16.6 | −3.9 | −21.1 | +1.7 |

Per mode:

- **Room → NAM-X's Room, voiced:** the decay fits (its top octave dies a little faster
  even at Damping 0); it needs ~58 ms of pre-delay and is ~3 dB too bright at 8 kHz.
- **Plate → NAM-X's Plate, voiced:** the decay fits at Damping ~20; it needs ~50 ms of
  pre-delay (NAM-X's starts at 8 ms) and a much steeper bass cut than the Low Cut's
  6 dB/oct (−21 dB at 125 Hz).
- **Hall → measured early part + a fitted tail:** NAM-X's Hall peaks at 82 ms with
  discrete early reflections; the RV-6's swells slowly to 245 ms, holds its bass longer
  (no low-frequency decay control in NAM-X's FDN) and is darker on top. Since Time
  doesn't change the first ~250 ms but for a gain, a fixed measured head (a short
  convolution) joined to an FDN tail with a bass multiplier fits the pedal's own design.
- **Spring → a new algorithm** (dispersive all-pass chains, two or three springs with
  the measured repeats and transition frequency), or convolution with measured IRs — it
  is time-invariant, but its tail is up to ~7 s long.
- **Modulate → a modulated FDN**, after the follow-up measures the modulation.
- **Shimmer → NAM-X's Shimmer** does the same thing (octave-up feedback through
  `StretchShifter`); the pedal's levels (octave at 0 dB, −14 dB per pass) give a target.

A NAM-X **RV-6 Type** would also need the pedal's frame, unlike the Reverb's Mix: the dry
always at unity, Level = the wet's gain (7:00 = off, noon = −12 dB re 5:00), Tone = one
post filter for all modes, Time = decay with the wet's energy held constant. Nothing in
NAM-X until the user chooses.

## Follow-up captures

[`rv-6-followup.json`](../../../tools/capture/plans/rv-6-followup.json), 31 takes, 9.7 min
of audio, same rig. Mode turns one way (Modulate → Shimmer); within a mode Time runs
monotonically where it can.

- **Sweeps at Time 7:00, 9:00, 3:00, 5:00** in Spring, Plate, Hall, Room (16): the whole
  decay per band at every Time (the bursts miss 125–250 Hz and 8 kHz), Time's law from
  five points, measured IRs at five Time positions (a convolution or a fitted head).
- **Hall: Tone at 7:00, 9:00, 3:00, 5:00 and Level at 9:00, 3:00** (6 sweeps): the Tone
  curve over the whole band and both laws.
- **Held tones** (1 kHz in Modulate, Hall, Shimmer; 250 Hz in Modulate; Level 5:00 so
  the wet is 12 dB louder against the dry): Modulate's rate and depth, Shimmer's octave
  build-up, Hall as the static reference.
- **Time 9:00 and 3:00 bursts** in Modulate and Shimmer, and a fresh bypass sweep.

Left out on purpose: plucks at other levels (no sign of level dependence: the bursts at
−12 dB and the sweeps at −24 dB agree to −33…−42 dB), Input B (the user plays mono).
