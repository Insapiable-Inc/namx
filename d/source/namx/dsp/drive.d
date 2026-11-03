module namx.dsp.drive;

import ranges = namx.dsp.constants;
import namx.interop.effects : Clipper;
import std.math : exp, pow, PI;
import std.algorithm : clamp;

// The tone control sweeps one decade, from 600 Hz to 6 kHz.
private enum toneMinimumHz = 600.0f;
private enum toneFrequencyRatio = 10.0f;
private enum outputCalibrationGain = 0.255f; // Match the pedal's nominal level.
struct DriveParameters
{
    bool enabled = false;
    float drivePercent = cast(float) ranges.drive.initial;
    float tonePercent = cast(float) ranges.drive_tone.initial;
    float levelDb = cast(float) ranges.drive_level.initial;
}

struct Drive
{
    @disable this(this);
    private Clipper[2] circuits;
    private float[2] toneState = 0;
    private float rate = 0;
    private bool rightFed = true;

    void prepare(double sampleRate) {
        foreach (ref circuit; circuits) {
            circuit.prepare(sampleRate);
        }
        rate = cast(float) sampleRate;
        reset();
    }

    void dispose() nothrow @nogc {
        foreach (ref circuit; circuits) {
            circuit.dispose();
        }
    }

    void reset() nothrow @nogc {
        foreach (ref circuit; circuits) {
            circuit.reset();
        }
        toneState[] = 0;
        rightFed = true;
    }

    double latencyMs(bool enabled) const nothrow @nogc {
        return enabled && rate > 0 ? Clipper.latencySamples / rate * 1000 : 0;
    }

    void process(float[] left, float[] right, bool stereo, DriveParameters parameters) nothrow
        @nogc {
        assert(left.length == right.length && rate > 0);
        if (!parameters.enabled) {
            return;
        }
        if (stereo && !rightFed) {
            circuits[1].reset();
            toneState[1] = toneState[0];
        }
        rightFed = stereo;
        const drive = clamp(parameters.drivePercent, 0.0f, 100.0f) / 100;
        const tone = clamp(parameters.tonePercent, 0.0f, 100.0f) / 100;
        const toneCoefficient = 1 - exp(-2.0f * cast(float) PI *
                                        (toneMinimumHz * pow(toneFrequencyRatio, tone)) / rate);
        const level = pow(10.0f, parameters.levelDb / 20) * outputCalibrationGain;
        foreach (channel; 0 .. (stereo ? 2 : 1)) {
            circuits[channel].drive(drive);
            foreach (ref sample; channel == 0 ? left : right) {
                toneState[channel] +=
                    toneCoefficient * (circuits[channel].process(sample) - toneState[channel]);
                sample = toneState[channel] * level;
            }
        }
        if (!stereo) {
            right[] = left[];
        }
    }
}
