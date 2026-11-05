module parity.reverb_test;

import namx.dsp.core : Routing;
import namx.dsp.reverb;
import parity.harness;

// Modulate and Shimmer are bit-exact. The modes with measured starts (Spring, Plate, Hall,
// Room) convolve them with D's own FFT, not Signalsmith's: the products are summed in another
// order (≤ 1e-6 apart), and the tanks, fed from the starts, carry that to 4.3e-5 at most.
private enum startsTolerance = 1e-4f;

/// The C++ golden test's knobs by default: Level 70, Tone 35, Time 60.
private ReverbParameters knobs(ReverbType type, float time = 60, float tone = 35,
    float level = 70) {
    return ReverbParameters(true, type, time, tone, level);
}

shared static this() {
    both!("reverb-rv6-modulate", knobs(ReverbType.modulate), exact);
    both!("reverb-rv6-spring", knobs(ReverbType.spring), startsTolerance);
    both!("reverb-rv6-plate", knobs(ReverbType.plate), startsTolerance);
    both!("reverb-rv6-hall", knobs(ReverbType.hall), startsTolerance);
    both!("reverb-rv6-room", knobs(ReverbType.room), startsTolerance);
    both!("reverb-rv6-shimmer", knobs(ReverbType.shimmer), exact);
    both!("reverb-rv6-hall-short-dark", knobs(ReverbType.hall, 10, 5, 50), startsTolerance);
    both!("reverb-rv6-plate-long-bright-full", knobs(ReverbType.plate, 100, 100, 100),
          startsTolerance);
    both!("reverb-rv6-room-long-bright", knobs(ReverbType.room, 95, 90, 45), startsTolerance,
          true);
    both!("reverb-rv6-spring-tail", knobs(ReverbType.spring, 80, 65, 85), startsTolerance, true);
    both!("reverb-rv6-shimmer-long", knobs(ReverbType.shimmer, 100, 80, 85), exact, true);
    register("reverb-rv6-sweep", startsTolerance, (expected) {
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
