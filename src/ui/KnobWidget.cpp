#include "KnobWidget.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>

#include <QComboBox>
#include <QContextMenuEvent>
#include <QDial>
#include <QDialog>
#include <QDialogButtonBox>
#include <QEvent>
#include <QFontMetrics>
#include <QFormLayout>
#include <QKeyEvent>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QMouseEvent>
#include <QPaintEvent>
#include <QPainter>
#include <QPainterPath>
#include <QPalette>
#include <QRadialGradient>
#include <QRegularExpression>
#include <QVBoxLayout>
#include <QWheelEvent>
#include <QtMath>

#include "Common.h"
#include "Theme.h"

namespace namx
{

class VerticalDial : public QDial
{
public:
    explicit VerticalDial(QWidget* parent = nullptr)
        : QDial(parent) {
        setNotchesVisible(false);
        setWrapping(false);
    }

    void set_accent(const QColor& new_accent) {
        accent = new_accent;
        update();
    }

    // Discrete knobs (`positions` ≥ 2) draw one dot per position on the ring, the
    // current one lit, instead of a value arc: a switch, not a sweep. 0 = continuous.
    void set_positions(int n) {
        positions = n;
        update();
    }

    // Rounds a dragged dial value to the knob's grid (KnobWidget::set_step); empty = none.
    std::function<int(int)> snap_drag;

protected:
    void mousePressEvent(QMouseEvent* e) override {
        if (e->button() == Qt::LeftButton) {
            drag_start_y = e->pos().y();
            drag_start_val = value();
            e->accept();
        } else {
            QDial::mousePressEvent(e);
        }
    }

    void mouseMoveEvent(QMouseEvent* e) override {
        if (e->buttons() & Qt::LeftButton) {
            int dy = drag_start_y - e->pos().y(); // up → positive
            int range = maximum() - minimum();
            int new_val = qBound(minimum(), drag_start_val + (dy * range) / 200, maximum());
            setValue(snap_drag ? snap_drag(new_val) : new_val);
            e->accept();
        } else {
            QDial::mouseMoveEvent(e);
        }
    }

    void mouseReleaseEvent(QMouseEvent* e) override {
        e->accept(); // do not call base (prevents click-to-jump)
    }

    // Let double-click fall through for the eventFilter in KnobWidget
    void mouseDoubleClickEvent(QMouseEvent* e) override {
        QDial::mouseDoubleClickEvent(e);
    }

    void paintEvent(QPaintEvent*) override {
        QPainter p(this);
        p.setRenderHint(QPainter::Antialiasing);

        // Square area, centred.
        const qreal side = std::min(width(), height());
        const QPointF c(width() / 2.0, height() / 2.0);

        // Outer arc geometry: a thin ring on the outside of the body.
        const qreal arc_inset = 2.5;
        const qreal arc_width = 2.5;
        const QRectF arc_rect(c.x() - side / 2.0 + arc_inset, c.y() - side / 2.0 + arc_inset,
                              side - 2 * arc_inset, side - 2 * arc_inset);

        // Sweep from 7 o'clock clockwise to 5 o'clock = 300° span, starting at 225°.
        const int start_angle = 225 * 16;
        const int sweep_total = -270 * 16;

        const double range = std::max(1, maximum() - minimum());
        double t = (value() - minimum()) / range;
        if (positions >= 2) {
            // Stepped: a dot per position along the 270° sweep, the current one lit
            // and larger; the pointer sits exactly on a position.
            const int current = static_cast<int>(std::lround(t * (positions - 1)));
            t = static_cast<double>(current) / (positions - 1);
            const double ring_r = arc_rect.width() / 2.0;
            const double dot_r = positions > 12 ? 1.3 : 2.0;
            p.setPen(Qt::NoPen);
            for (int i = 0; i < positions; ++i) {
                const double a = qDegreesToRadians(225.0 - 270.0 * i / (positions - 1));
                const QPointF dot(c.x() + ring_r * std::cos(a), c.y() - ring_r * std::sin(a));
                p.setBrush(i == current ? accent : Theme::detent());
                const double r = i == current ? dot_r + 0.9 : dot_r;
                p.drawEllipse(dot, r, r);
            }
        } else {
            // Faded background track.
            QPen track_pen(Theme::track(), arc_width);
            track_pen.setCapStyle(Qt::FlatCap);
            p.setPen(track_pen);
            p.drawArc(arc_rect, start_angle, sweep_total);

            // Value arc.
            QPen value_pen(accent, arc_width);
            value_pen.setCapStyle(Qt::RoundCap);
            p.setPen(value_pen);
            p.drawArc(arc_rect, start_angle, static_cast<int>(sweep_total * t));
        }

        // Knob body — neutral flat-ish disc with a subtle top→bottom gradient.
        // The effect accent lives only on the outer value ring and the tick.
        const qreal body_inset = arc_inset + 4.0;
        const QRectF body_rect(c.x() - side / 2.0 + body_inset, c.y() - side / 2.0 + body_inset,
                               side - 2 * body_inset, side - 2 * body_inset);

        QLinearGradient body(body_rect.topLeft(), body_rect.bottomLeft());
        body.setColorAt(0.0, Theme::knob_body_top());
        body.setColorAt(1.0, Theme::knob_body_bot());
        p.setBrush(body);
        p.setPen(QPen(Theme::bezel(), 1.0));
        p.drawEllipse(body_rect);

        // Single thin highlight arc along the top crown — no bottom rim,
        // since duplicating shadow with the dark background fights itself.
        const QRectF crown_rect = body_rect.adjusted(1.5, 1.5, -1.5, -1.5);
        QPen crown_pen(QColor(255, 255, 255, 26), 1.0);
        p.setPen(crown_pen);
        p.setBrush(Qt::NoBrush);
        // Arc from 30° to 150° (top half).
        p.drawArc(crown_rect, 30 * 16, 120 * 16);

        // Indicator tick — the effect accent, matching the value ring.
        // Radii are proportional so the tick stays sane at small dial sizes.
        const double angle_deg = 225.0 - 270.0 * t; // 7 o'clock to 5 o'clock CW
        const double angle_rad = qDegreesToRadians(angle_deg);
        const double body_r = body_rect.width() / 2.0;
        const double r1 = body_r - 2.0;
        const double r2 = body_r * 0.35;
        const QPointF p1(body_rect.center().x() + r1 * std::cos(angle_rad),
                         body_rect.center().y() - r1 * std::sin(angle_rad));
        const QPointF p2(body_rect.center().x() + r2 * std::cos(angle_rad),
                         body_rect.center().y() - r2 * std::sin(angle_rad));
        QPen indicator_pen(accent, 2.6);
        indicator_pen.setCapStyle(Qt::RoundCap);
        p.setPen(indicator_pen);
        p.drawLine(p1, p2);
    }

private:
    QColor accent{Theme::generic_accent()};
    int positions{0};
    int drag_start_y{0};
    int drag_start_val{0};
};

KnobWidget::KnobWidget(const QString& new_label, double min_val, double max_val, double default_val,
                       const QString& new_unit, Form new_form, QWidget* parent)
    : QWidget(parent)
    , form(new_form)
    , min(min_val)
    , max(max_val)
    , default_value(default_val)
    , unit(new_unit)
    , label(new_label) {
    setAttribute(Qt::WA_StyledBackground, false);

    name_label = new QLabel(new_label);
    {
        QPalette p = name_label->palette();
        p.setColor(QPalette::WindowText, Theme::dim_text());
        name_label->setPalette(p);
    }

    setToolTip(QString("%1: drag or scroll to adjust, double-click to reset").arg(new_label));

    dial = new VerticalDial;
    dial->setMinimum(0);
    dial->setMaximum(STEPS);
    dial->setValue(value_to_dial(default_val));

    label_value = new QLabel;
    {
        QFont f = label_value->font();
        f.setBold(true);
        label_value->setFont(f);
    }

    if (form == Form::STACKED) {
        // Prominent stacked form (Input/Output gain): centred name over a
        // large dial over the value.
        setSizePolicy(QSizePolicy::Preferred, QSizePolicy::Fixed);
        dial->setFixedSize(64, 64);
        name_label->setAlignment(Qt::AlignHCenter);
        label_value->setAlignment(Qt::AlignHCenter);

        auto* layout = new QVBoxLayout(this);
        layout->setContentsMargins(4, 4, 4, 4);
        layout->setSpacing(2);
        layout->addWidget(name_label);
        layout->addWidget(dial, 0, Qt::AlignHCenter);
        layout->addWidget(label_value);
    } else {
        // Compact row form: dial on the left, name over value on the right, as tall as
        // the dial (or the two text lines, at a large font).
        setSizePolicy(QSizePolicy::Fixed, QSizePolicy::Fixed);
        set_text_column_width(TEXT_COLUMN_WIDTH);
        dial->setFixedSize(COMPACT_DIAL_SIZE, COMPACT_DIAL_SIZE);
        name_label->setAlignment(Qt::AlignLeft | Qt::AlignVCenter);
        label_value->setAlignment(Qt::AlignLeft | Qt::AlignVCenter);

        auto* layout = new QHBoxLayout(this);
        layout->setContentsMargins(6, 0, 8, 0);
        layout->setSpacing(7);

        auto* text = new QVBoxLayout;
        text->setContentsMargins(0, 0, 0, 0);
        text->setSpacing(0);
        text->addStretch();
        text->addWidget(name_label);
        text->addWidget(label_value);
        text->addStretch();

        layout->addWidget(dial, 0, Qt::AlignVCenter);
        layout->addLayout(text);
    }

    update_label();
    dial->installEventFilter(this);
    connect(dial, &QDial::valueChanged, this, &KnobWidget::on_dial_changed);
}

void KnobWidget::set_step(double new_step) {
    step = new_step;
    if (step <= 0.0) {
        dial->snap_drag = nullptr;
        return;
    }
    dial->snap_drag = [this](int d) {
        // The ends are reachable even off the grid (Chorus Level's +2.4, the Gate's −74.11),
        // as by the wheel: rounded, the drag stopped a step inside.
        if (d <= 0 || d >= STEPS) {
            return std::clamp(d, 0, STEPS);
        }
        return value_to_dial(std::clamp(std::round(dial_to_value(d) / step) * step, min, max));
    };
}

void KnobWidget::set_travel_step(double share) {
    travel_step = share > 0.0 ? std::max(1, static_cast<int>(std::lround(share * STEPS))) : 0;
    if (travel_step == 0) {
        dial->snap_drag = nullptr;
        return;
    }
    dial->snap_drag = [this](int d) {
        return std::clamp(static_cast<int>(std::lround(static_cast<double>(d) / travel_step)) *
                              travel_step,
                          0, STEPS);
    };
}

void KnobWidget::set_snap(double new_snap) {
    snap = new_snap;
    const int positions = snap > 0.0 ? static_cast<int>(std::lround((max - min) / snap)) + 1 : 0;
    dial->set_positions(positions >= 2 && positions <= MAX_DRAWN_POSITIONS ? positions : 0);
    update_label();
}

void KnobWidget::set_accent(const QColor& new_accent) {
    accent = new_accent;
    dial->set_accent(new_accent);
    update_label();
}

double KnobWidget::value() const {
    const double v = dial_to_value(dial->value());
    return snap > 0.0 ? qBound(min, std::round(v / snap) * snap, max) : v;
}

void KnobWidget::set_value(double v) {
    v = qBound(min, v, max);
    const bool blocked = dial->blockSignals(true);
    dial->setValue(value_to_dial(v));
    dial->blockSignals(blocked);
    update_label();
    // Programmatic writes must reach the engine too; the dial's own signal is
    // blocked above, so emit the (dial-quantized) value ourselves.
    last_emitted = value();
    emit value_changed(last_emitted);
}

void KnobWidget::reset_to_default() {
    set_value(default_value);
}

void KnobWidget::on_dial_changed(int) {
    const double v = value();
    if (snap > 0.0 && v == last_emitted) {
        return; // still inside the same step
    }
    last_emitted = v;
    update_label();
    emit value_changed(v);
}

void KnobWidget::set_name_visible(bool on) {
    name_label->setVisible(on);
}

bool KnobWidget::set_label(const QString& new_label) {
    if (new_label == label) {
        return false;
    }
    const bool is_new = !other_labels.contains(new_label);
    if (!label_is_live && !other_labels.contains(label)) {
        other_labels << label;
    }
    label_is_live = false;
    label = new_label;
    name_label->setText(new_label);
    return is_new;
}

void KnobWidget::set_live_label(const QString& text) {
    if (!label_is_live && !other_labels.contains(label)) {
        other_labels << label;
    }
    label_is_live = true;
    label = text;
    name_label->setText(text);
}

QString KnobWidget::text_for(double v) const {
    if (formatter) {
        return formatter(v);
    }
    QString txt =
        int_display ? QString::number(static_cast<int>(std::round(v))) : QString::number(v, 'f', 1);
    if (!unit.isEmpty()) {
        txt += " " + unit;
    }
    return txt;
}

void KnobWidget::update_label() {
    QPalette p = label_value->palette();
    p.setColor(QPalette::WindowText, accent);
    label_value->setPalette(p);
    label_value->setText(text_for(value()));
}

int KnobWidget::text_width_needed() const {
    int width = name_label->isHidden() ? 0 : name_label->sizeHint().width();
    if (!name_label->isHidden()) {
        const QFontMetrics names = name_label->fontMetrics();
        for (const QString& other : other_labels) {
            width = std::max(width, names.horizontalAdvance(other));
        }
    }
    // The widest value: every position of a stepped knob, else the ends of the range
    // (the most digits, the minus sign) and the default.
    QList<double> values = {min, max, default_value};
    if (snap > 0.0 && (max - min) / snap <= 1000.0) {
        values.clear();
        for (double v = min; v <= max + snap / 2; v += snap) {
            values << v;
        }
    }
    const QFontMetrics fm = label_value->fontMetrics();
    for (const double v : values) {
        width = std::max(width, fm.horizontalAdvance(text_for(v)));
    }
    return width;
}

void KnobWidget::set_text_column_width(int width) {
    setFixedWidth(6 + COMPACT_DIAL_SIZE + 7 + width + 8); // margin, dial, spacing, text, margin
}

static std::function<void(KnobWidget*, QMenu*)>& menu_hook() {
    static std::function<void(KnobWidget*, QMenu*)> hook;
    return hook;
}

void KnobWidget::set_menu_hook(std::function<void(KnobWidget*, QMenu*)> hook) {
    menu_hook() = std::move(hook);
}

void KnobWidget::contextMenuEvent(QContextMenuEvent* event) {
    QMenu menu(this);
    QAction* set_action = menu.addAction("Set Value…");
    QAction* reset_action = menu.addAction("Reset to Default");
    if (menu_hook()) {
        menu_hook()(this, &menu);
    }
    const QAction* chosen = menu.exec(event->globalPos());
    if (chosen == set_action) {
        edit_value(); // after the menu has closed
    } else if (chosen == reset_action) {
        reset_to_default();
    }
}

namespace
{

// A readout taken apart (Set Value…): its number, its unit — reduced to a base unit, with
// the factor the written one is of it (kHz is 1000 Hz, s is 1000 ms) — and its other words
// ("off", the "l" of a pan's "30 L"), lower case and sorted.
struct Reading
{
    std::optional<double> number;
    QString unit; // the base unit: "hz", "ms", "db", "%", "st", … or empty
    double scale = 1.0;
    QStringList words;

    // The number in the base unit (800 for "0.8 kHz").
    double in_base() const {
        return *number * scale;
    }
};

struct UnitName
{
    const char* written;
    const char* base;
    double scale;
};
constexpr UnitName UNIT_NAMES[] = {
    {"khz", "hz", 1000.0}, {"hz", "hz", 1.0},     {"ms", "ms", 1.0},
    {"s", "ms", 1000.0},   {"sec", "ms", 1000.0}, {"db", "db", 1.0},
    {"%", "%", 1.0},       {"st", "st", 1.0},     {"bpm", "bpm", 1.0},
};

// Lenient on purpose: any case, a comma for the decimal point, the typographic minus, a
// unit with or without a space ("1.5kHz").
Reading read_readout(const QString& text) {
    QString t = text.trimmed().toLower();
    t.replace(QChar(0x2212), QChar('-'));
    t.replace(QChar(','), QChar('.'));
    Reading r;
    static const QRegularExpression number_pattern(R"([-+]?(\d+\.?\d*|\.\d+))");
    const QRegularExpressionMatch m = number_pattern.match(t);
    if (m.hasMatch()) {
        bool ok = false;
        const double n = m.captured(0).toDouble(&ok);
        if (ok) {
            r.number = n;
        }
        t = t.left(m.capturedStart()) + " " + t.mid(m.capturedEnd());
    }
    t.replace(QChar('%'), QString(" % "));
    for (const QString& token : t.split(QChar(' '), Qt::SkipEmptyParts)) {
        bool is_unit = false;
        for (const UnitName& u : UNIT_NAMES) {
            if (token == QLatin1String(u.written)) {
                if (r.unit.isEmpty()) {
                    r.unit = QLatin1String(u.base);
                    r.scale = u.scale;
                }
                is_unit = true;
                break;
            }
        }
        if (!is_unit) {
            r.words << token;
        }
    }
    r.words.sort();
    return r;
}

} // namespace

QStringList KnobWidget::position_texts() const {
    if (snap <= 0.0) {
        return {};
    }
    const long count = std::lround((max - min) / snap) + 1;
    if (count < 2 || count > MAX_LISTED_POSITIONS) {
        return {};
    }
    QStringList texts;
    for (long i = 0; i < count; ++i) {
        texts << text_for(min + static_cast<double>(i) * snap);
    }
    return texts;
}

std::optional<double> KnobWidget::value_for_text(const QString& typed) const {
    const QString wanted = typed.trimmed();
    if (wanted.isEmpty()) {
        return std::nullopt;
    }
    // A stepped knob's position, word for word ("Plate", "1/8.").
    const QStringList positions = position_texts();
    for (int i = 0; i < positions.size(); ++i) {
        if (positions[i].compare(wanted, Qt::CaseInsensitive) == 0) {
            return min + static_cast<double>(i) * snap;
        }
    }
    if (formatter) {
        return value_for_formatted_text(wanted);
    }
    // The plain readout, "<number> <unit>": the number is the value, in the knob's unit.
    const Reading typed_reading = read_readout(wanted);
    const Reading own = read_readout("1 " + unit);
    if (!typed_reading.number ||
        (!typed_reading.words.isEmpty() && typed_reading.words != own.words)) {
        return std::nullopt;
    }
    double v = *typed_reading.number;
    if (!typed_reading.unit.isEmpty()) {
        if (typed_reading.unit != own.unit) {
            return std::nullopt; // "3 Hz" on a knob in dB
        }
        v = typed_reading.in_base() / own.scale;
    }
    return qBound(min, v, max);
}

std::optional<double> KnobWidget::value_for_formatted_text(const QString& typed) const {
    // The readouts along the dial's travel. The formatter is the only map from value to text,
    // so the typed text is found by reading the dial: sampled, then refined between the two
    // samples around it.
    constexpr int SAMPLES = 2000;
    const auto dial_at = [](int i) {
        return static_cast<int>(static_cast<long long>(i) * STEPS / SAMPLES);
    };
    QStringList texts;
    for (int i = 0; i <= SAMPLES; ++i) {
        texts << text_for(dial_to_value(dial_at(i)));
    }

    // Word for word ("Off", "Stop", "Center"): where the run of that readout meets an end of
    // the range, that end; else its middle.
    std::vector<int> hits;
    for (int i = 0; i <= SAMPLES; ++i) {
        if (texts[i].compare(typed, Qt::CaseInsensitive) == 0) {
            hits.push_back(i);
        }
    }
    if (!hits.empty()) {
        const int pick = hits.front() == 0        ? 0
                         : hits.back() == SAMPLES ? SAMPLES
                                                  : hits[hits.size() / 2];
        return dial_to_value(dial_at(pick));
    }

    Reading wanted = read_readout(typed);
    if (!wanted.number) {
        return std::nullopt;
    }
    if (wanted.unit.isEmpty()) {
        // A bare number is in the unit shown now — or, at a readout without one ("Off"), the
        // nearest readout that has it.
        const int now =
            static_cast<int>(std::lround(static_cast<double>(dial->value()) / STEPS * SAMPLES));
        const auto nearest_with_number = [&]() -> std::optional<Reading> {
            for (int step = 0; step <= SAMPLES; ++step) {
                for (const int i : {now - step, now + step}) {
                    if (i >= 0 && i <= SAMPLES) {
                        const Reading shown = read_readout(texts[i]);
                        if (shown.number) {
                            return shown;
                        }
                    }
                }
            }
            return std::nullopt;
        };
        if (const std::optional<Reading> shown = nearest_with_number()) {
            wanted.unit = shown->unit;
            wanted.scale = shown->scale;
        }
    }
    const double target = wanted.in_base();
    // The readout at a dial position as a number in the base unit, when it is the same kind
    // of readout as the typed one (same unit, same words: "30 L" is not "30 R").
    const auto number_at = [&](int d) -> std::optional<double> {
        const Reading r = read_readout(text_for(dial_to_value(d)));
        if (!r.number || r.unit != wanted.unit || r.words != wanted.words) {
            return std::nullopt;
        }
        return r.in_base();
    };

    int best = -1;
    double best_error = 0.0;
    for (int i = 0; i <= SAMPLES; ++i) {
        const Reading r = read_readout(texts[i]);
        if (!r.number || r.unit != wanted.unit || r.words != wanted.words) {
            continue;
        }
        const double error = std::abs(r.in_base() - target);
        if (best < 0 || error < best_error) {
            best = i;
            best_error = error;
        }
    }
    if (best < 0) {
        return std::nullopt;
    }

    // Between the best sample and a neighbour on the other side of the target: the positions
    // that show the typed readout, and the middle of them (the readouts are rounded).
    for (const int other : {best - 1, best + 1}) {
        if (other < 0 || other > SAMPLES) {
            continue;
        }
        int lo = dial_at(std::min(best, other));
        int hi = dial_at(std::max(best, other));
        const std::optional<double> at_lo = number_at(lo);
        const std::optional<double> at_hi = number_at(hi);
        if (!at_lo || !at_hi || *at_lo == *at_hi || (*at_lo - target) * (*at_hi - target) > 0.0) {
            continue;
        }
        const double direction = *at_hi > *at_lo ? 1.0 : -1.0;
        // The first position in [lo, hi] where `reached` holds (it holds at hi).
        const auto first = [&](auto reached) {
            int a = lo;
            int b = hi;
            while (a < b) {
                const int mid = a + (b - a) / 2;
                const std::optional<double> n = number_at(mid);
                if (n && reached(*n)) {
                    b = mid;
                } else {
                    a = mid + 1;
                }
            }
            return a;
        };
        const int from = first([&](double n) {
            return direction * (n - target) >= 0.0;
        });
        const std::optional<double> at_hi_after = number_at(hi);
        const int past = direction * (*at_hi_after - target) > 0.0 ? first([&](double n) {
            return direction * (n - target) > 0.0;
        })
                                                                   : hi + 1;
        if (past > from) {
            return dial_to_value((from + past - 1) / 2); // the middle of the positions showing it
        }
        // Between two readouts: the closer of the two positions around it.
        const std::optional<double> before = number_at(std::max(lo, from - 1));
        if (before && std::abs(*before - target) < std::abs(*number_at(from) - target)) {
            return dial_to_value(std::max(lo, from - 1));
        }
        return dial_to_value(from);
    }
    return dial_to_value(dial_at(best)); // past an end of the range: that end
}

void KnobWidget::edit_value() {
    QDialog dialog(this);
    dialog.setWindowTitle("Set Value");
    auto* layout = new QVBoxLayout(&dialog);
    auto* form_layout = new QFormLayout;
    layout->addLayout(form_layout);

    const QStringList positions = position_texts();
    QComboBox* list = nullptr;
    QLineEdit* field = nullptr;
    if (!positions.isEmpty()) {
        // A stepped knob: pick a position.
        list = new QComboBox;
        list->addItems(positions);
        list->setCurrentIndex(static_cast<int>(std::lround((value() - min) / snap)));
        form_layout->addRow(label + ":", list);
    } else {
        // Typed the way the knob shows it; the current readout to start from.
        field = new QLineEdit(text_for(value()));
        field->selectAll();
        form_layout->addRow(label + ":", field);
        auto* range = new QLabel(QString("From %1 to %2").arg(text_for(min), text_for(max)));
        // Colours by stylesheet: the app's sheet sets dialog labels' colour over a palette.
        range->setStyleSheet(QString("color: %1;").arg(Theme::dim_text().name()));
        layout->addWidget(range);
    }
    auto* error = new QLabel;
    error->setStyleSheet(QString("color: %1;").arg(Theme::status_bad().name()));
    error->setWordWrap(true);
    error->hide();
    layout->addWidget(error);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel);
    layout->addWidget(buttons);
    std::optional<double> chosen;
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    connect(buttons, &QDialogButtonBox::accepted, &dialog, [&] {
        if (list) {
            chosen = min + static_cast<double>(list->currentIndex()) * snap;
            dialog.accept();
            return;
        }
        chosen = value_for_text(field->text());
        if (!chosen) {
            // Stays open: say what it reads, with an example in its own terms.
            error->setText(QString("“%1” is not a value %2 can show — for example %3")
                               .arg(field->text().trimmed(), label, text_for(value())));
            error->show();
            field->setFocus();
            field->selectAll();
            return;
        }
        dialog.accept();
    });
    if (dialog.exec() == QDialog::Accepted && chosen) {
        set_value(*chosen);
    }
}

void KnobWidget::step_by(int direction) {
    const bool up = direction > 0;
    if (snap > 0.0) {
        set_value(value() + (up ? snap : -snap)); // one position per notch
        return;
    }
    if (step > 0.0) {
        // To the next multiple of the step: from an off-grid value, the grid point on that
        // side first.
        const double steps = value() / step;
        const double eps = 0.01; // the dial's rounding, well under a step
        const double target = up ? std::floor(steps + eps) + 1.0 : std::ceil(steps - eps) - 1.0;
        set_value(std::clamp(target * step, min, max));
        return;
    }
    if (travel_step > 0) {
        // The next grid point along the turn, as set_step does in the unit.
        const int d = dial->value();
        const int target = up ? (d / travel_step + 1) * travel_step
                              : ((d + travel_step - 1) / travel_step - 1) * travel_step;
        dial->setValue(std::clamp(target, 0, STEPS));
        return;
    }
    int dial_step;
    if (scroll_step > 0.0 && taper.empty()) {
        dial_step = qMax(1, static_cast<int>(scroll_step / (max - min) * STEPS + 0.5));
    } else {
        dial_step = STEPS / 100;
    }
    dial->setValue(qBound(0, dial->value() + (up ? dial_step : -dial_step), STEPS));
}

bool KnobWidget::eventFilter(QObject* obj, QEvent* event) {
    if (obj == dial && event->type() == QEvent::MouseButtonDblClick) {
        reset_to_default();
        return true;
    }
    if (obj == dial && event->type() == QEvent::Wheel) {
        // A notch is 120: high-resolution wheels and touchpads send it in small pieces, and a
        // step per event moved a knob 8 steps a notch on such a mouse. Add them up.
        const int delta = static_cast<QWheelEvent*>(event)->angleDelta().y();
        if ((delta > 0) != (wheel_remainder > 0)) {
            wheel_remainder = 0; // a turn the other way starts afresh
        }
        wheel_remainder += delta;
        while (std::abs(wheel_remainder) >= WHEEL_NOTCH) {
            const int direction = wheel_remainder > 0 ? 1 : -1;
            step_by(direction);
            wheel_remainder -= direction * WHEEL_NOTCH;
        }
        return true;
    }
    if (obj == dial && event->type() == QEvent::KeyPress) {
        // The arrows and Page keys move on the same grid as the wheel (QDial's own steps are
        // dial units: 0.001 % a press, off the grid). Home/End stay QDial's: the ends.
        const int key = static_cast<QKeyEvent*>(event)->key();
        const int notches = key == Qt::Key_Up || key == Qt::Key_Right    ? 1
                            : key == Qt::Key_Down || key == Qt::Key_Left ? -1
                            : key == Qt::Key_PageUp                      ? 10
                            : key == Qt::Key_PageDown                    ? -10
                                                                         : 0;
        if (notches != 0) {
            for (int i = 0; i < std::abs(notches); ++i) {
                step_by(notches > 0 ? 1 : -1);
            }
            return true;
        }
    }
    return QWidget::eventFilter(obj, event);
}

double KnobWidget::dial_to_value(int d) const {
    const double t = static_cast<double>(d) / STEPS;
    if (taper.empty()) {
        return min + (max - min) * t;
    }
    size_t upper = 1; // the segment's upper point: the first at or past t, the last at most
    while (upper + 1 < taper.size() && taper[upper].travel < t) {
        ++upper;
    }
    const TaperPoint& a = taper[upper - 1];
    const TaperPoint& b = taper[upper];
    const double along = (t - a.travel) / (b.travel - a.travel);
    if (a.value <= 0.0) { // up from zero (a rate's Stop): a straight line, a log can't start there
        return b.value * along;
    }
    return a.value * std::pow(b.value / a.value, along);
}

int KnobWidget::value_to_dial(double v) const {
    double norm = 0.0;
    if (taper.empty()) {
        norm = (v - min) / (max - min);
    } else {
        v = qBound(min, v, max);
        size_t upper = 1;
        while (upper + 1 < taper.size() && taper[upper].value < v) {
            ++upper;
        }
        const TaperPoint& a = taper[upper - 1];
        const TaperPoint& b = taper[upper];
        const double along =
            a.value <= 0.0 ? v / b.value : std::log(v / a.value) / std::log(b.value / a.value);
        norm = a.travel + (b.travel - a.travel) * along;
    }
    norm = qBound(0.0, norm, 1.0);
    return static_cast<int>(norm * STEPS + 0.5);
}

void KnobWidget::set_log_taper(bool on) {
    if (on && min > 0.0 && max > min) { // needs a positive range
        const TaperPoint ends[] = {{0.0, min}, {1.0, max}};
        set_taper(ends);
    } else {
        set_taper({});
    }
}

void KnobWidget::set_taper(std::span<const TaperPoint> points) {
    // The ends within a float's precision: the curves come from float tables (0.0553f isn't 0.0553).
    [[maybe_unused]] const auto same = [](double a, double b) {
        return std::abs(a - b) <= 1e-6 * std::abs(b);
    };
    Q_ASSERT(points.empty() ||
             (points.size() >= 2 && points.front().travel == 0.0 &&
              (min == 0.0 ? points.front().value == 0.0 : same(points.front().value, min)) &&
              points.back().travel == 1.0 && same(points.back().value, max) && min >= 0.0));
    const double v = value();
    taper.assign(points.begin(), points.end());
    const bool blocked = dial->blockSignals(true);
    dial->setValue(value_to_dial(v));
    dial->blockSignals(blocked);
    update_label();
}

} // namespace namx
