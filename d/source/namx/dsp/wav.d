/// Mono WAV files (the cabinet's impulse responses): 16-, 24- or 32-bit PCM, 32- or 64-bit
/// float, in a plain or an extensible format chunk. Strict, as the C++ WavReader: every length
/// is checked before it's read, and a malformed or unsupported file is an error with a message.
/// Reading is control-thread work; nothing here runs on the audio thread.
module namx.dsp.wav;

import std.bitmanip : littleEndianToNative;
import std.exception : enforce;
import std.math : isFinite;

/// The sample rates a file may have.
enum minimumFileRateHz = 1000;
enum maximumFileRateHz = 768_000; /// ditto

/// Larger files are refused.
private enum maximumFileBytes = 256UL * 1024 * 1024;

private enum pcmEncoding = 1;
private enum floatEncoding = 3;
private enum extensibleEncoding = 0xfffe; // the real encoding further into the chunk

private enum riffHeaderBytes = 12;
private enum chunkHeaderBytes = 8;
private enum basicFormatBytes = 16;
private enum extensibleFormatBytes = 40;

/// A file's samples and their rate.
struct MonoAudio
{
    uint sampleRate;
    float[] samples;
}

/// The mono WAV `path`.
///
/// Throws: on a file that can't be read, is over 256 MiB, or isn't a supported mono WAV.
MonoAudio readMono(string path) {
    import std.file : read;

    const data = cast(const(ubyte)[]) read(path, maximumFileBytes + 1);
    enforce(data.length <= maximumFileBytes, "WAV exceeds 256 MiB");
    return parseMono(data);
}

/// A mono WAV file's bytes, decoded.
///
/// Throws: on anything malformed or unsupported. A trailing partial frame is ignored (as the
/// C++ reader does).
MonoAudio parseMono(const(ubyte)[] data) {
    enforce(data.length >= riffHeaderBytes && data[0 .. 4] == "RIFF" && data[8 .. 12] == "WAVE",
            "Not a WAV file");
    const(ubyte)[] format;
    const(ubyte)[] audio;
    bool haveAudio = false;
    size_t at = riffHeaderBytes;
    while (data.length - at >= chunkHeaderBytes) {
        const id = data[at .. at + 4];
        const size = u32(data[at + 4 .. $]);
        const body = at + chunkHeaderBytes;
        enforce(size <= data.length - body, "Truncated WAV chunk");
        const chunk = data[body .. body + size];
        if (!format.length && id == "fmt ") {
            format = chunk;
        }
        if (!haveAudio && id == "data") {
            audio = chunk;
            haveAudio = true;
        }
        const next = body + size + (size & 1); // chunks are padded to even lengths
        if (next > data.length) {
            break;
        }
        at = next;
    }
    enforce(format.length >= basicFormatBytes && haveAudio, "Missing WAV format or audio");

    ushort encoding = u16(format);
    const channels = u16(format[2 .. $]);
    const rate = u32(format[4 .. $]);
    const alignment = u16(format[12 .. $]);
    const bits = u16(format[14 .. $]);
    if (encoding == extensibleEncoding) {
        enforce(format.length >= extensibleFormatBytes, "Truncated extensible WAV format");
        encoding = u16(format[24 .. $]);
    }
    enforce(channels == 1, "Only mono impulse responses are supported");
    enforce((encoding == pcmEncoding && (bits == 16 || bits == 24 || bits == 32)) ||
                (encoding == floatEncoding && (bits == 32 || bits == 64)),
            "Unsupported WAV encoding");
    enforce(alignment == bits / 8 && rate >= minimumFileRateHz && rate <= maximumFileRateHz,
            "Invalid WAV format");

    auto samples = new float[audio.length / alignment];
    enforce(samples.length > 0, "Empty WAV audio");
    foreach (i, ref sample; samples) {
        sample = decode(audio[i * alignment .. (i + 1) * alignment], encoding == floatEncoding);
        enforce(isFinite(sample), "Nonfinite WAV sample");
    }
    return MonoAudio(rate, samples);
}

/// One sample's bytes (little-endian, as many as its bits), scaled to ±1 for PCM.
private float decode(const(ubyte)[] bytes, bool floating) @safe pure nothrow @nogc {
    if (floating) {
        return bytes.length == 4 ? littleEndianToNative!float(bytes[0 .. 4])
                                 : cast(float) littleEndianToNative!double(bytes[0 .. 8]);
    }
    switch (bytes.length) {
        case 2:
            return littleEndianToNative!short(bytes[0 .. 2]) / 32768.0f;
        case 3:
            // The three bytes at the top of an int, shifted back down: the sign extends.
            const top = (cast(uint) bytes[0] << 8) | (cast(uint) bytes[1] << 16) |
                        (cast(uint) bytes[2] << 24);
            return (cast(int) top >> 8) / 8388608.0f;
        default:
            // Divided in double, rounded once (a float has too few bits for every int).
            return cast(float)(littleEndianToNative!int(bytes[0 .. 4]) / 2147483648.0);
    }
}

private ushort u16(const(ubyte)[] bytes) @safe pure nothrow @nogc {
    return littleEndianToNative!ushort(bytes[0 .. 2]);
}

private uint u32(const(ubyte)[] bytes) @safe pure nothrow @nogc {
    return littleEndianToNative!uint(bytes[0 .. 4]);
}

version (unittest) {
    /// A mono WAV at 48 kHz: `encoding` (`bits` per sample), `audio` its data chunk;
    /// `extensible` wraps the encoding in an extensible format chunk.
    private ubyte[] wav(ushort encoding, ushort bits, const(ubyte)[] audio,
                        bool extensible = false) @safe pure nothrow {
        import std.bitmanip : nativeToLittleEndian;

        ubyte[] format;
        format ~= nativeToLittleEndian(cast(ushort)(extensible ? extensibleEncoding : encoding));
        format ~= nativeToLittleEndian(cast(ushort) 1);
        format ~= nativeToLittleEndian(48_000u);
        format ~= nativeToLittleEndian(48_000u * bits / 8);
        format ~= nativeToLittleEndian(cast(ushort)(bits / 8));
        format ~= nativeToLittleEndian(bits);
        if (extensible) {
            format ~= nativeToLittleEndian(cast(ushort) 22);
            format ~= nativeToLittleEndian(bits);
            format ~= nativeToLittleEndian(4u); // the channel mask
            format ~= nativeToLittleEndian(encoding); // the subformat GUID's first two bytes …
            format ~= new ubyte[14]; // … and the rest
        }
        ubyte[] data = cast(ubyte[]) "RIFF".dup;
        data ~= nativeToLittleEndian(cast(uint)(4 + 8 + format.length + 8 + audio.length));
        data ~= cast(const(ubyte)[]) "WAVEfmt ";
        data ~= nativeToLittleEndian(cast(uint) format.length);
        data ~= format;
        data ~= cast(const(ubyte)[]) "data";
        data ~= nativeToLittleEndian(cast(uint) audio.length);
        data ~= audio;
        return data;
    }
}

unittest {
    import std.exception : assertThrown;

    // Each encoding: −1 (or near it), 0, +0.5.
    auto pcm16 = parseMono(wav(pcmEncoding, 16, [0, 128, 0, 0, 0, 64]));
    assert(pcm16.sampleRate == 48_000 && pcm16.samples == [-1.0f, 0, 0.5f]);
    const ubyte[] pcm24 = [0, 0, 128, 0, 0, 0, 0, 0, 64];
    assert(parseMono(wav(pcmEncoding, 24, pcm24)).samples == [-1.0f, 0, 0.5f]);
    const ubyte[] pcm32 = [0, 0, 0, 128, 0, 0, 0, 0, 0, 0, 0, 64];
    assert(parseMono(wav(pcmEncoding, 32, pcm32)).samples == [-1.0f, 0, 0.5f]);
    assert(parseMono(wav(pcmEncoding, 32, pcm32, true)).samples == [-1.0f, 0, 0.5f]);
    const ubyte[] float32 = [0, 0, 128, 191, 0, 0, 0, 0, 0, 0, 0, 63];
    assert(parseMono(wav(floatEncoding, 32, float32)).samples == [-1.0f, 0, 0.5f]);
    const ubyte[24] float64 = [0, 0, 0, 0, 0, 0, 240, 191, 0, 0, 0, 0, 0, 0, 0, 0,
                               0, 0, 0, 0, 0, 0, 224, 63];
    assert(parseMono(wav(floatEncoding, 64, float64[])).samples == [-1.0f, 0, 0.5f]);
    // A trailing partial frame is ignored.
    assert(parseMono(wav(pcmEncoding, 16, [0, 128, 0, 0, 0, 64, 7])).samples.length == 3);

    // Malformed or unsupported: truncated, stereo, 8-bit, an infinite float, empty.
    auto data = wav(pcmEncoding, 16, [0, 128, 0, 0, 0, 64]);
    assertThrown(parseMono(data[0 .. $ - 1]));
    data[22] = 2; // two channels
    assertThrown(parseMono(data));
    assertThrown(parseMono(wav(pcmEncoding, 8, [0, 128])));
    assertThrown(parseMono(wav(floatEncoding, 32, [0, 0, 128, 127])));
    assertThrown(parseMono(wav(pcmEncoding, 16, [])));
}
