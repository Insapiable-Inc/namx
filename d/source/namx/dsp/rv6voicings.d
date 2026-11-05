module namx.dsp.rv6voicings;

import namx.dsp.core : dbToGain;
import namx.dsp.data : load;
import namx.dsp.filters : FilterKind, FilterSection;
import namx.dsp.knobs : clockPositions, knobMap, knobMapLog;
import namx.dsp.rv6early : EarlyKernel, measuredStart;
import namx.dsp.rv6tanks : SpringShape, TankShape;
import std.math : sqrt;

// The Boss RV-6 model's design and fits, per mode: the types here, the numbers in
// d/data/rv6-voicings.json (the study is captures/boss/rv-6/README.md, the captures of 2026-10-31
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

/// Every mode's fits, as d/data/rv6-voicings.json holds them (without the measured starts).
private struct Fits
{
    TankVoicing modulate;
    SpringVoicing spring;
    TankVoicing plate;
    TankVoicing hall;
    TankVoicing room;
    ShimmerVoicing shimmer;
    ToneBand[3] tone;
}

private static immutable Fits fits = load!(Fits, "rv6-voicings.json")();

/// Modulate and Shimmer (no measured start), and Tone after the tank.
static immutable TankVoicing modulate = fits.modulate;
static immutable ShimmerVoicing shimmer = fits.shimmer; /// ditto
static immutable ToneBand[3] tone = fits.tone; /// ditto

/// Spring, Plate, Hall and Room, with the pedal's measured starts (set at startup).
immutable SpringVoicing spring;
immutable TankVoicing plate; /// ditto
immutable TankVoicing hall; /// ditto
immutable TankVoicing room; /// ditto

shared static this() {
    spring = withStart!SpringVoicing(fits.spring, measuredStart("spring"));
    plate = withStart!TankVoicing(fits.plate, measuredStart("plate"));
    hall = withStart!TankVoicing(fits.hall, measuredStart("hall"));
    room = withStart!TankVoicing(fits.room, measuredStart("room"));
}

/// `voicing` with its measured start. Every slice in it points into immutable data (the fits,
/// the decoded taps), so the copy may be immutable too.
private immutable(V) withStart(V)(V voicing, EarlyKernel start) @trusted pure nothrow {
    voicing.start = start;
    return cast(immutable) voicing;
}
