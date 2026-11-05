/// Fitted numbers kept as data: JSON files under d/data, read while compiling into the types
/// that describe them (`load`), field by field. A pedal model's module keeps the types, what each
/// field means and where the numbers come from; the file keeps the numbers.
///
/// Build with `-Jd/data` (the string-import path).
module namx.dsp.data;

import std.json : JSONType, JSONValue, parseJSON;
import std.traits : FieldNameTuple, Unqual, isDynamicArray, isFloatingPoint, isIntegral,
    isSomeString, isStaticArray;

/// `T` from `file` (under d/data). Call it in a `static immutable` initializer: it runs while
/// compiling.
T load(T, string file)() @safe {
    return fromJson!T(parseJSON(import(file)));
}

/// `T` from `json`:
///
/// - a struct from an object, by its fields' names: a field the object lacks keeps its default,
///   a key no field has (a `"comment"`) is ignored;
/// - an enum from its member's name;
/// - an array from an array (a static one may be given fewer elements: the rest keep their
///   default);
/// - numbers, booleans and strings as they are.
///
/// `base` is what a struct's missing fields and an array's missing elements keep (their
/// defaults, unless given).
T fromJson(T)(JSONValue json) @safe {
    return fromJson!T(json, T.init);
}

/// ditto
T fromJson(T)(JSONValue json, T base) @safe {
    alias U = Unqual!T;
    static if (is(U == enum)) {
        static foreach (member; __traits(allMembers, U)) {
            if (json.str == member) {
                return __traits(getMember, U, member);
            }
        }
        throw new Exception("No " ~ U.stringof ~ " named " ~ json.str);
    } else static if (is(U == bool)) {
        return json.type == JSONType.true_;
    } else static if (isFloatingPoint!U) {
        final switch (json.type) {
            case JSONType.float_:
                return cast(U) json.floating;
            case JSONType.integer:
                return cast(U) json.integer;
            case JSONType.uinteger:
                return cast(U) json.uinteger;
            case JSONType.null_, JSONType.string, JSONType.array, JSONType.object,
                 JSONType.true_, JSONType.false_:
                throw new Exception("Not a number: " ~ json.toString);
        }
    } else static if (isIntegral!U) {
        return cast(U)(json.type == JSONType.uinteger ? json.uinteger : json.integer);
    } else static if (isSomeString!U) {
        return json.str;
    } else static if (isStaticArray!U) {
        U result = base;
        if (json.arrayNoRef.length > result.length) {
            throw new Exception("Too many elements for " ~ U.stringof);
        }
        foreach (i, element; json.arrayNoRef) {
            result[i] = fromJson!(typeof(result[0]))(element, result[i]);
        }
        return result;
    } else static if (isDynamicArray!U) {
        alias Element = Unqual!(typeof(U.init[0]));
        Element[] result;
        foreach (element; json.arrayNoRef) {
            result ~= fromJson!Element(element);
        }
        static if (is(Element[] : T)) {
            return result;
        } else {
            return result.idup; // CTFE can't cast it to immutable; a copy can be
        }
    } else static if (is(U == struct)) {
        U result = base;
        static foreach (name; FieldNameTuple!U) {
            if (auto value = name in json.objectNoRef) {
                __traits(getMember, result, name) = fromJson!(typeof(__traits(getMember, result,
                    name)))(*value, __traits(getMember, result, name));
            }
        }
        return result;
    } else {
        static assert(false, "No JSON reading for " ~ T.stringof);
    }
}

unittest {
    enum Kind
    {
        none,
        lowPass,
    }

    struct Section
    {
        Kind kind;
        float hz = 0;
        float q = 0.707f;
    }

    struct Voicing
    {
        float[3] levels = 1;
        immutable(Section)[] sections;
        size_t count;
        bool on;
    }

    static immutable Voicing voicing = fromJson!Voicing(parseJSON(`{
        "comment": "ignored",
        "levels": [0.25, 2],
        "sections": [{"kind": "lowPass", "hz": 2780}],
        "count": 3,
        "on": true
    }`));
    static assert(voicing.levels == [0.25f, 2, 1] && voicing.count == 3 && voicing.on);
    static assert(voicing.sections == [Section(Kind.lowPass, 2780, 0.707f)]);
}
