module namx.dsp.constants;

/// The knobs' ranges and defaults, as the C++ registry has them (src/dsp/Constants.h). The
/// pedal models' own knob maps sit beside each model; these are the knobs' travel.
struct ParameterRange
{
    double minimum;
    double maximum;
    double initial;
}

enum gain = ParameterRange(-20.0, 20.0, 0.0);

enum transposeSemitones = ParameterRange(-12.0, 12.0, 0.0);
enum transposeMix = ParameterRange(0.0, 100.0, 100.0); // 100 % = transposed only

// The OC-5's knobs, 50 % = 12:00 (the card's; Constants.h has none).
enum octaveDirect = ParameterRange(0.0, 100.0, 50.0);
enum octaveDown = ParameterRange(0.0, 100.0, 50.0); // −1 OCT
enum octaveUp = ParameterRange(0.0, 100.0, 0.0); // +1 OCT
enum octaveDown2 = ParameterRange(0.0, 100.0, 0.0); // −2 OCT in Vintage, Range in Poly

// The NS-2's spans: where it opens, and its Decay.
enum gateThreshold = ParameterRange(-74.11, -32.04, -70.0);
enum gateRelease = ParameterRange(24.6, 460.3, 100.0);

// The CS-3's spans: Sustain as the input level that reaches its ceiling (the default is
// Sustain 7:00), Attack as the gain's recovery.
enum compressorThreshold = ParameterRange(-52.83, -20.26, -20.26);
enum compressorRelease = ParameterRange(44.0, 458.0, 100.0);
enum compressorMakeup = ParameterRange(0.0, 24.0, 0.0);

enum chorusRate = ParameterRange(0.25, 5.934, 1.0); // the CE-5's Rate at 7:00 and 5:00
enum chorusDepth = ParameterRange(0.0, 100.0, 50.0);
enum chorusMix = ParameterRange(0.0, 100.0, 50.0);

enum flangerRate = ParameterRange(0.0553, 10.0, 0.3); // the BF-3's Rate at 7:00 and 5:00
enum flangerDepth = ParameterRange(0.0, 100.0, 50.0);
enum flangerFeedback = ParameterRange(0.0, 99.0, 0.0); // the BF-3's Res
enum flangerRange = ParameterRange(0.0, 100.0, 100.0); // the BF-3's Manual

enum phaserRate = ParameterRange(0.0, 10.0, 0.4); // 0 = Stop
enum phaserDepth = ParameterRange(0.0, 100.0, 50.0);
enum phaserFeedback = ParameterRange(0.0, 90.0, 0.0); // the PH-3's Res fully clockwise at 90

enum tremoloRate = ParameterRange(0.5, 15.0, 5.0);
enum tremoloDepth = ParameterRange(0.0, 100.0, 50.0);
enum tremoloWave = ParameterRange(0.0, 100.0, 50.0);

// The rotary's (the card's; Constants.h has none).
enum rotaryMix = ParameterRange(0.0, 100.0, 100.0); // 100 % = the speaker only
enum rotaryBalance = ParameterRange(0.0, 100.0, 50.0); // the drum ↔ the horn
enum rotaryWidth = ParameterRange(0.0, 100.0, 70.0); // the stereo microphones' spread

enum delayTime = ParameterRange(20.0, 3000.0, 250.0);
enum double delayRightTimeInitial = 375.0; // R Time: off Time, so stereo isn't mono
enum delayFeedback = ParameterRange(0.0, 90.0, 40.0);
enum delayMix = ParameterRange(0.0, 100.0, 30.0);
enum delayCross = ParameterRange(0.0, 100.0, 0.0); // 0 = two independent lines
enum delayLowCut = ParameterRange(20.0, 1000.0, 20.0); // 20 Hz = off
enum delayHighCut = ParameterRange(1000.0, 20_000.0, 20_000.0); // 20 kHz = off

enum reverbTime = ParameterRange(0.0, 100.0, 50.0); // preset key roomSize
enum reverbTone = ParameterRange(0.0, 100.0, 50.0); // preset key damping
enum reverbLevel = ParameterRange(0.0, 100.0, 30.0); // preset key mix

enum wahSensitivity = ParameterRange(0.0, 100.0, 70.0);
enum wahMix = ParameterRange(0.0, 100.0, 100.0);
enum wahPosition = ParameterRange(0.0, 100.0, 50.0); // the AW-3's Manual
enum wahDecay = ParameterRange(0.0, 100.0, 50.0); // the AW-3's Decay (key aw3Decay)

enum namInput = ParameterRange(-20.0, 20.0, 0.0);
enum namOutput = ParameterRange(-20.0, 20.0, 0.0);
enum irLevel = ParameterRange(-20.0, 20.0, 0.0);

enum drive = ParameterRange(0.0, 100.0, 25.0);
enum driveTone = ParameterRange(0.0, 100.0, 55.0);
enum driveLevel = ParameterRange(-20.0, 20.0, 6.0);

enum volumePosition = ParameterRange(0.0, 100.0, 100.0);
enum volumeMidpoint = ParameterRange(-40.0, 0.0, -12.0);

enum lowCut = ParameterRange(20.0, 500.0, 20.0); // the EQ's; 20 Hz = off
enum highCut = ParameterRange(2000.0, 20_000.0, 20_000.0); // 20 kHz = off

// Supported host rates; model/WAV metadata may allow a different range.
enum minimumSampleRateHz = 8000;
enum maximumSampleRateHz = 384_000;
