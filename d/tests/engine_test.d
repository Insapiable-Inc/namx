import namx.dsp.engine;
import namx.dsp.limiter;
import namx.dsp.metronome;
import namx.dsp.tuner;
import namx.dsp.publication;
import namx.dsp.wav;
import std.math : abs, isFinite;
import std.stdio : writeln;
import std.file : write, remove;
import std.exception : assertThrown;
import core.thread : Thread;

struct Published { int generation; }
void main() {
    // Reclamation must not dispose an object still held by an audio block.
    auto slot = new Publication!Published;
    auto first = new Published(1);
    slot.publish(first);
    auto acquired = slot.acquire();
    slot.publish(new Published(2));
    slot.reclaim(false);
    assert(acquired.generation == 1 && slot.acquire().generation == 2);
    slot.endBlock(); slot.reclaim(false); slot.dispose();

    auto engine = new AudioEngine;
    scope(exit) engine.dispose();
    float[512] input = 0.25f, left = 1, right = 1;
    engine.process(input[],left[],right[]);
    foreach (x; left) assert(x == 0);
    engine.prepare(48000,512);
    engine.process(input[],left[],right[]);
    assert(left == input && right == input);
    assert(engine.takeInputPeak() == 0.25f);
    assert(engine.takeInputPeak() == 0);
    EngineSettings settings;
    settings.order = AudioEngine.orderFromIds(["volume","bogus","volume","nam"]);
    bool[16] seen;
    foreach (id; settings.order) { assert(!seen[id]); seen[id] = true; }
    settings.gate.enabled = settings.comp.enabled = settings.wah.enabled = true;
    settings.flanger.enabled = settings.phaser.enabled = settings.drive.enabled = true;
    settings.chorus.enabled = settings.tremolo.enabled = settings.delay.enabled = settings.reverb.enabled = true;
    settings.transpose.enabled = true; settings.transpose.semitones = -5;
    settings.limiterEnabled = true;
    settings.chorusStereo = settings.phaserStereo = settings.flangerStereo = true;
    engine.publish(settings);
    foreach (block; 0 .. 100) {
        engine.process(input[],left[],right[]);
        foreach (x; left) assert(isFinite(x) && abs(x) <= OutputLimiter.ceiling+1e-6f);
        foreach (x; right) assert(isFinite(x) && abs(x) <= OutputLimiter.ceiling+1e-6f);
    }
    engine.publish(EngineSettings.init);
    input[0] = float.nan;
    engine.process(input[],left[],right[]);
    assert(engine.takeNonfiniteBlocks() == 1 && left[0] == 0 && right[0] == 0);
    input[] = 0.25f;
    engine.process(input[],left[],right[]);
    foreach (x; left) assert(isFinite(x));
    engine.reclaim(true);

    // Actual concurrent settings publication while processing rooted D state.
    auto worker = new Thread({
        float[512] inAudio = 0.125f, lAudio = 0, rAudio = 0;
        foreach (i; 0 .. 2000) engine.process(inAudio[],lAudio[],rAudio[]);
    });
    worker.start();
    foreach (i; 0 .. 200) {
        EngineSettings next;
        next.volume.enabled = true; next.volume.position = i % 101;
        engine.publish(next);
    }
    worker.join(); engine.reclaim(true);

    // Native model load, resampling, replacement failure, disposal.
    enum path = "/tmp/namx-engine-test.nam";
    write(path,`{"version":"0.5.4","architecture":"Linear","config":{"receptive_field":1,"bias":false},"weights":[1.0],"sample_rate":8000}`);
    scope(exit) remove(path);
    char[512] error;
    import namx.interop.nam : Status;
    assert(engine.amplifier.load(path,error[]) == Status.ok);
    foreach (block; 0 .. 20) engine.process(input[],left[],right[]);
    foreach (x; left) assert(isFinite(x));
    assert(engine.amplifier.latencyMs() > 0);
    assert(engine.amplifier.load("/no/such/file.nam",error[]) != Status.ok);
    // Exercise native-handle retirement while a real reader is processing.
    import core.atomic : atomicLoad, atomicStore;
    shared bool stopAudio = false, invalidAudio = false;
    auto modelReader = new Thread({
        float[512] signal = 0.1f, a = 0, b = 0;
        while (!atomicLoad(stopAudio)) {
            engine.process(signal[],a[],b[]);
            foreach (x; a) if (!isFinite(x)) atomicStore(invalidAudio,true);
        }
    });
    modelReader.start();
    foreach (i; 0 .. 20) {
        assert(engine.amplifier.load(path,error[]) == Status.ok);
        engine.reclaim(false);
    }
    atomicStore(stopAudio,true); modelReader.join();
    assert(!atomicLoad(invalidAudio));
    engine.amplifier.unload(); engine.reclaim(true);

    assertThrown(parseMono(cast(const(ubyte)[])"invalid"));
    auto tuner = new Tuner;
    tuner.prepare(48000);
    tuner.process(input[],left[],false,true,true);
    foreach (x; input) assert(x == 0);
    assert(tuner.analyse());

    OutputLimiter limiter;
    limiter.prepare(48000);
    left[] = 4; right[] = -2;
    limiter.process(left[],right[],true);
    foreach (i; 0 .. left.length) {
        assert(abs(left[i]) <= OutputLimiter.ceiling);
        assert(abs(right[i]) <= OutputLimiter.ceiling);
        assert(abs(right[i]+left[i]*0.5f) < 1e-6f);
    }
    assert(limiter.takeReductionDb() > 0);
    assert(limiter.takeReductionDb() == 0);
    limiter.process(left[],right[],false);
    left[] = 0; right[] = 0;
    limiter.process(left[],right[],true);
    foreach (x; left) assert(x == 0);

    Metronome a,b;
    a.prepare(48000); b.prepare(48000);
    MetronomeParameters p; p.running = true; p.bpm = 400; p.subdivision = 4;
    left[] = 0; right[] = 0;
    float[512] sl = 0, sr = 0;
    a.process(left[],right[],p);
    b.process(sl[0..97],sr[0..97],p); b.process(sl[97..$],sr[97..$],p);
    assert(left == sl && right == sr);
    writeln("Engine, publication, limiter, metronome and loader checks passed");
}
