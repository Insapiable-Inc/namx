/// The part of libjack's C API (<jack/jack.h>, <jack/types.h>) the backend uses. Link with
/// -ljack: jackd's library or PipeWire's, which speaks the same API.
module namx.audio.libjack;

import core.stdc.config : c_ulong;

// The callbacks: the process thread's can't allocate; the rate's and period's prepare the engine.
extern (C)
{
    alias JackProcessCallback = int function(jack_nframes_t frames, void* arg) nothrow @nogc;
    alias JackBufferSizeCallback = int function(jack_nframes_t frames, void* arg) nothrow;
    alias JackSampleRateCallback = int function(jack_nframes_t rate, void* arg) nothrow;
    alias JackXRunCallback = int function(void* arg) nothrow @nogc;
    alias JackShutdownCallback = void function(void* arg) nothrow @nogc;
}

extern (C) nothrow @nogc:

struct jack_client_t;
struct jack_port_t;
alias jack_nframes_t = uint;

/// jack_options_t: how to open a client.
enum JackOptions : int
{
    nullOption = 0x00,
    noStartServer = 0x01, /// connect to a running server, never start one
}

/// jack_status_t: why opening failed (or how it went).
enum JackStatus : int
{
    failure = 0x01,
    serverFailed = 0x10, /// no server to connect to
    versionError = 0x400, /// the server speaks another protocol version
}

/// JackPortFlags.
enum JackPortFlags : c_ulong
{
    isInput = 0x1,
    isOutput = 0x2,
    isPhysical = 0x4,
}

/// jack_latency_callback_mode_t.
enum JackLatencyMode : int
{
    capture,
    playback,
}

struct jack_latency_range_t
{
    jack_nframes_t min;
    jack_nframes_t max;
}

enum defaultAudioType = "32 bit float mono audio"; /// JACK_DEFAULT_AUDIO_TYPE

jack_client_t* jack_client_open(const(char)* name, JackOptions options, JackStatus* status, ...);
int jack_client_close(jack_client_t* client);
int jack_activate(jack_client_t* client);
int jack_deactivate(jack_client_t* client);
const(char)* jack_get_client_name(jack_client_t* client);

int jack_set_process_callback(jack_client_t* client, JackProcessCallback callback, void* arg);
int jack_set_buffer_size_callback(jack_client_t* client, JackBufferSizeCallback callback,
    void* arg);
int jack_set_sample_rate_callback(jack_client_t* client, JackSampleRateCallback callback,
    void* arg);
int jack_set_xrun_callback(jack_client_t* client, JackXRunCallback callback, void* arg);
void jack_on_shutdown(jack_client_t* client, JackShutdownCallback callback, void* arg);

jack_nframes_t jack_get_sample_rate(jack_client_t* client);
jack_nframes_t jack_get_buffer_size(jack_client_t* client);

jack_port_t* jack_port_register(jack_client_t* client, const(char)* name, const(char)* type,
    c_ulong flags, c_ulong bufferSize);
void* jack_port_get_buffer(jack_port_t* port, jack_nframes_t frames);
const(char)* jack_port_name(const(jack_port_t)* port);
jack_port_t* jack_port_by_name(jack_client_t* client, const(char)* name);
void jack_port_get_latency_range(jack_port_t* port, JackLatencyMode mode,
    jack_latency_range_t* range);

const(char)** jack_get_ports(jack_client_t* client, const(char)* namePattern,
    const(char)* typePattern, c_ulong flags);
const(char)** jack_port_get_connections(const(jack_port_t)* port);
int jack_connect(jack_client_t* client, const(char)* source, const(char)* destination);
int jack_port_disconnect(jack_client_t* client, jack_port_t* port);
void jack_free(void* pointer);
