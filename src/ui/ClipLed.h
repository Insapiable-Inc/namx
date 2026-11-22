#pragma once

#include <algorithm>
#include <cmath>

#include <QElapsedTimer>
#include <QLinearGradient>
#include <QPainter>
#include <QRadialGradient>
#include <QWidget>

#include "Theme.h"

namespace namx
{

// A card's clip lamp: a round red LED in a metal bezel before the effect's name. It lights
// when the effect's own clip stage engages (a pedal model's ceiling: the real pedal clips
// there too) or when its output goes over full scale (nothing clips there yet, but whatever
// follows may, and the output meter turns red): so a red output meter can be traced back to
// the card where the level got out of hand. It holds for a second after the last one, then
// fades; dark, it is an unlit LED. Fed from the meter timer with EffectBase::take_clip_ratio()
// and take_output_over(); repaints only when its glow changes.
class ClipLed : public QWidget
{
Q_OBJECT // findChild looks it up by type

    public : static constexpr int SIZE = 26; // the lamp and room for its bloom

    // has_stage: the effect has a clip stage of its own (the tooltip says so).
    explicit ClipLed(bool has_stage, QWidget* parent = nullptr)
        : QWidget(parent)
        , base_tip(has_stage
                       ? "Clip: lights when this pedal's own ceiling is reached (the real pedal "
                         "clips there too), or when its output goes over full scale"
                       : "Clip: lights when this effect's output goes over full scale — nothing "
                         "clips here, but whatever follows may") {
        setFixedSize(SIZE, SIZE);
        setToolTip(base_tip);
    }

    // Since the last frame: the effect's worst ratio over its own ceiling, and its output's
    // worst peak over full scale (1: stayed under).
    void feed(float own_ratio, float output_ratio) {
        if (own_ratio > 1.0f || output_ratio > 1.0f) {
            // The tooltip keeps the worst of the episode: until the lamp has gone dark.
            if (glow <= 0.0f) {
                worst_own = worst_output = 1.0f;
            }
            worst_own = std::max(worst_own, own_ratio);
            worst_output = std::max(worst_output, output_ratio);
            QStringList last;
            if (worst_own > 1.0f) {
                last << QString("its own ceiling, by %1 dB").arg(db(worst_own));
            }
            if (worst_output > 1.0f) {
                last << QString("its output %1 dB over full scale").arg(db(worst_output));
            }
            const QString text = last.join("; ");
            if (text != shown) {
                shown = text;
                setToolTip(QString("%1\n\nLast: %2. Turn down this effect's level, or what "
                                   "feeds it")
                               .arg(base_tip, text));
            }
            since_clip.start();
            set_glow(1.0f);
            return;
        }
        if (glow <= 0.0f) {
            return;
        }
        const qint64 elapsed = since_clip.elapsed();
        set_glow(elapsed < HOLD_MS ? 1.0f
                                   : std::max(0.0f, 1.0f - static_cast<float>(elapsed - HOLD_MS) /
                                                               static_cast<float>(FADE_MS)));
    }

protected:
    void paintEvent(QPaintEvent* /*event*/) override {
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);
        p.setPen(Qt::NoPen);
        const QPointF centre(SIZE / 2.0, SIZE / 2.0);
        const QColor red = Theme::led_red();
        const qreal g = glow;

        // The bloom: light spilling onto the card round the lamp.
        if (g > 0.0) {
            QRadialGradient bloom(centre, SIZE / 2.0);
            bloom.setColorAt(0.0, faded(red, 0.9 * g));
            bloom.setColorAt(0.5, faded(red, 0.38 * g));
            bloom.setColorAt(1.0, faded(red, 0.0));
            p.setBrush(bloom);
            p.drawEllipse(centre, SIZE / 2.0, SIZE / 2.0);
        }

        // The bezel: a metal ring lit from above, and the dark seat the lamp sits in.
        QLinearGradient metal(0.0, centre.y() - BEZEL, 0.0, centre.y() + BEZEL);
        metal.setColorAt(0.0, QColor(0xc8, 0xc8, 0xc8));
        metal.setColorAt(0.45, QColor(0x6e, 0x6e, 0x6e));
        metal.setColorAt(1.0, QColor(0x22, 0x22, 0x22));
        p.setBrush(metal);
        p.drawEllipse(centre, BEZEL, BEZEL);
        p.setBrush(QColor(0x0a, 0x0a, 0x0a));
        p.drawEllipse(centre, DOME + 0.7, DOME + 0.7);

        // The dome, lit from the upper left: dark ruby glass unlit, white-hot at its heart
        // when lit.
        QRadialGradient dome(centre, DOME * 1.15, centre + QPointF(-1.6, -1.9));
        dome.setColorAt(0.0, mix(red.darker(190), mix(red, Qt::white, 0.6), g));
        dome.setColorAt(0.35, mix(red.darker(330), red.lighter(112), g));
        dome.setColorAt(0.75, mix(red.darker(520), red, g));
        dome.setColorAt(1.0, mix(red.darker(900), red.darker(145), g));
        p.setBrush(dome);
        p.drawEllipse(centre, DOME, DOME);

        // The glint on the glass, and a faint reflection along its lower edge.
        p.setBrush(QColor(255, 255, 255, static_cast<int>(95 + 110 * g)));
        p.drawEllipse(centre + QPointF(-1.9, -2.3), 1.7, 1.15);
        p.setBrush(Qt::NoBrush);
        p.setPen(QPen(QColor(255, 255, 255, static_cast<int>(22 + 40 * g)), 0.8));
        p.drawArc(QRectF(centre.x() - DOME + 1.2, centre.y() - DOME + 1.2, 2 * DOME - 2.4,
                         2 * DOME - 2.4),
                  200 * 16, 100 * 16);
    }

private:
    static constexpr qreal DOME = 5.5; // the glass
    static constexpr qreal BEZEL = 7.5; // the ring round it
    static constexpr int HOLD_MS = 1000;
    static constexpr int FADE_MS = 350;

    static QString db(float ratio) {
        return QString::number(20.0 * std::log10(static_cast<double>(ratio)), 'f', 1);
    }

    static QColor faded(QColor c, qreal alpha) {
        c.setAlphaF(static_cast<float>(alpha));
        return c;
    }

    static QColor mix(const QColor& a, const QColor& b, qreal amount) {
        const auto t = static_cast<float>(amount);
        return QColor::fromRgbF(a.redF() + t * (b.redF() - a.redF()),
                                a.greenF() + t * (b.greenF() - a.greenF()),
                                a.blueF() + t * (b.blueF() - a.blueF()));
    }

    void set_glow(float value) {
        // Sixteen steps: a fade repaints a few times, a steady lamp never.
        const float stepped = std::round(value * 16.0f) / 16.0f;
        if (stepped != glow) {
            glow = stepped;
            update();
        }
    }

    const QString base_tip;
    QElapsedTimer since_clip;
    float glow = 0.0f; // 0 dark … 1 fully lit
    float worst_own = 1.0f; // this episode's worst ratios
    float worst_output = 1.0f;
    QString shown;
};

} // namespace namx
