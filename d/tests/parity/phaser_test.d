module parity.phaser_test;

import namx.dsp.core : Routing;
import namx.dsp.phaser;
import parity.harness;

// phaser.cpp's settings: the PH-3 in every mode with the knobs off their defaults.
private enum PhaserParameters fourStage = {
    enabled: true, mode: PhaserMode.fourStage, rateHz: 1.3f, depthPercent: 70, resPercent: 0
};
private enum PhaserParameters eightStage = {
    enabled: true, mode: PhaserMode.eightStage, rateHz: 0.8f, depthPercent: 85, resPercent: 75
};
private enum PhaserParameters tenStageFast = {
    enabled: true, mode: PhaserMode.tenStage, rateHz: 7.5f, depthPercent: 100, resPercent: 45
};
private enum PhaserParameters twelveStage = {
    enabled: true, mode: PhaserMode.twelveStage, rateHz: 2.5f, depthPercent: 60, resPercent: 90
};
private enum PhaserParameters rise = {
    enabled: true, mode: PhaserMode.rise, rateHz: 3, depthPercent: 50, resPercent: 50
};
private enum PhaserParameters fall = {
    enabled: true, mode: PhaserMode.fall, rateHz: 8, depthPercent: 50, resPercent: 20
};
private enum PhaserParameters fastStep = {
    enabled: true, mode: PhaserMode.step, rateHz: 6, depthPercent: 90, resPercent: 30
};
private enum PhaserParameters stop = {
    enabled: true, mode: PhaserMode.tenStage, rateHz: 0, depthPercent: 80, resPercent: 60
};
private enum PhaserParameters switchingStep = {
    enabled: true, mode: PhaserMode.step, rateHz: 4.5f, depthPercent: 75, resPercent: 70
};

/// phaser.cpp's Switching: the Stereo switch flipped every third block.
private struct Switching
{
    Phaser phaser;
    int block;

    void prepare(double rate) {
        phaser.prepare(rate);
        block = 0;
    }

    void process(float[] left, float[] right, Routing routing, in PhaserParameters parameters) {
        const expanded = block++ / 3 % 2 == 1;
        phaser.process(left, right, routing == Routing.expand && !expanded ? Routing.mono : routing,
                       parameters);
    }
}

private float error(Effect, PhaserParameters parameters, bool expand = false)(
    const(float)[] expected) {
    Effect phaser;
    return largestError(phaser, parameters, expected, expand);
}

shared static this() {
    register("phaser-ph3-4stage", exact, &error!(Phaser, fourStage));
    register("phaser-ph3-4stage-stereo", exact, &error!(Phaser, fourStage, true));
    register("phaser-ph3-8stage-res", exact, &error!(Phaser, eightStage));
    register("phaser-ph3-10stage-fast", exact, &error!(Phaser, tenStageFast));
    register("phaser-ph3-12stage-res", exact, &error!(Phaser, twelveStage));
    register("phaser-ph3-rise-stereo", exact, &error!(Phaser, rise, true));
    register("phaser-ph3-fall", exact, &error!(Phaser, fall));
    register("phaser-ph3-step-stereo", exact, &error!(Phaser, fastStep, true));
    register("phaser-ph3-stop", exact, &error!(Phaser, stop));
    register("phaser-ph3-switching", exact, &error!(Switching, switchingStep, true));
}
