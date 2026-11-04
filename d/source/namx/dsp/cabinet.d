module namx.dsp.cabinet;

import namx.dsp.convolution : IRLoader;
import namx.dsp.core : Routing;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import std.math : PI, pow, sin, cos, sqrt;
import std.algorithm : clamp, min;

struct CabinetParameters
{
    bool enabled = true;
    /// Slot A against slot B when both are loaded.
    @Knob("Blend", 0, 100, "%") float blendPercent = 50;
    /// 20 Hz = off.
    @Knob("Low Cut", 20, 500, "Hz", Taper.logarithmic) float lowCutHz = 20;
    /// 20 kHz = off.
    @Knob("High Cut", 2000, 20_000, "Hz", Taper.logarithmic) float highCutHz = 20_000;
    /// Per slot.
    @Knob("Level", -20, 20, "dB") float[2] levelDb = 0;
    @Knob("Pan", -100, 100, "%") float[2] panPercent = 0; /// ditto
    bool[2] invert = false; /// ditto
}
private struct Cut
{
    float b0 = 1;
    float b1 = 0;
    float b2 = 0;
    float a1 = 0;
    float a2 = 0;
    float z1 = 0;
    float z2 = 0;

    void design(float frequency, float rate, bool high) nothrow @nogc {
        const w = 2.0f * cast(float) PI * clamp(frequency, 10.0f, 0.45f * rate) / rate;
        const cw = cos(w);
        const alpha = sin(w) / (2 * 0.7071f);
        const a0 = 1 + alpha;
        const k = high ? (1 + cw) / 2 : (1 - cw) / 2;
        b0 = b2 = k / a0;
        b1 = (high ? -2 * k : 2 * k) / a0;
        a1 = -2 * cw / a0;
        a2 = (1 - alpha) / a0;
    }

    float process(float x) nothrow @nogc {
        const y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }

    void reset() nothrow @nogc {
        z1 = z2 = 0;
    }
}

@Id("ir")
struct Cabinet
{
    alias Parameters = CabinetParameters;
    enum stereoOutput = StereoOutput.dynamic;

    @disable this(this);
    IRLoader[2] slots;
    private Cut[2] high;
    private Cut[2] low;
    private float[2] previousL = 0;
    private float[2] previousR = 0;
    private bool haveGains = false;
    private float rate = 0;
    private float designedLow = -1;
    private float designedHigh = -1;
    private float[2048][4] scratch;

    void dispose() {
        foreach (slot; slots) {
            if (slot!is null) {
                slot.dispose();
            }
        }
    }

    void reclaim(bool stopped = false) {
        foreach (slot; slots) {
            if (slot!is null) {
                slot.reclaim(stopped);
            }
        }
    }

    void prepare(double sr) {
        rate = cast(float) sr;
        foreach (ref slot; slots) {
            if (slot is null) {
                slot = new IRLoader;
            }
            slot.changeRate(sr);
        }
        designedLow = designedHigh = -1;
    }

    void reset() nothrow @nogc {
        foreach (ref slot; slots) {
            slot.reset();
        }
        foreach (ref c; high) {
            c.reset();
        }
        foreach (ref c; low) {
            c.reset();
        }
        haveGains = false;
    }

    /// Returns whether the output is stereo: a stereo input, or a loaded slot panned aside.
    bool process(float[] left, float[] right, Routing routing, in CabinetParameters parameters)
        nothrow @nogc {
        assert(left.length == right.length && rate > 0);
        const stereo = routing == Routing.stereo;
        bool outputStereo = stereo;
        for (size_t offset = 0; offset < left.length; offset += 2048) {
            const end = min(left.length, offset + 2048);
            outputStereo = chunk(left[offset .. end], right[offset .. end], stereo, parameters);
        }
        return outputStereo;
    }

    private bool chunk(float[] left, float[] right, bool stereo,
        CabinetParameters parameters) nothrow @nogc {
        bool[2] loaded = [ slots[0].isLoaded, slots[1].isLoaded ];
        if (!parameters.enabled || (!loaded[0] && !loaded[1])) {
            foreach (slot; slots) {
                slot.process(left, right, stereo, false);
            }
            haveGains = false;
            return stereo;
        }
        const n = left.length;
        const blend = clamp(parameters.blendPercent, 0.0f, 100.0f) / 100;
        float[2] gl = 0;
        float[2] gr = 0;
        bool panned = false;
        foreach (s; 0 .. 2) {
            scratch[2 * s][0 .. n] = left[];
            scratch[2 * s + 1][0 .. n] = right[];
            slots[s].process(scratch[2 * s][0 .. n], scratch[2 * s + 1][0 .. n], stereo);
            const share = !loaded[s]                  ? 0
                          : !(loaded[0] && loaded[1]) ? 1
                          : s == 0                    ? 1 - blend
                                                      : blend;
            const level =
                pow(10.0f, parameters.levelDb[s] / 20) * share * (parameters.invert[s] ? -1 : 1);
            const pan = clamp(parameters.panPercent[s], -100.0f, 100.0f) / 100;
            const angle = (pan + 1) * 0.25f * cast(float) PI;
            gl[s] = level * cos(angle) * sqrt(2.0f);
            gr[s] = level * sin(angle) * sqrt(2.0f);
            if (loaded[s] && (pan > 0.001f || pan < -0.001f)) {
                panned = true;
            }
        }
        const outStereo = stereo || panned;
        if (!haveGains) {
            previousL = gl;
            previousR = gr;
            haveGains = true;
        }
        if (parameters.lowCutHz != designedLow || parameters.highCutHz != designedHigh) {
            foreach (ch; 0 .. 2) {
                high[ch].design(parameters.lowCutHz, rate, true);
                low[ch].design(parameters.highCutHz, rate, false);
            }
            designedLow = parameters.lowCutHz;
            designedHigh = parameters.highCutHz;
        }
        foreach (i; 0 .. n) {
            const t = cast(float)(i + 1) / cast(float) n;
            float l = 0;
            float r = 0;
            foreach (s; 0 .. 2) {
                l += (previousL[s] + (gl[s] - previousL[s]) * t) * scratch[2 * s][i];
                r += (previousR[s] + (gr[s] - previousR[s]) * t) *
                     scratch[2 * s + (stereo ? 1 : 0)][i];
            }
            if (!outStereo) {
                r = l;
            }
            if (parameters.lowCutHz > 20.5f) {
                l = high[0].process(l);
                if (outStereo) {
                    r = high[1].process(r);
                }
            }
            if (parameters.highCutHz < 19999) {
                l = low[0].process(l);
                if (outStereo) {
                    r = low[1].process(r);
                }
            }
            left[i] = l;
            right[i] = outStereo ? r : l;
        }
        previousL = gl;
        previousR = gr;
        return outStereo;
    }
}
