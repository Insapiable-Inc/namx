// Headless test of Set Value…'s reading (KnobWidget::value_for_text): a typed readout back to
// the knob's value — plain knobs (the number in the knob's unit, another scale of it, a wrong
// unit, past the range), formatted ones (Hz / kHz with "Off" at an end, a pan's sides, a
// readout falling as the value rises, a bare number in the unit shown) and a stepped knob's
// positions — and set_step's grid for the wheel and the drag. Fixed inputs only.

#include "KnobWidget.h"

#include <cmath>
#include <cstdio>
#include <optional>

#include <QApplication>
#include <QDial>
#include <QKeyEvent>
#include <QMouseEvent>
#include <QWheelEvent>

namespace namx
{

static int failures = 0;

static void check(bool ok, const char* what) {
    std::printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) {
        ++failures;
    }
}

static bool near(std::optional<double> v, double expected, double tolerance) {
    return v && std::abs(*v - expected) <= tolerance;
}

// The rack's frequency readout (MainWindow's format_hz): "Off" at or below off_at.
static QString hz(double v, double off_at) {
    if (v <= off_at) {
        return QString("Off");
    }
    return v < 1000.0 ? QString("%1 Hz").arg(qRound(v))
                      : QString("%1 kHz").arg(v / 1000.0, 0, 'f', v < 10000.0 ? 1 : 0);
}

int run(int argc, char** argv) {
    qputenv("QT_QPA_PLATFORM", "offscreen");
    QApplication app(argc, argv);

    std::printf("plain knob, dB\n");
    {
        KnobWidget k("Level", -20.0, 20.0, 0.0, "dB");
        check(near(k.value_for_text("3"), 3.0, 1e-9), "a bare number");
        check(near(k.value_for_text("-6 dB"), -6.0, 1e-9), "with its unit");
        check(near(k.value_for_text("−6dB"), -6.0, 1e-9), "typographic minus, no space");
        check(near(k.value_for_text("2,5"), 2.5, 1e-9), "decimal comma");
        check(near(k.value_for_text("50"), 20.0, 1e-9), "past the range: the end");
        check(!k.value_for_text("3 Hz"), "a wrong unit is refused");
        check(!k.value_for_text("loud"), "no number is refused");
        check(!k.value_for_text("  "), "empty is refused");
    }

    std::printf("plain knob, ms\n");
    {
        KnobWidget k("Time", 1.0, 2000.0, 250.0, "ms");
        check(near(k.value_for_text("1.2 s"), 1200.0, 1e-9), "seconds on a knob in ms");
        check(near(k.value_for_text("300"), 300.0, 1e-9), "a bare number is ms");
    }

    std::printf("formatted knob, Hz / kHz / Off\n");
    {
        KnobWidget k("Low Cut", 20.0, 20000.0, 20.0, "Hz");
        k.set_log_taper(true);
        k.set_value_formatter([](double v) {
            return hz(v, 20.5);
        });
        const auto shows = [&](const QString& typed, const QString& expected) {
            const std::optional<double> v = k.value_for_text(typed);
            return v && hz(*v, 20.5) == expected;
        };
        check(shows("800 Hz", "800 Hz"), "800 Hz");
        check(near(k.value_for_text("800 Hz"), 800.0, 0.5), "800 Hz is within its rounding");
        check(shows("1.5 kHz", "1.5 kHz"), "1.5 kHz");
        check(shows("1500 hz", "1.5 kHz"), "1500 Hz reads as 1.5 kHz");
        check(shows("off", "Off"), "Off, any case");
        check(near(k.value_for_text("Off"), 20.0, 1e-6), "Off is the end of the range");
        check(shows("50 kHz", "20 kHz"), "past the range: the end");
        k.set_value(3200.0);
        check(shows("1.5", "1.5 kHz"), "a bare number at a kHz readout is kHz");
        k.set_value(229.0);
        check(shows("5000", "5.0 kHz"), "a bare number at an Hz readout is Hz");
        check(!k.value_for_text("5 ms"), "a wrong unit is refused");
    }

    std::printf("formatted knob, a pan's sides\n");
    {
        KnobWidget k("Pan", -100.0, 100.0, 0.0, "%");
        k.set_value_formatter([](double v) {
            const int p = static_cast<int>(std::lround(v));
            return p == 0 ? QString("Center")
                          : QString("%1 %2").arg(std::abs(p)).arg(p < 0 ? "L" : "R");
        });
        check(near(k.value_for_text("30 L"), -30.0, 0.5), "30 L");
        check(near(k.value_for_text("30 r"), 30.0, 0.5), "30 R");
        check(near(k.value_for_text("center"), 0.0, 0.5), "Center");
    }

    std::printf("formatted knob, readout falling as the value rises\n");
    {
        KnobWidget k("Decay", 0.0, 100.0, 50.0, "%");
        k.set_value_formatter([](double v) {
            return QString("%1 ms").arg(1000.0 - 9.0 * v, 0, 'f', 0);
        });
        check(near(k.value_for_text("550 ms"), 50.0, 0.06), "550 ms");
        check(near(k.value_for_text("0.1 s"), 100.0, 0.06), "seconds, the far end");
    }

    std::printf("stepped knob\n");
    {
        KnobWidget k("Type", 0.0, 2.0, 0.0);
        k.set_snap(1.0);
        k.set_value_formatter([](double v) {
            const char* names[] = {"Up", "Down", "Sharp"};
            return QString(names[std::lround(v)]);
        });
        check(k.position_texts() == QStringList({"Up", "Down", "Sharp"}), "its positions listed");
        check(near(k.value_for_text("sharp"), 2.0, 1e-9), "a position by name");
        check(!k.value_for_text("Wide"), "an unknown name is refused");
        KnobWidget plain("Gain", -60.0, 12.0, 0.0, "dB");
        check(plain.position_texts().isEmpty(), "a continuous knob lists none");
    }

    // set_step: the wheel and the drag land on the knob's grid (Transpose's Mix, 1 %).
    {
        KnobWidget mix("Mix", 0.0, 100.0, 100.0, "%");
        mix.set_step(1.0);
        auto* dial = mix.findChild<QDial*>();
        auto wheel = [dial](int delta) {
            QWheelEvent e(QPointF(5, 5), QPointF(5, 5), QPoint(), QPoint(0, delta), Qt::NoButton,
                          Qt::NoModifier, Qt::NoScrollPhase, false);
            QApplication::sendEvent(dial, &e);
        };
        mix.set_value(37.3);
        wheel(120);
        check(near(mix.value(), 38.0, 0.01), "a notch up from 37.3 reaches 38");
        wheel(120);
        check(near(mix.value(), 39.0, 0.01), "the next notch 39");
        mix.set_value(37.3);
        wheel(-120);
        check(near(mix.value(), 37.0, 0.01), "a notch down from 37.3 reaches 37");
        mix.set_value(0.0);
        wheel(-120);
        check(near(mix.value(), 0.0, 0.01), "no notch past the end");

        mix.set_value(50.0);
        auto mouse = [dial](QEvent::Type type, int y, Qt::MouseButtons buttons) {
            QMouseEvent e(type, QPointF(5, y), QPointF(5, y), Qt::LeftButton, buttons,
                          Qt::NoModifier);
            QApplication::sendEvent(dial, &e);
        };
        mouse(QEvent::MouseButtonPress, 100, Qt::LeftButton);
        mouse(QEvent::MouseMove, 99, Qt::LeftButton); // 1 px = 0.5 % of the travel
        check(near(mix.value(), 50.0, 0.01) || near(mix.value(), 51.0, 0.01),
              "a 1 px drag stays on the grid");
        mouse(QEvent::MouseMove, 93, Qt::LeftButton); // 7 px = 3.5 %
        const double v = mix.value();
        check(std::abs(v - std::round(v)) < 0.01 && v >= 53.0 && v <= 54.0,
              "a 7 px drag lands on a whole percent");
        mouse(QEvent::MouseButtonRelease, 93, Qt::NoButton);

        // A high-resolution wheel sends a notch as eight events of 15: one step, not eight.
        mix.set_value(50.0);
        for (int i = 0; i < 8; ++i) {
            wheel(15);
        }
        check(near(mix.value(), 51.0, 0.01), "eight 15s are one notch");
        wheel(60);
        check(near(mix.value(), 51.0, 0.01), "half a notch waits");
        wheel(60);
        check(near(mix.value(), 52.0, 0.01), "the other half steps");

        // The arrow keys move on the same grid (QDial's own step was 0.001 %).
        mix.set_value(37.3);
        QKeyEvent up(QEvent::KeyPress, Qt::Key_Up, Qt::NoModifier);
        QApplication::sendEvent(dial, &up);
        check(near(mix.value(), 38.0, 0.01), "the Up arrow: the next grid point");
        QKeyEvent page_down(QEvent::KeyPress, Qt::Key_PageDown, Qt::NoModifier);
        QApplication::sendEvent(dial, &page_down);
        check(near(mix.value(), 28.0, 0.01), "Page Down: ten steps");
    }

    // A range end off the grid (Chorus Level, −24 to +2.4 dB, 1 dB steps): the drag reaches
    // it, as the wheel does.
    {
        KnobWidget level("Level", -24.0, 2.4, -10.8, "dB");
        level.set_step(1.0);
        auto* dial = level.findChild<QDial*>();
        auto mouse = [dial](QEvent::Type type, int y, Qt::MouseButtons buttons) {
            QMouseEvent e(type, QPointF(5, y), QPointF(5, y), Qt::LeftButton, buttons,
                          Qt::NoModifier);
            QApplication::sendEvent(dial, &e);
        };
        mouse(QEvent::MouseButtonPress, 300, Qt::LeftButton);
        mouse(QEvent::MouseMove, 0, Qt::LeftButton); // well past the top
        check(near(level.value(), 2.4, 0.01), "dragged to the top: +2.4, not +2");
        mouse(QEvent::MouseMove, 900, Qt::LeftButton); // well past the bottom
        check(near(level.value(), -24.0, 0.01), "dragged to the bottom: −24");
        mouse(QEvent::MouseButtonRelease, 900, Qt::NoButton);
    }

    // set_travel_step: a log knob's grid is a share of the turn (the Gate's Decay, 1 %).
    {
        KnobWidget decay("Decay", 24.6, 460.3, 100.0, "ms");
        decay.set_log_taper(true);
        decay.set_travel_step(0.01);
        auto* dial = decay.findChild<QDial*>();
        auto wheel = [dial](int delta) {
            QWheelEvent e(QPointF(5, 5), QPointF(5, 5), QPoint(), QPoint(0, delta), Qt::NoButton,
                          Qt::NoModifier, Qt::NoScrollPhase, false);
            QApplication::sendEvent(dial, &e);
        };
        const double ratio = std::pow(460.3 / 24.6, 0.01); // one notch
        decay.set_value(24.6 * std::pow(ratio, 30.4)); // off the grid
        wheel(120);
        check(near(decay.value(), 24.6 * std::pow(ratio, 31), 0.01),
              "a notch up reaches the next grid point");
        wheel(120);
        check(near(decay.value(), 24.6 * std::pow(ratio, 32), 0.01), "the next notch one more");
        wheel(-120);
        wheel(-120);
        wheel(-120);
        check(near(decay.value(), 24.6 * std::pow(ratio, 29), 0.01),
              "notches down, one grid point each");
    }

    std::printf(failures == 0 ? "\nAll passed\n" : "\n%d FAILED\n", failures);
    return failures == 0 ? 0 : 1;
}

} // namespace namx

int main(int argc, char** argv) {
    return namx::run(argc, argv);
}
