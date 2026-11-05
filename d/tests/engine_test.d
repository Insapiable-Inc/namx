module engine_test;

import namx.dsp.amplifier : Amplifier, AmplifierParameters;
import namx.dsp.core : Routing;
import namx.dsp.engine;
import namx.dsp.limiter;
import namx.dsp.metronome;
import namx.dsp.tuner;
import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import std.algorithm : all, canFind, max;
import std.conv : text;
import std.exception : assertThrown;
import std.file : mkdir, remove, rmdirRecurse, tempDir, write;
import std.math : PI, abs, isFinite, round, sin;
import std.path : buildPath;
import std.process : thisProcessID;
import std.stdio : writeln;

/// The engine's lifecycle and concurrency: the chain with every effect on, nonfinite recovery,
/// settings published while audio runs, NAM model swaps under a running reader; and the stages
/// that have no parity case: the tuner, the output limiter, the metronome.
void main() {
    auto engine = new AudioEngine;
    scope (exit) {
        engine.dispose();
    }
    unpreparedEngineIsSilent(engine);
    orderFromIdsSanitizes();
    everyEffectStaysFiniteAndUnderTheCeiling(engine);
    nonfiniteInputIsDroppedAndRecovered(engine);
    settingsPublishWhileAudioRuns(engine);
    modelsSwapUnderARunningReader(engine);
    tunerFindsThePitch();
    limiterLooksAheadAndReleases();
    metronomeIsBlockSizeIndependent();
    writeln("Engine, tuner, limiter and metronome checks passed");
}

enum rate = 48_000;

/// A guitar-like test signal at 48 kHz: 110 Hz with a 2 kHz partial, loud for 20 blocks of
/// `frames`, then quiet for 20 (so gates close and compressors recover).
void guitar(float[] block, size_t index) {
    const level = index % 40 < 20 ? 0.5f : 0.02f;
    foreach (i, ref x; block) {
        const t = cast(double)(index * block.length + i) / rate;
        x = cast(float)(level * (sin(2 * PI * 110 * t) + 0.3 * sin(2 * PI * 2000 * t)));
    }
}

void unpreparedEngineIsSilent(AudioEngine engine) {
    float[512] input = 0.25f;
    float[512] left = 1;
    float[512] right = 1;
    engine.process(input[], left[], right[]);
    assert(left[].all!(x => x == 0));
    engine.prepare(rate, 512);
    engine.process(input[], left[], right[]);
    assert(left == input && right == input);
    assert(engine.meters.input.take() == 0.25f);
    assert(engine.meters.input.take() == 0);
}

/// Unknown and repeated IDs are dropped; every effect appears once, the listed ones in their
/// order (the Volume before the amp, the default's reverse), the missing at their default slot.
void orderFromIdsSanitizes() {
    import std.algorithm : countUntil;

    const order = AudioEngine.orderFromIds(["volume", "bogus", "volume", "nam"]);
    bool[effectCount] seen;
    foreach (effect; order) {
        assert(!seen[effect]);
        seen[effect] = true;
    }
    assert(order[].countUntil(Effect.volume) < order[].countUntil(Effect.amplifier));
    assert(order[0] == Effect.tuner);
}

/// Every effect on (the tuner unmuted, no model or IR: the amplifier and cabinet pass the signal
/// through), every Stereo switch on, the limiter on: the output is finite, under the ceiling,
/// and not silence.
void everyEffectStaysFiniteAndUnderTheCeiling(AudioEngine engine) {
    EngineSettings settings;
    static foreach (E; Effects) {
        settings.of!E.enabled = true;
        static if (__traits(compiles, settings.of!E.stereo = true)) {
            settings.of!E.stereo = true;
        }
    }
    settings.of!Tuner.mute = false;
    settings.transpose.semitones = -5;
    settings.limiterEnabled = true;
    engine.publish(settings);
    float[512] input;
    float[512] left;
    float[512] right;
    float loudest = 0;
    foreach (block; 0 .. 200) {
        guitar(input[], block);
        engine.process(input[], left[], right[]);
        foreach (i; 0 .. left.length) {
            assert(isFinite(left[i]) && abs(left[i]) <= OutputLimiter.ceiling + 1e-6f);
            assert(isFinite(right[i]) && abs(right[i]) <= OutputLimiter.ceiling + 1e-6f);
            loudest = max(loudest, abs(left[i]), abs(right[i]));
        }
    }
    assert(loudest > 0.01f);
}

void nonfiniteInputIsDroppedAndRecovered(AudioEngine engine) {
    engine.publish(EngineSettings.init);
    float[512] input = 0.25f;
    float[512] left = 0;
    float[512] right = 0;
    input[0] = float.nan;
    engine.process(input[], left[], right[]);
    assert(engine.takeNonfiniteBlocks() == 1 && left[0] == 0 && right[0] == 0);
    input[] = 0.25f;
    engine.process(input[], left[], right[]);
    assert(left[].all!isFinite);
    engine.reclaim(true);
}

/// Settings published from this thread while another runs blocks: the output stays finite, and
/// the last settings published (the Volume pedal at heel: silence) are the ones that play.
void settingsPublishWhileAudioRuns(AudioEngine engine) {
    shared bool invalid = false;
    auto audio = new Thread({
        float[512] input = 0.125f;
        float[512] left = 0;
        float[512] right = 0;
        foreach (i; 0 .. 2000) {
            engine.process(input[], left[], right[]);
            if (!left[].all!isFinite) {
                atomicStore(invalid, true);
            }
        }
    });
    audio.start();
    foreach (i; 0 .. 200) {
        EngineSettings next;
        next.volume.enabled = true;
        next.volume.position = i == 199 ? 0 : i % 101;
        engine.publish(next);
    }
    audio.join();
    assert(!atomicLoad(invalid));
    float[512] input = 0.125f;
    float[512] left = 1;
    float[512] right = 1;
    foreach (block; 0 .. 50) { // past the pedal's glide
        engine.process(input[], left[], right[]);
    }
    assert(left[].all!(x => abs(x) < 1e-6f));
    engine.reclaim(true);
}

/// A native model loads (resampled from 8 kHz), fails to replace from a missing file, and is
/// replaced repeatedly while a reader thread processes.
void modelsSwapUnderARunningReader(AudioEngine engine) {
    engine.publish(EngineSettings.init);
    const directory = buildPath(tempDir, text("namx-engine-test-", thisProcessID));
    mkdir(directory); // a new one: the test removes nothing it didn't make
    scope (exit) {
        rmdirRecurse(directory);
    }
    const path = buildPath(directory, "linear.nam");
    write(path, `{"version":"0.5.4","architecture":"Linear",` ~
                `"config":{"receptive_field":1,"bias":false},"weights":[1.0],` ~
                `"sample_rate":8000}`);
    float[512] input = 0.25f;
    float[512] left = 0;
    float[512] right = 0;
    engine.effect!Amplifier.load(path);
    foreach (block; 0 .. 20) {
        engine.process(input[], left[], right[]);
    }
    assert(left[].all!isFinite);
    assert(engine.effect!Amplifier.latencyMs(AmplifierParameters.init) > 0);
    assertThrown(engine.effect!Amplifier.load("/no/such/file.nam"));

    shared bool stop = false;
    shared bool invalid = false;
    auto reader = new Thread({
        float[512] signal = 0.1f;
        float[512] a = 0;
        float[512] b = 0;
        while (!atomicLoad(stop)) {
            engine.process(signal[], a[], b[]);
            if (!a[].all!isFinite) {
                atomicStore(invalid, true);
            }
        }
    });
    reader.start();
    foreach (i; 0 .. 20) {
        engine.effect!Amplifier.load(path);
        engine.reclaim(false);
    }
    atomicStore(stop, true);
    reader.join();
    assert(!atomicLoad(invalid));

    // At another rate and block size the model is rebuilt from memory: the file can be gone.
    remove(path);
    engine.prepare(44_100, 256);
    float[256] shorter = 0.25f;
    float[256] shorterLeft = 0;
    float[256] shorterRight = 0;
    foreach (block; 0 .. 20) {
        engine.process(shorter[], shorterLeft[], shorterRight[]);
    }
    assert(shorterLeft[].all!isFinite && shorterLeft[$ - 1] != 0);
    assert(engine.effect!Amplifier.latencyMs(AmplifierParameters.init) > 0);
    engine.prepare(rate, 512);
    engine.effect!Amplifier.unload();
    engine.reclaim(true);
}

/// The tuner finds a note's pitch, mutes while it runs (or passes the signal unmuted), and
/// reads nothing in silence.
void tunerFindsThePitch() {
    auto tuner = new Tuner;
    tuner.prepare(rate);
    float[512] left;
    float[512] right = 0;
    void feed(double hz, TunerParameters parameters) {
        foreach (block; 0 .. 8) { // the whole snapshot
            foreach (i, ref x; left) {
                x = cast(float)(0.3 * sin(2 * PI * hz * (block * left.length + i) / rate));
            }
            tuner.process(left[], right[], Routing.mono, parameters);
        }
    }
    // The first block hands over a snapshot at once (mostly silence): analyse it, then a
    // whole snapshot of the note, then the one handed over after it.
    feed(110, TunerParameters(true, true));
    assert(left[].all!(x => x == 0)); // muted
    assert(tuner.analyse());
    feed(110, TunerParameters(true, false));
    assert(left[].canFind!(x => x != 0) && left == right); // unmuted: the signal, both sides
    assert(tuner.analyse());
    feed(110, TunerParameters(true, false));
    assert(tuner.analyse());
    assert(abs(tuner.pitch - 110) < 0.5f, text(tuner.pitch));

    feed(0, TunerParameters(true, true));
    assert(tuner.analyse());
    feed(0, TunerParameters(true, true));
    assert(tuner.analyse());
    assert(tuner.pitch == 0);
    feed(110, TunerParameters(false, true));
    assert(tuner.pitch == 0); // off
}

/// The limiter looks ahead: its gain falls before a peak reaches the output, without a step
/// (the hard clamp after it then has nothing to do), and recovers over its release. A quiet
/// stretch, a loud one, quiet again; the right channel, at half the left's level, follows the
/// same gain.
void limiterLooksAheadAndReleases() {
    OutputLimiter limiter;
    limiter.prepare(rate);
    const lookahead = cast(size_t) round(limiter.latencyMs(true) * rate / 1000); // 47.99…
    enum quiet = 0.5f;
    enum loud = 4.0f;
    enum loudFrom = 1000;
    enum loudUntil = 2000;
    enum frames = 8000;
    auto input = new float[frames];
    foreach (i, ref x; input) {
        x = i >= loudFrom && i < loudUntil ? loud : quiet;
    }
    auto left = input.dup;
    auto right = new float[frames];
    right[] = -0.5f * input[];
    for (size_t start = 0; start < frames; start += 512) {
        const end = start + 512 < frames ? start + 512 : frames;
        limiter.process(left[start .. end], right[start .. end], true);
    }
    // The gain each input sample got: it leaves `lookahead` samples later.
    float gain(size_t i) {
        return left[i + lookahead] / input[i];
    }
    foreach (i; 0 .. frames) {
        assert(abs(left[i]) <= OutputLimiter.ceiling && abs(right[i] + 0.5f * left[i]) < 1e-6f);
    }
    assert(gain(loudFrom - 1) < 0.5f); // down before the peak arrives
    foreach (i; 1 .. frames - lookahead) {
        assert(abs(gain(i) - gain(i - 1)) < 0.1f); // no step
    }
    const releaseFrames = cast(size_t)(0.080 * rate); // its time constant
    const released = gain(loudUntil + releaseFrames);
    assert(released > 0.6f && released < 0.9f); // recovering, not recovered at once
    foreach (i; loudUntil + 1 .. frames - lookahead) {
        assert(gain(i) >= gain(i - 1));
    }
    assert(limiter.takeReductionDb() > 0);
    assert(limiter.takeReductionDb() == 0);

    // Disabled: untouched; enabled again: no stale delay line (silence in, silence out).
    left[] = 2;
    limiter.process(left[0 .. 512], right[0 .. 512], false);
    assert(left[0 .. 512].all!(x => x == 2));
    left[] = 0;
    right[] = 0;
    limiter.process(left[0 .. 512], right[0 .. 512], true);
    assert(left[0 .. 512].all!(x => x == 0));
}

/// Clicks land on the same samples whatever the block size: blocks of 97 frames cross several
/// ticks (every 1800 samples: 400 bpm in sixteenths).
void metronomeIsBlockSizeIndependent() {
    Metronome whole;
    Metronome split;
    whole.prepare(rate);
    split.prepare(rate);
    MetronomeParameters parameters = {running: true, bpm: 400, subdivision: 4};
    enum frames = 8192;
    auto left = new float[frames];
    auto right = new float[frames];
    auto splitLeft = new float[frames];
    auto splitRight = new float[frames];
    left[] = 0;
    right[] = 0;
    splitLeft[] = 0;
    splitRight[] = 0;
    whole.process(left, right, parameters);
    for (size_t start = 0; start < frames; start += 97) {
        const end = start + 97 < frames ? start + 97 : frames;
        split.process(splitLeft[start .. end], splitRight[start .. end], parameters);
    }
    assert(left == splitLeft && right == splitRight);
    foreach (tick; [0, 1800, 3600, 5400, 7200]) { // each one sounds
        assert(left[tick .. tick + 100].canFind!(x => x != 0));
    }
}
