# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository layout

NAM-X, a standalone cross-platform Neural Amp Modeler player (Qt 6). The NAM DSP core and
the other code dependencies are git submodules under `external/`; Qt, JACK/PipeWire and
ALSA come from the OS. (Until 2026-10-04 the app lived under `gui/` in a fork of
NeuralAmpModelerCore — older notes in ROADMAP/AUDIT still say `gui/…`.)

```
namx/
├── CMakeLists.txt     # CMake build definition
├── build.sh           # One-shot Linux build script
├── build.ps1          # One-shot Windows build script (UTF-8 BOM — keep it)
├── BUILD.md           # The real build/usage manual (per-distro deps, Windows, troubleshooting)
├── ROADMAP.md         # Public-release plan — phased checklist, worked one phase at a time
├── DSP_RESEARCH.md    # State-of-the-art options per effect (Phase 22), real-time flags, sources
├── CPP_GUIDELINES.md  # C++ style (naming, auto, ownership, errors, formatting…) — follow it in new/touched code
├── .clang-format      # Formatting for src/, tests/, bench/
├── LICENSE            # GPL-3.0-or-later text, verbatim (GitHub detects it); COPYRIGHT = our notice; LICENSE-MIT = the core's MIT text (+ pre-2026-10-01 app code)
├── presets/           # Personal .nampreset files — untracked on purpose, do not add to git
├── src/
│   ├── main.cpp       # QApplication setup (org/app name → QSettings path), Theme::apply
│   ├── ui/            # Qt widgets
│   ├── midi/          # MidiInput (ALSA / WinMM), MidiMapper (no widgets beyond the target pointers)
│   └── dsp/           # AudioEngine, backends, effect processors (no Qt dependencies)
├── resources/         # resources.qrc, app icon (icons/), starter presets (presets/)
├── packaging/         # desktop file, AppStream, mime, Windows .rc, THIRD-PARTY-NOTICES.md + licenses/ (installed with the bundled deps' license texts — CMake component `notices`) (AppImage built by release.yml — the only Linux release, user 2026-10-04; no Flatpak, Snap or AUR package)
├── tests/             # MidiMapperTest, DspGoldenTest, WavReaderTest, NamProcessorTest, LibraryIndexTest, ThemeFileTest (-DNAM_BUILD_TESTS=ON)
├── bench/             # namx-bench, instructions.py (CPU regression) (-DNAM_BUILD_BENCH=ON)
├── tools/capture/     # Pedal captures: JACK capture tool, test signals, analysis, model fits (README.md = method + rig)
├── captures/          # Capture sessions per pedal (<maker>/<pedal>/<date>/); WAVs git-ignored, sidecars + fits committed; a README per pedal study; captures/README.md = every pedal's status and what's next
└── external/          # Git submodules (CMake: EXTERNAL_DIR, NAM_ROOT, NAM_DEPS_PATH)
    ├── NeuralAmpModelerCore/  # NAM core — our fork (Insapiable-Inc), branch `namx` = upstream 0.6.0 (0b3d3c9, merged 2026-10-18) + our weight-check fix; brings Eigen, nlohmann/json, AudioDSPTools in its Dependencies/
    ├── signalsmith-linear/    # MIT FFT for the cab convolution
    ├── signalsmith-stretch/   # MIT pitch shifter for the Shimmers
    ├── chowdsp_wdf/           # BSD-3 wave digital filters for the Drive
    └── asiosdk/               # Steinberg ASIO SDK 2.3.4, host files only, GPLv3 option — vendored, not a submodule (Steinberg ships a zip; VENDORED.md has the hash); Windows only
```

The core fork lives locally in `~/Git/namx-core` (remotes: `origin` = the Insapiable-Inc
fork, `upstream` = sdatkinson). A core change goes there on `namx`, gets pushed, then the
submodule is bumped here. Keep the core at a version whose sound we've checked (golden test,
by ear) — updating it is its own step.

## Release plan workflow

`ROADMAP.md` is the release plan: phases 0–19 with checkboxes, executed **in order, one phase at a time** (the exact order and the tag point — **v0.0.0**, the first release (user, 2026-10-04), after bug fixes (26), cleanup (28), benchmarking (27) and packaging (8) — are in its "North star" section, which also records the product decisions: Petrucci X feature baseline, flat/no skeuomorphism, native Qt standalone, no DAW plugin, Linux first). Check items off as they land.

## Build

```bash
# Linux
bash build.sh          # Release (default) → build-release/namx
bash build.sh Debug    # Debug → build-debug/namx

# Windows (PowerShell; needs MSVC + Qt6 — see BUILD.md)
./build.ps1
```

The script initialises submodules automatically. Manual CMake:

```bash
cmake -S . -B build-release -DCMAKE_BUILD_TYPE=Release
cmake --build build-release --parallel $(nproc)
```

**Required packages (Arch):** `qt6-base jack2 alsa-lib cmake ninja`
**Required packages (Ubuntu 24.04+):** `qt6-base-dev libjack-jackd2-dev libasound2-dev cmake ninja-build g++-14` (C++23 → GCC 14; `CXX=g++-14` on 24.04)

Release builds default to `-march=native` via the `NAM_NATIVE_OPT` CMake option (ON). **CI/release builds must configure with `-DNAM_NATIVE_OPT=OFF`** → portable `-mavx2 -mfma`.

`cmake --install <build> --prefix /usr` installs the binary plus the desktop/mime/AppStream/icon files (app id `io.github.Insapiable_Inc.namx`); `.github/workflows/release.yml` runs on `v*` tags (Ubuntu + Arch build and tests, Windows zip, source tarball, GitHub release). **Linux distribution:** the AppImage only (user, 2026-10-04); no Flatpak (manifest removed — in git history at 0438cc5), no Snap, no AUR package (the PKGBUILD was removed). Bundles must never include `libjack`. `namx --version`, `--help`, `--self-test-and-exit` (headless CI check) and `namx file…` (opens .nam/.wav/.nampreset) are handled in `main.cpp`; the version comes from `PROJECT_VERSION` via the `NAM_VERSION` define.

`-DNAM_BUILD_TESTS=ON` adds `MidiMapperTest`, `DspGoldenTest`, `WavReaderTest`, `NamProcessorTest`, `LibraryIndexTest` and `ThemeFileTest` (all headless):

```bash
cmake -S . -B build-test -DCMAKE_BUILD_TYPE=Debug -DNAM_BUILD_TESTS=ON
cmake --build build-test && build-test/MidiMapperTest && build-test/WavReaderTest
```

**TONE3000** (the community catalog integration) was removed on 2026-10-02 — the user
wasn't convinced by it; the working integration lives on the `experiment/tone3000`
branch. Don't reintroduce it on `main` without asking.

`DspGoldenTest` (same option) renders every effect over a fixed signal and compares a signature of the output (per quarter second and channel: RMS plus level/phase at 440.5 Hz and 2 kHz) against `tests/dsp-golden.txt`, within 0.1 % of the window's RMS — any DSP refactor that must not change the sound has to keep it green. Deliberately not bit-exact: glibc versions round `tanf` & co. differently (CI's Ubuntu vs. local Arch), while a one-sample shift or a missed `reset()` still fails. Re-record (command in the test's header comment) only when a change is meant to alter the sound.

`-DNAM_BUILD_BENCH=ON` adds `namx-bench` (`bench/`): the DSP chain timed per stage against the block budget (`--model`, `--ir`, `--frames`, `--rate`, `--no-fast-tanh`, `--only`). The Phase 14 efficiency budget and reference numbers are in `BUILD.md` → High CPU usage; re-run the bench after DSP changes. `--self-test-and-exit` also prints cold-start time and peak RSS.

## Running

```bash
# Linux, PipeWire-JACK (modern distros) — just launch:
build-release/namx

# Classic jackd:
jackd -d alsa -r 44100 -p 256 &
build-release/namx
```

JACK ports: `NAM-X:input`, `NAM-X:output_L`, `NAM-X:output_R`. Connect with `jack_connect`, qjackctl, or qpwgraph. Devices are also selectable from the status bar at the bottom of the window (click the In:/Out: items), and connections persist via QSettings. On Windows the WASAPI backend picks devices directly — no server needed.

## GUI architecture

Qt6 application with a platform audio backend behind the `IAudioBackend` interface (`src/dsp/IAudioBackend.h`): `JackBackend` on Linux, `WasapiBackend` or `AsioBackend` on Windows, picked at runtime (`IAudioBackend::drivers()`, `create(driver)`; Settings → Audio → Driver, `audio/driver`, each driver keeping its own device IDs under `audio/<driver>/…`). Exactly one factory .cpp is compiled per platform (`JackBackend.cpp` or `WasapiBackend.cpp` defines `create()`); everything else is platform-agnostic. The key design constraint is **thread safety between the GUI thread and the real-time audio thread**.

### Signal chain

`AudioEngine` (implements `IAudioBackend::Callback`) owns all processors and a **double-buffered chain** (two `std::vector<EffectBase*>` + atomic index) iterated every callback. **Processing order = UI order** — `MainWindow::rebuild_effect_strip` lays the cards out by iterating `get_chain()`, and the user can reorder by dragging cards. Each effect has a stable string ID (`AudioEngine::effect_table` — never rename); `set_chain_order(ids)` sanitizes (unknown IDs dropped, missing effects at default slot) and swaps RT-safely, flagging moved effects for an audio-thread `reset()` via `request_reset()`/`consume_pending_reset()`. All 17 effects reorder freely — nothing is pinned; only the Input/Output gain stages, the output limiter and the metronome sit outside the chain. New effect IDs are appended to the table at their default slot, and old sessions/presets get them there via the sanitizer. The default order:

```
mono input → input gain (smoothed)
  → Tuner → Transpose → Gate → Compressor → Wah → Flanger → Phaser → Drive   (mono section)
  → NAM model (a stereo input runs one model per channel — never summed to mono)
  → Volume pedal (first in the effects loop) → EQ
  → Chorus → Rotary → Tremolo → Delay → Reverb                              (stereo-capable)
  → Cabinet (one IR in the UI; the DSP has a second slot, its controls disabled)
  → output gain (smoothed) → meter (guitar) → + metronome → output limiter → stereo out (L, R)
```

Cards have a main row and optional ▾ detail rows (`MainWindow::add_detail_row`) for advanced knobs; those knobs register through `late_knob` (deferred `knob_param`) so they don't need named members.

### EffectBase dispatch

All effects inherit `EffectBase` (`src/dsp/EffectBase.h` — the header comment documents the full routing table). `process(l, r, n, input_is_stereo)` returns whether output is now stereo; the flag threads through the chain so each effect knows if L≠R. Effects implement:

- `process_block_mono` — mono in-place;
- `process_block_dual` — stereo input, mono effect per channel (**stateful effects must override with per-channel state**; the default reuses one state — see BUG-06);
- `process_block_stereo_out` — true stereo from mono (only if `supports_stereo_out()`).

- `sync_right_channel` — called by `process` on the first stereo-input block after mono ones (only the left state advanced): copy the left state to the right where cheap, clear it where not (review item 19; effects that override `process` wholesale — EQ, NAM — run the edge themselves).

`set_sample_rate` is non-virtual; effects hook `on_sample_rate_changed`.

### Thread-safety patterns

- **Simple parameters** (gains, enable flags, rates…) are `std::atomic<float>`/`std::atomic<bool>` — set from GUI thread, read lock-free in audio thread.
- **EQ settings** are atomics plus a version counter; the audio thread owns the filters and redesigns them at the top of the next block (no lock).
- **NAM model swaps, IR kernel swaps and chain reorders** all go through `RtSlot<T>` (`src/dsp/RtSlot.h`): the GUI publishes a freshly built object, the audio thread binds it once per block (`acquire()` … `end_block()` on every exit path), and the previous object is parked on a retired list and freed only after the audio thread has provably completed a block that began after the swap. Publishing never blocks and back-to-back publishes are safe; `AudioEngine::reclaim_retired()` frees eagerly when the backend is stopped. Never `delete` or mutate a published object from the GUI thread.
- **No allocations in the audio callback.**

### Key classes

| Class | File | Purpose |
|---|---|---|
| `AudioEngine` | `src/dsp/AudioEngine.h/cpp` | Owns backend + processors, runs the chain, VU peaks |
| `IAudioBackend` | `src/dsp/IAudioBackend.h` | Backend interface: start/stop, device enumeration, port routing |
| `JackBackend` | `src/dsp/JackBackend.h/cpp` | Linux JACK/PipeWire-JACK backend |
| `AsioBackend` | `src/dsp/AsioBackend.h/cpp` | Windows ASIO backend (Steinberg's SDK under GPLv3, `external/asiosdk`): device IDs `asio:<driver>#<channel>` (an input channel, an output pair's first), the stream on the output's driver; lists the loaded driver's channels plus one entry per other installed driver; float32/64, int16/24/32 and right-justified 32-bit formats; the driver's own panel (`open_control_panel`, Settings' *Driver settings…*) and its reset requests (`take_restart_request`, polled from `MainWindow::update_meters`). One instance at a time (the SDK's globals). Not yet tried on Windows hardware; compile- and link-checked with MinGW, smoke-run under Wine |
| `WasapiBackend` | `src/dsp/WasapiBackend.h/cpp` | Windows WASAPI backend: shared mode (float32 mix format only) or opt-in exclusive mode (native format search + conversion, minimum period, falls back to shared; `audio/exclusive`). Tested on Windows by the user (2026-10-18); no Windows machine here, so changes are compile-checked with MinGW |
| `NamProcessor` | `src/dsp/NamProcessor.h/cpp` | NAM model hosting; independent L/R instances for stereo; a model runs at its training rate (48 kHz when unstated) — at another engine rate it sits behind AudioDSPTools' Lanczos `ResamplingContainer` (via `ModelResampler.h`), like the official plugin; Input (`nam/input`) before the model; output = loudness normalization × the user's Output trim (`nam/output`); both 0 dB by default |
| `WavReader` | `src/dsp/WavReader.h/cpp` | Strict mono WAV reader for IRs (PCM 16/24/32, float 32/64, extensible); every length checked before reading — damaged files are errors (`tests/WavReaderTest`) |
| `IRLoader` / `IRProcessor` | `src/dsp/IRLoader.h/cpp`, `IRProcessor.h/cpp` | Cab convolution: 64 direct taps + uniformly partitioned FFT convolution (overlap-save, `signalsmith-linear` FFT — the `external/signalsmith-linear` submodule), zero added latency, IRs up to 1 s (longer ones faded out); energy-normalized, RtSlot kernel swap; `IRProcessor` = two loaders (slots A/B) with level/pan/phase/blend + cuts — the UI exposes slot A only, with its Level on the row (`ir/levelA`, ±20 dB, ramped per block; restored 2026-10-04 — the other advanced options stay commented out since 2026-10-01; slot B is neither restored nor loaded from presets) |
| `EQProcessor` | `src/dsp/EQProcessor.h/cpp` | The Equalizer: the GE-7 (`Ge7Eq.h`) then a Low and a High Cut (2nd-order Butterworth, Audio EQ Cookbook); lock-free (atomics + a version, the audio thread owns the filters). NAM-X's own 4-band semi-parametric EQ and the Type knob were removed 2026-11-03 (the user: the Boss models sound good); `eq/type` and the old band keys are ignored |
| `Ge7Eq` | `src/dsp/Ge7Eq.h` | The Equalizer: a Boss GE-7 Equalizer fitted to captures (`captures/boss/ge-7/README.md`) — the one-op-amp graphic EQ circuit, solved per sample: six LC bands (Simper SVF band-passes whose Q falls as a slider is pushed) and the 6.4 kHz RC shelf (a one-pole), the bands interacting through the shared loop. The controls are ours, not the pedal's panel (2026-11-09, the user): a band's knob is in dB (what it does at its own frequency with the others at 0; `design` finds the wiper), every band reaches ±15 (each branch's series resistance set for it: within 0.1 dB of the pedal's circuit up to ±12), each band's frequency moves an octave either way, Level is its gain in dB; keys `eq/gain1` … `eq/gain7`, `eq/level`, `eq/freq1` … `eq/freq7` (bands 1–4 in the card's main row, their frequencies under them, then 5–7 and Level, their frequencies, the cuts); the printed-scale keys (`eq/ge7Hz100` … `eq/ge7Level`) are converted on load (`printed_mark_db`, `PresetSerializer::upgrade`). Level's high cut at GBW / gain. No clip: the pedal's ceiling (its 9 V op-amps, a little over a guitar's peak) was removed 2026-11-09 (the user: a limit of the hardware, not the EQ's sound). Low/High Cut after it. The user: sounds very good (2026-11-03) |
| `TunerProcessor` | `src/dsp/TunerProcessor.h/cpp` | NSDF pitch detect; audio thread fills, GUI timer reads; Mute (on by default, `tuner/mute`, saved in presets like `tuner/enabled`) silences the output while it runs |
| `TunerDisplay` | `src/ui/TunerDisplay.h/cpp` | TU-3-style readout: LED ladder, glowing seven-segment note, signed cents |
| `NoiseGateProcessor`, `CompressorProcessor`, `DynamicWahProcessor` | `src/dsp/…` | Mono dynamics, each a Boss model since 2026-11-03: NS-2 (`Ns2Gate.h`), CS-3 (`Cs3Compressor.h`), AW-3 (`Aw3Wah.h`) |
| `Cs3Compressor` | `src/dsp/Cs3Compressor.h` | The Compressor: a Boss CS-3 fitted to captures (`captures/boss/cs-3/README.md`; no Type knob since 2026-11-11, `compressor/type` is ignored: NAM-X's own compressor went 2026-11-03, the first CS-3 type — a detector releasing in amplitude, approved by ear 2026-11-03 — on 2026-11-11 for what was "CS-3 (refit)", the user on the focused sessions' numbers, not heard yet) — a peak detector into a hard-knee fixed output ceiling (~85:1, re an assumed −6 dBFS guitar peak); released, the detector relaxes in dB toward a fixed floor (`FLOOR_DB`, the same at any Sustain) and is caught by the input on the way. Threshold = Sustain (the input level that reaches the ceiling; the knob spans the pedal's −55.7 to −20.3 dBFS), Release = its Attack knob as the time scale T of that relaxation (99.5–1152 ms, default 300 = the pedal's 12:00; `RELEASE_MS` measured at eight positions; preset version 9 converts the older 63 %-recovery values, `cs3::release_from_recovery`); the most gain rises a little with a faster release (`GAIN_DB_PER_E`); Level = output, Tone (`compressor/cs3Tone`, main row) a tilt after the VCA. On guitar (sessions of 2026-11-11) the gain follows the pedal's within 0.2–0.8 dB rms and its recoveries within 0.1–0.45 dB at every setting measured. Known misses: low notes at a fast release (level ~1 dB low, more distortion), pick spikes ~2 dB small, at Sustain 7:00 the detector on chords |
| `Ns2Gate` | `src/dsp/Ns2Gate.h` | The Noise Gate (NAM-X's own envelope gate and the Type knob removed 2026-11-03, the user: the Boss models sound good; `noiseGate/type` is ignored): a Boss NS-2 Noise Suppressor (Reduction mode) fitted to captures (`captures/boss/ns-2/README.md`) — a peak follower into a fast level (instant rise, Decay fall) driving a switch with hysteresis that opens at once and, closed, sinks ~8 dB, plus a slow level whose sinking under the threshold turns it down further (slope ~0.9); open +0.6 dB. Threshold = where it opens (dBFS re an assumed −6 dBFS guitar peak; the knob spans the pedal's −74.1 to −32.0), Release = Decay (the knob spans 24.6–460 ms); no Attack (it opens at once). Not modelled: its distortion at full level, Send/Return, Mute. The user: sounds very good (2026-11-03) |
| `Aw3Wah.h` | `src/dsp/` | The Wah: AW-3 Up/Down/Sharp (`dynamicWah/type` 1–3; NAM-X's own envelope wah, 0, with its Resonance and Manual (pedal) mode, was removed 2026-11-03 — the user: the Boss models sound good — and a preset's old 0 loads as Up; the knobs carry the pedal's names and clock positions: Sens, Manual (`dynamicWah/position`, Reverse for an expression pedal), Decay (`dynamicWah/aw3Decay`), plus Mix): Boss AW-3 detector + control law + resonators fitted to captures (`captures/boss/aw-3`). The user: sounds very good (2026-11-03). The detector and control law refitted 2026-11-11 to the focused session (the filter's frequency over time read on five quiet tones and on the guitar, `tools/capture/aw3/focused.py`, `fit_detector.py`, with October's noise staircases): the October fit, on noise alone, moved the filter 0.6–0.8 octave too little on a guitar; now within 0.14–0.33 octave on every take, Down and Sharp included, with the noise jumps' returns in the same fit: the two followers run side by side (`FAST_SHARE`) and the control is capped a quarter over the top (`CONTROL_CAP`, the jumps session: the return doesn't lengthen with Sens). Validated on a session in no fit (`2026-11-11-blind-2`: the return's track 0.09 octave, funk while playing 0.22). Not heard in this state. A blind test (`2026-11-11-blind`) read Mode and Sens right, Manual 40 minutes off; Decay does nothing from 7:00 to 12:00 |
| `ChorusProcessor`, `FlangerProcessor`, `PhaserProcessor`, `TremoloProcessor` | `src/dsp/…` | Modulation effects, each a Boss model since 2026-11-03: CE-5 (stereo = the right side's sweep half a cycle behind), BF-3 (stereo = the right sweep an eighth of a cycle ahead, the pedal's own), PH-3 (stereo = the right LFO half a cycle behind), TR-2 (stereo = auto-pan) |
| `Ce5Chorus` | `src/dsp/Ce5Chorus.h` | The Chorus (NAM-X's own chorus and its Tri/Vintage/Spatial modes removed 2026-11-03, the user: the Boss models sound good; no Type knob, `chorus/type` is ignored): a Boss CE-5 fitted to captures (`captures/boss/ce-5/README.md`), refitted 2026-11-10 to the focused sessions (the chorus-alone output, an 8 kHz probe under the guitar: the chorus cancels against the pedal's to −28 to −31 dB with the sweep moving) — input clip (re an assumed −6 dBFS post-amp guitar peak), dry +0.35 dB, the wet about 5.4 ms after the dry on the pedal's sweep (a triangle with an uneven fall and rise, its sides rounded a little, through an exponential: a corner at both ends; minimum, swing and bend from Depth, the rate scales and shifts them: tables at Depth 12:00 and 5:00; `ce5::Sweep`), the wall at 10 kHz, Low = resonant low shelf and High = one-pole low-pass per pedal position (detail row: Low Cut and High Cut in Hz since preset version 6, keys `chorus/ce5Low`, `chorus/ce5High` — plain log curves in where the chorus is 3 dB down, 50 Hz (Off) to 771 Hz and 640 Hz to 20 kHz (Off); `ce5::low_position`, `high_position` find the pedal's position), then the wet clip, then the output's fourth-order low cut. The knobs are plain curves over the pedal's range (2026-11-10, the user; preset version 5 converts older values, `ce5::depth_from_pedal`, `level_db_from_pedal`): Level (key `chorus/mix`) is the chorus re the dry in dB, −24 (Off) to +2.4, the default −10.8 at the centre (the pedal's E.Level 12:00; the pedal's own floor is −21.2); Depth 0–100 % linear in the sweep's width (default 58 = the pedal's 12:00); Rate in Hz on the pedal's own curve (`ce5::RATE_HZ`, 0.25–5.93 Hz). Mono = the pedal's mono output (the dry and one chorus). Stereo is ours (the user, 2026-11-10: the pedal's chorus-left / dry-right is lopsided): the mono pedal on each side, the right side's sweep half a cycle behind, one delay line read twice. The LFO's phase is a double. The user approved the refit on its plots (2026-11-10) |
| `Bf3Flanger` | `src/dsp/Bf3Flanger.h` | The Flanger (NAM-X's own flanger removed 2026-11-03, the user: the Boss models sound good; `flanger/type` 1/2 = Standard / Ultra; a preset's old 0 and 3 load as Standard): a Boss BF-3 fitted to captures (`captures/boss/bf-3/README.md`). **Standard** is the 2026-10-30 refit since 2026-11-10 (the focused session: with the delay standing still the whole output cancels against the pedal's to −32 to −35 dB on guitar; the first Standard, whose tone matched the wet's level but not its phase, reached −8 to −14 and was removed): dry −0.13 dB, the wet +1.45 dB through a 3-biquad tone fitted to the complex response, also on every pass round the Res loop, the loop fed from the current wet (read `interpolate(d − 1)` before the push); the sweep a triangle one-pole smoothed at 1.655 Hz to a power that grows with Depth (2.45 to 2.62), Depth blending Manual's delay toward 0.33 ms; one hard clip on the output (re an assumed −6 dBFS guitar peak). **Ultra** (rebuilt 2026-11-10): two of Standard's flangers in series, the first at d/2, the second at d, each with its own Res loop at 0.755 of Standard's gain, one clip on the output — the four evenly spaced copies October saw, the last through the tone twice. It fits October's Ultra sweeps better than three free taps and holds at every Res position (`tools/capture/bf3/ultra.py`); on guitar −23 to −26 dB with the delay standing still (the three-tap model: −11 to −13) and about −20 with the sweep moving. The knobs are plain curves over the pedal's range (2026-11-10, the user: real units; preset version 7 converts older values, `bf3::manual_ms_from_pedal`, `depth_from_pedal`, `feedback_from_pedal`): Manual (key `flanger/range`) the flanged copy's delay with Depth at 0, 0.447–14.673 ms, log; Depth 0–100 % linear in the swing (default 34 = the pedal's 12:00); Feedback = Res as the gain per pass, 0–89 %; Rate in Hz on the pedal's own curve (`bf3::RATE_HZ`, 0.055–10 Hz; `KnobWidget::set_taper`). No Mix (the pedal's balance is fixed). Stereo (`flanger/stereo`) is the pedal's two outputs, measured 2026-11-10: the same flanger on each side (a line and a loop each), the right side's sweep an eighth of a cycle ahead; a stereo input runs the mono pedal per channel with one LFO (the user). The LFO's phase is a double. Not heard yet in this state |
| `BiquadChain` | `src/dsp/BiquadChain.h` | RBJ biquad chains described as data (`FilterSection`), designed per sample rate and scaled to unity at 1 kHz: the pedal voicings' filters (`Dd8Delay.h`, `Ce5Chorus.h`) |
| `Ph3Phaser` | `src/dsp/Ph3Phaser.h` | The Phaser (`phaser/type` 1–7: 4/8/10/12 Stage, Rise, Fall, Step; the MXR Phase 90 model, 0, was removed 2026-11-03 — the user: the Boss models sound good — and a preset's old 0 loads as 4 Stage): a Boss PH-3 fitted to captures (`captures/boss/ph-3/README.md`), the Stage modes refitted 2026-11-10 to the focused session (nine sines together through the sweep: each tone's level over the cycle within 0.4–1.3 dB of the pedal's with Res off, was 2–8.4) — dry + wet through first-order all-pass stages designed at the pedal's 44.1 kHz, the sweeping ones sharing one corner: 4 Stage four of them, 8 Stage six plus two parked at 4.35 kHz, 10 Stage six plus four parked at 7.65 kHz, 12 Stage six run twice; the corner follows a triangle through a measured shape per mode (17 points), Depth only shrinks the LFO's travel about the rest point (`DEPTH_TRAVEL`), fast Rates narrow it (`FAST_FROM`, `FAST_TO`); Res a loop round the whole engine (dry inside; 12 Stage = two 6 Stage passes, a loop each, dry outside), one sample late; 8 Stage's passes one more stage parked at 8.2 kHz that the output doesn't (Res 5:00 tones 1.6 dB, 3.1 without); 4 Stage's closes within the sample (`loop_direct`, solved from the stages' instantaneous gains: the pedal shows no delay there; 3.0 dB, 4.4 with the delay) and is still not the pedal's structure (its top notch fills and the band above it sags: `captures/boss/ph-3/README.md` → 4 Stage Res); Step = 8 Stage sampled and held; Rise/Fall = a ladder of sections 1.88 octaves apart sliding one spacing per LFO cycle, faded in/out at the ends. The knobs are plain curves over the pedal's range (2026-11-11, preset version 8 converts older values, `ph3::depth_from_pedal`, `feedback_from_pedal`): Depth 0–100 % is the share of the travel (default 48 = the pedal's 12:00), Feedback the loop's gain per pass, 0–75 %, the same in every mode (the pedal's Res fully clockwise is 66–74 % by mode: `k_full`); no Mix (the pedal's is fixed), in Rise/Fall Depth sets the mix along the pedal's path (`ph3::depth_position`) (2026-11-11, the session `2026-11-11-rise`: fully up deep notches at bypass level, turned down shallower and up to 5.6 dB louder, the wet losing its top; `LADDER_DRY`, `LADDER_WET`, `LADDER_WET_TOP_HZ`; 100 % is the October fit); Stereo = the right LFO half a cycle behind. By ear "sounds real good in all modes" (user, 2026-10-29, the October model; the refit went in on its plots, the user 2026-11-10, not heard yet); Rate reaches 0 = Stop (every Phaser type). The LFO's phase is a double. **Rise and Fall are far from the pedal** (the Res session, 2026-11-11, `captures/boss/ph-3/README.md` → Rise and Fall again: 8–10 dB rms over the cycle at full Depth even with Res at its minimum, where 8 Stage is at 1.2): the pedal runs two passes in series with a loop each (loop gains about 0.25 at Res 7:00 to 0.93 at 5:00, the dry added outside the loops, the second pass's resonance ahead of the first's above 1 kHz); read from the takes (`tools/capture/ph3/cycle.py`, `baseline.py`), not modelled yet |
| `Tr2Tremolo` | `src/dsp/Tr2Tremolo.h` | The Tremolo (NAM-X's own sine tremolo and the Type knob removed 2026-11-03, the user: the Boss models sound good; `tremolo/type` is ignored): a grey-box model of a Boss TR-2 fitted to captures (`captures/boss/tr-2/README.md`) — soft clamp of an offset triangle, a fast-fall (3.5 ms) / slow-rise (9.2 ms) follower, a top level by Depth, 70 Hz low cut; Voiced by the 9 V supply capture (chosen over the battery one by A/B, 2026-10-26). Refitted 2026-11-09 with the user (the focused reamp: the gain doesn't depend on what is played; the edges session): a rail under the squared wave before Depth (with Wave up and Depth down the pedal's dip has a floor; the model dipped to silence) and a Wave top that falls with the rate (7.22 / (1 + f / 7.0 Hz)); 33 takes, median 1.4 % of full gain, worst 2.5 %. Depth and Wave (`tremolo/depth`, `tremolo/wave`) are plain curves over the pedal's range, not its knobs' positions (the user: a knob's ends are the pedal's, where a sound sits on the travel is the pot's business): Depth linear in the model's D with the top level along the pedal's path, Wave log from the least square to the most at the rate; defaults 44 % and 45 % = the pedal's 12:00. Preset version 3: older presets' and sessions' positions are converted (`tr2::depth_from_pedal`, `wave_from_pedal`, `PresetSerializer::upgrade`; the session's `session/version`). **Frozen** in this state: don't change its sound without asking |
| `RotaryProcessor` | `src/dsp/RotaryProcessor.h/cpp` | Rotary speaker (effect ID `rotary`, after the Chorus): a Boss RT-2 Rotary Ensemble (`Rt2Rotary.h`), its Modes as the Type (`rotary/type` 1–3 = Mode I/II/III; NAM-X's own Leslie-122 model from quoted figures, 0, was removed 2026-11-07 — never heard by the user — and a preset's old 0 loads as Mode I; `rotary/mix`, `rotary/width` are ignored). The knobs are the pedal's: Slow and Fast (`rotary/slowSpeed`, `rotary/fastSpeed`: 0–100 % of the knob, the horn's speed on the measured curves, Slow 7:00 = stop), Drive, Level, Mode in the main row; Balance and Rise/Fall (`rotary/riseFall`, a two-position knob like the OC-5's Mode) in the detail row; the Fast switch (`rotary/fast`) is the pedal's long-press. Stereo = its two outputs (two microphones); mono = Output A (the pedal's mono output, checked by a capture); a stereo input is summed. Not heard by the user yet |
| `Rt2Rotary` | `src/dsp/Rt2Rotary.h/cpp`, `Rt2RotaryTables.h`, `Rt2RotaryData.h` | The Rotary: a Boss RT-2 fitted to captures (`captures/boss/rt-2/README.md`) — the input's hard clip (+2.25 dB re the guitar's peak), Drive (a level-compensated tanh clipper per Mode, Mode III biased), then the crossover (a 4th-order Butterworth high-pass to the horn, low-pass to the drum: each rotor reads its own line), per rotor moving taps: the horn's direct path per microphone (its delay a V over a turn, from a table), ~28 room reflections (each d(θ) = T − S·cos 2π(θ − φ)), the drum's one path; each tap split into angle components, each through its own measured 48 kHz filter (generated data, resampled at other rates in `prepare`), plus a fixed filter per rotor on its side of the crossover; the horn's high shelf per output (BiquadChain); Balance and Level on the measured laws. Fitted on the isolated session's clean takes (2026-11-07-isolated; the follow-up's ran at Drive 5:00). The rotors' speeds and Rise/Fall inertia follow the ramp captures. `tools/capture/render_rt2.cpp` renders it offline (matches the fitted model to −64 dB at 48 kHz). Open: the Drive's clipper is softer than the pedal's (Mode III on guitar 7–17 dB short at 3–5 kHz) |
| `DelayProcessor` | `src/dsp/DelayProcessor.h/cpp` | Stereo delay (Time / R Time, each syncable). Mono in with Stereo on is the DD-8's own stereo (measured 2026-11-10): one loop, heard twice — a repeat comes on the left Time after the input and on the right R Time after it (the same repeat: same level and tone), and Feedback, the loop's filters and the clip act once per round, the round as long as the longer time. R Time = twice Time (the default: 250 / 500 ms) is the pedal: the repeats alternate sides in equal pairs and last about twice as long as in mono; equal times repeat on both sides together (the user, 2026-11-10: each knob says when its side repeats; R Time as a lag after the left was unintuitive). Stereo in: a line per channel, independent (the pedal's isn't known: fed through INPUT B alone it is a wet/dry split). The old Cross-feed blend is gone; Type (`delay/type`, append only) = a DD-8 mode (`Dd8Delay.h`, 1–5). NAM-X's own Digital delay (0, with Saturation, Modulation and Shimmer) was removed 2026-11-03 (the user: the Boss models sound good); a preset's old 0 loads as Standard |
| `Dd8Delay` | `src/dsp/Dd8Delay.h` | The Delay's DD-8 types (1–5: Standard, Analog, Tape, Warm, Mod): voicings of one engine fitted to captures of a Boss DD-8 (`captures/boss/dd-8/README.md`) — one hard clip for every mode on each repeat as it leaves the line, after the mode's tone and gain (`OUT_CEILING_DB` re `REFERENCE_DBFS` = −6 dBFS, an assumed post-amp guitar peak), the line's own limit 2 dB over the reference (`line_db`; Analog's a soft saturation), the feedback path 0.34 ms late per pass, a steady delay a whole number of samples (a moving read through `DelayLine::interpolate_cubic`), one Feedback law with a mode offset — all from the loop session of 2026-11-11 (`captures/boss/dd-8/2026-11-10-loop`, `tools/capture/dd8/loop.py`), a loop chain on every pass (Analog's resonant low-pass: every repeat darker), an out chain (Standard's 10 kHz wall, Tape's low cut, Warm's tilt) and a feedback-path chain (Analog's bass loss per pass, Tape's narrowing; chains unity at 1 kHz; Analog and Tape refitted 2026-11-10 from the October sweeps, `tools/capture/dd8/refit.py`, checked on guitar — not heard yet), the measured Feedback and Level maps, Mod's sine sweep and Tape's wow (a new random pitch offset every 0.186 s, held: `dd8::WANDER_*`, a fixed sequence). The knobs are plain curves over the pedal's range (2026-11-11, the user; preset version 4 converts older values, `dd8::level_db_from_pedal`, `feedback_pct_from_pedal`): Level (key `delay/mix`) is the first repeat re the dry in dB, −30 (Off) to +6, the default −12 at the centre, the same in every mode; Feedback is the gain per round at the loop's loudest frequency, 0–100 %, the same in every mode — 100 % holds, nothing grows (the pedal's top stretch over unity, its self-oscillation, is left out on purpose: the user doesn't want it). The card's own Low and High Cut were removed 2026-11-11 (the modes shape the repeats now; even open they cost 0.2 dB of treble a pass at 4 kHz): `delay/lowCut` and `delay/highCut` are ignored. The user: sounds very good (2026-11-03). Validated 2026-11-11 on sessions in no fit (a blind test and the same knobs in all five modes: each mode's first repeat on guitar within about 0.5 dB in tone after one common knob offset; `captures/boss/dd-8/README.md`); the user: done |
| `ReverbProcessor` | `src/dsp/ReverbProcessor.h/cpp`, `Rv6Reverb.h` | The Reverb: the Boss RV-6's Modulate, Spring, Plate, Hall, Room and Shimmer modes (`reverb/type` 3–8; the knobs are the pedal's Level, Time and Tone on 0–100 % = 7:00–5:00, preset keys `mix`, `roomSize`, `damping`; the mono pedal's A and B outputs). NAM-X's own Plate/Hall/Room tanks with their pre-delay, Width, wet cuts and Shimmer were removed 2026-11-03 (the user: the Boss models sound good); `PresetSerializer::upgrade` turns an old preset's or session's type 0–2 into the RV-6's Plate, Hall, Room. `ReverbAlgorithms.h` keeps only the all-pass the RV-6 uses |
| `DriveProcessor`, `VolumeProcessor`, `TransposeProcessor` | `src/dsp/…` | Phase 17 stages: Tube Screamer drive, volume pedal with mid-point, ±12 st transpose |
| `TubeScreamerClipper` | `src/dsp/TubeScreamerClipper.h` | The Drive's clipping stage: the TS808/TS9 op-amp + diode circuit as a wave digital filter (`external/chowdsp_wdf`, BSD-3), 4× oversampled with half-band FIRs (small latency, reported). Replaced the digital TS approximation ("Classic") 2026-10-04 — approved by ear |
| `FilterBankShifter` | `src/dsp/FilterBankShifter.h` | Transpose's shifter: complex gammatone bank (2 bands/ERB) → per-band rotation at (ratio − 1) × its spectral peak's frequency → Hohmann delay/phase-aligned resynthesis; ~20 ms at the low E, ~4 ms above; band state in 8-lane blocks so the loop vectorizes. Chosen by ear 2026-10-03 (the variants tried are listed in its header) |
| `StretchShifter` | `src/dsp/StretchShifter.h` | Octave shifter for the tails (Reverb Shimmer, Delay Shimmer — keys `reverb/shimmer`, `delay/shimmer`; the Delay's was `crystals` until 2026-10-03): Signalsmith Stretch (`external/signalsmith-stretch`, MIT) at its default 120 ms block, accurate pitch, 150 ms latency — the Delay feeds it 150 ms earlier in the line so the Delay's octave repeats land on time. Replaced the WSOLA `PitchShifter` (deleted 2026-10-03) |
| `OutputLimiter` | `src/dsp/OutputLimiter.h/cpp` | Output-stage look-ahead limiter (not an effect; registry key `limiter`) |
| `MainWindow` | `src/ui/MainWindow.h/cpp` | Window assembly, parameter registry, effect strip + DnD reorder, session state; the status bar's red middle zone is for problems worth seeing — post with `set_notice(key, text, tip)`, clear with an empty text (first user: model/device sample-rate mismatch) |
| `ParamRegistry.h` | `src/ui/` | `ParamDesc` — one entry per user-facing parameter (shared by MainWindow + PresetSerializer) |
| `PresetBar` | `src/ui/PresetBar.h/cpp` | Bar above the rack: preset name menu, ‹ ›, `*`, Save/Save As, quick slots 1–8 (owns `presets/slots`), A/B buttons; MainWindow owns the preset state (`preset_path` + baseline) |
| `PresetSerializer` | `src/ui/PresetSerializer.h/cpp` | Preset schema v9 JSON ↔ registry/engine (older files load too: `upgrade` rewrites what older builds saved — the Delay's R Time ratio, the Reverb's old types, the Equalizer's printed-scale sliders, before v3 the Tremolo's knob positions, before v4 the Delay's Feedback and Mix as DD-8 knob positions, before v5 the Chorus's Depth and Mix as CE-5 knob positions, before v6 its Low and High, before v7 the Flanger's Range, Depth and Feedback as BF-3 knob positions, before v8 the Phaser's Depth and Feedback as PH-3 knob positions, before v9 the Compressor's Release as a 63 % recovery time) |
| `SettingsDialog` | `src/ui/SettingsDialog.h/cpp` | Settings window (Settings → Configure NAM-X…, Ctrl+Shift+, — KDE's names, 2026-10-19): Audio / MIDI / Library / Tuner / Shortcuts pages, instant apply; drives the same objects as the rest of the UI (`SettingsTargets`); the Shortcuts page is built from the window's menus and `QShortcut`s (each needs a `whatsThis`) |
| `AudioStatusBar` | `src/ui/AudioStatusBar.h/cpp` | Bottom status bar: backend state, rate/buffer/latency (round trip = server I/O + `AudioEngine::processing_latency()`, from each effect's `latency_ms()` and the limiter; breakdown in the tooltip), device pickers; persists IDs, emits `device_selection_changed` |
| `LibraryIndex` | `src/ui/LibraryIndex.h/cpp` | Library scan: worker thread over the root folders, metadata cache (`AppDataLocation/library-index.json`), `QFileSystemWatcher` rescans; `LibraryEntry` carries a pre-built `summary`/`details` per file |
| `LibraryPanel` | `src/ui/LibraryPanel.h/cpp` | Local library tab: Models/IRs/Presets sections, search, favorites, recents, sort, two-line list; emits `activated(kind, path)`, owner reports back via `set_loaded_path` |
| `TempoBar` | `src/ui/TempoBar.h/cpp` | Tempo + metronome strip: BPM `NumberField`, Tap, play (Space), `BeatLeds` accent editor, meter/subdivision/sound/count-in menus, level/pan; emits `bpm_changed`; `poll()` from the meter timer |
| `NumberField` | `src/ui/NumberField.h/cpp` | The desktop's own spin box (`QDoubleSpinBox`) with a unit suffix, Shift = fine steps, applies on Enter/focus-out, click focus only, lets Space through to the metronome (tempo BPM, tuner A4 reference; custom-painted drag field until 2026-10-24) |
| `TempoSync.h` | `src/ui/` | Note-value table (index order is a preset contract — append only) + ms/Hz conversions; `MainWindow::add_tempo_sync`/`push_synced` wire the Sync switches |
| `Metronome` | `src/dsp/Metronome.h/cpp` | RT click generator mixed after the output gain and meter, before the limiter (not an effect, not metered); samples synthesized in `set_sample_rate`; settings are atomics |
| `MidiInput` | `src/midi/MidiInput.h/cpp` + `AlsaMidiInput.cpp` (Linux) / `WinMidiInput.cpp` (Windows) | Platform MIDI input; backend thread → queued `message_received(MidiMessage)`; devices by name, hot-plug, enable set in `midi/disabledDevices` |
| `MidiMapper` | `src/midi/MidiMapper.h/cpp` | Mappings (CC/note/program × absolute/relative/toggle/momentary, range) → registry knobs/toggles (registered automatically by `knob_param`/`toggle_param`) and actions; Learn; `.nammidi` files; clock → tempo. Tested by `tests/MidiMapperTest` |
| `MidiMappingsDialog` | `src/ui/MidiMappingsDialog.h/cpp` | MIDI → Mappings… window (devices, table, per-row learn, load/save/defaults) |
| `VUMeter` | `src/ui/VUMeter.h/cpp` | Vertical LED bar-graph peak meter (glowing segments, green/yellow/red zones, peak-hold LED; drawn with `LedPaint.h`, shared with `TunerDisplay`); one or two columns (the Output meter is stereo, L/R from `take_output_peak(channel)`; the Input is mono — one port); `set_peak(linear)` / `set_peaks(l, r)` on a 66 dB scale, time-based ballistics, repaints only on movement (fed at ~60 fps, paused while minimized) |
| `GainReductionMeter` | `src/ui/GainReductionMeter.h/cpp` | Compressor/Gate reduction readout in the rows' stereo slot; fed from `take_gain_reduction_db()` |
| `Log.h` | `src/dsp/` | `nam.audio` logging category — use `qCWarning(lc_audio, …)`, never `std::cerr` (invisible on Windows) |
| `KnobWidget` | `src/ui/KnobWidget.h/cpp` | `QDial` wrapper: float range, scroll step, label; `set_snap` makes it discrete, and with ≤ 32 positions it draws position dots (`Theme::detent`) instead of the sweep arc |
| `ToggleSwitch` | `src/ui/ToggleSwitch.h/cpp` | Custom-painted on/off switch |
| `Theme` | `src/ui/Theme.h/cpp` | The **desktop's own style** while following the system (Union, Breeze, Windows 11…, as Qt picks it — so `-style` / `QT_STYLE_OVERRIDE` work; branch `ui/kde-consistency`, user 2026-10-24); **Fusion** under a forced theme (native styles may ignore the palette — Union does) or where none exists (the AppImage's own Qt can't load the system's styles; GNOME). Two stylesheets: `STYLE_SHEET` for NAM-X's own pieces (rack cards, preset/tempo bars and their buttons, library tabs, accents), always; `FUSION_SHEET` (+ the tooltip sheet and the `UnionPolish` filter: menu body/shadow in right/bottom contents margins — never a top/left margin, Wayland anchors popups —, focus ring, combo/spin workarounds; and the menu bar's KDE Header colour from kdeglobals) only on Fusion, imitating Union. `QApplication::style()` is Qt's nameless stylesheet wrapper once a sheet is set: the style in use is tracked in `active_style`; per-effect accents (`tag_card(card, fx_id)`) + chrome color accessors — **all colors live here**. Modes (`ui/theme`): Follow the system (default, live), Dark / Light (= KDE Breeze Dark / Light palettes, user 2026-10-09), Custom (a theme file, `ui/customTheme`, reloaded on save). Every mode is one palette (window, text, base, button, accent, shadow, disabled text) → `from_palette` derives all tones; ours in every mode: LED colours, warning red, switch edges, effect accents (a theme file may override those). `AA_UseStyleSheetPropagationInWidgetStyles` is on, so the window's palette reaches widgets created later (Settings, MIDI Mappings) — without it they took the OS palette. Text follows the system font (no forced size; 2026-10-18): stylesheet sizes above the body are `@pt:N@` (N as drawn at 9 pt), and the rack's fixed columns and rows keep their 9 pt sizes, widened by `MainWindow::fit_to_font` (on every stylesheet/font change) to their widest real content — card names, switch columns, every compact knob's name and widest value (`KnobWidget::text_width_needed`, from its range/formatter) — plus the status bar's height. Measure widgets, never sample strings; never scale by the font ratio (that put scroll bars on a 1080p screen at 10 pt). Stylesheet rules in `STYLE_SHEET` must not match a native style's controls (`QScrollArea > QWidget > QWidget` once caught the scroll bars and made Qt draw them, with arrows). Offscreen captures don't get the desktop's style: test with `QT_STYLE_OVERRIDE`. Live style switches (`reapply`, deferred a loop turn): never leave the app without any stylesheet, even for a moment (clearing the window's sheet under a native style made Qt drop its stylesheet caches, and widgets styled before never re-registered — a freed one crashed the next `QApplication::setStyleSheet`, 2026-10-24); never `delete` widgets from inside style/polish event delivery (`deleteLater`) |
| `ThemeFile` | `src/ui/ThemeFile.h/cpp` | Theme file reader (no widgets): our JSON or a KDE `.colors`, from `<config>/themes`; strict — an unknown key/effect ID or bad colour is an error with a message (`tests/ThemeFileTest`) |
| `AppImageIntegration` | `src/ui/AppImageIntegration.h/cpp` | AppImage only (`$APPIMAGE`): add/remove the launcher, icon and MIME types under `~/.local/share` (marker key `X-NAMX-AppImage-Integration`), first-run offer from `MainWindow::offer_desktop_integration` (skipped in `--self-test-and-exit`), Settings menu entry |
| `EffectShortcuts` | `src/ui/EffectShortcuts.h/cpp` | Keyboard toggles for effects (user has Latin American layout) |
| `Constants.h` | `src/dsp/` | DSP parameter ranges and defaults for all effects |

### Naming

Code follows `CPP_GUIDELINES.md` (Phase 20, 2026-10-01): `snake_case` functions,
variables and members with no prefixes, `UPPER_CASE` constants, `PascalCase` types; no
parameter or local reuses a member's name (`new_<x>` / `current_<x>` / `<x>_per_channel`).
Settings keys, preset JSON keys and effect IDs are data and keep their spelling
(`effectOrder`, `session/presetPath`, …). `.clang-tidy` encodes the naming rules.

### Parameter registry

`MainWindow::register_parameters()` is the **single source of truth for every user-facing
parameter**: one `knob_param`/`toggle_param` line per control builds `params`
(`ParamDesc { group, key, widget, defaults }`) and wires the widget to the
engine via a lambda connect. Preset save/load are single loops over this table; Phase 3
session persistence and future MIDI mapping consume it too. **When adding an effect
parameter, register it here — never add hand-written connects, slots, or preset keys.**
`group`+`key` mirror the preset JSON schema (empty group = top-level key).
Every rack knob and switch is in presets, the Tuner's On and Mute included (user,
2026-10-04) — except the `ParamScope::GLOBAL` ones, Input, Output and the limiter (user,
2026-10-24): still registered (session, MIDI), never saved in or applied from a preset;
`--self-test-and-exit` fails if a rack control (outside the tempo bar) is
missing from the registry.

### Loading files

Every way a model/IR/preset gets loaded — library click, ‹ › arrows, `Library → Import…`
dialogs, drag-and-drop onto the window, session restore, preset references — goes through
`MainWindow::load_model_file` / `load_ir_file` / `load_preset_file`. They skip a reload of the
already-loaded path, persist `files/last*`, bump the library recents and mark the loaded
entry, and refresh the Amplifier/Cabinet hero rows (`update_hero_cards`). Don't call
`AudioEngine::load_model`/`load_ir` from the UI directly.

### Persistence

- **QSettings** (org `Insapiable` — `pichulero.cl` until 2026-10-04, migrated once by `main.cpp`; app name set in `main.cpp` — drives the config path): last model/IR/preset paths, audio device IDs, JACK port connections, window geometry + dock state (`window/state`), the library (`library/{model,ir,preset}Roots`, `favorites`, `recents`, `section`, and `modes`/`sorts` — one All/★/Recent mode and one sort per section; the old global `mode`/`sort` only seed them), and the full registry state plus `session/effectOrder` under `session/` (saved on exit + debounced 1 s after any widget change; restored on launch through the widgets). First run auto-connects `system:capture_1`/`playback_{1,2}`.
- **Presets** (8 starters in `resources/presets/`, seeded once into `<presets>/Starter`) are `.nampreset` JSON files via `QJsonDocument`, schema v9 (v3, 2026-11-09: the Tremolo's Depth and Wave are plain curves; v4: the Delay's Feedback and Level; v5 and v6, 2026-11-10: the Chorus's Depth and Level, then its Low and High Cut in Hz; v7: the Flanger's Manual in ms, Depth and Feedback; v8: the Phaser's Depth and Feedback; v9: the Compressor's Release; older files are converted on load): all registry parameters but the global ones (old files' `inputGain`/`outputGain`/`limiter` are ignored) plus `version`, `tempo` (only while a Sync switch is on; absent = the tempo is left alone), `namEnabled`, `effectOrder` (stable-ID list), embedded `namPath`/`irPath` (applied on load when the file exists; otherwise a warning, current model/IR kept); older presets may carry a `tone3000` object from the removed integration, which is ignored. v1 files (no `version`) still load. Loading applies values through the widgets, so the UI and engine can't drift.

## NAM core library

`external/NeuralAmpModelerCore/NAM/dsp.h` defines `nam::DSP`, the base class for all models. The key interface used by `NamProcessor`:

```cpp
model->Reset(sampleRate, maxBufferSize);
model->prewarm();  // run inference on silence to settle state
model->process(NAM_SAMPLE** inputs, NAM_SAMPLE** outputs, int numFrames);
```

`NAM_SAMPLE` is `float` when compiled with `-DNAM_SAMPLE_FLOAT` (set in `CMakeLists.txt`, along with `-DNAM_ENABLE_A2_FAST` for the fast-path WaveNet). Models are loaded via `nam::get_dsp(std::filesystem::path)` from `NAM/get_dsp.h`. A model `Reset` to buffer size N must never be fed more than N frames — the core only asserts, and Release strips asserts. `NamProcessor` guards this: `prepare_buffer` re-`Reset()`s live models when the max grows, and `process()` bypasses oversized blocks.

## CMake notes

- `CMAKE_AUTOMOC ON` — MOC runs automatically; add new Qt classes to `GUI_SOURCES` in `CMakeLists.txt`.
- Shared code is compiled once (2026-10-04): `nam_core` (the NAM core, warnings off) and `namx_dsp` (every `src/dsp/*.cpp` in `GUI_SOURCES` except AudioEngine and the backends) are OBJECT libraries; the app, `NamProcessorTest`, `DspGoldenTest`, `namx-bench` and `namx-quality` link **both** (object files only reach direct linkers). Optimization/SIMD/NAM defines live on the `namx_build_options` interface target, so tests and benches run the code exactly as the app compiles it. A new `src/dsp` .cpp goes into `GUI_SOURCES` and lands in `namx_dsp` automatically.
- Backend selection is in `CMakeLists.txt`: `WasapiBackend.cpp` + `AsioBackend.cpp` (and the `asio_sdk` object library, warnings off, without `namx_build_options` — its `WIN32_LEAN_AND_MEAN` drops the COM headers the SDK needs) on WIN32, `JackBackend.cpp` otherwise. On Windows the target is `WIN32_EXECUTABLE` (no console — `std::cerr` output is invisible there).
- The clang language server shows false-positive errors for Qt types because it doesn't see the CMake include paths. Ignore these; the actual compiler succeeds.
- `stdc++fs` is linked explicitly on Linux for `std::filesystem`.
