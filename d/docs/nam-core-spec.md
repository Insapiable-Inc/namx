# NAM core: a specification for a D reimplementation (no Eigen)

Source: `external/NeuralAmpModelerCore` at fork commit `7091b53` (upstream 0.6.0, `NAM/version.h:9-15`).
Paths are relative to that directory unless they start with `src/` / `CMakeLists.txt` (NAM-X) or
`Dependencies/eigen/...` (Eigen 5.0.1, commit `bc3b39870`). `file:N` / `file:N-M` are line numbers at that commit.
`Dependencies/` is out of scope except where Eigen or nlohmann decide the numbers.

Notation: every activation matrix is **channels × frames, column-major** (`M[c, t]`, column `t` is one
sample across all channels; the memory index is `t*rows + c`). `W[o, i]` is out × in. "fma(a,b,c)" is a
correctly rounded `a*b+c` (C `fmaf`). Every number is `float` (binary32) unless marked double.

---

## 0. What NAM-X actually compiles and runs

| Item | Value | Where |
|---|---|---|
| `NAM_SAMPLE` | `float` (`-DNAM_SAMPLE_FLOAT`) | `CMakeLists.txt:233`, `NAM/dsp.h:19-23` |
| A2 fast path | ON (`-DNAM_ENABLE_A2_FAST`) | `CMakeLists.txt:233`; the core's own CMake also defaults it ON (`CMakeLists.txt:58-60` of the core) |
| `NAM_USE_INLINE_GEMM` | **not defined**, so every `#ifdef NAM_USE_INLINE_GEMM` block is dead code and the `#else` Eigen code runs | grep: nothing defines it |
| `NAM_A2_RING_MODE` | 1 (default; storage layout only, no effect on numbers) | `NAM/wavenet/a2_fast.cpp:7-9` |
| `NAM_DEFAULT_MAX_BUFFER_SIZE` | 4096 | `NAM/dsp.h:26-28` |
| C++ mode | `-std=c++23`, extensions off | `CMakeLists.txt:4-6` |
| Opt / ISA | Release `-O3` + `-march=native` (default `NAM_NATIVE_OPT=ON`) or `-mavx2 -mfma` (CI) | `CMakeLists.txt:205-231` |
| Compiler / CPU here | GCC 16.2.1; i9-12900K: AVX2 + FMA, **no AVX-512**, so an Eigen float packet = 8 lanes (`Packet8f`) | `/proc/cpuinfo` |
| FP contraction | GCC's C++ default is `-ffp-contract=fast` even in ISO mode, so `a*b+c` becomes FMA | checked: a 2-line TU compiled with `-std=c++23 -O3 -mavx2 -mfma` produces 4 `vfmadd` |
| Fast tanh | **enabled globally** before any model loads: `nam::activations::Activation::enable_fast_tanh()` | `src/dsp/AudioEngine.cpp:19` |
| Host use | `nam::get_dsp(path, parsed)` for L, `get_dsp(parsed)` for R (two independent instances), then `Reset(model_rate, model_frames)` (prewarm happens inside Reset), then `process()` | `src/dsp/NamProcessor.cpp:49-56, 90-91, 241-244` |

### How far parity can go

1. **Bit-exact is achievable** when the C++ is plain scalar or element-wise code and the D side reproduces
   (a) the operation order below, (b) GCC's FMA contraction at the same sites (call `fmaf`, see §5.2), and
   (c) glibc's `expf`/`tanhf` (call the C functions, not Phobos). This covers the activations, the LSTM
   element-wise update, the **A2 fast path for Channels = 3 (A2-Lite)**, the A2 fast head, and the
   residual/skip/bias adds.
2. **Not practically bit-exact** wherever the C++ calls an Eigen matrix product: generic `Conv1D`/`Conv1x1`
   (every WaveNet/ConvNet that is not A2-shaped), the A2 fast path for Channels = 8, the Linear `dot`, and the
   Linear FFT (Eigen's kissfft). Eigen's GEMM summation order depends on the row count modulo 24/16/8/4, on the
   column count modulo 4, on depth ≥ 8, and on `K+M+N < 20` (see §5.1), so **the C++ itself is not
   bit-identical across block sizes**. Upstream compares the A2 fast path to the generic one at 5e-5
   absolute (`tools/test/test_a2_fast.cpp:296-298`). Specify the expression-level order (given below) and
   compare these paths with a tolerance.

---

## 1. The `.nam` file format and loading

### 1.1 Envelope (`NAM/nam_file.cpp:9-40`, `NAM/get_dsp.cpp:133-157, 171-204, 298-304`)

```jsonc
{
  "version": "0.5.4",          // string, required
  "architecture": "WaveNet",   // string, required; exact, case-sensitive registry key
  "config": { ... },           // required; architecture-specific
  "weights": [ ... ],          // required (presence only); flat array of numbers → std::vector<float>
  "sample_rate": 48000,        // optional, TOP LEVEL (not in metadata); absent → -1.0
  "metadata": { ... }          // optional; absent → JSON null
}
```

* `validate_nam_file` (`nam_file.cpp:9-40`) checks only that the file exists, parses, has an object root and the
  four keys `version`, `architecture`, `config`, `weights`. Errors are `NamFileValidationError`.
* `populate_dsp_data` (`get_dsp.cpp:144-157`): `version` and `architecture` via `get<std::string>()` (a non-string
  throws), `config` copied verbatim, `metadata = value("metadata", null)`, `weights` converted to
  `std::vector<float>` (`GetWeights`, `get_dsp.cpp:133-142`), `expected_sample_rate =
  get_sample_rate_from_nam_file` (`get_dsp.cpp:298-304`): `j["sample_rate"]` as double if the key exists, else
  `-1.0` (`NAM_UNKNOWN_EXPECTED_SAMPLE_RATE`, `dsp.h:31`). An explicit `"sample_rate": null` throws on conversion.
* **Number conversion (parity-relevant).** nlohmann json 3.12 parses a JSON float with `std::strtod` into a
  **double** (`Dependencies/nlohmann/json.hpp:7941-7944, 8311`); integers are kept as int64/uint64. `get<float>()`
  is `static_cast<float>(double)`. The D loader must therefore parse each weight and each float config value
  (`head_scale`, `negative_slope`, `min_val`, …) to a correctly rounded double, **then** round to float. Parsing
  directly to float can differ in rare double-rounding cases. Exporters write values like
  `0.009999999776482582`, i.e. floats printed as 17-digit doubles.
* nlohmann swaps `.` for the current locale's decimal point before calling `strtod`, so `.` always parses. The D
  parser should accept `.` only.

### 1.2 `version` handling (`NAM/get_dsp.cpp:21-42, 59-131`, `NAM/get_dsp.h:66-67`)

`LATEST_FULLY_SUPPORTED_NAM_FILE_VERSION = "0.7.0"`, `EARLIEST_SUPPORTED_NAM_FILE_VERSION = "0.5.0"`.
`CoreVersionSupportChecker::support`:

| Input | Result | Effect (`verify_config_version`, `get_dsp.cpp:116-131`) |
|---|---|---|
| does not match `^\d+\.\d+\.\d+$` | NO | throw `runtime_error("Model config is an unsupported version …")` |
| `< 0.5.0` | NO | throw |
| `major > 0` **or** `minor > 7` (each compared on its own) | NO | throw |
| `0.7.p` with `p > 0` | PARTIAL | message on stderr, load continues |
| `0.5.0 … 0.7.0` | YES | — |

* Extra checkers can be registered (`register_version_support_checker`, `get_dsp.cpp:95-101`); the best answer
  wins (`is_version_supported`, `get_dsp.cpp:103-114`).
* The version is checked twice, in `populate_dsp_data` (`:146`) and in `get_dsp_with_current_prewarm_default`
  (`:261`). Nested models (condition DSP, container submodels, Sequential children) are checked too, because
  they go through `get_dsp(json)`.
* **No code path branches on the version.** What differs between 0.5.x, 0.6 and 0.7 is only which config keys
  appear:
  * `docs/nam_file_version.rst:24-35`: core 0.4.0 fully supports file version 0.6.0; core 0.4.1 supports 0.7.0.
  * 0.5.x WaveNet files use the legacy keys `kernel_size` (int), `activation` (string), `gated` (bool),
    `head_size` + `head_bias`.
  * 0.6.0 (examples `wavenet_condition_dsp.nam`, `wavenet_a2_feature_test.nam`) adds `condition_dsp`,
    `bottleneck`, `gating_mode`, `secondary_activation`, object/array activations, `groups_input`,
    `groups_input_mixin`, `layer1x1`, `head1x1`, the eight `*_film` keys, and Linear's multi-channel layout
    (`docs/linear.rst:10-16`; that change is not version-gated in code).
  * 0.7.0 (examples `A2.nam`, `slimmable_*.nam`) adds the `SlimmableContainer` architecture, the per-array
    `slimmable` object, the per-array `head` object (`out_channels`, `kernel_size`, `bias`, optional
    `head_dilation`), and `kernel_sizes` arrays.
  * `Sequential` introduces no new version (`docs/nam_file_version.rst:37-64`).

### 1.3 Metadata (`NAM/get_dsp.cpp:232-240, 263-278`; `NAM/dsp.h:213-243`; `NAM/dsp.cpp:158-199`)

* Read only when `metadata` is not null. For each of `"loudness"`, `"input_level_dbu"` and `"output_level_dbu"`:
  if the key is present and not null, `get<double>()` (a non-number throws).
* After construction, `apply_metadata` calls `SetLoudness(double)` (stored as double),
  `SetInputLevel(double)` and `SetOutputLevel(double)`. The two levels are stored in a **`float`** member
  (`dsp.h:235-242`), so `GetInputLevel()` returns `(double)(float)value`.
* The core **never applies** these to audio. Loudness normalization is the host's job (NAM-X:
  `src/dsp/NamProcessor.cpp:126`). `GetLoudness()` throws when there is no loudness (`dsp.cpp:121-128`).
* Every other metadata key (`date`, `gain`, `gear_*`, `name`, `training`, …) is ignored.

### 1.4 `weights`

* There is one flat float array per model. Constructors consume it front to back through
  `nam::weights_iterator` (`NAM/weights.h:14-61`): `*it` throws past the end, `it++` advances, and
  `expect_end(name)` throws unless the whole array was consumed.
* End checks: ConvNet `convnet.cpp:197`, LSTM up front (`lstm.cpp:75-98`) plus `:132`, WaveNet `model.cpp:674`,
  Linear (an exact count check, `linear.cpp:131-133`), A2 fast (`a2_fast.cpp:215-219, 278-283`).
* Wrappers: SlimmableContainer ignores its top-level weights (`container.cpp:148`). Sequential requires them to
  be empty (`sequential.cpp:277-278`).
* Per-architecture consumption order is in §4. The weight-count formulas in §4 were checked against **every**
  example model (14 models and submodels, all exact).

### 1.5 Dispatch: `get_dsp.cpp`, `model_config.h`, `registry.h`

* `ConfigParserRegistry` (`model_config.h:54-93`) is a singleton map from architecture string to
  `parser(config_json, expected_sample_rate) → ModelConfig`; `ModelConfig::create(weights, sampleRate)` builds
  the DSP.
* Static registrations: `"Linear"` `linear.cpp:548`, `"ConvNet"` `convnet.cpp:359`, `"LSTM"` `lstm.cpp:235`,
  `"WaveNet"` `wavenet/model.cpp:1323`, `"SlimmableContainer"` `container.cpp:180`, `"Sequential"`
  `sequential.cpp:292`. Registering a name twice throws (`model_config.h:67-74`); an unknown name throws
  (`:81-89`).
* `registry.h:28-67` (`FactoryConfig`, `factory::Helper`) only adapts legacy factory functions into the same
  registry.
* **WaveNet parser chain** (`wavenet/model.cpp:1304-1318`):
  1. If `config_is_slimmable_wavenet(config)` (`:1282-1300`: some `layers[i].slimmable` is an object whose
     `method == "slice_channels_uniform"`; any other non-empty method throws), build a SlimmableWavenet (§4.7).
  2. Else, with `NAM_ENABLE_A2_FAST`, if `a2_fast::is_a2_shape(config)` (§4.6), build an A2FastModel.
  3. Else build the generic WaveNet (`parse_config_json`, §4.4).
* **Load path** (`get_dsp.cpp:171-204, 259-296`):
  1. Extension `.wav` (case-insensitive) → Linear built from the WAV (§1.6). Anything else → validate, then
     populate.
  2. The `dspData` is copied, then `get_dsp(dspData&)`.
  3. Verify the version, then extract the metadata.
  4. `registry.parse(architecture, config, expected_sample_rate)`, then
     `create(weights, expected_sample_rate)` (the training rate, **not** the host rate), then `apply_metadata`.
* **`get_dsp` neither Resets nor prewarms.** `DspLoadOptions::prewarm` (`get_dsp.h:70-78`) only sets the
  thread-local default for the instance's prewarm-on-Reset flag during construction
  (`ScopedPrewarmOnResetDefault`, `dsp.cpp:20, 44-57`) and restores the caller's default afterwards
  (`get_dsp.cpp:291-295`).

### 1.6 WAV → Linear (`NAM/get_dsp.cpp:177-190`, `NAM/wav.cpp:31-155`)

* Accepted: mono or stereo RIFF/WAVE, PCM 16/24/32 or IEEE float32, including WAVE_FORMAT_EXTENSIBLE.
  Everything is strictly bounds-checked.
* PCM value = `(float)(signed / 2^(bits-1))`, computed in double (`wav.cpp:148-150`). A float32 sample must be
  finite.
* Channel-major storage: all of channel 0, then channel 1 (`:134`).
* Resulting config: `{receptive_field: n/out_channels, bias: false, in_channels: 1, out_channels: channels}`,
  version = "0.7.0", metadata = null, expected rate = the WAV's rate.

---

## 2. The DSP base class (`NAM/dsp.h:71-243`, `NAM/dsp.cpp:55-199`)

* **Constructor** `DSP(in, out, expected_sr)`: in and out must be > 0 (`dsp.cpp:61-64`). The prewarm-on-Reset
  flag is copied from the thread-local default (true unless overridden).
* **`process(NAM_SAMPLE** in, NAM_SAMPLE** out, int n)`**: `in[ch][frame]`, planar. The base implementation
  copies `min(in, out)` channels and zeroes the rest (`dsp.cpp:103-119`). No gain is applied anywhere in the
  core.
* **`Reset(sampleRate, maxBufferSize)`** (`dsp.cpp:130-140`):
  1. Stores `mExternalSampleRate`; nothing in WaveNet, LSTM or ConvNet uses it.
  2. Calls the **virtual** `SetMaxBufferSize(maxBufferSize)`, which is what (re)allocates and **zeroes
     convolution histories**.
  3. If `GetPrewarmOnReset()`, calls `prewarm()`.

  Only Linear adapts to the host rate (§4.1). Others run at whatever rate they are fed (NAM-X resamples
  outside the core).
* **`prewarm()`** (`dsp.cpp:67-101`):
  * If `mMaxBufferSize == 0`, call `SetMaxBufferSize(4096)`.
  * `P = GetPrewarmSamples()`; if `P == 0`, return.
  * `B = max(mMaxBufferSize, 1)`. Feed blocks of **B zeros** to `process()` while `processed < P`.
  * **The total fed is `ceil(P/B)*B`, not P.** That matters for LSTM (§4.3), whose state never converges
    exactly.
  * Outputs are discarded.
* `GetPrewarmSamples()` defaults to 0 (`dsp.h:165`).
* `ResetAndPrewarm` (`dsp.cpp:142-146`) is Reset with the flag forced true.
* `SetPrewarmOnReset` is virtual; WaveNet, Container, Sequential and SlimmableWavenet forward it to their
  children.
* **No latency API.** Every model is causal with zero algorithmic latency; the Linear FFT path is zero-latency
  too.
* **The buffer contract.** Callers must Reset with `maxBufferSize ≥` every later `n`.
  * WaveNet only asserts this (`model.cpp:816`; Release strips asserts, so a bigger block corrupts memory).
  * A2 fast silently calls `SetMaxBufferSize(n)`, which **wipes the state** (`a2_fast.cpp:735-736`).
  * Sequential throws (`sequential.cpp:186-187`).
  * LSTM and ConvNet allocate as needed.
* `SupportsArbitrarySampleRate()` is true only for a Linear with a finite, positive training rate
  (`linear.cpp:151-155`).

### 2.1 `Buffer` (deprecated base of Linear and ConvNet) (`dsp.h:251-277`, `dsp.cpp:203-305`)

* Per input channel it keeps a float history `_input_buffers[ch]` and a write offset `_input_buffer_offset`
  (initially `_receptive_field`).
* `_update_buffers_(in, n)`:
  1. If the history is shorter than `RF + 32*n`, grow it to the next power of two **and zero it** (`:242-254`).
  2. If `offset + n > size`, rewind: copy the last RF samples to `[0, RF)` and set offset = RF (`:277-295`).
  3. Write `(float)in[ch][j]` at `offset + j`.
* `_advance_input_buffer_(n)`: `offset += n`.
* Semantics: `x[t - m]` is readable for `m < RF`, and zero before the first write.

### 2.2 `RingBuffer` (`NAM/ring_buffer.h`, `NAM/ring_buffer.cpp:83-185`), the history behind every Conv1D

* Storage is `channels × (2*max_lookback + max_buffer)`, **zeroed on `Reset`**, with `write_pos = max_lookback`.
* `Write(X, n)`: if `write_pos + n > cols`, rewind (copy the `max_lookback` columns before `write_pos` to the
  front, `write_pos = max_lookback`), then copy X into columns `[write_pos, write_pos + n)`. Write does **not**
  advance.
* `Read(n, lookback)` returns columns `[write_pos - lookback, +n)`. `Advance(n)` moves `write_pos += n`.
* `FillWithSample(v)` sets **every** column to v and resets `write_pos` (used by the prewarm cache).
* For a reimplementation, only these semantics matter: after `Write`, column `write_pos + t` is the block's
  frame `t`, and `Read(n, L)` yields the inputs at `t - L`. Any ring layout is fine.

---

## 3. Building blocks

### 3.1 Activations (`NAM/activations.h`, `NAM/activations.cpp`)

**Names** (case-sensitive, `activations.cpp:64-76`): `Tanh`, `Hardtanh`, `Fasttanh`, `ReLU`, `LeakyReLU`,
`PReLU`, `Sigmoid`, `SiLU`, `Hardswish`, `LeakyHardtanh` (or `LeakyHardTanh`), `Softsign`. JSON forms:

* a string (no parameters), or
* an object `{"type": …, …}`:
  * PReLU takes `negative_slope` (single) or else `negative_slopes` (per-channel); with neither it is 0.01.
  * LeakyReLU takes `negative_slope` (default 0.01f).
  * LeakyHardtanh takes `min_val=-1`, `max_val=1`, `min_slope=0.01`, `max_slope=0.01` (all float).

(`ActivationConfig::from_json`, `:59-130`.) Anything else throws.

**Lookup happens at model-construction time** (`get_activation(ActivationConfig)`, `:132-166`). `Tanh`
returns whatever `_activations["Tanh"]` holds *then*: `enable_fast_tanh()` (`:168-177`) swaps that entry for
FastTanh. So in NAM-X **every `Tanh` layer is `fast_tanh`**. A `Fasttanh` type is always fast. `Sigmoid`, `SiLU`
and the rest are never replaced, except by the LUT option (`enable_lut`, `:189-212`; not used by NAM-X).

Exact scalar definitions (`activations.h:59-133`); `x` is float:

```
relu(x)          = x > 0 ? x : 0                       // -0 → 0 (+0)
sigmoid(x)       = 1.0f / (1.0f + expf(-x))           // glibc expf
hard_tanh(x)     = t = (x < -1 ? -1 : x); t > 1 ? 1 : t
leaky_hardtanh(x,lo,hi,sl,sh) = x<lo ? (x-lo)*sl+lo : x>hi ? (x-hi)*sh+hi : x
leaky_relu(x,s)  = x > 0 ? x : s*x                     // -0 → s*(-0) = -0
swish/SiLU(x)    = x * sigmoid(x)
hardswish(x)     = t = x+3; c = t<0?0:(t>6?6:t); (x*c) * (1.0f/6.0f)   // left to right; 1/6 is the float constant 0.16666667f
softsign(x)      = x / (1.0f + fabsf(x))
Tanh (exact)     = std::tanh(float) → glibc tanhf
fast_tanh(x)     = x*(2.45550750702956f + 2.45550750702956f*ax + (0.893229853513558f + 0.821226666969744f*ax)*x2)
                   / (2.44506634652299f + (2.44506634652299f + x2)*fabsf(x + 0.814642734961073f*x*ax))
                   with ax = fabsf(x), x2 = x*x
fast_sigmoid(x)  = 0.5f * (fast_tanh(x*0.5f) + 1.0f)    // used only by LSTM
```

**`fast_tanh` exactly as GCC compiles it in NAM-X** (asm checked, scalar and the AVX2 loop alike;
constants are the float roundings of the literals):

```
x2  = x*x;  ax = |x|
P   = fma(0.821226666969744f, ax, 0.893229853513558f)
Q   = fma(2.45550750702956f,  ax, 2.45550750702956f)
num = x * fma(P, x2, Q)
R   = fma(ax, x*0.814642734961073f, x)        // (0.8146f*x) is a separate multiply, then fused with ax
den = fma(2.44506634652299f + x2, |R|, 2.44506634652299f)
y   = num / den
```

`fast_sigmoid` compiles as `0.5f * (fast_tanh(0.5f*x) + 1.0f)` with no fusion: the add happens first, then the
multiply.

**Applying an activation to a matrix** (`activations.h:143-158`): the flat loop over `data[0 .. rows*cols)`.
PReLU differs:

* the flat form uses slope `pos % nslopes` (`:282-298`), so the channel index is correct only when
  nslopes == rows;
* the `apply(MatrixXf&)` overload (`:300-324`) is used by the gating activations on a `B×1` column buffer and
  gives per-row slopes.

The singletons `LeakyReLU(0.01)` and `PReLU(0.01)` serve parameterless strings (`activations.cpp:8-9`).

**LUT** (`FastLUTActivation`, `activations.h:371-422`): clamp, `f_idx = (x-min)*inv_step`, linear
interpolation. Opt-in only.

### 3.2 `Conv1x1`: a per-frame dense layer (`NAM/dsp.h:285-352`, `NAM/dsp.cpp:311-436, 770-773, 832-834`)

```
Conv1x1(in, out, bias, groups=1):  in%groups==0, out%groups==0 else throw
  depthwise = (groups == in && in == out)
  depthwise: dw[in] ; else W[out×in] zero-initialised (block-diagonal when groups>1)
  b[out] if bias
set_weights_(it):                                 // dsp.cpp:363-398
  if depthwise: for c in 0..in-1:            dw[c] = *it++
  else: for g in 0..G-1: for i in 0..out/G-1: for j in 0..in/G-1:
                                                  W[g*out/G + i, g*in/G + j] = *it++
  if bias: for i in 0..out-1:                     b[i] = *it++
count = (depthwise ? in : out*in/G) + (bias ? out : 0)
process_(X (in×N), N):                            // writes the internal out×maxBuffer buffer, leftCols(N)
  depthwise: Y[c,t] = dw[c] * X[c,t]
  else:      Y = W · X                            // ONE Eigen product (§5.1); grouped convs include the zeros
  if bias:   Y[:,t] = Y[:,t] + b                  // separate pass: one rounding per element
```

Zero weights in a grouped matrix add exact `+0` terms, so skipping them is equivalent (up to the sign of zero),
provided the non-zero terms keep their order.

### 3.3 `Conv1D`: a dilated causal convolution (`NAM/conv1d.h`, `NAM/conv1d.cpp:11-149, 163-183, 260-270, 666-683, 768-775`)

```
Conv1D(in, out, K, bias, dilation d, groups=1):   same divisibility + depthwise rule as Conv1x1
  depthwise: dw_k[in] for k<K ;  else W_k[out×in] for k<K (block-diagonal)
set_weights_(it):                                 // conv1d.cpp:11-56  (PyTorch weight[o, i, k] flattened)
  if depthwise: for c<in: for k<K:                dw_k[c] = *it++
  else: for g<G: for i<out/G: for j<in/G: for k<K:
                                                  W_k[g*out/G+i, g*in/G+j] = *it++
  for i<out (if bias):                            b[i] = *it++
count = (depthwise ? in*K : out*in*K/G) + (bias ? out : 0)
SetMaxBufferSize(M): history lookback = (K-1)*d, ring zeroed (conv1d.cpp:128-149)
Process(X (in×N), N):                             // conv1d.cpp:163-775 (Eigen paths)
  ring.Write(X, N)
  Y[:, 0..N) = 0
  for k = 0 .. K-1:                               // k = 0 is the OLDEST tap
     L = d*(K-1-k)
     Y += W_k · Xhist(t - L)                      // depthwise: Y[c,t] += dw_k[c] * Xhist[c, t-L]
  if bias: Y[:,t] += b                            // after all taps
  ring.Advance(N)
```

Mathematically, `y[o,t] = b[o] + Σ_{k=0}^{K-1} Σ_j W_k[o,j] · x[j, t - d(K-1-k)]`, with `x = 0` before the
history starts (or the prewarm state).

* Floating-point order: per tap, Eigen computes the inner product `T_k = Σ_j …` from 0 in its kernel order
  (§5.1), and the GEMM adds it with one rounding: `Y = Y + T_k`. Taps are added oldest first, starting from 0,
  and the bias goes last.
* The `offset` arithmetic `d*(k+1-(long)K)` mixes `size_t` and `long`, but wraps to the right negative value on
  64-bit.
* **Prewarm cache** (`conv1d.cpp:151-161`): `CacheStateAsPrewarmed` stores the last written input column, and
  `PrewarmFromCache` fills the whole ring with it.
* `process_` (`conv1d.cpp:777-815`) is a legacy entry point that no current model calls.

### 3.4 FiLM (`NAM/film.h:21-211`, Eigen path `:178-190`)

```
FiLM(cond_dim, dim, shift, groups):  inner Conv1x1(cond_dim → (shift?2:1)*dim, bias=TRUE, groups)
set_weights_(it): that Conv1x1's weights (§3.2)
count = Conv1x1(cond → R=(shift?2:1)*dim, bias, groups) count = (groups==cond==R ? R : R*cond/groups) + R
Process(X (dim×N), C (cond×N), N):
  S = Conv1x1(C)                     // (shift?2:1)*dim rows; rows [0,dim) = scale, [dim,2dim) = shift
  shift:    out = X .* S[0:dim] + S[dim:2dim]      // GCC fuses this: out = fma(X, scale, shift) (FMA present in FiLM::Process asm)
  no shift: out = X .* S[0:dim]
Process_(X, C, N): Process(X, C, N) then X[:,0:N) = out   (in place)
```

The groups apply to the **stacked** scale+shift rows as plain row indices. Example: with dim=4, shift, groups=2,
group 0 produces rows 0-3 (all scale) and group 1 rows 4-7 (all shift).

### 3.5 Gated and blended activations (`NAM/gating_activations.h:26-247`, Eigen paths `:99-113`, `:208-227`)

Input: `2B × N`. Rows `[0,B)` are the "input" half and rows `[B,2B)` the "gate/blend" half. The output is
written **in place into rows `[0,B)` of the same matrix**, one frame (column) at a time:

```
GATED (per column t):    a = act1(z[0:B, t])  ; g = act2(z[B:2B, t]) ; z[0:B, t] = a .* g
BLENDED (per column t):  pre = z[0:B,t] ; a = act1(z[0:B,t]) ; α = act2(z[B:2B,t])
                         z[0:B,t] = α .* a + (1 - α) .* pre     // order: (α*a) + ((1-α)*pre); contraction unverified
```

`act1` and `act2` are applied through `apply(MatrixXf&)` on a `B×1` buffer, so PReLU gets per-row slopes.

---

## 4. Architectures

### 4.1 Linear (`NAM/linear.h`, `NAM/linear.cpp`)

**Config** (`linear.cpp:519-529`): `receptive_field` (int, required), `bias` (bool, required),
`in_channels=1`, `out_channels=1`, `implementation="auto"` (`auto`; `direct` (also `legacy`, `old`); `fft`
(also `partitioned_fft`, `partitioned-fft`); case-insensitive, `:477-490`). `in == out`, `in == 1` or
`out == 1` are allowed; anything else throws (`:127-128`).

**Weights** (`linear.cpp:129-145`; `docs/linear.rst:31-55`):

* `kernels = (in==out) ? 1 : max(in,out)` impulse responses, each `RF` taps **in causal order**: `h[0]` applies
  to the current sample.
* Then the biases: `(in==out) ? 1` (one shared) `: out`.
* The count must equal `RF*kernels + (bias ? biases : 0)` exactly.

**Forward, direct** (`:320-346`):

* `paths = max(in, out)`; `ic = (in==1) ? 0 : p`, `oc = (out==1) ? 0 : p`; kernel `p`, or 0 when shared.
* `y[oc][n] = bias[oc]`, then for each path in order: `y[oc][n] += Σ_{m=0}^{RF-1} h[m]·x[ic][n-m]`.
* The sum is an Eigen `dot` of the reversed kernel against the contiguous history (`_configure_weights`
  reverses, `:201-210`). That is an Eigen redux: vectorized accumulators, a horizontal tree, then a scalar
  tail. Not sequential.

**FFT** (`:212-475`):

* Selected by `implementation`, or with Auto by `_LINEAR_FFT_DISPATCH` (`:27-35`): `RF ≤ 1024` → direct,
  otherwise FFT with `{direct_taps, max_partition}` = `{128,512}` (≤2048), `{128,1024}` (≤4096),
  `{128,2048}` (≤8192), `{64,4096}` (≤48000), `{64,8192}` beyond.
* Zero-latency non-uniform partitioned convolution:
  * The first `min(RF, direct_taps)` taps are a direct dot product.
  * Then tiers. Tier 1: block = `direct_taps`, ≤3 partitions, runs inline. Each later tier doubles the block,
    up to the maximum, with ≤2 partitions; the max-size tier takes the remainder.
  * Each tier is a uniform partitioned overlap-add with Eigen::FFT, half spectrum, size `2B`. The
    multiply-accumulate is spread over `B` ticks. Non-inline tiers start with a `B/2` phase offset.
  * Results land in an output ring of `4*maxBlock` that is read at each sample.
* It is mathematically identical to the direct form. Numerically it depends on Eigen's kissfft, so parity is
  tolerance-only.

**Reset** (`:165-186`): when the training rate is known and differs from the host rate, each original IR is
resampled by Catmull-Rom cubic interpolation in **double** (`_resample_impulse_response`, `:46-72`):

```
ratio = desired/original ; len = max(1, ceil(n*ratio)) ; for i: pos = (i==0)?0 : i/ratio ; idx = floor(pos) ; x = pos-idx
v = p1 + 0.5*x*(p2 - p0 + x*(2p0 - 5p1 + 4p2 - p3 + x*(3(p1-p2) + p3 - p0)))      // p_k = h[idx-1+k], 0 outside
out[i] = (float)(v * (original/desired))
```

GCC may contract these double operations as well. Biases are unchanged. Afterwards `RF` = the new length,
the history is cleared, and the FFT state is rebuilt. `GetPrewarmSamples()` = 0, so there is no prewarm.

### 4.2 ConvNet (`NAM/convnet.h`, `NAM/convnet.cpp`)

**Config** (`convnet.cpp:325-338`): `channels`, `dilations[]`, `batchnorm` (bool), and `activation` (string or
object) are required; `groups=1`, `in_channels=1`, `out_channels=1`.

**Blocks:** block i is a `Conv1D(i==0 ? in_channels : channels → channels, K=2 (hard-coded "HACK 2 kernel"),
bias = !batchnorm, dilation = dilations[i], groups)`, then optional BatchNorm, then the activation
(`:50-61, 71-91`).

**Weight order** (`:176-202, 14-37, 133-153`):

```
for each block i:
   Conv1D weights (§3.3 order, K=2), then its bias only if !batchnorm
   if batchnorm: running_mean[C], running_var[C], weight[C], bias[C], eps (1 float)
head: W[out×C] row-major (for o: for c), then b[out]
```

**BatchNorm folding** (`:31-36`). **`sqrt` here resolves to the C `::sqrt(double)`**: checked with a
`static_assert` compiled in `convnet.cpp`'s include context.

```
scale[i] = (float)( (double)weight[i] / sqrt( (double)(eps + running_var[i]) ) )   // eps+var added in float first
loc      = bias - scale .* mean                                                       // Eigen vector expr (may be fused)
apply:   y = y .* scale ; y += loc                                                    // two passes (:39-48)
```

**Forward** (`:205-277`): input matrix `(in × N)` from the Buffer history (current frames only). For each
block: `Conv1D.Process`, copy, BN, activation. Head: `out = W·h_last + b` (Eigen product, then a colwise bias
add). Outputs go to `output[ch]`.

**State:** the Conv1D rings. Reset → `SetMaxBufferSize` (`:285-294`) zeroes them; Buffer's input history is not
zeroed on Reset, but only current frames are ever read from it. **Prewarm** = `1 + Σ dilations` (`:199-201`);
there is no cache.

### 4.3 LSTM (`NAM/lstm.h`, `NAM/lstm.cpp`)

**Config** (`:203-213`): `num_layers`, `input_size` and `hidden_size` are required; `in_channels=1`,
`out_channels=1`. Validation (`:75-98`): `input_size` must equal `in_channels`, the dimensions must be in range
(`num_layers` may be 0), and the weight count must be exact.

**Weight order, per layer** (`:10-30`): `I = (layer 0 ? input_size : H)`.

```
W[4H × (I+H)] row-major (for r<4H: for c<I+H)   // cols [0,I) multiply x_t, [I,I+H) multiply h_{t-1}; rows = PyTorch gates i,f,g,o (H each)
b[4H]                                            // single bias = (b_ih + b_hh) summed by the exporter
h0[H]   → initial hidden state (stored into xh[I..I+H))
c0[H]   → initial cell state
```

Then the head: `Wh[out × H]` row-major, then `bh[out]` (`:114-130`). The total is
`Σ_layers (4H(I+H) + 4H + 2H) + out*H + out`.

**Per-sample forward** (`:32-69, 135-157, 168-200`); `S`/`T` are chosen **per call** by
`Activation::using_fast_tanh` (`:49`). In NAM-X they are `fast_sigmoid`/`fast_tanh`; otherwise `sigmoid` and
glibc `tanhf`.

```
for each frame n:
  x = in[ch][n] (ch < in_channels)
  layer 0 gets x; layer l>0 gets h of layer l-1 (num_layers == 0: output = input pass-through/zero-fill, :173-183)
  cell(x):
    xh[0:I) = x
    ifgo = W · xh          // Eigen column-major GEMV, dst zeroed then += : per row r, acc = 0;
                           //   for c = 0..I+H-1: acc = fma(W[r,c], xh[c], acc)   (sequential when I+H < 128;
                           //   ≥128 → 16-column (or 4) blocks, each block sum added to the row: GeneralMatrixVector.h:144-256)
    ifgo += b              // separate add
    for i<H: c[i] = fma( S(ifgo[i]), T(ifgo[2H+i]),  S(ifgo[H+i]) * c[i] )   // asm-verified for both S/T variants
    for i<H: xh[I+i] = S(ifgo[3H+i]) * T(c[i])                               // plain multiply
  y = Wh · h_last          // GEMV again; out==1 → dot special case (ProductEvaluators.h:384): scalar redux for small H
  y += bh
  out[ch][n] = y[ch]
```

**State:** `xh` (with h) and `c` per layer. **Reset does not touch it**; LSTM does not override
SetMaxBufferSize. The only re-initialisation is construction from h0/c0. **Prewarm** (`:159-166`):
`(int)(0.5*expected_sr)`, or 1 if that is ≤ 0 (unknown rate). It runs `ceil(P/maxBuffer)*maxBuffer` zero
samples **on top of the current state**, so the post-Reset state depends on maxBufferSize and on any earlier
processing.

### 4.4 WaveNet, generic ("A1" and every A2 feature) (`NAM/wavenet/params.h`, `detail.h`, `model.h`, `model.cpp`)

#### 4.4.1 Config (`model.cpp:905-1268`)

Top level: `layers` (array of layer-array objects, at least one), `head_scale` (number; required by the parser
but **overwritten by the last weight**, §4.4.4), `in_channels=1`, optional `condition_dsp` (a full nested
`.nam` JSON object, built by `get_dsp(json)`), and optional `head` (the post-stack head; present and non-null
sets `with_head`).

Per layer array (`:924-1228`):

| Key | Default / rule |
|---|---|
| `input_size` | required int: rows fed to the rechannel |
| `condition_size` | required int |
| `channels` | required |
| `bottleneck` | `= channels` |
| `groups_input` | 1 (groups of the dilated conv) |
| `groups_input_mixin` | 1 |
| `layer1x1` | absent → `{active: true, groups: 1}`; if present, both `active` and `groups` are **required** (`:937-942`) |
| head rechannel | `head: {out_channels, kernel_size, bias, [head_dilation=1]}` (all but dilation required, `:954-970`), **or** legacy `head_size` + `head_bias` (kernel 1). Neither → throw. `kernel_size < 1` → throw |
| `dilations` | required array; its length = the number of layers |
| kernel sizes | exactly one of `kernel_size` (int, broadcast) or `kernel_sizes` (array, length = number of layers) |
| `activation` | one config (broadcast) or an array (length = number of layers) |
| gating | `gating_mode`: string (broadcast) or array of `"none"`/`"gated"`/`"blended"`; else legacy `gated` (bool); else none. `secondary_activation` (single or array, used only for non-none layers; arrays must be exactly the number of layers long) defaults to **Sigmoid** when gating is on (`:1053-1178`) |
| `head1x1` | absent → `{active: false, out_channels: channels, groups: 1}`; if present, `active`, `out_channels` and `groups` are all required |
| FiLMs | keys `conv_pre_film`, `conv_post_film`, `input_mixin_pre_film`, `input_mixin_post_film`, `activation_pre_film`, `activation_post_film`, `layer1x1_post_film`, `head1x1_post_film`. Absent or `false` → inactive; otherwise an object with `active=true`, `shift=true`, `groups=1` defaults (`:1194-1214`). `layer1x1_post_film` active while layer1x1 is inactive → throw |
| `slimmable` | see §4.7 |

Constructor validation (`detail.h:45-156`, `model.cpp:594-653`, `params.h:246-276`):

* layer1x1 inactive ⇒ `bottleneck == channels`;
* a post-FiLM on an inactive 1x1 is rejected;
* `layers[i].channels == layers[i-1].head_size`;
* with a condition DSP: its `NumInputChannels() == in_channels` and its outputs `== condition_size` of every
  array, and its expected rate must equal the WaveNet's (`:915-921`);
* with a post-stack head: its implied `in_channels` equals the last array's `head_size`.

**Not validated** but needed: `layers[i].input_size == layers[i-1].channels`, and `layers[i-1].head_size`
equal to array i's head-accumulator rows (`head1x1.out_channels` if active, else `bottleneck`), because of the
copy in §4.4.3.

Output channels = the last array's `head_size`, or `head.out_channels` when the post-stack head is present
(`:581-589`).

#### 4.4.2 One layer (`detail::Layer`, ctor `detail.h:45-156`, forward `model.cpp:183-396`)

Let `C = channels`, `B = bottleneck`, `Bg = gated||blended ? 2B : B`, `cond = condition_size`.

Modules: `conv = Conv1D(C → Bg, K, bias=true, d, groups_input)`;
`mixin = Conv1x1(cond → Bg, bias=false, groups_input_mixin)`;
`layer1x1 = Conv1x1(B → C, bias=true, groups)` (optional);
`head1x1 = Conv1x1(B → H1, bias=true, groups)` (optional).
FiLM dimensions: conv_pre C, conv_post Bg, input_mixin_pre cond, input_mixin_post Bg, activation_pre Bg,
activation_post B, layer1x1_post C, head1x1_post H1.

**Weight order** (`model.cpp:152-181`):

```
conv (Conv1D order: W then Bg biases) ; mixin (no bias) ; [layer1x1 W,b] ; [head1x1 W,b] ;
[conv_pre_film] ; [conv_post_film] ; [input_mixin_pre_film] ; [input_mixin_post_film] ;
[activation_pre_film] ; [activation_post_film] ; [layer1x1_post_film] ; [head1x1_post_film]
```

Each FiLM is one Conv1x1 with bias: `cond → (shift?2:1)*dim`.

**Forward** for input `x (C×N)` and condition `c (cond×N)`:

```
1  xin = conv_pre_film ? FiLM(x, c) : x                 // the conv RING stores xin (post-FiLM) values
   zc  = conv.Process(xin)                              // Bg×N, bias included (§3.3)
2  if conv_post_film:        zc = FiLM(zc, c)
3  mi  = mixin.process_( input_mixin_pre_film ? FiLM(c, c) : c )    // no bias
4  if input_mixin_post_film: mi = FiLM(mi, c)
5  z   = zc + mi                                        // element-wise, one rounding
6  if activation_pre_film:   z = FiLM(z, c)             // Bg rows
7  NONE:    z = act(z)                                  // flat apply over B×N
            if activation_post_film: z = FiLM(z, c)
            l = layer1x1(z)        (if active)
   GATED:   z[0:B] = act(z[0:B]) .* act2(z[B:2B])        (§3.5, per column)
            if activation_post_film: z[0:B] = FiLM(z[0:B], c)
            l = layer1x1(z[0:B])  (if active)
   BLENDED: z[0:B] = α.*act(z[0:B]) + (1-α).*z[0:B]_pre, α = act2(z[B:2B])
            (post FiLM and layer1x1 exactly as GATED)
8  if layer1x1 && layer1x1_post_film: l = FiLM(l, c)
9  head_out = head1x1 ? (h = head1x1(z[0:B]); head1x1_post_film ? FiLM(h,c) : h)  : z[0:B]
           // no head1x1 and NONE: head_out IS z (no copy, :88-90, :214)
10 next = layer1x1 ? x + l : x                          // residual uses the ORIGINAL x, not xin
```

**State:** only the conv ring (and the FiLM, Conv1x1 and gating scratch buffers, which are not state).

#### 4.4.3 Layer array (`detail::LayerArray`, `model.cpp:400-572`)

Modules: `rechannel = Conv1x1(input_size → C, bias=false)`; the layers; and
`head_rechannel = Conv1D(Hs → head_size, K = head_kernel_size, bias = head_bias, dilation = head_dilation,
groups 1)`, where `Hs = head1x1.active ? head1x1.out_channels : B` (`:400-405`).

**Weight order** (`:566-572`): rechannel, then the layers in order, then head_rechannel.

**Forward** (`:466-552`):

```
acc[Hs × N] = (array 0) ? 0 : copy of previous array's head_rechannel output   // :472 / :486
r  = rechannel(layer_inputs)                     // Eigen product
for i in layers:  out_i = layer_i(i==0 ? r : next_{i-1}, cond) ; acc = acc + head_out_i   // element-wise, layer order
layer_outputs = next_last
head = head_rechannel.Process(acc)               // a Conv1D WITH history (k>1 or head_dilation>1 make it stateful)
```

Receptive field (`:436-443`): `Σ_layers d·(K-1) + head_dilation·(head_K-1)`.

#### 4.4.4 WaveNet (`model.cpp:594-902`)

**Weight order** (`:664-675`): every layer array, then the post-stack head (each Conv1D in order), then **one
float `head_scale`**. That trailing weight **replaces** the JSON `head_scale` (`:673`). In three example
files they differ (`slimmable_wavenet.nam` 0.53163 vs JSON 0.02; `wavenet_a2_feature_test.nam` −0.91271;
`wavenet_condition_dsp.nam` −0.12549).

**Forward** (`:814-902`):

```
condIn[ch, t] = in[ch][t]                                     // in_channels × N (also the layer input of array 0)
cond = condition_dsp ? condition_dsp.process(condIn) : condIn  // :769-799 (nested DSP gets NAM_SAMPLE copies)
array 0: Process(layer_inputs = condIn, cond)                 // NOT the condition-DSP output
array i>0: Process(layer_inputs = array[i-1].layer_outputs, cond, head_inputs = array[i-1].head output)
if post-stack head:
   s = head_scale * lastHead                                  // :853-855
   for each head conv j:  v = act(prev) (in place, flat) ; prev = Conv1D_j(v)   // activation BEFORE each conv, incl. the first (:86-103)
   out = last conv output                                     // no further scaling
else:
   out[ch][t] = head_scale * lastHead[ch, t]                  // :880-901, one multiply
```

**Post-stack head** (`HeadParams`, `params.h:309-316`; `detail::Head`, `model.cpp:21-103`): `channels`,
`out_channels`, `kernel_sizes[]` (non-empty, each ≥ 1) and `activation` are required; `in_channels` is implied
(a legacy value must match). Conv j is `Conv1D(cin → (last ? out_channels : channels), k_j, bias=true,
dilation 1)`. Its weights come after all layer arrays, before head_scale. Receptive field = `1 + Σ(k_j - 1)`.

**`SetMaxBufferSize`** (`:677-720`): sizes every buffer, zeroes every ring, and calls the condition DSP's
**`SetMaxBufferSize`** (not its Reset). So the condition DSP is warmed only by the parent's prewarm.

**Prewarm count** (`:656-661`): `(condition_dsp ? condition_dsp.GetPrewarmSamples() : 1) + Σ_arrays RF +
(post head ? head.RF - 1 : 0)`.

**Prewarm cache** (`:729-767`): the first `prewarm()` runs `DSP::prewarm` and then caches each Conv1D's last
input column (every layer conv, every head_rechannel, every post-head conv). Later `prewarm()` calls (that is,
later Resets) refill the rings from the cache **instead of** processing silence. The cache is disabled when a
condition DSP is present. It gives the same state as a fresh prewarm, because silence drives every conv input
to a constant (upstream asserts equality to 1e-12, `tools/test/test_a2_fast.cpp:335-362`).

#### 4.4.5 Worked weight order for A1 "standard" (`wavenet_a1_standard.nam` = `my_model.nam`, 13802 weights)

```
Array 0 (input 1, C=B=16, K=3, d=1..512 ×10, Tanh, no gating, head 16→8 K=1 no bias):
  rechannel W[16×1]                                            16
  10× { conv W_k[16×16] (for o<16: for i<16: for k<3) =768, conv b[16]=16,
        mixin W[16×1] =16, layer1x1 W[16×16] (for o: for i) =256, layer1x1 b[16] =16 }   10×1072
  head_rechannel W_0[8×16] (for o<8: for i<16: k<1) =128 (no bias)
Array 1 (input 16, C=B=8, same dilations, head 8→1 K=1 with bias):
  rechannel W[8×16] =128
  10× { 192 + 8 + 8 + 64 + 8 } = 10×280
  head_rechannel W[1×8] = 8, b[1] = 1
head_scale                                                      1
total 16+10720+128+128+2800+9+1 = 13802
Prewarm = 1 + 2·1023 + 2·1023 = 4093
```

### 4.5 Which "A2" additions live where (summary)

| Feature | Config | Code |
|---|---|---|
| FiLM | 8 `*_film` keys per array | `NAM/film.h`; wiring `model.cpp:183-396`; parse `:1194-1214` |
| Gating / blending | `gating_mode`, `secondary_activation` | `NAM/gating_activations.h`; `model.cpp:246-283` |
| Groups | `groups_input`, `groups_input_mixin`, `layer1x1.groups`, `head1x1.groups`, FiLM `groups` | block-diagonal Conv1x1/Conv1D; depthwise when groups == in == out (`dsp.cpp:331`, `conv1d.cpp:79`) |
| Bottleneck | `bottleneck` ≠ `channels` (needs layer1x1) | `detail.h:46-72` |
| head1x1 | `{active, out_channels, groups}` | changes the head accumulator width (`model.cpp:402-404`) |
| head rechannel kernel / dilation | `head: {kernel_size, head_dilation}` | stateful Conv1D (`model.cpp:402-403`) |
| Per-layer kernel sizes / activations | `kernel_sizes[]`, `activation[]` | `model.cpp:992-1051` |
| Condition DSP | `condition_dsp` (nested model) | `model.cpp:769-799, 911-922` |
| Post-stack head | top-level `head` | `model.cpp:21-103, 846-875, 1231-1263` |
| Slimmable | `slimmable`, SlimmableContainer | §4.7, §4.8 |

`conv_pre_film`'s output is what the dilated conv **stores in its history**.

### 4.6 A2 fast path (`NAM/wavenet/a2_fast.h`, `NAM/wavenet/a2_fast.cpp`), the path NAM-X uses for A2 models

**Selection** (`is_a2_shape`, `a2_fast.cpp:832-984`). It applies only when **all** of these hold:

* exactly one layer array, no top-level `head`, no `condition_dsp`, and `head_scale` is a number;
* `in_channels == 1`, `input_size == 1`, `condition_size == 1`, and `channels == bottleneck ∈ {3, 8}`;
* `kernel_sizes == [6×14, 15, 15, 6×7]` and `dilations == [1,3,7,17,41,101,239, 1,3,7,17,41,101,239, 1,13,
  1,3,7,17,41,101,239]` (`a2_fast.h:30-43`; both must be arrays of integers);
* `activation` is an array of 23 objects `{"type": "LeakyReLU", negative_slope within 1e-7 of 0.01}`;
* `gating_mode` is absent/null or 23 × `"none"`; legacy `gated` is not true; `secondary_activation` is
  absent/null or 23 × null;
* head1x1 is not active; `layer1x1` is an object, active, with `groups == 1`;
* the array `head` object has `out_channels 1`, `kernel_size 16`, `head_dilation 1` and `bias true`;
* every FiLM is inactive, `groups_input == groups_input_mixin == 1`, and `slimmable` is absent or null.

`create` builds `A2FastModel<3>` or `A2FastModel<8>` (`:769-781`) with `in = out = 1`.

**Weights** (`:209-284`), the same stream as the generic path, permuted:

```
rechannel_w[c]                      c<Ch                                 (Conv1x1 1→Ch, no bias)
for layer 0..22:
   conv:   for i<Ch (out): for j<Ch (in): for k<K:  conv_w[k][j*Ch + i]   (column-major per tap)
           conv_b[i]   i<Ch
   mixin_w[i]          i<Ch
   l1x1:   for i<Ch (out): for j<Ch (in):           l1x1_w[j*Ch + i]
           l1x1_b[i]
head: for j<Ch: for k<16:  head_w[k][j] ;  head_b ; head_scale (trailing)
count = Ch + Σ_layers(K·Ch² + Ch + Ch + Ch² + Ch) + 16·Ch + 1 + 1
       Ch=3 → 1871, Ch=8 → 12146 (A2.nam submodels)
```

**Forward** (`process`, `:733-764`):

```
cond[t] = (float)in[t] ; L[c,t] = rechannel_w[c] * cond[t]  ; hsum[:, 0..N) = 0
for layer 0..22: ring_write(layer, L) ; layer_forward(layer)   // the ring stores L (the layer input)
head_ring_write(hsum) ; y = head(hsum) ; out[t] = y[t]
```

**Channels = 3, scalar code** (`:521-631`). This is bit-reproducible, given GCC's contraction to FMA (about 200
`vfmadd` instructions in `A2FastModel<3>::process`, where the layer kernels are inlined; each `a += w*s` below is expected to be `a = fma(w, s, a)`; verify site by site
with objdump if 0-ulp parity is required). `src_k(t)` = ring column `t - (K-1-k)*D`, rows 0..2.

```
tap 0 (oldest):   a_o = cb_o + w0[o,0]*s0 ; a_o += w0[o,1]*s1 ; a_o += w0[o,2]*s2      // bias FIRST, then in-channel 0,1,2
                  z[o,t] = a_o
taps 1..K-2:      a_o = z[o,t] + wk[o,0]*s0 ; a_o += wk[o,1]*s1 ; a_o += wk[o,2]*s2 ; z[o,t] = a_o
tap K-1 (newest) + tail, per frame t:
                  a_o = z[o,t] + wl[o,0]*s0 ; a_o += wl[o,1]*s1 ; a_o += wl[o,2]*s2
                  a_o += mixin_w[o] * cond[t]
                  a_o = (a_o >= 0) ? a_o : a_o * 0.01f          // LeakyReLU with the hard-coded 0.01f
                  hsum[o,t] += a_o
                  L[o,t] += lb_o + l1x1[o,0]*a_0 + l1x1[o,1]*a_1 + l1x1[o,2]*a_2   // = L + (((lb + ..)+..)+..)
```

Here `w_k[o,j]` = `conv_w[k][j*3+o]`. Note the order **differs from the generic WaveNet**, which computes taps
from 0 and adds the bias last, then `z = conv + mixin`, and then `next = x + (W1·z + b1)`.

**Channels = 8, Eigen fixed-size code** (`:632-680`). This is not bit-reproducible without emulating Eigen;
expression order:

```
Z = 0 ; for k = 0..K-1: Z += W_k(8×8) · Hist(t-(K-1-k)D)      // Eigen GEMM, 8 rows → 1pX4 kernel (§5.1)
Z.colwise() += conv_b ; Z += mixin_w · cond_row                 // outer product: Z[o,t] + m[o]*c[t] (possibly fused)
Z = (Z < 0) ? Z*0.01f : Z
hsum += Z
L += W1(8×8) · Z      (Eigen GEMM accumulating INTO L) ; L.colwise() += l1x1_b
```

So for Channels = 8, `next = (x + W1·z) + b1`, whereas the generic path computes `x + (W1·z + b1)`.

**Head** (`:703-727`), a scalar sequential sum for both channel counts:
`y = head_b; for k<16: for b<Ch: y += head_w[k][b] * hist[b, t-(15-k)]; out = y * head_scale`.
Bias first; `k = 0` is the oldest tap.

**State and prewarm:** one ring per layer (the layer input L), plus the head ring (hsum).
`SetMaxBufferSize` zeroes them all (`:301-337`). Prewarm = `1 + Σ (K-1)·D + 15 = 6347` (`:182-190`), with the
same cache scheme as the generic path (`:346-404`). `process()` with `N > maxBuffer` calls `SetMaxBufferSize`,
which **resets the state** (`:735-736`). Fast tanh is irrelevant here (LeakyReLU only).

### 4.7 SlimmableWavenet (`NAM/wavenet/slimmable.h`, `NAM/wavenet/slimmable.cpp`)

* **Trigger:** a `WaveNet` config with some `layers[i].slimmable = {"method": "slice_channels_uniform",
  "kwargs": {"allowed_channels": [...]}}`. Missing `allowed_channels` means `[1..channels]` (`:541-585`). A
  `{"model": {...}}` wrapper is also accepted.
* **Validation** (`:355-402`): each allowed list is ascending and ends at the array's full channel count; at
  least one array is slimmable; no post-stack head; groups = 1 everywhere (`:88-98`); head kernel = 1
  (`:139-144`).
* **Size → channels:** `idx = min(floor(ratio * len), len - 1)` (`:102-106`). Breakpoints are the sorted unique
  `i/len` (`:108-121`).
* **Slimmed model:** a **generic** `wavenet::WaveNet` (never the A2 fast path) built with the modified params
  (`:267-294`):
  * `bottleneck' = layer1x1 ? max(1, B·ch'/C) : ch'`;
  * `input_size'` = the previous array's ch';
  * `head_size'` = the next array's ch', or the original head_size for the last array.
* **Weights** (`:128-261`): the full stream is walked in `set_weights_` order, keeping for every Conv1x1/Conv1D
  the **first rows and columns** (bias: the first rows).
  * FiLM rows are sliced the same way: `2·slim_dim` taken from the **top** of the stacked `[scale; shift]`
    block, so with shift the "shift" rows of a slimmed FiLM are actually full-model scale rows. That is a quirk
    to reproduce, not fix.
  * `input_mixin_pre_film` and `head1x1_post_film` are copied whole; head_scale is copied.
* `Reset` stores the rate and size and Resets the active model (and any staged model); it does **not** call
  `DSP::Reset`. `SetSlimmableSize` builds and Resets a staged model that `process()` swaps in.
* The default is full size, which uses the original weights.

### 4.8 SlimmableContainer (`NAM/container.h`, `NAM/container.cpp`)

* `config.submodels = [{max_value, model: <full .nam JSON>}, …]`, each built with `get_dsp(json)` (own version,
  sample rate, metadata), ascending `max_value`, last ≥ 1.0 (`:19-50, 146-169`).
* The container is **always 1 in / 1 out** (`DSP(1,1,…)`).
* The active submodel defaults to the **last** (full) one. `SetSlimmableSize(v)` picks the first submodel with
  `v < max_value` and Resets it (with the stored host rate and max buffer) before swapping (`:85-122`).
* `process`, `prewarm` and `GetPrewarmSamples` forward to the active submodel. `Reset` forwards only to the
  active one (`:71-83`).
* Container metadata goes to the container; each submodel's goes to the submodel.

### 4.9 Sequential (`NAM/sequential.h`, `NAM/sequential.cpp`)

* `config.models = [full .nam JSON, …]`; top-level weights must be empty.
* Channels must chain (child i's outputs = child i+1's inputs). The expected rate is the first known child
  rate, and all known rates must agree (`:87-113`).
* `process` runs the children in series through preallocated stage buffers. N > maxBuffer throws.
* `Reset` turns the children's prewarm off, Resets them, restores their flags, then prewarms **the whole chain**
  with `Σ children prewarm samples` (`:203-251`). The children's own WaveNet prewarm caches are never used.

---

## 5. Numerics

### 5.1 Eigen products: what the generic path really sums

All products are `Matrix<float,Dynamic,Dynamic>` column-major, with no OpenMP.

**Dispatch** (`Dependencies/eigen/Eigen/src/Core/products/GeneralMatrixMatrix.h:381-410, 413-427`):

1. If `K + M + N < 20` (`EIGEN_GEMM_TO_COEFFBASED_THRESHOLD`, `GeneralProduct.h:26-28`), Eigen uses the
   **lazy coefficient product**. Its packet path is `acc = 0; for k: acc = fma(A[r,k], B[k,c], acc)`, and the
   result is assigned (`=`) or added with one rounding (`+=`) (`ProductEvaluators.h:790-796`). The scalar
   coefficient path is `(row .* col).sum()` (`:607-609`). Small blocks (e.g. 3 channels with N ≤ 13) take this
   path.
2. Otherwise `=` does `dst.setZero()` and `+=` keeps dst. Then, through `scaleAndAddTo`:
   * `N == 1` → GEMV;
   * **`M == 1` → GEMV on the transpose**: every single-output conv, e.g. the A1 head rechannel 8→1 and every
     ConvNet head with out=1;
   * else GEMM.

   Either way the product is finally added **once**: `R = fma(acc, alpha=1, R)` (`GeneralBlockPanelKernel.h:500-502`).
3. Inside the GEMM (`gebp`), with packet P = 8 and `nr = 4`, `mr = 24` on AVX2 (`GeneralBlockPanelKernel.h:419-435`):
   * columns go in groups of 4, with the `N mod 4` tail columns handled one at a time;
   * rows go in panels of 24, then 16, 8, 4 and 4, then single rows (`:1438-1447, 2303-2335`);
   * every `madd` is `fma` (`:477-486`); accumulators start at 0.
   * **3p and 2p panels** (24 or 16 rows): a sequential fma over k.
   * **1p and half panels** (8 or 4 rows) × 4 columns, with K ≥ 8: even k go to accumulator C and odd k to D,
     both over `k < 8⌊K/8⌋`. Then `C = C + D`, then the remaining k go sequentially into C
     (`:1245-1318`). With K < 8 it is sequential. The 1-column tail is sequential (`:1336-1400`).
   * **Leftover single rows** (`M mod 4`) × 4 columns: a swapped kernel. Pairs of k are interleaved across 4
     accumulators, merged `(C0+C1)+(C2+C3)`, the halves are reduced, and an odd last k is fused at the end
     (`:2386-2483`).
   * Leftover rows × the 1-column tail: sequential (`:2511-2526`).
4. GEMV (`GeneralMatrixVector.h`):
   * Column-major (`:108-256`): per row, sequential fma over columns from 0, in blocks of
     `cols < 128 ? cols : 16|4`.
   * Row-major (the transposed `M == 1` case, `:302-470`): packet-of-8 fmas along k, then a horizontal `predux`
     tree, then a scalar tail.

So the order inside every generic WaveNet conv tap, 1x1, rechannel and head depends on (M, K, N). Reproduce the
expression-level order of §3/§4, and expect the per-tap inner products to differ by a few ulps.

### 5.2 Contraction and libm (what a bit-exact D path must mirror)

* GCC fuses `a*b + c` whenever both are in one expression after inlining, including the Eigen element-wise
  expressions it inlines.
* Sites checked in the assembly: `fast_tanh` (§3.1), the LSTM cell update (§4.3), FiLM shift (`fma` present),
  and the A2<3> loops (dense FMA use).
* D: DMD never fuses on its own, so call `core.stdc.math.fmaf` (glibc, correctly rounded) explicitly. Phobos
  `std.math.fma` goes through `real` (80-bit) and is not guaranteed to round like a single fused operation.
  LDC: set its contraction mode deliberately.
* Transcendentals: `expf`, `tanhf` and `fabsf` come from glibc (scalar calls; GCC uses no libmvec without
  `-ffast-math`). Call the same C symbols from D. `sqrt` in ConvNet BatchNorm is the double one (§4.2).
* `float` ↔ `NAM_SAMPLE` conversions are no-ops in NAM-X (`NAM_SAMPLE = float`).

---

## 6. Example models (`example_models/`)

| File | Bytes | Ver | Architecture / shape | Weights | Prewarm | Features exercised |
|---|---|---|---|---|---|---|
| `wavenet_a1_standard.nam` (`my_model.nam` is byte-identical) | 407 452 | 0.5.0 | WaveNet A1 standard: 2 arrays (C 16 → 8), K=3, d=1..512 ×2, Tanh, head 8 then 1 (bias only on the 2nd) | 13 802 | 4 093 | legacy keys (`kernel_size`, `head_size/head_bias`, `gated:false`, string activation); **no `sample_rate`** (→ −1); no metadata |
| `wavenet.nam` | 3 941 | 0.5.4 | WaveNet, 2 arrays (3 → 2 ch), K=3, d=[1,2],[8], Tanh | 131 | 23 | small legacy WaveNet; metadata incl. loudness and in/out dBu |
| `lstm.nam` | 2 307 | 0.5.4 | LSTM 1 layer, H=3 | 70 | 24 000 | LSTM; full metadata |
| `wavenet_condition_dsp.nam` | 12 365 | 0.6.0 | WaveNet (cond 3) + condition DSP (WaveNet 1→3) | 147 (+137) | 45 | `condition_dsp`; trailing head_scale ≠ JSON |
| `wavenet_a2_feature_test.nam` | 72 544 | 0.6.0 | WaveNet C=4,B=4,K=4,d=[1,2], Softsign, cond 8 + condition DSP (2 arrays) | 818 (+1052) | 31 | every FiLM (shift on and off, groups 1/2/4/8, incl. a **depthwise** 8→8 FiLM conv), head1x1 (groups 2/3), layer1x1 groups 2/3, `groups_input` 3, `groups_input_mixin` 4, bottleneck ≠ channels (3/6, 4/2), gated + blended, per-layer activation arrays, PReLU per-channel, SiLU, Hardswish, LeakyHardtanh, ReLU and Sigmoid secondaries, `secondary_activation:""` with gating "none" |
| `A2.nam` | 665 758 | 0.7.0 | SlimmableContainer [max 0.5 → A2-Lite Ch=3, 1.0 → A2-Full Ch=8] | 0 (1871 / 12146) | 6 347 | **A2 fast path** (both templates), `kernel_sizes`, the `head` object K=16, LeakyReLU objects, explicit inactive FiLM objects, `gating_mode`/`secondary_activation` arrays of none/null, `slimmable: null`, container metadata, `sample_rate: 48000.0` (a float) |
| `slimmable_container.nam` | 25 480 | 0.7.0 | container [0.33 LSTM H=3, 0.66 `wavenet.nam`-like, 1.0 nano-like WaveNet (4 → 2 ch, ReLU, 7 + 13 layers)] | 0 (70/131/842) | active one (4 093) | mixed submodel types, slimmable switching |
| `slimmable_wavenet.nam` | 12 111 | 0.7.0 | WaveNet 1 array C=3, K=3, d=1..512, ReLU, `slimmable` allowed [1,2,3] | 457 | 2 047 | SlimmableWavenet (always the generic path); trailing head_scale 0.5316 ≠ JSON 0.02 |

**Not covered by any example:** ConvNet, Linear (and WAV), Sequential, the top-level post-stack `head`,
`head_dilation`, a generic-path head kernel > 1 (A2's K=16 only ever runs in the fast path), `Hardtanh`,
explicit `Fasttanh`, primary `Sigmoid`, single-slope PReLU, `in_channels > 1`, and the LUT activations.

---

## 7. Pitfalls for a bit-exact reimplementation

1. **`head_scale` comes from the last weight**, not from JSON (`model.cpp:673`, `a2_fast.cpp:276`); three
   examples disagree with their JSON value.
2. **The A2 fast path is a different computation** from the generic WaveNet: the bias comes first, the residual
   is `x + (lb + W1·a)` for Ch=3 and `(x + W1·z) + b1` for Ch=8, and the head bias comes first. NAM-X always
   uses it for A2-shaped models, including inside SlimmableContainer, but never inside SlimmableWavenet. It
   also only ever uses LeakyReLU 0.01f.
3. **Fast tanh is on in NAM-X**, chosen at construction for `Tanh` layers and at call time for LSTM. Its
   GCC-compiled form has five FMAs in a specific shape (§3.1). With `fmaf` in the same places, results are
   bit-exact.
4. **FMA contraction is on** (`-ffp-contract=fast` + FMA ISA). Every `acc + w*x` in scalar or inlined code is a
   fused op. The LSTM cell is `fma(S(i), T(g), S(f)*c)`: the *second* product is fused.
5. **Eigen GEMM order is shape- and block-size-dependent** (§5.1). The generic path is not even
   self-consistent across `N`, so compare it with a tolerance (upstream uses 5e-5 for fast vs generic).
6. **Prewarm length is rounded up to whole blocks** of `maxBufferSize`. LSTM state therefore depends on
   `maxBufferSize`, and LSTM state is **never reset** by `Reset` (it continues from previous audio). WaveNet
   rings **are** zeroed by Reset, and later Resets restore the cached steady state instead of re-running
   silence.
7. **Weight and config numbers are double-parsed, then rounded to float** (strtod → float). BatchNorm scale is
   computed **in double** (`::sqrt(double)`, double division). Linear IR resampling is double math.
8. **Kernel tap order:** `k = 0` is the *oldest* sample (lookback `d·(K-1)`). The weight stream for a conv is
   `for out, for in, for k` (PyTorch `[o,i,k]`), grouped as `for g, for o<out/G, for i<in/G`. Depthwise
   (groups == in == out) uses `for c, for k`. LSTM matrices are row-major `[4H × (I+H)]` with gates i,f,g,o;
   head and ConvNet head matrices are row-major `[out × in]`.
9. **Layer wiring details:**
   * the residual uses the pre-FiLM input `x`;
   * the conv history stores the post-`conv_pre_film` input;
   * array 0's layer input is the **raw input**, while the condition goes through `condition_dsp`;
   * array i > 0's head accumulator **starts from array i-1's head-rechannel output**;
   * the head-rechannel is a stateful Conv1D whenever K > 1 or dilation > 1;
   * the post-stack head applies its activation **before** each conv (including the first) to the
     head_scale-scaled input, and adds no final scaling.
10. **Buffer contract and quirks:**
    * `process(n)` with `n > maxBufferSize` is UB in the generic WaveNet (Release); the A2 fast path silently
      resets.
    * `secondary_activation` defaults to **Sigmoid** when gating is on.
    * PReLU's flat apply indexes slopes by `pos % nslopes`.
    * The FiLM row slicing in SlimmableWavenet takes the top rows of `[scale; shift]`.
    * The version check rejects any `major > 0` or `minor > 7`, and treats `0.7.x` (x > 0) as partial.
    * `sample_rate` is top-level, and absent means −1 (LSTM prewarm then becomes 1 sample).
