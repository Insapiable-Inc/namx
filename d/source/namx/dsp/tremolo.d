module namx.dsp.tremolo;

import namx.dsp.core : RightChannel, Routing;
import namx.dsp.knobs : knobMap;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import std.algorithm : clamp, min;
import std.math : exp, log, PI, isFinite;

/// The Tremolo: a grey-box model of a Boss TR-2 fitted to captures of a real one (2026-10-26;
/// the study, its data and the fits are in captures/boss/tr-2/README.md). Frozen: the sound
/// was chosen by ear (Tr2Tremolo.h).
///
///     tri  = 1 − 4·min(φ, 1 − φ)                triangle LFO, +1 at φ = 0
///     v    = u0 + D·(G·(tri + β) − κ)           G from the Wave knob, D from Depth
///     c    = (softplus(s·v) − softplus(s·(v − 1))) / s      a soft clamp to [0, 1]
///     g    = one-pole follower of c: τ_down while falling, τ_up while rising
///     gain = T·g                                T, the top level, from Depth
///
/// and the audio itself gets a first-order 70 Hz low cut. Wave is a gain on an offset
/// triangle: a small G stays inside the clamp's window (a triangle), a large one overshoots
/// both edges (a square). The gain falls ~2.5× faster than it recovers, which is what makes
/// fast settings creep back up to the top. Stereo runs a second gain half a cycle behind
/// (auto-pan); a stereo input gets one gain on both channels.
struct TremoloParameters
{
    bool enabled = false;
    /// The Stereo switch: auto-pan.
    bool stereo = false;
    @Knob("Rate", 0.5, 15, "Hz", Taper.logarithmic) float rateHz = 5;
    /// 0–100 % = 7:00–5:00.
    @Knob("Depth", 0, 100, "%") float depthPercent = 50;
    /// Triangle → square.
    @Knob("Wave", 0, 100, "%") float wavePercent = 50;
}

private enum lowCutHz = 70.0;

/// One fit of the model; the knob maps are at 7:00, 9:30, 12:00, 2:30 and 5:00 (the middle
/// positions were set by eye).
private struct Voicing
{
    float u0;
    float beta;
    float kappa;
    float sharpness;
    double fallSeconds;
    double riseSeconds;
    float[5] waveGain;
    float[5] depth;
    float[5] top; // the gain at the top of the cycle
}

private static immutable float[5] knobPositions = [0.0f, 0.25f, 0.5f, 0.75f, 1.0f];

/// The capture on a 9 V supply (session 2026-10-26-psu): the top of the cycle drops to unity
/// as Depth nears maximum. Chosen over the battery capture after an A/B; frozen since.
private static immutable Voicing supply = {
    u0: 1.10998f,
    beta: 0.43044f,
    kappa: 0.80716f,
    sharpness: 32.3874f,
    fallSeconds: 0.00352,
    riseSeconds: 0.00921,
    waveGain: [0.6086f, 0.8973f, 1.4543f, 2.9215f, 3.5130f],
    depth: [0.0278f, 0.1515f, 0.4603f, 0.7878f, 1.0f],
    top: [1.0452f, 1.0578f, 1.0690f, 1.0410f, 0.9952f],
};

/// The clamped control at LFO phase `phase` (0–1): the gain the follower moves toward.
private float target(ref const Voicing voicing, float phase, float waveGain, float depth)
    @safe pure nothrow @nogc {
    const triangle = 1.0f - 4.0f * min(phase, 1.0f - phase);
    const v = voicing.u0 + depth * (waveGain * (triangle + voicing.beta) - voicing.kappa);
    // softplus(s·v) − softplus(s·(v − 1)) = ln((1 + e^(s·v)) / (1 + e^(s·v − s))). Past
    // |s·v| = 40 the clamp is flat to float precision; clamping there keeps e^x finite.
    const e = exp(clamp(voicing.sharpness * v, -40.0f, 40.0f));
    return log((1.0f + e) / (1.0f + e * exp(-voicing.sharpness))) / voicing.sharpness;
}

private struct Follower
{
    float gain = 1;

    float step(float targetGain, float fall, float rise) @safe pure nothrow @nogc {
        gain += (targetGain < gain ? fall : rise) * (targetGain - gain);
        return gain;
    }
}

/// First-order high-pass: y = a·(y₁ + x − x₁).
private struct LowCut
{
    float previousInput = 0;
    float previousOutput = 0;

    float process(float x, float a) @safe pure nothrow @nogc {
        previousOutput = a * (previousOutput + x - previousInput);
        previousInput = x;
        return previousOutput;
    }
}

@Id("tremolo")
struct Tremolo
{
    alias Parameters = TremoloParameters;
    enum stereoOutput = StereoOutput.switchable;

    private float sampleRate = 0;
    private float fall = 0; // the followers' per-sample steps
    private float rise = 0;
    private float lowCut = 1; // the high-pass's a
    private float phase = 0;
    // [0] the left (or mono) channel; the right follower runs the auto-pan's offset gain.
    private Follower[2] followers;
    private LowCut[2] lowCuts;
    private RightChannel right;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        fall = cast(float)(1.0 - exp(-1.0 / (supply.fallSeconds * rate)));
        rise = cast(float)(1.0 - exp(-1.0 / (supply.riseSeconds * rate)));
        lowCut = cast(float)(1.0 / (1.0 + 2.0 * PI * lowCutHz / rate));
        reset();
    }

    void reset() @safe nothrow @nogc {
        phase = 0;
        followers[] = Follower.init;
        lowCuts[] = LowCut.init;
        right.reset();
    }

    void process(float[] left, float[] rightBuffer, Routing routing,
        in TremoloParameters parameters) @safe nothrow @nogc
    in (left.length == rightBuffer.length && sampleRate > 0)
    in (isFinite(parameters.rateHz) && parameters.rateHz >= 0) {
        if (!parameters.enabled) {
            return;
        }
        if (right.needsSync(routing)) {
            followers[1] = followers[0];
            lowCuts[1] = lowCuts[0];
        }
        const depthFraction = parameters.depthPercent / 100.0f;
        const waveGain = knobMap(knobPositions, supply.waveGain, parameters.wavePercent / 100.0f);
        const depth = knobMap(knobPositions, supply.depth, depthFraction);
        const top = knobMap(knobPositions, supply.top, depthFraction);
        const step = parameters.rateHz / sampleRate;

        final switch (routing) {
            case Routing.mono:
                foreach (i, ref sample; left) {
                    const g = followers[0].step(target(supply, phase, waveGain, depth), fall, rise);
                    sample = top * g * lowCuts[0].process(sample, lowCut);
                    rightBuffer[i] = sample;
                    advance(step);
                }
                break;
            case Routing.stereo:
                // One gain on both channels (the same mono effect per channel); the low cut
                // keeps state per channel.
                foreach (i, ref sample; left) {
                    const g = top *
                              followers[0].step(target(supply, phase, waveGain, depth), fall, rise);
                    sample = g * lowCuts[0].process(sample, lowCut);
                    rightBuffer[i] = g * lowCuts[1].process(rightBuffer[i], lowCut);
                    advance(step);
                }
                followers[1] = followers[0];
                break;
            case Routing.expand:
                // The same input on both sides: one low cut, two gains half a cycle apart.
                foreach (i, ref sample; left) {
                    const x = lowCuts[0].process(sample, lowCut);
                    float offsetPhase = phase + 0.5f;
                    if (offsetPhase >= 1) {
                        offsetPhase -= 1;
                    }
                    sample = top *
                             followers[0].step(target(supply, phase, waveGain, depth), fall, rise) *
                             x;
                    rightBuffer[i] =
                        top *
                        followers[1].step(target(supply, offsetPhase, waveGain, depth), fall, rise) *
                        x;
                    advance(step);
                }
                lowCuts[1] = lowCuts[0];
                break;
        }
    }

    private void advance(float step) @safe pure nothrow @nogc {
        phase += step;
        if (phase >= 1) {
            phase -= 1;
        }
    }
}

@safe unittest {
    // Depth 0 keeps the pedal's small ripple around its top level; split blocks change nothing.
    Tremolo whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    TremoloParameters parameters = {enabled: true, depthPercent: 0};
    float[480] a = 0.5f, ar = 0, b = 0.5f, br = 0;
    whole.process(a[], ar[], Routing.mono, parameters);
    split.process(b[0 .. 171], br[0 .. 171], Routing.mono, parameters);
    split.process(b[171 .. $], br[171 .. $], Routing.mono, parameters);
    assert(a == b && ar == br && a == ar);

    parameters.enabled = false;
    float[4] untouched = 0.25f, other = 0;
    whole.process(untouched[], other[], Routing.stereo, parameters);
    assert(untouched == [0.25f, 0.25f, 0.25f, 0.25f] && other == [0.0f, 0.0f, 0.0f, 0.0f]);
}
