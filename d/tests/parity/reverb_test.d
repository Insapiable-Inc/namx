module parity.reverb_test;

import namx.dsp.core : Routing;
import namx.dsp.reverb;
import parity.harness;

// The reverb differs from the C++ by rounding, not by structure: with glibc's float functions in
// place of Phobos's (an experiment, not the port), Modulate and Shimmer are bit-exact and the
// other modes agree within 7.5e-5, the measured starts' FFT (D's own, not Signalsmith's) rounding
// differently (by ≤ 1e-6 there). Phobos's pow, exp, log, tan, sin and cos round differently from
// glibc's in the last bit, and DMD's optimizer keeps the inlined ones in x87 precision; the model's
// float-designed low-frequency filters grow that: Tone's 187 Hz shelf, and in Hall, Room and
// Modulate a band near 100–200 Hz in every line's loss, inside the loop — one ulp of its a1 moves
// its centre by ~0.3 % at 96 kHz, on every pass. Hence two tolerances: the measured worst cases
// are 6.6e-5 and, Hall's in the optimized build, 5.5e-4.
private enum tolerance = 2e-4f;
private enum lowBandTolerance = 1e-3f; // Hall, Room, Modulate

/// The C++ golden test's knobs by default: Level 70, Tone 35, Time 60.
private ReverbParameters knobs(ReverbType type, float time = 60, float tone = 35,
    float level = 70) {
    return ReverbParameters(true, type, time, tone, level);
}

shared static this() {
    both!("reverb-rv6-modulate", knobs(ReverbType.modulate), lowBandTolerance);
    both!("reverb-rv6-spring", knobs(ReverbType.spring), tolerance);
    both!("reverb-rv6-plate", knobs(ReverbType.plate), tolerance);
    both!("reverb-rv6-hall", knobs(ReverbType.hall), lowBandTolerance);
    both!("reverb-rv6-room", knobs(ReverbType.room), lowBandTolerance);
    both!("reverb-rv6-shimmer", knobs(ReverbType.shimmer), tolerance);
    both!("reverb-rv6-hall-short-dark", knobs(ReverbType.hall, 10, 5, 50), lowBandTolerance);
    both!("reverb-rv6-plate-long-bright-full", knobs(ReverbType.plate, 100, 100, 100), tolerance);
    both!("reverb-rv6-room-long-bright", knobs(ReverbType.room, 95, 90, 45), lowBandTolerance,
          true);
    both!("reverb-rv6-spring-tail", knobs(ReverbType.spring, 80, 65, 85), tolerance, true);
    both!("reverb-rv6-shimmer-long", knobs(ReverbType.shimmer, 100, 80, 85), tolerance, true);
    register("reverb-rv6-sweep", tolerance, (expected) {
        Sweep sweep;
        return largestError(sweep, ReverbParameters.init, expected, true);
    });
}

/// "<name>" mono and "<name>-stereo" expanded, as reverb.cpp's Both.
private void both(string name, ReverbParameters parameters, float caseTolerance,
    bool dynamic = false)() {
    register(name, caseTolerance, (expected) {
        Reverb reverb;
        return largestError(reverb, parameters, expected, false, dynamic);
    });
    register(name ~ "-stereo", caseTolerance, (expected) {
        Reverb reverb;
        return largestError(reverb, parameters, expected, true, dynamic);
    });
}

/// Every mode in turn, 16 blocks each, the knobs moving every block (reverb.cpp's Sweep):
/// the parameters come from the block's index, not the case. Stereo out.
private struct Sweep
{
    Reverb reverb;
    int block;

    void prepare(double rate) {
        reverb.prepare(rate);
        block = 0;
    }

    void process(float[] left, float[] right, Routing routing, in ReverbParameters) {
        const ReverbParameters parameters = {
            enabled: true,
            type: cast(ReverbType)(ReverbType.modulate + block / 16 % 6),
            timePercent: block % 7 * 15,
            tonePercent: block % 5 * 25,
            levelPercent: 40 + block % 3 * 30,
        };
        ++block;
        reverb.process(left, right, routing, parameters);
    }
}
