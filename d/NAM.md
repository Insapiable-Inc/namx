# The D NAM port (namx.nam)

NeuralAmpModelerCore reimplemented in D, without Eigen, started 2026-11-04. The D engine's
amplifier plays these models; the C++ core is kept only as the parity reference.

The C++ core's full specification (file format, version rules, every layer's math and weight
order, A2's options and fast path, numerics, pitfalls) is in [docs/nam-core-spec.md](docs/nam-core-spec.md),
with file:line references into `external/NeuralAmpModelerCore`.

## What it plays

| Architecture | Status |
|---|---|
| WaveNet A1 (any stacks, channel counts, kernel sizes, dilations) | done |
| WaveNet, TONE3000's A2 shape (per-layer kernel sizes and activations, `head` object with its own kernel) | done |
| SlimmableContainer (TONE3000's A2 download: Lite + Full in one file) | plays the largest submodel, as the C++ does without a size control |
| Linear | done, direct form only (the C++ uses a partitioned FFT above 1024 taps: same result, faster) |
| A model at another rate than the engine's | resampled (nam/resampler.d, the C++'s Lanczos container ported) |
| LSTM, ConvNet, Sequential | not ported (refused with a message) |
| A2 options: FiLM, gating/blending, groups, bottleneck ≠ channels, head 1×1, `condition_dsp`, post-stack head, SlimmableWavenet | not ported (refused) — no model in use needs them |

The user's library (`~/NAM`, 224 models, 2026-11-04): 139 A1 standard (16/8), 49 A2 containers
(every one exactly the A2 fast-path shape), 26 A1 5×10 channels kernel 6, 6 A1 lite 12/6, 2 A1
8×4 (kernels 7, 19), 2 A1 32/8. No LSTM, Linear, ConvNet or exotic A2. All 224 play.

## Layout

- `nam/file.d` — the `.nam` envelope, versions 0.5.0–0.7.x, weights parsed to double then
  float (as nlohmann), `sample_rate` (48 kHz when absent), loudness.
- `nam/layers.d` — `@weights` fields loaded in declaration order (a layer struct is the file's
  layout); Dense, Convolution (tap 0 is the oldest), History; the kernels: `byWidth` turns a
  run-time output width into a compile-time one (`compiledWidths`), `Sums` keeps a frame's sums
  as forced-inline local partial sums.
- `nam/activation.d` — NAM's fast tanh is `Tanh` (NAM-X enables it in the C++), LeakyReLU, …;
  the kind a template argument.
- `nam/wavenet.d` — config reading, stacks, a layer fused frame by frame for its width and
  activation; `head_scale` is the last weight, not the JSON value.
- `nam/linear.d`, `nam/resampler.d` (`playing(model, engineRate)`), `nam/model.d` (`Model`,
  `read`, `create`, the architecture list, the container).

## Parity (tests/nam_parity.d)

Renders a deterministic signal in uneven blocks through D and the C++ core (the NAM bridge), at
the model's own rate and at 44.1 kHz; compares relative to the output's peak; fails on any
non-finite sample. Tolerance 5e-4.

- Bit-exactness is impossible wherever the C++ does an Eigen matrix product (its summation order
  and FMA). The differences are rounding: the most sensitive model in the library (a high-gain
  GP1000 into a GPDist) moves 7.3e-5 when only the D port's own summation order is reversed.
- Results: example models within 4e-5 (A2 7e-7); the library median 6.5e-6, worst 1.3–1.7e-4
  (that GPDist model), at 48 and 44.1 kHz, DMD and LDC. In 16-bit terms the worst model's RMS
  difference is 0.05 LSB (−116 dBFS).

Run: `test-all.sh` runs the NAM unit tests and parity (example models). On a whole library:

    dmd -O -inline -Id/source -of=build-d/nam/parity d/tests/nam_parity.d \
        d/source/namx/nam/*.d d/source/namx/interop/nam.d \
        -L-Lbuild-d -L-lnamx_nam -L-rpath=$PWD/build-d
    find ~/NAM -name '*.nam' -print0 | xargs -0 build-d/nam/parity [--rate 44100]

## Speed (tests/nam_bench.d, `tests/nam-bench.sh`, LDC -O3 -mcpu=native)

**Correction (2026-11-05):** the first measurements (D at 0.6–0.9× the C++'s time) compared
against the NAM bridge's C++ core, which CMake built `-O3` without `-march`: Eigen with SSE2,
4-wide, against D's 8-wide AVX2. Against the core built as the app builds it (`-march=native`),
D takes **1.57×** the C++'s time on A1 standard and **1.62×** on A2 (blocks of 128); letting LDC
fuse into FMA (`-fp-contract=fast`) gives 1.87× and 1.42×. The bridge now builds the core with
the app's flags (NAMX_D_NATIVE_OPT, on by default), so nam_bench compares like with like.

What the D kernels do so far: the width as a template argument (unrolled, vectorized loops),
sums in local arrays (no aliasing → registers), several independent partial-sum chains for widths
≤ 8, forced inlining of `Sums`, sums started from the bias, fixed-size residual loops. What
Eigen still does better: register tiling — several frames per weight load (a GEMM), where the D
kernel reloads every weight column for every frame. DMD builds are ~3× slower: use LDC.

## Next

1. Speed: a multi-frame kernel (several frames per weight load, as Eigen's GEMM tiles) to close
   the 1.6× gap; see the effects' numbers in the D engine benchmark too.
2. Build the D engine with LDC (CMake builds `libnamx_d.a` with DMD; nothing links it yet).
3. Optional: the slimmable size control (Full/Lite choice), LSTM/ConvNet/A2 options when a model
   needs them, Linear's FFT form for long impulse responses.
4. The C++ bridge (`native/nam_bridge.*`, `interop/nam.d`) stays as the parity reference; once
   trusted, it could leave the build (and with it the last C++ besides the Drive's WDF and the
   audio backends).
