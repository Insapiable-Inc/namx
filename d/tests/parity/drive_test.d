module parity.drive_test;

import namx.dsp.drive;
import parity.harness;

private enum DriveParameters defaults = {enabled: true};
private enum DriveParameters pushed = {
    enabled: true, drivePercent: 80, tonePercent: 30, levelDb: -6
};

shared static this() {
    register("drive-ts", rounding, (expected) {
        Drive drive;
        scope (exit) {
            drive.dispose();
        }
        return largestError(drive, defaults, expected);
    });
    register("drive-ts-pushed", exact, (expected) {
        Drive drive;
        scope (exit) {
            drive.dispose();
        }
        return largestError(drive, pushed, expected, false, true);
    });
}
