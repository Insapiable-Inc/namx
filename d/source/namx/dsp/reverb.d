module namx.dsp.reverb;

import namx.dsp.core : Routing, dbToGain, stepForTime;
import namx.dsp.filters : Biquad, BiquadChain, BiquadChainState, FilterKind, FilterSection,
    butterworthQ;
import namx.dsp.grainshifter : GrainShifter;
import namx.dsp.knobs : clockPositions, knobMap;
import namx.dsp.math : exp;
import namx.dsp.rv6early : EarlyResponse;
import namx.dsp.rv6tanks : Spring, Tank, TankShape, Wet;
import namx.dsp.rv6voicings : ShimmerShape, ShimmerVoicing, SpringVoicing, TankVoicing, Voicing;
import namx.dsp.effect : Id, Knob, StereoOutput;
import voicings = namx.dsp.rv6voicings;
import std.math : sqrt, SQRT2, isFinite;

/// The Reverb: models of a Boss RV-6's Modulate, Spring, Plate, Hall, Room and Shimmer modes,
/// fitted to captures of a real one (2026-10-31 and 2026-11-01; the study is
/// captures/boss/rv-6/README.md, the C++ Rv6Reverb.h and ReverbProcessor.h). The pedal's frame
/// is the same in every mode:
///
///     out = dry + Level · Tone( colour(tank(in)) + start(in) )
///
/// The dry is the analog bypass: unity, no delay. Level is the wet's gain, ∝ the knob's square
/// (7:00 off, 12:00 −12 dB re 5:00); Tone one tilt after the tank — a low shelf, a dip near
/// 4 kHz, a high shelf — its gains interpolated between the five measured positions; Time the
/// tank's RT60 at 1 kHz by the mode's five-point law (7:00 to 9:00 barely moves it), the
/// frequency shape of noon, and the wet scaled so its energy stays where the pedal keeps it.
/// The colour is the mode's EQ; the start the pedal's measured first few hundred milliseconds
/// less the tank's own over them, so that tank plus start is the pedal there (Room, Hall, Plate
/// and Spring: rv6early.d).
///
/// Room, Hall, Plate, Modulate and Shimmer are feedback delay networks (rv6tanks.d: 16 lines,
/// Hadamard feedback, a three-band loss per line), Hall's and Room's with a second, slower tank
/// under the first for the bend in the pedal's decay; Modulate and Shimmer move their lines with
/// the pedal's one LFO (1.35 Hz). Shimmer's octave is fed forward and climbs through the tank's
/// recirculation, Tone setting how much (rv6voicings.ShimmerShape). Spring is a dispersive
/// model: springs whose loops run through chains of stretched all-passes, so every echo is a
/// chirp rising to the pedal's transition near 3.5 kHz. The fits are in rv6voicings.d.
///
/// The pedal's input is mono: a stereo input is summed. Its outputs A and B are decorrelated:
/// they are the effect's stereo output, or are summed at equal power for a mono one.
enum ReverbType : ubyte
{
    // The preset key reverb/type's values (append only). 0–2 were NAM-X's own Plate, Hall and
    // Room until 2026-11-03; an old preset's load as the RV-6's.
    modulate = 3,
    spring,
    plate,
    hall,
    room,
    shimmer,
}

struct ReverbParameters
{
    bool enabled = false;
    ReverbType type = ReverbType.plate;
    /// The pedal's knobs, 0–100 % = 7:00–5:00 (the preset keys roomSize, damping and mix).
    @Knob("Time", 0, 100, "%") float timePercent = 50;
    @Knob("Tone", 0, 100, "%") float tonePercent = 50; /// ditto
    @Knob("Level", 0, 100, "%") float levelPercent = 30; /// ditto
}

/// The wet's level glides to the knobs' over ~20 ms.
private enum float levelGlideSeconds = 0.02f;

/// A and B are decorrelated: a mono output sums them at equal power.
private enum float equalPower = SQRT2 / 2;

@Id("reverb")
struct Reverb
{
    alias Parameters = ReverbParameters;
    enum stereoOutput = StereoOutput.always;

    private float sampleRate = 0;
    private TankMode modulate;
    private SpringMode spring;
    private TankMode plate;
    private TankMode hall;
    private TankMode room;
    private ShimmerMode shimmer;
    private ReverbType activeType = ReverbType.plate;
    private bool configured; // the knobs applied since prepare(): the level then starts there
    private float lastTime = float.nan;
    private float lastTone = float.nan;
    private float timeGain = 1;
    private float level = 0; // the wet's, gliding to targetLevel
    private float targetLevel = 0;
    private float glide = 1;
    private BiquadChain!3 toneChain;
    private BiquadChainState!3[2] toneStates;

    /// Prepares every mode, so that changing modes never allocates: their tanks, colours and
    /// measured starts (the tanks' own responses rendered, the kernels resampled to `rate`):
    /// ~50 ms at 48 kHz, the kernels' own rate, and 150–300 ms at 44.1 and 96 kHz.
    void prepare(double rate) @safe nothrow
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        modulate.prepare(sampleRate, voicings.modulate);
        spring.prepare(sampleRate, voicings.spring);
        plate.prepare(sampleRate, voicings.plate);
        hall.prepare(sampleRate, voicings.hall);
        room.prepare(sampleRate, voicings.room);
        shimmer.prepare(sampleRate, voicings.shimmer);
        glide = stepForTime!float(levelGlideSeconds, sampleRate);
        configured = false;
        lastTime = float.nan;
        lastTone = float.nan;
        reset();
    }

    void reset() @safe nothrow @nogc {
        modulate.reset();
        spring.reset();
        plate.reset();
        hall.reset();
        room.reset();
        shimmer.reset();
        foreach (ref state; toneStates) {
            state.reset();
        }
        level = targetLevel;
    }

    void process(float[] left, float[] right, Routing routing, in ReverbParameters parameters)
        @safe nothrow @nogc
    in (left.length == right.length && sampleRate > 0)
    in (parameters.type >= ReverbType.min && parameters.type <= ReverbType.max)
    in (isFinite(parameters.timePercent) && isFinite(parameters.tonePercent) &&
        isFinite(parameters.levelPercent)) {
        if (!parameters.enabled) {
            return;
        }
        if (parameters.type != activeType) {
            // A fresh tank, no stale tail from the last mode; the level glides from that mode's.
            activeType = parameters.type;
            reset();
            lastTime = float.nan;
            lastTone = float.nan;
        }
        final switch (activeType) {
            case ReverbType.modulate:
                run(modulate, left, right, routing, parameters);
                break;
            case ReverbType.spring:
                run(spring, left, right, routing, parameters);
                break;
            case ReverbType.plate:
                run(plate, left, right, routing, parameters);
                break;
            case ReverbType.hall:
                run(hall, left, right, routing, parameters);
                break;
            case ReverbType.room:
                run(room, left, right, routing, parameters);
                break;
            case ReverbType.shimmer:
                run(shimmer, left, right, routing, parameters);
                break;
        }
    }

    /// The pedal's mono input (a stereo input summed) through `mode` and the frame, A and B out.
    private void run(Mode)(ref Mode mode, float[] left, float[] right, Routing routing,
        in ReverbParameters parameters) {
        applyKnobs(mode, parameters);
        enum tilted = !is(Mode == ShimmerMode); // Tone sets Shimmer's octave instead
        const stereoInput = routing == Routing.stereo;
        const stereoOutput = routing != Routing.mono;
        foreach (i, ref sample; left) {
            const dryLeft = sample;
            const dryRight = stereoInput ? right[i] : sample;
            const input = stereoInput ? 0.5f * (dryLeft + dryRight) : dryLeft;
            const wet = frame!tilted(mode.process(input));
            if (stereoOutput) {
                sample = dryLeft + wet.a;
                right[i] = dryRight + wet.b;
            } else {
                sample = dryLeft + equalPower * (wet.a + wet.b);
                right[i] = sample;
            }
        }
    }

    /// The knobs, per block: Time and Tone only when they move.
    private void applyKnobs(Mode)(ref Mode mode, in ReverbParameters parameters) {
        const time = parameters.timePercent / 100.0f;
        if (time != lastTime) {
            lastTime = time;
            const rt60 = mode.voicing.rt60At(time);
            mode.setTime(time, rt60);
            timeGain = mode.voicing.timeGain(time, rt60);
        }
        const tone = parameters.tonePercent / 100.0f;
        if (tone != lastTone) {
            lastTone = tone;
            static if (is(Mode == ShimmerMode)) {
                mode.setTone(tone);
            } else {
                designTone(tone);
            }
        }
        const x = parameters.levelPercent / 100.0f / 0.5f;
        targetLevel = x * x * dbToGain(mode.voicing.levelDb) * timeGain;
        if (!configured) {
            level = targetLevel;
            configured = true;
        }
    }

    private void designTone(float tone) @safe nothrow @nogc {
        foreach (i, band; voicings.tone) {
            const gainDb = knobMap(clockPositions, band.gainDb, tone);
            toneChain.sections[i] = Biquad.design(FilterSection(band.kind, band.hz, band.q, gainDb),
                                                  sampleRate);
        }
        toneChain.count = voicings.tone.length;
        toneChain.gain = 1; // the tone's own level is part of the measured curves
    }

    /// Level, and (`tilted`) Tone, on a mode's wet.
    private Wet frame(bool tilted)(Wet wet) {
        level += glide * (targetLevel - level);
        static if (tilted) {
            wet.a = toneStates[0].process(wet.a, toneChain);
            wet.b = toneStates[1].process(wet.b, toneChain);
        }
        return Wet(level * wet.a, level * wet.b);
    }
}

/// The slower tanks' lines, and Shimmer's longer tank's, re the tank's: the two don't ring alike.
private enum float longerLines = 1.13f;

/// A mode's colour: its EQ, re 1 kHz, on A and B.
private struct Colour
{
    private BiquadChain!4 chain;
    private BiquadChainState!4[2] states;

    void design(ref const FilterSection[4] sections, double rate) @safe nothrow @nogc {
        chain.design(sections[], rate);
    }

    void reset() @safe nothrow @nogc {
        foreach (ref state; states) {
            state.reset();
        }
    }

    Wet process(Wet wet) @safe nothrow @nogc {
        return Wet(states[0].process(wet.a, chain), states[1].process(wet.b, chain));
    }
}

/// Room, Hall, Plate and Modulate: a feedback delay network — Hall's and Room's with a slower one
/// under it — the mode's colour on their wet, and the pedal's measured start (not Modulate's)
/// added after it.
private struct TankMode
{
    Voicing voicing;
    private Tank tank;
    private Tank slow;
    private float slowGain = 0; // the slower tank's level (0: none)
    private float slowRt = 1; // its RT60, re the tank's
    private Colour colour;
    private EarlyResponse start;

    void prepare(double rate, ref immutable TankVoicing design) @safe nothrow {
        voicing = design.voicing;
        colour.design(voicing.colour, rate);
        const decay = design.decay;
        TankShape shape = design.tank;
        shape.lowRatio *= decay.lowScale;
        shape.highRatio *= decay.highScale;
        shape.midHz = decay.midHz;
        shape.midQ = decay.midQ;
        shape.midRatio = decay.midRatio;
        tank.prepare(rate, shape);
        slowGain = decay.slowGain;
        slowRt = decay.slowRt;
        if (slowGain > 0) {
            TankShape slower = shape;
            slower.lineMs[] *= longerLines;
            slower.firstEchoes = null; // they come once, from the tank
            slower.lowRatio *= decay.slowLowScale;
            slower.highRatio *= decay.slowHighScale;
            slow.prepare(rate, slower);
        }
        float[] ownA;
        float[] ownB;
        if (!design.start.empty) {
            ownA = new float[design.start.spanFrames(rate)];
            ownB = new float[ownA.length];
            ownResponse(ownA, ownB);
        }
        start.prepare(rate, design.start, dbToGain(voicing.levelDb), ownA, ownB);
    }

    void reset() @safe nothrow @nogc {
        tank.reset();
        slow.reset();
        colour.reset();
        start.reset();
    }

    void setTime(float time, float rt60) @safe nothrow @nogc {
        tank.setRt60(rt60);
        if (slowGain > 0) {
            slow.setRt60(rt60 * slowRt);
        }
        start.setTime(time, rt60, voicing.noonRt60);
    }

    Wet process(float x) @safe nothrow @nogc {
        Wet wet = colour.process(tanks(x));
        if (!start.empty) {
            const measured = start.process(x);
            wet.a += measured.a;
            wet.b += measured.b;
        }
        return wet;
    }

    private Wet tanks(float x) @safe nothrow @nogc {
        Wet wet = tank.process(x, 0);
        if (slowGain > 0) {
            const slower = slow.process(x, 0);
            wet.a += slowGain * slower.a;
            wet.b += slowGain * slower.b;
        }
        return wet;
    }

    /// The mode's own wet at noon as process() has it before the start: its tanks, its colour.
    /// Leaves them reset.
    private void ownResponse(float[] a, float[] b) @safe nothrow @nogc {
        reset();
        tank.setRt60(voicing.noonRt60);
        if (slowGain > 0) {
            slow.setRt60(voicing.noonRt60 * slowRt);
        }
        foreach (i; 0 .. a.length) {
            const wet = colour.process(tanks(i == 0 ? 1.0f : 0.0f));
            a[i] = wet.a;
            b[i] = wet.b;
        }
        reset();
    }
}

/// Spring: the dispersive loops, the colour, and the pedal's measured start (its first 800 ms).
private struct SpringMode
{
    Voicing voicing;
    private Spring spring;
    private Colour colour;
    private EarlyResponse start;

    void prepare(double rate, ref immutable SpringVoicing design) @safe nothrow {
        voicing = design.voicing;
        colour.design(voicing.colour, rate);
        spring.prepare(rate, design.spring);
        auto ownA = new float[design.start.spanFrames(rate)];
        auto ownB = new float[ownA.length];
        ownResponse(ownA, ownB);
        start.prepare(rate, design.start, dbToGain(voicing.levelDb), ownA, ownB);
    }

    void reset() @safe nothrow @nogc {
        spring.reset();
        colour.reset();
        start.reset();
    }

    void setTime(float time, float rt60) @safe nothrow @nogc {
        spring.setRt60(rt60);
        start.setTime(time, rt60, voicing.noonRt60);
    }

    Wet process(float x) @safe nothrow @nogc {
        Wet wet = colour.process(spring.process(x));
        const measured = start.process(x);
        wet.a += measured.a;
        wet.b += measured.b;
        return wet;
    }

    /// The spring's wet at noon through the colour. Leaves it reset.
    private void ownResponse(float[] a, float[] b) @safe nothrow @nogc {
        reset();
        spring.setRt60(voicing.noonRt60);
        foreach (i; 0 .. a.length) {
            const wet = colour.process(spring.process(i == 0 ? 1.0f : 0.0f));
            a[i] = wet.a;
            b[i] = wet.b;
        }
        reset();
    }
}

/// Butterworth's Qs: second order, and fourth order's two pole pairs.
private enum float secondOrderQ = butterworthQ!2[0];
private enum float fourthOrderLowQ = butterworthQ!4[0];
private enum float fourthOrderHighQ = butterworthQ!4[1];

/// The 1×'s fixed floor: no sub-bass into the tanks.
private enum float subBassHz = 30;

/// Shimmer: the input, banded, into a tank whose recirculation's share (Tone) goes up an octave
/// each pass, and into a longer tank that isn't shortened; the octave shifter takes the forward
/// octave (the input, Tone's level of it) and the climb (the shortened tank's wet, Tone's share
/// of it), each behind its own band, and feeds both tanks' lines. No colour, no measured start.
private struct ShimmerMode
{
    Voicing voicing;
    private ShimmerShape shape;
    private Tank tank;
    private Tank longer;
    private GrainShifter shifter;
    private BiquadChain!3 band; // the 1×'s: the tanks' input
    private BiquadChain!3 forwardBand;
    private BiquadChain!3 climbBand;
    private BiquadChainState!3 bandState;
    private BiquadChainState!3 forwardState;
    private BiquadChainState!3 climbState;
    private float forward = 0; // the forward octave's level (Tone)
    private float share = 0; // the share of each pass sent up an octave (Tone)
    private float shifted = 0; // the shifter's last output, into both tanks' lines

    void prepare(double rate, ref immutable ShimmerVoicing design) @safe nothrow {
        voicing = design.voicing;
        shape = design.shimmer;
        TankShape tankShape = design.tank;
        tankShape.highRatio *= shape.highScale;
        tankShape.modulationMs *= shape.modulationScale;
        tankShape.modulationSpread = shape.modulationSpread;
        tank.prepare(rate, tankShape);
        TankShape longShape = tankShape;
        longShape.lineMs[] *= longerLines;
        longShape.highRatio *= shape.longHighScale;
        longShape.lowRatio *= shape.longLowScale;
        longer.prepare(rate, longShape);
        shifter.prepare(rate, shape.grainMs);
        // The 1×'s floor is second order with its own Q: the pedal's 1× rises ~8 dB from the
        // low E to 165 Hz, then ~15 more to 330 Hz (the chord's and the fifth's notes between
        // follow the slope); a fourth-order floor low enough for the first left 165–250 Hz
        // 10–17 dB too loud.
        const highPassHz = shape.bandHighPassHz;
        const lowPassHz = shape.bandLowPassHz;
        const FilterSection[3] bandSections = [
            FilterSection(FilterKind.highPass, highPassHz, shape.bandHighPassQ),
            FilterSection(FilterKind.lowPass, lowPassHz, secondOrderQ),
            FilterSection(FilterKind.highPass, subBassHz, secondOrderQ),
        ];
        band.design(bandSections[], rate, sqrt(highPassHz * lowPassHz));
        // The forward octave's floor is fourth order: it rises ~15 dB from the low E to the
        // octave above, and the low E's octave stays down.
        const forwardHz = shape.forwardHighPassHz;
        const forwardTopHz = shape.forwardLowPassHz;
        const FilterSection[3] forwardSections = [
            FilterSection(FilterKind.highPass, forwardHz, fourthOrderLowQ),
            FilterSection(FilterKind.highPass, forwardHz, fourthOrderHighQ),
            FilterSection(FilterKind.lowPass, forwardTopHz, secondOrderQ),
        ];
        forwardBand.design(forwardSections[], rate, sqrt(forwardHz * forwardTopHz));
        // The climb's top is steeper (fourth order). It has a floor too: with only a top limit,
        // sub-bass (numerical noise once did) would climb octave after octave.
        const climbHz = shape.climbHighPassHz;
        const climbTopHz = shape.climbLowPassHz;
        const FilterSection[3] climbSections = [
            FilterSection(FilterKind.highPass, climbHz, secondOrderQ),
            FilterSection(FilterKind.lowPass, climbTopHz, fourthOrderLowQ),
            FilterSection(FilterKind.lowPass, climbTopHz, fourthOrderHighQ),
        ];
        climbBand.design(climbSections[], rate, sqrt(climbHz * climbTopHz));
    }

    void reset() @safe nothrow @nogc {
        tank.reset();
        longer.reset();
        shifter.reset();
        bandState.reset();
        forwardState.reset();
        climbState.reset();
        shifted = 0;
    }

    void setTime(float, float rt60) @safe nothrow @nogc {
        tank.setRt60(rt60);
        longer.setRt60(rt60 * shape.longRtScale);
    }

    void setTone(float tone) @safe nothrow @nogc {
        forward = knobMap(clockPositions, shape.forward, tone);
        share = knobMap(clockPositions, shape.share, tone);
        tank.setRecirculation(1.0f - shape.shareLoss * share);
    }

    Wet process(float x) @safe nothrow @nogc {
        const input = bandState.process(x, band);
        Wet wet = tank.process(input, shifted);
        // The climb is fed from the shortened tank only, before the longer one joins.
        const climb = climbState.process(0.5f * (wet.a + wet.b), climbBand);
        const lingering = longer.process(input, shifted);
        wet.a += shape.longGain * lingering.a;
        wet.b += shape.longGain * lingering.b;
        const forwardOctave = forwardState.process(x, forwardBand);
        shifted = shifter.process(forward * forwardOctave + share * shape.backGain * climb);
        return wet;
    }
}

version (unittest) {
    private float[] stimulus(size_t frames, uint period) @safe pure nothrow {
        auto x = new float[frames];
        foreach (i, ref sample; x) {
            sample = cast(float)(i % period) / period - 0.5f;
        }
        return x;
    }
}

@safe unittest {
    // Split blocks change nothing, in every routing; Shimmer and a tank mode with its start.
    foreach (type; [ReverbType.hall, ReverbType.shimmer]) {
        Reverb whole;
        Reverb split;
        whole.prepare(48_000);
        split.prepare(48_000);
        const ReverbParameters parameters = {enabled: true, type: type, levelPercent: 80};
        foreach (routing; [Routing.mono, Routing.expand, Routing.stereo]) {
            auto a = stimulus(1500, 97);
            auto ar = stimulus(1500, 53);
            auto b = a.dup;
            auto br = ar.dup;
            whole.process(a, ar, routing, parameters);
            split.process(b[0 .. 700], br[0 .. 700], routing, parameters);
            split.process(b[700 .. $], br[700 .. $], routing, parameters);
            assert(a == b && ar == br);
        }
    }
}

@safe unittest {
    // Disabled leaves the buffers alone; Level at 7:00 leaves the dry alone; a stereo input
    // with the same signal on both sides is the pedal's mono input, as expanded.
    Reverb reverb;
    reverb.prepare(44_100);
    ReverbParameters parameters = {type: ReverbType.room};
    auto left = stimulus(600, 61);
    auto right = stimulus(600, 29);
    const originalLeft = left.idup;
    const originalRight = right.idup;
    reverb.process(left, right, Routing.stereo, parameters);
    assert(left == originalLeft && right == originalRight);

    parameters.enabled = true;
    parameters.levelPercent = 0;
    reverb.process(left, right, Routing.stereo, parameters);
    assert(left == originalLeft && right == originalRight);

    Reverb expanded;
    Reverb stereo;
    expanded.prepare(44_100);
    stereo.prepare(44_100);
    parameters.levelPercent = 70;
    parameters.type = ReverbType.spring;
    auto x = stimulus(6000, 61);
    auto xRight = x.dup;
    auto y = x.dup;
    auto yRight = x.dup;
    expanded.process(x, xRight, Routing.expand, parameters);
    stereo.process(y, yRight, Routing.stereo, parameters);
    assert(x == y && xRight == yRight && x != xRight);
}

@safe unittest {
    import namx.dsp.core : minimumSampleRateHz;
    import std.algorithm : all;
    import std.traits : EnumMembers;

    // At the lowest rate the engine accepts, every mode prepares (a measured start that begins
    // sooner than a 256-sample block in gets smaller blocks) and its output stays finite.
    foreach (type; [EnumMembers!ReverbType]) {
        Reverb reverb;
        reverb.prepare(minimumSampleRateHz);
        const ReverbParameters parameters = {enabled: true, type: type, levelPercent: 80};
        auto left = stimulus(4000, 97);
        auto right = left.dup;
        reverb.process(left, right, Routing.expand, parameters);
        assert(left.all!isFinite && right.all!isFinite);
    }
}
