module parity.delay_test;

import namx.dsp.core : Routing;
import namx.dsp.delay;
import parity.harness;

/// delay.cpp's golden(): the C++ golden test's settings (tests/DspGoldenTest.cpp) — Time
/// 180 ms, R Time 270 ms, Feedback 70 %, Mix 80 % — with the Stereo switch as the C++ render
/// sets it (on only in the stereo cases).
private DelayParameters golden(DelayMode mode, bool stereo = false) @safe pure nothrow @nogc {
    DelayParameters parameters = {
        enabled: true,
        stereo: stereo,
        mode: mode,
        timeMs: 180,
        rightTimeMs: 270,
        feedbackPercent: 70,
        levelPercent: 80,
    };
    return parameters;
}

/// A fresh Delay over the stimulus; in stereo (`expand`) when its Stereo switch is on.
private float render(DelayParameters parameters, const(float)[] expected, bool dynamic = false) {
    Delay delay;
    return largestError(delay, parameters, expected, parameters.stereo, dynamic);
}

/// delay.cpp's TurnedKnobs: Time and R Time turned at block 48, MODE at block 96 of every
/// rate's render.
private struct TurnedKnobs
{
    Delay delay;
    int block;

    void prepare(double rate) {
        delay.prepare(rate);
        block = 0;
    }

    void process(float[] left, float[] right, Routing routing, in DelayParameters parameters) {
        DelayParameters turned = parameters;
        if (block >= 48) {
            turned.timeMs = 90;
            turned.rightTimeMs = 330;
        }
        if (block >= 96) {
            turned.mode = DelayMode.mod;
        }
        delay.process(left, right, routing, turned);
        ++block;
    }
}

/// Where a voicing's modulation moves the read (Tape, Mod): DMD's float sin and glibc's sinf
/// differ in the last bit on ~1.5 % of the LFO's samples, and with -O -inline DMD also keeps
/// the x87 sine in extended precision through the offset's multiply-add (then about half the
/// offsets differ in their last bits). Where that survives the sum with the delay time, the
/// line is read one ulp of the delay (~1e-3 samples) away: up to 1.2e-4 unoptimized and
/// 3.4e-4 optimized at the stimulus's steep edges, which the feedback keeps. With glibc's
/// sinf these cases are bit-exact in both builds.
private enum modulatedReadTolerance = 5e-4f;

shared static this() {
    register("delay-dd8-standard", 2e-5f,
             (expected) => render(golden(DelayMode.standard), expected));
    register("delay-dd8-standard-stereo", 2e-5f,
             (expected) => render(golden(DelayMode.standard, true), expected));
    register("delay-dd8-analog", 2e-5f, (expected) => render(golden(DelayMode.analog), expected));
    register("delay-dd8-analog-stereo", 2e-5f,
             (expected) => render(golden(DelayMode.analog, true), expected));
    register("delay-dd8-tape", modulatedReadTolerance,
             (expected) => render(golden(DelayMode.tape), expected));
    register("delay-dd8-tape-stereo", modulatedReadTolerance,
             (expected) => render(golden(DelayMode.tape, true), expected));
    register("delay-dd8-warm", 2e-5f, (expected) => render(golden(DelayMode.warm), expected));
    register("delay-dd8-warm-stereo", 2e-5f,
             (expected) => render(golden(DelayMode.warm, true), expected));
    register("delay-dd8-mod", modulatedReadTolerance,
             (expected) => render(golden(DelayMode.mod), expected));
    register("delay-dd8-mod-stereo", modulatedReadTolerance,
             (expected) => render(golden(DelayMode.mod, true), expected));

    // Phobos' float exp and glibc's expf round the High Cut's coefficient (2500 Hz at 48 kHz)
    // one bit apart; at Feedback 5:00 the repeats hold, and so does the difference (~7e-5).
    // With glibc's expf this case is bit-exact.
    register("delay-dd8-cuts", 2e-4f, (expected) {
        auto parameters = golden(DelayMode.standard);
        parameters.feedbackPercent = 90;
        parameters.lowCutHz = 300;
        parameters.highCutHz = 2500;
        return render(parameters, expected);
    });
    register("delay-dd8-cross", modulatedReadTolerance, (expected) {
        auto parameters = golden(DelayMode.tape, true);
        parameters.feedbackPercent = 80;
        parameters.crossFeedPercent = 60;
        parameters.lowCutHz = 200;
        parameters.highCutHz = 4000;
        return render(parameters, expected);
    });
    register("delay-dd8-tails", 2e-5f, (expected) {
        auto parameters = golden(DelayMode.analog, true);
        parameters.timeMs = 120;
        parameters.rightTimeMs = 200;
        parameters.feedbackPercent = 90;
        parameters.levelPercent = 100;
        return render(parameters, expected, true);
    });
    // The glide itself is bit-exact; Mod's LFO, from block 96 on, reads as above.
    register("delay-dd8-turns", modulatedReadTolerance, (expected) {
        TurnedKnobs knobs;
        return largestError(knobs, golden(DelayMode.standard, true), expected, true);
    });
}
