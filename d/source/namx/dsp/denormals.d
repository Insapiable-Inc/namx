/// Denormals flushed to zero. Feedback tails (reverb, delay) and models' recurrent state decay
/// into the denormal range, where each float operation costs 10–100×. The control register is
/// per thread: the audio thread sets it itself, every block (JACK may move it between threads).
module namx.dsp.denormals;

/// Sets flush-to-zero and denormals-are-zero (MXCSR's bits 15 and 6) on the calling thread.
void enableFlushToZero() @trusted nothrow @nogc {
    enum uint flushToZero = 0x8000;
    enum uint denormalsAreZero = 0x0040;
    controlRegister = controlRegister | flushToZero | denormalsAreZero;
}

version (X86_64) {
    private uint controlRegister() @trusted nothrow @nogc {
        uint value;
        asm nothrow @nogc {
            stmxcsr value;
        }
        return value;
    }

    private void controlRegister(uint value) @trusted nothrow @nogc {
        asm nothrow @nogc {
            ldmxcsr value;
        }
    }
} else {
    static assert(false, "namx.dsp.denormals: flush-to-zero for this CPU isn't written yet");
}

unittest {
    import core.volatile : volatileLoad;

    uint smallestBits = 0x0080_0000; // float.min_normal's
    float quarter() { // read at run time: the compilers would fold a constant's division
        const bits = volatileLoad(&smallestBits);
        return *cast(const(float)*) &bits / 4;
    }

    const saved = controlRegister;
    scope (exit) {
        controlRegister = saved; // the other tests run as they would
    }
    assert(quarter() != 0); // a denormal …
    enableFlushToZero();
    assert(quarter() == 0); // … flushed
}
