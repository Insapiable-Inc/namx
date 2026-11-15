/// The C library's transcendental functions, in float and double as the C++ calls them
/// (`std::exp(float)` is `expf`): glibc's are several times faster than Phobos' (14× for `pow`)
/// and round as the C++ app does, so the parity cases can match it exactly. The exactly rounded
/// operations (abs, floor, sqrt, isFinite …) stay std.math's.
///
/// They are `pure` here though C's may set `errno`: nothing reads it. At compile time, where C
/// can't run, Phobos computes them.
module namx.dsp.math;

static import std.math;

private extern (C) pure nothrow @nogc @trusted
{
    pragma(mangle, "expf") float cExp(float);
    pragma(mangle, "exp") double cExp(double);
    pragma(mangle, "expm1f") float cExpm1(float);
    pragma(mangle, "expm1") double cExpm1(double);
    pragma(mangle, "exp2f") float cExp2(float);
    pragma(mangle, "exp2") double cExp2(double);
    pragma(mangle, "logf") float cLog(float);
    pragma(mangle, "log") double cLog(double);
    pragma(mangle, "log1pf") float cLog1p(float);
    pragma(mangle, "log1p") double cLog1p(double);
    pragma(mangle, "log2f") float cLog2(float);
    pragma(mangle, "log2") double cLog2(double);
    pragma(mangle, "log10f") float cLog10(float);
    pragma(mangle, "log10") double cLog10(double);
    pragma(mangle, "powf") float cPow(float, float);
    pragma(mangle, "pow") double cPow(double, double);
    pragma(mangle, "sinf") float cSin(float);
    pragma(mangle, "sin") double cSin(double);
    pragma(mangle, "cosf") float cCos(float);
    pragma(mangle, "cos") double cCos(double);
    pragma(mangle, "tanf") float cTan(float);
    pragma(mangle, "tan") double cTan(double);
    pragma(mangle, "atan2f") float cAtan2(float, float);
    pragma(mangle, "atan2") double cAtan2(double, double);
    pragma(mangle, "hypot") double cHypot(double, double);
}

/// π as the C++ has it (`std::numbers::pi`), and in float for the designs done in float.
enum double pi = std.math.PI;
enum float floatPi = std.math.PI; /// ditto

private enum isFloating(T) = is(T == float) || is(T == double);

/// The function, in float or double.
T exp(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.exp(x) : cExp(x);
T expm1(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.expm1(x) : cExpm1(x); /// ditto
T exp2(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.exp2(x) : cExp2(x); /// ditto
T log(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.log(x) : cLog(x); /// ditto
T log1p(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.log1p(x) : cLog1p(x); /// ditto
T log2(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.log2(x) : cLog2(x); /// ditto
T log10(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.log10(x) : cLog10(x); /// ditto
T sin(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.sin(x) : cSin(x); /// ditto
T cos(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.cos(x) : cCos(x); /// ditto
T tan(T)(const T x) if (isFloating!T) => __ctfe ? cast(T) std.math.tan(x) : cTan(x); /// ditto
/// ditto
T pow(T)(const T x, const T y) if (isFloating!T)
    => __ctfe ? cast(T) std.math.pow(x, y) : cPow(x, y);
/// ditto
T atan2(T)(const T y, const T x) if (isFloating!T)
    => __ctfe ? cast(T) std.math.atan2(y, x) : cAtan2(y, x);
/// √(x² + y²): a complex number's size, as the C++'s `std::abs` computes it.
double hypot(const double x, const double y) @safe pure nothrow @nogc
    => __ctfe ? std.math.hypot(x, y) : cHypot(x, y);

@safe unittest {
    assert(exp(0.0f) == 1 && pow(2.0, 10.0) == 1024 && log10(100.0f) == 2);
    enum float atCompileTime = exp(1.0f);
    assert(atCompileTime == cast(float) std.math.E);
}
