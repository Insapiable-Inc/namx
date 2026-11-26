# D port cleanup list

Reviewed 2026-11-04 on `port/d-core-dsp` at `72899e2`: every D file under `d/` (≈ 11.8k
lines; `rv6earlydata.d` judged by its shape and generator only), the tests, scripts,
CMake, native bridges and `PORTING.txt`. Five parallel read-only reviews, merged; items
marked **✔** were re-checked by hand. Line numbers are as of `72899e2` and some reviewer
numbers were off — grep before editing.

Severity: **H** bug / risk, **M** real mess, **L** nit.

**Progress (2026-11-04, later the same day):** done — 1.1 (amplifier fade), 1.4 (tuner),
the effect contract and generated engine (§3's switches, §8's IDs and Stereo switches), the
channel kernel for nine effects (§2.13, most of §3), §2.1–2.7/2.12/2.14's shared helpers where
the replacement is exact, every knob clamp `sanitized()` now guarantees, §6's tuner and
the engine's meters, the cabinet (one slot), `constants.d`, and the RV-6's and PH-3's tables
as data (§7's rv6earlydata). Removed: the cabinet's slot B / blend / pan / invert, the
delay's Cross-feed, the CS-3 and BF-3 refit types. The two FFTs are one (fft.d: the RV-6's table
version; the cabinet's accumulated its twiddles and had no parity case to keep; Phobos'
std.numeric.Fft can't serve: its size check builds an assert message with text(), so it isn't
@nogc). Left on purpose: the two convolvers (64-sample zero-latency vs 256-sample delayed), the
two SVFs and the EQ's double-precision biquad (they differ in arithmetic: merging them moves
parity), the tremolo's internals (frozen).

**Progress (2026-11-05):** done — all of §1 but 1.16 and 1.17 (faithful to the C++: they need
the user's word): 1.2 (the RV-6's blocks shrink at low rates), 1.3 (the Transpose's shifters
start over), 1.5 (Publication's contract, written and checked), 1.6–1.8 and 1.13 (engine tests
that can fail), 1.9–1.10 (harness.d's `exact` / `rounding`; 15 cases bit-exact), 1.11–1.12 (parity
fails on a C++ case without its D twin, duplicates rejected, stale references cleared), 1.14,
1.15. §9: every script on `tests/lib.sh` (build-d/, never /tmp; TMPDIR too; audio servers
unreachable), globs, executable, `dsp-bench.sh`; PORTING.txt's build and validation. §6:
every DSP module — publication.d and convolution.d (dead code, messages, docs; a real FFT and
half spectra: the cabinet 7× faster), limiter.d (`SlidingMinimum`), metronome.d (a voicing
table, process split, read-only state), wav.d (every encoding tested), amplifier.d (rebuilds
from memory, only when the rate or block size changes), cabinet.d (a cut coming back on starts
clean); the restyles bit-identical where they didn't fix something. Left in §6: interop/ (the
C++ bridges — restyle, or replace the backend with JACK called from D).

**Progress (2026-11-05, the user's answers):** glibc's transcendental functions (dsp/math.d;
62 of 79 parity cases bit-exact, the rest the RV-6's measured starts at 4.3e-5); the OC-5
dropped (1.16 moot); 1.17 fixed (a bug: with Stereo off the delay's sides wander alike);
interop/ replaced — JACK from D (audio/jack.d, libjack.d; the C++ backend bridge, its CMake
option and the Qt dependency gone), the Drive's WDF in D (dsp/tubescreamer.d, bit-exact,
1.6× the C++'s time), flush-to-zero in D, the NAM bridge's D side moved to
tests/reference/ (the parity reference only). So §6's interop/ and the d/native/ items below
about the backend and effects bridges are moot. New: d/app/namx_d.d, a terminal host
(`d/app/build.sh`). Open: the cabinet's spectral products (1.5× the C++'s; PORTING.txt's
"Speed"); a rate or period change prepares the engine on JACK's thread while the control
thread may be loading (as in the C++).

**Progress (2026-11-05, §2):** the exact merges are done — 2.1 (`stepForTime`, `stepForCorner`,
`poleForCorner` in double or, explicitly, float: nine float copies gone), 2.2
(`OnePoleHighPass`, `OnePoleBand` — the delay's cuts and the spring's loop band —,
`tptLowPass`, `FirstOrderSection` for the phaser's and the RV-6's first-order filters), 2.8
(`advance`, five copies), 2.9 (the float designs' preamble, one biquad step), 2.12
(`limitedCorner`); every case still as exact as before, the 17 others unmoved. Net −18 lines:
the helpers cost about what the copies did. Left, because merging moves parity: 2.4's
rotary √½ and EQ double 0.7071, 2.6–2.7's interpolators that compute differently from
`knobMap` (the wah's `hourly`, the compressor's inverse), 2.9's EQ double cuts and the
RV-6's float `Peak` (direct form I) against the chains' TDF-II, 2.10's two SVFs, 2.11's two
resamplers.

**Progress (2026-11-05, §3):** done — the right-channel bookkeeping is `RightChannel` everywhere,
its three rules (`ExpandedBlocks`) replacing the phaser's, rotary's, amplifier's and
convolver's own flags; every effect a struct (Publication too: no class needed for a
constructor or a stable address); per-block settings are `configure` → `Block` in every effect
that has them; the wah's `Channel` nested like the others'; `latencyMs(in Parameters)`
everywhere (0 while disabled); `prepare(double rate)` and a `sampleRate` field in every
effect; `right` the buffer and `rightState` the bookkeeping; `reset()` puts a processor (filter,
voice, input) back to rest, `clear()` empties a container (delay line, spectra); internal
rates start at 0 (unprepared). Parity unmoved. Left on purpose: one mode-change rule (wah,
flanger and compressor clear different things on a new mode, as their C++ do: changing it
moves the parity cases that switch modes); the limiter and metronome keep their own shapes
(not chain effects).

**Where we stopped (2026-11-05, end of day):** at `387303a`, everything committed, nothing
pushed; `bash d/tests/test-all.sh` green in both builds. D is 13,917 lines (9,890 code), the
DSP 6,991 lines of code. Next, the user's pick:
- **§7** per-module structure — the real line cuts, none of them moving parity: the delay's
  process per routing, the reverb's TankMode/SpringMode near-copies, the rotary's three
  loops, FilterBankShifter out of transpose.d, the chorus's `settings` side effect, the
  phaser's voicing literals, the wah's `hourly`.
- **§9** the parity harness: positional bools, two register styles, the knob-schedule
  adapters, the stimulus defined twice, CMake's unused `libnamx_d.a`.
- **§4** docs: the effects' descriptions still sit on `XParameters` (move them to the effect
  structs), history narration, comments that drifted.
- **§8**'s L items; **§10**: `@safe` in the effect contract (possible now that the Drive's
  WDF is D), LFO phase in double, bypass clicks, per-element knob identities.
- **Asked, not answered:** the §2 merges that move parity (the EQ's double cuts, the RV-6's
  `Peak`, the two SVFs, the two resamplers; ~150–200 lines). They need the user's word: the
  exact cases they touch would stop being exact.
- **Open:** the cabinet's spectral products (1.5× the C++) and the Drive's circuit (1.6×);
  the JACK rate/period callback preparing the engine while the control thread loads;
  namx-d never played live (`bash d/app/build.sh`, then `build-d/namx-d --model F.nam --ir
  F.wav` — the user runs it, never against their server from a session).

**2026-11-14:** `pedals/all` merged in again and the five effects the user has signed off
in the C++ brought up to it, bit for bit: the Tremolo (the rail, Wave against the rate, plain
curves), the Equalizer (dB sliders solved from the circuit, a frequency per band, no clip),
the Chorus (the refit, real units, our stereo), the Flanger (the refit as Standard, Ultra as
two stages in series, Stereo, real units) and the Delay (the loop session's engine, the
DD-8's stereo, Level in dB, Feedback per round). The Compressor, Phaser, Wah and Rotary are
behind the C++ and out of the parity run until they're settled there (PORTING.txt, "Behind
the C++"). The parity run is 65 cases now: the count below is **96** (48 exact cases × 2
builds), the md5 unchanged. The cleanup list is as it was; §7's "the chorus's `settings`
side effect" still stands (`tone.setKnobs` in `configure`), and the chorus, flanger and
delay each write their own `process` now (a stereo output of their own). That leaves
`mixin Channels`' per-sample form (`next` / `tick`) and its `widen` hook without a user:
remove them, or give those three a shared shape again (a new §3 item).

**2026-11-26:** `pedals/all` merged in again (no conflicts: the D branch touches nothing
outside `d/`). Two things in the harness followed from it, decided while the user slept:
the Noise Gate was ported (the NS-2's control circuit, signed off in the C++ on 2026-11-21:
bit for bit, both builds), and the Reverb joined `behind` — the C++ RV-6 was refitted on
2026-11-17 and signed off on 2026-11-22, and its Shimmer now reads its data from a Qt
resource, so the reference can't build it (PORTING.txt, "Behind the C++"). The parity run
is 42 cases, every one exact: the count below is **84** and nothing is inexact, so the md5
is the empty list's. The Flanger's and the Drive's C++ changes (a Wet knob at its 100 %
default; the oversampler moved into Oversampler4x.h) left their cases exact. The Tuner's fix of
the same day came across too (`tuner.d`: down to 25 Hz for a 5-string bass's low B, the window
at least a period, decimated above ~44.1 kHz; the ring sized for 384 kHz).

Checking that a refactor moved nothing: `NAMX_D_BUILD=$PWD/build-d bash d/tests/test-dsp.sh
> build-d/dsp.log 2>&1`, then `grep -cE " 0 \(tolerance 0\)" build-d/dsp.log` must stay 84
(42 exact cases × 2 builds; 96 from 2026-11-14, 124 before) and `grep -E "tolerance"
build-d/dsp.log | awk '$2 != 0 {print $1, $2}' | sort | uniq | md5sum` must stay
`d41d8cd98f00b204e9800998ecf8427e` (nothing inexact; with the RV-6's 17 cases in the run, as
until 2026-11-26, it was `1d8e23319d421c195edc1106b5b3d6eb`). Never edit files while a
background test-all compiles them.

Ground rules for the cleanup:
- Parity must stay green in both builds (`bash d/tests/test-all.sh`). Helper extraction
  must keep each call site's exact float/double expression (the x87 workarounds are
  load-bearing — see PORTING.txt).
- The TR-2 (`tremolo.d`) is frozen: bit-identical output only.
- Keep: `core.d`, `knobs.d`, `filters.d`'s `FilterSection`/`BiquadChain`; immutable named
  fitted tables with study citations; `final switch` on modes; `@safe nothrow @nogc`
  processing with `in` contracts; the split-block / mono-stereo unit tests; engine's
  reflective `validate`, `orderFromIds`, the CAS peak meter, `Publication`'s tagging; no
  single-line ifs anywhere (checked).

---

## 1. Bugs and tests that can't fail

| # | Sev | Where | What |
|---|---|---|---|
| 1.1 | H ✔ | `amplifier.d:83-84`, `:90` | **Model-swap fade race.** `fadePending` is set before `models.publish`. A block in between consumes it on the *old* model; the new one starts unfaded → click. Start the fade on the audio thread when `model != previous` (already detected at `:151`), drop the cross-thread flag. Same ordering in `unload`. |
| 1.2 | H ✔ | `rv6early.d:101` | **Hall below ~19 kHz.** `assert(first >= blockFrames)` validates data. Hall's first tap is 794 at 48 kHz; at low rates (sinc reach ~32) it falls in block 0: debug aborts, release silently drops taps `[0, 256)`. Engine accepts 8 kHz (`constants.d:87`). Support a zero-lead first partition or a real check; unit test at 8 kHz. |
| 1.3 | M | `transpose.d:411-419` | No right-channel sync after mono blocks (right `FilterBankShifter` resumes stale), and no reset when `shifting()` goes false → true (replays old delay-line audio). `octave.d`'s `Poly.engage` exists for exactly this. Same flaw in the C++. |
| 1.4 | M | `tuner.d:52-54`, `75-83` | Disabled: `lastPitch = 0`, but a snapshot already handed to the worker can write a stale pitch back; re-enable starts from a stale ring (no reset on disable). |
| 1.5 | M | `publication.d:28-39` | `publish(owned)` (the live object again) retires it → disposed while active. No caller does it today; add `in (next is null \|\| next !is owned)`. |
| 1.6 | M ✔ | `limiter.d:104`, `engine_test.d:100, 198-208` | Final hard clamp `ceiling / max(|x|, ceiling)` makes the ceiling tests pass even with a broken look-ahead. Assert on the gain envelope (reduction before the peak, no step, release). |
| 1.7 | M ✔ | `engine_test.d:219-229` | `metronomeIsBlockSizeIndependent`: 400 bpm ÷ 4 at 48 kHz = 1800-sample ticks in a 512 buffer — only the tick at 0 fires, nothing crosses the 97-frame split. |
| 1.8 | M | `engine_test.d:187-196` | `tunerMutesAndAnalyses` feeds 512 DC samples into a 4096 ring and never checks a pitch. |
| 1.9 | M ✔ | `parity/transpose_test.d:6-27` | "transpose-continuous" (unison, documented bit-exact) runs at 5e-4. |
| 1.10 | M ✔ | `parity/flanger_test.d:9` | Every case at 1e-3, incl. BF-3 Standard, which PORTING.txt calls bit-exact. Only fast / Res 95 need it. |
| 1.11 | M | `parity/main.d:225-241`, `harness.d:165` | A C++ case with no D twin, and duplicate names, are silently ignored. Check both directions and uniqueness. |
| 1.12 | M | `parity/run.sh:71-76` | With `PARITY_OUT` and a narrowed `PARITY_CPP`, stale `.bin` files from earlier runs are compared. |
| 1.13 | M | `engine_test.d:72-103` | "Every effect" leaves out volume, tuner, cabinet; 0.25 DC barely exercises high-passes; smuggles in an `orderFromIds` test. `:120-136` asserts nothing. |
| 1.14 | L | `parity/*` | Filter-bank drift quoted three ways: PORTING 1.5e-4, transpose_test 1.4e-4, octave_test 2.8e-4. |
| 1.15 | L | `bridge_test.cpp:299-345` | `CHECK` throws → temp dir leaked (no RAII). |
| 1.16 | L | `octave.d` | ~~`YinPitch.isVoiced()` never consulted; `detect` stays tuned to the last note after silence (mirrors the C++ — confirm intended).~~ Moot: the OC-5 was dropped from the D port (user, 2026-11-05). |
| 1.17 | L | `delay.d:463` | ~~Stereo off + stereo input still runs the right line with inverted modulation (Tape/Mod L≠R). Faithful to `DelayProcessor.cpp:165-167` — confirm intended.~~ Fixed (a bug, 2026-11-05): with Stereo off both lines wander alike; the C++ still inverts. |

## 2. Shared helpers that don't exist yet (the bulk of the duplication)

Each module re-implements these; add them once (core.d / filters.d / knobs.d), keeping
float vs double variants so parity doesn't move.

| # | Helper | Copies today |
|---|---|---|
| 2.1 | **One-pole coefficient** `1 − exp(−1/(τ·fs))`, `1 − exp(−2π f/fs)` (e.g. `timeConstantStep`, `cornerStep`) | ≈ 15: wah 217-221, rotary 231/310 (`glide`), flanger 189-190, chorus 152, compressor 178-179/187, gate 129/158 (`falling`), tremolo 114-115, drive 85, volume 52, phaser 555, octave 673-681, reverb 101, delay 256/409/511-513, rv6tanks 468-469, engine 243/370/400, amplifier 110-125 |
| 2.2 | **One-pole filters** (LP / HP / TPT) and a `Glide`/`Smoothed` gain | TPT: wah 301-305, equalizer 255-257, 262-264; naive: rotary 232, chorus 169, drive 100, flanger 130; HP: tremolo 87 `LowCut`; delay `Cuts` 282-294 = spring loop band rv6tanks 438-440/526-531; octave 605-646 `OnePole`/`PeakFollower`/`Envelope` (gate 135 inlines the follower); engine vs amplifier gain glides in two forms |
| 2.3 | **π** (`floatPi`, `twoPi`) | phaser 57, octave 58, grainshifter 61, wah 51, rotary 40, rv6tanks 22 (float), rv6early 274 (double), delay 92, filters 151; drive 85 uses `cast(float) PI` |
| 2.4 | **Butterworth Q table** `butterworthQ!order` | reverb 399-401, rv6voicings 106/140/203-204 (**1.307** vs 1.3066), delay 136-138, filters 25 (0.707), octave 108-109, yin 35, equalizer 85, cabinet 30 |
| 2.5 | **`referenceDbfs = −6`** (one documented constant) | wah 55, equalizer 75 (double), flanger 49, chorus 35, compressor 47, gate 31, delay, octave — each with the same paragraph |
| 2.6 | **dB ↔ gain** (generic `dbToGain`, `gainToDb`, the log2/exp2 fast pair) | `pow(10, x/20)`: engine 367/396, amplifier 142/150, cabinet 140, metronome 195, equalizer 106 `dbToLinear`; `dbPerOctave = 6.0205999f` (misnamed: per doubling) in compressor 84, gate 61; limiter 109 `-20*log10` |
| 2.7 | **General table interpolation** `interpolate(xs, ys, x)` + log / log-log variants (knobMap clamps x to 0..1, hence the copies) | wah 159 `hourly`, wah 203-206, wah 170 `resonatorAt`, equalizer 92 `atMark`, chorus 85 `swingAtRate`, compressor 87 `attackFraction` (inverse), phaser 250 `logInterpolate`; wah 165 private `lerp` |
| 2.8 | **Phase wrap** | octave 683 `wrapUnit`, phaser 273/665/671, grainshifter 39-46; `>` vs `>=` (rv6tanks 298 vs delay 362) |
| 2.9 | **Biquads** — `Biquad.peak`, double-precision `Biquad!T`, one TDF-II step | cabinet 17-49 `Cut` (with inverted naming: `high[]` = Low Cut), equalizer 288 `Cut`, rv6tanks 361-401 `Peak` (DF1 — watch parity), rv6tanks 348/387, phaser 373/397 `FirstOrder`; inside filters.d `BiquadFilter.process` = `BiquadChainState.process`, and `lowPass/highPass/bandPass` repeat the w/alpha/a0 preamble |
| 2.10 | **SVF** `Svf!T` | wah 267 `StateVariable` (float), equalizer 126 `Band` (double Simper) |
| 2.11 | **FFT / partitioned convolution / sinc resampler** | rv6early 332-376 vs convolution 21; rv6early ~284-330 vs convolution 56 `resampleSinc` |
| 2.12 | **Nyquist guard** `0.45 · fs` named once | wah 442, rotary 231, equalizer 223/300/320, filters 36/98/113/128 (0.49 and 0.45), transpose 117 |
| 2.13 | **Mono-effect process skeleton** (sync, left, right-or-copy) and the "no stereo output" routing collapse (`routing.withoutExpand`) | skeleton: compressor 146-166, gate 103-119, wah 388-417, drive 68-93; collapse written two ways: wah/equalizer/drive vs flanger/compressor/gate |
| 2.14 | Knob positions | delay 82 `[0.2, 0.5, 0.8, 1]` = `clockPositions[1 .. $]`; tremolo 49 `knobPositions` belongs beside `clockPositions` |

## 3. One effect shape

PORTING.txt states it (`prepare(rate)`, `reset()`, `process(left, right, Routing, in
XParameters)`); these break it or vary for no reason:

- **M** Amplifier (127), Cabinet (105, returns bool), Convolver / IRLoader (252, 342:
  `bool stereo, bool enabled`), Tuner (`process(l, r, stereo, enabled, mute)`, engine 516)
  take bools instead of `Routing` + a parameters struct.
- **M** `RightChannel` re-done by hand: `Amplifier.rightFed` (40, 137-140),
  `Convolver.rightFed` (101, 258-267), phaser's extra `rightStale` (547-550, 589-601),
  octave maps expand → mono (163-164), rotary's `rightBehind` makes `behind` redundant
  (100-103, 151-182).
- **M** Classes vs structs with no reason: Tuner, Amplifier, IRLoader, AudioEngine are
  classes; Cabinet's `slots` is a nullable class array.
- **M** Per-block settings: wah `Settings` (module), rotary `Block` (after the effect),
  flanger/chorus nested `Block`, compressor/gate none — recomputed per channel (twice per
  stereo block: exps, knobMaps, tone redesign check). Pick a nested `Block` built once.
- **M** Per-channel state: nested `Channel`, module `Channel`, `Ge7Channel`, `Input`,
  parallel `[2]` arrays (tremolo, drive), `ToneState[2]` + `lines[2]` (chorus). Pick one.
- **M** Sample rate: float `sampleRate` (wah, gate, tremolo, rotary), double (equalizer,
  flanger, chorus, compressor), float `rate` (drive 35), `prepare(sampleRate)` in drive 39
  / volume 50, `prepare(sr)` in amplifier / tuner; defaults 48 000 / 44 100 vs 0 =
  unprepared (rv6tanks 110/444, tuner 32-33, IRLoader 299).
- **M** Mode change: wah clears channels; flanger clears channels + LFO + `sweepAtKnobs`;
  compressor calls `reset()` (also the RightChannel). One rule.
- **M** `latencyMs`: `(params)` transpose, `(bool)` drive / limiter, `()` amplifier.
- **L** `rightBuffer` vs `right`: rename the `RightChannel` member (`rightState`) and call
  the parameter `right` everywhere (volume already does).
- **L** Metronome has no `reset()`; `currentBeat`/`counting` are public mutable.
- **L** `BiquadFilter.clear` vs `BiquadChainState.reset` vs `Cut.reset`: one verb.

## 4. Docs and comments

- **M** Every effect's description sits on `XParameters` or the mode enum; no effect
  struct has a doc comment (Wah 358, Equalizer 339, Rotary 85, Flanger 139, Chorus 174,
  Compressor 111, Tremolo 99, NoiseGate 66, Drive 29, Volume 44, Phaser 533, Octave 118,
  Transpose 376, Reverb 69, Delay 388). Module docs go before `module` (core 6-8, knobs
  6-8, filters 6-8, constants 3-4 attach to the first declaration today).
- **M** `//` instead of `///`: tuner, limiter, metronome, amplifier, cabinet,
  convolution, publication (incl. the one-reader acquire…endBlock contract), wav,
  denormals, interop, rv6tanks 8, rv6voicings 11.
- **L** History narration to drop (keep preset-contract notes): dates and removed models
  (phaser 30-32/45, wah 42-43, flanger 32, compressor 31, reverb 43-44/463-464, delay
  11-13/112-113/155, rv6voicings 49-50, octave 90-91), "as the C++ does" (rotary 93-95,
  volume 56-57, drive 77-78, transpose 151-152/297-298/411-412), **untracked BUGS.md
  cited** (rotary 101-102, octave 485). DMD explanations → one-line `// x87: see
  PORTING.txt` (wah 57-60, phaser 119-121/463-464).
- **L** Comments restating values that can drift: rv6voicings 119-120, delay 65; flanger
  284-285 ("over 12 samples" only ≥ 44.1 kHz).

## 5. PORTING.txt rules not followed

- **M** Inlined `std.math.pow` (and exp/tan/sin on expressions) where PORTING says
  `core.powf` / a float local: rv6tanks 177-184, 375, 468-469, 491-505; delay 242;
  rotary 230-231 (contradicts its own note at 42-43); flanger 135; octave 372
  (`pow(hz / bandHz, 8.0f)`); transpose 236; engine / amplifier / cabinet / metronome dB
  conversions. Fix or document the exemption.
- **L** Enum float expressions: chorus 44 `wetCeilingDb = 2.70f - 1.02f` (folds an ulp
  off per PORTING).
- **M** Ranges in `constants.d` are never enforced: `publish` checks finite / enum / LFO
  only. Modules clamp ad hoc and disagree: delay 511-514 (cuts 20–2000 / 500–0.45 fs vs
  constants 60-61), reverb 199 clamps Level only, delay 428 checks only times; contracts
  present in wah / volume / phaser, missing in transpose / chorus (negative rate never
  wraps) / octave (enum only). Add range metadata (UDA) and check in `validate`.
- **M** `ParameterRange` is double while every parameter is float → `cast(float)
  ranges.x.initial` everywhere; defaults hard-coded outside constants.d (chorus 29-30,
  compressor 42, cabinet 7-15, metronome 189-208 ranges); two sources of truth for knob
  spans (compressor 56-57, gate 55-56 vs constants 24); unused `namInput` / `namOutput` /
  `irLevel`; `delayRightTimeInitial` a loose double; `delayCross` range with no knob.
- **L** Multi-declarations in tests (equalizer 416/436, flanger 320, chorus 305,
  compressor 227, tremolo 201, rotary 325/350, delay 532-589) vs "separate declarations".

## 6. Modules never restyled

### tuner.d
- **M** Mailbox state is a bare `shared int` 0–3 → `enum`; state 1 pointless with one
  producer (30).
- **M** Dead: `frequencyToMidi`, `midiName`, `centsOffset` (167-187) — UI concerns;
  `midiName`'s `enum names = [...]` GC-allocates per call.
- **M** `detect` (87-166) ≈ 80 lines → NSDF, peak pick, parabolic refine; magic `1e-12`,
  `1e-6f`, ±50 cents.
- **M** No `@safe` on `process` / `reset` / `pitch`, none on `analyse`; body asserts (51,
  88) → `in`; `prepare(double sr)` has no contract and ignores the imported rate limits;
  names `sr`, `r0`, `mk`; `silenceRms` a double among floats; broken wrap 15-16; missing
  blank lines.

### limiter.d
- **M** `ceiling = 0.96605f` undocumented (the C++ says −0.3 dBFS) → define in dB.
- **M** Monotonic min-queue (18-30, 88-96) inline → a documented `SlidingMinimum`;
  `release`/`attack` are per-sample coefficients, name them so; `Entry.at` →
  `sampleIndex`.
- **L** Comment at 7 sits on the wrong constant; `lookaheadSeconds` double vs
  `releaseSeconds` float; `reset()` doesn't clear `reduction`; body asserts (39, 70);
  `prepare` not `@safe`.

### metronome.d
- **M** Voicings are bare literals (147-155) → a named table per `ClickSound` with units;
  bpm / subdivision / count-in / unit ranges → constants.d; `0.25f * PI` pan law, `-1`
  stopped sentinel, `noiseAmplitudeScale` = 2²³ unnamed.
- **M** `sounds[sound][0|1|2]` magic indices → enum / struct; dead `< 3 ? … : 0` (210) →
  `final switch`.
- **M** `process` (184-247) ≈ 63 lines → transport, scheduling, click choice; `trigger`
  (158-164) voice stealing via an opaque ternary.
- **M** Accent bitfield (35-42) → `Accent[maximumBeats]` unless a format needs it;
  `accentMask = 3u` not derived; compound-meter rule (45) undocumented.
- **L** Body asserts (144, 185); `process` takes parameters by value; `sr`, `gl`, `gr`,
  `subdiv`, `v`, `b`; `blip` parameters without units.

### amplifier.d
- **M** `reset()` empty (103-104): a NaN inside a recurrent model survives the engine's
  "reset every effect" (same gap in the C++) — document, or bypass and refade.
- **M** `prepare` (49-60) reloads the model from disk; on failure silently unloads and
  drops the error; the engine calls it on every `prepare` (even frame-count-only).
- **M** `load(string, char[] error)` → `Status` + caller buffer is a C-ism; throw on the
  control thread. `metadata`'s `modelRate` ignored.
- **M** Body asserts (50, 63, 132); `prepare(sr)`; `load` before `prepare` passes 0
  frames in release.
- **L** `char[512]`; loudness math (78-81) → a named helper; normalization constants
  lack units / source.

### cabinet.d
- **M** `Cut` duplicates filters.d (2.9), naming inverted (55-56, 157-158).
- **M** Magic: 2048 ×3 (`chunkFrames`), off thresholds 20.5 / 19999, clamps 10 / 0.45,
  Q 0.7071, pan dead-zone 0.001, `sqrt(2)` per slot.
- **M** `chunk()` (116-193) 77 lines: gains, pan law, redesign, mix; the disabled path
  calls `slot.process(…, false)` only to reach `endBlock`.
- **L** Blend, pan, invert, cuts, slot B ported though the UI exposes slot A + Level only
  — ask whether to drop. A bypassed cut's state is reused stale on re-enable.

### convolution.d
- **M** Dead: `Convolver.changeRate` (181-187), `unload` (189-196), so `source` /
  `sourceRate` / `sourceLength`; `Convolver.rate` write-only.
- **M** Bare `enforce`s (57, 118, 122, 135) say "Enforcement failed"; WAV rate range
  1000–768 000 duplicated with wav.d 72; 1 s cap spelled two ways; Blackman 0.42/0.5/0.08
  inline; confused ceil-div at 145.
- **M** `Convolver.prepare(samples, nativeRate, targetRate, originalLength)` overloads the
  effect `prepare(rate)` → `build`.
- **L** Twiddles recomputed per stage and accumulated by `w *= step` (drift) → static
  table; full complex FFT of real data (2× work).

### publication.d
- **M** Acquisitions outside acquire…endBlock, safe only by call order:
  `Amplifier.latencyMs` (106, in `report()` after `endBlock`), `IRLoader.reset`
  (convolution 329), `IRLoader.isLoaded` (305). Cache latency in `PreparedModel`; reset
  inside `process`.
- **L** `retired.length = keep` then `~=` reallocates every publish; `acquire` casts away
  `shared` — explicit memory orders.

### wav.d
- **L** Bit-cast unions (79-96) → `littleEndianToNative!float/double`; `getSize` then
  `read` race → `read(path, max + 1)`; int32 uses a double divide, 16/24-bit float
  (intentional?); trailing partial frame silently dropped; no docs.

### interop/
- **M** `backend.d:215-226` `catch (Throwable)` around a nothrow call on a foreign thread
  (only swallows Errors); `prepare` (191-213) also catches Throwable and writes public
  `lastError` from the driver thread unsynchronized.
- **M** `cast(Status) result` from C ints unchecked (nam 50, 61, 99); `Status`,
  `Capability` need explicit values matching C; ports `< 3` → `enum Port`.
- **L** Getters pass a null handle after `dispose` (115-151); `sleep(100 ms)`,
  `char[1024]`, `"NAM-X-D"`, hard-coded `drivers()`; `collect` swallows everything;
  `ModelPair.loaded()` unused; `process(float[] input)` → `const`; effects.d
  `latencySamples = 22.5` (the 4× half-band group delay) unnamed; `slot!is null`
  formatting artifacts (cabinet 67/75, effects 20, backend 61/95, nam 76), mangled
  signature backend 215-217.

## 7. Per-module structure (DSP effects)

- **phaser.d** — M: voicing literals copied between modes (`ladderVoicing` 217-227 repeats
  4 Stage's mix/tone and 10 Stage's loop; `fourStageVoicing`'s loop 151-153 = 10 Stage's
  193-195) → Mix / Tone / Loop sub-structs. L: `0.46f` and 1 Hz clamp in `AllPass.target`
  (355-356), `0.45f` in `highShelf` (392); `voicingOf(mode)` ×3 in `process`; float `!=`
  identity test in `Sweep.scale` (307), `alias full = fourStageVoicing`; `voiceCount` int
  vs size_t; `Voice.clear()` leaves `held` / rung arrays.
- **octave.d** — M: `Channel` (278-475) 20 fields → a `Comparator` struct. L: unnamed 8.0
  (372), `1e-12f` (387), "second cycle" `min(cycles + 1, 2)`; reaches into `OnePole.y`;
  `designedRange = -1` sentinel; `prepare` not nothrow; unittest not `@safe`.
- **transpose.d** — M: `FilterBankShifter` (55-358) is a reusable engine (octave imports
  it) → own module; `prepare` (113-216) ≈ 100 lines → design + peak search, phase
  alignment, equalization; partial-climb loop → `owner(k)`; gammatone order 4 spelled out
  6×; unnamed `0.9f`/`0.05f` fade, `0.5f` smoothing, `1e-6`. No unittest. L: `realState`
  / `imaginary`, terse locals, `BandState` mixes design and state, chained assignments,
  `unisonSemitones` misplaced.
- **yin.d** — L: public tuning enums; invariant at 29 → `static assert`; int vs size_t
  counters; meaningless pre-prepare defaults; `estimate()` (109-182) four jobs; `1e-9f`,
  `1e-6f`; unused imports.
- **grainshifter.d** — L: constants after the struct; 4800 placeholder defaults; no `in`
  contract; `+ 4` unexplained (needs grain + 3).
- **reverb.d / rv6\*** — M: `TankMode` vs `SpringMode` near-copies (prepare start kernel,
  `ownResponse`, `process` adding `start`) → `MeasuredMode!Engine`; duck-typed `Mode`
  concept unconstrained (`ShimmerMode.setTime(float, float)` takes an unused parameter to
  fit); design constants split between reverb.d and rv6voicings.d; `DecayShape` /
  `ShimmerShape` re-parameterize `TankShape` at runtime (fit-on-design leftovers) — flatten
  or document; Hadamard output signs computed by `i % 2` (named input table at 94); long
  `EarlyResponse.prepare`, `ShimmerMode.prepare`, `resampled` (sinc table rebuilt 8× per
  prepare); `Voicing` means different things in delay vs rv6; `Wet` imported from rv6tanks
  only for the pair type. L: `/ 0.5f` noon, `rt60Seconds[2]`, slack `+4 / +2 / 2.0f`,
  `1000.0f` RT60 reference, `0.999f` cap, `6.9078f` (= 3 ln 10); `transitionsPerPeriod` is
  K; `float[16]` vs `lineCount`; `Colour.design(FilterSection[4])`; mixed import style;
  `truncated()` recomputed per sample; `phase` advances when unused; double all-pass length
  guard; template methods without explicit attributes; `reset()` resets all six modes;
  positional `EarlyKernel(...)` in the test. **Reverb is ~2× the C++'s CPU.**
- **rv6earlydata.d** — M: generated by regex over the C++ header
  (`generate_rv6_data.py:24-30`); ~11k lines of literals compiled every build. Generate
  from the fit's own output, or `import("…")` a binary.
- **delay.d** — M: `Delay.process` (424-490) → one method per routing; mode lookup by
  switch + `slot()` + `EnumMembers` → one indexed table. L: `Line.delay = -1` sentinel.
- **wah.d** — M: `hourly` → 11-entry positions table + shared interpolator. L: attack /
  fast-release recomputed per block; 1 ms tick as `0.001f` / `1000.0`; Decay clamped
  twice.
- **equalizer.d** — L: `sliders[bandCount - 1]` beside `resonators.length` → named
  `shelfSlider`, `levelSlider`; magic 10 Hz clamp; `enabled = true` default (intentional);
  double parameter fields.
- **rotary.d** — M: three near-identical loops repeating the dry/wet mix. L: helpers after
  the effect; redundant `@disable this(this)`; `0.25f` = 90°.
- **flanger.d** — L: `maximumDelayMs` 16 ms not derived (chorus 83: 30 ms for ~8.1 ms
  need); constant gains recomputed per block.
- **chorus.d** — M: `settings()` mutates `tone` (redesign as a side effect). L: `tone.tone`.
- **compressor.d** — M: `processChannel` (168-218) runs two detectors behind an `if` and
  computes the refit's values in CS-3 mode → two detector structs. L: inline 38.3 Hz /
  0.467, 18 kHz / 0.482; `1e-9f`, `-180`; `knob`.
- **tremolo.d** (frozen) — L: `Voicing` struct for one voicing (battery fit leftover).
- **gate.d** — L: `thresholdDb`/`decayMs` five-point tables, only the ends read (the knobs
  are already in dB / ms — keep as documentation or trim); public `maximumReductionDb`;
  `1e-7f`; `tone` vs `toneChain` naming reversed vs compressor; 384 KB on the stack in the
  unittest.
- **drive.d** — L: nothing `@safe` (`@trusted` wrappers on `Clipper` would allow it);
  `/ 100` vs `100.0f`.
- **volume.d** — L: constants after the method; `0.5f` midpoint; `position` without
  `Percent`.
- Parameter naming (L): `resPercent` → `flangerFeedback`, `levelPercent` → `chorusMix`,
  compressor `releaseMs` = Attack and `thresholdDb` = Sustain (only comments say so).
- Unused imports (L): phaser 7 `pow`, octave 10 `cos`, yin 5 `cos, sin, PI`.

## 8. Engine (engine.d)

- **M** `Effect` member names are the persistence IDs (`__traits(allMembers)`, 60) →
  forces `comp`, `nam`, `eq`, `ir`; a rename breaks presets. Explicit ID table / UDA.
- **M** `reset` (440-497) and `processEffect` (503-570) are 18-case hand switches →
  `static foreach` once the shapes are uniform (§3).
- **M** Stereo switches flat in `EngineSettings` (phaser, chorus, rotary, tremolo, 72-75)
  vs `delay.stereo` → into each Parameters.
- **M** LFO check `rateHz < minimumSampleRateHz` (187): bounded by 8000 Hz, unrelated to
  the knobs — placeholder.
- **L** `inCountIn` undocumented; `takeOutputPeak(bool right)` → channel enum;
  `effectCount` → `EnumMembers!Effect.length`; manual splice → `insertInPlace`; public
  `tuner` / `amplifier` / `cabinet` fields (callers reach `engine.cabinet.slots[n].load`);
  denormals not `@trusted` keeps `process` from `@safe` — decide.

## 9. Tests, scripts, build, PORTING.txt

### Parity harness
- **M** One tolerance literal `2e-5f` ≈ 30× → `exact` in harness.d; named wide ones.
- **M** Positional bools `largestError(x, p, e, false, true)`, `configured(mode, bool)`,
  `golden(mode, bool)` → `Flag!` / a `Stimulus` enum.
- **M** Three-line register lambdas everywhere → `registerCase!Effect(name, tolerance,
  parameters, stimulus)`; four competing styles (lambdas, `error!` 54/25, `both!`,
  `render()`).
- **M** Knob-schedule adapters copy-pasted: D (delay 31, phaser 37, octave 27, reverb 59,
  volume 11, rotary 18) and C++ (delay 91, volume 14, octave 56, phaser 30, reverb 68,
  rotary 44) → one `Scheduled!` each side; schedules hand-copied between languages
  (octave, reverb).
- **M** Stimulus defined twice from bare numbers (harness 125-152, parity.hpp 275-302) →
  C++ writes it, D reads it (or name the numbers on both sides).
- **L** reverb_test 22 positional parameters; counters reset in different places
  (`set_sample_rate` vs `reset`), side effect in `block++ / 3 % 2`; anonymous namespace
  vs `static`; copyable `parity::Case` registering `this`; history comments
  (transpose.cpp 4, volume.cpp 29-30).

### Engine / interop tests
- **L** WAV assertion in the middle of `main` (engine_test 34); `foreach (ref …; [&…])`;
  `left[] ~ right[]` allocates per block; interop_test 283-285 bare `true`; temp dirs
  under `tempDir` (/tmp) → a dir under the build dir passed by the scripts.

### Scripts
- **H** `/tmp/namx-d-build` default in test-all.sh 7, test-dsp.sh 39, run.sh 64/70 —
  against the no-/tmp rule. Root `.gitignore` `/build-*/` is anchored → default
  `build-d/` at the repo root.
- **M** Default dir ×3, `for mode in debug optimized` ×3, link flags ×3 → one sourced
  `lib.sh` (or CMake drives the D builds).
- **M** run.sh 78-80 `ls | grep | tr` + `read -a` breaks on spaces → globs.
- **M** run.sh 82 claims "as the app compiles them" but uses `-O2` without the app's SIMD
  flags / `namx_build_options`.
- **L** cmake output to /dev/null; test-all builds then test-dsp re-configures and
  rebuilds; C++ reference recompiled every run; test-all / test-dsp not executable;
  sources compiled 3× in test-all; interop/backend unittests never run; no audio-server
  isolation env for the backend test.

### d/CMakeLists.txt
- **M** `libnamx_d.a` built (47-53), linked by nothing (scripts compile the D sources
  themselves).
- **M** `-O -inline` hard-wired (49), no debug variant; D tests outside ctest (two test
  systems).
- **M** NAM built without the app's optimization / SIMD flags — D-engine performance not
  comparable.
- **L** Project named `namx_d_bridge`; `enable_testing()` wedged between `namx_nam` and
  its properties; `${CMAKE_CURRENT_LIST_DIR}/..` vs bare `../external`; bridges include
  `../../src/dsp/…` by relative path.

### d/native/
- **L** Capabilities 0–3 and ports 0–2 as magic ints mirrored in D → an enum in
  backend_bridge.h; inconsistent null checks; ternary with a comma operator (52-55);
  swallowed exceptions; 8000 / 384 000 duplicated (effects_bridge 9, nam_bridge 54/108);
  transitive `<filesystem>` / `<algorithm>`; magic 256 MiB, 0.5 Hz; mid-file `#include`
  (effects_bridge 33).

### PORTING.txt
- **H** Build in `/tmp/namx-d-build` with `-j2` (5-6) → `build-d/`, nproc.
- **M** Advertises unused `libnamx_d.a` (8); the stated effect contract (43-50) is broken
  by tuner / limiter / metronome / amp / cabinet; calls the tuner "standalone" (67) though
  it's a chain effect.
- **L** Branch / pedals/all state (2) will go stale; open TODO (151-152); broken wrap
  (167-168); bit-exact list (156) contradicts flanger_test; filter-bank figure (1.14);
  temp-dir behaviour of the tests not mentioned.

## 10. Later (after an outside review, 2026-11-04)

- **LFO phase in double.** Every LFO (tremolo, chorus, flanger, phaser, rotary, delay
  modulation) accumulates its phase in float, as the C++ does: at 0.5 Hz / 48 kHz the
  tremolo's first cycle runs ~0.1 % short. Inaudible, but free to fix once sample-exact
  parity with the C++ is retired. The TR-2 is frozen: its fix needs your A/B.
- **Bypass.** A disabled effect freezes its LFO and filter state and resumes from them when
  re-enabled; toggling can click. Options: keep LFOs running while bypassed, reset on
  re-enable, or crossfade dry/processed in the engine (one place, every effect) — the last
  fits the single program swap (step 3).
- **Tremolo's soft clamp** computes `exp(-sharpness)` every sample (a per-voicing
  constant) besides its `exp`/`log`. Precompute it only if the bench says it matters, and
  only bit-identically (frozen).
- **`@safe` in the contract.** `canRun` requires `@nogc nothrow` but not `@safe`; every
  effect but the Drive (native WDF calls) could meet it. Add it once the Drive's calls are
  wrapped `@trusted`.
- **Per-element knob identities.** A `@Knob` on an array (GE-7 sliders, cabinet slots)
  bounds every element but gives them one label; presets and a UI need one key each — split
  the fields, or name the elements in the UDA.
- `@nogc nothrow` is not a full real-time guarantee (locks, native allocation, blocking
  calls); the backend and NAM bridges are where that still needs care.

Done from the same review: `widens` routing gated on `enabled` in the engine, knob bounds
must be finite, `@Id`s checked unique at compile time, tests for unknown modes and
infinite values in `sanitized`.

---

## Suggested order

1. **§1** bugs and tests that can't fail, plus the `/tmp` defaults (§9 H items).
2. **§2** shared helpers — most duplication disappears; parity proves nothing moved.
3. **§3–4** one effect shape, docs on the right symbols; **§6** restyle the never-touched
   modules.
4. **§8** engine (generated switches, explicit IDs, stereo switches into Parameters).
5. **§7** per-module structure, **§9** harness / scripts / CMake.
