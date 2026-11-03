#ifndef NAMX_EFFECTS_BRIDGE_H
#define NAMX_EFFECTS_BRIDGE_H
#include <stddef.h>
#ifdef __cplusplus
#define NAMX_NOEXCEPT noexcept
extern "C" {
#else
#define NAMX_NOEXCEPT
#endif
/* Creation/destruction are control-thread only. Other calls require a non-null,
   exclusively owned handle. Process failures return silence and nonzero status. */
void* namx_stretch_create(double rate, float semitones) NAMX_NOEXCEPT;
void namx_stretch_destroy(void*) NAMX_NOEXCEPT;
void namx_stretch_reset(void*) NAMX_NOEXCEPT;
size_t namx_stretch_latency(void*) NAMX_NOEXCEPT;
int namx_stretch_process(void*, float input, float* output) NAMX_NOEXCEPT;
void* namx_clipper_create(double rate) NAMX_NOEXCEPT;
void namx_clipper_destroy(void*) NAMX_NOEXCEPT;
void namx_clipper_reset(void*) NAMX_NOEXCEPT;
void namx_clipper_drive(void*, float drive) NAMX_NOEXCEPT;
float namx_clipper_process(void*, float input) NAMX_NOEXCEPT;
void namx_enable_flush_to_zero(void) NAMX_NOEXCEPT;
#ifdef __cplusplus
}
#endif
#undef NAMX_NOEXCEPT
#endif
