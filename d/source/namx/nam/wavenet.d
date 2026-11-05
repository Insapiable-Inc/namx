/// NAM's WaveNet: stacks ("layer arrays") of dilated convolutions, each layer adding its
/// activation to a head accumulator and its 1×1 mix back to its input (the residual).
///
/// It reads A1 configs (one kernel size and activation per stack, `head_size`/`head_bias`) and the
/// A2 shape TONE3000 trains (per-layer `kernel_sizes` and activation objects, a `head` object with
/// its own kernel). A2's other options — FiLM, gating, groups, a bottleneck, head 1×1s,
/// `condition_dsp`, a post-stack head, slimmable stacks — are refused with a message: no model
/// in use needs them yet.
///
/// Per stack and layer (C channels, the condition c is the model's input):
///
///     z    = act( conv_K,d(x) + mixin · c )          conv's bias included
///     head += z
///     next = x + (W1 · z + b1)
///
/// then the stack's head convolution turns its accumulator into the next stack's (or the
/// model's output, times head_scale — the weights' last value, not the config's).
module namx.nam.wavenet;

import namx.nam.activation : Activation, ActivationKind, activate;
import namx.nam.file : NamError, NamFile, number;
import namx.nam.layers : Convolution, Dense, Weights, accumulateAs, applyAs, compiledWidths,
    frameAs, load, weights;
import namx.nam.model : Architecture, Model;
import std.exception : enforce;
import std.json : JSONType, JSONValue;
import std.meta : AliasSeq;

@Architecture("WaveNet")
final class WaveNet : Model
{
    @weights private Stack[] stacks;
    @weights private float headScale = 1;

    private float[] condition; // the input, as every layer's condition

    static Model create(ref const NamFile file) {
        auto model = new WaveNet;
        model.build(file.config);
        auto source = Weights(file.weights);
        load(model, source);
        source.expectEnd();
        return model;
    }

    private void build(JSONValue config) {
        enforce!NamError(config.type == JSONType.object, "A WaveNet config is an object");
        if (auto channels = "in_channels" in config) {
            enforce!NamError(number(*channels) == 1, "Only mono WaveNets are supported");
        }
        refuse(config, "condition_dsp", "a condition DSP");
        refuse(config, "head", "a post-stack head");
        foreach (i, array; config["layers"].arrayNoRef) {
            auto stack = Stack(StackConfig.parse(array));
            if (i == 0) {
                enforce!NamError(stack.config.inputSize == 1, "The first stack takes the input");
            } else {
                const previous = stacks[i - 1].config;
                enforce!NamError(stack.config.inputSize == previous.channels &&
                                 previous.headSize == stack.config.channels,
                                 "A stack's sizes don't follow from the one before");
            }
            stacks ~= stack;
        }
        enforce!NamError(stacks.length > 0, "A WaveNet has at least one stack");
        enforce!NamError(stacks[$ - 1].config.headSize == 1, "Only mono WaveNets are supported");
    }

    override size_t prewarmSamples() const {
        size_t total = 1;
        foreach (ref stack; stacks) {
            total += stack.receptiveField;
        }
        return total;
    }

    protected override void allocate(size_t maximumFrames) {
        condition = new float[maximumFrames];
        foreach (ref stack; stacks) {
            stack.prepare(maximumFrames);
        }
    }

    override void process(const(float)[] input, float[] output) @safe nothrow @nogc {
        const count = input.length;
        condition[0 .. count] = input[];
        const(float)[] layerInput = condition[0 .. count];
        const(float)[] headInput = null;
        foreach (ref stack; stacks) {
            stack.process(layerInput, condition[0 .. count], headInput, count);
            layerInput = stack.layerOutput(count);
            headInput = stack.headOutput(count);
        }
        output[] = headScale * headInput[];
    }
}

/// One layer array's config.
private struct StackConfig
{
    size_t inputSize;
    size_t channels;
    size_t headSize;
    bool headBias;
    size_t headKernel = 1;
    size_t headDilation = 1;
    size_t[] kernels; // per layer
    size_t[] dilations; // per layer
    Activation[] activations; // per layer

    static StackConfig parse(JSONValue json) @safe {
        StackConfig config;
        config.inputSize = count(json, "input_size");
        config.channels = count(json, "channels");
        enforce!NamError(count(json, "condition_size") == 1, "Only the input as the condition");
        if (auto bottleneck = "bottleneck" in json) {
            enforce!NamError(number(*bottleneck) == config.channels, "A bottleneck isn't supported");
        }
        foreach (key; ["groups_input", "groups_input_mixin"]) {
            if (auto groups = key in json) {
                enforce!NamError(number(*groups) == 1, "Grouped convolutions aren't supported");
            }
        }
        if (auto layer1x1 = "layer1x1" in json) {
            enforce!NamError((*layer1x1)["active"].type == JSONType.true_ &&
                             number((*layer1x1)["groups"]) == 1,
                             "Only an active, ungrouped layer 1×1 is supported");
        }
        refuseActive(json, "head1x1", "a head 1×1");
        foreach (film; ["conv_pre_film", "conv_post_film", "input_mixin_pre_film",
                        "input_mixin_post_film", "activation_pre_film", "activation_post_film",
                        "layer1x1_post_film", "head1x1_post_film"]) {
            refuseActive(json, film, "FiLM");
        }
        refuse(json, "slimmable", "a slimmable stack");
        if (auto gated = "gated" in json) {
            enforce!NamError(gated.type != JSONType.true_, "Gating isn't supported");
        }
        if (auto gating = "gating_mode" in json) {
            foreach (mode; listOf(*gating)) {
                enforce!NamError(mode.type == JSONType.null_ || mode.str == "none",
                                 "Gating isn't supported");
            }
        }

        foreach (dilation; json["dilations"].arrayNoRef) {
            config.dilations ~= cast(size_t) number(dilation);
        }
        const layers = config.dilations.length;
        enforce!NamError(layers > 0, "A stack has at least one layer");
        if (auto sizes = "kernel_sizes" in json) {
            foreach (size; sizes.arrayNoRef) {
                config.kernels ~= cast(size_t) number(size);
            }
        } else {
            config.kernels = new size_t[layers];
            config.kernels[] = count(json, "kernel_size");
        }
        enforce!NamError(config.kernels.length == layers, "One kernel size per layer");
        const activation = json["activation"];
        if (activation.type == JSONType.array) {
            foreach (one; activation.arrayNoRef) {
                config.activations ~= Activation.parse(one);
            }
        } else {
            config.activations = new Activation[layers];
            config.activations[] = Activation.parse(activation);
        }
        enforce!NamError(config.activations.length == layers, "One activation per layer");

        if (auto head = "head" in json) {
            config.headSize = count(*head, "out_channels");
            config.headKernel = count(*head, "kernel_size");
            config.headBias = (*head)["bias"].type == JSONType.true_;
            if (auto dilation = "head_dilation" in *head) {
                config.headDilation = cast(size_t) number(*dilation);
            }
        } else {
            config.headSize = count(json, "head_size");
            config.headBias = json["head_bias"].type == JSONType.true_;
        }
        enforce!NamError(config.headKernel >= 1 && config.headDilation >= 1, "Invalid head");
        return config;
    }
}

/// A stack of layers: the input rechanneled to C, each layer's output into the next, every
/// layer's activation summed into the head accumulator, which its head convolution turns into
/// the stack's head output.
private struct Stack
{
    StackConfig config;
    @weights Dense rechannel;
    @weights Layer[] layers;
    @weights Convolution head;

    private float[] x; // the current layer's input, C × frames
    private float[] next; // its output
    private float[] accumulator; // the head accumulator, C × frames
    private float[] headFrames; // the head's output, head size × frames

    this(StackConfig stackConfig) {
        config = stackConfig;
        rechannel = Dense(config.inputSize, config.channels, false);
        foreach (i, dilation; config.dilations) {
            layers ~= Layer(config.channels, config.kernels[i], dilation, config.activations[i]);
        }
        head = Convolution(config.channels, config.headSize, config.headKernel,
                           config.headDilation, config.headBias);
    }

    size_t receptiveField() const @safe pure nothrow @nogc {
        size_t total = head.receptiveField;
        foreach (ref layer; layers) {
            total += layer.conv.receptiveField;
        }
        return total;
    }

    void prepare(size_t maximumFrames) {
        const frames = config.channels * maximumFrames;
        x = new float[frames];
        next = new float[frames];
        accumulator = new float[frames];
        headFrames = new float[config.headSize * maximumFrames];
        foreach (ref layer; layers) {
            layer.prepare(maximumFrames);
        }
        head.prepare(maximumFrames);
    }

    /// One block: `input` (inputSize × count) through the stack; `headInput` is the stack
    /// before's head output (null for the first), the start of the accumulator.
    void process(const(float)[] input, const(float)[] condition, const(float)[] headInput,
        size_t count) @safe nothrow @nogc {
        const c = config.channels;
        foreach (t; 0 .. count) {
            rechannel.apply(input[t * config.inputSize .. (t + 1) * config.inputSize],
                            x[t * c .. (t + 1) * c]);
        }
        if (headInput is null) {
            accumulator[0 .. c * count] = 0;
        } else {
            accumulator[0 .. c * count] = headInput[];
        }
        foreach (ref layer; layers) {
            layer.process(x[0 .. c * count], condition, accumulator[0 .. c * count],
                          next[0 .. c * count]);
            auto swapped = x;
            x = next;
            next = swapped;
        }
        head.process(accumulator[0 .. c * count], headFrames[0 .. config.headSize * count]);
    }

    const(float)[] layerOutput(size_t count) const @safe pure nothrow @nogc {
        return x[0 .. config.channels * count];
    }

    const(float)[] headOutput(size_t count) const @safe pure nothrow @nogc {
        return headFrames[0 .. config.headSize * count];
    }
}

/// One layer: its dilated convolution, the condition mixed in, the activation, the 1×1 back.
private struct Layer
{
    @weights Convolution conv;
    @weights Dense inputMixin; // condition → C, no bias
    @weights Dense layer1x1; // C → C, with bias
    Activation activation;

    private float[] scratch; // z, for a channel count sized at run time

    this(size_t channels, size_t kernel, size_t dilation, Activation layerActivation) {
        conv = Convolution(channels, channels, kernel, dilation, true);
        inputMixin = Dense(1, channels, false);
        layer1x1 = Dense(channels, channels, true);
        activation = layerActivation;
    }

    void prepare(size_t maximumFrames) {
        scratch = new float[conv.outputs];
        conv.prepare(maximumFrames);
    }

    /// `next` = x + W1·z + b1 and `accumulator` += z, z = act(conv(x) + mixin · condition).
    void process(const(float)[] x, const(float)[] condition, float[] accumulator, float[] next)
        @safe nothrow @nogc {
        switch (conv.outputs) {
            static foreach (C; compiledWidths) {
                case C:
                    return run!C(x, condition, accumulator, next);
            }
            default:
                return run!0(x, condition, accumulator, next);
        }
    }

    private void run(size_t C)(const(float)[] x, const(float)[] condition, float[] accumulator,
        float[] next) @safe nothrow @nogc {
        final switch (activation.kind) {
            static foreach (kind; __traits(allMembers, ActivationKind)) {
                case __traits(getMember, ActivationKind, kind):
                    return fused!(C, __traits(getMember, ActivationKind, kind))(x, condition,
                                                                               accumulator, next);
            }
        }
    }

    /// The layer one frame at a time, z kept local: `C` channels (0: sized at run time) and the
    /// activation `A` known at compile time, so the loops unroll, vectorize and inline it.
    private void fused(size_t C, ActivationKind A)(const(float)[] x, const(float)[] condition,
        float[] accumulator, float[] next) @safe nothrow @nogc {
        static if (C) {
            enum c = C;
            float[C] local = void;
            float[] z = local[];
        } else {
            const c = conv.outputs;
            float[] z = scratch;
        }
        conv.write(x);
        foreach (t; 0 .. condition.length) {
            conv.frameAs!(C, C)(t, z);
            inputMixin.accumulateAs!(C, 1)(condition[t .. t + 1], z);
            foreach (ref value; z) {
                value = activate!A(activation, value);
            }
            auto output = next[t * c .. (t + 1) * c];
            layer1x1.applyAs!(C, C)(z, output);
            foreach (o; 0 .. c) {
                accumulator[t * c + o] += z[o];
                output[o] += x[t * c + o];
            }
        }
        conv.advance(condition.length);
    }
}

private size_t count(JSONValue json, string key) @safe {
    enforce!NamError((key in json) !is null, "The config has no " ~ key);
    const value = number(json[key]);
    enforce!NamError(value >= 0 && value == cast(size_t) value, "Not a count: " ~ key);
    return cast(size_t) value;
}

/// A config key that must be absent (or null) until the feature is ported.
private void refuse(JSONValue json, string key, string feature) @safe {
    if (auto value = key in json) {
        enforce!NamError(value.type == JSONType.null_, feature ~ " isn't supported");
    }
}

/// A config key that may be present, but inactive (`false`, null, or `"active": false`).
private void refuseActive(JSONValue json, string key, string feature) @safe {
    if (auto value = key in json) {
        const active = value.type == JSONType.true_ ||
                       (value.type == JSONType.object &&
                        ("active" !in *value || (*value)["active"].type == JSONType.true_));
        enforce!NamError(!active, feature ~ " isn't supported");
    }
}

/// A broadcast value or a per-layer list, as a list.
private JSONValue[] listOf(JSONValue json) @safe {
    return json.type == JSONType.array ? json.arrayNoRef : [json];
}
