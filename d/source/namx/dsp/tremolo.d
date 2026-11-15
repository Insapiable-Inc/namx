module namx.dsp.tremolo;

import namx.dsp.core : RightChannel, Routing, advance, stepForTime;
import namx.dsp.effect : Id, Knob, StereoOutput, Taper;
import namx.dsp.filters : OnePoleHighPass;
import namx.dsp.math : pi, exp, log, log1p, pow;
import std.algorithm : clamp, max, min;
import std.math : isFinite;

/// The Tremolo: a grey-box model of a Boss TR-2 fitted to captures of a real one (the study,
/// its data and the fits are in captures/boss/tr-2/README.md). Frozen: the user approved it
/// on the focused reamp of 2026-11-09 (Tr2Tremolo.h).
///
///     tri  = 1 − 4·min(φ, 1 − φ)                triangle LFO, +1 at φ = 0
///     s    = max(G·(tri + β), rail)             G from Wave and the rate; a rounded max
///     v    = u0 + D·(s − κ)                     D from Depth
///     c    = (softplus(k·v) − softplus(k·(v − 1))) / k      a soft clamp to [0, 1]
///     g    = one-pole follower of c: τ_down while falling, τ_up while rising
///     gain = T·g                                T, the top level, from Depth
///
/// and the audio itself gets a first-order 70 Hz low cut. Wave is a gain on an offset
/// triangle: a small G stays inside the clamp's window (a triangle), a large one overshoots
/// both edges (a square). The rail is the floor the pedal's dip has with Wave up and Depth
/// down. The gain falls ~2.5× faster than it recovers, which is what makes fast settings creep
/// back up to the top. Stereo runs a second gain half a cycle behind (auto-pan); a stereo input
/// gets one gain on both channels.
///
/// The knobs are plain curves whose ends are the pedal's, not its pots' positions: Depth runs
/// linear in D, the top level following the pedal's path (T against D); Wave runs log from the
/// pedal's least square to its most at the current rate (how square the pedal gets falls with
/// the rate). The defaults are the pedal's 12:00.
struct TremoloParameters
{
    bool enabled = false;
    /// The Stereo switch: auto-pan.
    bool stereo = false;
    @Knob("Rate", 0.5, 15, "Hz", Taper.logarithmic) float rateHz = 5;
    /// Linear in the swing, from the pedal's least to its most.
    @Knob("Depth", 0, 100, "%") float depthPercent = 44;
    /// Triangle → as square as the pedal gets at the rate.
    @Knob("Wave", 0, 100, "%") float wavePercent = 45;
}

private enum lowCutHz = 70.0;

/// One fit of the model.
private struct Voicing
{
    float u0;
    float beta;
    float kappa;
    float sharpness;
    double fallSeconds;
    double riseSeconds;
    float rail; // the squared wave's floor, before Depth
    float railSharpness;
    float waveMinimum; // G at Wave's bottom (the pedal's 7:00)
    float waveTopGain; // G at Wave's top: waveTopGain / (1 + rate / waveCornerHz)
    float waveCornerHz;
    /// The path Depth follows, read on the pedal's own knob at 7:00, 9:30, 12:00, 2:30 and
    /// 5:00: D, and the gain at the top of the cycle there.
    float[5] depth;
    float[5] top;
}

/// The capture on a 9 V supply (session 2026-10-26-psu): the top of the cycle drops to unity
/// as Depth nears maximum. Chosen over the battery capture after an A/B. The rail and Wave's
/// top against the rate are from the focused reamp and the edges session (2026-11-09): 33
/// takes, median error 1.4 % of full gain, worst 2.5 %.
private static immutable Voicing supply = {
    u0: 1.10998f,
    beta: 0.43044f,
    kappa: 0.80716f,
    sharpness: 32.3874f,
    fallSeconds: 0.00352,
    riseSeconds: 0.00921,
    rail: -0.8342f,
    railSharpness: 32.0f,
    waveMinimum: 0.6086f,
    waveTopGain: 7.224f,
    waveCornerHz: 6.964f,
    depth: [0.0278f, 0.1515f, 0.4603f, 0.7878f, 1.0f],
    top: [1.0452f, 1.0578f, 1.0690f, 1.0410f, 0.9952f],
};

/// The Wave knob at `fraction` (0–1) as G: log from the least square to the most at this rate.
private float waveGain(ref const Voicing voicing, float fraction, float rateHz)
    @safe pure nothrow @nogc {
    const top = voicing.waveTopGain / (1.0f + max(rateHz, 0.0f) / voicing.waveCornerHz);
    return voicing.waveMinimum * pow(top / voicing.waveMinimum, clamp(fraction, 0.0f, 1.0f));
}

/// The Depth knob at `fraction` (0–1) as D: linear from the pedal's least to its most.
private float depthSwing(ref const Voicing voicing, float fraction) @safe pure nothrow @nogc {
    return voicing.depth[0] + clamp(fraction, 0.0f, 1.0f) * (voicing.depth[$ - 1] - voicing.depth[0]);
}

/// The top level at depth D, along the pedal's path.
private float topLevel(ref const Voicing voicing, float depth) @safe pure nothrow @nogc {
    size_t i = 1;
    while (i < voicing.depth.length - 1 && depth > voicing.depth[i]) {
        ++i;
    }
    const t = clamp((depth - voicing.depth[i - 1]) / (voicing.depth[i] - voicing.depth[i - 1]),
        0.0f, 1.0f);
    return voicing.top[i - 1] + t * (voicing.top[i] - voicing.top[i - 1]);
}

/// The clamped control at LFO phase `phase` (0–1): the gain the follower moves toward.
private float target(ref const Voicing voicing, float phase, float waveGain, float depth)
    @safe pure nothrow @nogc {
    const triangle = 1.0f - 4.0f * min(phase, 1.0f - phase);
    // The rail: rail + softplus(r·(s − rail)) / r; past 30 the softplus is its argument.
    const z = voicing.railSharpness * (waveGain * (triangle + voicing.beta) - voicing.rail);
    const shaped = voicing.rail + (z > 30.0f ? z : log1p(exp(z))) / voicing.railSharpness;
    const v = voicing.u0 + depth * (shaped - voicing.kappa);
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
    private OnePoleHighPass[2] lowCuts;
    private RightChannel!() rightState;

    void prepare(double rate) @safe nothrow @nogc
    in (isFinite(rate) && rate > 0) {
        sampleRate = cast(float) rate;
        fall = stepForTime(supply.fallSeconds, rate);
        rise = stepForTime(supply.riseSeconds, rate);
        lowCut = cast(float)(1.0 / (1.0 + 2.0 * pi * lowCutHz / rate));
        reset();
    }

    void reset() @safe nothrow @nogc {
        phase = 0;
        followers[] = Follower.init;
        lowCuts[] = OnePoleHighPass.init;
        rightState.reset();
    }

    void process(float[] left, float[] right, Routing routing,
        in TremoloParameters parameters) @safe nothrow @nogc
    in (left.length == right.length && sampleRate > 0)
    in (isFinite(parameters.rateHz) && parameters.rateHz >= 0) {
        if (!parameters.enabled) {
            return;
        }
        if (rightState.needsSync(routing)) {
            followers[1] = followers[0];
            lowCuts[1] = lowCuts[0];
        }
        const waveGain = supply.waveGain(parameters.wavePercent / 100.0f, parameters.rateHz);
        const depth = supply.depthSwing(parameters.depthPercent / 100.0f);
        const top = supply.topLevel(depth);
        const step = parameters.rateHz / sampleRate;

        final switch (routing) {
            case Routing.mono:
                foreach (i, ref sample; left) {
                    const g = followers[0].step(target(supply, phase, waveGain, depth), fall, rise);
                    sample = top * g * lowCuts[0].process(sample, lowCut);
                    right[i] = sample;
                    phase = advance(phase, step);
                }
                break;
            case Routing.stereo:
                // One gain on both channels (the same mono effect per channel); the low cut
                // keeps state per channel.
                foreach (i, ref sample; left) {
                    const g = top *
                              followers[0].step(target(supply, phase, waveGain, depth), fall, rise);
                    sample = g * lowCuts[0].process(sample, lowCut);
                    right[i] = g * lowCuts[1].process(right[i], lowCut);
                    phase = advance(phase, step);
                }
                followers[1] = followers[0];
                break;
            case Routing.expand:
                // The same input on both sides: one low cut, two gains half a cycle apart.
                foreach (i, ref sample; left) {
                    const x = lowCuts[0].process(sample, lowCut);
                    const offsetPhase = advance(phase, 0.5f);
                    sample = top *
                             followers[0].step(target(supply, phase, waveGain, depth), fall, rise) *
                             x;
                    right[i] =
                        top *
                        followers[1].step(target(supply, offsetPhase, waveGain, depth), fall, rise) *
                        x;
                    phase = advance(phase, step);
                }
                lowCuts[1] = lowCuts[0];
                break;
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
