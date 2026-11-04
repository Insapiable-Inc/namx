module namx.dsp.drive;

import namx.dsp.core : RightChannel, Routing, dbToGain, powf;
import namx.interop.effects : Clipper;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import std.algorithm : clamp;
import std.math : exp, isFinite, PI;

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

    @disable this(this); // the circuits are native objects

    private Clipper[2] circuits; // [0] the left (or mono) channel's
    private float[2] tone = 0; // each channel's low-pass state
    private float rate = 0;
    private RightChannel right;

    /// Creates the circuits for `sampleRate` (allocates natively) and resets.
    void prepare(double sampleRate)
    in (isFinite(sampleRate) && sampleRate > 0) {
        foreach (ref circuit; circuits) {
            circuit.prepare(sampleRate);
        }
        rate = cast(float) sampleRate;
        reset();
    }

    /// Frees the circuits.
    void dispose() nothrow @nogc {
        foreach (ref circuit; circuits) {
            circuit.dispose();
        }
    }

    void reset() nothrow @nogc {
        foreach (ref circuit; circuits) {
            circuit.reset();
        }
        tone[] = 0;
        right.reset();
    }

    /// The oversampling's latency while it runs, in ms.
    double latencyMs(bool enabled) const nothrow @nogc {
        return enabled && rate > 0 ? Clipper.latencySamples / rate * 1000 : 0;
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in DriveParameters parameters) nothrow @nogc
    in (left.length == rightBuffer.length && rate > 0) {
        if (!parameters.enabled) {
            return;
        }
        // No stereo output: an expanded block is a mono one.
        const stereo = routing == Routing.stereo;
        if (right.needsSync(stereo ? Routing.stereo : Routing.mono)) {
            // The circuit can't be copied (its elements refer to each other): a cleared one
            // settles within a few samples and has no tail (DriveProcessor::sync_right_channel).
            circuits[1].reset();
            tone[1] = tone[0];
        }
        const drive = clamp(parameters.drivePercent, 0.0f, 100.0f) / 100;
        const toneFraction = clamp(parameters.tonePercent, 0.0f, 100.0f) / 100;
        const cornerHz = toneLowestHz * powf(toneSweepRatio, toneFraction);
        const toneStep = 1 - exp(-2.0f * cast(float) PI * cornerHz / rate);
        const level = dbToGain(parameters.levelDb) * makeupGain;
        run(left, 0, drive, toneStep, level);
        if (stereo) {
            run(rightBuffer, 1, drive, toneStep, level);
        } else {
            rightBuffer[] = left[];
        }
    }

    /// One channel through its circuit, the tone low-pass and Level, in place.
    private void run(float[] samples, size_t channel, float drive, float toneStep, float level)
        nothrow @nogc {
        circuits[channel].drive(drive);
        foreach (ref sample; samples) {
            tone[channel] += toneStep * (circuits[channel].process(sample) - tone[channel]);
            sample = tone[channel] * level;
        }
    }
}
