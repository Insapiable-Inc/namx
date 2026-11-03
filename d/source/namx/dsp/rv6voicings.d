module namx.dsp.rv6voicings;

import namx.dsp.core : dbToGain;
import namx.dsp.filters : FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog;
import namx.dsp.rv6early : EarlyKernel;
import namx.dsp.rv6earlydata : hallEarly, plateEarly, roomEarly, springEarly;
import namx.dsp.rv6tanks : FirstEcho, SpringLoop, SpringShape, TankShape;
import std.math : sqrt;

// The Boss RV-6 model's design and fits, per mode (Rv6Reverb.h's TANKS, SPRING, VOICINGS,
// DECAYS, SHIMMER and TONE; the study is captures/boss/rv-6/README.md, the captures of 2026-10-31
// and 2026-11-01). The knob tables hold a value at each position the pedal was measured at —
// 7:00, 9:00, 12:00, 3:00 and 5:00 (knobs.clockPositions) — and are interpolated in between. The
// tanks' and the spring's shapes were designed; the rest was fitted by the tools named beside each.

/// What Time does to a mode, the wet's level and its colour (fitted by tools/capture/fit_rv6.py;
/// Shimmer's by fit_rv6_shimmer.py).
struct Voicing
{
    float[5] rt60Seconds = 1; // the tank's RT60 at 1 kHz at the knob positions (Time)
    float[5] energyDb = 0; // the wet's level correction at the knob positions (Time)
    float levelDb = 0; // the wet at Level 12:00, Time 12:00
    FilterSection[4] colour; // the mode's EQ, re 1 kHz (none: Shimmer)

    /// The RT60 at noon, where the pedal's starts were measured.
    float noonRt60() const @safe pure nothrow @nogc {
        return rt60Seconds[2];
    }

    /// The tank's RT60 at 1 kHz at `time`, a fraction of the knob's turn: the five-point law,
    /// interpolated in the logarithm (7:00 to 9:00 barely moves it).
    float rt60At(float time) const @safe pure nothrow @nogc {
        return knobMapLog(clockPositions, rt60Seconds, time);
    }

    /// The wet's gain at `time`: a longer tail starts quieter, its energy held (∝ RT60 at a
    /// fixed input), with the fitted correction on top (the pedal keeps it within ~3 dB of
    /// noon's).
    float timeGain(float time, float rt60) const @safe pure nothrow @nogc {
        return sqrt(noonRt60 / rt60) * dbToGain(knobMap(clockPositions, energyDb, time));
    }
}

/// A tank's finer decay (fitted by tools/capture/fit_rv6_decay.py to the pedal's octave bands
/// at every Time position). The pedal's decay bends — each 10 dB takes longer than the last,
/// 20–35 % longer by 50 dB down — where one tank's is straight: a second, slower tank (its
/// lines × 1.13) under the first makes the bend. Hall and Room have one; Modulate found no use
/// for one, and Plate's left 7:00 and 9:00 worse (its measured start takes the tanks off as they
/// are at noon), so it went. Also the tank's own RT ratios re its shape's, and a band of its
/// own: Room's and Modulate's lows die sooner around 200 Hz than at 125 and 500.
struct DecayShape
{
    float lowScale = 1; // the tank's lowRatio, re its shape's
    float highScale = 1; // its highRatio
    float midHz = 250; // its own band (TankShape's mid*; ratio 1: none)
    float midQ = 1;
    float midRatio = 1;
    float slowRt = 1; // the slower tank's RT60, re the tank's
    float slowGain = 0; // its level, at every Time position (0: none)
    float slowLowScale = 1; // its low and high ratios, re the tank's
    float slowHighScale = 1;
}

/// Room, Hall, Plate and Modulate: a feedback delay network, its decay's finer shape, the
/// frame's fits and the pedal's measured start (Modulate has none).
struct TankVoicing
{
    TankShape tank;
    DecayShape decay;
    Voicing voicing;
    EarlyKernel start;
}

/// Spring: the dispersive loops, the frame's fits and the pedal's measured start.
struct SpringVoicing
{
    SpringShape spring;
    Voicing voicing;
    EarlyKernel start;
}

/// Shimmer (the session of 2026-11-01: captures/boss/rv-6/README.md → "The Shimmer session";
/// fitted by tools/capture/fit_rv6_shimmer.py). Tone sets the octave, which enters two ways —
/// at 7:00 neither, a plain long tank:
///
///     forward  the input, shifted, into the tank: a note's first octave about as loud as the
///              note;
///     share    that much of the tank's recirculation goes up an octave each pass and the rest
///              recirculates as it is: the octaves climb, each ~14 dB under the last, and the
///              unshifted tail shortens as the share grows (so the loop can't run away).
///
/// One shifter for both, each behind its own band (fitted: the forward octave's stops near
/// 1 kHz, the climb's goes on to ~4.5 kHz). A second, longer tank takes the same input and isn't
/// shortened by the share: the pedal's tails fall fast for 20–40 dB, then linger. The tanks'
/// input has the 1×'s band. Tone doesn't tilt the wet in this mode (not measured here).
struct ShimmerShape
{
    float[5] forward = 0; // the forward octave's level at the knob positions (Tone)
    float[5] share = 0; // the share of each pass sent up an octave, at the knob positions (Tone)
    float shareLoss = 1; // how much of the share leaves the loop (1: a plain cross-fade)
    float backGain = 2; // the shared recirculation (the outputs' mix) into the shifter
    float grainMs = 299; // the shifter's grains (GrainShifter)
    // The 1×'s band, the tanks' input: second order each.
    float bandHighPassHz = 250;
    float bandHighPassQ = 0.7071f;
    float bandLowPassHz = 1000;
    // The forward octave's band: a fourth-order floor, a second-order top.
    float forwardHighPassHz = 120;
    float forwardLowPassHz = 8000;
    // The climb's band: a second-order floor, a fourth-order top.
    float climbHighPassHz = 120;
    float climbLowPassHz = 5000;
    // Both tanks re their shape: the RT above 3 kHz (its ratio), the modulation's depth, and its
    // rates spread across the lines.
    float highScale = 1;
    float modulationScale = 1;
    float modulationSpread = 0;
    // The longer tank re the Shimmer one: its level, its RT60, its ratios above 3 kHz and below
    // 400 Hz.
    float longGain = 0;
    float longRtScale = 1;
    float longHighScale = 1;
    float longLowScale = 1;
}

/// Shimmer: Modulate's kind of tank, its wet sent up an octave.
struct ShimmerVoicing
{
    TankShape tank;
    ShimmerShape shimmer;
    Voicing voicing;
}

/// One of Tone's filters: its gain at the knob positions (12:00 flat).
struct ToneBand
{
    FilterKind kind;
    float hz = 1000;
    float q = 0.707f;
    float[5] gainDb = 0;
}

/// Modulate's and Shimmer's lines.
private static immutable float[16] modulateLinesMs = [
    31.3f, 34.7f, 38.9f, 42.1f, 45.7f, 49.3f, 53.9f, 57.1f,
    61.7f, 65.3f, 69.1f, 73.7f, 77.9f, 82.3f, 87.1f, 91.9f,
];

/// Modulate: first echoes at 27 and 35 ms, a dense tail; one 1.35 Hz LFO on every line.
static immutable TankVoicing modulate = {
    tank: {
        lineMs: modulateLinesMs,
        diffuserMs: [5.3f, 8.9f, 13.7f, 19.1f],
        diffusion: 0.65f,
        preDelayMs: 9.0f,
        firstEchoes: [FirstEcho(27.0f, 0.04f, 0.03f), FirstEcho(35.0f, 0.03f, 0.04f)],
        bDelayMs: 0.7f,
        lowHz: 350.0f,
        lowRatio: 0.88f,
        highHz: 2500.0f,
        highRatio: 0.75f,
        modulationHz: 1.35f,
        modulationMs: 0.2f,
    },
    decay: {lowScale: 1.124f, highScale: 1.082f, midHz: 202.3f, midQ: 1.5f, midRatio: 0.7185f},
    voicing: {
        rt60Seconds: [0.8508f, 1.081f, 5.749f, 10.36f, 15.03f],
        energyDb: [0.8929f, 0.4968f, 0.0f, 0.3606f, 0.6724f],
        levelDb: -8.74f,
        colour: [
            FilterSection(FilterKind.highPass, 68.37f, 0.7f),
            FilterSection(FilterKind.lowShelf, 210.0f, 0.7f, 1.907f),
            FilterSection(FilterKind.peak, 702.4f, 1.0f, 3.363f),
            FilterSection(FilterKind.highShelf, 7734.1f, 0.7f, -6.511f),
        ],
    },
};

/// Spring: three loops of 24 stretched all-passes (K = 7 at 48 kHz: the group delay peaks at
/// 3.43 kHz). Output A's main chirp arrives at ~90 ms, B's at ~97 ms after a weak one at ~75 ms
/// (the first arrivals' peak times at 1 kHz); the loops' repeats are near the envelope's 24, 42
/// and 47 ms. A is mostly the 40 ms loop, B the 46 ms one after the 23 ms one.
static immutable SpringVoicing spring = {
    spring: {
        loops: [
            SpringLoop(40.4f, 1.0f, 0.2f),
            SpringLoop(22.5f, 0.3f, 0.5f),
            SpringLoop(46.4f, 0.2f, 1.0f),
        ],
        stages: 24,
        transitionHz: 3430.0f,
        allpass: 0.6f,
        lowCutHz: 140.0f,
        highCutHz: 6500.0f,
        preDelayMs: 50.0f,
    },
    voicing: {
        rt60Seconds: [1.178f, 1.267f, 2.787f, 5.288f, 7.028f],
        energyDb: [-0.4068f, -0.3168f, 0.0f, -0.4965f, -0.984f],
        levelDb: -22.37f,
        colour: [
            FilterSection(FilterKind.highPass, 20.0f, 0.5412f),
            FilterSection(FilterKind.highPass, 208.2f, 1.307f),
            FilterSection(FilterKind.lowPass, 16_000.0f, 0.9f),
            FilterSection(FilterKind.peak, 1482.7f, 1.0f, -3.336f),
        ],
    },
    start: springEarly,
};

/// Plate: a pre-delay, heavy diffusion, a flat decay.
static immutable TankVoicing plate = {
    tank: {
        lineMs: [
            17.3f, 19.9f, 22.1f, 24.7f, 27.3f, 29.9f, 32.9f, 35.3f,
            38.3f, 41.1f, 44.3f, 47.3f, 50.9f, 54.1f, 57.7f, 61.3f,
        ],
        diffuserMs: [3.1f, 5.3f, 8.9f, 12.1f],
        diffusion: 0.7f,
        preDelayMs: 41.0f,
        bDelayMs: 5.0f,
        lowHz: 300.0f,
        lowRatio: 1.05f,
        highHz: 4000.0f,
        highRatio: 0.87f,
    },
    voicing: {
        rt60Seconds: [0.6575f, 0.7173f, 2.964f, 7.189f, 11.15f],
        energyDb: [2.292f, 2.127f, 0.0f, -0.4554f, -0.43f],
        levelDb: -14.82f,
        colour: [
            FilterSection(FilterKind.highPass, 34.54f, 0.7f),
            FilterSection(FilterKind.lowShelf, 154.4f, 0.7f, -13.51f),
            FilterSection(FilterKind.peak, 1328.7f, 1.0f, 5.401f),
            FilterSection(FilterKind.highShelf, 7685.9f, 0.7f, 1.434f),
        ],
    },
    start: plateEarly,
};

/// Hall: long lines; its slow, sparse swell is the measured start.
static immutable TankVoicing hall = {
    tank: {
        lineMs: [
            47.3f, 53.9f, 59.3f, 64.1f, 70.9f, 76.3f, 83.1f, 89.9f,
            96.1f, 103.3f, 110.9f, 118.3f, 126.1f, 134.9f, 142.3f, 151.7f,
        ],
        diffuserMs: [2.3f],
        diffusion: 0.5f,
        preDelayMs: 26.0f,
        lowHz: 500.0f,
        lowRatio: 1.33f,
        highHz: 1500.0f,
        highRatio: 0.77f,
    },
    decay: {
        lowScale: 1.018f,
        highScale: 0.892f,
        midHz: 100.0f,
        midQ: 1.5f,
        midRatio: 0.8574f,
        slowRt: 1.387f,
        slowGain: 0.7372f,
        slowLowScale: 0.5584f,
        slowHighScale: 0.5f,
    },
    voicing: {
        rt60Seconds: [0.7218f, 0.8092f, 3.832f, 7.028f, 10.04f],
        energyDb: [1.985f, 1.994f, 0.0f, -1.022f, -1.465f],
        levelDb: -11.77f,
        colour: [
            FilterSection(FilterKind.highPass, 20.0f, 0.7f),
            FilterSection(FilterKind.lowShelf, 1000.0f, 0.7f, 2.551f),
            FilterSection(FilterKind.peak, 1530.4f, 1.0f, 5.833f),
            FilterSection(FilterKind.highShelf, 7122.9f, 0.7f, -2.908f),
        ],
    },
    start: hallEarly,
};

/// Room: a pre-delay, short lines, a quick dense build-up.
static immutable TankVoicing room = {
    tank: {
        lineMs: [
            10.7f, 12.1f, 13.9f, 15.7f, 17.3f, 19.1f, 21.1f, 22.9f,
            25.1f, 27.1f, 29.3f, 31.7f, 34.1f, 36.7f, 39.1f, 41.9f,
        ],
        diffuserMs: [1.3f, 2.1f, 3.1f, 4.3f],
        diffusion: 0.6f,
        preDelayMs: 47.0f,
        bDelayMs: 3.0f,
        lowHz: 300.0f,
        lowRatio: 1.0f,
        highHz: 3000.0f,
        highRatio: 0.8f,
    },
    decay: {
        lowScale: 1.169f,
        highScale: 0.918f,
        midHz: 199.3f,
        midQ: 1.5f,
        midRatio: 0.5789f,
        slowRt: 1.158f,
        slowGain: 0.1102f,
        slowLowScale: 1.962f,
        slowHighScale: 0.5034f,
    },
    voicing: {
        rt60Seconds: [0.3971f, 0.4318f, 1.256f, 3.392f, 5.226f],
        energyDb: [0.6098f, 0.5278f, 0.0f, -0.2126f, -0.245f],
        levelDb: -9.68f,
        colour: [
            FilterSection(FilterKind.highPass, 221.8f, 0.7f),
            FilterSection(FilterKind.lowShelf, 350.1f, 0.7f, 13.5f),
            FilterSection(FilterKind.peak, 1350.6f, 1.0f, 4.115f),
            FilterSection(FilterKind.highShelf, 9112.1f, 0.7f, -6.258f),
        ],
    },
    start: roomEarly,
};

/// Shimmer: Modulate's kind of tank — its highs dying faster, swinging deeper, each line at its
/// own rate — and a longer one, the octaves fed back through the grain shifter.
static immutable ShimmerVoicing shimmer = {
    tank: {
        lineMs: modulateLinesMs,
        diffuserMs: [4.1f, 6.3f, 9.7f, 13.1f],
        diffusion: 0.65f,
        preDelayMs: 20.0f,
        bDelayMs: 0.7f,
        lowHz: 400.0f,
        lowRatio: 0.6f,
        highHz: 3000.0f,
        highRatio: 0.78f,
        modulationHz: 1.35f,
        modulationMs: 0.2f,
    },
    shimmer: {
        forward: [0.0f, 0.4094f, 1.024f, 1.53f, 1.868f],
        share: [0.0f, 0.1724f, 0.4311f, 0.3862f, 0.3563f],
        shareLoss: 0.8297f,
        backGain: 2.717f,
        grainMs: 299.0f,
        bandHighPassHz: 357.4f,
        bandHighPassQ: 0.6152f,
        bandLowPassHz: 469.1f,
        forwardHighPassHz: 150.0f,
        forwardLowPassHz: 1000.1f,
        climbHighPassHz: 72.79f,
        climbLowPassHz: 4538.4f,
        highScale: 0.4299f,
        modulationScale: 2.279f,
        modulationSpread: 0.6f,
        longGain: 0.02803f,
        longRtScale: 1.592f,
        longHighScale: 1.5f,
        longLowScale: 0.7808f,
    },
    voicing: {
        rt60Seconds: [2.285f, 2.454f, 7.408f, 11.93f, 16.74f],
        energyDb: [-1.901f, -1.141f, 0.0f, 4.107f, 6.845f],
        levelDb: 4.749f,
    },
};

/// Tone, after the tank: a low shelf, a peak (the dip near 4 kHz below noon) and a high shelf,
/// in that order (fitted on Hall's four Tone sweeps, 0.7 dB rms; Spring's 7:00 and 5:00 agree).
static immutable ToneBand[3] tone = [
    ToneBand(FilterKind.lowShelf, 187.1f, 0.4552f, [9.016f, 7.726f, 0.0f, -1.558f, -1.676f]),
    ToneBand(FilterKind.peak, 3906.2f, 1.185f, [-8.918f, -5.716f, 0.0f, -3.534f, 2.352f]),
    ToneBand(FilterKind.highShelf, 2800.4f, 0.4633f, [-6.62f, -4.224f, 0.0f, 9.098f, 10.49f]),
];
