import namx.dsp.dynamics;
import namx.dsp.equalizer;
import namx.dsp.core : Routing, Volume, VolumeParameters, Tremolo, TremoloParameters;
import namx.dsp.modulation;
import namx.dsp.wah;
import namx.dsp.phaser;
import namx.dsp.drive;
import namx.dsp.delay;
import namx.dsp.reverb;
import namx.dsp.transpose;
import std.file : read;
import std.math : abs, isFinite;
import std.stdio : writeln;
void compare(T, P)(ref T effect, P parameters, ref const(float)[] expected, bool expand = false) {
    float maximumError = 0;
    parameters.enabled = true;
    foreach (rate; [44100.0, 48000.0, 96000.0]) {
        effect.prepare(rate);
        static if (is(T == Volume)) effect.reset(parameters);
        else effect.reset();
        foreach (block; 0 .. 128) {
            float[257] left, right;
            foreach (i; 0 .. 257) {
                left[i] = ((i + block * 257) % 97 - 48) / 64.0f;
                right[i] = ((i + block * 257) % 53 - 26) / 64.0f;
            }
            static if (is(T == Chorus) || is(T == Flanger) || is(T == Phaser) || is(T == Delay) || is(T == Reverb) || is(T == Tremolo))
                effect.process(left[], right[], block >= 4 && block < 9 ? Routing.stereo : expand ? Routing.autoPan : Routing.mono, parameters);
            else effect.process(left[], right[], block >= 4 && block < 9, parameters);
            foreach (buffer; [left[], right[]]) {
                foreach (i, sample; buffer) {
                    assert(isFinite(sample));
                    import std.algorithm : max;
                    if (is(T == Transpose) && abs(sample-expected[i]) > 0.01f) {
                        writeln("pitch divergence: ",rate," block ",block," sample ",i," actual ",sample," expected ",expected[i]);
                        assert(false);
                    }
                    maximumError = max(maximumError,abs(sample-expected[i]));
                }
                expected = expected[buffer.length .. $];
            }
        }
    }
    writeln(T.stringof, " max error ", maximumError);
    float tolerance = is(T == Chorus) || is(T == Flanger) || is(T == Transpose) ? 5e-4f : 2e-5f;
    static if (is(T == Reverb)) if (parameters.shimmerPercent > 0) tolerance = 5e-4f;
    assert(maximumError < tolerance);
}
void invariants(T, P)(P p) {
    T full, split;
    full.prepare(48000); split.prepare(48000);
    p.enabled = true;
    float[512] a = 0.5f, ar = 0, b = 0.5f, br = 0;
    full.process(a[], ar[], false, p);
    split.process(b[0..171], br[0..171], false, p);
    split.process(b[171..$], br[171..$], false, p);
    assert(a == b && ar == br && a == ar);
    p.enabled = false;
    full.process(a[], ar[], true, p);
    assert(a == b && ar == br);
    full.reset();
    full.process(a[0..0], ar[0..0], false, p);
}
void main(string[] args) {
    auto bytes = read(args[1]);
    const(float)[] expected = cast(const(float)[]) bytes;
    NoiseGate gate;
    GateParameters gp;
    gp.thresholdDb = -18;
    compare(gate, gp, expected);
    Compressor compressor;
    compare(compressor, CompressorParameters.init, expected);
    Equalizer eq;
    EqualizerParameters ep;
    ep.gains = [0, 4, -5, 3, -2, 0];
    ep.frequencies = [80, 250, 1000, 3000, 4000, 12000];
    compare(eq, ep, expected);
    Wah wah;
    WahParameters wp;
    compare(wah, wp, expected);
    wp.pedal = true; wp.positionPercent = 80;
    compare(wah, wp, expected);
    Chorus chorus;
    ChorusParameters cp;
    foreach (mode; 0 .. 4) { cp.mode = cast(ChorusMode)mode; compare(chorus, cp, expected); }
    Flanger flanger;
    FlangerParameters fp;
    fp.feedbackPercent = 35;
    compare(flanger, fp, expected);
    Phaser phaser;
    PhaserParameters pp;
    pp.feedbackPercent = 30;
    compare(phaser, pp, expected);
    Drive drive; scope(exit) drive.dispose();
    compare(drive, DriveParameters.init, expected);
    Delay delay; scope(exit) delay.dispose();
    DelayParameters dp; dp.timeMs = 5; dp.rightMs = 7;
    compare(delay, dp, expected);
    Reverb reverb; scope(exit) reverb.dispose();
    ReverbParameters rp;
    foreach (type; 0 .. 3) { rp.type = cast(ReverbType)type; compare(reverb, rp, expected); }
    Transpose transpose;
    TransposeParameters tp; tp.semitones = -5;
    compare(transpose, tp, expected);
    Volume volume;
    VolumeParameters vp; vp.position = 63;
    compare(volume,vp,expected);
    Tremolo tremolo; compare(tremolo,TremoloParameters.init,expected,true);
    foreach (mode; 0 .. 4) { cp.mode = cast(ChorusMode)mode; compare(chorus,cp,expected,true); }
    compare(flanger,fp,expected,true); compare(phaser,pp,expected,true);
    dp.shimmerPercent = 40; dp.stereoMode = true;
    compare(delay,dp,expected,true);
    rp.shimmerPercent = 50;
    foreach (type; 0 .. 3) { rp.type = cast(ReverbType)type; compare(reverb,rp,expected,true); }
    assert(expected.length == 0);
    invariants!(NoiseGate)(gp);
    invariants!(Compressor)(CompressorParameters.init);
    invariants!(Equalizer)(ep);
    // Meter snapshots are consumed by the audio thread, not shared with UI.
    assert(gate.takeReductionDb() > 0);
    assert(gate.takeReductionDb() == 0);
    assert(compressor.takeReductionDb() > 0);
    assert(compressor.takeReductionDb() == 0);
    Equalizer flat;
    flat.prepare(48000);
    EqualizerParameters neutral;
    neutral.enabled = true;
    float[16] dry = 0.25f, mirrored = 0;
    flat.process(dry[], mirrored[], false, neutral);
    foreach (sample; dry) assert(sample == 0.25f);
    assert(dry == mirrored);
    writeln("DSP parity and block invariants passed");
}
