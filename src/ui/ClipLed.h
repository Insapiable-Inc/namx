#pragma once

#include <algorithm>
#include <cmath>

#include <QElapsedTimer>
#include <QPainter>
#include <QRadialGradient>
#include <QWidget>

#include "Theme.h"

namespace namx
{

// A card's clip lamp: a small round red LED after the effect's name, lit while the effect's
// own clip stage engages (a pedal model's ceiling: the real pedal clips there too). It holds
// for a second after the last clip, then fades. Dark, it looks like an unlit LED, not a hole.
// Fed from the meter timer with EffectBase::take_clip_ratio(); repaints only when its glow
// changes.
class ClipLed : public QWidget
{
Q_OBJECT // findChild looks it up by type

    public : static constexpr int SIZE = 22; // the lamp and room for its bloom

    explicit ClipLed(QWidget* parent = nullptr)
        : QWidget(parent) {
        setFixedSize(SIZE, SIZE);
        setToolTip(BASE_TIP);
    }

    // The effect's worst ratio over its own ceiling since the last frame (1: it stayed under).
    void feed(float ratio) {
        if (ratio > 1.0f) {
            const float over_db = 20.0f * std::log10(ratio);
            // The tooltip keeps the worst of the episode: until the lamp has gone dark.
            worst_db = glow > 0.0f ? std::max(worst_db, over_db) : over_db;
            const QString text = QString::number(worst_db, 'f', 1);
            if (text != shown_db) {
                shown_db = text;
                setToolTip(QString("%1\n\nLast: %2 dB over its ceiling. Turn down what feeds it, "
                                   "or its own level")
                               .arg(BASE_TIP, text));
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
        const QPointF centre(SIZE / 2.0, SIZE / 2.0);
        const QColor red = Theme::led_red();
        const qreal g = glow;

        // The bloom: light spilling onto the card round the lamp.
        if (g > 0.0) {
            QRadialGradient bloom(centre, SIZE / 2.0);
            QColor near = red;
            near.setAlphaF(0.55f * glow);
            QColor far = red;
            far.setAlphaF(0.0f);
            bloom.setColorAt(LAMP_RADIUS / (SIZE / 2.0) * 0.8, near);
            bloom.setColorAt(1.0, far);
            p.setPen(Qt::NoPen);
            p.setBrush(bloom);
            p.drawEllipse(centre, SIZE / 2.0, SIZE / 2.0);
        }

        // The bezel, then the dome: dark red glass unlit, a hot centre when lit.
        p.setPen(Qt::NoPen);
        p.setBrush(QColor(0, 0, 0, 150));
        p.drawEllipse(centre, LAMP_RADIUS + 1.0, LAMP_RADIUS + 1.0);
        const QColor glass = mix(Theme::display_bg(), red, 0.22);
        QRadialGradient dome(centre + QPointF(-0.8, -0.8), LAMP_RADIUS * 1.3);
        dome.setColorAt(0.0, mix(glass.lighter(140), red.lighter(165), g));
        dome.setColorAt(0.6, mix(glass, red, g));
        dome.setColorAt(1.0, mix(glass.darker(160), red.darker(125), g));
        p.setBrush(dome);
        p.drawEllipse(centre, LAMP_RADIUS, LAMP_RADIUS);

        // The glint on the dome.
        p.setBrush(QColor(255, 255, 255, static_cast<int>(55 + 90 * g)));
        p.drawEllipse(centre + QPointF(-1.4, -1.6), 1.3, 1.0);
    }

private:
    static constexpr qreal LAMP_RADIUS = 4.5;
    static constexpr int HOLD_MS = 1000;
    static constexpr int FADE_MS = 350;
    static constexpr const char* BASE_TIP =
        "Clip: lights while this pedal's own ceiling is reached (the real pedal clips there too)";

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

    QElapsedTimer since_clip;
    float glow = 0.0f; // 0 dark … 1 fully lit
    float worst_db = 0.0f;
    QString shown_db;
};

} // namespace namx
