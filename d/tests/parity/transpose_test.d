module parity.transpose_test;

import namx.dsp.transpose;
import parity.harness;

// At unison the filter bank is bit-exact (its rotations step by cos 0 and sin 0); shifted, the
// steps' last bits differ between Phobos' cos and sin and glibc's, and the partial tracking
// carries that over a render (1.4e-4), as in the OC-5's Poly mode.
private enum shifterTolerance = 5e-4f;

private enum TransposeParameters down = {enabled: true, semitones: -5};
private enum TransposeParameters up = {enabled: true, semitones: 7, mixPercent: 60};
private enum TransposeParameters unison = {enabled: true, continuous: true};

shared static this() {
    register("transpose-down", shifterTolerance, (expected) {
        Transpose transpose;
        return largestError(transpose, down, expected);
    });
    register("transpose-up-mix", shifterTolerance, (expected) {
        Transpose transpose;
        return largestError(transpose, up, expected, false, true);
    });
    register("transpose-continuous", shifterTolerance, (expected) {
        Transpose transpose;
        return largestError(transpose, unison, expected);
    });
}
