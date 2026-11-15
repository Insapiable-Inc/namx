module parity.delay_test;

import namx.dsp.core : Routing;
import namx.dsp.delay;
import parity.harness;

/// delay.cpp's golden(): Time 180 ms, R Time 270 ms, Feedback 70 %, Level 0 dB — with the
/// Stereo switch as the C++ render sets it (on only in the stereo cases).
private DelayParameters golden(DelayMode mode, bool stereo = false) @safe pure nothrow @nogc {
    DelayParameters parameters = {
        enabled: true,
        stereo: stereo,
        mode: mode,
        timeMs: 180,
        rightTimeMs: 270,
        feedbackPercent: 70,
        levelDb: 0,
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

shared static this() {
    register("delay-dd8-standard", exact,
             (expected) => render(golden(DelayMode.standard), expected));
    register("delay-dd8-standard-stereo", exact,
             (expected) => render(golden(DelayMode.standard, true), expected));
    register("delay-dd8-analog", exact, (expected) => render(golden(DelayMode.analog), expected));
    register("delay-dd8-analog-stereo", exact,
             (expected) => render(golden(DelayMode.analog, true), expected));
    register("delay-dd8-tape", exact,
             (expected) => render(golden(DelayMode.tape), expected));
    register("delay-dd8-tape-stereo", exact,
             (expected) => render(golden(DelayMode.tape, true), expected));
    register("delay-dd8-warm", exact, (expected) => render(golden(DelayMode.warm), expected));
    register("delay-dd8-warm-stereo", exact,
             (expected) => render(golden(DelayMode.warm, true), expected));
    register("delay-dd8-mod", exact,
             (expected) => render(golden(DelayMode.mod), expected));
    register("delay-dd8-mod-stereo", exact,
             (expected) => render(golden(DelayMode.mod, true), expected));

    register("delay-dd8-hold", exact, (expected) {
        auto parameters = golden(DelayMode.standard, true);
        parameters.rightTimeMs = 60;
        parameters.feedbackPercent = 100;
        return render(parameters, expected);
    });
    register("delay-dd8-tape-pairs", exact, (expected) {
        auto parameters = golden(DelayMode.tape, true);
        parameters.timeMs = 45;
        parameters.rightTimeMs = 90;
        parameters.feedbackPercent = 85;
        parameters.levelDb = -12;
        return render(parameters, expected);
    });
    register("delay-dd8-tails", exact, (expected) {
        auto parameters = golden(DelayMode.analog, true);
        parameters.timeMs = 120;
        parameters.rightTimeMs = 200;
        parameters.feedbackPercent = 100;
        parameters.levelDb = 6;
        return render(parameters, expected, true);
    });
    register("delay-dd8-off", exact, (expected) {
        auto parameters = golden(DelayMode.warm);
        parameters.levelDb = -30;
        return render(parameters, expected);
    });
    register("delay-dd8-turns", exact, (expected) {
        TurnedKnobs knobs;
        return largestError(knobs, golden(DelayMode.standard, true), expected, true);
    });
}
