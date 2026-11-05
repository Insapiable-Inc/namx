/// The amplifier: a NAM model (namx.nam), one instance per channel, at the engine's rate
/// (resampled when trained at another), its loudness normalized to the official plugin's level,
/// with Input before it and Level after. Models are built on the control thread and published;
/// the audio thread fades a new one in.
module namx.dsp.amplifier;

import namx.dsp.core : ExpandedBlocks, RightChannel, Routing, dbToGain, maximumSampleRateHz,
    minimumSampleRateHz, stepForTime;
import namx.dsp.effect : Id, Knob, StereoOutput;
import namx.dsp.math : pow;
import namx.dsp.publication : Publication;
import namx.nam.file : NamFile;
import namx.nam.model : create;
import namx.nam.resampler : playing;
import std.algorithm : clamp, max;
import std.math : abs, isFinite;

/// The official plugin's "Normalized" output level, in dB.
private enum double normalizationTargetDb = -18.0;
/// The normalization moves the level at most this far either way, so a model with a nonsense
/// loudness doesn't jump.
private enum double maximumNormalizationDb = 24.0;
/// Input and Level glide to a new value over about this long.
private enum float gainGlideSeconds = 0.02f;
/// A new model, or a right one that hasn't played yet, fades in over this long.
private enum double modelFadeSeconds = 0.015;
/// A glide within this fraction of its target lands on it.
private enum float gainSettledTolerance = 1e-4f;

struct AmplifierParameters
{
    bool enabled = true;
    /// The model's loudness brought to the official plugin's level.
    bool normalize = true;
    /// Before the model.
    @Knob("Input", -20, 20, "dB") float inputDb = 0;
    /// After the model's loudness normalization.
    @Knob("Level", -20, 20, "dB") float outputDb = 0;
}

/// A model ready to play: an instance per channel (each keeps its own state), at the engine's
/// rate, prepared for its largest block.
private struct PreparedModel
{
    import namx.nam.model : Model;

    Model left;
    Model right;
    float normalization = 1; // to the loudness target
    size_t maximum;
}

@Id("nam")
struct Amplifier
{
    alias Parameters = AmplifierParameters;
    enum stereoOutput = StereoOutput.none;

    private Publication!PreparedModel models;
    private NamFile file; // the model playing, parsed: rebuilt from here at another rate or size
    private bool hasFile;
    private float[] scratch; // a block's model output
    private double sampleRate = 0;
    private float inputGain = 1;
    private float outputGain = 1;
    private float glideStep = 0; // the gains' one-pole step per sample
    private PreparedModel* previous; // the last block's model: another one fades in
    private RightChannel!(ExpandedBlocks.skipRight) rightState; // a right model that hasn't run
    private size_t fadeRemaining;
    private size_t fadeTotal = 1;

    @disable this(this); // the published models are this one's to free

    /// Ready for `rate` and blocks of up to `maximumFrames`: the model playing is rebuilt
    /// for them (from memory, not the file). Allocates; the stream must be stopped.
    void prepare(double rate, size_t maximumFrames)
    in (isFinite(rate) && rate >= minimumSampleRateHz &&
        rate <= maximumSampleRateHz && maximumFrames > 0 && maximumFrames <= int.max) {
        if (rate == sampleRate && maximumFrames == scratch.length) {
            return;
        }
        sampleRate = rate;
        glideStep = stepForTime(gainGlideSeconds, rate);
        scratch = new float[maximumFrames];
        if (hasFile) {
            models.publish(build(file));
        }
    }

    /// Loads `filename`'s model and publishes it; the one playing goes on until the next block.
    ///
    /// Throws: NamError (a malformed or unsupported model), or a file or JSON error — the model
    /// playing stays.
    void load(string filename)
    in (sampleRate > 0, "prepare first") {
        auto parsed = NamFile.read(filename);
        models.publish(build(parsed));
        file = parsed;
        hasFile = true;
    }

    /// No model: the amplifier passes the signal through.
    void unload() {
        models.publish(null);
        file = NamFile.init;
        hasFile = false;
    }

    /// Frees the models no block can still hold (all of them once the stream is `stopped`).
    void reclaim(bool stopped = false) {
        models.reclaim(stopped);
    }

    /// Unloads and frees everything (the stream stopped).
    void dispose() {
        models.dispose();
    }

    /// Nothing to clear: the models carry no recurrent state (a WaveNet's or a Linear's history
    /// scrolls even a NaN out within its receptive field), and settling one again would take a
    /// prewarm, too slow for the audio thread.
    void reset() nothrow @nogc {
    }

    /// The audio thread's (the engine's report): the model's latency (its resamplers'), in ms
    /// (0 while disabled).
    double latencyMs(in AmplifierParameters parameters) nothrow @nogc {
        auto model = parameters.enabled ? models.acquire() : null;
        return model && sampleRate > 0 ? model.left.latencySamples() / sampleRate * 1000 : 0;
    }

    void process(float[] left, float[] right, Routing routing, in AmplifierParameters parameters)
        nothrow @nogc
    in (left.length == right.length) {
        scope (exit) {
            models.endBlock();
        }
        if (!parameters.enabled) {
            return;
        }
        const stereo = routing == Routing.stereo;
        // A new model (or none), and a right model that hasn't run, fade in: the audio thread
        // sees the swap itself, so the fade can't land on the model before it.
        auto model = models.acquire();
        const swapped = model !is previous;
        previous = model;
        const rightStarts = rightState.needsSync(routing);
        if (swapped || rightStarts) {
            fadeTotal = max(size_t(1), cast(size_t)(sampleRate * modelFadeSeconds));
            fadeRemaining = fadeTotal;
        }
        if (model && left.length <= model.maximum && left.length <= scratch.length) {
            glide(left, right, stereo, inputGain, dbToGain(parameters.inputDb));
            model.left.process(left, scratch[0 .. left.length]);
            left[] = scratch[0 .. left.length];
            if (stereo) {
                model.right.process(right, scratch[0 .. right.length]);
                right[] = scratch[0 .. right.length];
            }
            const target = (parameters.normalize ? model.normalization : 1) *
                           dbToGain(parameters.outputDb);
            if (swapped) {
                outputGain = target; // the fade hides the step
            }
            glide(left, right, stereo, outputGain, target);
        }
        if (!stereo) {
            right[] = left[];
        }
        fadeIn(left, right);
    }

    /// A model built from `parsed` for this rate and block size, per channel.
    private PreparedModel* build(ref const NamFile parsed) {
        auto next = new PreparedModel;
        next.left = playing(create(parsed), sampleRate);
        next.right = playing(create(parsed), sampleRate);
        next.left.prepare(scratch.length);
        next.right.prepare(scratch.length);
        next.maximum = scratch.length;
        if (next.left.hasLoudness) {
            next.normalization = normalization(next.left.loudnessDb);
        }
        return next;
    }

    /// `gain` gliding toward `target` over the block, applied to it.
    private void glide(float[] left, float[] right, bool stereo, ref float gain, float target)
        nothrow @nogc {
        foreach (i, ref x; left) {
            if (gain != target) {
                gain += (target - gain) * glideStep;
            }
            x *= gain;
            if (stereo) {
                right[i] *= gain;
            }
        }
        if (abs(gain - target) < gainSettledTolerance * target) {
            gain = target;
        }
    }

    /// The fade under way, from silence up, over the block.
    private void fadeIn(float[] left, float[] right) nothrow @nogc {
        foreach (i; 0 .. left.length) {
            if (!fadeRemaining) {
                break;
            }
            const gain = 1 - cast(float) fadeRemaining / cast(float) fadeTotal;
            left[i] *= gain;
            right[i] *= gain;
            --fadeRemaining;
        }
    }
}

/// The gain that brings a model of measured loudness `loudnessDb` to the target.
private float normalization(double loudnessDb) @safe pure nothrow @nogc {
    const db = clamp(normalizationTargetDb - loudnessDb, -maximumNormalizationDb,
                     maximumNormalizationDb);
    return cast(float) pow(10.0, db / 20);
}
