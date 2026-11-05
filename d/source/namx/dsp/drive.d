module namx.dsp.drive;

import namx.dsp.core : dbToGain;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput;
import namx.dsp.math : floatPi, exp, pow;
import namx.interop.effects : Clipper;
import std.math : isFinite;

/// The Overdrive, in front of the amp (DriveProcessor.*): the Tube Screamer's clipping stage
/// modelled as a circuit (TubeScreamerClipper.h, a wave digital filter run natively through
/// the effects bridge: only what's above ~720 Hz gets the gain and the diodes, the clean signal
/// is added back), then a tone low-pass and Level. No stereo output: a stereo input runs each
/// channel through its own circuit.
struct DriveParameters
{
    bool enabled = false;
    @Knob("Drive", 0, 100, "%") float drivePercent = 25;
    @Knob("Tone", 0, 100, "%") float tonePercent = 55;
    @Knob("Level", -20, 20, "dB") float levelDb = 6;
}

/// Tone sweeps its low-pass over one decade, from 600 Hz to 6 kHz.
private enum float toneLowestHz = 600.0f;
private enum float toneSweepRatio = 10.0f;

/// The output's trim: Level 0 dB matches the pedal's nominal level.
private enum float makeupGain = 0.255f;

@Id("drive")
struct Drive
{
    alias Parameters = DriveParameters;
    enum stereoOutput = StereoOutput.none;

    mixin Channels;

    @disable this(this); // the circuits are native objects

    private struct Channel
    {
        Clipper circuit;
        float tone = 0; // the low-pass's state

        void reset() nothrow @nogc {
            circuit.reset();
            tone = 0;
        }

        /// The circuit can't be copied (its elements refer to each other): a cleared one
        /// settles within a few samples and has no tail.
        void copyFrom(ref const Channel left) nothrow @nogc {
            circuit.reset();
            tone = left.tone;
        }
    }

    /// One block's settings, from the knobs.
    private struct Block
    {
        float drive; // 0–1
        float toneStep; // the low-pass's step per sample
        float level; // Level and the trim
    }

    private float rate = 0;

    /// Creates the circuits for `sampleRate` (allocates natively) and resets.
    void prepare(double sampleRate)
    in (isFinite(sampleRate) && sampleRate > 0) {
        foreach (ref channel; channels) {
            channel.circuit.prepare(sampleRate);
        }
        rate = cast(float) sampleRate;
        reset();
    }

    /// Frees the circuits.
    void dispose() nothrow @nogc {
        foreach (ref channel; channels) {
            channel.circuit.dispose();
        }
    }

    /// The oversampling's latency while it runs, in ms.
    double latencyMs(bool enabled) const nothrow @nogc {
        return enabled && rate > 0 ? Clipper.latencySamples / rate * 1000 : 0;
    }

    private Block configure(in DriveParameters parameters) const nothrow @nogc {
        const cornerHz = toneLowestHz * pow(toneSweepRatio, parameters.tonePercent / 100);
        return Block(parameters.drivePercent / 100, 1 - exp(-2.0f * floatPi * cornerHz / rate),
                     dbToGain(parameters.levelDb) * makeupGain);
    }

    /// One channel through its circuit, the tone low-pass and Level, in place.
    private void run(ref Channel channel, float[] samples, ref const Block block) nothrow @nogc {
        channel.circuit.drive(block.drive);
        foreach (ref sample; samples) {
            channel.tone += block.toneStep * (channel.circuit.process(sample) - channel.tone);
            sample = channel.tone * block.level;
        }
    }
}
