#ifndef NAMX_NAM_BRIDGE_H
#define NAMX_NAM_BRIDGE_H
#include <stddef.h>
#ifdef __cplusplus
#define NAMX_NOEXCEPT noexcept
extern "C" {
#else
#define NAMX_NOEXCEPT
#endif
typedef struct namx_model namx_model;
enum
{
    NAMX_OK = 0,
    NAMX_INVALID = 1,
    NAMX_FAILURE = 2,
    NAMX_FAULTED = 3
};
typedef struct namx_model_info
{
    double sample_rate;
    double loudness_db;
    int has_loudness;
    double latency_samples;
} namx_model_info;
/* UTF-8, NUL terminated path. Parse once, create independent mono instances.
   Outputs are NULL on failure. Errors are truncated and NUL terminated. */
int namx_model_load_pair(const char* path, namx_model** left, namx_model** right, char* error,
                         size_t capacity) NAMX_NOEXCEPT;
int namx_model_info_get(const namx_model*, namx_model_info*) NAMX_NOEXCEPT;
/* Control thread only; prepare may allocate and prewarm. No concurrent calls. */
int namx_model_prepare(namx_model*, double rate, int max_frames, char* error,
                       size_t capacity) NAMX_NOEXCEPT;
void namx_model_destroy(namx_model*) NAMX_NOEXCEPT;
/* Exclusive audio-thread access; distinct buffers of at least frames samples.
   Input may be modified by NAM. Zero frames is a no-op. No buffers retained.
   On failure output is unspecified: caller must bypass/mute. */
int namx_model_process(namx_model*, float* input, float* output, int frames) NAMX_NOEXCEPT;
#ifdef __cplusplus
}
#endif
#undef NAMX_NOEXCEPT
#endif
