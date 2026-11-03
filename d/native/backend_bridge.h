#ifndef NAMX_BACKEND_BRIDGE_H
#define NAMX_BACKEND_BRIDGE_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct namx_backend namx_backend;
typedef void (*namx_audio_callback)(void*, const float*, float*, float*, size_t);
typedef int (*namx_prepare_callback)(void*, double, int);
/* Owner-thread lifecycle. Callbacks/context must outlive stop. */
namx_backend* namx_backend_create(const char* driver);
void namx_backend_destroy(namx_backend*);
int namx_backend_start(namx_backend*, const char* name, const char* input, const char* output,
                       void* context, namx_audio_callback, namx_prepare_callback);
void namx_backend_stop(namx_backend*);
double namx_backend_rate(namx_backend*);
int namx_backend_buffer(namx_backend*);
int namx_backend_running(namx_backend*);
int namx_backend_xruns(namx_backend*);
void namx_backend_reset_xruns(namx_backend*);
int namx_backend_latency(namx_backend*);
void namx_backend_exclusive(namx_backend*, int);
int namx_backend_capability(namx_backend*, int); /* routing, exclusive support, active, panel */
void namx_backend_panel(namx_backend*);
int namx_backend_restart(namx_backend*);
typedef void (*namx_string_callback)(void*, const char*, const char*);
void namx_backend_devices(namx_backend*, int output, void*, namx_string_callback);
void namx_backend_connections(namx_backend*, int port, void*, namx_string_callback);
void namx_backend_connect(namx_backend*, int port, const char* const*, size_t);
int namx_backend_has_port(namx_backend*, const char*);
void namx_backend_status(namx_backend*, char*, size_t);
#ifdef __cplusplus
}
#endif
#endif
