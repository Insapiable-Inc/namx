module namx.dsp.metronome;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import std.math : sin, cos, exp, pow, abs, PI, isFinite;
import std.algorithm : min, max, clamp;

private enum maximumBeats = 16;
private enum accentBitsPerBeat = 2;
private enum accentMask = 3u;
private enum normalizedClickPeak = 0.9f;
private enum woodResonanceQ = 9.0;
private enum noiseDecaySeconds = 0.0015;
// Fixed LCG sequence makes the synthesized wood sounds reproducible.
private enum noiseSeed = 0x1234567u;
private enum noiseMultiplier = 1664525u;
private enum noiseIncrement = 1013904223u;
private enum noiseAmplitudeScale = 8388608.0;
private enum softBeatGain = 0.45f;
private enum subdivisionGain = 0.55f;

enum Accent : uint
{
    mute,
    soft,
    normal,
    strong
}

enum ClickSound
{
    click,
    wood,
    beep
}
Accent accentOf(uint packed, int beat) @safe nothrow @nogc {
    return cast(Accent)((packed >> (accentBitsPerBeat * beat)) & accentMask);
}
uint withAccent(uint packed, int beat, Accent accent) @safe nothrow @nogc {
    assert(beat >= 0 && beat < maximumBeats);
    return (packed & ~(accentMask << (accentBitsPerBeat * beat))) |
           (cast(uint) accent << (accentBitsPerBeat * beat));
}
uint defaultAccents(int beats, int unit) @safe nothrow @nogc {
    beats = clamp(beats, 1, maximumBeats);
    const compound = unit >= 8 && beats > 3 && beats % 3 == 0;
    uint result = 0;
    foreach (b; 0 .. beats) {
        result = withAccent(result, b,
                            b == 0                   ? Accent.strong
                            : compound && b % 3 != 0 ? Accent.soft
                                                     : Accent.normal);
    }
    return result;
}

struct MetronomeParameters
{
    bool running = false;
    bool silentAfter = false;
    double bpm = 120;
    int beats = 4;
    int unit = 4;
    int subdivision = 1;
    int countInBars = 0;
    uint accents = defaultAccents(4, 4);
    ClickSound sound = ClickSound.click;
    float volumeDb = -6;
    float pan = 0;
}

struct Metronome
{
    @disable this(this);
    private struct Voice
    {
        const(float)[] data;
        size_t position = 0;
        float gain = 0;
    }

    private Voice[2] voices;
    private float[][3][3] sounds;
    private double rate = 0;
    private double untilNext = 0;
    private int tick = 0;
    private int beat = 0;
    private int countLeft = 0;
    private bool wasRunning = false;
    int currentBeat = -1;
    bool counting = false;

    private static void normalize(float[] data) {
        float peak = 0;
        foreach (x; data) {
            peak = max(peak, abs(x));
        }
        if (peak > 0) {
            foreach (ref x; data) {
                x *= normalizedClickPeak / peak;
            }
        }
    }

    private float[] blip(double frequency, double length, double tau, double attack) {
        auto data = new float[cast(size_t)(length * rate)];
        foreach (i, ref x; data) {
            const t = i / rate;
            x = cast(float)(sin(2 * PI * frequency * t) * min(1.0, t / attack) * exp(-t / tau));
        }
        normalize(data);
        return data;
    }

    private float[] wood(double frequency, double length) {
        auto data = new float[cast(size_t)(length * rate)];
        const w = 2 * PI * frequency / rate;
        const alpha = sin(w) / (2 * woodResonanceQ);
        const a0 = 1 + alpha;
        const b0 = alpha / a0;
        const b2 = -alpha / a0;
        const a1 = -2 * cos(w) / a0;
        const a2 = (1 - alpha) / a0;
        double x1 = 0;
        double x2 = 0;
        double y1 = 0;
        double y2 = 0;
        uint seed = noiseSeed;
        foreach (i, ref x; data) {
            seed = seed * noiseMultiplier + noiseIncrement;
            const noise =
                ((seed >> 8) / noiseAmplitudeScale - 1) * exp(-(i / rate) / noiseDecaySeconds);
            const y = b0 * noise + b2 * x2 - a1 * y1 - a2 * y2;
            x2 = x1;
            x1 = noise;
            y2 = y1;
            y1 = y;
            x = cast(float) y;
        }
        normalize(data);
        return data;
    }

    void prepare(double sr) {
        assert(isFinite(sr) && sr >= minimumSampleRateHz && sr <= maximumSampleRateHz);
        voices[] = Voice.init;
        rate = sr;
        sounds[0] = [
            blip(2000, 0.030, 0.006, 0.0005), blip(1500, 0.030, 0.006, 0.0005),
            blip(1000, 0.020, 0.004, 0.0005)
        ];
        sounds[1] = [ wood(1700, 0.060), wood(1150, 0.060), wood(850, 0.045) ];
        sounds[2] = [
            blip(1760, 0.070, 0.050, 0.002), blip(880, 0.070, 0.050, 0.002),
            blip(660, 0.045, 0.030, 0.002)
        ];
    }

    private void trigger(const(float)[] data, float gain) @safe nothrow @nogc {
        const v = voices[0].data.length &&
                          (!voices[1].data.length || voices[1].position > voices[0].position)
                      ? 1
                      : 0;
        voices[v] = Voice(data, 0, gain);
    }

    private void render(float[] left, float[] right, size_t first, size_t last,
        float gl, float gr) @safe nothrow @nogc {
        foreach (ref v; voices) {
            if (!v.data.length) {
                continue;
            }
            foreach (i; first .. last) {
                const sample = v.data[v.position] * v.gain;
                left[i] += sample * gl;
                right[i] += sample * gr;
                if (++v.position >= v.data.length) {
                    v.data = null;
                    break;
                }
            }
        }
    }

    void process(float[] left, float[] right, MetronomeParameters parameters) @safe nothrow @nogc {
        assert(left.length == right.length && rate > 0 && isFinite(parameters.bpm));
        if (parameters.running && !wasRunning) {
            untilNext = 0;
            tick = beat = 0;
            countLeft = clamp(parameters.countInBars, 0, 4);
        } else if (!parameters.running && wasRunning) {
            currentBeat = -1;
            counting = false;
        }
        wasRunning = parameters.running;
        const volume = pow(10.0f, parameters.volumeDb / 20);
        const pan = clamp(parameters.pan, -1.0f, 1.0f);
        const gl = volume * cos((pan + 1) * 0.25f * cast(float) PI);
        const gr = volume * sin((pan + 1) * 0.25f * cast(float) PI);
        if (!parameters.running) {
            render(left, right, 0, left.length, gl, gr);
            return;
        }
        const beats = clamp(parameters.beats, 1, maximumBeats);
        const subdiv = clamp(parameters.subdivision, 1, 4);
        const unit = parameters.unit == 2 || parameters.unit == 8 || parameters.unit == 16
                         ? parameters.unit
                         : 4;
        const interval = rate * 60 / clamp(parameters.bpm, 20.0, 400.0) * (4.0 / unit) / subdiv;
        const silent = parameters.silentAfter && parameters.countInBars > 0;
        auto sound = cast(size_t) parameters.sound < 3 ? cast(size_t) parameters.sound : 0;
        size_t i = 0;
        double until = untilNext;
        while (until < left.length) {
            const at = max(i, cast(size_t) until);
            render(left, right, i, at, gl, gr);
            i = at;
            if (beat >= beats) {
                beat = 0;
            }
            const count = countLeft > 0;
            const audible = count || !silent;
            const accent = count ? (beat == 0 ? Accent.strong : Accent.normal)
                                 : accentOf(parameters.accents, beat);
            if (tick == 0) {
                currentBeat = beat;
                counting = count;
                if (audible && accent != Accent.mute) {
                    trigger(sounds[sound][accent == Accent.strong ? 0 : 1],
                            accent == Accent.soft ? softBeatGain : 1);
                }
            } else if (audible && accent != Accent.mute) {
                trigger(sounds[sound][2], subdivisionGain);
            }
            if (++tick >= subdiv) {
                tick = 0;
                if (++beat >= beats) {
                    beat = 0;
                    if (countLeft > 0) {
                        --countLeft;
                    }
                }
            }
            until += interval;
        }
        render(left, right, i, left.length, gl, gr);
        untilNext = until - left.length;
    }
}
