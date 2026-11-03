module namx.dsp.phaser;

import namx.dsp.core : RightChannel, Routing;
import namx.dsp.knobs : clockPositions, dbToGain, knobMap;
import ranges = namx.dsp.constants;
import std.algorithm : clamp, max, min;
import std.math : abs, cos, exp, exp2, floor, isFinite, log, pow, sin, tan, PI;

/// The Phaser: a model of a Boss PH-3 Phase Shifter, every mode, fitted to captures of a real
/// one (2026-10-28; the study and its data are in captures/boss/ph-3/README.md and
/// tools/capture/analyze_ph3.py; Ph3Phaser.h). A digital phaser:
///
///     4/8/10 Stage  v = x + k(Res) · HP(z⁻¹ · A(v))        the loop around the whole engine,
///                   out = s · TONE(DRY · v + WET · A(v))    the dry inside it
///     12 Stage      a 6 Stage phaser run twice, each pass with the loop round its own three
///                   sections and the dry outside: u′ = DRY · u + WET · A3(u + k · HP(z⁻¹ · …))
///     A             second-order all-pass sections, every frequency × c(t)
///     c(t)          = a(Depth) + b(Depth) · tri(t)²  (4 Stage; the other modes map its range
///                   onto theirs in log), tri a 0–1 triangle at the Rate
///     Step          the 8 Stage sweep, its LFO sampled and held (hold from the Rate)
///     Rise / Fall   a barber pole: notches 1.88 octaves apart sliding one spacing per LFO
///                   period; Depth does nothing
///
/// The study's open items show here: 4 Stage's Res is the 10 Stage loop (the pedal's top notch
/// fills, this one's doesn't); Rise/Fall's structure isn't the pedal's (a ladder of sections an
/// equal step apart, re-seated from one end to the other — only its notch spacing and speed
/// are measured); 12 Stage's two passes share one LFO (the pedal's second one lags, by an
/// unmeasured amount); Step's hold above Rate 1:30 is the LFO period / 8; Res in Rise and
/// Fall, and any distortion, aren't measured. Every loop has one sample of delay (8 Stage's
/// fit had none: not realisable). Levels and tone were refitted 2026-10-29 to the corrected
/// responses (0.14–0.48 dB rms at Depth 7:00). By ear (user, 2026-10-29): "sounds real good in
/// all modes", even at maximum Depth and Rate.
///
/// Stereo runs the right channel's LFO half a cycle behind (the pedal itself is mono).
struct PhaserParameters
{
    bool enabled = false;
    PhaserMode mode = PhaserMode.fourStage;
    float rateHz = cast(float) ranges.phaserRate.initial; // the LFO; 0 = Stop, the sweep frozen
    float depthPercent = cast(float) ranges.phaserDepth.initial; // 0–100 % = 7:00–5:00
    float resPercent = cast(float) ranges.phaserFeedback.initial; // 0–90 % = 7:00–5:00
}

/// The PH-3's mode switch. The values are the presets' (phaser/type, append only; 0 was the
/// MXR Phase 90 model, removed 2026-11-03, and loads as 4 Stage).
enum PhaserMode : ubyte
{
    fourStage = 1,
    eightStage = 2,
    tenStage = 3,
    twelveStage = 4,
    rise = 5,
    fall = 6,
    step = 7,
}

private enum float pi = PI; // the designs run in float, as the C++'s

/// The sections move at control points this many samples apart, gliding in between.
private enum controlInterval = 16;

/// The loop's gain and the output's scale glide to a new Res over about this long.
private enum resGlideSeconds = 0.02;

/// A section is designed at 1 Hz to min(21.9 kHz, 0.46 × the rate): below Nyquist at any rate.
private enum float sectionTopHz = 21_900.0f;

private enum maximumSections = 6; // 12 Stage's two passes of three; the Rise/Fall ladder

/// Rise / Fall: `ladderRungs` sections `ladderOctaves` apart (the measured notch spacing) from
/// `ladderBottomHz`, so the top one reaches 19.9 kHz.
private enum ladderRungs = 6;
private enum float ladderOctaves = 1.88f;
private enum float ladderBottomHz = 8.0f;
private enum float ladderQ = 0.62f;

static assert(ladderRungs <= maximumSections);

/// Depth at 7:00, 9:00, 12:00, 3:00 and 5:00 (`clockPositions`): 4 Stage's c = bottom + swing ·
/// tri², the study's sweep fits (7:00 stops the sweep at the static sections).
private static immutable float[5] depthBottoms = [1.0f, 0.912f, 0.609f, 0.316f, 0.244f];
private static immutable float[5] depthSwings = [0.0f, 0.947f, 4.257f, 9.009f, 11.043f];

/// Fast Rates shrink the swing and raise its centre (4 Stage, Depth 5:00): c's range at the
/// LFO rates measured at Rate 3:00, ~4:00 and 5:00, interpolated in log–log.
private static immutable float[3] fastRatesHz = [4.64f, 12.1f, 21.5f];
private static immutable float[3] fastBottoms = [0.244f, 0.725f, 1.42f];
private static immutable float[3] fastTops = [11.287f, 10.375f, 8.76f];

/// Res at 7:00, 9:00, 12:00, 3:00 and 5:00: the loop's gain, measured on 8 Stage's ladder
/// (≈ 0.7 · fraction^0.6) and scaled to each mode's gain at 5:00.
private static immutable float[5] resLoopGains = [0.0f, 0.245f, 0.443f, 0.634f, 0.698f];

/// Step: the hold against the LFO's rate, measured from Rate 8:00 to 1:30 and interpolated in
/// log–log; faster, the LFO period / `stepsPerFastCycle` (exact at 1:30, unresolved above).
private static immutable float[5] stepRatesHz = [0.047f, 0.225f, 0.394f, 0.654f, 1.77f];
private static immutable float[5] stepHoldsMs = [350.0f, 178.0f, 121.0f, 86.0f, 71.0f];
private enum stepsPerFastCycle = 8;

/// How a mode's sections are wired.
private enum Topology : ubyte
{
    /// One chain with the loop round it, the dry taken inside the loop (4, 8, 10 Stage, Step).
    chain,
    /// 12 Stage: a 6 Stage phaser run twice, each pass with the loop round its own sections and
    /// the dry outside.
    twin,
    /// Rise / Fall: the barber pole's ladder in the chain's place.
    ladder,
}

/// A second-order all-pass section.
private struct Section
{
    float hz = 0;
    float q = 0.7f;
}

/// One mode's fit. The tunings are fields of immutable voicings rather than enums: DMD folds a
/// constant float expression (log(top / bottom) here) from its literals' decimal values, not
/// their float roundings, which moved results an ulp from the C++'s.
private struct Voicing
{
    Topology topology = Topology.chain;
    immutable(Section)[] sections; // per pass
    float bottom = 1; // the section scale's range at full Depth and a slow Rate …
    float top = 1;
    float rest = 1; // … and where Depth 7:00 leaves it (the static filter)
    float dry = 1; // the mix (Res off)
    float wet = 1;
    float toneHighPassHz = 0; // TONE: a one-pole high-pass …
    float toneShelfHz = 0; // … and a first-order high shelf
    float toneShelfDb = 0;
    float fullResLoopGain = 0; // the loop's gain at Res 5:00 …
    float fullResScale = 0; // … and the output's scale
    float loopHighPassHz = 0; // the loop's DC blocker
    Section parked; // 8 Stage: a section in the loop only, fixed (0 Hz: none)
}

/// 4 Stage: the Depth-7:00 sections (c = 1 at Depth 7:00); the loop is 10 Stage's.
private static immutable Voicing fourStageVoicing = {
    sections: [Section(209.1f, 0.618f), Section(659.7f, 0.645f)],
    bottom: 0.244f,
    top: 11.287f,
    rest: 1.0f,
    dry: 0.757f,
    wet: 0.757f,
    toneHighPassHz: 52.3f,
    toneShelfHz: 2695.0f,
    toneShelfDb: 0.35f,
    fullResLoopGain: 0.681f,
    fullResScale: 0.877f,
    loopHighPassHz: 54.9f,
};

/// 8 and 10 Stage: the sections fitted jointly to frozen sweeps and the folded cycle (the
/// Depth-7:00 fit alone isn't unique and doesn't sweep); `rest` is the scale on them closest to
/// the Depth-7:00 response (not close: 5–6 dB rms). 8 Stage's loop passes a fifth section,
/// parked at 8.3 kHz. Step is the 8 Stage sweep.
private static immutable Voicing eightStageVoicing = {
    sections: [
        Section(599.6f, 0.655f), Section(1024.5f, 0.423f), Section(1198.0f, 0.358f),
        Section(2696.9f, 0.128f),
    ],
    bottom: 0.46f,
    top: 5.16f,
    rest: 0.90f,
    dry: 0.823f,
    wet: 0.836f,
    toneHighPassHz: 221.4f,
    toneShelfHz: 2047.0f,
    toneShelfDb: 0.56f,
    fullResLoopGain: 0.714f,
    fullResScale: 0.762f,
    loopHighPassHz: 242.5f,
    parked: Section(8336.0f, 0.602f),
};

/// ditto
private static immutable Voicing tenStageVoicing = {
    sections: [
        Section(448.7f, 0.67f), Section(936.4f, 1.104f), Section(3145.9f, 0.886f),
        Section(3774.9f, 0.077f), Section(10_081.4f, 1.108f),
    ],
    bottom: 0.50f,
    top: 5.31f,
    rest: 0.868f,
    dry: 0.766f,
    wet: 0.768f,
    toneHighPassHz: 55.1f,
    toneShelfHz: 12_324.0f,
    toneShelfDb: -0.54f,
    fullResLoopGain: 0.681f,
    fullResScale: 0.877f,
    loopHighPassHz: 54.9f,
};

/// 12 Stage: one pass's three sections, run twice.
private static immutable Voicing twelveStageVoicing = {
    topology: Topology.twin,
    sections: [Section(1152.7f, 0.959f), Section(1437.0f, 0.27f), Section(2999.1f, 0.775f)],
    bottom: 0.32f,
    top: 5.10f,
    rest: 1.0f,
    dry: 0.712f,
    wet: 0.638f,
    toneHighPassHz: 58.4f,
    toneShelfHz: 1399.0f,
    toneShelfDb: -1.64f,
    fullResLoopGain: 0.706f,
    fullResScale: 0.58f,
    loopHighPassHz: 103.0f,
};

/// Rise / Fall: the ladder (its sections move on their own), 4 Stage's mix and tone, 10 Stage's
/// loop.
private static immutable Voicing ladderVoicing = {
    topology: Topology.ladder,
    dry: 0.757f,
    wet: 0.757f,
    toneHighPassHz: 52.3f,
    toneShelfHz: 2695.0f,
    toneShelfDb: 0.35f,
    fullResLoopGain: 0.681f,
    fullResScale: 0.877f,
    loopHighPassHz: 54.9f,
};

static assert(twelveStageVoicing.sections.length * 2 <= maximumSections);
static assert(tenStageVoicing.sections.length <= maximumSections);
static assert(eightStageVoicing.sections.length < maximumSections); // and the parked one

private ref immutable(Voicing) voicingOf(PhaserMode mode) @safe pure nothrow @nogc {
    final switch (mode) {
        case PhaserMode.fourStage:
            return fourStageVoicing;
        case PhaserMode.eightStage:
        case PhaserMode.step:
            return eightStageVoicing;
        case PhaserMode.tenStage:
            return tenStageVoicing;
        case PhaserMode.twelveStage:
            return twelveStageVoicing;
        case PhaserMode.rise:
        case PhaserMode.fall:
            return ladderVoicing;
    }
}

/// y at x on a table of rising xs, interpolating both in the logarithm; x is held at the ends.
private float logInterpolate(size_t n)(ref const float[n] xs, ref const float[n] ys, float x)
    @safe pure nothrow @nogc
if (n >= 2) {
    const logX = log(clamp(x, xs[0], xs[n - 1]));
    size_t i = 0;
    while (i + 2 < n && logX > log(xs[i + 1])) {
        ++i;
    }
    const t = (logX - log(xs[i])) / (log(xs[i + 1]) - log(xs[i]));
    return exp(log(ys[i]) + t * (log(ys[i + 1]) - log(ys[i])));
}

/// Step's hold at an LFO rate, in ms.
private float stepHoldMs(float rateHz) @safe pure nothrow @nogc {
    if (rateHz > stepRatesHz[$ - 1]) {
        return 1000.0f / (stepsPerFastCycle * rateHz);
    }
    return logInterpolate(stepRatesHz, stepHoldsMs, rateHz);
}

/// pow on float arguments, as the C++'s powf takes them. Inlined under DMD -O, Phobos' pow (which
/// computes in real) takes the arguments' expressions at extended precision instead, a different
/// result for most inputs; kept out of line, it gets them rounded to float.
pragma(inline, false)
private float powf(float base, float exponent) @safe pure nothrow @nogc {
    return pow(base, exponent);
}

/// A 0–1 triangle LFO: 0 at phase 0, 1 half a cycle on.
private float triangle(float phase) @safe pure nothrow @nogc {
    const p = phase - floor(phase);
    return 1.0f - abs(2.0f * p - 1.0f);
}

/// The section scale c for one setting: 4 Stage's law at this Depth, remapped toward the fast
/// Rates' range and then onto the mode's own, in log, each side of its rest point on its own.
private struct Sweep
{
    alias full = fourStageVoicing; // 4 Stage's range at full Depth and a slow Rate

    float bottom = 1; // 4 Stage's c = bottom + swing · tri² at this Depth
    float swing = 0;
    float depth = 0;
    float fastBottom = 1; // the fast-Rate remap at full Depth
    float fastGamma = 1;
    float rest = 1; // 4 Stage's range → the mode's
    float gammaBelow = 1;
    float gammaAbove = 1;

    this(ref const Voicing voicing, float depthFraction, float rateHz) @safe pure nothrow @nogc {
        depth = clamp(depthFraction, 0.0f, 1.0f);
        bottom = knobMap(clockPositions, depthBottoms, depth);
        swing = knobMap(clockPositions, depthSwings, depth);
        const span = log(full.top / full.bottom);
        fastBottom = logInterpolate(fastRatesHz, fastBottoms, rateHz);
        fastGamma = log(logInterpolate(fastRatesHz, fastTops, rateHz) / fastBottom) / span;
        rest = voicing.rest;
        gammaBelow = log(voicing.bottom / voicing.rest) / log(full.bottom);
        gammaAbove = log(voicing.top / voicing.rest) / log(full.top);
    }

    /// c at LFO position `tri` (0–1).
    float scale(float tri) const @safe pure nothrow @nogc {
        float c = bottom + swing * tri * tri;
        if (fastGamma != 1 || fastBottom != full.bottom) {
            const fast = fastBottom * powf(c / full.bottom, fastGamma);
            c *= powf(fast / c, depth);
        }
        return rest * powf(c, c < 1 ? gammaBelow : gammaAbove);
    }
}

/// RBJ's second-order all-pass in direct form I, which stays all-pass while its coefficients
/// glide from one control point to the next.
private struct AllPass
{
    float a1 = 0;
    float a2 = 0;
    float step1 = 0; // the per-sample glide toward the next control point
    float step2 = 0;
    float x1 = 0;
    float x2 = 0;
    float y1 = 0;
    float y2 = 0;

    float process(float x) @safe pure nothrow @nogc {
        a1 += step1;
        a2 += step2;
        const y = a2 * x + a1 * x1 + x2 - a1 * y1 - a2 * y2;
        x2 = x1;
        x1 = x;
        y2 = y1;
        y1 = y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        x1 = 0;
        x2 = 0;
        y1 = 0;
        y2 = 0;
    }

    /// As if it had passed its input straight through: what an all-pass far below or above the
    /// band nearly does (Rise / Fall re-seat sections there; clearing them clicked).
    void seat() @safe pure nothrow @nogc {
        y1 = x1;
        y2 = x2;
    }

    /// Aims the section at `hz` (Q `q`), reached in `glideSamples` samples (0: at once).
    void target(float hz, float q, float sampleRate, int glideSamples) @safe pure nothrow @nogc {
        const top = min(sectionTopHz, 0.46f * sampleRate);
        const w = 2.0f * pi * clamp(hz, 1.0f, top) / sampleRate;
        const alpha = sin(w) / (2.0f * q);
        const targetA1 = -2.0f * cos(w) / (1.0f + alpha);
        const targetA2 = (1.0f - alpha) / (1.0f + alpha);
        if (glideSamples <= 0) {
            a1 = targetA1;
            a2 = targetA2;
            step1 = 0;
            step2 = 0;
        } else {
            step1 = (targetA1 - a1) / glideSamples;
            step2 = (targetA2 - a2) / glideSamples;
        }
    }
}

/// A first-order section (bilinear designs).
private struct FirstOrder
{
    float b0 = 1;
    float b1 = 0;
    float a1 = 0;
    float x1 = 0;
    float y1 = 0;

    /// A high-pass with its corner at `hz`.
    static FirstOrder highPass(float hz, float sampleRate) @safe pure nothrow @nogc {
        const k = tan(pi * hz / sampleRate);
        const gain = 1.0f / (1.0f + k);
        return FirstOrder(gain, -gain, -(1.0f - k) / (1.0f + k));
    }

    /// A high shelf: unity at DC, `db` at Nyquist, the corner at `hz` (held below 0.45 × the
    /// rate).
    static FirstOrder highShelf(float hz, float db, float sampleRate) @safe pure nothrow @nogc {
        const g = dbToGain(db);
        const k = tan(pi * min(hz, 0.45f * sampleRate) / sampleRate);
        return FirstOrder((g + k) / (1.0f + k), (k - g) / (1.0f + k), (k - 1.0f) / (1.0f + k));
    }

    float process(float x) @safe pure nothrow @nogc {
        const y = b0 * x + b1 * x1 - a1 * y1;
        x1 = x;
        y1 = y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        x1 = 0;
        y1 = 0;
    }
}

/// One channel of the pedal.
private struct Voice
{
    // The chain (twin: the first pass's three, then the second's), then 8 Stage's parked one.
    AllPass[maximumSections] sections;
    FirstOrder toneHighPass;
    FirstOrder toneShelf;
    FirstOrder[2] loopHighPasses; // twin: one loop per pass
    float[2] feedback = 0; // each loop's z⁻¹
    float[ladderRungs] rungPositions = 0; // Rise / Fall: each section's place, in spacings …
    float[ladderRungs] rungWeights = 0; // … and how much of it is heard (0 at the ends)
    float held = 0; // Step: the sampled LFO

    /// Clears the signal; the designs stay.
    void clear() @safe pure nothrow @nogc {
        foreach (ref section; sections) {
            section.clear();
        }
        toneHighPass.clear();
        toneShelf.clear();
        foreach (ref filter; loopHighPasses) {
            filter.clear();
        }
        feedback[] = 0;
    }

    /// The filters that don't move: TONE, the loops' high-passes and 8 Stage's parked section.
    void design(ref const Voicing voicing, float sampleRate) @safe pure nothrow @nogc {
        toneHighPass = FirstOrder.highPass(voicing.toneHighPassHz, sampleRate);
        toneShelf = FirstOrder.highShelf(voicing.toneShelfHz, voicing.toneShelfDb, sampleRate);
        loopHighPasses[] = FirstOrder.highPass(voicing.loopHighPassHz, sampleRate);
        if (voicing.parked.hz > 0) {
            sections[voicing.sections.length].target(voicing.parked.hz, voicing.parked.q,
                                                     sampleRate, 0);
        }
    }

    /// The chain's sections at scale `scale`, reached in `glideSamples` samples (0: at once).
    void sweepTo(ref const Voicing voicing, float scale, float sampleRate, int glideSamples)
        @safe pure nothrow @nogc {
        const count = voicing.sections.length;
        foreach (i, section; voicing.sections) {
            sections[i].target(section.hz * scale, section.q, sampleRate, glideSamples);
            if (voicing.topology == Topology.twin) {
                sections[count + i].target(section.hz * scale, section.q, sampleRate, glideSamples);
            }
        }
    }

    /// Rise / Fall: the ladder at `position` (in spacings, 0–ladderRungs). Each section fades in
    /// over the bottom spacing and out over the top one, blended with its input, so one that
    /// wrapped round to the other end starts there at once, seated, unheard.
    void ladderTo(float position, float sampleRate, int glideSamples) @safe pure nothrow @nogc {
        foreach (i, ref section; sections[0 .. ladderRungs]) {
            // Rounded to float before the modulo, as the C++: DMD evaluates (i + position) % n
            // at extended precision (a size_t converts through the x87).
            float rung = i + position;
            rung %= ladderRungs;
            if (rung < 0) {
                rung += ladderRungs;
            }
            const wrapped = abs(rung - rungPositions[i]) > 0.5f * ladderRungs;
            rungPositions[i] = rung;
            const edge = clamp(min(rung, ladderRungs - rung), 0.0f, 1.0f);
            rungWeights[i] = edge * edge * (3.0f - 2.0f * edge);
            const hz = ladderBottomHz * exp2(ladderOctaves * rung);
            if (wrapped) {
                section.seat();
                section.target(hz, ladderQ, sampleRate, 0);
            } else {
                section.target(hz, ladderQ, sampleRate, glideSamples);
            }
        }
    }

    float process(float x, ref const Voicing voicing, float loopGain, float outputScale)
        @safe pure nothrow @nogc {
        const count = voicing.sections.length;
        float mixed = 0;
        final switch (voicing.topology) {
            case Topology.chain: {
                const input = x + loopGain * loopHighPasses[0].process(feedback[0]);
                float wet = input;
                foreach (ref section; sections[0 .. count]) {
                    wet = section.process(wet);
                }
                // 8 Stage's loop passes its parked section; its wet doesn't.
                feedback[0] = voicing.parked.hz > 0 ? sections[count].process(wet) : wet;
                mixed = voicing.dry * input + voicing.wet * wet;
                break;
            }
            case Topology.ladder: {
                const input = x + loopGain * loopHighPasses[0].process(feedback[0]);
                float wet = input;
                foreach (i, ref section; sections[0 .. ladderRungs]) {
                    wet += rungWeights[i] * (section.process(wet) - wet);
                }
                feedback[0] = wet;
                mixed = voicing.dry * input + voicing.wet * wet;
                break;
            }
            case Topology.twin: {
                float signal = x; // each pass's input, then its output
                foreach (pass; 0 .. 2) {
                    float wet = signal + loopGain * loopHighPasses[pass].process(feedback[pass]);
                    foreach (ref section; sections[pass * count .. (pass + 1) * count]) {
                        wet = section.process(wet);
                    }
                    feedback[pass] = wet;
                    signal = voicing.dry * signal + voicing.wet * wet;
                }
                mixed = signal;
                break;
            }
        }
        return outputScale * toneShelf.process(toneHighPass.process(mixed));
    }
}

/// The right voice's sweep against the left's: the same, or (the Stereo switch) half an LFO
/// cycle behind; in Rise and Fall, half a notch spacing.
private enum float sameSweep = 0;
private enum float halfCycle = 0.5f;

struct Phaser
{
    private float sampleRate = 0;
    private float glide = 0; // the Res glide's per-sample step
    private PhaserMode mode = PhaserMode.fourStage; // the mode the voices are designed for …
    private bool designed = false; // … at this rate
    private bool fresh = true; // the next control point sets the sections at once
    private float lfoPhase = 0; // 0–1
    private float ladderPosition = 0; // Rise / Fall, in spacings (0–ladderRungs)
    private float samplesToStep = 0; // Step: to the next sample-and-hold
    private float loopGain = 0; // k and s, gliding to Res
    private float outputScale = 1;
    // [0] the left (or mono) channel, [1] the right.
    private Voice[2] voices;
    private RightChannel right;
    // Mono blocks advance only the left voice: the right one takes its state before the next
    // stereo input's block (`right`) or expanded block (this; `right` leaves those alone).
    private bool rightStale = false;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        glide = cast(float)(1.0 - exp(-1.0 / (resGlideSeconds * rate)));
        designed = false;
        reset();
    }

    void reset() @safe nothrow @nogc {
        lfoPhase = 0;
        foreach (ref voice; voices) {
            voice.clear();
        }
        fresh = true;
        loopGain = 0;
        outputScale = 1;
        ladderPosition = 0;
        samplesToStep = 0;
        rightStale = false;
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in PhaserParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0)
    in (parameters.mode >= PhaserMode.min && parameters.mode <= PhaserMode.max)
    in (isFinite(parameters.rateHz) && isFinite(parameters.depthPercent) &&
        isFinite(parameters.resPercent)) {
        if (!parameters.enabled) {
            return;
        }
        if (right.needsSync(routing)) {
            syncRight();
        }
        enter(parameters.mode);
        final switch (routing) {
            case Routing.mono:
                rightStale = true;
                render(voicingOf(mode), left, null, sameSweep, parameters);
                rightBuffer[] = left[];
                break;
            case Routing.stereo:
                rightStale = false;
                render(voicingOf(mode), left, rightBuffer, sameSweep, parameters);
                break;
            case Routing.expand:
                if (rightStale) {
                    syncRight();
                }
                rightBuffer[] = left[];
                render(voicingOf(mode), left, rightBuffer, halfCycle, parameters);
                break;
        }
    }

    private void syncRight() @safe pure nothrow @nogc {
        voices[1] = voices[0];
        rightStale = false;
    }

    /// A new mode starts from rest, its fixed filters designed for it.
    private void enter(PhaserMode newMode) @safe pure nothrow @nogc {
        if (newMode == mode && designed) {
            return;
        }
        mode = newMode;
        foreach (ref voice; voices) {
            voice.clear();
            voice.design(voicingOf(mode), sampleRate);
        }
        fresh = true;
        loopGain = 0;
        outputScale = 1;
        samplesToStep = 0;
        designed = true;
    }

    /// Runs `left` through the left voice and, unless `rightBuffer` is null, `rightBuffer`
    /// through the right one, its sweep `rightOffset` on.
    private void render(ref const Voicing voicing, float[] left, float[] rightBuffer,
        float rightOffset, in PhaserParameters parameters) @safe pure nothrow @nogc {
        const voiceCount = rightBuffer is null ? 1 : 2;
        const rate = max(parameters.rateHz, 0.0f);
        const sweep = Sweep(voicing, parameters.depthPercent / 100.0f, rate);
        const res = clamp(parameters.resPercent / cast(float) ranges.phaserFeedback.maximum, 0.0f,
                          1.0f);
        const targetLoopGain = knobMap(clockPositions, resLoopGains, res) / resLoopGains[$ - 1] *
                               voicing.fullResLoopGain;
        const targetScale =
            1.0f - (1.0f - voicing.fullResScale) * targetLoopGain / voicing.fullResLoopGain;
        for (size_t start = 0; start < left.length; start += controlInterval) {
            const end = min(start + controlInterval, left.length);
            control(voicing, sweep, rate, voiceCount, rightOffset, cast(int)(end - start));
            foreach (i; start .. end) {
                loopGain += glide * (targetLoopGain - loopGain);
                outputScale += glide * (targetScale - outputScale);
                left[i] = voices[0].process(left[i], voicing, loopGain, outputScale);
                if (voiceCount == 2) {
                    rightBuffer[i] = voices[1].process(rightBuffer[i], voicing, loopGain,
                                                       outputScale);
                }
            }
        }
    }

    /// Advances the clocks by `samples`, then points the voices' sections at where they are.
    private void control(ref const Voicing voicing, ref const Sweep sweep, float rateHz,
        size_t voiceCount, float rightOffset, int samples) @safe pure nothrow @nogc
    in (samples > 0 && samples <= controlInterval) {
        const glideSamples = fresh ? 0 : samples;
        fresh = false;
        const cycles = cast(float) samples * rateHz / sampleRate;
        lfoPhase += cycles;
        lfoPhase -= floor(lfoPhase);
        final switch (mode) {
            case PhaserMode.rise:
            case PhaserMode.fall:
                // One spacing per LFO cycle.
                ladderPosition += mode == PhaserMode.rise ? cycles : -cycles;
                ladderPosition -= ladderRungs * floor(ladderPosition / ladderRungs);
                foreach (c, ref voice; voices[0 .. voiceCount]) {
                    voice.ladderTo(ladderPosition + c * rightOffset, sampleRate, glideSamples);
                }
                break;
            case PhaserMode.step: {
                const hold = stepHoldMs(rateHz) * sampleRate / 1000.0f;
                samplesToStep = min(samplesToStep - samples, hold);
                const sampling = samplesToStep <= 0 || glideSamples == 0;
                if (samplesToStep <= 0) {
                    samplesToStep += hold;
                }
                foreach (c, ref voice; voices[0 .. voiceCount]) {
                    if (sampling) {
                        voice.held = triangle(lfoPhase + c * rightOffset);
                    }
                    voice.sweepTo(voicing, sweep.scale(voice.held), sampleRate, glideSamples);
                }
                break;
            }
            case PhaserMode.fourStage:
            case PhaserMode.eightStage:
            case PhaserMode.tenStage:
            case PhaserMode.twelveStage:
                foreach (c, ref voice; voices[0 .. voiceCount]) {
                    const tri = triangle(lfoPhase + c * rightOffset);
                    voice.sweepTo(voicing, sweep.scale(tri), sampleRate, glideSamples);
                }
                break;
        }
    }
}

@safe unittest {
    // Disabled leaves the buffers alone; a block split at a control point renders as one block.
    PhaserParameters parameters = {
        enabled: false, mode: PhaserMode.twelveStage, rateHz: 3, depthPercent: 80, resPercent: 60
    };
    Phaser whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    float[480] a = void;
    foreach (i, ref x; a) {
        x = (i % 97) / 64.0f - 0.75f;
    }
    float[480] b = a;
    float[480] ar = 0;
    float[480] br = 0;
    whole.process(a[], ar[], Routing.stereo, parameters);
    assert(a == b && ar == br);

    parameters.enabled = true;
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 10 * controlInterval], br[0 .. 10 * controlInterval], Routing.mono,
                  parameters);
    split.process(b[10 * controlInterval .. $], br[10 * controlInterval .. $], Routing.mono,
                  parameters);
    assert(a == b && ar == br && a == ar);
}

@safe unittest {
    // A stereo input with equal channels renders each one as the mono path does, in every mode.
    import std.traits : EnumMembers;
    foreach (mode; EnumMembers!PhaserMode) {
        const PhaserParameters parameters = {
            enabled: true, mode: mode, rateHz: 5, depthPercent: 70, resPercent: 80
        };
        Phaser mono, stereo;
        mono.prepare(44_100);
        stereo.prepare(44_100);
        float[300] monoLeft = void;
        foreach (i, ref x; monoLeft) {
            x = (i % 53) / 32.0f - 0.8f;
        }
        float[300] monoRight = 0;
        float[300] stereoLeft = monoLeft;
        float[300] stereoRight = monoLeft;
        mono.process(monoLeft[], monoRight[], Routing.mono, parameters);
        stereo.process(stereoLeft[], stereoRight[], Routing.stereo, parameters);
        assert(stereoLeft == monoLeft && stereoRight == monoLeft && monoRight == monoLeft);
    }
}
