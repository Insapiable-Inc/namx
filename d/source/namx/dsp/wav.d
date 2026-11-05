module namx.dsp.wav;

import std.exception : enforce;
import std.math : isFinite;
import std.bitmanip : littleEndianToNative;

private enum pcmEncoding = 1;
private enum ieeeFloatEncoding = 3;
private enum extensibleEncoding = 0xfffe;
private enum maximumFileBytes = 256UL * 1024 * 1024;
private enum riffHeaderBytes = 12;
private enum chunkHeaderBytes = 8;
private enum basicFormatBytes = 16;
private enum extensibleFormatBytes = 40;

/// The sample rates a file may have.
enum minimumFileRateHz = 1000;
enum maximumFileRateHz = 768_000; /// ditto

struct MonoAudio
{
    uint sampleRate;
    float[] samples;
}
// File decoding is control-thread work. Errors never reach the audio callback.
MonoAudio readMono(string path) {
    import std.file : read, getSize;
    enforce(getSize(path) <= maximumFileBytes, "WAV exceeds 256 MiB");
    return parseMono(cast(const(ubyte)[]) read(path));
}
MonoAudio parseMono(const(ubyte)[] data) {
    uint u32(const(ubyte)[] b) {
        return littleEndianToNative!uint(b[0 .. 4]);
    }
    ushort u16(const(ubyte)[] b) {
        return littleEndianToNative!ushort(b[0 .. 2]);
    }
    enforce(data.length >= riffHeaderBytes && data[0 .. 4] == cast(const(ubyte)[]) "RIFF" &&
                data[8 .. 12] == cast(const(ubyte)[]) "WAVE",
            "Not a WAV file");
    const(ubyte)[] format, audio;
    bool haveAudio = false;
    size_t at = riffHeaderBytes;
    while (data.length - at >= chunkHeaderBytes) {
        const size = u32(data[at + 4 .. $]);
        const body = at + chunkHeaderBytes;
        enforce(size <= data.length - body, "Truncated WAV chunk");
        auto chunk = data[body .. body + size];
        if (!format.length && data[at .. at + 4] == cast(const(ubyte)[]) "fmt ") {
            format = chunk;
        }
        if (!haveAudio && data[at .. at + 4] == cast(const(ubyte)[]) "data") {
            audio = chunk;
            haveAudio = true;
        }
        const next = body + size + (size & 1);
        if (next > data.length) {
            break;
        }
        at = next;
    }
    enforce(format.length >= basicFormatBytes && haveAudio, "Missing WAV format or audio");
    auto code = u16(format);
    auto channels = u16(format[2 .. $]);
    auto alignment = u16(format[12 .. $]);
    auto bits = u16(format[14 .. $]);
    const rate = u32(format[4 .. $]);
    if (code == extensibleEncoding) {
        enforce(format.length >= extensibleFormatBytes, "Truncated extensible WAV format");
        code = u16(format[24 .. $]);
    }
    enforce(channels == 1, "Only mono impulse responses are supported");
    enforce((code == pcmEncoding && (bits == 16 || bits == 24 || bits == 32)) ||
                (code == ieeeFloatEncoding && (bits == 32 || bits == 64)),
            "Unsupported WAV encoding");
    enforce(alignment == bits / 8 && rate >= minimumFileRateHz && rate <= maximumFileRateHz,
            "Invalid WAV format");
    auto samples = new float[audio.length / alignment];
    enforce(samples.length > 0, "Empty WAV audio");
    foreach (i, ref sample; samples) {
        auto bytes = audio[i * alignment .. $];
        if (code == ieeeFloatEncoding) {
            if (bits == 32) {
                union Value
                {
                    uint bits;
                    float value;
                }
                Value v;
                v.bits = u32(bytes);
                sample = v.value;
            } else {
                union Value
                {
                    ulong bits;
                    double value;
                }
                Value v;
                v.bits = littleEndianToNative!ulong(bytes[0 .. 8]);
                sample = cast(float) v.value;
            }
        } else if (bits == 16) {
            sample = cast(short) u16(bytes) / 32768.0f;
        } else if (bits == 24) {
            sample = (cast(int)((cast(uint) u16(bytes) << 8) | (cast(uint) bytes[2] << 24)) >> 8) /
                     8388608.0f;
        } else {
            sample = cast(float)(cast(int) u32(bytes) / 2147483648.0);
        }
        enforce(isFinite(sample), "Nonfinite WAV sample");
    }
    return MonoAudio(rate, samples);
}
unittest {
    import std.exception : assertThrown;
    // Minimal signed 16-bit mono WAV: -1, 0, +0.5.
    ubyte[] data = cast(ubyte[]) "RIFF\0\0\0\0WAVEfmt ".dup;
    data ~= [ 16, 0, 0, 0, 1, 0, 1, 0, 128, 187, 0, 0, 0, 119, 1, 0, 2, 0, 16, 0 ];
    data ~= cast(ubyte[]) "data".dup;
    data ~= [ 6, 0, 0, 0, 0, 128, 0, 0, 0, 64 ];
    auto audio = parseMono(data);
    assert(audio.sampleRate == 48000 && audio.samples == [ -1.0f, 0, 0.5f ]);
    assertThrown(parseMono(data[0 .. $ - 1]));
    data[22] = 2;
    assertThrown(parseMono(data));
}
