module namx.dsp.denormals;

private extern(C) void namx_enable_flush_to_zero() nothrow @nogc;
// Set FTZ/DAZ on the calling audio thread (no-op on other architectures).
void enableFlushToZero() nothrow @nogc {
    namx_enable_flush_to_zero();
}
