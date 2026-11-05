module parity.transpose_test;

import namx.dsp.transpose;
import parity.harness;

private enum TransposeParameters down = {enabled: true, semitones: -5};
private enum TransposeParameters up = {enabled: true, semitones: 7, mixPercent: 60};
private enum TransposeParameters unison = {enabled: true, continuous: true};

shared static this() {
    register("transpose-down", exact, (expected) {
        Transpose transpose;
        return largestError(transpose, down, expected);
    });
    register("transpose-up-mix", exact, (expected) {
        Transpose transpose;
        return largestError(transpose, up, expected, false, true);
    });
    register("transpose-continuous", exact, (expected) {
        Transpose transpose;
        return largestError(transpose, unison, expected);
    });
}
