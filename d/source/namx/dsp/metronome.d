/// The metronome: clicks mixed in after the output gain and meter, before the limiter (it isn't
/// an effect: not in the chain, not metered). Its sounds are synthesized in `prepare`; nothing
/// after that allocates.
module namx.dsp.metronome;

import namx.dsp.core : dbToGain, maximumSampleRateHz, minimumSampleRateHz;
import namx.dsp.math : pi, cos, exp, sin;
import std.algorithm : clamp, max, min;
import std.math : abs, isFinite;

/// The longest bar, in beats.
enum maximumBeats = 16;
/// The tempo's range, in beats per minute.
enum double slowestBpm = 20;
enum double fastestBpm = 400; /// ditto
/// Clicks per beat, at most (4: sixteenths in 4/4).
enum maximumSubdivision = 4;
/// Bars of count-in, at most.
enum maximumCountInBars = 4;
/// `currentBeat` while stopped.
enum noBeat = -1;

/// How a beat clicks, if at all.
enum Accent : uint
{
    mute,
    soft,
    normal,
    strong,
}

/// The sound set.
enum ClickSound
{
    click,
    wood,
    beep,
}

/// A bar's accents are packed as the presets store them: `accentBits` per beat, the first beat
/// in the lowest bits.
private enum accentBits = 2;
private enum uint accentMask = (1u << accentBits) - 1;

/// Beat `beat`'s accent in `packed`.
Accent accentOf(uint packed, int beat) @safe pure nothrow @nogc
in (beat >= 0 && beat < maximumBeats) {
    return cast(Accent)((packed >> (accentBits * beat)) & accentMask);
}

/// `packed` with beat `beat`'s accent made `accent`.
uint withAccent(uint packed, int beat, Accent accent) @safe pure nothrow @nogc
in (beat >= 0 && beat < maximumBeats) {
    return (packed & ~(accentMask << (accentBits * beat))) |
           (cast(uint) accent << (accentBits * beat));
}

/// A bar's default accents: the first beat strong, the others normal. In a compound meter (an
/// eighth-note unit or shorter, the beats in threes: 6/8, 9/8, 12/8) each group's first beat is
/// normal and the other two soft.
uint defaultAccents(int beats, int unit) @safe pure nothrow @nogc {
    beats = clamp(beats, 1, maximumBeats);
    const compound = unit >= 8 && beats > 3 && beats % 3 == 0;
    uint packed = 0;
    foreach (beat; 0 .. beats) {
        const accent = beat == 0 ? Accent.strong
                     : compound && beat % 3 != 0 ? Accent.soft : Accent.normal;
        packed = withAccent(packed, beat, accent);
    }
    return packed;
}

struct MetronomeParameters
{
    bool running = false;
    /// After the count-in, no clicks: the player keeps time alone.
    bool silentAfter = false;
    double bpm = 120; /// `slowestBpm` … `fastestBpm`
    int beats = 4; /// per bar, 1 … `maximumBeats`
    int unit = 4; /// the note a beat is: 2, 4, 8 or 16 (a half note … a sixteenth)
    int subdivision = 1; /// clicks per beat, 1 … `maximumSubdivision`
    int countInBars = 0; /// 0 … `maximumCountInBars`
    uint accents = defaultAccents(4, 4); /// packed: see `accentOf`
    ClickSound sound = ClickSound.click;
    float volumeDb = -6;
    float pan = 0; /// −1 left … +1 right
}

/// A sound's three clicks.
private enum Click
{
    downbeat, // a bar's first beat (or a strong one)
    beat,
    subdivision,
}

/// How one click is synthesized: a tone (a sine with a linear attack and an exponential decay),
/// or wood (a decaying noise burst through a resonant band-pass at `hz`).
private struct ClickShape
{
    bool wood;
    double hz;
    double seconds; // its length
    double decaySeconds = 0; // a tone's decay time constant
    double attackSeconds = 0; // a tone's attack
}

private ClickShape tone(double hz, double seconds, double decaySeconds, double attackSeconds)
    @safe pure nothrow @nogc {
    return ClickShape(false, hz, seconds, decaySeconds, attackSeconds);
}

private ClickShape woodBlock(double hz, double seconds) @safe pure nothrow @nogc {
    return ClickShape(true, hz, seconds);
}

/// Each sound's clicks, in `Click` order.
private static immutable ClickShape[3][3] clickShapes = [
    ClickSound.click: [tone(2000, 0.030, 0.006, 0.0005), tone(1500, 0.030, 0.006, 0.0005),
                       tone(1000, 0.020, 0.004, 0.0005)],
    ClickSound.wood: [woodBlock(1700, 0.060), woodBlock(1150, 0.060), woodBlock(850, 0.045)],
    ClickSound.beep: [tone(1760, 0.070, 0.050, 0.002), tone(880, 0.070, 0.050, 0.002),
                      tone(660, 0.045, 0.030, 0.002)],
];

/// Every click is scaled to this peak.
private enum float clickPeak = 0.9f;
/// A soft beat's and a subdivision's level, re a beat's.
private enum float softBeatGain = 0.45f;
private enum float subdivisionGain = 0.55f;
/// Wood: the band-pass's Q, and the noise burst's decay time constant.
private enum double woodQ = 9.0;
private enum double woodNoiseDecaySeconds = 0.0015;
/// Wood's noise: a fixed linear congruential sequence (the sound is the same every time); its
/// top 24 bits over 2²³, less 1, span [−1, 1).
private enum uint noiseSeed = 0x1234567u;
private enum uint noiseMultiplier = 1664525u;
private enum uint noiseIncrement = 1013904223u;
private enum double noiseHalfSpan = 1 << 23;

struct Metronome
{
    @disable this(this);

    /// A click playing.
    private struct Voice
    {
        const(float)[] samples; // empty: free
        size_t position;
        float gain = 0;
    }

    /// One block's settings, from the parameters.
    private struct Block
    {
        int beats;
        int subdivisions;
        bool silentAfterCount;
        ClickSound sound;
        uint accents;
    }

    private float[][Click.max + 1][ClickSound.max + 1] sounds;
    private Voice[2] voices; // two: a new click doesn't cut off the one still ringing
    private double rate = 0;
    private double untilNext = 0; // samples from the block's start to the next tick
    private int tick; // in the beat
    private int beat; // in the bar
    private int countLeft; // bars of count-in still to play
    private bool wasRunning;
    private int beatShown = noBeat;
    private bool countingShown;

    /// The beat sounding (`noBeat` while stopped), for the UI.
    int currentBeat() const @safe pure nothrow @nogc {
        return beatShown;
    }

    /// Whether that beat is in the count-in.
    bool counting() const @safe pure nothrow @nogc {
        return countingShown;
    }

    /// Synthesizes the sounds for `sampleRate`, silencing the clicks playing (a running
    /// metronome keeps its place). Allocates.
    void prepare(double sampleRate) @safe nothrow
    in (isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
        sampleRate <= maximumSampleRateHz) {
        voices[] = Voice.init;
        rate = sampleRate;
        foreach (sound, shapes; clickShapes) {
            foreach (click, shape; shapes) {
                sounds[sound][click] = synthesize(shape);
            }
        }
    }

    /// Adds the clicks to the block (the metronome's level and pan on them).
    void process(float[] left, float[] right, in MetronomeParameters parameters) @safe nothrow
        @nogc
    in (left.length == right.length && rate > 0 && isFinite(parameters.bpm)) {
        transport(parameters);
        const volume = dbToGain(parameters.volumeDb);
        // Constant power: a quarter turn from all left to all right.
        const pan = clamp(parameters.pan, -1.0f, 1.0f);
        const leftGain = volume * cos((pan + 1) * 0.25f * cast(float) pi);
        const rightGain = volume * sin((pan + 1) * 0.25f * cast(float) pi);
        if (!parameters.running) {
            render(left, right, 0, left.length, leftGain, rightGain); // the last clicks ring out
            return;
        }
        const block = configure(parameters);
        const unit = parameters.unit == 2 || parameters.unit == 8 || parameters.unit == 16
                         ? parameters.unit
                         : 4;
        const interval = rate * 60 / clamp(parameters.bpm, slowestBpm, fastestBpm) *
                         (4.0 / unit) / block.subdivisions;
        size_t done = 0;
        double until = untilNext;
        while (until < left.length) {
            const at = max(done, cast(size_t) until);
            render(left, right, done, at, leftGain, rightGain);
            done = at;
            step(block);
            until += interval;
        }
        render(left, right, done, left.length, leftGain, rightGain);
        untilNext = until - left.length;
    }

    /// Starting: the first beat now, the count-in first. Stopping: no beat shown.
    private void transport(in MetronomeParameters parameters) @safe nothrow @nogc {
        if (parameters.running && !wasRunning) {
            untilNext = 0;
            tick = beat = 0;
            countLeft = clamp(parameters.countInBars, 0, maximumCountInBars);
        } else if (!parameters.running && wasRunning) {
            beatShown = noBeat;
            countingShown = false;
        }
        wasRunning = parameters.running;
    }

    private Block configure(in MetronomeParameters parameters) const @safe pure nothrow @nogc {
        Block block;
        block.beats = clamp(parameters.beats, 1, maximumBeats);
        block.subdivisions = clamp(parameters.subdivision, 1, maximumSubdivision);
        block.silentAfterCount = parameters.silentAfter && parameters.countInBars > 0;
        block.sound = parameters.sound <= ClickSound.max ? parameters.sound : ClickSound.click;
        block.accents = parameters.accents;
        return block;
    }

    /// The tick due now: its click (a beat's by its accent — the count-in's: strong, then
    /// normal —, or a subdivision's), then on to the next.
    private void step(ref const Block block) @safe nothrow @nogc {
        if (beat >= block.beats) {
            beat = 0; // the bar got shorter
        }
        const countIn = countLeft > 0;
        const audible = countIn || !block.silentAfterCount;
        const accent = countIn ? (beat == 0 ? Accent.strong : Accent.normal)
                               : accentOf(block.accents, beat);
        const clicks = audible && accent != Accent.mute;
        if (tick == 0) {
            beatShown = beat;
            countingShown = countIn;
            if (clicks) {
                trigger(sounds[block.sound][accent == Accent.strong ? Click.downbeat : Click.beat],
                        accent == Accent.soft ? softBeatGain : 1);
            }
        } else if (clicks) {
            trigger(sounds[block.sound][Click.subdivision], subdivisionGain);
        }
        if (++tick >= block.subdivisions) {
            tick = 0;
            if (++beat >= block.beats) {
                beat = 0;
                if (countLeft > 0) {
                    --countLeft;
                }
            }
        }
    }

    /// Starts `samples` on a free voice, else on the one that has played longest.
    private void trigger(const(float)[] samples, float gain) @safe nothrow @nogc {
        size_t voice = 0;
        if (voices[0].samples.length) {
            const secondFree = !voices[1].samples.length;
            voice = secondFree || voices[1].position > voices[0].position ? 1 : 0;
        }
        voices[voice] = Voice(samples, 0, gain);
    }

    /// The voices playing, added to frames `first` until `last`.
    private void render(float[] left, float[] right, size_t first, size_t last, float leftGain,
        float rightGain) @safe nothrow @nogc {
        foreach (ref voice; voices) {
            if (!voice.samples.length) {
                continue;
            }
            foreach (i; first .. last) {
                const sample = voice.samples[voice.position] * voice.gain;
                left[i] += sample * leftGain;
                right[i] += sample * rightGain;
                if (++voice.position >= voice.samples.length) {
                    voice.samples = null;
                    break;
                }
            }
        }
    }

    private float[] synthesize(in ClickShape shape) const @safe nothrow {
        auto samples = new float[cast(size_t)(shape.seconds * rate)];
        if (shape.wood) {
            renderWood(samples, shape.hz);
        } else {
            renderTone(samples, shape);
        }
        float peak = 0;
        foreach (x; samples) {
            peak = max(peak, abs(x));
        }
        if (peak > 0) {
            samples[] *= clickPeak / peak;
        }
        return samples;
    }

    private void renderTone(float[] samples, in ClickShape shape) const @safe pure nothrow
        @nogc {
        foreach (i, ref x; samples) {
            const t = i / rate;
            x = cast(float)(sin(2 * pi * shape.hz * t) * min(1.0, t / shape.attackSeconds) *
                            exp(-t / shape.decaySeconds));
        }
    }

    /// Noise through a band-pass (the Audio EQ Cookbook's, 0 dB at its peak).
    private void renderWood(float[] samples, double hz) const @safe pure nothrow @nogc {
        const w = 2 * pi * hz / rate;
        const alpha = sin(w) / (2 * woodQ);
        const a0 = 1 + alpha;
        const b0 = alpha / a0;
        const b2 = -alpha / a0;
        const a1 = -2 * cos(w) / a0;
        const a2 = (1 - alpha) / a0;
        double x1 = 0;
        double x2 = 0;
        double y1 = 0;
        double y2 = 0;
        uint seed = noiseSeed;
        foreach (i, ref x; samples) {
            seed = seed * noiseMultiplier + noiseIncrement;
            const noise =
                ((seed >> 8) / noiseHalfSpan - 1) * exp(-(i / rate) / woodNoiseDecaySeconds);
            const y = b0 * noise + b2 * x2 - a1 * y1 - a2 * y2;
            x2 = x1;
            x1 = noise;
            y2 = y1;
            y1 = y;
            x = cast(float) y;
        }
    }
}
