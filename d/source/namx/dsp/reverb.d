module namx.dsp.reverb;

import namx.dsp.constants : minimumSampleRateHz, maximumSampleRateHz;
import ranges = namx.dsp.constants;
import namx.dsp.core : DelayLine, Routing;
import namx.dsp.tanks;
import namx.interop.effects : StretchShifter;
import std.math : exp, pow, PI, isFinite;
import std.algorithm : clamp;

private enum maximumPreDelayMs = 2000.0f;
private enum minimumDecaySeconds = 0.2f;
private enum decayRangeRatio = 50.0f; // Logarithmic control: 0.2 to 10 seconds.
private enum maximumShimmerFeedback = 0.45f;
// Equal-energy calibration for the three tanks at the reference decay time.
private enum plateOutputTrim = 0.616f;
private enum hallOutputTrim = 2.21f;
private enum roomOutputTrim = 1.148f;
enum ReverbType
{
    plate,
    hall,
    room
}

struct ReverbParameters
{
    bool enabled = false;
    ReverbType type = ReverbType.plate;
    float decayPercent = cast(float) ranges.reverb_room.initial;
    float dampingPercent = cast(float) ranges.reverb_damping.initial;
    float widthPercent = cast(float) ranges.reverb_width.initial;
    float mixPercent = cast(float) ranges.reverb_mix.initial;
    float preDelayMs = cast(float) ranges.reverb_pre_delay.initial;
    float lowCutHz = cast(float) ranges.low_cut.initial;
    float highCutHz = cast(float) ranges.high_cut.initial;
    float shimmerPercent = 0;
}

struct Reverb
{
    @disable this(this);
    private Plate plate;
    private Fdn hall;
    private Fdn room;
    private DelayLine[2] pre;
    private StretchShifter shifter;
    private float[2] highPassInput = 0;
    private float[2] highPassOutput = 0;
    private float[2] lowPassState = 0;
    private float rate = 0;
    private float shimmerFeedback = 0;
    private bool shimmerOn = false;
    private bool rightFed = true;
    private ReverbType active = ReverbType.plate;

    void prepare(double sampleRate) {
        assert(isFinite(sampleRate) && sampleRate >= minimumSampleRateHz &&
               sampleRate <= maximumSampleRateHz);
        rate = cast(float) sampleRate;
        shifter.prepare(sampleRate);
        foreach (ref line; pre) {
            line = DelayLine(new float[cast(size_t)(sampleRate * maximumPreDelayMs / 1000.0) + 2]);
        }
        plate.prepare(sampleRate);
        hall.prepare(sampleRate, RoomShape.hall);
        room.prepare(sampleRate, RoomShape.room);
        reset();
    }

    void dispose() nothrow @nogc {
        shifter.dispose();
    }

    void reset() nothrow @nogc {
        plate.reset();
        hall.reset();
        room.reset();
        foreach (ref line; pre) {
            line.clear();
        }
        highPassInput[] = 0;
        highPassOutput[] = 0;
        lowPassState[] = 0;
        shifter.reset();
        shimmerFeedback = 0;
        rightFed = true;
    }

    void process(float[] left, float[] right, Routing routing, ReverbParameters parameters) nothrow
        @nogc {
        assert(left.length == right.length && rate > 0);
        if (!parameters.enabled) {
            return;
        }
        if (routing == Routing.stereo && !rightFed) {
            pre[1].copyFrom(pre[0]);
        }
        rightFed = routing != Routing.mono;
        if (active != parameters.type) {
            active = parameters.type;
            plate.reset();
            hall.reset();
            room.reset();
        }
        const decay = minimumDecaySeconds *
                      pow(decayRangeRatio, clamp(parameters.decayPercent, 0.0f, 100.0f) / 100);
        final switch (parameters.type) {
            case ReverbType.plate:
                plate.configure(decay, parameters.dampingPercent / 100);
                break;
            case ReverbType.hall:
                hall.configure(decay, parameters.dampingPercent / 100);
                break;
            case ReverbType.room:
                room.configure(decay, parameters.dampingPercent / 100);
                break;
        }
        const width = parameters.widthPercent / 100;
        const mix = parameters.mixPercent / 100;
        const highPassCoefficient =
            exp(-2.0f * cast(float) PI * clamp(parameters.lowCutHz, 20.0f, 2000.0f) / rate);
        const lowPassCoefficient =
            1 -
            exp(-2.0f * cast(float) PI * clamp(parameters.highCutHz, 500.0f, 0.45f * rate) / rate);
        const delay =
            cast(size_t)(clamp(parameters.preDelayMs, 0.0f, maximumPreDelayMs) * rate / 1000);
        const shimmer =
            clamp(parameters.shimmerPercent, 0.0f, 100.0f) / 100 * maximumShimmerFeedback;
        if (shimmer > 0 && !shimmerOn) {
            shifter.reset();
            shimmerFeedback = 0;
        }
        shimmerOn = shimmer > 0;
        foreach (i; 0 .. left.length) {
            float[2] dry = [ left[i], routing == Routing.stereo ? right[i] : left[i] ];
            pre[0].push(dry[0]);
            float tankInputLeft = pre[0].at(delay) + shimmer * shimmerFeedback;
            float tankInputRight = tankInputLeft;
            if (routing == Routing.stereo) {
                pre[1].push(dry[1]);
                tankInputRight = pre[1].at(delay) + shimmer * shimmerFeedback;
            }
            TankOutput wet;
            float trim = 1;
            final switch (parameters.type) {
                case ReverbType.plate:
                    wet = plate.process(tankInputLeft, tankInputRight);
                    trim = plateOutputTrim;
                    break;
                case ReverbType.hall:
                    wet = hall.process(tankInputLeft, tankInputRight);
                    trim = hallOutputTrim;
                    break;
                case ReverbType.room:
                    wet = room.process(tankInputLeft, tankInputRight);
                    trim = roomOutputTrim;
                    break;
            }
            float[2] wetChannels = [ wet.left * trim, wet.right * trim ];
            foreach (channel; 0 .. 2) {
                const high = highPassCoefficient * (highPassOutput[channel] + wetChannels[channel] -
                                                    highPassInput[channel]);
                highPassInput[channel] = wetChannels[channel];
                highPassOutput[channel] = high;
                lowPassState[channel] += lowPassCoefficient * (high - lowPassState[channel]);
                wetChannels[channel] = lowPassState[channel];
            }
            if (shimmer > 0) {
                shimmerFeedback = shifter.process(0.5f * (wetChannels[0] + wetChannels[1]));
            }
            if (routing == Routing.mono) {
                left[i] = dry[0] * (1 - mix) + 0.5f * (wetChannels[0] + wetChannels[1]) * mix;
            } else {
                left[i] = dry[0] * (1 - mix) + (wetChannels[0] * (width * 0.5f + 0.5f) +
                                                wetChannels[1] * (1 - width) * 0.5f) *
                                                   mix;
            }
            right[i] = routing == Routing.mono
                           ? left[i]
                           : dry[1] * (1 - mix) + (wetChannels[1] * (width * 0.5f + 0.5f) +
                                                   wetChannels[0] * (1 - width) * 0.5f) *
                                                      mix;
        }
    }
}
