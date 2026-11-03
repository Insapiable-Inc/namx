module namx.dsp.octave;

import namx.dsp.core : RightChannel, Routing;
import namx.dsp.knobs : clockPositions, dbToGain, knobMap, knobMapLog;
import namx.dsp.transpose : FilterBankShifter;
import namx.dsp.yin : YinPitch;
import std.algorithm : clamp, max, min;
import std.math : abs, cos, exp, floor, isFinite, pow, sin, sqrt, PI;

/// The Octave: a model of the Boss OC-5 Octave, fitted to captures of the real pedal
/// (2026-10-29; the study and its data are in captures/boss/oc-5/README.md,
/// tools/capture/analyze_oc5.py). The pedal's controls: Direct, +1 OCT, −1 OCT, −2 OCT/Range
/// (the −2 octave's level in Vintage, Range in Poly) and the Vintage/Poly switch. GUITAR mode
/// only (BASS isn't measured).
///
///     dry      clip at −8.1 dB re the guitar's peak, then Direct (the clip is before the knob)
///     Vintage  a divider: a comparator with hysteresis on the input band-passed at the pitch a
///              YIN estimator finds (yin.d; the fundamental, not a strong harmonic) toggles a
///              flip-flop → the −1 square, a second one → the −2. Each is scaled by the
///              input's envelope (through a 750 Hz low-pass: the divider's band, the −2
///              narrower), rounded by a one-pole at twice its own frequency and high-passed at
///              15 Hz. +1 is a sawtooth-like wave (fast rise, slow fall, the measured
///              harmonics) at twice the tracked pitch, synced to the input's cycles from the
///              second cycle on, scaled by the whole input's envelope.
///     Poly     two polyphonic shifters (FilterBankShifter, NAM-X's Transpose): −1 on the input
///              under Range's ceiling (an 8th-order low-pass, ~520 Hz at 12:00, ~1.1 kHz at
///              5:00), +1 on all of it. Range at 7:00 is a different engine: a clean sine an
///              octave under the lowest note, from the Vintage tracker.
///
/// Levels are the measured ones re the input (a 0 dB note → the −1 square's fundamental at
/// −5.7 dB at 12:00, and so on); every knob follows the one measured audio taper. Not
/// modelled: the 1 ms converter delay, the subs' uneven duty (their even harmonics), the −2's
/// steeper fall above 659 Hz beyond what its narrower envelope gives, Range between 7:00 and
/// 12:00 (guessed), the pedal's idle noise. The dry clip is placed against an ASSUMED −6 dBFS
/// guitar peak at NAM-X's input, as for the other pedal models: a hotter input squares off
/// more of every attack, as the pedal does (up to 8 dB). (OctaveProcessor.h)
///
/// The knobs are fractions of their travel, 0–100 % (50 % = 12:00), at the Octave card's
/// defaults (MainWindow.cpp; Constants.h has no entry for them).
struct OctaveParameters
{
    bool enabled = false;
    float directPercent = 50; // the dry signal; 7:00 mutes it
    float downPercent = 50; // −1 OCT
    float upPercent = 0; // +1 OCT
    float down2Percent = 0; // −2 OCT in Vintage, Range in Poly
    OctaveMode mode = OctaveMode.vintage;
}

/// The Vintage/Poly switch (the preset's octave/mode values; append only).
enum OctaveMode : ubyte
{
    vintage = 0, /// the divider: square-wave subs that follow one note, the lowest
    poly = 1, /// the polyphonic shifter: chords too
}

private enum pi = cast(float) PI;

// Where sin, cos or sqrt takes a computed value, the value gets a float of its own first:
// inlined, DMD evaluates such an operand at x87 extended precision, where the C++ rounds it.

/// A hard-played guitar's peak at NAM-X's input, as for the other pedal models: an
/// assumption. The levels below are re that peak.
private enum referenceDbfs = -6.0f;
private enum clipDb = -8.1f; // the dry path's ceiling, before Direct
private enum directDb = 0.3f; // the dry at Direct 12:00, re bypass

/// The knobs' one audio taper: dB re 12:00 at 7:00, 9:00, 12:00, 3:00 and 5:00 (7:00 mutes).
private static immutable float[5] knobDb = [-76.0f, -9.7f, 0.0f, 4.6f, 6.1f];

// Each octave's size re the input at 12:00: first from a held 220 Hz sine's fundamental (−1
// −5.7, −2 −9.1, +1 −7.5 dB; the squares' amplitude allowing for their fundamental, 4/π, and
// the rounding, −1 dB there), then calibrated by rendering the tracking takes' played notes
// (73 Hz–1.3 kHz) against the pedal's output: the held sine had read them 2.3–4 dB low.
private enum octaveDownLevel = 0.644f;
private enum twoOctavesDownLevel = 0.488f;
private enum octaveUpLevel = 0.549f; // the +1 wave's fundamental
private enum sineSubLevel = 0.537f;
private enum polyDownLevel = 1.04f;
private enum polyUpLevel = 0.502f;

/// The +1 wave: a sawtooth's direction (fast rise, slow fall), the measured harmonics (−4.9,
/// −14.9, −35 dB re the fundamental).
private static immutable float[4] upHarmonics = [1.0f, 0.569f, 0.178f, 0.018f];

// The tracker. The comparator sees the input through a band-pass at the pitch YIN estimates,
// and takes a rising crossing as a cycle only a good part of the estimated period after the
// last: a string's strong 2nd and 3rd harmonics, hum and noise can't toggle the flip-flops.
// (A fixed 250 Hz low-pass did, by ear on a real guitar: octaves jumped, worst on the high
// strings, whose notes it buried under hum.)
private enum detectQ = 1.0f;
private enum minimumCycle = 0.7f; // of the estimated period, for a crossing to count
private enum bandHz = 750.0f; // the divider's band (4th order): −1 falls above 659 Hz
private enum hysteresis = 0.3f; // of the comparator input's own peak
private enum floorDb = -70.0f; // re the guitar's peak: the pedal follows to −33 dB and on
private enum lowestHz = 25.0f; // a cycle outside these isn't a note
private enum highestHz = 1600.0f;
private enum detectReleaseMs = 20.0f;
private enum envelopeReleaseMs = 30.0f; // peak followers, then a 30 Hz smoothing
private enum envelopeSmoothHz = 30.0f;
private enum sagHz = 15.0f;
private enum gateHz = 30.0f; // the synthesized waves fade in and out over ~5 ms
private enum audibleGate = 1e-4f; // the fade's level from which a wave is synthesized
private enum silentGate = 0.01f; // under it, an oscillator starts in step at once
private enum retuneFraction = 0.01f; // the comparator's band-pass follows YIN past 1 %
private enum periodTolerance = 0.25f; // a cycle this near the estimate belongs to the note
private static immutable float[2] butterworth4Q = [0.5412f, 1.3066f];
private static immutable float[4] butterworth8Q = [0.5098f, 0.6013f, 0.9000f, 2.5629f];

/// Range in Poly: at most `rangeSineMaximum` it's the 7:00 engine; above, the ceiling (Hz;
/// 12:00 and 5:00 measured, between 494 and 659 Hz and about 1.1 kHz; the rest guessed),
/// interpolated in the logarithm.
private enum rangeSineMaximum = 0.02f;
private static immutable float[5] rangePositions = [rangeSineMaximum, 0.2f, 0.5f, 0.8f, 1.0f];
private static immutable float[5] rangeCeilingHz = [220.0f, 330.0f, 520.0f, 800.0f, 1100.0f];

struct Octave
{
    @disable this(this); // the shifters own their banks

    private Channel[2] channels;
    private Poly[2] polys; // [0] the left (or mono) channel's
    private OctaveMode lastMode = OctaveMode.vintage; // the engine whose state is held
    private float designedRange = -1; // where the ceiling was last designed
    private float ceiling = 0; // the dry path's clip, re full scale
    private Timing timing;
    private RightChannel right;

    /// Allocates the shifters' banks; resets.
    void prepare(double sampleRate) @safe
    in (isFinite(sampleRate) && sampleRate > 0) {
        const rate = cast(float) sampleRate;
        polys[0].prepare(sampleRate);
        polys[1].prepare(sampleRate);
        foreach (ref channel; channels) {
            channel.prepare(sampleRate);
        }
        timing.sampleRate = rate;
        timing.detectRelease = releaseCoefficient(detectReleaseMs, rate);
        timing.envelopeRelease = releaseCoefficient(envelopeReleaseMs, rate);
        timing.floorLevel = dbToGain(referenceDbfs + floorDb);
        timing.shortestPeriod = rate / highestHz;
        timing.longestPeriod = rate / lowestHz;
        ceiling = dbToGain(referenceDbfs + clipDb);
        designedRange = -1;
        reset();
    }

    void reset() @safe nothrow @nogc {
        clear();
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in OctaveParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && timing.sampleRate > 0)
    in (parameters.mode <= OctaveMode.max) {
        if (!parameters.enabled) {
            return;
        }
        // No stereo output: an expanded block is a mono one.
        const stereo = routing == Routing.stereo;
        if (right.needsSync(stereo ? Routing.stereo : Routing.mono)) {
            syncRight();
        }
        if (parameters.mode != lastMode) {
            clear(); // the other engine starts from rest
            lastMode = parameters.mode;
        }
        const block = Block(parameters);
        if (block.shiftDown) {
            designCeiling(block.range);
        }
        run(left, channels[0], polys[0], block);
        if (stereo) {
            run(rightBuffer, channels[1], polys[1], block);
        } else {
            rightBuffer[] = left[];
        }
    }

    /// One channel through the pedal, in place.
    private void run(float[] samples, ref Channel channel, ref Poly poly, ref const Block block)
        @safe nothrow @nogc {
        poly.engage(block.shiftDown, block.shiftUp);
        foreach (ref sample; samples) {
            const x = sample;
            float wet = channel.track(x, block, timing);
            if (block.shiftDown) {
                wet += block.downGain * polyDownLevel * poly.octaveDown(x);
            }
            if (block.shiftUp) {
                wet += block.upGain * polyUpLevel * poly.octaveUp(x);
            }
            sample = block.directGain * clamp(x, -ceiling, ceiling) + wet;
        }
    }

    /// A stereo input after mono blocks: the right channel takes the left's tracker (plain
    /// data). Its shifters start over, as after a reset (copying them could allocate): they
    /// lock on within a note's attack.
    private void syncRight() @safe nothrow @nogc {
        channels[1] = channels[0];
        polys[1].clear();
    }

    private void clear() @safe nothrow @nogc {
        foreach (ref channel; channels) {
            channel.clear();
        }
        polys[0].clear();
        polys[1].clear();
    }

    /// Range's ceiling at `range` (of its travel, above the sine engine's), on both channels.
    private void designCeiling(float range) @safe nothrow @nogc {
        if (range == designedRange) {
            return;
        }
        designedRange = range;
        const hz = ceilingHz(range);
        foreach (k, q; butterworth8Q) {
            const design = Coefficients.lowPass(hz, q, timing.sampleRate);
            polys[0].ceiling[k].coefficients = design;
            polys[1].ceiling[k].coefficients = design;
        }
    }
}

/// One block's settings: the knobs' gains and the engines that run.
private struct Block
{
    float directGain = 0;
    float upGain = 0;
    float downGain = 0;
    float down2Gain = 0; // Vintage's −2 (in Poly the knob is Range)
    float range = 0; // Range, as a fraction of its travel
    bool vintage;
    bool sineSub; // Poly at Range 7:00: the tracker's sine
    bool shiftDown; // Poly above it: the −1 shifter under the ceiling
    bool shiftUp;

    this(in OctaveParameters parameters) @safe pure nothrow @nogc {
        const poly = parameters.mode == OctaveMode.poly;
        directGain = knobGain(parameters.directPercent) * dbToGain(directDb);
        upGain = knobGain(parameters.upPercent);
        downGain = knobGain(parameters.downPercent);
        down2Gain = poly ? 0.0f : knobGain(parameters.down2Percent);
        range = clamp(parameters.down2Percent / 100.0f, 0.0f, 1.0f);
        vintage = !poly;
        sineSub = poly && range <= rangeSineMaximum;
        shiftDown = poly && !sineSub && downGain > 0;
        shiftUp = poly && upGain > 0;
    }
}

/// The tracker's constants at the sample rate.
private struct Timing
{
    float sampleRate = 0;
    float detectRelease = 0; // per sample: the comparator input's peak follower
    float envelopeRelease = 0; // the envelopes' peak followers
    float floorLevel = 0; // the comparator's least hysteresis
    float shortestPeriod = 0; // samples: a cycle outside these isn't a note
    float longestPeriod = 0;
}

/// What the comparator saw this sample.
private struct Crossing
{
    bool cycle; // a rising crossing of the fundamental: a new input cycle
    float lag = 0; // how far before this sample it crossed, 0–1
}

/// One channel's tracker and the octaves it synthesizes: plain data (the right channel's is
/// copied from the left's).
private struct Channel
{
    YinPitch pitch; // the fundamental's period
    Section detect; // a band-pass at it: the comparator's input
    float detectHz = 0; // where `detect` is tuned
    float narrow = 1; // the −2's extra fall above the band, at detectHz
    Section[2] band; // a 4th-order low-pass: the divider's band
    PeakFollower detectPeak; // the comparator input's peak, which sets its hysteresis
    bool armed; // the input went under −hysteresis since the last cycle
    float lastDetect = 0; // the comparator's input one sample ago
    float since = 0; // samples since the last rising crossing's sample
    float lag = 0; // how far (samples) that crossing lay before its sample
    float period = 0; // the input's period in samples (0 = none yet)
    int cycles; // valid cycles in a row (+1 starts on the second)
    Envelope bandLevel; // the fundamental within the divider's band
    Envelope fullLevel; // the whole input
    Divider octaveDown; // −1
    Divider twoOctavesDown; // −2, clocked by the −1
    LockedOscillator octaveUp; // +1
    LockedOscillator sineSub; // Range 7:00's sub

    void prepare(double sampleRate) @safe nothrow @nogc {
        const rate = cast(float) sampleRate;
        pitch.prepare(sampleRate);
        foreach (k, q; butterworth4Q) {
            band[k].coefficients = Coefficients.lowPass(bandHz, q, rate);
        }
        bandLevel.smoothing.a = onePoleCoefficient(envelopeSmoothHz, rate);
        fullLevel.smoothing.a = onePoleCoefficient(envelopeSmoothHz, rate);
        octaveDown.sag.a = onePoleCoefficient(sagHz, rate);
        twoOctavesDown.sag.a = onePoleCoefficient(sagHz, rate);
        octaveUp.gate.a = onePoleCoefficient(gateHz, rate);
        sineSub.gate.a = onePoleCoefficient(gateHz, rate);
    }

    /// Back to rest. What is tuned stays: the filters' coefficients, and the dividers'
    /// rounding — the last cycle's until the next one retunes it, as in the C++.
    void clear() @safe pure nothrow @nogc {
        pitch.reset();
        detect.clear();
        detectHz = 0;
        narrow = 1;
        foreach (ref section; band) {
            section.clear();
        }
        detectPeak = PeakFollower.init;
        armed = false;
        lastDetect = 0;
        since = 0;
        lag = 0;
        period = 0;
        cycles = 0;
        bandLevel.clear();
        fullLevel.clear();
        octaveDown.clear();
        twoOctavesDown.clear();
        octaveUp.clear();
        sineSub.clear();
    }

    /// One sample of the tracker and of the Vintage and Range-7:00 octaves, already scaled by
    /// their knobs (the caller adds the Poly shifters).
    float track(float x, ref const Block block, ref const Timing timing)
        @safe pure nothrow @nogc {
        if (pitch.push(x)) {
            retune(timing.sampleRate);
        }
        // The comparator's input is the fundamental, within the divider's band: also what the
        // subs' level follows (the pedal's subs follow the fundamental, not the string's louder
        // harmonics — scaled by everything under 750 Hz they came out ~5 dB loud on a low E).
        const banded = band[1].process(band[0].process(x));
        const expected = pitch.periodSamples();
        const fundamental = expected > 0 ? detect.process(banded) : 0.0f;
        const crossing = compare(fundamental, expected, timing);
        // The envelopes: the fundamental within the divider's band, and the whole input.
        const bandEnvelope = bandLevel.follow(fundamental, timing.envelopeRelease);
        const fullEnvelope = fullLevel.follow(x, timing.envelopeRelease);
        float output = 0;
        if (block.vintage) {
            output += vintage(crossing, bandEnvelope, fullEnvelope, block);
        }
        if (block.sineSub) {
            output += sine(crossing, fullEnvelope, block);
        }
        return output;
    }

    /// A new estimate: the comparator's band-pass follows it once it moves far enough.
    private void retune(float sampleRate) @safe pure nothrow @nogc {
        const estimate = pitch.periodSamples();
        const hz = estimate > 0 ? sampleRate / estimate : 0.0f;
        if (hz > 0 && abs(hz - detectHz) > retuneFraction * hz) {
            detect.coefficients = Coefficients.bandPass(hz, detectQ, sampleRate);
            detectHz = hz;
            const rolloff = 1.0f + pow(hz / bandHz, 8.0f);
            narrow = 1.0f / sqrt(rolloff);
        }
    }

    /// The comparator on the band-passed fundamental: its rising crossings are the input's
    /// cycles; each clocks the flip-flops and measures the period.
    private Crossing compare(float fundamental, float expected, ref const Timing timing)
        @safe pure nothrow @nogc {
        const threshold = max(hysteresis * detectPeak.follow(fundamental, timing.detectRelease),
                              timing.floorLevel);
        since += 1.0f;
        // Where between the samples it crossed: timing to a fraction of a sample keeps the
        // pitch exact and the waves' edges from jumping a whole sample.
        const crossingLag =
            clamp((fundamental - threshold) / max(fundamental - lastDetect, 1e-12f), 0.0f, 1.0f);
        Crossing crossing;
        if (armed && fundamental > threshold &&
            since + lag - crossingLag >= minimumCycle * expected) {
            armed = false;
            crossing.cycle = true;
            crossing.lag = crossingLag;
            const interval = since + lag - crossingLag;
            lag = crossingLag;
            if (abs(interval / expected - 1.0f) < periodTolerance &&
                interval >= timing.shortestPeriod &&
                interval <= timing.longestPeriod) {
                period = interval; // this cycle, exactly
                cycles = min(cycles + 1, 2);
            } else {
                // A new note, or a cycle missed: the estimate, unless the last measured cycle
                // is still near it (YIN's is rougher: switching to it would jerk the
                // oscillators). The note is still there: the synthesized waves keep going.
                if (abs(period / expected - 1.0f) >= periodTolerance) {
                    period = expected;
                }
                cycles = max(cycles, 1);
            }
            since = 0;
            if (octaveDown.flipFlop.toggle()) {
                twoOctavesDown.flipFlop.toggle();
            }
            if (period > 0) {
                // Each sub's rounding at twice its own pitch: the input's, half of it.
                octaveDown.rounding.a = onePoleCoefficient(1.0f, period);
                twoOctavesDown.rounding.a = onePoleCoefficient(0.5f, period);
            }
        } else if (fundamental < -threshold) {
            armed = true;
        }
        lastDetect = fundamental;
        if (since > timing.longestPeriod) {
            cycles = 0; // the note is gone
        }
        return crossing;
    }

    /// Vintage: the divider's subs and the +1 wave.
    private float vintage(Crossing crossing, float bandEnvelope, float fullEnvelope,
        ref const Block block) @safe pure nothrow @nogc {
        // On a toggle, this sample holds the new state only for the crossing's fraction.
        const edge = crossing.cycle ? 2.0f * crossing.lag - 1.0f : 1.0f;
        const twoDownToggled = crossing.cycle && octaveDown.flipFlop.high;
        float output = block.downGain * octaveDownLevel *
                       octaveDown.shape(octaveDown.flipFlop.level * edge * bandEnvelope);
        // The −2 falls off sooner above the band: its envelope is the band's, narrowed again.
        const narrowEnvelope = bandEnvelope * narrow;
        output += block.down2Gain * twoOctavesDownLevel *
                  twoOctavesDown.shape(twoOctavesDown.flipFlop.level *
                                       (twoDownToggled ? edge : 1.0f) * narrowEnvelope);
        const gate = octaveUp.fade(cycles >= 1 && period > 0);
        if (crossing.cycle && period > 0) {
            // Two of its cycles per input cycle, starting at the crossing.
            octaveUp.lock(crossing.lag * 2.0f / period, period, gate);
        }
        if (gate > audibleGate && block.upGain > 0 && period > 0) {
            output += block.upGain * octaveUpLevel * fullEnvelope * gate * upWave(octaveUp.phase);
        }
        if (period > 0) {
            octaveUp.advance(2.0f / period);
        }
        return output;
    }

    /// Range 7:00: a clean sine an octave under the lowest note.
    private float sine(Crossing crossing, float fullEnvelope, ref const Block block)
        @safe pure nothrow @nogc {
        const gate = sineSub.fade(cycles >= 1 && period > 0);
        if (crossing.cycle && period > 0) {
            // Half the lowest note's pitch, pulled to a half cycle per input cycle.
            const target = (octaveDown.flipFlop.high ? 0.0f : 0.5f) + crossing.lag * 0.5f / period;
            sineSub.lock(target, period, gate);
        }
        float output = 0;
        if (gate > audibleGate) {
            const radians = 2.0f * pi * sineSub.phase;
            output = block.downGain * sineSubLevel * fullEnvelope * gate * sin(radians);
        }
        if (period > 0) {
            sineSub.advance(0.5f / period);
        }
        return output;
    }
}

/// One channel's Poly octaves: FilterBankShifter (NAM-X's Transpose) an octave down, under
/// Range's ceiling, and an octave up.
private struct Poly
{
    Section[4] ceiling; // Range: an 8th-order low-pass on what the −1 shifts
    FilterBankShifter down;
    FilterBankShifter up;
    // Whether each ran last block: one switched back on starts clean, not from the audio it
    // held when it stopped (the BUGS.md 05/06 kind of stale state).
    bool downLive;
    bool upLive;

    void prepare(double sampleRate) @safe {
        tune(down, sampleRate, -12); // allocates
        tune(up, sampleRate, 12);
    }

    void clear() @safe nothrow @nogc {
        foreach (ref section; ceiling) {
            section.clear();
        }
        restart(down);
        restart(up);
        downLive = false;
        upLive = false;
    }

    /// This block's shifters: one coming on starts clean.
    void engage(bool downOn, bool upOn) @safe nothrow @nogc {
        if (downOn && !downLive) {
            restart(down);
            foreach (ref section; ceiling) {
                section.clear();
            }
        }
        if (upOn && !upLive) {
            restart(up);
        }
        downLive = downOn;
        upLive = upOn;
    }

    float octaveDown(float x) @safe nothrow @nogc {
        foreach (ref section; ceiling) {
            x = section.process(x);
        }
        return shift(down, x);
    }

    float octaveUp(float x) @safe nothrow @nogc {
        return shift(up, x);
    }
}

// FilterBankShifter (transpose.d) is memory-safe, but its methods aren't annotated @safe: the
// Octave calls them through these until they are.
private void tune(ref FilterBankShifter shifter, double sampleRate, float semitones) @trusted {
    shifter.prepare(sampleRate);
    shifter.semitones(semitones);
}

private void restart(ref FilterBankShifter shifter) @trusted nothrow @nogc {
    shifter.reset();
}

private float shift(ref FilterBankShifter shifter, float x) @trusted nothrow @nogc {
    return shifter.process(x);
}

/// A flip-flop: ±1, toggled by each clock.
private struct FlipFlop
{
    bool high = true;

    float level() const @safe pure nothrow @nogc {
        return high ? 1.0f : -1.0f;
    }

    /// Toggles; true on the way up, which clocks the next divider.
    bool toggle() @safe pure nothrow @nogc {
        high = !high;
        return high;
    }
}

/// A divider's voice: its flip-flop's square, rounded by a one-pole at twice the voice's own
/// pitch (retuned every input cycle) and high-passed at 15 Hz (the tops sag).
private struct Divider
{
    FlipFlop flipFlop;
    OnePole rounding;
    OnePole sag;

    float shape(float square) @safe pure nothrow @nogc {
        return sag.highPass(rounding.lowPass(square));
    }

    void clear() @safe pure nothrow @nogc {
        flipFlop = FlipFlop.init;
        rounding.y = 0;
        sag.y = 0;
    }
}

/// An oscillator locked to the input's cycles, a phase-locked loop: each cycle's phase error
/// is spread over the next one (snapping it each cycle clicked). It fades in and out over
/// ~5 ms.
private struct LockedOscillator
{
    float phase = 0; // in cycles
    float pull = 0; // per sample, toward the input's last cycle
    OnePole gate;

    /// This sample's level, fading toward on or off.
    float fade(bool sounding) @safe pure nothrow @nogc {
        return gate.lowPass(sounding ? 1.0f : 0.0f);
    }

    /// An input cycle `period` samples long: aim for `target` (cycles) — at once while it is
    /// silent at `level`, else over the next cycle.
    void lock(float target, float period, float level) @safe pure nothrow @nogc {
        const error = wrapUnit(target - phase + 0.5f) - 0.5f;
        if (level < silentGate) {
            phase = wrapUnit(phase + error); // silent: start in step
            pull = 0;
        } else {
            pull = error / period;
        }
    }

    void advance(float step) @safe pure nothrow @nogc {
        phase = wrapUnit(phase + step + pull);
    }

    void clear() @safe pure nothrow @nogc {
        phase = 0;
        pull = 0;
        gate.y = 0;
    }
}

/// A peak follower: instant attack, exponential release.
private struct PeakFollower
{
    float level = 0;

    float follow(float x, float release) @safe pure nothrow @nogc {
        level = max(abs(x), level * release);
        return level;
    }
}

/// A peak follower smoothed by a one-pole low-pass.
private struct Envelope
{
    PeakFollower peak;
    OnePole smoothing;

    float follow(float x, float release) @safe pure nothrow @nogc {
        return smoothing.lowPass(peak.follow(x, release));
    }

    void clear() @safe pure nothrow @nogc {
        peak = PeakFollower.init;
        smoothing.y = 0;
    }
}

/// A one-pole low-pass, y += a·(x − y), or its complement.
private struct OnePole
{
    float a = 1;
    float y = 0;

    float lowPass(float x) @safe pure nothrow @nogc {
        y += a * (x - y);
        return y;
    }

    float highPass(float x) @safe pure nothrow @nogc {
        return x - lowPass(x);
    }
}

/// A biquad's coefficients (a0 = 1): RBJ's designs in single precision, as the C++ effect
/// designs them (filters.d's run in double).
private struct Coefficients
{
    float b0 = 1;
    float b1 = 0;
    float b2 = 0;
    float a1 = 0;
    float a2 = 0;

    /// The corner held under 0.45 × the rate.
    static Coefficients lowPass(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const w = 2.0f * pi * min(hz, 0.45f * sampleRate) / sampleRate;
        const alpha = sin(w) / (2.0f * q);
        const c = cos(w);
        const a0 = 1.0f + alpha;
        Coefficients design;
        design.b0 = (1.0f - c) / 2.0f / a0;
        design.b1 = (1.0f - c) / a0;
        design.b2 = design.b0;
        design.a1 = -2.0f * c / a0;
        design.a2 = (1.0f - alpha) / a0;
        return design;
    }

    /// 0 dB at `hz`.
    static Coefficients bandPass(float hz, float q, float sampleRate) @safe pure nothrow @nogc {
        const w = 2.0f * pi * min(hz, 0.45f * sampleRate) / sampleRate;
        const alpha = sin(w) / (2.0f * q);
        const a0 = 1.0f + alpha;
        Coefficients design;
        design.b0 = alpha / a0;
        design.b1 = 0;
        design.b2 = -alpha / a0;
        design.a1 = -2.0f * cos(w) / a0;
        design.a2 = (1.0f - alpha) / a0;
        return design;
    }
}

/// A biquad section in transposed direct form II.
private struct Section
{
    Coefficients coefficients;
    float s1 = 0;
    float s2 = 0;

    float process(float x) @safe pure nothrow @nogc {
        const y = coefficients.b0 * x + s1;
        s1 = coefficients.b1 * x - coefficients.a1 * y + s2;
        s2 = coefficients.b2 * x - coefficients.a2 * y;
        return y;
    }

    void clear() @safe pure nothrow @nogc {
        s1 = 0;
        s2 = 0;
    }
}

/// The knobs' audio taper as a gain: 7:00 mutes.
private float knobGain(float percent) @safe pure nothrow @nogc {
    const fraction = percent / 100.0f;
    if (fraction <= 0) {
        return 0;
    }
    return dbToGain(knobMap(clockPositions, knobDb, fraction));
}

/// Range's ceiling at `fraction` of its travel (above the sine engine's sliver).
private float ceilingHz(float fraction) @safe pure nothrow @nogc
in (fraction > rangeSineMaximum) {
    return knobMapLog(rangePositions, rangeCeilingHz, fraction);
}

/// The +1 wave at `phase` (cycles).
private float upWave(float phase) @safe pure nothrow @nogc {
    float wave = 0;
    foreach (k, harmonic; upHarmonics) {
        const radians = 2.0f * pi * (k + 1) * phase;
        wave += harmonic * sin(radians);
    }
    return wave;
}

/// A one-pole low-pass's coefficient for a corner at `frequency` cycles per `rate` samples.
private float onePoleCoefficient(float frequency, float rate) @safe pure nothrow @nogc {
    return 1.0f - exp(-2.0f * pi * frequency / rate);
}

/// A peak follower's release per sample.
private float releaseCoefficient(float milliseconds, float sampleRate) @safe pure nothrow @nogc {
    return exp(-1000.0f / (milliseconds * sampleRate));
}

private float wrapUnit(float phase) @safe pure nothrow @nogc {
    return phase - floor(phase);
}

unittest {
    // Split blocks change nothing, in either engine; a mono block is mirrored to the right.
    foreach (mode; [OctaveMode.vintage, OctaveMode.poly]) {
        OctaveParameters parameters = {enabled: true, upPercent: 60, down2Percent: 70, mode: mode};
        Octave whole, split;
        whole.prepare(48_000);
        split.prepare(48_000);
        float[4800] a = void, ar = 0, b = void, br = 0;
        foreach (i, ref sample; a) {
            sample = 0.5f * sin(2.0f * pi * 110.0f * i / 48_000.0f);
        }
        b[] = a[];
        whole.process(a[], ar[], Routing.mono, parameters);
        split.process(b[0 .. 1711], br[0 .. 1711], Routing.mono, parameters);
        split.process(b[1711 .. $], br[1711 .. $], Routing.mono, parameters);
        assert(a == b && ar == br && a == ar);
    }

    // With every octave at 7:00 it's the dry path: clipped at −14.1 dBFS, at Direct's gain.
    Octave dry;
    dry.prepare(44_100);
    OctaveParameters direct = {enabled: true, downPercent: 0};
    float[3] loud = [0.05f, 0.5f, -0.5f], other = 0;
    dry.process(loud[], other[], Routing.mono, direct);
    const gain = dbToGain(directDb);
    const clip = dbToGain(referenceDbfs + clipDb);
    assert(loud == [gain * 0.05f, gain * clip, gain * -clip]);

    // Disabled, nothing is touched.
    direct.enabled = false;
    float[4] untouched = 0.25f, right = 0;
    dry.process(untouched[], right[], Routing.stereo, direct);
    assert(untouched == [0.25f, 0.25f, 0.25f, 0.25f] && right == [0.0f, 0.0f, 0.0f, 0.0f]);
}
