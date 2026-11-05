/// The cabinet: an impulse response (convolution.d), its Level, and a Low and a High Cut.
module namx.dsp.cabinet;

import namx.dsp.convolution : IRLoader;
import namx.dsp.core : RightChannel, Routing, dbToGain;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : Biquad, BiquadFilter, butterworthQ;

/// The Cabinet's knobs; the IR itself is loaded through `Cabinet.ir`.
struct CabinetParameters
{
    bool enabled = true;
    @Knob("Level", -20, 20, "dB") float levelDb = 0;
    @Knob("Low Cut", lowCutOffHz, 500, "Hz", Taper.logarithmic) float lowCutHz = lowCutOffHz;
    @Knob("High Cut", 2000, highCutOffHz, "Hz", Taper.logarithmic)
    float highCutHz = highCutOffHz; /// ditto
}

/// The cuts' outer ends, where they are off.
private enum float lowCutOffHz = 20;
private enum float highCutOffHz = 20_000; /// ditto

/// The Cabinet: the loaded impulse response (convolution.d), then its Level and a Low and a
/// High Cut (each off at its knob's outer end). No stereo output: a stereo input runs each
/// channel through the IR.
@Id("ir")
struct Cabinet
{
    alias Parameters = CabinetParameters;
    enum stereoOutput = StereoOutput.none;

    /// The impulse response: load one here, from the control thread.
    IRLoader ir;

    private float sampleRate = 0;
    private float gain = 1; // Level, ramped across each block
    private bool settled = false; // false after a reset: the next block starts at its Level
    private float designedLowCutHz = 0;
    private float designedHighCutHz = 0;
    private BiquadFilter[2] lowCuts;
    private BiquadFilter[2] highCuts;
    private bool lowCutRan; // last block: a cut coming back on starts clean
    private bool highCutRan;
    private RightChannel rightState;

    /// Ready for `rate`: the IR playing prepared again for it, the cuts redesigned. Allocates.
    void prepare(double rate) {
        sampleRate = cast(float) rate;
        if (ir is null) {
            ir = new IRLoader;
        }
        ir.changeRate(rate);
        designedLowCutHz = 0;
        designedHighCutHz = 0;
        reset();
    }

    void reset() nothrow @nogc {
        ir.reset();
        foreach (ref filter; lowCuts) {
            filter.clear();
        }
        foreach (ref filter; highCuts) {
            filter.clear();
        }
        settled = false;
        rightState.reset();
    }

    /// Frees the IRs no block can still hold (all of them once the stream is `stopped`).
    void reclaim(bool stopped = false) {
        if (ir !is null) {
            ir.reclaim(stopped);
        }
    }

    /// Frees every IR (the stream stopped).
    void dispose() {
        if (ir !is null) {
            ir.dispose();
        }
    }

    void process(float[] left, float[] right, Routing routing, in CabinetParameters parameters)
        nothrow @nogc
    in (left.length == right.length && sampleRate > 0) {
        const stereo = routing == Routing.stereo;
        if (!ir.process(left, right, stereo, parameters.enabled)) {
            settled = false;
            return;
        }
        if (rightState.needsSync(stereo ? Routing.stereo : Routing.mono)) {
            lowCuts[1] = lowCuts[0];
            highCuts[1] = highCuts[0];
        }
        designCuts(parameters);
        const lowCutOn = parameters.lowCutHz > lowCutOffHz;
        const highCutOn = parameters.highCutHz < highCutOffHz;
        if (lowCutOn && !lowCutRan) {
            lowCuts[0].clear();
            lowCuts[1].clear();
        }
        if (highCutOn && !highCutRan) {
            highCuts[0].clear();
            highCuts[1].clear();
        }
        lowCutRan = lowCutOn;
        highCutRan = highCutOn;
        const target = dbToGain(parameters.levelDb);
        if (!settled) {
            gain = target;
            settled = true;
        }
        float[][2] buffers = [left, right];
        foreach (c, buffer; buffers[0 .. stereo ? 2 : 1]) {
            foreach (i, ref sample; buffer) {
                const ramp = cast(float)(i + 1) / cast(float) buffer.length;
                sample *= gain + (target - gain) * ramp;
                if (lowCutOn) {
                    sample = lowCuts[c].process(sample);
                }
                if (highCutOn) {
                    sample = highCuts[c].process(sample);
                }
            }
        }
        if (!stereo) {
            right[] = left[];
        }
        gain = target;
    }

    private void designCuts(in CabinetParameters parameters) nothrow @nogc {
        if (parameters.lowCutHz != designedLowCutHz) {
            const design = Biquad.highPass(parameters.lowCutHz, butterworthQ!2[0], sampleRate);
            foreach (ref filter; lowCuts) {
                filter.coefficients = design;
            }
            designedLowCutHz = parameters.lowCutHz;
        }
        if (parameters.highCutHz != designedHighCutHz) {
            const design = Biquad.lowPass(parameters.highCutHz, butterworthQ!2[0], sampleRate);
            foreach (ref filter; highCuts) {
                filter.coefficients = design;
            }
            designedHighCutHz = parameters.highCutHz;
        }
    }
}
