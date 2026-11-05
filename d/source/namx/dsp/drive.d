module namx.dsp.drive;

import namx.dsp.core : dbToGain, stepForCorner;
import namx.dsp.effect : Channels, Id, Knob, StereoOutput;
import namx.dsp.math : floatPi, exp, pow;
import namx.dsp.tubescreamer : ClippingStage;
import std.math : isFinite;

/// The Overdrive, in front of the amp (DriveProcessor.*): the Tube Screamer's clipping stage
/// modelled as a circuit (tubescreamer.d, a wave digital filter: only what's above ~720 Hz
/// gets the gain and the diodes, the clean signal is added back), then a tone low-pass and
/// Level. No stereo output: a stereo input runs each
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

    private struct Channel
    {
        ClippingStage circuit;
        float tone = 0; // the low-pass's state

        void reset() nothrow @nogc {
            circuit.reset();
            tone = 0;
        }

        /// The circuit is cleared rather than copied, as the C++ does (chowdsp's elements
        /// refer to each other): it settles within a few samples and has no tail.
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

    private float sampleRate = 0;

    /// Prepares the circuits for `rate` and resets.
    void prepare(double rate)
    in (isFinite(rate) && rate > 0) {
        foreach (ref channel; channels) {
            channel.circuit.prepare(rate);
        }
        sampleRate = cast(float) rate;
        reset();
    }

    /// The oversampling's latency while it runs, in ms (0 while disabled).
    double latencyMs(in DriveParameters parameters) const nothrow @nogc {
        return parameters.enabled && sampleRate > 0
                   ? ClippingStage.latencySamples / sampleRate * 1000
                   : 0;
    }

    private Block configure(in DriveParameters parameters) const nothrow @nogc {
        const cornerHz = toneLowestHz * pow(toneSweepRatio, parameters.tonePercent / 100);
        return Block(parameters.drivePercent / 100, stepForCorner!float(cornerHz, sampleRate),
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
