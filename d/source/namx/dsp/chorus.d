module namx.dsp.chorus;

import namx.dsp.core : DelayLine, RightChannel, Routing, dbToGain, referenceDbfs, stepForCorner;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : BiquadChain, BiquadChainState, FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog;
import namx.dsp.math : floatPi, cos, expm1, log;
import std.algorithm : clamp, max, min;
import std.math : abs, isFinite;

/// The Chorus: a model of a Boss CE-5 Chorus Ensemble, fitted to captures of a real one
/// (captures/boss/ce-5/README.md, Ce5Chorus.h; refitted 2026-11-10 to the focused sessions:
/// the chorus alone cancels against the pedal's to −28 … −31 dB with the sweep moving). A
/// digital chorus:
///
///     x'   = clip(x)                                 the input converter, dry and wet
///     dry  = dryGain · x'                            +0.35 dB over bypass
///     wet  = lowCut( clipWet( High · Low · top( Level · x'(t − d(t)) ) ) )
///     d(t) = low + swing · (e^(bend·v) − 1) / (e^bend − 1)
///                                       v: a 0–1 triangle, its sides rounded a little
///     mono out = dry + wet                           the pedal's mono output
///     stereo out = dry + wet | dry + wet'            wet' on a sweep half a cycle behind
///
/// The stereo is ours, each side alone the mono pedal (the pedal's own is chorus | dry, a
/// chorus only once two speakers mix in the room). The delay's minimum, swing and bend come
/// from Depth; Rate scales the swing and the bend and shifts the minimum. The pedal delays its
/// dry by 0.98 ms (converter latency); here the dry is undelayed and the wet's delays are
/// taken relative to it. The Low Cut is a resonant low shelf and the High Cut a first-order
/// low-pass, both on the chorus sound only.
///
/// The knobs are plain curves over the pedal's range, not its knobs' positions: Depth is
/// linear in the sweep's swing, the minimum and the bend following along the pedal's path;
/// Level is the chorus re the dry; the cuts are where the chorus is 3 dB down.
struct ChorusParameters
{
    bool enabled = false;
    /// The Stereo switch: the mono pedal on each side, the right sweep half a cycle behind.
    bool stereo = false;
    /// The pedal's Rate at 7:00 and 5:00.
    @Knob("Rate", pedalRateHz[0], pedalRateHz[$ - 1], "Hz", Taper.logarithmic) float rateHz = 1;
    /// Linear in the swing; the default is the pedal's 12:00.
    @Knob("Depth", 0, 100, "%") float depthPercent = 58;
    /// The chorus re the dry (the pedal's E.Level range); the bottom is off. The default is
    /// the pedal's 12:00.
    @Knob("Level", levelOffDb, 2.4, "dB") float levelDb = -10.8;
    /// The chorus's cuts; at the outer end each is off.
    @Knob("Low Cut", lowCutPointsHz[$ - 1], lowCutPointsHz[0], "Hz", Taper.logarithmic)
    float lowCutHz = lowCutPointsHz[$ - 1];
    @Knob("High Cut", 640, highCutOffHz, "Hz", Taper.logarithmic)
    float highCutHz = highCutOffHz; /// ditto
}

private enum dryGainDb = 0.35f;
private enum dryLatencyMs = 0.98f;
/// The tone filters' own group delay at 1–5 kHz (the pedal's wall is linear-phase, its delay
/// part of the measured ones): taken off the wet's delays so the spacing stays the pedal's.
private enum toneDelayMs = 0.039f;
private enum inputCeilingDb = 1.18f; // re referenceDbfs
/// After Level: 1.02 dB under the wet's level at E.Level 5:00 with the reference in.
private enum wetCeilingDb = 2.70f - 1.02f;
/// Level at its bottom: no chorus.
private enum levelOffDb = -24.0f;

/// The sweep, read from a probe tone under the guitar (2026-11-10) and October's held tones:
///
///     u     a triangle: 1 at phase 0, down to 0 at `duty`, back up to 1
///     v     = (1 − rounding) · u + rounding · (1 − cos πu) / 2
///     delay = low + swing · (e^(bend·v) − 1) / (e^bend − 1)
///
/// A corner at the bottom as at the top (the delay's speed — the pitch — jumps at both), the
/// sides bowed. Within 3–7 µs of the pedal at every Rate and Depth captured.
private enum rounding = 0.25f;

/// Depth on the pedal's knob (`clockPositions`), at Rate 12:00 (0.86 Hz): the delay's minimum
/// and swing (ms, re the input) and the bend.
private static immutable float[5] delayMinimumMs = [6.359f, 6.076f, 5.834f, 5.724f, 5.692f];
private static immutable float[5] swingMs = [0.032f, 0.597f, 1.399f, 2.089f, 2.377f];
private static immutable float[5] bend = [0.0f, 0.153f, 0.425f, 0.564f, 0.606f];

/// The pedal's Rate knob (Hz at `clockPositions`).
private static immutable float[5] pedalRateHz = [0.250f, 0.375f, 0.858f, 2.515f, 5.934f];

/// What the rate does to the sweep, re 0.86 Hz, at `pedalRateHz` (log-Hz interpolation, flat
/// outside): the swing and the bend scale, the minimum shifts (ms), the triangle's falling
/// share changes. Measured at Depth 12:00 (used from there down) and at 5:00; Depth blends
/// the two in between.
private static immutable float[5] swingScaleMid = [1.180f, 1.109f, 1.0f, 0.929f, 0.904f];
private static immutable float[5] swingScaleFull = [1.102f, 1.062f, 1.0f, 0.954f, 0.937f];
private static immutable float[5] bendScaleMid = [1.329f, 1.195f, 1.0f, 0.861f, 0.816f];
private static immutable float[5] bendScaleFull = [1.472f, 1.280f, 1.0f, 0.841f, 0.790f];
private static immutable float[5] minimumShiftMsMid = [-0.117f, -0.072f, 0.0f, 0.070f, 0.066f];
private static immutable float[5] minimumShiftMsFull = [-0.231f, -0.142f, 0.0f, 0.144f, 0.144f];
private static immutable float[5] duty = [0.500f, 0.513f, 0.5295f, 0.539f, 0.542f];

/// The wet's tone, re 1 kHz, fitted to the chorus-alone output with the delay standing still
/// (tools/capture/ce5/tone.py). Two parts, the wet clip between them:
///  - the top, before the clip: flat to 8 kHz, then the wall (−4 dB at 11 kHz, −14 at 12.5,
///    −24 at 14; within 0.3 dB to 11 kHz);
///  - the low cut, after it: a fourth-order high-pass (−6 dB at 63 Hz, −17 at 40) with a
///    +1.3 dB bump at 125 Hz.
private static immutable FilterSection[5] topTone = [
    FilterSection(FilterKind.lowPass, 14_567.3f, 0.300f),
    FilterSection(FilterKind.lowPass, 9219.0f, 1.832f),
    FilterSection(FilterKind.lowPass, 12_249.7f, 2.120f),
    FilterSection(FilterKind.lowPass, 17_379.0f, 0.300f),
    FilterSection(FilterKind.peak, 8688.2f, 6.852f, -3.53f),
];
private static immutable FilterSection[2] outputLowCut = [
    FilterSection(FilterKind.highPass, 90.5f, 1.072f),
    FilterSection(FilterKind.highPass, 37.3f, 0.616f),
];

/// The pedal's Low knob: a low shelf, Q 1.12 at every position (the floor deepens and the
/// corner rises as the knob turns down). Fully clockwise it's flat.
private enum lowQ = 1.12f;
private static immutable float[5] lowHz = [314.5f, 298.0f, 188.7f, 102.9f, 102.9f];
private static immutable float[5] lowGainDb = [-40.9f, -40.7f, -26.6f, -6.0f, 0.0f];

/// The pedal's High knob: a first-order low-pass and a small broadband drop. Fully clockwise
/// it's flat; between 3:00 and 5:00 the corner rises to 24 kHz.
private static immutable float[5] highHz = [639.2f, 1241.1f, 3418.8f, 9463.4f, 24_000.0f];
private static immutable float[5] highGainDb = [-1.78f, -0.90f, -0.17f, 0.01f, 0.0f];

/// Where the chorus's bass is 3 dB down, per position of the pedal's Low knob (from the shelf
/// above). From 5:00 to 3:00 the pedal's cut is a shelf at 103 Hz that only deepens: that
/// stretch runs from 50 Hz (off) to 103 Hz here.
private static immutable float[9] lowCutPositions =
    [0.0f, 0.2f, 0.3f, 0.4f, 0.5f, 0.6f, 0.7f, 0.8f, 1.0f];
private static immutable float[9] lowCutPointsHz =
    [771.0f, 726.0f, 547.0f, 412.0f, 312.0f, 214.0f, 150.0f, 103.0f, 50.0f];
/// From here up the High Cut is open.
private enum highCutOffHz = 20_000.0f;

/// The longest delay the sweep reads, with room: the deepest swing's top is ~8.1 ms.
private enum maximumDelayMs = 30.0f;

/// y at `x` on a table of points monotonic either way, interpolated in the logarithm of x
/// and held at the ends.
private float atLogOf(size_t n)(ref const float[n] xs, ref const float[n] ys, float x)
    @safe pure nothrow @nogc {
    const rising = xs[n - 1] > xs[0];
    size_t i = 0;
    while (i + 2 < n && (rising ? x > xs[i + 1] : x < xs[i + 1])) {
        ++i;
    }
    const t = clamp((log(x) - log(xs[i])) / (log(xs[i + 1]) - log(xs[i])), 0.0f, 1.0f);
    return ys[i] + t * (ys[i + 1] - ys[i]);
}

/// The pedal's Depth position (0–1 of its rotation) whose swing is `depth` (0–1) of the way
/// from the least to the most.
private float pedalDepth(float depth) @safe pure nothrow @nogc {
    const swing = swingMs[0] + clamp(depth, 0.0f, 1.0f) * (swingMs[$ - 1] - swingMs[0]);
    size_t i = 0;
    while (i + 2 < swingMs.length && swing > swingMs[i + 1]) {
        ++i;
    }
    const t = (swing - swingMs[i]) / (swingMs[i + 1] - swingMs[i]);
    return clockPositions[i] + t * (clockPositions[i + 1] - clockPositions[i]);
}

/// The pedal's Low position for a low cut at `hz`.
private float lowPosition(float hz) @safe pure nothrow @nogc {
    return atLogOf(lowCutPointsHz, lowCutPositions,
        clamp(hz, lowCutPointsHz[$ - 1], lowCutPointsHz[0]));
}

/// The pedal's High position for a high cut at `hz` (highCutOffHz and up: open).
private float highPosition(float hz) @safe pure nothrow @nogc {
    if (hz >= highCutOffHz) {
        return 1.0f;
    }
    return atLogOf(highHz, clockPositions, max(hz, highHz[0]));
}

/// A curve given at `pedalRateHz`, at `hz` (log-Hz interpolation, flat outside).
private float atRate(ref const float[5] curve, float hz) @safe pure nothrow @nogc {
    const x = log(max(hz, 1e-3f));
    if (x <= log(pedalRateHz[0])) {
        return curve[0];
    }
    foreach (i; 0 .. pedalRateHz.length - 1) {
        const a = log(pedalRateHz[i]);
        const b = log(pedalRateHz[i + 1]);
        if (x <= b) {
            return curve[i] + (x - a) / (b - a) * (curve[i + 1] - curve[i]);
        }
    }
    return curve[$ - 1];
}

/// The delay (ms, re the dry) at an LFO phase, for one Depth and Rate.
private struct Sweep
{
    float lowMs = 0; // the bottom of the swing
    float swingMs = 0;
    float bend = 0;
    float bendNorm = 1; // 1 / (e^bend − 1); 0: no bend
    float duty = 0.5f; // the share of the cycle the delay falls for

    /// `position`: the pedal's Depth position.
    this(float position, float rateHz) @safe pure nothrow @nogc {
        // Above Depth 12:00 the rate's effect moves from the 12:00 curves to the 5:00 ones.
        const full = clamp((position - 0.5f) / 0.5f, 0.0f, 1.0f);
        float blended(ref const float[5] mid, ref const float[5] top) {
            return atRate(mid, rateHz) + full * (atRate(top, rateHz) - atRate(mid, rateHz));
        }
        swingMs = knobMap(clockPositions, .swingMs, position) *
                  blended(swingScaleMid, swingScaleFull);
        bend = knobMap(clockPositions, .bend, position) * blended(bendScaleMid, bendScaleFull);
        bendNorm = abs(bend) > 1e-4f ? 1.0f / expm1(bend) : 0.0f;
        // The shift belongs to the swing: none without one (Depth at its bottom stands still).
        const shift = blended(minimumShiftMsMid, minimumShiftMsFull) * min(1.0f, position / 0.5f);
        lowMs = knobMap(clockPositions, delayMinimumMs, position) + shift - dryLatencyMs -
                toneDelayMs;
        duty = atRate(.duty, rateHz);
    }

    float delayMs(float phase) const @safe pure nothrow @nogc {
        const u = phase < duty ? 1.0f - phase / duty : (phase - duty) / (1.0f - duty);
        const v = (1.0f - rounding) * u + rounding * (0.5f - 0.5f * cos(floatPi * u));
        return lowMs + swingMs * (bendNorm > 0.0f ? expm1(bend * v) * bendNorm : v);
    }
}

/// The wet's filters at one sample rate: the fixed top and low cut, the Low and High Cut as
/// set.
private struct Tone
{
    BiquadChain!5 top;
    BiquadChain!2 lowCut;
    BiquadChain!1 low;
    float highCoefficient = 1; // one-pole; 1 = flat
    float highGain = 1;
    float lowDesignedFor = -1; // the pedal positions `low` / highCoefficient are set for
    float highDesignedFor = -1;

    void prepare(double sampleRate) @safe nothrow @nogc {
        top.design(topTone[], sampleRate);
        lowCut.design(outputLowCut[], sampleRate);
        lowDesignedFor = -1;
        highDesignedFor = -1;
    }

    /// Redesigns only what a knob moved (audio thread, allocation-free).
    void setKnobs(float lowKnob, float highKnob, double sampleRate) @safe nothrow @nogc {
        if (lowKnob != lowDesignedFor) {
            lowDesignedFor = lowKnob;
            const FilterSection[1] shelf = [
                FilterSection(FilterKind.lowShelf, knobMapLog(clockPositions, lowHz, lowKnob),
                              lowQ, knobMap(clockPositions, lowGainDb, lowKnob)),
            ];
            // Unity far above the shelf, so its floor and resonance stay where measured.
            low.design(shelf[], sampleRate, 16_000);
        }
        if (highKnob != highDesignedFor) {
            highDesignedFor = highKnob;
            highCoefficient = highKnob >= 1
                                  ? 1.0f
                                  : stepForCorner(knobMapLog(clockPositions, highHz, highKnob),
                                                  sampleRate);
            highGain = dbToGain(knobMap(clockPositions, highGainDb, highKnob));
        }
    }
}

/// One side's wet-filter state.
private struct ToneState
{
    BiquadChainState!5 top;
    BiquadChainState!2 lowCut;
    BiquadChainState!1 low;
    float high = 0;

    /// The wet up to its clip: the wall, the Low Cut, the High Cut.
    float beforeClip(float x, ref const Tone filters) @safe pure nothrow @nogc {
        const shaped = low.process(top.process(x, filters.top), filters.low);
        high += filters.highCoefficient * (shaped - high);
        return filters.highGain * high;
    }

    /// After the clip: the output's low cut.
    float afterClip(float x, ref const Tone filters) @safe pure nothrow @nogc {
        return lowCut.process(x, filters.lowCut);
    }
}

@Id("chorus")
struct Chorus
{
    alias Parameters = ChorusParameters;
    enum stereoOutput = StereoOutput.switchable;

    private struct Channel
    {
        private float[] storage;
        DelayLine line;
        ToneState tone;

        void prepare(size_t length) @safe nothrow {
            storage = new float[length];
            line = DelayLine(storage);
        }

        void reset() @safe nothrow @nogc {
            line.clear();
            tone = ToneState.init;
        }
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        Sweep sweep;
        float level;
        float inputCeiling;
        float wetCeiling;
        float dryGain;
        float fs;
        double phaseStep;
    }

    private double sampleRate = 0;
    /// One LFO for both channels. Double: a float's steps near 1 are 6e-8, 1 % of a slow
    /// sweep's increment per sample.
    private double lfoPhase = 0;
    private Tone tone;
    private Channel[2] channels;
    private RightChannel!() rightChannel;
    /// The right side's filters haven't run (mono blocks): an expanded block starts them from
    /// the left's.
    private bool rightToneStale = false;

    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = rate;
        const length = cast(size_t)(maximumDelayMs * rate / 1000.0f) + 4;
        foreach (ref channel; channels) {
            channel.prepare(length);
        }
        tone.prepare(rate);
        reset();
    }

    void reset() @safe nothrow @nogc {
        foreach (ref channel; channels) {
            channel.reset();
        }
        rightChannel.reset();
        rightToneStale = false;
        lfoPhase = 0;
    }

    void process(float[] left, float[] right, Routing routing, in ChorusParameters parameters)
        @safe nothrow @nogc
    in (left.length == right.length && sampleRate > 0) {
        if (!parameters.enabled) {
            return;
        }
        if (rightChannel.needsSync(routing)) {
            channels[1].line.copyFrom(channels[0].line);
            channels[1].tone = channels[0].tone;
        }
        const block = configure(parameters);
        final switch (routing) {
            case Routing.mono:
                rightToneStale = true;
                foreach (i, ref sample; left) {
                    sample = pedal(channels[0], sample, cast(float) lfoPhase, block);
                    right[i] = sample;
                    advance(block);
                }
                break;
            case Routing.stereo:
                // The mono pedal on each channel, one LFO.
                rightToneStale = false;
                foreach (i, ref sample; left) {
                    const phase = cast(float) lfoPhase;
                    sample = pedal(channels[0], sample, phase, block);
                    right[i] = pedal(channels[1], right[i], phase, block);
                    advance(block);
                }
                break;
            case Routing.expand:
                // The mono pedal on each side, from one line: the right side's sweep half a
                // cycle behind.
                if (rightToneStale) {
                    channels[1].tone = channels[0].tone;
                    rightToneStale = false;
                }
                foreach (i, ref sample; left) {
                    const phase = cast(float) lfoPhase;
                    const dry = this.dry(channels[0], sample, block);
                    const rightPhase = phase >= 0.5f ? phase - 0.5f : phase + 0.5f;
                    sample = dry + wet(channels[0].line, channels[0].tone, phase, block);
                    right[i] = dry + wet(channels[0].line, channels[1].tone, rightPhase, block);
                    advance(block);
                }
                break;
        }
    }

    private Block configure(in ChorusParameters parameters) @safe nothrow @nogc {
        Block block;
        block.fs = cast(float) sampleRate;
        block.sweep = Sweep(pedalDepth(parameters.depthPercent / 100.0f), parameters.rateHz);
        block.phaseStep = cast(double) parameters.rateHz / sampleRate;
        block.level = parameters.levelDb <= levelOffDb
                          ? 0.0f
                          : dbToGain(parameters.levelDb + dryGainDb);
        block.inputCeiling = dbToGain(referenceDbfs + inputCeilingDb);
        block.wetCeiling = dbToGain(referenceDbfs + wetCeilingDb);
        block.dryGain = dbToGain(dryGainDb);
        tone.setKnobs(lowPosition(parameters.lowCutHz), highPosition(parameters.highCutHz),
            sampleRate);
        return block;
    }

    private void advance(ref const Block block) @safe pure nothrow @nogc {
        lfoPhase += block.phaseStep;
        if (lfoPhase >= 1.0) {
            lfoPhase -= 1.0;
        }
    }

    /// The input, clipped, into `channel`'s line; its dry share.
    private static float dry(ref Channel channel, float x, ref const Block block)
        @safe nothrow @nogc {
        const input = clamp(x, -block.inputCeiling, block.inputCeiling);
        channel.line.push(input);
        return block.dryGain * input;
    }

    /// The chorus read from `line` at `phase`, through one side's filters and the wet clip.
    private float wet(ref const DelayLine line, ref ToneState state, float phase,
        ref const Block block) const @safe nothrow @nogc {
        const delayed = line.interpolate(block.sweep.delayMs(phase) * block.fs / 1000.0f);
        const clipped = clamp(state.beforeClip(block.level * delayed, tone), -block.wetCeiling,
            block.wetCeiling);
        return state.afterClip(clipped, tone);
    }

    /// The mono pedal on one channel: dry and wet together.
    private float pedal(ref Channel channel, float x, float phase, ref const Block block)
        const @safe nothrow @nogc {
        const dry = this.dry(channel, x, block);
        return dry + wet(channel.line, channel.tone, phase, block);
    }
}

@safe unittest {
    // Split blocks change nothing; in stereo the two sides differ (the sweeps half a cycle
    // apart).
    Chorus whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    ChorusParameters parameters = {enabled: true, rateHz: 2, depthPercent: 80};
    float[600] a = void, ar = 0, b = void, br = 0;
    foreach (i, ref x; a) {
        x = (i % 50) / 50.0f - 0.5f;
    }
    b[] = a[];
    whole.process(a[], ar[], Routing.expand, parameters);
    split.process(b[0 .. 250], br[0 .. 250], Routing.expand, parameters);
    split.process(b[250 .. $], br[250 .. $], Routing.expand, parameters);
    assert(a == b && ar == br && a != ar);
}

@safe unittest {
    // Level at its bottom is off: the dry alone, 0.35 dB over the input.
    Chorus chorus;
    chorus.prepare(48_000);
    ChorusParameters parameters = {enabled: true, levelDb: levelOffDb};
    float[64] left = 0.1f, right = 0;
    chorus.process(left[], right[], Routing.mono, parameters);
    assert(left[$ - 1] == dbToGain(dryGainDb) * 0.1f && left == right);
}
