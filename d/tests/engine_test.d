module engine_test;

import namx.dsp.amplifier : Amplifier;
import namx.dsp.core : Routing;
import namx.dsp.engine;
import namx.dsp.limiter;
import namx.dsp.metronome;
import namx.dsp.publication;
import namx.dsp.tuner;
import namx.dsp.wav;
import namx.interop.nam : Status;
import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import std.exception : assertThrown;
import std.conv : text;
import std.file : mkdir, rmdirRecurse, tempDir, write;
import std.math : abs, isFinite;
import std.path : buildPath;
import std.process : thisProcessID;
import std.stdio : writeln;

/// The engine's lifecycle and concurrency: publication and reclamation, the chain with every
/// effect on, nonfinite recovery, settings published while audio runs, NAM model swaps under
/// a running reader, and the stages outside the chain (tuner, limiter, metronome).
void main() {
    publicationKeepsWhatABlockHolds();
    auto engine = new AudioEngine;
    scope (exit) {
        engine.dispose();
    }
    unpreparedEngineIsSilent(engine);
    everyEffectStaysFiniteAndUnderTheCeiling(engine);
    nonfiniteInputIsDroppedAndRecovered(engine);
    settingsPublishWhileAudioRuns(engine);
    modelsSwapUnderARunningReader(engine);
    assertThrown(parseMono(cast(const(ubyte)[]) "invalid"));
    tunerMutesAndAnalyses();
    limiterHoldsTheCeiling();
    metronomeIsBlockSizeIndependent();
    writeln("Engine, publication, limiter, metronome and loader checks passed");
}

struct Published
{
    int generation;
}

/// Reclamation must not dispose an object an audio block still holds.
void publicationKeepsWhatABlockHolds() {
    auto slot = new Publication!Published;
    slot.publish(new Published(1));
    auto acquired = slot.acquire();
    slot.publish(new Published(2));
    slot.reclaim(false);
    assert(acquired.generation == 1 && slot.acquire().generation == 2);
    slot.endBlock();
    slot.reclaim(false);
    slot.dispose();
}

void unpreparedEngineIsSilent(AudioEngine engine) {
    float[512] input = 0.25f, left = 1, right = 1;
    engine.process(input[], left[], right[]);
    foreach (x; left) {
        assert(x == 0);
    }
    engine.prepare(48_000, 512);
    engine.process(input[], left[], right[]);
    assert(left == input && right == input);
    assert(engine.meters.input.take() == 0.25f);
    assert(engine.meters.input.take() == 0);
}

void everyEffectStaysFiniteAndUnderTheCeiling(AudioEngine engine) {
    EngineSettings settings;
    settings.order = AudioEngine.orderFromIds(["volume", "bogus", "volume", "nam"]);
    bool[effectCount] seen;
    foreach (id; settings.order) {
        assert(!seen[id]);
        seen[id] = true;
    }
    foreach (ref enabled; [&settings.octave.enabled, &settings.noiseGate.enabled,
                           &settings.compressor.enabled, &settings.wah.enabled,
                           &settings.flanger.enabled, &settings.phaser.enabled,
                           &settings.drive.enabled, &settings.chorus.enabled,
                           &settings.rotary.enabled, &settings.tremolo.enabled,
                           &settings.delay.enabled, &settings.reverb.enabled,
                           &settings.transpose.enabled]) {
        *enabled = true;
    }
    settings.transpose.semitones = -5;
    settings.limiterEnabled = true;
    settings.chorus.stereo = true;
    settings.phaser.stereo = true;
    settings.rotary.stereo = true;
    settings.tremolo.stereo = true;
    engine.publish(settings);
    float[512] input = 0.25f, left = 0, right = 0;
    foreach (block; 0 .. 100) {
        engine.process(input[], left[], right[]);
        foreach (x; left[] ~ right[]) {
            assert(isFinite(x) && abs(x) <= OutputLimiter.ceiling + 1e-6f);
        }
    }
}

void nonfiniteInputIsDroppedAndRecovered(AudioEngine engine) {
    engine.publish(EngineSettings.init);
    float[512] input = 0.25f, left = 0, right = 0;
    input[0] = float.nan;
    engine.process(input[], left[], right[]);
    assert(engine.takeNonfiniteBlocks() == 1 && left[0] == 0 && right[0] == 0);
    input[] = 0.25f;
    engine.process(input[], left[], right[]);
    foreach (x; left) {
        assert(isFinite(x));
    }
    engine.reclaim(true);
}

/// Settings published from this thread while another runs blocks over rooted D state.
void settingsPublishWhileAudioRuns(AudioEngine engine) {
    auto audio = new Thread({
        float[512] input = 0.125f, left = 0, right = 0;
        foreach (i; 0 .. 2000) {
            engine.process(input[], left[], right[]);
        }
    });
    audio.start();
    foreach (i; 0 .. 200) {
        EngineSettings next;
        next.volume.enabled = true;
        next.volume.position = i % 101;
        engine.publish(next);
    }
    audio.join();
    engine.reclaim(true);
}

/// A native model loads (resampled from 8 kHz), fails to replace from a missing file, and is
/// replaced repeatedly while a reader thread processes.
void modelsSwapUnderARunningReader(AudioEngine engine) {
    const directory = buildPath(tempDir, text("namx-engine-test-", thisProcessID));
    mkdir(directory); // a new one: the test removes nothing it didn't make
    scope (exit) {
        rmdirRecurse(directory);
    }
    const path = buildPath(directory, "linear.nam");
    write(path, `{"version":"0.5.4","architecture":"Linear",` ~
                `"config":{"receptive_field":1,"bias":false},"weights":[1.0],` ~
                `"sample_rate":8000}`);
    char[512] error;
    float[512] input = 0.25f, left = 0, right = 0;
    assert(engine.effect!Amplifier.load(path, error[]) == Status.ok);
    foreach (block; 0 .. 20) {
        engine.process(input[], left[], right[]);
    }
    foreach (x; left) {
        assert(isFinite(x));
    }
    assert(engine.effect!Amplifier.latencyMs() > 0);
    assert(engine.effect!Amplifier.load("/no/such/file.nam", error[]) != Status.ok);

    shared bool stop = false;
    shared bool invalid = false;
    auto reader = new Thread({
        float[512] signal = 0.1f, a = 0, b = 0;
        while (!atomicLoad(stop)) {
            engine.process(signal[], a[], b[]);
            foreach (x; a) {
                if (!isFinite(x)) {
                    atomicStore(invalid, true);
                }
            }
        }
    });
    reader.start();
    foreach (i; 0 .. 20) {
        assert(engine.effect!Amplifier.load(path, error[]) == Status.ok);
        engine.reclaim(false);
    }
    atomicStore(stop, true);
    reader.join();
    assert(!atomicLoad(invalid));
    engine.effect!Amplifier.unload();
    engine.reclaim(true);
}

void tunerMutesAndAnalyses() {
    auto tuner = new Tuner;
    tuner.prepare(48_000);
    float[512] input = 0.25f, right = 0;
    tuner.process(input[], right[], Routing.mono, TunerParameters(true, true));
    foreach (x; input) {
        assert(x == 0);
    }
    assert(tuner.analyse());
}

void limiterHoldsTheCeiling() {
    OutputLimiter limiter;
    limiter.prepare(48_000);
    float[512] left = 4, right = -2;
    limiter.process(left[], right[], true);
    foreach (i; 0 .. left.length) {
        assert(abs(left[i]) <= OutputLimiter.ceiling);
        assert(abs(right[i]) <= OutputLimiter.ceiling);
        assert(abs(right[i] + left[i] * 0.5f) < 1e-6f);
    }
    assert(limiter.takeReductionDb() > 0);
    assert(limiter.takeReductionDb() == 0);
    limiter.process(left[], right[], false);
    left[] = 0;
    right[] = 0;
    limiter.process(left[], right[], true);
    foreach (x; left) {
        assert(x == 0);
    }
}

void metronomeIsBlockSizeIndependent() {
    Metronome whole, split;
    whole.prepare(48_000);
    split.prepare(48_000);
    MetronomeParameters parameters = {running: true, bpm: 400, subdivision: 4};
    float[512] left = 0, right = 0, splitLeft = 0, splitRight = 0;
    whole.process(left[], right[], parameters);
    split.process(splitLeft[0 .. 97], splitRight[0 .. 97], parameters);
    split.process(splitLeft[97 .. $], splitRight[97 .. $], parameters);
    assert(left == splitLeft && right == splitRight);
}
