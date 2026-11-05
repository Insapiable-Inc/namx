module namx.dsp.amplifier;

import namx.dsp.core : Routing, dbToGain, maximumSampleRateHz, minimumSampleRateHz, stepForTime;
import namx.dsp.effect : Id, Knob, StereoOutput;
import namx.dsp.publication : Publication;
import namx.nam.file : NamFile;
import namx.nam.model : Model, create;
import namx.nam.resampler : playing;
import std.math : abs, pow;
import std.algorithm : clamp, max;

private enum normalizationTargetDb = -18.0;
private enum maximumNormalizationDb = 24.0;
private enum gainGlideSeconds = 0.02f;
private enum modelFadeSeconds = 0.015;
private enum gainSettledTolerance = 1e-4f;
struct AmplifierParameters
{
    bool enabled = true;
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
    Model left;
    Model right;
    float normalization = 1; // to the loudness target
    size_t maximum;
}
@Id("nam")
final class Amplifier
{
    alias Parameters = AmplifierParameters;
    enum stereoOutput = StereoOutput.none;

    private Publication!PreparedModel models;
    private float[] scratch;
    private double rate = 0;
    private float inputGain = 1;
    private float outputGain = 1;
    private float glideStep = 0; // the gains' one-pole step per sample
    private PreparedModel* previous; // the model of the last block: another one fades in
    private bool rightFed = true;
    private size_t fadeRemaining = 0;
    private size_t fadeTotal = 1;
    private string path;
    this() {
        models = new Publication!PreparedModel;
    }
    // Processing must be stopped while changing rate/capacity.
    void prepare(double sr, size_t maximum) {
        assert(sr >= minimumSampleRateHz && sr <= maximumSampleRateHz && maximum > 0 &&
               maximum <= int.max);
        rate = sr;
        glideStep = stepForTime(gainGlideSeconds, sr);
        scratch = new float[maximum];
        if (path.length) {
            try {
                load(path);
            } catch (Exception) {
                unload();
            }
        }
    }

    /// Loads `filename`'s model and publishes it; the one playing goes on until the next block.
    ///
    /// Throws: NamError (a malformed or unsupported model), or a file or JSON error — the model
    /// playing stays.
    void load(string filename) {
        assert(rate > 0 && scratch.length);
        const file = NamFile.read(filename);
        auto next = new PreparedModel;
        next.left = playing(create(file), rate);
        next.right = playing(create(file), rate);
        next.left.prepare(scratch.length);
        next.right.prepare(scratch.length);
        next.maximum = scratch.length;
        if (next.left.hasLoudness) {
            next.normalization =
                cast(float) pow(10.0, clamp(normalizationTargetDb - next.left.loudnessDb,
                                            -maximumNormalizationDb, maximumNormalizationDb) /
                                          20);
        }
        models.publish(next);
        path = filename;
    }

    void unload() {
        models.publish(null);
        path = null;
    }

    void reclaim(bool stopped = false) {
        models.reclaim(stopped);
    }

    void dispose() {
        models.dispose();
    }

    void reset() nothrow @nogc {
    } // NAM Reset allocates; reorder does not call it.
    double latencyMs() nothrow @nogc {
        auto model = models.acquire();
        return model && rate > 0 ? model.left.latencySamples() / rate * 1000 : 0;
    }

    private void glide(float[] left, float[] right, bool stereo, ref float gain,
        float target) nothrow @nogc {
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

    void process(float[] left, float[] right, Routing routing, in AmplifierParameters parameters)
        nothrow @nogc {
        scope(exit) {
            models.endBlock();
        }
        const stereo = routing == Routing.stereo;
        assert(left.length == right.length);
        if (!parameters.enabled) {
            return;
        }
        // A new model (or none), and a right model that hasn't run, fade in: the audio thread
        // sees the swap itself, so the fade can't land on the model before it.
        auto model = models.acquire();
        const swapped = model !is previous;
        previous = model;
        if (swapped || (stereo && !rightFed)) {
            fadeTotal = max(size_t(1), cast(size_t)(rate * modelFadeSeconds));
            fadeRemaining = fadeTotal;
        }
        rightFed = stereo;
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
                outputGain = target;
            }
            glide(left, right, stereo, outputGain, target);
        }
        if (!stereo) {
            right[] = left[];
        }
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
