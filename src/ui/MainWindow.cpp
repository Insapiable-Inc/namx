#include "MainWindow.h"

#include <algorithm>
#include <cmath>
#include <numbers>

#include <QAction>
#include <QApplication>
#include <QComboBox>
#include <QContextMenuEvent>
#include <QDesktopServices>
#include <QDir>
#include <QDockWidget>
#include <QDrag>
#include <QDragEnterEvent>
#include <QDropEvent>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QFont>
#include <QFontMetrics>
#include <QFrame>
#include <QGraphicsDropShadowEffect>
#include <QGraphicsOpacityEffect>
#include <QHBoxLayout>
#include <QIcon>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLabel>
#include <QMenu>
#include <QMenuBar>
#include <QMessageBox>
#include <QMimeData>
#include <QMouseEvent>
#include <QPainter>
#include <QPixmap>
#include <QPolygonF>
#include <QPushButton>
#include <QSaveFile>
#include <QScrollArea>
#include <QSet>
#include <QSettings>
#include <QShortcut>
#include <QStandardPaths>
#include <QStatusBar>
#include <QStyle>
#include <QTimer>
#include <QToolButton>
#include <QUrl>
#include <QVBoxLayout>

#include "AppImageIntegration.h"
#include "AudioStatusBar.h"
#include "Common.h"
#include "Constants.h"
#include "EffectShortcuts.h"
#include "GainReductionMeter.h"
#include "LibraryPanel.h"
#include "MidiInput.h"
#include "MidiMapper.h"
#include "MidiMappingsDialog.h"
#include "PresetBar.h"
#include "PresetSerializer.h"
#include "TempoBar.h"
#include "TempoSync.h"
#include "Theme.h"
#include "TunerDisplay.h"
#include "TunerProcessor.h"
#include "VUMeter.h"

namespace namx
{

// Mime type carrying the effect ID of a dragged strip card.
static const char EFFECT_MIME[] = "application/x-nam-effect-id";

// QStringList → the engine's std::string list (effect IDs, JACK port names).
static vector<string> to_std_strings(const QStringList& list) {
    vector<string> out;
    for (const QString& s : list) {
        out.push_back(s.toStdString());
    }
    return out;
}

// Fixed columns at the left edge of every row card, so the enable toggles,
// stereo slots, and first knobs line up vertically across the strip. The sizes are
// drawn for 9 pt text; fit_to_font widens a column or heightens the rows when
// what they hold needs more at a larger system font.
static constexpr int GRIP_COLUMN_WIDTH = 22; // "≡" drag handle
static constexpr int NAME_COLUMN_WIDTH = 120; // the card names
static constexpr int ENABLE_SLOT_WIDTH = 74; // toggle + "On"/"Off" caption
static constexpr int STEREO_SLOT_WIDTH = 96; // toggle + "Stereo" (or another caption)
static constexpr int SYNC_SLOT_WIDTH = 112; // toggle + "Sync" (or another caption)
// Every row is exactly as tall as a knob row (40 px dial + card margins + border),
// so knob-less rows and the tuner match the rest.
static constexpr int ROW_CARD_HEIGHT = 48;
static constexpr int ROW_MARGIN = 3; // above and below the main row's contents
static constexpr int DETAIL_ROW_HEIGHT = 54; // the ▾ row of advanced knobs
static constexpr const char* ENABLE_ON = "On";
static constexpr const char* ENABLE_OFF = "Off";
// Loaded file name on the Amplifier/Cabinet rows elides beyond this.
static constexpr int HERO_NAME_MAX_WIDTH = 420;

// Enable toggle with a live "On"/"Off" caption beside it — one line, so the
// switch stays on the row's vertical centerline.
static QWidget* make_enable_slot(ToggleSwitch* sw) {
    auto* w = new QWidget;
    w->setFixedWidth(ENABLE_SLOT_WIDTH);
    auto* lay = new QHBoxLayout(w);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(6);

    auto* lbl = new QLabel(sw->isChecked() ? ENABLE_ON : ENABLE_OFF);
    lbl->setObjectName("toggleCaption");
    QObject::connect(sw, &ToggleSwitch::toggled, lbl, [lbl](bool on) {
        lbl->setText(on ? ENABLE_ON : ENABLE_OFF);
    });

    lay->addWidget(sw, 0, Qt::AlignVCenter);
    lay->addWidget(lbl, 0, Qt::AlignVCenter);
    lay->addStretch();
    return w;
}

// The stereo slot is reserved on every effect row (blank when the effect has
// no stereo mode) so the knob column starts at the same X on all rows.
// Toggle and caption sit on one line for the same centering reason.
static QWidget* make_stereo_slot(ToggleSwitch** out_toggle) {
    auto* w = new QWidget;
    w->setFixedWidth(STEREO_SLOT_WIDTH);
    auto* lay = new QHBoxLayout(w);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(6);

    if (out_toggle) {
        auto* sw = new ToggleSwitch;
        sw->setCheckable(true);
        sw->setChecked(false);
        auto* lbl = new QLabel("Stereo");
        lbl->setObjectName("toggleCaption");
        lay->addWidget(sw, 0, Qt::AlignVCenter);
        lay->addWidget(lbl, 0, Qt::AlignVCenter);
        lay->addStretch();
        *out_toggle = sw;
    }

    return w;
}

// The Sync column, right of Stereo: reserved on every row like the stereo slot, and
// filled by add_tempo_sync on the rows whose time/rate knob can follow the tempo.
static QWidget* make_sync_slot() {
    auto* w = new QWidget;
    w->setObjectName("syncSlot");
    w->setFixedWidth(SYNC_SLOT_WIDTH);
    auto* lay = new QHBoxLayout(w);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(6);
    return w;
}

// A card's main row (grip, name, enable slot, stereo slot, sync slot, controls…).
static QHBoxLayout* row_layout(QWidget* card) {
    return static_cast<QHBoxLayout*>(
        card->findChild<QWidget*>("cardRow", Qt::FindDirectChildrenOnly)->layout());
}

// The Chilean flag, `height` px tall (3:2): blue canton with a white star over
// a white band, red lower half. Painted rather than an emoji so it shows the
// same everywhere (Windows has no flag emoji).
static QPixmap chile_flag(int height, qreal dpr) {
    const qreal w = height * 1.5;
    const qreal h = height;
    QPixmap pm(QSize(qRound(w * dpr), qRound(h * dpr)));
    pm.setDevicePixelRatio(dpr);
    pm.fill(Qt::transparent);
    QPainter p(&pm);
    p.setRenderHint(QPainter::Antialiasing);
    p.setPen(Qt::NoPen);
    p.setBrush(Theme::flag_white());
    p.drawRect(QRectF(0, 0, w, h / 2));
    p.setBrush(Theme::flag_red());
    p.drawRect(QRectF(0, h / 2, w, h / 2));
    const QRectF canton(0, 0, h / 2, h / 2);
    p.setBrush(Theme::flag_blue());
    p.drawRect(canton);

    // Five-pointed star, its diameter half the canton's side.
    const qreal outer = canton.width() / 4.0;
    const qreal inner = outer * 0.382;
    QPolygonF star;
    for (int i = 0; i < 10; ++i) {
        const qreal r = i % 2 == 0 ? outer : inner;
        const qreal a = -std::numbers::pi / 2 + i * std::numbers::pi / 5;
        star << canton.center() + QPointF(r * std::cos(a), r * std::sin(a));
    }
    p.setBrush(Theme::flag_white());
    p.drawPolygon(star);
    return pm;
}

// "Made in Chile" + flag, in the menu bar's right corner.
static QWidget* make_made_in_chile() {
    auto* w = new QWidget;
    auto* lay = new QHBoxLayout(w);
    lay->setContentsMargins(0, 0, 10, 0);
    lay->setSpacing(7);
    auto* text = new QLabel("Made in Chile");
    text->setObjectName("madeInChile");
    auto* flag = new QLabel;
    flag->setPixmap(chile_flag(14, qApp->devicePixelRatio()));
    lay->addWidget(text, 0, Qt::AlignVCenter);
    lay->addWidget(flag, 0, Qt::AlignVCenter);
    w->setToolTip("Hecho en Chile");
    return w;
}

// A switch with a fixed caption beside it ("Mute"), for an either/or mode.
static QWidget* make_caption_switch(ToggleSwitch* sw, const QString& caption) {
    auto* w = new QWidget;
    auto* lay = new QHBoxLayout(w);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(6);
    auto* label = new QLabel(caption);
    label->setObjectName("toggleCaption");
    lay->addWidget(sw, 0, Qt::AlignVCenter);
    lay->addWidget(label, 0, Qt::AlignVCenter);
    return w;
}

// Puts `w` in a card's Stereo column, on rows that have no stereo mode.
static void put_in_stereo_column(QWidget* card, QWidget* w) {
    // Main row: grip, name, enable slot, stereo slot, sync slot, …
    QWidget* stereo_slot = row_layout(card)->itemAt(3)->widget();
    static_cast<QHBoxLayout*>(stereo_slot->layout())->addWidget(w, 0, Qt::AlignVCenter);
}

// Puts `w` in a card's Sync column (the column right of Stereo).
static void put_in_sync_column(QWidget* card, QWidget* w) {
    QWidget* slot = card->findChild<QWidget*>("syncSlot");
    static_cast<QHBoxLayout*>(slot->layout())->addWidget(w, 0, Qt::AlignVCenter);
}

// Adds `w` at the end of a card's main row, after its knobs.
static void append_to_row(QWidget* card, QWidget* w) {
    QHBoxLayout* lay = row_layout(card);
    lay->insertWidget(lay->count() - 1, w, 0, Qt::AlignVCenter); // before the stretch
}

// Rows without Stereo or Sync (Gate, Compressor) show their gain-reduction meter
// across both switch columns; the knob column stays aligned.
static void place_across_switch_columns(QWidget* card, QWidget* w) {
    // Main row: grip, name, enable slot, stereo slot, sync slot, …
    QWidget* stereo_slot = row_layout(card)->itemAt(3)->widget();
    QWidget* sync_slot = card->findChild<QWidget*>("syncSlot");
    const int width = STEREO_SLOT_WIDTH + row_layout(card)->spacing() + SYNC_SLOT_WIDTH;
    sync_slot->hide(); // a hidden widget takes no space or spacing in the row
    stereo_slot->setFixedWidth(width);
    w->setFixedWidth(width);
    stereo_slot->layout()->addWidget(w);
}

static QString format_hz(double hz, double off_at) {
    if ((off_at > 0.0 && hz <= off_at) || (off_at < 0.0 && hz >= -off_at)) {
        return QString("Off");
    }
    return hz < 1000.0 ? QString("%1 Hz").arg(qRound(hz))
                       : QString("%1 kHz").arg(hz / 1000.0, 0, 'f', hz < 10000.0 ? 1 : 0);
}

// Frequency readout for EQ/cut knobs: "250 Hz", "3.2 kHz", or "Off" at the
// knob's open end (offAt > 0: at or below it; offAt < 0: at or above −offAt).
static std::function<QString(double)> hz_label(double off_at = 0.0) {
    return [off_at](double hz) {
        return format_hz(hz, off_at);
    };
}

MainWindow::MainWindow(QWidget* parent)
    : QMainWindow(parent)
    , engine(make_unique<AudioEngine>()) {
    setWindowTitle("NAM-X");
    // Laptop-friendly minimum; the effect strip scrolls when it doesn't fit.
    // The default size still shows the full strip — window managers clamp it
    // on smaller screens, and the session restores the user's geometry.
    setMinimumSize(1280, 720);
    resize(1800, 1000);
    setAcceptDrops(true);

    seed_starter_presets(); // before the first scan, so they are in it

    // The index starts its first scan immediately (worker thread); the panel
    // created in setupUI picks the entries up when they land.
    library_index = new LibraryIndex(this);
    {
        // The TONE3000 integration was removed (2026-10-02; it lives on the
        // experiment/tone3000 branch): drop its saved sign-in tokens and settings.
        QSettings s;
        s.remove("tone3000");
        s.remove("library/tone3000Dir");
        s.remove("library/tab");
    }
    midi_mapper = new MidiMapper(this); // targets fill in as parameters register

    setup_ui();
    register_parameters();
    setup_midi(midi_menu);

    // Status bar middle (after the left items, before the permanent right ones):
    // problems worth seeing, posted with set_notice().
    lbl_notice = new QLabel;
    lbl_notice->setObjectName("statusNotice");
    lbl_notice->setAlignment(Qt::AlignCenter);
    statusBar()->addWidget(lbl_notice, 1);

    // Debounced session save — every registry widget change restarts it, so
    // the session survives a crash without a write per knob tick. Created
    // before restoreSessionState so the restore's widget signals find it.
    session_save_timer = new QTimer(this);
    session_save_timer->setSingleShot(true);
    session_save_timer->setInterval(1000);
    connect(session_save_timer, &QTimer::timeout, this, &MainWindow::save_session_state);
    // The preset `*` follows the same changes, coalesced to one compare per
    // event-loop pass (a preset load moves dozens of widgets).
    preset_state_timer = new QTimer(this);
    preset_state_timer->setSingleShot(true);
    preset_state_timer->setInterval(50); // coalesces a knob drag's ticks
    connect(preset_state_timer, &QTimer::timeout, this, &MainWindow::update_preset_state);

    // Knob tapers (Phase 9): times, rates and frequencies on log dials.
    for (KnobWidget* k :
         {knob_gate_attack, knob_gate_release, knob_comp_attack, knob_comp_release, knob_fl_rate,
          knob_ph_rate, knob_ch_rate, knob_tr_rate, knob_del_time, knob_del_right_time}) {
        k->set_log_taper(true);
    }

    restore_session_state();
    update_inactive_controls();
    {
        QSettings s;
        const QByteArray geo = s.value("window/geometry").toByteArray();
        if (!geo.isEmpty()) {
            restoreGeometry(geo);
        }
        const QByteArray state = s.value("window/state").toByteArray();
        if (!state.isEmpty()) {
            restoreState(state); // dock position + visibility
        }
        library_dock->setFloating(false); // a floating dock without a title bar can't be moved
    }

    setup_audio();
    restore_last_files();
    restore_preset_state();

    meter_timer = new QTimer(this);
    meter_timer->setTimerType(Qt::PreciseTimer);
    meter_timer->setInterval(16);
    connect(meter_timer, &QTimer::timeout, this, &MainWindow::update_meters);
    update_meter_timer();

    status_timer = new QTimer(this);
    connect(status_timer, &QTimer::timeout, this, &MainWindow::update_status);
    status_timer->start(50);

    tuner_timer = new QTimer(this);
    connect(tuner_timer, &QTimer::timeout, this, &MainWindow::update_tuner);
    tuner_timer->start(100);
}

MainWindow::~MainWindow() {
    meter_timer->stop();
    status_timer->stop();
    tuner_timer->stop();
    session_save_timer->stop();
    preset_state_timer->stop();
    QSettings().setValue("window/geometry", saveGeometry());
    QSettings().setValue("window/state", saveState());
    save_session_state();
    save_connections();
    engine->stop();
    delete midi; // stop MIDI input before the rest of the window is torn down
    // Children holding a reference to the engine go now, not in ~QObject after the
    // engine member is gone (audit 2026-10-04, Fable item 31).
    delete settings_dialog;
    settings_dialog = nullptr;
    delete tempo_bar;
    tempo_bar = nullptr;
    delete audio_bar;
    audio_bar = nullptr;
}

QFrame* MainWindow::make_row_card(const QString& title) {
    auto* card = new QFrame;
    card->setProperty("fxCard", true); // card chrome lives in the Theme QSS
    card->setProperty("displayName", title); // context menu + drag bookkeeping
    card->setFixedHeight(ROW_CARD_HEIGHT);
    // Card = main row (+ an optional detail row, see addDetailRow).
    auto* outer = new QVBoxLayout(card);
    outer->setContentsMargins(0, 0, 0, 0);
    outer->setSpacing(0);
    auto* row = new QWidget;
    row->setObjectName("cardRow");
    row->setFixedHeight(ROW_CARD_HEIGHT - 2); // inside the 1 px border
    outer->addWidget(row);
    outer->addStretch();
    auto* lay = new QHBoxLayout(row);
    lay->setContentsMargins(10, ROW_MARGIN, 10, ROW_MARGIN);
    lay->setSpacing(10);

    // Grip column: the ≡ handle is the only place a reorder drag can start,
    // so toggle/knob clicks can never move a card.
    auto* grip = new QLabel("≡");
    grip->setObjectName("fxGrip");
    grip->setFixedWidth(GRIP_COLUMN_WIDTH);
    grip->setAlignment(Qt::AlignCenter);
    grip->setCursor(Qt::OpenHandCursor);
    grip->setToolTip("Drag to reorder");
    lay->addWidget(grip, 0, Qt::AlignVCenter);
    card_grips[card] = grip;

    auto* name = new QLabel(title);
    name->setObjectName("fxName");
    name->setFixedWidth(NAME_COLUMN_WIDTH);
    lay->addWidget(name, 0, Qt::AlignVCenter);

    return card;
}

// A row card's height: its main row and border, plus its detail rows while shown.
static void fit_card_height(QWidget* card) {
    int height =
        card->findChild<QWidget*>("cardRow", Qt::FindDirectChildrenOnly)->maximumHeight() + 2;
    QWidget* container = card->findChild<QWidget*>("cardDetail", Qt::FindDirectChildrenOnly);
    if (container && !container->isHidden()) {
        for (int i = 0; i < container->layout()->count(); ++i) {
            height += container->layout()->itemAt(i)->widget()->maximumHeight();
        }
    }
    card->setFixedHeight(height);
}

void MainWindow::fit_to_font() {
    QList<QFrame*> cards; // the row cards (the Input/Output columns have no main row)
    for (QFrame* card : findChildren<QFrame*>()) {
        if (card->findChild<QWidget*>("cardRow", Qt::FindDirectChildrenOnly)) {
            cards << card;
        }
    }
    if (cards.isEmpty()) {
        return; // before setup_ui
    }
    ensurePolished(); // the stylesheet's fonts, before measuring

    // The ‹ › arrows (preset bar, Amplifier and Cabinet rows): squares as wide as their
    // glyph makes them tall, never shorter than the buttons beside them (Save), at any
    // font — first: the rows' Sync column holds two of them.
    if (auto* save = findChild<QToolButton*>("presetTool")) {
        for (QToolButton* arrow : findChildren<QToolButton*>("heroArrow")) {
            arrow->setMinimumSize(0, 0); // its own height, not the last fixed one
            arrow->setMaximumSize(QWIDGETSIZE_MAX, QWIDGETSIZE_MAX);
            const int side = std::max(arrow->sizeHint().height(), save->sizeHint().height());
            arrow->setFixedSize(side, side);
        }
    }

    // One text column for every compact knob: the longest name or value any of them shows.
    // The rows: as tall as a knob tile (the dial, or its two text lines) and the margins.
    int text_column = KnobWidget::TEXT_COLUMN_WIDTH;
    QList<KnobWidget*> knobs;
    for (KnobWidget* k : findChildren<KnobWidget*>()) {
        if (k->is_compact()) {
            knobs << k;
            text_column = std::max(text_column, k->text_width_needed());
        }
    }
    int row_height = ROW_CARD_HEIGHT;
    for (KnobWidget* k : knobs) {
        k->set_text_column_width(text_column);
        row_height = std::max(row_height, k->sizeHint().height() + 2 * ROW_MARGIN + 2);
    }

    // Main row: grip, name, enable slot, stereo slot, sync slot, … Each column takes
    // its widest content; a hidden sync slot means a widget spans both switch columns.
    auto slot = [](QWidget* card, int index) {
        return row_layout(card)->itemAt(index)->widget();
    };
    auto sync_slot = [](QWidget* card) {
        return card->findChild<QWidget*>("syncSlot");
    };
    int name_width = NAME_COLUMN_WIDTH;
    int enable_width = ENABLE_SLOT_WIDTH;
    int stereo_width = STEREO_SLOT_WIDTH;
    int sync_width = SYNC_SLOT_WIDTH;
    for (QWidget* card : cards) {
        name_width = std::max(name_width, card->findChild<QLabel*>("fxName")->sizeHint().width());
        // The caption switches between On and Off: room for the longer one.
        auto* caption = slot(card, 2)->findChild<QLabel*>("toggleCaption");
        caption->setMinimumWidth(std::max(caption->fontMetrics().horizontalAdvance(ENABLE_ON),
                                          caption->fontMetrics().horizontalAdvance(ENABLE_OFF)));
        enable_width = std::max(enable_width, slot(card, 2)->layout()->sizeHint().width());
        if (!sync_slot(card)->isHidden()) {
            stereo_width = std::max(stereo_width, slot(card, 3)->layout()->sizeHint().width());
            sync_width = std::max(sync_width, sync_slot(card)->layout()->sizeHint().width());
        }
    }

    const int spacing = row_layout(cards.first())->spacing();
    const int indent = 10 + GRIP_COLUMN_WIDTH + name_width + enable_width + stereo_width +
                       sync_width + 5 * spacing;
    for (QWidget* card : cards) {
        card->findChild<QLabel*>("fxName")->setFixedWidth(name_width);
        slot(card, 2)->setFixedWidth(enable_width);
        if (sync_slot(card)->isHidden()) {
            const int across = stereo_width + spacing + sync_width;
            slot(card, 3)->setFixedWidth(across);
            slot(card, 3)->layout()->itemAt(0)->widget()->setFixedWidth(across);
        } else {
            slot(card, 3)->setFixedWidth(stereo_width);
            sync_slot(card)->setFixedWidth(sync_width);
        }
        card->findChild<QWidget*>("cardRow", Qt::FindDirectChildrenOnly)
            ->setFixedHeight(row_height - 2);
        if (QWidget* container = card->findChild<QWidget*>("cardDetail")) {
            for (int i = 0; i < container->layout()->count(); ++i) {
                QWidget* row = container->layout()->itemAt(i)->widget();
                row->setFixedHeight(row_height + DETAIL_ROW_HEIGHT - ROW_CARD_HEIGHT);
                row->layout()->setContentsMargins(indent, 0, 10, 8);
            }
        }
        fit_card_height(card);
    }

    // The library's All / ★ / Recent as tall as the Sort box beside them (a native style's
    // combo box can be taller than NAM-X's own buttons — Union's is).
    if (auto* sort = findChild<QComboBox*>("librarySort")) {
        for (QToolButton* mode : findChildren<QToolButton*>("libraryMode")) {
            mode->setFixedHeight(sort->sizeHint().height());
        }
    }

    // The status bar measures its items when they are added — before the stylesheet and
    // the font reach them — and again on a layout request.
    QCoreApplication::postEvent(statusBar(), new QEvent(QEvent::LayoutRequest));
}

KnobWidget* MainWindow::late_knob(const QString& group, const QString& key, KnobWidget* k,
                                  std::function<void(double)> apply) {
    late_params.push_back([this, group, key, k, apply] {
        knob_param(group, key, k, apply);
    });
    return k;
}

// Shows or hides a card's detail rows and resizes the card to fit.
static void show_details(QWidget* card, QWidget* container, QToolButton* more, bool open) {
    container->setVisible(open);
    fit_card_height(card);
    more->setText(open ? "▴" : "▾");
    more->setToolTip(open ? "Fewer controls" : "More controls");
}

// The ▾ button: show/hide the details and remember it per card across sessions.
static void toggle_details(QWidget* card, QWidget* container, QToolButton* more,
                           const QString& name, bool open) {
    show_details(card, container, more, open);
    QSettings s;
    QStringList expanded = s.value("ui/expandedCards").toStringList();
    expanded.removeAll(name);
    if (open) {
        expanded << name;
    }
    s.setValue("ui/expandedCards", expanded);
}

void MainWindow::add_detail_row(QWidget* card, const QList<QWidget*>& widgets) {
    // All detail rows of a card live in one container behind one ▾ toggle;
    // a second call adds a second row.
    QWidget* container = card->findChild<QWidget*>("cardDetail", Qt::FindDirectChildrenOnly);
    const bool first = !container;
    if (first) {
        container = new QWidget;
        container->setObjectName("cardDetail");
        auto* v = new QVBoxLayout(container);
        v->setContentsMargins(0, 0, 0, 0);
        v->setSpacing(0);
        container->hide();
        static_cast<QVBoxLayout*>(card->layout())->insertWidget(1, container);
    }
    auto* row = new QWidget;
    row->setFixedHeight(DETAIL_ROW_HEIGHT);
    auto* lay = new QHBoxLayout(row);
    // Indent to the knob column: margin + grip + name + enable, stereo and sync slots
    // (fit_to_font redoes it with the columns' final widths).
    const int indent = 10 + GRIP_COLUMN_WIDTH + NAME_COLUMN_WIDTH + ENABLE_SLOT_WIDTH +
                       STEREO_SLOT_WIDTH + SYNC_SLOT_WIDTH + 5 * 10;
    lay->setContentsMargins(indent, 0, 10, 8);
    lay->setSpacing(10);
    for (QWidget* w : widgets) {
        lay->addWidget(w, 0, Qt::AlignVCenter);
    }
    lay->addStretch();
    container->layout()->addWidget(row);

    QToolButton* more = card->findChild<QToolButton*>("cardMore");
    if (!first) {
        // Re-apply the current state with the new height.
        if (more && more->isChecked()) {
            fit_card_height(card);
        }
        return;
    }

    const QString name = card->property("displayName").toString();
    more = new QToolButton;
    more->setObjectName("cardMore");
    more->setCheckable(true);
    more->setFocusPolicy(Qt::NoFocus);
    more->setAutoRaise(true);
    row_layout(card)->addWidget(more, 0, Qt::AlignVCenter); // after the stretch: right edge
    connect(more, &QToolButton::toggled, this, [card, container, more, name](bool open) {
        toggle_details(card, container, more, name, open);
    });
    const bool open = QSettings().value("ui/expandedCards").toStringList().contains(name);
    more->setChecked(open);
    show_details(card, container, more, open);
}

QWidget* MainWindow::make_effect_row(const QString& title, ToggleSwitch*& toggle_out,
                                     const std::initializer_list<KnobWidget*>& knobs,
                                     ToggleSwitch** stereo_toggle_out) {
    QFrame* card = make_row_card(title);
    QHBoxLayout* lay = row_layout(card);

    toggle_out = new ToggleSwitch;
    toggle_out->setCheckable(true);
    toggle_out->setChecked(false);
    lay->addWidget(make_enable_slot(toggle_out), 0, Qt::AlignVCenter);

    lay->addWidget(make_stereo_slot(stereo_toggle_out), 0, Qt::AlignVCenter);
    lay->addWidget(make_sync_slot(), 0, Qt::AlignVCenter);

    for (auto* k : knobs) {
        lay->addWidget(k, 0, Qt::AlignVCenter);
    }

    lay->addStretch();
    return card;
}

// GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): used by the disabled
// Cabinet Blend knob.
// // Cabinet blend readout: "A = B", "A 70", "B 65".
// static QString format_blend(double v) {
//     const int b = static_cast<int>(std::lround(v));
//     return b == 50  ? QString("A = B")
//            : b < 50 ? QString("A %1").arg(100 - b)
//                     : QString("B %1").arg(b);
// }

// GUIDELINE EXCEPTION (commented-out code): used by the disabled Chorus Mode knob.
// static QString format_chorus_mode(double v) {
//     static const char* names[] = {"Normal", "Tri", "Vintage", "Spatial"};
//     return QString(names[std::clamp(static_cast<int>(std::lround(v)), 0, 3)]);
// }

// Whole steps as "+3 st"; Transpose's continuous mode adds a decimal ("+3.4 st").
static QString format_semitones(double v) {
    const double tenths = std::round(v * 10.0) / 10.0;
    if (tenths == 0.0) {
        return QString("0 st");
    }
    const bool whole = std::fmod(tenths, 1.0) == 0.0;
    return QString("%1%2 st").arg(tenths > 0 ? "+" : "").arg(tenths, 0, 'f', whole ? 0 : 1);
}

// Reverse switch for a pedal-like knob (Stereo column): MIDI controllers sweep that
// knob backwards while it's on (MidiTarget::reverse).
static ToggleSwitch* make_reverse_switch(QWidget* card, const QString& knob_name) {
    auto* sw = new ToggleSwitch;
    sw->setCheckable(true);
    sw->setToolTip(QString("Reverse the expression pedal: heel and toe swap for every MIDI "
                           "controller mapped to %1")
                       .arg(knob_name));
    put_in_stereo_column(card, make_caption_switch(sw, "Reverse"));
    return sw;
}

// Dimmed, still adjustable, with the reason added to the tooltip: `w` is what fades,
// `tip` carries the tooltip (a caption switch fades as a whole, its switch has the tip).
// A pedal knob's 0–100 % as its clock position: 0 = 7:00, 50 = 12:00, 100 = 5:00 (to the
// nearest 5 minutes).
static QString clock_position(double pct) {
    const int minutes = static_cast<int>(std::lround(std::clamp(pct, 0.0, 100.0) * 1.2)) * 5;
    const int hour = (6 + minutes / 60) % 12 + 1;
    return QString("%1:%2").arg(hour).arg(minutes % 60, 2, 10, QChar('0'));
}

static void set_inactive(QWidget* w, QWidget* tip, bool inactive, const QString& why) {
    if (!tip->property("activeToolTip").isValid()) {
        tip->setProperty("activeToolTip", tip->toolTip());
    }
    const QString base = tip->property("activeToolTip").toString();
    if (inactive) {
        auto* fade = new QGraphicsOpacityEffect(w);
        fade->setOpacity(0.35);
        w->setGraphicsEffect(fade);
        tip->setToolTip(base + "\n\nNot in use: " + why);
    } else {
        w->setGraphicsEffect(nullptr);
        tip->setToolTip(base);
    }
}

// Names a knob and sets the tooltip set_inactive() builds on; true for a name the knob
// hasn't had before.
static bool describe(KnobWidget* k, const QString& name, const QString& tip) {
    k->setProperty("activeToolTip", tip);
    k->setToolTip(tip);
    return k->set_label(name);
}

// A knob that is a pedal knob's 0–100 % shows the pedal's clock position; otherwise its
// number and unit.
static void show_clock(KnobWidget* k, bool on) {
    k->set_value_formatter(on ? clock_position : std::function<QString(double)>{});
}

void MainWindow::describe_controls() {
    bool new_name = false;
    // Noise Gate | NS-2
    const bool ns2 = std::lround(knob_gate_type->value()) == NoiseGateProcessor::NS2;
    if (ns2) {
        new_name |=
            describe(knob_gate_thresh, "Threshold",
                     "The NS-2's Threshold: the level where it opens (about −74 to −32 dB). Below "
                     "it the pedal doesn't mute: it turns the sound down gently, and keeps sinking "
                     "while you stay quiet. Raise it until the hiss between notes is gone");
        new_name |=
            describe(knob_gate_release, "Decay",
                     "The NS-2's Decay: how long a fading note stays open before the pedal starts "
                     "turning it down (25–460 ms). Longer lets sustained notes ring; shorter "
                     "tightens palm mutes and stops");
    } else {
        new_name |=
            describe(knob_gate_thresh, "Threshold",
                     "The level below which the gate closes. Raise it until the hiss between notes "
                     "is gone; too high and it chops the ends of your notes");
        new_name |=
            describe(knob_gate_release, "Release",
                     "How long the gate takes to close once you stop playing. Longer lets notes "
                     "fade out naturally; shorter cuts the noise sooner");
    }
    new_name |=
        describe(knob_gate_attack, "Attack",
                 "How fast the gate opens when you play. Short keeps the pick's attack; longer "
                 "softens it into a fade-in");

    // Compressor | CS-3
    const bool cs3 = std::lround(knob_comp_type->value()) != CompressorProcessor::COMPRESSOR;
    if (cs3) {
        new_name |=
            describe(knob_comp_thresh, "Sustain",
                     "The CS-3's Sustain, shown as the input level that reaches the pedal's fixed "
                     "ceiling. Lower = more sustain: quiet notes are lifted to the same level and "
                     "a note holds longer before it fades (and the hiss comes up with it)");
        new_name |=
            describe(knob_comp_release, "Attack",
                     "The CS-3's Attack, shown as how long the volume takes to come back after a "
                     "loud pick (44–458 ms). Short lets every pick's snap through — a spanky, "
                     "percussive sound; long evens the notes out into a smooth, squashed sustain");
        new_name |= describe(knob_comp_makeup, "Level", "The CS-3's Level: the output volume");
        // The Compressor type's Attack is dimmed here; "Attack" is now the pedal's.
        new_name |= describe(knob_comp_attack, "Unused", "The Compressor type's attack time");
    } else {
        new_name |=
            describe(knob_comp_thresh, "Threshold",
                     "The level where compression starts. Lower = more of your playing is "
                     "squeezed: more sustain, less difference between soft and hard picking");
        new_name |=
            describe(knob_comp_release, "Release",
                     "How fast the volume comes back after the compressor turned it down. Short "
                     "sounds lively and can pump; long sounds smooth and even");
        new_name |=
            describe(knob_comp_makeup, "Level",
                     "Make-up gain after the compressor, to bring the squeezed signal back up");
        new_name |=
            describe(knob_comp_attack, "Attack",
                     "How quickly it clamps down on a loud pick. Longer lets the pick's snap "
                     "through before the squeeze, shorter flattens it");
    }
    new_name |=
        describe(knob_comp_ratio, "Ratio",
                 "How hard it squeezes above the threshold: 2:1 is gentle, 10:1 and up is close "
                 "to a limiter");
    new_name |=
        describe(knob_comp_cs3_tone, "Tone",
                 "The CS-3's Tone: up brightens, down darkens (a tilt around 1 kHz). 12:00 is "
                 "neutral");
    show_clock(knob_comp_cs3_tone, true);

    // Wah | AW-3 Up / Down / Sharp
    const long wah_type = std::lround(knob_wah_type->value());
    const bool aw3 = wah_type != DynamicWahProcessor::WAH;
    const bool down = wah_type == DynamicWahProcessor::AW3_DOWN;
    if (aw3) {
        new_name |=
            describe(knob_wah_sens, "Sens",
                     down ? "The AW-3's Sens: how far your picking pulls the filter down. At 7:00 "
                            "it doesn't move; past 12:00 even light picking pulls it all the way "
                            "(to about 400 Hz). Low settings stop it partway (about 1 kHz at 9:00)"
                          : "The AW-3's Sens: how far your picking opens the filter. At 7:00 it "
                            "doesn't move; past 12:00 even light picking opens it all the way (to "
                            "about 2.2 kHz). Low settings stop it partway (about 630 Hz at 9:00)");
        new_name |=
            describe(knob_wah_pos, "Manual",
                     down ? "The AW-3's Manual: where the filter rests while you're not playing, "
                            "from 840 Hz at 7:00 to 4 kHz at 5:00. Playing pulls it down from "
                            "here. Map an expression pedal here to move the rest point"
                          : "The AW-3's Manual: where the filter rests while you're not playing, "
                            "from a deep 190 Hz at 7:00 to 520 Hz at 5:00 (most of the change "
                            "comes after 2:00). Playing opens it from here");
        new_name |=
            describe(knob_wah_mix, "Mix",
                     "Blends your dry signal back in; 100 % is the pedal alone (the real pedal "
                     "has no mix)");
    } else {
        new_name |=
            describe(knob_wah_sens, "Sensitivity",
                     "How strongly your playing sweeps the filter (Auto mode). Higher = lighter "
                     "picking already opens it all the way");
        new_name |=
            describe(knob_wah_pos, "Position",
                     "Where the filter sits in Manual mode: heel (0 %, dark) to toe (100 %, "
                     "bright). Map an expression pedal here");
        new_name |=
            describe(knob_wah_mix, "Mix", "The wah against your dry signal; 100 % is the wah only");
    }
    show_clock(knob_wah_sens, aw3);
    show_clock(knob_wah_pos, aw3);
    new_name |=
        describe(knob_wah_res, "Resonance",
                 "How sharp the filter's peak is: low is a gentle tone sweep, high a vocal, "
                 "quacky one");
    new_name |=
        describe(knob_wah_aw3_decay, "Decay",
                 "The AW-3's Decay: how slowly the filter returns to rest after you play. 7:00 "
                 "snaps back in about a third of a second, 5:00 glides back over about 2 seconds");

    // Flanger | BF-3
    const bool bf3 = std::lround(knob_fl_type->value()) != FlangerProcessor::FLANGER;
    if (bf3) {
        new_name |=
            describe(knob_fl_range, "Manual",
                     "The BF-3's Manual: where the sweep sits. Low is a short delay — bright and "
                     "metallic (the pedal fully clockwise); 100 % the long, low, jet-like end "
                     "(fully counter-clockwise). With Depth at 0 it sets a fixed tone");
        new_name |=
            describe(knob_fl_feedback, "Res",
                     "The BF-3's Res: how much of the flanged sound is fed back. Up = a sharper, "
                     "ringing, whistling sweep (it never runs away into oscillation)");
        new_name |=
            describe(knob_fl_depth, "Depth",
                     "The BF-3's Depth: how far the sweep travels from Manual. 0 % holds it still");
        new_name |=
            describe(knob_fl_rate, "Rate", "The BF-3's Rate: how fast the sweep goes up and down");
    } else {
        new_name |=
            describe(knob_fl_range, "Range",
                     "The delay the sweep works around: low = short and metallic, high = long and "
                     "jet-like");
        new_name |=
            describe(knob_fl_feedback, "Feedback",
                     "Feeds the flanged sound back into itself for a sharper, ringing, metallic "
                     "sweep; negative values give a hollower one");
        new_name |=
            describe(knob_fl_depth, "Depth",
                     "How far the sweep travels. 0 % holds it still: a fixed metallic tone set by "
                     "Range");
        new_name |=
            describe(knob_fl_rate, "Rate",
                     "How fast the sweep goes up and down: slow is a long jet-plane swoosh, fast a "
                     "wobbly warble. Sync locks it to the tempo");
    }
    new_name |= describe(knob_fl_mix, "Mix",
                         "The flanged sound against your dry signal; around 50 % gives the deepest "
                         "notches");

    // Phaser | PH-3
    const bool ph3 = std::lround(knob_ph_type->value()) != PhaserProcessor::PHASE_90;
    if (ph3) {
        new_name |=
            describe(knob_ph_rate, "Rate",
                     "The PH-3's Rate: how fast the sweep moves (in Rise and Fall, how fast it "
                     "climbs or falls; in Step, how fast it steps). All the way down is Stop, the "
                     "pedal's 7:00: the sweep freezes where it is");
        new_name |= describe(
            knob_ph_depth, "Depth",
            "The PH-3's Depth: how wide the sweep is. At 0 the sweep stands still, a fixed "
            "filter tone");
        new_name |=
            describe(knob_ph_feedback, "Res",
                     "The PH-3's Res: feeds the sound back for deeper notches and a sharper, more "
                     "vocal sweep. 90 % is the pedal fully clockwise");
    } else {
        new_name |=
            describe(knob_ph_rate, "Rate",
                     "How fast the swirl moves. All the way down is Stop: the sweep freezes where "
                     "it is, a fixed filter tone. Sync locks it to the tempo");
        new_name |=
            describe(knob_ph_depth, "Depth", "How wide the sweep is: lower is a subtler swirl");
        new_name |=
            describe(knob_ph_feedback, "Feedback",
                     "Feeds the phased sound back into itself: deeper notches and a more vocal, "
                     "ringing sweep");
    }
    new_name |= describe(knob_ph_mix, "Mix",
                         "The phased sound against your dry signal; 50 % gives the deepest swirl");

    // Chorus | CE-5
    const bool ce5 = std::lround(knob_ch_type->value()) == ChorusProcessor::CE5;
    if (ce5) {
        new_name |=
            describe(knob_ch_mix, "E.Level",
                     "The CE-5's E.Level: how loud the chorus is beside your dry signal. The dry "
                     "always stays at full level, and the chorus never quite mutes");
        new_name |= describe(knob_ch_rate, "Rate", "The CE-5's Rate: how fast the chorus moves");
        new_name |=
            describe(knob_ch_depth, "Depth",
                     "The CE-5's Depth: how deep the pitch wobble is; at 0 there's barely any "
                     "movement");
    } else {
        new_name |= describe(knob_ch_mix, "Mix", "The chorus against your dry signal");
        new_name |=
            describe(knob_ch_rate, "Rate",
                     "How fast the pitch wobbles: slow is a lush shimmer, fast a vibrato-like "
                     "warble. Sync locks it to the tempo");
        new_name |= describe(knob_ch_depth, "Depth",
                             "How much the pitch wobbles: more = a wider, deeper "
                             "chorus");
    }
    new_name |=
        describe(knob_ch_ce5_low, "Low",
                 "The CE-5's Low filter (the outer knob): fully clockwise is open; turning it "
                 "down thins the chorus's bass (the dry isn't touched)");
    new_name |=
        describe(knob_ch_ce5_high, "High",
                 "The CE-5's High filter (the inner knob): fully clockwise is open; turning it "
                 "down darkens the chorus (the dry isn't touched)");
    show_clock(knob_ch_ce5_low, true);
    show_clock(knob_ch_ce5_high, true);

    // Tremolo | TR-2
    const bool tr2 = std::lround(knob_tr_type->value()) == TremoloProcessor::TR2;
    new_name |= describe(knob_tr_rate, "Rate",
                         QString(tr2 ? "The TR-2's Rate: how fast" : "How fast") +
                             " the volume pulses. Sync locks it to the tempo");
    new_name |=
        describe(knob_tr_depth, "Depth",
                 tr2 ? "The TR-2's Depth: how deep the pulse is; fully up it chops to near silence"
                     : "How deep the pulse is: 0 % changes nothing, 100 % drops to silence on each "
                       "pulse");
    new_name |=
        describe(knob_tr_wave, "Wave",
                 "The TR-2's Wave: the pulse's shape, from a smooth triangle (7:00) to a hard "
                 "on/off square (5:00)");
    show_clock(knob_tr_depth, tr2);
    show_clock(knob_tr_wave, true);

    // Delay | DD-8
    const bool dd8 = std::lround(knob_del_type->value()) != DelayProcessor::DIGITAL;
    const bool stereo_delay = sw_delay_stereo->isChecked();
    if (dd8) {
        new_name |= describe(
            knob_del_mix, "E.Level",
            "The DD-8's E.Level: how loud the repeats are. Your dry signal always stays at "
            "full level");
        new_name |=
            describe(knob_del_feedback, "F.Back",
                     "The DD-8's F.Back: how many repeats. Fully up (90 %, the pedal's 5:00) they "
                     "never fade; in Analog they slowly build up");
    } else {
        new_name |= describe(knob_del_mix, "Mix", "The repeats against your dry signal");
        new_name |=
            describe(knob_del_feedback, "Feedback",
                     "How many repeats: low is a single slapback, high long trails that fade "
                     "slowly");
    }
    new_name |=
        describe(knob_del_time, dd8 && !stereo_delay ? "Time" : "L/Mono Time",
                 QString(dd8 ? "The DD-8's Time: the" : "The") +
                     " gap between repeats (with Stereo on, the left side's). Sync locks it to the "
                     "tempo as a note value");

    // Reverb | RV-6: Mix, Decay and Damping are the pedal's Level, Time and Tone.
    const long rev_type = std::lround(knob_rev_type->value());
    const bool rv6 = rev_type >= static_cast<long>(ReverbProcessor::Type::RV6_MODULATE);
    if (rv6) {
        // The pedal's decay at 1 kHz at Time 7:00 / 12:00 / 5:00 (the study's five-point law).
        static const char* const times[] = {"0.8 / 5.3 / 13.5", "1.1 / 2.7 / 6.7",
                                            "0.7 / 3.0 / 11.1", "0.6 / 3.7 / 9.6",
                                            "0.4 / 1.3 / 5.1",  "2.7 / 8.5 / 14.9"};
        const auto mode =
            static_cast<size_t>(rev_type - static_cast<long>(ReverbProcessor::Type::RV6_MODULATE));
        new_name |=
            describe(knob_rev_mix, "Level",
                     "The RV-6's Level: how loud the reverb is beside your dry signal, which "
                     "always stays at full level. 7:00 is off; 12:00 is 12 dB under 5:00");
        new_name |= describe(
            knob_rev_room, "Time",
            QString("The RV-6's Time: how long the reverb lasts — %1 s at 7:00 / 12:00 / 5:00 "
                    "in this mode. Little changes up to 9:00; most of the range is between 9:00 "
                    "and 3:00. As on the pedal, a longer tail starts quieter")
                .arg(times[std::min<size_t>(mode, 5)]));
        new_name |=
            describe(knob_rev_damping, "Tone",
                     "The RV-6's Tone: below 12:00 the reverb gets darker and fuller (treble "
                     "down, bass up); above, brighter (the treble lifted up to about 10 dB)");
        show_clock(knob_rev_room, true);
    } else {
        new_name |= describe(knob_rev_mix, "Mix", "The reverb against your dry signal");
        new_name |=
            describe(knob_rev_room, "Decay",
                     "Decay: how long the tail takes to fade by 60 dB, 0.2–10 s (the shortest "
                     "settings bottom out at ~0.6 s on Plate and ~0.3 s on Hall)");
        new_name |= describe(knob_rev_damping, "Damping",
                             "How fast the tail loses its treble: high is a dark, soft room, "
                             "low a bright, splashy one");
        // Decay keeps its 0–100 position (the preset key roomSize) and shows the decay time.
        knob_rev_room->set_value_formatter([](double v) {
            const double s = ReverbProcessor::decay_seconds(static_cast<float>(v));
            return QString("%1 s").arg(s, 0, 'f', s < 1.0 ? 2 : 1);
        });
    }
    show_clock(knob_rev_mix, rv6);
    show_clock(knob_rev_damping, rv6);

    // Octave (OC-5): Vintage's −2 OCT is Poly's Range.
    const bool poly = std::lround(knob_octave_mode->value()) == OctaveProcessor::POLY;
    new_name |= describe(knob_octave_direct, "Direct",
                         "The OC-5's Direct: your dry signal's level; 12:00 is unity");
    new_name |=
        describe(knob_octave_down, "−1 OCT", "The OC-5's −1 OCT: the octave below, its level");
    new_name |=
        describe(knob_octave_up, "+1 OCT", "The OC-5's +1 OCT: the octave above, its level");
    if (poly) {
        new_name |=
            describe(knob_octave_down2, "Range",
                     "The OC-5's Range (Poly): the highest note the octave below still follows. At "
                     "7:00 only the lowest note of a chord, as a clean sine an octave under it; "
                     "12:00 shifts notes up to about 520 Hz, 5:00 up to about 1.1 kHz");
    } else {
        new_name |=
            describe(knob_octave_down2, "−2 OCT",
                     "The OC-5's −2 OCT (Vintage): two octaves below, its level — the big, buzzy "
                     "sub");
    }
    for (KnobWidget* k :
         {knob_octave_direct, knob_octave_down, knob_octave_up, knob_octave_down2}) {
        show_clock(k, true);
    }
    if (new_name) {
        fit_to_font(); // a longer name may need a wider text column
    }
}

void MainWindow::update_inactive_controls() {
    describe_controls();
    const bool ns2 = std::lround(knob_gate_type->value()) == NoiseGateProcessor::NS2;
    set_inactive(knob_gate_attack, knob_gate_attack, ns2, "the NS-2 opens at once");
    const bool mono_delay = !sw_delay_stereo->isChecked();
    const QString why_mono = "with Stereo off the delay is one line, at L/Mono Time";
    set_inactive(knob_del_right_time, knob_del_right_time, mono_delay, why_mono);
    KnobWidget* right_note = sync_of(knob_del_right_time).note_knob;
    set_inactive(right_note, right_note, mono_delay, why_mono);
    const bool dd8 = std::lround(knob_del_type->value()) != DelayProcessor::DIGITAL;
    const QString why_dd8 = "the DD-8 types have the pedal's own saturation and no shimmer";
    set_inactive(knob_del_saturation, knob_del_saturation, dd8, why_dd8);
    set_inactive(knob_del_shimmer, knob_del_shimmer, dd8, why_dd8);
    const bool ce5 = std::lround(knob_ch_type->value()) == ChorusProcessor::CE5;
    const QString why_ce5 = "the CE-5 type's filter knobs (the Chorus type has none)";
    set_inactive(knob_ch_ce5_low, knob_ch_ce5_low, !ce5, why_ce5);
    set_inactive(knob_ch_ce5_high, knob_ch_ce5_high, !ce5, why_ce5);
    const bool bf3 = std::lround(knob_fl_type->value()) != FlangerProcessor::FLANGER;
    set_inactive(knob_fl_mix, knob_fl_mix, bf3,
                 "the BF-3 types have no mix: the pedal's dry/wet balance is fixed");
    const bool cs3 = std::lround(knob_comp_type->value()) != CompressorProcessor::COMPRESSOR;
    const QString why_cs3 = "the CS-3 has a fixed ratio and one Attack knob (here Release)";
    set_inactive(knob_comp_ratio, knob_comp_ratio, cs3, why_cs3);
    set_inactive(knob_comp_attack, knob_comp_attack, cs3, why_cs3);
    set_inactive(knob_comp_cs3_tone, knob_comp_cs3_tone, !cs3,
                 "the CS-3 type's Tone knob (the Compressor type has none)");

    const long phaser_type = std::lround(knob_ph_type->value());
    set_inactive(knob_ph_mix, knob_ph_mix, phaser_type != PhaserProcessor::PHASE_90,
                 "the PH-3 types have no mix: the pedal's dry/wet balance is fixed");
    set_inactive(knob_ph_depth, knob_ph_depth,
                 phaser_type == PhaserProcessor::PH3_RISE ||
                     phaser_type == PhaserProcessor::PH3_FALL,
                 "the PH-3's Rise and Fall sweep endlessly: Depth does nothing there");

    const bool aw3 = std::lround(knob_wah_type->value()) != DynamicWahProcessor::WAH;
    const bool manual = sw_wah_manual->isChecked() && !aw3;
    set_inactive(knob_wah_sens, knob_wah_sens, manual,
                 "in Manual mode Position sweeps the wah, not your playing");
    set_inactive(knob_wah_pos, knob_wah_pos, !manual && !aw3,
                 "in Auto mode your playing sweeps the wah; turn Manual on to use Position");
    set_inactive(sw_wah_reverse->parentWidget(), sw_wah_reverse, !manual && !aw3,
                 "Reverse flips Position, which only works in Manual mode");
    const QString why_aw3 = "the AW-3 has a fixed resonance and no pedal mode";
    set_inactive(knob_wah_res, knob_wah_res, aw3, why_aw3);
    set_inactive(sw_wah_manual->parentWidget(), sw_wah_manual, aw3, why_aw3);
    set_inactive(knob_wah_aw3_decay, knob_wah_aw3_decay, !aw3,
                 "the AW-3 types' Decay knob (the Wah type has none)");
    set_inactive(knob_tr_wave, knob_tr_wave,
                 std::lround(knob_tr_type->value()) != TremoloProcessor::TR2,
                 "the Sine type has one shape; Wave is the TR-2's");
    const bool rv6 = std::lround(knob_rev_type->value()) >=
                     static_cast<long>(ReverbProcessor::Type::RV6_MODULATE);
    const QString why_rv6 = "the RV-6 types have the pedal's own stereo, start and tone";
    for (KnobWidget* k : {knob_rev_width, knob_rev_pre, sync_of(knob_rev_pre).note_knob,
                          knob_rev_low_cut, knob_rev_high_cut}) {
        set_inactive(k, k, rv6, why_rv6);
    }
    ToggleSwitch* pre_sync = sync_of(knob_rev_pre).sync;
    set_inactive(pre_sync->parentWidget(), pre_sync, rv6, why_rv6);
    set_inactive(knob_rev_shimmer, knob_rev_shimmer, rv6,
                 "the RV-6's Shimmer is a mode of its own (Type); the other modes have none");
    const bool ge7 = std::lround(knob_eq_type->value()) == EQProcessor::GE7;
    for (KnobWidget* k : eq_parametric_knobs) {
        set_inactive(k, k, ge7, "the GE-7 type uses its own sliders (the second detail row)");
    }
    for (KnobWidget* k : eq_ge7_knobs) {
        set_inactive(k, k, !ge7, "the GE-7 type's sliders (set Type to GE-7)");
    }
}

void MainWindow::setup_ui() {
    auto* central = new QWidget(this);
    setCentralWidget(central);
    auto* root_layout = new QVBoxLayout(central);
    root_layout->setContentsMargins(8, 4, 8, 6);
    root_layout->setSpacing(4);

    // Menu bar
    QMenu* library_menu = nullptr;
    QMenu* preset_menu = nullptr;
    QMenu* midi_top_menu = nullptr;
    {
        QMenuBar* mb = menuBar();
        mb->setCornerWidget(make_made_in_chile(), Qt::TopRightCorner);
        preset_menu = mb->addMenu("Preset");
        QAction* act_save = preset_menu->addAction(QIcon::fromTheme("document-save"), "Save");
        act_save->setShortcut(QKeySequence::Save); // Ctrl+S
        connect(act_save, &QAction::triggered, this, &MainWindow::on_save_preset);
        QAction* act_save_as =
            preset_menu->addAction(QIcon::fromTheme("document-save-as"), "Save As…");
        act_save_as->setShortcut(QKeySequence("Ctrl+Shift+S"));
        connect(act_save_as, &QAction::triggered, this, &MainWindow::on_save_preset_as);
        QAction* act_load = preset_menu->addAction(QIcon::fromTheme("document-open"), "Open…");
        act_load->setShortcut(QKeySequence::Open); // Ctrl+O
        connect(act_load, &QAction::triggered, this, &MainWindow::on_load_preset);
        preset_menu->addSeparator();
        connect(preset_menu->addAction(QIcon::fromTheme("document-import"), "Import…"),
                &QAction::triggered, this, &MainWindow::on_import_presets);
        connect(preset_menu->addAction(QIcon::fromTheme("document-export"), "Export…"),
                &QAction::triggered, this, &MainWindow::on_export_preset);
        preset_menu->addSeparator();
        connect(preset_menu->addAction(QIcon::fromTheme("document-open-folder"), "Show in Folder"),
                &QAction::triggered, this, &MainWindow::on_locate_preset);
        connect(preset_menu->addAction(QIcon::fromTheme("edit-delete"), "Delete…"),
                &QAction::triggered, this, &MainWindow::on_delete_preset);
        preset_menu->addSeparator();
        connect(
            preset_menu->addAction(QIcon::fromTheme("document-revert"), "Reset All to Defaults…"),
            &QAction::triggered, this, &MainWindow::on_reset_all);

        library_menu = mb->addMenu("Library"); // filled once the dock exists (below)
        midi_top_menu = mb->addMenu("MIDI"); // filled by setupMidi

        QMenu* settings_menu = mb->addMenu("Settings");
        QAction* act_settings =
            settings_menu->addAction(QIcon::fromTheme("configure"), "Configure NAM-X…");
        act_settings->setShortcut(QKeySequence("Ctrl+Shift+,")); // KDE's Preferences key
        connect(act_settings, &QAction::triggered, this, [this] {
            open_settings(SettingsDialog::Page::AUDIO);
        });
        connect(settings_menu->addAction(QIcon::fromTheme("configure-shortcuts"),
                                         "Keyboard Shortcuts…"),
                &QAction::triggered, this, [this] {
                    open_settings(SettingsDialog::Page::SHORTCUTS);
                });
        if (appimage::is_running_as_appimage()) {
            // Add / remove the AppImage's launcher; the label follows the current state.
            settings_menu->addSeparator();
            QAction* act_menu_entry = settings_menu->addAction(QString());
            connect(settings_menu, &QMenu::aboutToShow, this, [act_menu_entry] {
                act_menu_entry->setText(appimage::is_added_to_menu()
                                            ? "Remove from Applications Menu"
                                            : "Add to Applications Menu");
            });
            connect(act_menu_entry, &QAction::triggered, this, [this] {
                expected<void, QString> done = appimage::is_added_to_menu()
                                                   ? appimage::remove_from_menu()
                                                   : appimage::add_to_menu();
                if (!done) {
                    QMessageBox::warning(this, "Applications Menu", done.error());
                }
            });
        }

        QMenu* help_menu = mb->addMenu("Help");
        connect(
            help_menu->addAction(QApplication::windowIcon(), "About NAM-X"), &QAction::triggered,
            this, [this] {
                QMessageBox::about(
                    this, "About NAM-X",
                    QString(
                        "<b>NAM-X</b> v%1<br><br>"
                        "Standalone player for Neural Amp Modeler profiles.<br>"
                        "Built on <a href=\"https://github.com/sdatkinson/NeuralAmpModelerCore\">"
                        "NeuralAmpModelerCore</a> by Steven Atkinson.<br><br>"
                        "Not affiliated with the official Neural Amp Modeler plugin.")
                        .arg(QApplication::applicationVersion()));
            });
    }

    // ---- Preset bar (top): name, ‹ ›, Save, quick slots, A/B, Preset menu.
    preset_bar = new PresetBar(*library_index);
    root_layout->addWidget(preset_bar);
    connect(preset_bar, &PresetBar::preset_chosen, this, [this](const QString& p) {
        load_preset_file(p);
    });
    connect(preset_bar, &PresetBar::step_requested, this, &MainWindow::step_preset);
    connect(preset_bar, &PresetBar::save_requested, this, &MainWindow::on_save_preset);
    connect(preset_bar, &PresetBar::save_as_requested, this, &MainWindow::on_save_preset_as);
    connect(preset_bar, &PresetBar::ab_switch_requested, this, &MainWindow::switch_ab);
    connect(preset_bar, &PresetBar::ab_copy_requested, this, &MainWindow::copy_ab);

    // ---- Tempo bar: global tempo (session setting) + metronome.
    tempo_bar = new TempoBar(engine->get_metronome());
    bpm = tempo_bar->get_bpm();
    root_layout->addWidget(tempo_bar);
    connect(tempo_bar, &TempoBar::bpm_changed, this, &MainWindow::set_tempo);

    // ---- Status bar (bottom right): backend, rate, buffer, latency, devices.
    audio_bar = new AudioStatusBar(*engine);
    statusBar()->setSizeGripEnabled(false);
    statusBar()->addPermanentWidget(audio_bar);
    lbl_rig_status = new QLabel;
    lbl_rig_status->setObjectName("statusItem");
    lbl_rig_status->setTextFormat(Qt::RichText);
    statusBar()->addWidget(lbl_rig_status);
    connect(audio_bar, &AudioStatusBar::device_selection_changed, this,
            &MainWindow::restart_audio_with_current_devices);
    connect(audio_bar, &AudioStatusBar::reconnect_requested, this,
            &MainWindow::restart_audio_with_current_devices);

    // Scrollable effect strip
    // (NAM model / IR file pickers live inside the Amp and IR rows below.)
    auto* scroll = new QScrollArea;
    scroll->setWidgetResizable(true);
    scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAsNeeded);
    scroll->setVerticalScrollBarPolicy(Qt::ScrollBarAsNeeded);
    scroll->setFrameShape(QFrame::NoFrame);

    strip = new QWidget;
    strip_lay = new QVBoxLayout(strip);
    strip_lay->setContentsMargins(2, 2, 2, 2);
    strip_lay->setSpacing(4);
    strip_lay->setAlignment(Qt::AlignTop);

    // Effect columns are created once here, keyed by EffectBase*. They are
    // NOT added to the layout — rebuildEffectStrip lays them out in engine
    // chain order, so audio order and UI order stay in sync automatically.

    // Tuner
    {
        QFrame* col = make_row_card("Tuner");
        QHBoxLayout* lay = row_layout(col);

        sw_tuner_enable = new ToggleSwitch;
        sw_tuner_enable->setCheckable(true);
        lay->addWidget(make_enable_slot(sw_tuner_enable), 0, Qt::AlignVCenter);
        lay->addWidget(make_stereo_slot(nullptr), 0, Qt::AlignVCenter);
        lay->addWidget(make_sync_slot(), 0, Qt::AlignVCenter);

        // Silent tuning by default; off lets the signal through while the tuner reads.
        sw_tuner_mute = new ToggleSwitch;
        sw_tuner_mute->setCheckable(true);
        sw_tuner_mute->setChecked(true);
        sw_tuner_mute->setToolTip("Silence the output while the tuner is on");
        put_in_stereo_column(col, make_caption_switch(sw_tuner_mute, "Mute"));

        tuner_display = new TunerDisplay;
        tuner_display->setMaximumWidth(560); // one compact instrument, not a strip
        lay->addWidget(tuner_display, 1, Qt::AlignVCenter);

        // Reference pitch + Hz readout (Settings → Tuner): machine settings (QSettings tuner/*),
        // not part of presets or the registry.
        QSettings s;
        tuner_ref_hz = std::clamp(s.value("tuner/reference", 440).toInt(), 420, 460);
        tuner_reference_box = new NumberField(
            {.minimum = 420, .maximum = 460, .decimals = 0, .step = 1, .unit = "Hz"});
        NumberField* ref = tuner_reference_box;
        ref->set_value(tuner_ref_hz);
        ref->setToolTip("Reference pitch (concert pitch is 440 Hz): arrows or scroll to "
                        "change, or type a value");
        connect(ref, &NumberField::value_changed, this, [this](double hz) {
            set_tuner_reference(qRound(hz));
        });
        tuner_display->set_reference(tuner_ref_hz);

        tuner_display->set_show_hz(s.value("tuner/showHz", false).toBool());

        lay->addSpacing(8);
        lay->addWidget(ref, 0, Qt::AlignVCenter);
        lay->addStretch();

        Theme::tag_card(col, "tuner"); // after children — pushes accents to them
        fx_cols[&engine->get_tuner()] = col;
    }

    // Transpose
    {
        knob_transpose_semis =
            late_knob("transpose", "semitones", new KnobWidget("Semitones", -12.0, 12.0, 0.0, "st"),
                      [this](double v) {
                          engine->get_transpose().set_semitones(static_cast<float>(v));
                      });
        KnobWidget* semis = knob_transpose_semis;
        semis->set_snap(1.0); // Whole semitones until the Fine switch says otherwise
        semis->set_scroll_step(0.1); // used in continuous mode
        semis->set_value_formatter(&format_semitones);
        semis->setToolTip("Pitch shift in semitones: −1 / −2 for drop tunings, ±12 for octaves "
                          "(when not 0, adds ~20 ms latency in the bass, ~4 ms higher up)");
        KnobWidget* mix = late_knob(
            "transpose", "mix", new KnobWidget("Mix", 0.0, 100.0, 100.0, "%"), [this](double v) {
                engine->get_transpose().set_mix_pct(static_cast<float>(v));
            });
        mix->set_scroll_step(1.0);
        mix->setToolTip("The shifted pitch against your dry signal: 100 % is the shifted pitch "
                        "only, lower adds the original for harmonies and octaves");
        QWidget* col = make_effect_row("Transpose", sw_transpose_enable, {mix, semis});
        sw_transpose_reverse = make_reverse_switch(col, "Semitones");
        sw_transpose_continuous = new ToggleSwitch;
        sw_transpose_continuous->setCheckable(true);
        sw_transpose_continuous->setToolTip(
            "Fine: Semitones moves smoothly between the steps (whammy-style bends with an "
            "expression pedal) · off: whole semitones");
        put_in_sync_column(col, make_caption_switch(sw_transpose_continuous, "Fine"));
        Theme::tag_card(col, "transpose");
        fx_cols[&engine->get_transpose()] = col;
    }

    // Octave (the Boss OC-5's controls; 50 % = 12:00)
    {
        OctaveProcessor& oct = engine->get_octave();
        KnobWidget* direct = late_knob(
            "octave", "direct", new KnobWidget("Direct", 0.0, 100.0, 50.0, "%"), [&oct](double v) {
                oct.set_direct_pct(static_cast<float>(v));
            });
        direct->setToolTip("The dry signal's level (50 % = the pedal's 12:00: unity). The "
                           "pedal's dry clips at −8 dB under a hard-played guitar's peak");
        KnobWidget* down = late_knob(
            "octave", "down", new KnobWidget("−1 Oct", 0.0, 100.0, 50.0, "%"), [&oct](double v) {
                oct.set_down_pct(static_cast<float>(v));
            });
        down->setToolTip("One octave down: its level (50 % = 12:00)");
        KnobWidget* up = late_knob("octave", "up", new KnobWidget("+1 Oct", 0.0, 100.0, 0.0, "%"),
                                   [&oct](double v) {
                                       oct.set_up_pct(static_cast<float>(v));
                                   });
        up->setToolTip("One octave up: its level");
        knob_octave_down2 = late_knob(
            "octave", "down2", new KnobWidget("−2/Range", 0.0, 100.0, 0.0, "%"), [&oct](double v) {
                oct.set_down2_pct(static_cast<float>(v));
            });
        knob_octave_down2->setToolTip(
            "Vintage: two octaves down, its level · Poly: Range — the highest note −1 Oct still "
            "shifts (~520 Hz at 50 %, ~1.1 kHz at 100 %); at 0 % only the lowest note of a chord, "
            "as a clean sine an octave under it");
        knob_octave_mode =
            late_knob("octave", "mode",
                      new KnobWidget("Mode", 0.0, OctaveProcessor::MODE_COUNT - 1.0, 0.0, ""),
                      [&oct](double v) {
                          oct.set_mode(static_cast<int>(std::lround(v)));
                      });
        knob_octave_mode->set_snap(1.0);
        knob_octave_mode->set_scroll_step(1.0);
        knob_octave_mode->set_value_formatter([](double v) {
            return std::lround(v) == OctaveProcessor::POLY ? QString("Poly") : QString("Vintage");
        });
        knob_octave_mode->setToolTip(
            "A model of a Boss OC-5 Octave, measured from the real pedal. Vintage: an "
            "analog-style divider (the OC-2's sound) — square-wave subs that follow one note, "
            "the lowest; play single notes. Poly: a polyphonic shifter, chords too");
        for (KnobWidget* k : {direct, down, up, knob_octave_down2}) {
            k->set_scroll_step(1.0);
        }
        knob_octave_direct = direct;
        knob_octave_down = down;
        knob_octave_up = up;
        connect(knob_octave_mode, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row("Octave", sw_octave_enable, {direct, down, up});
        append_to_row(col, knob_octave_down2);
        append_to_row(col, knob_octave_mode);
        Theme::tag_card(col, "octave");
        fx_cols[&oct] = col;
    }

    // Noise Gate
    {
        using namespace NAMConstants;
        knob_gate_thresh = new KnobWidget("Threshold", GATE_THRESH_MIN, GATE_THRESH_MAX,
                                          GATE_THRESH_DEFAULT, "dB");
        knob_gate_attack =
            new KnobWidget("Attack", GATE_ATTACK_MIN, GATE_ATTACK_MAX, GATE_ATTACK_DEFAULT, "ms");
        knob_gate_release = new KnobWidget("Release", GATE_RELEASE_MIN, GATE_RELEASE_MAX,
                                           GATE_RELEASE_DEFAULT, "ms");
        knob_gate_thresh->set_scroll_step(1.0);
        knob_gate_attack->set_scroll_step(1.0);
        knob_gate_release->set_scroll_step(10.0);

        knob_gate_type =
            late_knob("noiseGate", "type",
                      new KnobWidget("Type", 0.0, NoiseGateProcessor::TYPE_COUNT - 1.0, 0.0, ""),
                      [this](double v) {
                          engine->get_gate().set_type(static_cast<int>(std::lround(v)));
                      });
        knob_gate_type->set_snap(1.0);
        knob_gate_type->set_scroll_step(1.0);
        knob_gate_type->set_value_formatter([](double v) {
            return std::lround(v) == NoiseGateProcessor::NS2 ? QString("NS-2") : QString("Gate");
        });
        knob_gate_type->setToolTip(
            "Gate: NAM-X's gate · NS-2: a model of a Boss NS-2 Noise Suppressor (Reduction "
            "mode), measured from the real pedal — it opens at once and turns the sound down "
            "gradually rather than muting it. In NS-2, Threshold is where it opens (the pedal's "
            "range, about -74 to -32 dB), Release its Decay (how long a dying note stays open); "
            "Attack does nothing");
        connect(knob_gate_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row(
            "Noise Gate", sw_gate_enable,
            {knob_gate_thresh, knob_gate_attack, knob_gate_release, knob_gate_type});
        gr_gate = new GainReductionMeter(40.0f, Theme::accent("gate"));
        place_across_switch_columns(col, gr_gate);
        Theme::tag_card(col, "gate");

        fx_cols[&engine->get_gate()] = col;
    }

    // Compressor
    {
        using namespace NAMConstants;
        knob_comp_thresh = new KnobWidget("Threshold", COMP_THRESH_MIN, COMP_THRESH_MAX,
                                          COMP_THRESH_DEFAULT, "dB");
        knob_comp_ratio =
            new KnobWidget("Ratio", COMP_RATIO_MIN, COMP_RATIO_MAX, COMP_RATIO_DEFAULT, ":1");
        knob_comp_attack =
            new KnobWidget("Attack", COMP_ATTACK_MIN, COMP_ATTACK_MAX, COMP_ATTACK_DEFAULT, "ms");
        knob_comp_release = new KnobWidget("Release", COMP_RELEASE_MIN, COMP_RELEASE_MAX,
                                           COMP_RELEASE_DEFAULT, "ms");
        knob_comp_makeup =
            new KnobWidget("Level", COMP_MAKEUP_MIN, COMP_MAKEUP_MAX, COMP_MAKEUP_DEFAULT, "dB");
        knob_comp_thresh->set_scroll_step(1.0);
        knob_comp_ratio->set_scroll_step(0.5);
        knob_comp_attack->set_scroll_step(1.0);
        knob_comp_release->set_scroll_step(10.0);
        knob_comp_makeup->set_scroll_step(0.5);

        knob_comp_type =
            late_knob("compressor", "type",
                      new KnobWidget("Type", 0.0, CompressorProcessor::TYPE_COUNT - 1.0, 0.0, ""),
                      [this](double v) {
                          engine->get_comp().set_type(static_cast<int>(std::lround(v)));
                      });
        knob_comp_type->set_snap(1.0);
        knob_comp_type->set_scroll_step(1.0);
        knob_comp_type->set_value_formatter([](double v) {
            switch (std::lround(v)) {
                case CompressorProcessor::CS3:
                    return QString("CS-3");
                case CompressorProcessor::CS3_REFIT:
                    return QString("CS-3 (refit)");
                default:
                    return QString("Compressor");
            }
        });
        knob_comp_type->setToolTip(
            "Compressor: NAM-X's compressor · CS-3: a model of a Boss CS-3 Compression "
            "Sustainer, measured from the real pedal — a fixed output ceiling · CS-3 (refit): "
            "the CS-3 with the 2026-10-30 release refit, to compare with CS-3. In CS-3, "
            "Threshold is the pedal's Sustain (the input level that reaches the ceiling; lower "
            "= more sustain), Release its Attack knob (how fast the gain comes back: short "
            "keeps every pick's attack), Level the output, Tone (▾) its Tone; Ratio and Attack "
            "do nothing");
        connect(knob_comp_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row("Compressor", sw_comp_enable,
                                       {knob_comp_thresh, knob_comp_ratio, knob_comp_attack,
                                        knob_comp_release, knob_comp_makeup, knob_comp_type});
        gr_comp = new GainReductionMeter(20.0f, Theme::accent("comp"));
        place_across_switch_columns(col, gr_comp);
        knob_comp_cs3_tone =
            late_knob("compressor", "cs3Tone", new KnobWidget("Tone", 0.0, 100.0, 50.0, "%"),
                      [this](double v) {
                          engine->get_comp().set_cs3_tone_pct(static_cast<float>(v));
                      });
        knob_comp_cs3_tone->set_scroll_step(1.0);
        knob_comp_cs3_tone->setToolTip("CS-3 type: the pedal's Tone knob. 50 % is 12:00; up "
                                       "brightens, down darkens (a tilt around 1 kHz)");
        add_detail_row(col, {knob_comp_cs3_tone});
        Theme::tag_card(col, "comp");

        fx_cols[&engine->get_comp()] = col;
    }

    // Wah
    {
        using namespace NAMConstants;
        knob_wah_sens =
            new KnobWidget("Sensitivity", WAH_SENS_MIN, WAH_SENS_MAX, WAH_SENS_DEFAULT, "%");
        knob_wah_res = new KnobWidget("Resonance", WAH_RES_MIN, WAH_RES_MAX, WAH_RES_DEFAULT, "%");
        knob_wah_mix = new KnobWidget("Mix", WAH_MIX_MIN, WAH_MIX_MAX, WAH_MIX_DEFAULT, "%");
        knob_wah_sens->set_scroll_step(1.0);
        knob_wah_res->set_scroll_step(1.0);
        knob_wah_mix->set_scroll_step(1.0);

        // Mode: Auto, or Manual when switched on (registered as "dynamicWah/mode").
        sw_wah_manual = new ToggleSwitch;
        sw_wah_manual->setCheckable(true);
        sw_wah_manual->setToolTip("Manual: Position sweeps the wah (map an expression pedal) · "
                                  "off = Auto: your playing sweeps it");
        // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): the Mode knob
        // this switch replaced, kept for reference.
        // KnobWidget* mode =
        //     late_knob("dynamicWah", "mode", new KnobWidget("Mode", 0, 1, 0), [this](double v) {
        //         engine->get_wah().set_pedal_mode(v > 0.5);
        //     });
        // mode->set_snap(1.0);
        // mode->set_value_formatter([](double v) {
        //     return v > 0.5 ? QString("Pedal") : QString("Auto");
        // });
        // mode->setToolTip("Auto: the envelope sweeps the wah · Pedal: Position sweeps it (map an "
        //                  "expression pedal)");
        KnobWidget* pos = late_knob("dynamicWah", "position",
                                    new KnobWidget("Position", WAH_POSITION_MIN, WAH_POSITION_MAX,
                                                   WAH_POSITION_DEFAULT, "%"),
                                    [this](double v) {
                                        engine->get_wah().set_position_pct(static_cast<float>(v));
                                    });
        pos->set_scroll_step(1.0);
        knob_wah_pos = pos;
        knob_wah_type =
            late_knob("dynamicWah", "type",
                      new KnobWidget("Type", 0.0, DynamicWahProcessor::TYPE_COUNT - 1.0, 0.0, ""),
                      [this](double v) {
                          engine->get_wah().set_type(static_cast<int>(std::lround(v)));
                      });
        knob_wah_type->set_snap(1.0);
        knob_wah_type->set_scroll_step(1.0);
        knob_wah_type->set_value_formatter([](double v) {
            switch (std::lround(v)) {
                case DynamicWahProcessor::AW3_UP:
                    return QString("AW-3 Up");
                case DynamicWahProcessor::AW3_DOWN:
                    return QString("AW-3 Down");
                case DynamicWahProcessor::AW3_SHARP:
                    return QString("AW-3 Sharp");
                default:
                    return QString("Wah");
            }
        });
        knob_wah_type->setToolTip(
            "Wah: NAM-X's wah · AW-3: a model of a Boss AW-3 Dynamic Wah, measured from the "
            "real pedal, in its Up, Down or Sharp mode. Up: playing harder opens the filter "
            "toward 2.2 kHz · Down: it rests high and playing pulls it down to ~400 Hz · "
            "Sharp: Up with a taller, narrower peak. In the AW-3 types Sensitivity is the "
            "pedal's Sens, Position its Manual (where the filter rests) — renamed so, and shown as "
            "the pedal's clock positions, 7:00 to 5:00 — and Decay (▾) how slowly it returns; "
            "Resonance and the Manual switch do nothing");
        connect(knob_wah_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row(
            "Wah", sw_wah_enable, {knob_wah_mix, knob_wah_sens, pos, knob_wah_res, knob_wah_type});
        sw_wah_reverse = make_reverse_switch(col, "Position");
        put_in_sync_column(col, make_caption_switch(sw_wah_manual, "Manual"));
        connect(sw_wah_manual, &ToggleSwitch::toggled, this, &MainWindow::update_inactive_controls);
        knob_wah_aw3_decay =
            late_knob("dynamicWah", "aw3Decay", new KnobWidget("Decay", 0.0, 100.0, 50.0, "%"),
                      [this](double v) {
                          engine->get_wah().set_aw3_decay_pct(static_cast<float>(v));
                      });
        knob_wah_aw3_decay->set_scroll_step(1.0);
        knob_wah_aw3_decay->set_value_formatter(clock_position);
        knob_wah_aw3_decay->setToolTip(
            "AW-3 types: the pedal's Decay knob — how slowly the filter returns after you "
            "play (7:00 about 0.3 s, 5:00 about 2 s)");
        add_detail_row(col, {knob_wah_aw3_decay});
        Theme::tag_card(col, "wah");

        fx_cols[&engine->get_wah()] = col;
    }

    // Drive (TS-style boost in front of the amp)
    {
        using namespace NAMConstants;
        knob_drive = new KnobWidget("Drive", DRIVE_MIN, DRIVE_MAX, DRIVE_DEFAULT, "%");
        knob_drive_tone =
            new KnobWidget("Tone", DRIVE_TONE_MIN, DRIVE_TONE_MAX, DRIVE_TONE_DEFAULT, "%");
        knob_drive_level =
            new KnobWidget("Level", DRIVE_LEVEL_MIN, DRIVE_LEVEL_MAX, DRIVE_LEVEL_DEFAULT, "dB");
        knob_drive->set_scroll_step(1.0);
        knob_drive_tone->set_scroll_step(1.0);
        knob_drive_level->set_scroll_step(0.5);
        knob_drive_level->setToolTip("The overdrive's output volume. With Drive low and Level "
                                     "up it's a clean boost that pushes the amp harder");
        knob_drive->setToolTip("How hard the Tube Screamer circuit clips: from a light edge to "
                               "a thick, singing overdrive");
        knob_drive_tone->setToolTip("Brightness: lower is smoother and darker, higher is more "
                                    "cutting");
        QWidget* col = make_effect_row("Overdrive", sw_drive_enable,
                                       {knob_drive_level, knob_drive, knob_drive_tone});
        Theme::tag_card(col, "drive");
        fx_cols[&engine->get_drive()] = col;
    }

    // Amp (NAM)
    {
        using namespace NAMConstants;
        knob_nam_input =
            new KnobWidget("Input", NAM_INPUT_MIN, NAM_INPUT_MAX, NAM_INPUT_DEFAULT, "dB");
        knob_nam_input->set_scroll_step(0.5);
        knob_nam_input->setToolTip("Level into the model: more or less breakup, without "
                                   "changing the pedals before it");
        knob_nam_output =
            new KnobWidget("Level", NAM_OUTPUT_MIN, NAM_OUTPUT_MAX, NAM_OUTPUT_DEFAULT, "dB");
        knob_nam_output->set_scroll_step(0.5);
        knob_nam_output->setToolTip("Level after the model, on top of the loudness "
                                    "normalization — for models that sit too quiet or loud");
        QWidget* col =
            make_effect_row("Amplifier", sw_nam_enable, {knob_nam_input, knob_nam_output});
        sw_nam_enable->setChecked(true);
        make_hero_controls(col, LibraryEntry::Kind::MODEL, lbl_nam_status, lbl_nam_meta);

        Theme::tag_card(col, "nam");
        fx_cols[&engine->get_nam()] = col;
    }

    // EQ
    {
        using namespace NAMConstants;
        knob_low = new KnobWidget("Bass", EQ_BAND_MIN, EQ_BAND_MAX, EQ_BAND_DEFAULT, "dB");
        knob_mid = new KnobWidget("Low-Mid", EQ_BAND_MIN, EQ_BAND_MAX, EQ_BAND_DEFAULT, "dB");
        knob_treble = new KnobWidget("Treble", EQ_BAND_MIN, EQ_BAND_MAX, EQ_BAND_DEFAULT, "dB");
        knob_low->set_scroll_step(0.1);
        knob_mid->set_scroll_step(0.1);
        knob_treble->set_scroll_step(0.1);
        knob_low->setToolTip("Boosts or cuts the lows: body and thump (the frequency is in ▾)");
        knob_mid->setToolTip("Boosts or cuts the low mids: warmth, or mud when there's too "
                             "much (the frequency is in ▾)");
        knob_treble->setToolTip("Boosts or cuts the highs: sparkle and bite (the frequency is "
                                "in ▾)");

        auto eq_set = [this](EQProcessor::Band b, bool gain) {
            return [this, b, gain](double v) {
                gain ? engine->get_eq().set_gain(b, v) : engine->get_eq().set_freq(b, v);
            };
        };
        KnobWidget* hi_mid =
            late_knob("eq", "highMid",
                      new KnobWidget("High-Mid", EQ_BAND_MIN, EQ_BAND_MAX, EQ_BAND_DEFAULT, "dB"),
                      eq_set(EQProcessor::Band::HIGH_MID, true));
        hi_mid->set_scroll_step(0.1);
        hi_mid->setToolTip("Boosts or cuts the upper mids: where a guitar cuts through a mix, "
                           "or turns honky (the frequency is in ▾)");

        knob_eq_type = late_knob(
            "eq", "type", new KnobWidget("Type", 0.0, EQProcessor::TYPE_COUNT - 1.0, 0.0, ""),
            [this](double v) {
                engine->get_eq().set_type(static_cast<int>(std::lround(v)));
            });
        knob_eq_type->set_snap(1.0);
        knob_eq_type->set_scroll_step(1.0);
        knob_eq_type->set_value_formatter([](double v) {
            return std::lround(v) == EQProcessor::GE7 ? QString("GE-7") : QString("Parametric");
        });
        knob_eq_type->setToolTip(
            "Parametric: NAM-X's four-band EQ · GE-7: a model of a Boss GE-7 Equalizer, "
            "measured from the real pedal — seven fixed bands (100 Hz to 6.4 kHz, the top one "
            "a shelf) and Level, on the pedal's -15 to +15 scale, in the second detail row "
            "(▾). Its bands interact and narrow as they're pushed, like the pedal's. Low Cut "
            "and High Cut work in both");
        connect(knob_eq_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row("Equalizer", sw_eq_enable,
                                       {knob_low, knob_mid, hi_mid, knob_treble, knob_eq_type});
        KnobWidget* bass_freq =
            make_eq_freq_knob("lowFreq", "Bass Freq", EQ_BASS_FREQ_MIN, EQ_BASS_FREQ_MAX,
                              EQ_BASS_FREQ_DEFAULT, EQProcessor::Band::BASS, 0);
        KnobWidget* mid_freq =
            make_eq_freq_knob("midFreq", "Low-Mid Freq", EQ_MID_FREQ_MIN, EQ_MID_FREQ_MAX,
                              EQ_MID_FREQ_DEFAULT, EQProcessor::Band::MIDDLE, 0);
        KnobWidget* hi_mid_freq = make_eq_freq_knob(
            "highMidFreq", "High-Mid Freq", EQ_HI_MID_FREQ_MIN, EQ_HI_MID_FREQ_MAX,
            EQ_HI_MID_FREQ_DEFAULT, EQProcessor::Band::HIGH_MID, 0);
        KnobWidget* treble_freq =
            make_eq_freq_knob("trebleFreq", "Treble Freq", EQ_TREBLE_FREQ_MIN, EQ_TREBLE_FREQ_MAX,
                              EQ_TREBLE_FREQ_DEFAULT, EQProcessor::Band::TREBLE, 0);
        eq_parametric_knobs = {knob_low,  knob_mid, hi_mid,      knob_treble,
                               bass_freq, mid_freq, hi_mid_freq, treble_freq};
        add_detail_row(col, {
                                bass_freq,
                                mid_freq,
                                hi_mid_freq,
                                treble_freq,
                                make_eq_freq_knob("lowCut", "Low Cut", LOW_CUT_MIN, LOW_CUT_MAX,
                                                  LOW_CUT_DEFAULT, EQProcessor::Band::LOW_CUT,
                                                  LOW_CUT_MIN + 0.5),
                                make_eq_freq_knob("highCut", "High Cut", HIGH_CUT_MIN, HIGH_CUT_MAX,
                                                  HIGH_CUT_DEFAULT, EQProcessor::Band::HIGH_CUT,
                                                  -(HIGH_CUT_MAX - 1.0)),
                            });
        // The GE-7's sliders (keys stay: preset data).
        static const std::array<std::pair<const char*, const char*>, ge7::SLIDER_COUNT> GE7{{
            {"ge7Hz100", "100"},
            {"ge7Hz200", "200"},
            {"ge7Hz400", "400"},
            {"ge7Hz800", "800"},
            {"ge7Hz1600", "1.6k"},
            {"ge7Hz3200", "3.2k"},
            {"ge7Hz6400", "6.4k"},
            {"ge7Level", "Level"},
        }};
        QList<QWidget*> ge7_row;
        for (size_t i = 0; i < GE7.size(); ++i) {
            KnobWidget* k =
                late_knob("eq", GE7[i].first,
                          new KnobWidget(GE7[i].second, ge7::SLIDER_MIN, ge7::SLIDER_MAX, 0.0, ""),
                          [this, i](double v) {
                              engine->get_eq().set_ge7_slider(i, v);
                          });
            k->set_scroll_step(1.0);
            k->setToolTip(i + 1 < GE7.size()
                              ? QString("GE-7 type: the pedal's %1 Hz slider, on its printed "
                                        "scale (-15 to +15; the marks give a little less or "
                                        "more than they say, as on the real pedal)%2")
                                    .arg(GE7[i].second)
                                    .arg(i == 6 ? " — a shelf: everything above it" : "")
                              : QString("GE-7 type: the pedal's Level slider, on its printed "
                                        "scale (-15 to +15 dB; most of its range is near the "
                                        "centre, as on the real pedal)"));
            eq_ge7_knobs.push_back(k);
            ge7_row.push_back(k);
        }
        add_detail_row(col, ge7_row.mid(0, 4)); // in the four band columns
        add_detail_row(col, ge7_row.mid(4));
        sw_eq_enable->setChecked(true);
        Theme::tag_card(col, "eq");
        fx_cols[&engine->get_eq()] = col;
    }

    // Volume pedal
    {
        using namespace NAMConstants;
        knob_vol_pos =
            new KnobWidget("Volume", VOLUME_POS_MIN, VOLUME_POS_MAX, VOLUME_POS_DEFAULT, "%");
        knob_vol_mid =
            new KnobWidget("Mid", VOLUME_MID_MIN, VOLUME_MID_MAX, VOLUME_MID_DEFAULT, "dB");
        knob_vol_pos->set_scroll_step(1.0);
        knob_vol_mid->set_scroll_step(1.0);
        knob_vol_mid->setToolTip("Level at half travel: lower = swells stay quiet longer");
        knob_vol_pos->setToolTip("The pedal's position: 0 % silent, 100 % full volume. Map an "
                                 "expression pedal here for swells");
        QWidget* col =
            make_effect_row("Volume Pedal", sw_volume_enable, {knob_vol_pos, knob_vol_mid});
        sw_volume_reverse = make_reverse_switch(col, "Volume");
        Theme::tag_card(col, "volume");
        fx_cols[&engine->get_volume()] = col;
    }

    // Flanger
    {
        using namespace NAMConstants;
        knob_fl_rate =
            new KnobWidget("Rate", FLANGER_RATE_MIN, FLANGER_RATE_MAX, FLANGER_RATE_DEFAULT, "Hz");
        knob_fl_depth = new KnobWidget("Depth", FLANGER_DEPTH_MIN, FLANGER_DEPTH_MAX,
                                       FLANGER_DEPTH_DEFAULT, "%");
        knob_fl_feedback = new KnobWidget("Feedback", FLANGER_FEEDBACK_MIN, FLANGER_FEEDBACK_MAX,
                                          FLANGER_FEEDBACK_DEFAULT, "%");
        knob_fl_mix =
            new KnobWidget("Mix", FLANGER_MIX_MIN, FLANGER_MIX_MAX, FLANGER_MIX_DEFAULT, "%");
        knob_fl_rate->set_scroll_step(0.1);
        knob_fl_depth->set_scroll_step(1.0);
        knob_fl_feedback->set_scroll_step(1.0);
        knob_fl_mix->set_scroll_step(1.0);

        knob_fl_type =
            late_knob("flanger", "type",
                      new KnobWidget("Type", 0.0, FlangerProcessor::TYPE_COUNT - 1.0, 0.0, ""),
                      [this](double v) {
                          engine->get_flanger().set_type(static_cast<int>(std::lround(v)));
                      });
        knob_fl_type->set_snap(1.0);
        knob_fl_type->set_scroll_step(1.0);
        knob_fl_type->set_value_formatter([](double v) {
            switch (std::lround(v)) {
                case FlangerProcessor::BF3_STANDARD:
                    return QString("BF-3 Standard");
                case FlangerProcessor::BF3_ULTRA:
                    return QString("BF-3 Ultra");
                case FlangerProcessor::BF3_STANDARD_REFIT:
                    return QString("BF-3 Standard (refit)");
                default:
                    return QString("Flanger");
            }
        });
        knob_fl_type->setToolTip(
            "Flanger: NAM-X's flanger · BF-3 Standard / Ultra: a model of a Boss BF-3 Flanger's "
            "two modes, measured from the real pedal (Ultra: four evenly spaced copies, a "
            "stronger comb; its Res is approximate) · BF-3 Standard (refit): Standard with the "
            "2026-10-30 refit, truer in the bass and with Res up, to compare with Standard. "
            "In the BF-3 types Range is the pedal's "
            "Manual (100 % = the long, low end), Depth its Depth, Feedback its Res (0–99 %); "
            "Mix does nothing (the pedal's balance is fixed); Stereo gives the same on both sides");
        connect(knob_fl_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row("Flanger", sw_flanger_enable,
                                       {knob_fl_mix, knob_fl_rate, knob_fl_depth, knob_fl_feedback},
                                       &sw_flanger_stereo);
        add_tempo_sync(col, knob_fl_rate, "Rate", false, 1 /* 2 bars */, FLANGER_RATE_MIN,
                       FLANGER_RATE_MAX, [this](double v) {
                           engine->get_flanger().set_rate_hz(static_cast<float>(v));
                       });
        KnobWidget* range =
            late_knob("flanger", "range",
                      new KnobWidget("Range", FLANGER_RANGE_MIN, FLANGER_RANGE_MAX,
                                     FLANGER_RANGE_DEFAULT, "%"),
                      [this](double v) {
                          engine->get_flanger().set_range_pct(static_cast<float>(v));
                      });
        range->set_scroll_step(1.0);
        knob_fl_range = range;
        append_to_row(col, range);
        append_to_row(col, knob_fl_type);
        Theme::tag_card(col, "flanger");

        fx_cols[&engine->get_flanger()] = col;
    }

    // Phaser
    {
        using namespace NAMConstants;
        knob_ph_rate =
            new KnobWidget("Rate", PHASER_RATE_MIN, PHASER_RATE_MAX, PHASER_RATE_DEFAULT, "Hz");
        knob_ph_depth =
            new KnobWidget("Depth", PHASER_DEPTH_MIN, PHASER_DEPTH_MAX, PHASER_DEPTH_DEFAULT, "%");
        knob_ph_feedback = new KnobWidget("Feedback", PHASER_FEEDBACK_MIN, PHASER_FEEDBACK_MAX,
                                          PHASER_FEEDBACK_DEFAULT, "%");
        knob_ph_mix =
            new KnobWidget("Mix", PHASER_MIX_MIN, PHASER_MIX_MAX, PHASER_MIX_DEFAULT, "%");
        knob_ph_rate->set_scroll_step(0.1);
        knob_ph_rate->set_value_formatter([](double v) {
            if (v <= 0.0) {
                return QString("Stop");
            }
            return QString::number(v, 'f', v < 1.0 ? 2 : 1) + " Hz";
        });
        knob_ph_rate->setToolTip("LFO rate. All the way down: Stop — the sweep freezes where it "
                                 "is, a fixed filter (the PH-3's Rate at 7:00)");
        knob_ph_depth->set_scroll_step(1.0);
        knob_ph_feedback->set_scroll_step(1.0);
        knob_ph_mix->set_scroll_step(1.0);

        QWidget* col = make_effect_row("Phaser", sw_phaser_enable,
                                       {knob_ph_mix, knob_ph_rate, knob_ph_depth, knob_ph_feedback},
                                       &sw_phaser_stereo);
        add_tempo_sync(col, knob_ph_rate, "Rate", false, 4 /* 1/2 */, PHASER_RATE_MIN,
                       PHASER_RATE_MAX, [this](double v) {
                           engine->get_phaser().set_rate_hz(static_cast<float>(v));
                       });
        knob_ph_type =
            late_knob("phaser", "type",
                      new KnobWidget("Type", 0.0, PhaserProcessor::TYPE_COUNT - 1.0, 0.0, ""),
                      [this](double v) {
                          engine->get_phaser().set_type(static_cast<int>(std::lround(v)));
                      });
        knob_ph_type->set_snap(1.0);
        knob_ph_type->set_scroll_step(1.0);
        knob_ph_type->set_value_formatter([](double v) {
            switch (std::lround(v)) {
                case PhaserProcessor::PH3_4_STAGE:
                    return QString("PH-3 4 Stage");
                case PhaserProcessor::PH3_8_STAGE:
                    return QString("PH-3 8 Stage");
                case PhaserProcessor::PH3_10_STAGE:
                    return QString("PH-3 10 Stage");
                case PhaserProcessor::PH3_12_STAGE:
                    return QString("PH-3 12 Stage");
                case PhaserProcessor::PH3_RISE:
                    return QString("PH-3 Rise");
                case PhaserProcessor::PH3_FALL:
                    return QString("PH-3 Fall");
                case PhaserProcessor::PH3_STEP:
                    return QString("PH-3 Step");
                default:
                    return QString("Phase 90");
            }
        });
        knob_ph_type->setToolTip(
            "Phase 90: NAM-X's MXR Phase 90 · PH-3: a model of a Boss PH-3 Phase Shifter's "
            "seven modes, measured from the real pedal (Rise / Fall: an endless sweep up or "
            "down; Step: the sweep in steps). In the PH-3 types Depth is the pedal's Depth "
            "(Rise and Fall don't use it), Feedback its Res (90 % = fully clockwise); Mix does "
            "nothing (the pedal's mix is fixed)");
        connect(knob_ph_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        append_to_row(col, knob_ph_type);
        Theme::tag_card(col, "phaser");

        fx_cols[&engine->get_phaser()] = col;
    }

    // Chorus
    {
        using namespace NAMConstants;
        knob_ch_rate =
            new KnobWidget("Rate", CHORUS_RATE_MIN, CHORUS_RATE_MAX, CHORUS_RATE_DEFAULT, "Hz");
        knob_ch_depth =
            new KnobWidget("Depth", CHORUS_DEPTH_MIN, CHORUS_DEPTH_MAX, CHORUS_DEPTH_DEFAULT, "%");
        knob_ch_mix =
            new KnobWidget("Mix", CHORUS_MIX_MIN, CHORUS_MIX_MAX, CHORUS_MIX_DEFAULT, "%");
        knob_ch_rate->set_scroll_step(0.1);
        knob_ch_depth->set_scroll_step(1.0);
        knob_ch_mix->set_scroll_step(1.0);

        knob_ch_type =
            late_knob("chorus", "type",
                      new KnobWidget("Type", 0.0, ChorusProcessor::TYPE_COUNT - 1.0, 0.0, ""),
                      [this](double v) {
                          engine->get_chorus().set_type(static_cast<int>(std::lround(v)));
                      });
        knob_ch_type->set_snap(1.0);
        knob_ch_type->set_scroll_step(1.0);
        knob_ch_type->set_value_formatter([](double v) {
            return std::lround(v) == ChorusProcessor::CE5 ? QString("CE-5") : QString("Chorus");
        });
        knob_ch_type->setToolTip(
            "Chorus: NAM-X's chorus · CE-5: a model of a Boss CE-5 Chorus Ensemble, measured "
            "from the real pedal. In CE-5, Mix is the pedal's E.Level (the dry stays, and the "
            "chorus never fully mutes), Depth its knob, Low and High (▾) its filter knobs; "
            "Stereo gives its two outputs, the chorus left and the dry right");
        connect(knob_ch_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row("Chorus", sw_chorus_enable,
                                       {knob_ch_mix, knob_ch_rate, knob_ch_depth, knob_ch_type},
                                       &sw_chorus_stereo);
        add_tempo_sync(col, knob_ch_rate, "Rate", false, 2 /* 1/1 */, CHORUS_RATE_MIN,
                       CHORUS_RATE_MAX, [this](double v) {
                           engine->get_chorus().set_rate_hz(static_cast<float>(v));
                       });
        // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): Chorus modes are
        // off for now; the chorus stays in its first mode, Normal (the engine default).
        // KnobWidget* mode =
        //     late_knob("chorus", "mode", new KnobWidget("Mode", 0, 3, 0), [this](double v) {
        //         engine->get_chorus().set_mode(static_cast<int>(std::lround(v)));
        //     });
        // mode->set_snap(1.0);
        // mode->set_value_formatter(&format_chorus_mode);
        // mode->setToolTip("Normal · Tri (three voices) · Vintage (darker, triangle LFO) · "
        //                  "Spatial (wider stereo)");
        // append_to_row(col, mode);
        knob_ch_ce5_low = late_knob(
            "chorus", "ce5Low", new KnobWidget("Low", 0.0, 100.0, 100.0, "%"), [this](double v) {
                engine->get_chorus().set_ce5_low_pct(static_cast<float>(v));
            });
        knob_ch_ce5_low->set_scroll_step(1.0);
        knob_ch_ce5_low->setToolTip("CE-5 type: the pedal's Low filter (the outer knob). 100 % "
                                    "is fully clockwise, open; turning it down thins the "
                                    "chorus sound's bass");
        knob_ch_ce5_high = late_knob(
            "chorus", "ce5High", new KnobWidget("High", 0.0, 100.0, 100.0, "%"), [this](double v) {
                engine->get_chorus().set_ce5_high_pct(static_cast<float>(v));
            });
        knob_ch_ce5_high->set_scroll_step(1.0);
        knob_ch_ce5_high->setToolTip("CE-5 type: the pedal's High filter (the inner knob). 100 % "
                                     "is fully clockwise, open; turning it down darkens the "
                                     "chorus sound");
        add_detail_row(col, {knob_ch_ce5_low, knob_ch_ce5_high});
        Theme::tag_card(col, "chorus");

        fx_cols[&engine->get_chorus()] = col;
    }

    // Rotary speaker
    {
        RotaryProcessor& rot = engine->get_rotary();
        KnobWidget* mix = late_knob("rotary", "mix", new KnobWidget("Mix", 0.0, 100.0, 100.0, "%"),
                                    [&rot](double v) {
                                        rot.set_mix_pct(static_cast<float>(v));
                                    });
        mix->setToolTip("The speaker against the dry signal (100 % = the speaker only)");
        KnobWidget* balance =
            late_knob("rotary", "balance", new KnobWidget("Balance", 0.0, 100.0, 50.0, "%"),
                      [&rot](double v) {
                          rot.set_balance_pct(static_cast<float>(v));
                      });
        balance->setToolTip("Drum (bass rotor) against horn (treble rotor): 0 % = the drum only, "
                            "50 % = both, 100 % = the horn only");
        KnobWidget* width = late_knob(
            "rotary", "width", new KnobWidget("Width", 0.0, 100.0, 70.0, "%"), [&rot](double v) {
                rot.set_width_pct(static_cast<float>(v));
            });
        width->setToolTip("With Stereo on: how far apart the two microphones stand around the "
                          "cabinet (100 % = either side)");
        for (KnobWidget* k : {mix, balance, width}) {
            k->set_scroll_step(1.0);
        }
        QWidget* col =
            make_effect_row("Rotary", sw_rotary_enable, {mix, balance, width}, &sw_rotary_stereo);
        sw_rotary_fast = new ToggleSwitch;
        sw_rotary_fast->setCheckable(true);
        sw_rotary_fast->setToolTip(
            "Fast: the rotors speed up to tremolo (the horn in about a second, the heavy drum "
            "takes longer) · off: slow, chorale. Map it to a footswitch in MIDI → Mappings…");
        put_in_sync_column(col, make_caption_switch(sw_rotary_fast, "Fast"));
        Theme::tag_card(col, "rotary");
        fx_cols[&rot] = col;
    }

    // Tremolo
    {
        using namespace NAMConstants;
        knob_tr_rate =
            new KnobWidget("Rate", TREMOLO_RATE_MIN, TREMOLO_RATE_MAX, TREMOLO_RATE_DEFAULT, "Hz");
        knob_tr_depth = new KnobWidget("Depth", TREMOLO_DEPTH_MIN, TREMOLO_DEPTH_MAX,
                                       TREMOLO_DEPTH_DEFAULT, "%");
        knob_tr_rate->set_scroll_step(0.1);
        knob_tr_depth->set_scroll_step(1.0);

        KnobWidget* wave = late_knob(
            "tremolo", "wave",
            new KnobWidget("Wave", TREMOLO_WAVE_MIN, TREMOLO_WAVE_MAX, TREMOLO_WAVE_DEFAULT, "%"),
            [this](double v) {
                engine->get_tremolo().set_wave_pct(static_cast<float>(v));
            });
        wave->set_scroll_step(1.0);
        knob_tr_wave = wave;
        KnobWidget* tr_type = late_knob(
            "tremolo", "type", new KnobWidget("Type", 0.0, 1.0, 0.0, ""), [this](double v) {
                engine->get_tremolo().set_type(static_cast<int>(std::lround(v)));
            });
        tr_type->set_snap(1.0);
        tr_type->set_scroll_step(1.0);
        tr_type->set_value_formatter([](double v) {
            // Index order is the preset value (tremolo/type): Sine, TR2.
            static const char* const names[] = {"Sine", "TR-2"};
            return QString(names[std::clamp(static_cast<int>(std::lround(v)), 0, 1)]);
        });
        tr_type->setToolTip("Sine: a smooth sine tremolo · TR-2: a model of a Boss TR-2, "
                            "measured from the real pedal; the knobs take its names and show "
                            "its clock positions");
        knob_tr_type = tr_type;
        connect(tr_type, &KnobWidget::value_changed, this, &MainWindow::update_inactive_controls);

        QWidget* col =
            make_effect_row("Tremolo", sw_tremolo_enable,
                            {knob_tr_depth, knob_tr_rate, wave, tr_type}, &sw_tremolo_stereo);
        add_tempo_sync(col, knob_tr_rate, "Rate", false, 10 /* 1/8 */, TREMOLO_RATE_MIN,
                       TREMOLO_RATE_MAX, [this](double v) {
                           engine->get_tremolo().set_rate_hz(static_cast<float>(v));
                       });
        Theme::tag_card(col, "tremolo");

        fx_cols[&engine->get_tremolo()] = col;
    }

    // Delay
    {
        using namespace NAMConstants;
        knob_del_time =
            new KnobWidget("L/Mono Time", DELAY_TIME_MIN, DELAY_TIME_MAX, DELAY_TIME_DEFAULT, "ms");
        knob_del_feedback = new KnobWidget("Feedback", DELAY_FEEDBACK_MIN, DELAY_FEEDBACK_MAX,
                                           DELAY_FEEDBACK_DEFAULT, "%");
        knob_del_mix = new KnobWidget("Mix", DELAY_MIX_MIN, DELAY_MIX_MAX, DELAY_MIX_DEFAULT, "%");
        knob_del_time->set_scroll_step(1.0);
        knob_del_feedback->set_scroll_step(1.0);
        knob_del_mix->set_scroll_step(1.0);

        // R Time: the right line's own time, synced by the row's Sync switch too; beside Time.
        knob_del_right_time = new KnobWidget("R Time", DELAY_TIME_MIN, DELAY_TIME_MAX,
                                             DELAY_RIGHT_TIME_DEFAULT, "ms");
        knob_del_right_time->set_scroll_step(1.0);
        knob_del_right_time->setToolTip(
            "Right repeat time (Stereo on): different from L/Mono Time for a wide, uneven bounce");
        knob_del_type = late_knob(
            "delay", "type", new KnobWidget("Type", 0.0, DelayProcessor::TYPE_COUNT - 1.0, 0.0, ""),
            [this](double v) {
                engine->get_delay().set_type(static_cast<int>(std::lround(v)));
            });
        knob_del_type->set_snap(1.0);
        knob_del_type->set_scroll_step(1.0);
        knob_del_type->set_value_formatter([](double v) {
            static const QString names[DelayProcessor::TYPE_COUNT] = {
                "Digital", "DD-8 Standard", "DD-8 Analog", "DD-8 Tape", "DD-8 Warm", "DD-8 Mod"};
            return names[std::clamp<long>(std::lround(v), 0, DelayProcessor::TYPE_COUNT - 1)];
        });
        knob_del_type->setToolTip(
            "Digital: NAM-X's delay · DD-8: models of a Boss DD-8's Standard, Analog, Tape, Warm "
            "and Mod modes, measured from the real pedal. In the DD-8 types Mix is the pedal's "
            "Level (the dry stays at full level) and Feedback its knob: at maximum the repeats "
            "never fade (Analog slowly builds up)");
        connect(knob_del_type, &KnobWidget::value_changed, this,
                &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row(
            "Delay", sw_delay_enable,
            {knob_del_mix, knob_del_time, knob_del_right_time, knob_del_feedback, knob_del_type},
            &sw_delay_stereo);
        add_tempo_sync(col, knob_del_time, "L/Mono Time", true, 8 /* 1/8. */, DELAY_TIME_MIN,
                       DELAY_TIME_MAX, [this](double v) {
                           engine->get_delay().set_time(static_cast<float>(v));
                       });
        add_tempo_sync(
            col, knob_del_right_time, "R Time", true, 7 /* 1/4 */, DELAY_TIME_MIN, DELAY_TIME_MAX,
            [this](double v) {
                engine->get_delay().set_right_time(static_cast<float>(v));
            },
            sync_of(knob_del_time).sync);
        KnobWidget* low_cut = late_knob(
            "delay", "lowCut",
            new KnobWidget("Low Cut", LOW_CUT_MIN, DELAY_LOW_CUT_MAX, LOW_CUT_DEFAULT, "Hz"),
            [this](double v) {
                engine->get_delay().set_low_cut(static_cast<float>(v));
            });
        low_cut->set_log_taper(true);
        low_cut->set_value_formatter(hz_label(LOW_CUT_MIN + 0.5));
        low_cut->setToolTip(
            "Removes bass from the repeats (inside the feedback, so each repeat gets thinner): "
            "keeps them from muddying your playing. All the way down is Off");
        KnobWidget* high_cut = late_knob(
            "delay", "highCut",
            new KnobWidget("High Cut", DELAY_HIGH_CUT_MIN, HIGH_CUT_MAX, HIGH_CUT_DEFAULT, "Hz"),
            [this](double v) {
                engine->get_delay().set_high_cut(static_cast<float>(v));
            });
        high_cut->set_log_taper(true);
        high_cut->set_value_formatter(hz_label(-(HIGH_CUT_MAX - 1.0)));
        high_cut->setToolTip("Darkens the repeats (inside the feedback, so each repeat gets "
                             "darker, like an analog or tape echo). All the way up is Off");
        add_detail_row(
            col,
            {
                // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): Cross-feed is
                // off — the stereo delay is two independent lines (its 0 % default, user
                // 2026-10-12: L and R times set separately; it was ping-pong before).
                // make_delay_pct_knob(
                //     "crossFeed", "Cross-feed", DELAY_CROSS_MIN, DELAY_CROSS_MAX,
                //     DELAY_CROSS_DEFAULT,
                //     [this](double v) {
                //         engine->get_delay().set_cross_feed(static_cast<float>(v));
                //     },
                //     "100 % = ping-pong between the sides · 0 % = two separate echoes"),
                low_cut,
                high_cut,
                knob_del_saturation = make_delay_pct_knob(
                    "saturation", "Saturation", DELAY_SAT_MIN, DELAY_SAT_MAX, DELAY_SAT_DEFAULT,
                    [this](double v) {
                        engine->get_delay().set_saturation(static_cast<float>(v));
                    },
                    "Tape-style rounding of the repeats as they build up"),
                // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): Modulation is
                // off; repeats stay steady (its 0 % default).
                // make_delay_pct_knob(
                //     "modulation", "Modulation", DELAY_MOD_MIN, DELAY_MOD_MAX, DELAY_MOD_DEFAULT,
                //     [this](double v) {
                //         engine->get_delay().set_modulation(static_cast<float>(v));
                //     },
                //     "Wobble on the repeats (tape flutter / chorused echoes)"),
                knob_del_shimmer = make_delay_pct_knob(
                    "shimmer", "Shimmer", 0.0, 100.0, 0.0,
                    [this](double v) {
                        engine->get_delay().set_shimmer_pct(static_cast<float>(v));
                    },
                    "Shimmer: octave-up repeats, each echo climbs higher"),
            });
        sw_delay_stereo->setChecked(true);
        connect(sw_delay_stereo, &ToggleSwitch::toggled, this,
                &MainWindow::update_inactive_controls);
        Theme::tag_card(col, "delay");

        fx_cols[&engine->get_delay()] = col;
    }

    // Reverb
    {
        using namespace NAMConstants;
        knob_rev_room =
            new KnobWidget("Decay", REVERB_ROOM_MIN, REVERB_ROOM_MAX, REVERB_ROOM_DEFAULT, "%");
        knob_rev_damping = new KnobWidget("Damping", REVERB_DAMPING_MIN, REVERB_DAMPING_MAX,
                                          REVERB_DAMPING_DEFAULT, "%");
        knob_rev_width =
            new KnobWidget("Width", REVERB_WIDTH_MIN, REVERB_WIDTH_MAX, REVERB_WIDTH_DEFAULT, "%");
        knob_rev_mix =
            new KnobWidget("Mix", REVERB_MIX_MIN, REVERB_MIX_MAX, REVERB_MIX_DEFAULT, "%");
        knob_rev_room->set_scroll_step(1.0);
        knob_rev_damping->set_scroll_step(1.0);
        knob_rev_width->set_scroll_step(1.0);
        knob_rev_mix->set_scroll_step(1.0);
        knob_rev_width->setToolTip("How wide the tail spreads in stereo: 0 % is mono, 100 % "
                                   "fully wide");

        constexpr int last_type = ReverbProcessor::TYPE_COUNT - 1;
        KnobWidget* rev_type = late_knob(
            "reverb", "type", new KnobWidget("Type", 0.0, last_type, 0.0, ""), [this](double v) {
                engine->get_reverb().set_type(static_cast<int>(std::lround(v)));
            });
        rev_type->set_snap(1.0);
        rev_type->set_scroll_step(1.0);
        rev_type->set_value_formatter([](double v) {
            // Index order is the preset value (reverb/type): append only.
            static const char* const names[] = {"Plate",         "Hall",        "Room",
                                                "RV-6 Modulate", "RV-6 Spring", "RV-6 Plate",
                                                "RV-6 Hall",     "RV-6 Room",   "RV-6 Shimmer"};
            return QString(names[std::clamp(static_cast<int>(std::lround(v)), 0,
                                            ReverbProcessor::TYPE_COUNT - 1)]);
        });
        rev_type->setToolTip(
            "Plate: dense, bright studio plate · Hall: a big space, distinct early echoes · "
            "Room: a smaller space, quick dense echoes · RV-6 Modulate, Spring, Plate, Hall, "
            "Room, Shimmer: models of a Boss RV-6's modes, measured from the real pedal; Mix, "
            "Decay and Damping become its Level, Time and Tone and show its clock positions");
        knob_rev_type = rev_type;
        connect(rev_type, &KnobWidget::value_changed, this, &MainWindow::update_inactive_controls);
        QWidget* col = make_effect_row(
            "Reverb", sw_reverb_enable,
            {knob_rev_mix, rev_type, knob_rev_room, knob_rev_damping, knob_rev_width});
        knob_rev_pre = new KnobWidget("Pre-delay", REVERB_PRE_DELAY_MIN, REVERB_PRE_DELAY_MAX,
                                      REVERB_PRE_DELAY_DEFAULT, "ms");
        KnobWidget* pre = knob_rev_pre;
        pre->set_scroll_step(5.0);
        pre->setToolTip("Gap before the tail starts: keeps the note clear of the room");
        KnobWidget* low_cut = late_knob(
            "reverb", "lowCut",
            new KnobWidget("Low Cut", LOW_CUT_MIN, REVERB_LOW_CUT_MAX, LOW_CUT_DEFAULT, "Hz"),
            [this](double v) {
                engine->get_reverb().set_low_cut(static_cast<float>(v));
            });
        low_cut->set_log_taper(true);
        low_cut->set_value_formatter(hz_label(LOW_CUT_MIN + 0.5));
        low_cut->setToolTip("Removes bass from the tail: keeps it from muddying your playing. All "
                            "the way down is Off");
        knob_rev_low_cut = low_cut;
        KnobWidget* high_cut = late_knob(
            "reverb", "highCut",
            new KnobWidget("High Cut", REVERB_HIGH_CUT_MIN, HIGH_CUT_MAX, HIGH_CUT_DEFAULT, "Hz"),
            [this](double v) {
                engine->get_reverb().set_high_cut(static_cast<float>(v));
            });
        high_cut->set_log_taper(true);
        high_cut->set_value_formatter(hz_label(-(HIGH_CUT_MAX - 1.0)));
        high_cut->setToolTip("Darkens the tail: a softer, warmer room. All the way up is Off");
        knob_rev_high_cut = high_cut;
        KnobWidget* shimmer = late_knob(
            "reverb", "shimmer", new KnobWidget("Shimmer", 0.0, 100.0, 0.0, "%"), [this](double v) {
                engine->get_reverb().set_shimmer_pct(static_cast<float>(v));
            });
        shimmer->set_scroll_step(1.0);
        shimmer->setToolTip("Octave-up feedback into the tail — the shimmer reverb");
        knob_rev_shimmer = shimmer;
        add_detail_row(col, {pre, low_cut, high_cut, shimmer});
        add_tempo_sync(col, pre, "Pre-delay", true, 13 /* 1/16 */, REVERB_PRE_DELAY_MIN,
                       REVERB_PRE_DELAY_SYNC_MAX, [this](double v) {
                           engine->get_reverb().set_pre_delay(static_cast<float>(v));
                       });
        Theme::tag_card(col, "reverb");

        fx_cols[&engine->get_reverb()] = col;
    }

    // IR toggle
    {
        QWidget* col = make_effect_row("Cabinet", sw_ir_enable, {make_ir_level_knob(0)});
        sw_ir_enable->setChecked(true);
        make_hero_controls(col, LibraryEntry::Kind::IR, lbl_ir_status, lbl_ir_meta);

        // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): the Cabinet's
        // advanced options (per-IR level/pan/phase, blend, cuts, slot B) are off; it is a
        // single-IR cab at neutral settings.
        // // Dual cab (Phase 17): A/B mixer + cuts, then slot B's picker.
        // using namespace NAMConstants;
        // KnobWidget* blend = late_knob("ir", "blend", new KnobWidget("Blend", 0.0, 100.0, 50.0, "%"),
        //                               [this](double v) {
        //                                   engine->get_ir().set_blend_pct(static_cast<float>(v));
        //                               });
        // blend->set_scroll_step(1.0);
        // blend->set_value_formatter(&format_blend);
        // blend->setToolTip("Crossfade between the two IRs (only when both slots are loaded)");
        // KnobWidget* low_cut =
        //     late_knob("ir", "lowCut",
        //               new KnobWidget("Low Cut", LOW_CUT_MIN, LOW_CUT_MAX, LOW_CUT_DEFAULT, "Hz"),
        //               [this](double v) {
        //                   engine->get_ir().set_low_cut(static_cast<float>(v));
        //               });
        // low_cut->set_log_taper(true);
        // low_cut->set_value_formatter(hz_label(LOW_CUT_MIN + 0.5));
        // KnobWidget* high_cut = late_knob(
        //     "ir", "highCut",
        //     new KnobWidget("High Cut", HIGH_CUT_MIN, HIGH_CUT_MAX, HIGH_CUT_DEFAULT, "Hz"),
        //     [this](double v) {
        //         engine->get_ir().set_high_cut(static_cast<float>(v));
        //     });
        // high_cut->set_log_taper(true);
        // high_cut->set_value_formatter(hz_label(-(HIGH_CUT_MAX - 1.0)));
        // add_detail_row(col, {make_ir_pan_knob(0), make_ir_phase_switch(0),
        //                      blend, low_cut, high_cut});
        //
        // // Slot B: ‹ › through the library's IRs, Choose… (file dialog), ×.
        // auto* b_title = new QLabel("IR B");
        // b_title->setObjectName("fxName");
        // auto* choose = new QPushButton("Choose…");
        // choose->setFocusPolicy(Qt::NoFocus);
        // connect(choose, &QPushButton::clicked, this, [this] {
        //     choose_ir_b();
        // });
        // auto* clear = new QToolButton;
        // clear->setObjectName("heroArrow");
        // clear->setText("×");
        // clear->setAutoRaise(true);
        // clear->setFocusPolicy(Qt::NoFocus);
        // clear->setToolTip("Empty slot B");
        // connect(clear, &QToolButton::clicked, this, [this] {
        //     clear_ir_b();
        // });
        // lbl_irb_status = new QLabel;
        // lbl_irb_status->setObjectName("fileStatus");
        // add_detail_row(col, {b_title, make_ir_b_arrow("‹", -1), make_ir_b_arrow("›", +1), choose,
        //                      clear, lbl_irb_status, make_ir_level_knob(1), make_ir_pan_knob(1),
        //                      make_ir_phase_switch(1)});

        Theme::tag_card(col, "ir");
        fx_cols[&engine->get_ir()] = col;
    }

    // Input/Output gain columns. Not draggable and not part of the chain, so
    // they flank the strip: input on the left, output on the right — signal
    // flows in → chain → out. The full-height meter reads bottom→top.

    input_card = make_gain_column("Input", knob_input_gain, meter_in, 1); // one input port
    output_card = make_gain_column("Output", knob_output_gain, meter_out, 2);
    {
        // Output limiter switch under the gain knob.
        sw_limiter = new ToggleSwitch;
        sw_limiter->setCheckable(true);
        sw_limiter->setToolTip(
            "Look-ahead limiter: catches peaks at −0.3 dBFS (adds 1 ms latency)");
        sw_limiter->set_accent(Theme::generic_accent());
        auto* row = new QWidget;
        auto* rl = new QVBoxLayout(row);
        rl->setContentsMargins(0, 0, 0, 0);
        rl->setSpacing(2);
        auto* cap = new QLabel("Limit");
        cap->setObjectName("toggleCaption");
        cap->setAlignment(Qt::AlignHCenter);
        rl->addWidget(sw_limiter, 0, Qt::AlignHCenter);
        rl->addWidget(cap);
        static_cast<QVBoxLayout*>(output_card->layout())->insertWidget(2, row, 0, Qt::AlignHCenter);
    }

    // Keyboard shortcut targets per card; keys are (re)assigned left to right
    // on every strip rebuild so they always match the visual order.
    fx_toggles = {
        {&engine->get_tuner(), sw_tuner_enable},
        {&engine->get_gate(), sw_gate_enable},
        {&engine->get_comp(), sw_comp_enable},
        {&engine->get_wah(), sw_wah_enable},
        {&engine->get_flanger(), sw_flanger_enable},
        {&engine->get_phaser(), sw_phaser_enable},
        {&engine->get_nam(), sw_nam_enable},
        {&engine->get_eq(), sw_eq_enable},
        {&engine->get_chorus(), sw_chorus_enable},
        {&engine->get_rotary(), sw_rotary_enable},
        {&engine->get_tremolo(), sw_tremolo_enable},
        {&engine->get_delay(), sw_delay_enable},
        {&engine->get_reverb(), sw_reverb_enable},
        {&engine->get_ir(), sw_ir_enable},
        {&engine->get_drive(), sw_drive_enable},
        {&engine->get_volume(), sw_volume_enable},
        {&engine->get_transpose(), sw_transpose_enable},
        {&engine->get_octave(), sw_octave_enable},
    };

    for (const auto& [fx, enable] : fx_toggles) {
        connect(enable, &ToggleSwitch::toggled, this, [this, fx](bool enabled) {
            update_card_bypass_state(fx, enabled);
        });
        update_card_bypass_state(fx, enable->isChecked());
    }

    // Drag sources + context menus: every card. Drop target: the strip itself.
    for (const auto& [fx, card] : fx_cols) {
        card->installEventFilter(this);
    }
    input_card->installEventFilter(this); // context menu only — not draggable
    output_card->installEventFilter(this);
    strip->setAcceptDrops(true);
    strip->installEventFilter(this);

    rebuild_effect_strip();
    midi_menu = midi_top_menu;

    scroll->setWidget(strip);

    // Rack row: input column | effect strip | output column.
    auto* rack_row = new QHBoxLayout;
    rack_row->setSpacing(6);
    rack_row->addWidget(input_card);
    rack_row->addWidget(scroll, 1);
    rack_row->addWidget(output_card);
    root_layout->addLayout(rack_row, 1);

    // Library dock (left of the rig; closable, movable, remembers state)
    library = new LibraryPanel(*library_index);
    connect(library, &LibraryPanel::activated, this, &MainWindow::load_library_entry);

    library_dock = new QDockWidget("Library", this);
    library_dock->setObjectName("libraryDock"); // saveState() needs a name
    library_dock->setAllowedAreas(Qt::LeftDockWidgetArea | Qt::RightDockWidgetArea);
    // No title bar: the panel's Models / IRs / Presets row heads the dock; Ctrl+L shows
    // and hides it.
    library_dock->setTitleBarWidget(new QWidget(library_dock));
    library_dock->setFeatures(QDockWidget::DockWidgetClosable);
    library_dock->setWidget(library);
    addDockWidget(Qt::LeftDockWidgetArea, library_dock);
    resizeDocks({library_dock}, {320}, Qt::Horizontal);

    {
        QAction* show = library_dock->toggleViewAction();
        show->setText("Show Library");
        show->setShortcut(QKeySequence("Ctrl+L"));
        library_menu->addAction(show);

        QAction* find = library_menu->addAction(QIcon::fromTheme("edit-find"), "Find in Library");
        find->setShortcut(QKeySequence::Find); // Ctrl+F
        connect(find, &QAction::triggered, this, [this] {
            find_in_library();
        });
        library_menu->addSeparator();
        connect(library_menu->addAction(QIcon::fromTheme("folder"), "Folders…"),
                &QAction::triggered, this, [this] {
                    open_settings(SettingsDialog::Page::LIBRARY);
                });
        connect(library, &LibraryPanel::folders_requested, this, [this] {
            open_settings(SettingsDialog::Page::LIBRARY);
        });
        connect(library_menu->addAction(QIcon::fromTheme("view-refresh"), "Rescan"),
                &QAction::triggered, library_index, &LibraryIndex::rescan);
        library_menu->addSeparator();
        connect(library_menu->addAction(QIcon::fromTheme("document-import"), "Import Model…"),
                &QAction::triggered, this, &MainWindow::on_import_nam);
        connect(library_menu->addAction(QIcon::fromTheme("document-import"),
                                        "Import Impulse Response…"),
                &QAction::triggered, this, &MainWindow::on_import_ir);
    }
}

void MainWindow::set_tuner_reference(int hz) {
    tuner_ref_hz = hz;
    tuner_display->set_reference(hz);
    persist_setting("tuner/reference", hz);
}

void MainWindow::set_transpose_continuous(bool on) {
    engine->get_transpose().set_continuous(on);
    knob_transpose_semis->set_snap(on ? 0.0 : 1.0);
    if (!on) {
        knob_transpose_semis->set_value(knob_transpose_semis->value()); // round to a step
    }
}

void MainWindow::set_tuner_show_hz(bool on) {
    tuner_display->set_show_hz(on);
    persist_setting("tuner/showHz", on);
}

// EQ band frequency knob (log taper, "Off" past off_at).
KnobWidget* MainWindow::make_eq_freq_knob(const QString& key, const QString& label, double lo,
                                          double hi, double def, EQProcessor::Band b,
                                          double off_at) {
    KnobWidget* k =
        late_knob("eq", key, new KnobWidget(label, lo, hi, def, "Hz"), [this, b](double v) {
            engine->get_eq().set_freq(b, v);
        });
    k->set_log_taper(true);
    k->set_value_formatter(hz_label(off_at));
    if (key == "lowCut") {
        k->setToolTip("Removes the bass below this frequency: tightens a boomy sound. All the way "
                      "down is Off");
    } else if (key == "highCut") {
        k->setToolTip("Removes the treble above this frequency: tames fizz and harshness. All "
                      "the way up is Off");
    } else {
        k->setToolTip(QString("The %1 band's centre: where its knob boosts or cuts")
                          .arg(QString(label).remove(" Freq")));
    }
    return k;
}

QWidget* MainWindow::make_delay_pct_knob(const QString& key, const QString& label, double lo,
                                         double hi, double def, std::function<void(double)> f,
                                         const QString& tip) {
    KnobWidget* k = late_knob("delay", key, new KnobWidget(label, lo, hi, def, "%"), std::move(f));
    k->set_scroll_step(1.0);
    k->setToolTip(tip);
    return static_cast<QWidget*>(k);
}

// Slot A's is the Cabinet row's Level (IRs differ in loudness on guitar even
// energy-normalized); slot B's belongs to the disabled dual cab.
KnobWidget* MainWindow::make_ir_level_knob(int slot) {
    using namespace NAMConstants;
    KnobWidget* k = late_knob("ir", slot ? "levelB" : "levelA",
                              new KnobWidget(slot ? "Level B" : "Level", IR_LEVEL_MIN, IR_LEVEL_MAX,
                                             IR_LEVEL_DEFAULT, "dB"),
                              [this, slot](double v) {
                                  engine->get_ir().set_level(slot, static_cast<float>(v));
                              });
    k->set_scroll_step(0.5);
    k->setToolTip("Level of the cabinet — for IRs that sit too quiet or loud");
    return k;
}

// Pan readout: "Center", "40 L", "25 R".
static QString format_pan(double v) {
    const int p = static_cast<int>(std::lround(v));
    return p == 0 ? QString("Center") : QString("%1 %2").arg(std::abs(p)).arg(p < 0 ? "L" : "R");
}

QWidget* MainWindow::make_ir_pan_knob(int slot) {
    KnobWidget* k = late_knob("ir", slot ? "panB" : "panA",
                              new KnobWidget(slot ? "Pan B" : "Pan A", -100.0, 100.0, 0.0, "%"),
                              [this, slot](double v) {
                                  engine->get_ir().set_pan(slot, static_cast<float>(v));
                              });
    k->set_scroll_step(10.0);
    k->set_value_formatter(&format_pan);
    return static_cast<QWidget*>(k);
}

// Cabinet slot polarity switch with its "Ø A/B" caption.
QWidget* MainWindow::make_ir_phase_switch(int slot) {
    auto* sw = new ToggleSwitch;
    sw->setCheckable(true);
    sw->setToolTip("Invert this slot's polarity (fix phase cancellation between two mics)");
    late_params.push_back([this, sw, slot] {
        toggle_param("ir", slot ? "invertB" : "invertA", sw, [this, slot](bool b) {
            engine->get_ir().set_phase(slot, b);
        });
    });
    auto* w = new QWidget;
    auto* l = new QHBoxLayout(w);
    l->setContentsMargins(0, 0, 8, 0);
    l->setSpacing(6);
    auto* cap = new QLabel(slot ? "Ø B" : "Ø A");
    cap->setObjectName("toggleCaption");
    l->addWidget(sw, 0, Qt::AlignVCenter);
    l->addWidget(cap, 0, Qt::AlignVCenter);
    return w;
}

QToolButton* MainWindow::make_ir_b_arrow(const QString& glyph, int step) {
    auto* b = new QToolButton;
    b->setObjectName("heroArrow");
    b->setText(glyph);
    b->setAutoRaise(true);
    b->setFocusPolicy(Qt::NoFocus);
    b->setToolTip(step < 0 ? "Previous IR in the library (slot B)"
                           : "Next IR in the library (slot B)");
    connect(b, &QToolButton::clicked, this, [this, step] {
        step_ir_b(step);
    });
    return b;
}

void MainWindow::step_ir_b(int step) {
    const QString next = library->neighbour(LibraryEntry::Kind::IR,
                                            QString::fromStdString(engine->ir_path_b()), step);
    if (!next.isEmpty()) {
        load_irb_file(next);
    }
}

void MainWindow::choose_ir_b() {
    QString start = QString::fromStdString(engine->ir_path_b());
    if (start.isEmpty()) {
        start = QString::fromStdString(engine->ir_path());
    }
    const QString p = QFileDialog::getOpenFileName(nullptr, "Impulse Response for Slot B", start,
                                                   "WAV Files (*.wav);;All Files (*)");
    if (!p.isEmpty()) {
        load_irb_file(p);
    }
}

void MainWindow::clear_ir_b() {
    engine->unload_irb();
    QSettings().remove("files/lastIRB");
    update_hero_cards();
}

// Input/Output column: title, big gain knob, full-height meter.
QWidget* MainWindow::make_gain_column(const QString& title, KnobWidget*& knob, VUMeter*& meter,
                                      int channel_count) {
    using namespace NAMConstants;
    auto* col = new QFrame;
    col->setProperty("fxCard", true);
    col->setProperty("displayName", title);
    auto* lay = new QVBoxLayout(col);
    lay->setContentsMargins(8, 8, 8, 8);
    lay->setSpacing(8);

    auto* name = new QLabel(title);
    name->setObjectName("fxName");
    name->setAlignment(Qt::AlignHCenter);
    knob =
        new KnobWidget("Gain", GAIN_MIN, GAIN_MAX, GAIN_DEFAULT, "dB", KnobWidget::Form::STACKED);
    knob->setToolTip(title == "Input" ? "Level into NAM-X, before every effect: set it so your "
                                        "hardest playing peaks in the meter's yellow"
                                      : "Master volume, after every effect and before the "
                                        "output limiter");
    knob->set_scroll_step(0.1);
    meter = new VUMeter(Qt::Vertical, channel_count);

    lay->addWidget(name);
    lay->addWidget(knob, 0, Qt::AlignHCenter);
    lay->addWidget(meter, 1, Qt::AlignHCenter);
    Theme::tag_card(col, "neutral"); // after children — pushes accents to them
    return col;
}

void MainWindow::find_in_library() {
    library_dock->show();
    library->focus_search();
}

void MainWindow::make_hero_controls(QWidget* card, LibraryEntry::Kind kind, QLabel*& name_out,
                                    QLabel*& meta_out) {
    QHBoxLayout* lay = row_layout(card);
    const bool model = kind == LibraryEntry::Kind::MODEL;

    // ‹ › cycle the library section in its current visible order.
    QToolButton* prev = make_library_arrow(
        "‹", -1, model ? "Previous model in the library" : "Previous IR in the library", kind);
    QToolButton* next = make_library_arrow(
        "›", +1, model ? "Next model in the library" : "Next IR in the library", kind);

    // The file name opens the Library on this row's section: the library is where
    // models and IRs are browsed (and imported).
    name_out = new QLabel(model ? "No model loaded" : "No impulse response loaded");
    name_out->setObjectName("fileStatus");
    name_out->setCursor(Qt::PointingHandCursor);
    name_out->setToolTip(model ? "Show the models in the Library"
                               : "Show the impulse responses in the Library");
    name_out->setProperty("heroKind", static_cast<int>(kind));
    name_out->installEventFilter(this);
    meta_out = new QLabel;
    meta_out->setObjectName("fileMeta");

    // ‹ › in the Sync column; the file name follows the row's knobs (if any).
    put_in_sync_column(card, prev);
    put_in_sync_column(card, next);
    int i = lay->indexOf(card->findChild<QWidget*>("syncSlot")) + 1;
    while (i < lay->count() && qobject_cast<KnobWidget*>(lay->itemAt(i)->widget())) {
        ++i;
    }
    lay->insertWidget(i++, name_out, 0, Qt::AlignVCenter);
    lay->insertWidget(i++, meta_out, 1, Qt::AlignVCenter);
}

// ‹ › on a hero row: step through the library section in its visible order.
QToolButton* MainWindow::make_library_arrow(const QString& glyph, int step, const QString& tip,
                                            LibraryEntry::Kind kind) {
    auto* b = new QToolButton;
    b->setObjectName("heroArrow");
    b->setText(glyph);
    b->setAutoRaise(true);
    b->setFocusPolicy(Qt::NoFocus);
    b->setToolTip(tip);
    connect(b, &QToolButton::clicked, this, [this, kind, step] {
        step_library(kind, step);
    });
    const QString action_id = library_step_action(kind, step);
    library_arrows.insert(action_id, b);
    b->setContextMenuPolicy(Qt::CustomContextMenu);
    connect(b, &QWidget::customContextMenuRequested, this, [this, b, action_id](const QPoint& p) {
        QMenu menu(this);
        add_learn_entries(action_id, &menu);
        if (!menu.isEmpty()) {
            menu.exec(b->mapToGlobal(p));
        }
    });
    return b;
}

QString MainWindow::library_step_action(LibraryEntry::Kind kind, int step) {
    const char* what = kind == LibraryEntry::Kind::MODEL ? "model" : "ir";
    return QString("action:%1%2").arg(what, step > 0 ? "Next" : "Prev");
}

void MainWindow::show_library_section(LibraryEntry::Kind kind) {
    library_dock->show();
    library->show_section(kind);
}

void MainWindow::layout_strip(const vector<EffectBase*>& order) {
    // Empty the layout: the stretch is recreated below, cards are reused
    // (they stay children of the strip while out of the layout).
    while (QLayoutItem* item = strip_lay->takeAt(0)) {
        delete item;
    }

    for (auto* fx : order) {
        auto it = fx_cols.find(fx);
        if (it != fx_cols.end()) {
            strip_lay->addWidget(it->second);
        }
    }
    strip_lay->addStretch();
    strip_lay->activate(); // fresh geometry now — the drag preview reads card centres
}

void MainWindow::rebuild_effect_strip() {
    layout_strip(engine->get_chain());

    // Effect keys (1…0, Q…P) always follow the rows top to bottom.
    shortcuts.clear();
    for (auto* fx : engine->get_chain()) {
        auto tg = fx_toggles.find(fx);
        if (tg != fx_toggles.end()) {
            shortcuts.add_effect(tg->second);
        }
    }
}

void MainWindow::update_card_bypass_state(EffectBase* effect, bool enabled) {
    const auto it = fx_cols.find(effect);
    if (it == fx_cols.end()) {
        return;
    }

    QWidget* card = it->second;
    if (enabled) {
        card->setGraphicsEffect(nullptr);
        return;
    }
    auto* opacity = new QGraphicsOpacityEffect(card);
    opacity->setOpacity(0.62); // dimmer reads as off; lower and dark accents vanish
    card->setGraphicsEffect(opacity);
}

void MainWindow::apply_chain_order(const QStringList& ids) {
    engine->set_chain_order(to_std_strings(ids));
    rebuild_effect_strip();
}

void MainWindow::start_card_drag(QWidget* card) {
    EffectBase* fx = nullptr;
    for (const auto& [e, w] : fx_cols) {
        if (w == card) {
            fx = e;
            break;
        }
    }
    if (!fx) {
        return;
    }
    const string id = engine->id_for_effect(fx);
    if (id.empty()) {
        return;
    }

    drag_id = id;
    preview_ids = engine->chain_ids();

    auto* mime = new QMimeData;
    mime->setData(EFFECT_MIME, QByteArray::fromStdString(id));
    auto* drag = new QDrag(card);
    drag->setMimeData(mime);
    drag->setPixmap(card->grab()); // grab before dimming
    drag->setHotSpot(drag_start_pos);

    // Dim the in-strip card: it marks its landing slot in the live preview
    // while the full-opacity pixmap follows the cursor.
    auto* dim = new QGraphicsOpacityEffect(card);
    dim->setOpacity(0.35);
    card->setGraphicsEffect(dim);

    drag->exec(Qt::MoveAction);

    // Drop committed inside the event filter; a cancelled drag just falls
    // back to the engine order here.
    auto toggles = fx_toggles.find(fx);
    update_card_bypass_state(fx, toggles != fx_toggles.end() && toggles->second->isChecked());
    drag_id.clear();
    rebuild_effect_strip();
}

void MainWindow::update_drag_preview(const QPoint& pos) {
    if (drag_id.empty()) {
        return;
    }

    vector<string> ids = preview_ids;
    ids.erase(std::remove(ids.begin(), ids.end(), drag_id), ids.end());
    if (ids.empty()) {
        return;
    }

    // Insert after every card whose centre lies above the cursor.
    int insert = 0;
    for (size_t i = 0; i < ids.size(); ++i) {
        auto it = fx_cols.find(engine->effect_by_id(ids[i]));
        if (it != fx_cols.end() && pos.y() > it->second->geometry().center().y()) {
            insert = static_cast<int>(i) + 1;
        }
    }
    ids.insert(ids.begin() + insert, drag_id);

    if (ids == preview_ids) {
        return;
    }
    preview_ids = ids;

    vector<EffectBase*> order;
    order.reserve(ids.size());
    for (const auto& s : ids) {
        if (EffectBase* e = engine->effect_by_id(s)) {
            order.push_back(e);
        }
    }
    layout_strip(order);
}

void MainWindow::commit_drag_preview() {
    if (drag_id.empty()) {
        return;
    }
    QStringList qids;
    for (const auto& s : preview_ids) {
        qids << QString::fromStdString(s);
    }
    apply_chain_order(qids);
    schedule_session_save();
}

void MainWindow::cancel_drag_preview() {
    if (drag_id.empty()) {
        return;
    }
    preview_ids = engine->chain_ids();
    rebuild_effect_strip();
}

void MainWindow::reset_card_to_defaults(QWidget* card) {
    // The enable toggle keeps its state — resetting restores the effect's
    // sound, it doesn't kick it in or out of the chain.
    ToggleSwitch* enable = nullptr;
    for (const auto& [fx, w] : fx_cols) {
        if (w == card) {
            auto tg = fx_toggles.find(fx);
            if (tg != fx_toggles.end()) {
                enable = tg->second;
            }
            break;
        }
    }

    // A parameter belongs to this card iff its widget lives inside it — the
    // registry needs no extra per-effect bookkeeping. Widget signals update
    // the engine and schedule the session save.
    for (const auto& p : params) {
        QWidget* w = p.knob ? static_cast<QWidget*>(p.knob) : static_cast<QWidget*>(p.toggle);
        if (!card->isAncestorOf(w)) {
            continue;
        }
        if (p.toggle && p.toggle == enable) {
            continue;
        }
        if (p.knob) {
            p.knob->set_value(p.knob_default);
        } else {
            p.toggle->setChecked(p.toggle_default);
        }
    }
}

bool MainWindow::eventFilter(QObject* obj, QEvent* ev) {
    switch (ev->type()) {
        case QEvent::MouseButtonPress: {
            // Reorder drags start on the ≡ grip only. The grip label ignores
            // mouse events, so the press propagates to the card — where this
            // filter sees it with the position already in card coordinates.
            auto* me = static_cast<QMouseEvent*>(ev);
            auto* card = qobject_cast<QWidget*>(obj);
            auto it = card ? card_grips.find(card) : card_grips.end();
            if (it != card_grips.end() && me->button() == Qt::LeftButton &&
                it->second->geometry().contains(me->pos())) {
                drag_card = card;
                drag_start_pos = me->pos();
            }
            break;
        }
        case QEvent::MouseMove: {
            if (!drag_card || obj != drag_card) {
                break;
            }
            auto* me = static_cast<QMouseEvent*>(ev);
            if (!(me->buttons() & Qt::LeftButton)) {
                drag_card = nullptr;
                break;
            }
            if ((me->pos() - drag_start_pos).manhattanLength() <
                QApplication::startDragDistance()) {
                break;
            }
            QWidget* card = drag_card;
            drag_card = nullptr;
            start_card_drag(card);
            return true;
        }
        case QEvent::MouseButtonRelease:
            if (obj == drag_card) {
                drag_card = nullptr;
            }
            if (const QVariant kind = obj->property("heroKind"); kind.isValid()) {
                show_library_section(static_cast<LibraryEntry::Kind>(kind.toInt()));
                return true;
            }
            break;
        case QEvent::ContextMenu: {
            // Right-click on a card (knobs keep their own menu): per-effect reset.
            auto* card = qobject_cast<QWidget*>(obj);
            if (card && obj != strip && card->property("fxCard").toBool()) {
                auto* ce = static_cast<QContextMenuEvent*>(ev);
                const QString name = card->property("displayName").toString();
                QMenu menu(card);

                // Hero rows: Import (file dialog) and Unload live here — the
                // library is the primary path, so they left the row itself.
                const bool is_amp = card == fx_cols[&engine->get_nam()];
                const bool is_cab = card == fx_cols[&engine->get_ir()];
                if (is_amp || is_cab) {
                    connect(menu.addAction(QIcon::fromTheme("document-import"),
                                           is_amp ? "Import Model…" : "Import Impulse Response…"),
                            &QAction::triggered, this,
                            is_amp ? &MainWindow::on_import_nam : &MainWindow::on_import_ir);
                    QAction* unload =
                        menu.addAction(QIcon::fromTheme("media-eject"),
                                       is_amp ? "Unload Model" : "Unload Impulse Response");
                    unload->setEnabled(is_amp ? engine->is_model_loaded() : engine->is_ir_loaded());
                    connect(unload, &QAction::triggered, this,
                            is_amp ? &MainWindow::on_unload_nam : &MainWindow::on_unload_ir);
                    menu.addSeparator();
                }

                QAction* act = menu.addAction(QIcon::fromTheme("document-revert"),
                                              "Reset " + name + " to defaults");

                // A right-click on a switch: MIDI Learn for that switch.
                for (QWidget* w = card->childAt(card->mapFromGlobal(ce->globalPos()));
                     w && w != card; w = w->parentWidget()) {
                    if (const MidiTarget* t = midi_mapper->target_for(w); t && t->toggle) {
                        menu.addSeparator();
                        add_learn_entries(t->id, &menu);
                        break;
                    }
                }

                if (menu.exec(ce->globalPos()) == act) {
                    reset_card_to_defaults(card);
                }
                return true;
            }
            break;
        }
        case QEvent::DragEnter:
            if (obj == strip) {
                auto* de = static_cast<QDragEnterEvent*>(ev);
                if (de->mimeData()->hasFormat(EFFECT_MIME) || has_loadable_urls(de->mimeData())) {
                    de->acceptProposedAction(); // files: the strip is the drop
                    return true; // target Qt found, so accept here
                }
            }
            break;
        case QEvent::DragMove:
            if (obj == strip) {
                auto* de = static_cast<QDragMoveEvent*>(ev);
                if (de->mimeData()->hasFormat(EFFECT_MIME)) {
                    de->acceptProposedAction();
                    update_drag_preview(de->position().toPoint());
                    return true;
                }
                if (has_loadable_urls(de->mimeData())) {
                    de->acceptProposedAction();
                    return true;
                }
            }
            break;
        case QEvent::DragLeave:
            if (obj == strip) {
                cancel_drag_preview();
            }
            break;
        case QEvent::Drop:
            if (obj == strip) {
                auto* de = static_cast<QDropEvent*>(ev);
                if (de->mimeData()->hasFormat(EFFECT_MIME)) {
                    de->acceptProposedAction();
                    commit_drag_preview();
                    return true;
                }
                if (de->mimeData()->hasUrls()) {
                    dropEvent(de);
                    return true;
                }
            }
            break;
        default:
            break;
    }
    return QMainWindow::eventFilter(obj, ev);
}

void MainWindow::setup_audio() {
    QSettings s;
    engine->set_driver(s.value("audio/driver").toString().toStdString());
    engine->set_exclusive_mode(s.value("audio/exclusive", false).toBool());
    engine->get_nam().set_normalize(s.value("audio/normalizeModels", true).toBool());
    const QString saved_in = s.value("audio/inputDeviceId").toString();
    const QString saved_out = s.value("audio/outputDeviceId").toString();

    bool started = false;
    if (!saved_in.isEmpty() || !saved_out.isEmpty()) {
        started = engine->start_with_devices(saved_in.toStdString(), saved_out.toStdString());
    }
    if (!started) {
        started = engine->start("NAM-X");
    }

    audio_ok = started;
    if (started) {
        audio_bar->refresh();
        if (engine->supports_port_routing()) {
            restore_connections();
        }
    } else {
        audio_bar->set_error("Not connected");
    }
    update_exclusive_notice();
}

// Exclusive mode asked for but the devices refused it: say so (the stream is shared). Not
// under a driver without it (ASIO), where the setting just waits for WASAPI.
void MainWindow::update_exclusive_notice() {
    const bool fell_back = audio_ok && engine->supports_exclusive_mode() &&
                           engine->is_exclusive_wanted() && !engine->exclusive_active();
    set_notice("exclusive",
               fell_back ? QString("Exclusive mode isn't available for these devices: using "
                                   "shared mode")
                         : QString(),
               fell_back ? QString("Another app may be using the device, or it supports no "
                                   "format exclusive mode can use.")
                         : QString());
}

void MainWindow::restart_audio_with_current_devices() {
    const QString in_id = audio_bar->input_device_id();
    const QString out_id = audio_bar->output_device_id();

    audio_ok = engine->start_with_devices(in_id.toStdString(), out_id.toStdString());
    if (audio_ok) {
        audio_bar->refresh();
        if (engine->supports_port_routing()) {
            restore_connections();
        }
    } else {
        audio_bar->set_error("Not connected");
    }
    update_exclusive_notice();
}

void MainWindow::on_import_nam() {
    const QString path = QFileDialog::getOpenFileName(nullptr, "Import NAM Model",
                                                      QSettings().value("files/lastNAM").toString(),
                                                      "NAM Files (*.nam);;All Files (*)");
    if (!path.isEmpty()) {
        load_model_file(path);
    }
}

void MainWindow::on_unload_nam() {
    engine->unload_model();
    QSettings().remove("files/lastNAM");
    library->set_loaded_path(LibraryEntry::Kind::MODEL, {});
    update_hero_cards();
}

void MainWindow::on_import_ir() {
    const QString path = QFileDialog::getOpenFileName(nullptr, "Import Impulse Response",
                                                      QSettings().value("files/lastIR").toString(),
                                                      "WAV Files (*.wav);;All Files (*)");
    if (!path.isEmpty()) {
        load_ir_file(path);
    }
}

void MainWindow::on_unload_ir() {
    engine->unload_ir();
    QSettings().remove("files/lastIR");
    library->set_loaded_path(LibraryEntry::Kind::IR, {});
    update_hero_cards();
}

bool MainWindow::load_model_file(const QString& path, bool quiet) {
    // Absolute: a relative path from the command line would be persisted relative and
    // fail from another working directory (audit 2026-10-04, Fable item 10).
    const QString clean = QDir::cleanPath(QFileInfo(path).absoluteFilePath());
    // Same file again (preset reload, arrow wrap-around on a one-item list):
    // skip the synchronous rebuild + prewarm and the audible state swap.
    if (!(engine->is_model_loaded() && QString::fromStdString(engine->model_path()) == clean)) {
        if (!engine->load_model(clean.toStdString())) {
            if (!quiet) {
                QMessageBox::critical(this, "Model",
                                      "Failed to load NAM model:\n" + clean + "\n\n" +
                                          QString::fromStdString(engine->model_load_error()));
            }
            return false;
        }
    }
    QSettings().setValue("files/lastNAM", clean);
    library->note_used(clean);
    library->set_loaded_path(LibraryEntry::Kind::MODEL, clean);
    update_hero_cards();
    return true;
}

bool MainWindow::load_ir_file(const QString& path, bool quiet) {
    // Absolute: a relative path from the command line would be persisted relative and
    // fail from another working directory (audit 2026-10-04, Fable item 10).
    const QString clean = QDir::cleanPath(QFileInfo(path).absoluteFilePath());
    if (!(engine->is_ir_loaded() && QString::fromStdString(engine->ir_path()) == clean)) {
        if (!engine->load_ir(clean.toStdString())) {
            if (!quiet) {
                QMessageBox::critical(this, "Impulse Response",
                                      "Failed to load IR:\n" + clean + "\n\n" +
                                          QString::fromStdString(engine->ir_load_error()));
            }
            return false;
        }
    }
    QSettings().setValue("files/lastIR", clean);
    library->note_used(clean);
    library->set_loaded_path(LibraryEntry::Kind::IR, clean);
    update_hero_cards();
    return true;
}

bool MainWindow::load_irb_file(const QString& path, bool quiet) {
    // Absolute: a relative path from the command line would be persisted relative and
    // fail from another working directory (audit 2026-10-04, Fable item 10).
    const QString clean = QDir::cleanPath(QFileInfo(path).absoluteFilePath());
    if (!(engine->is_irb_loaded() && QString::fromStdString(engine->ir_path_b()) == clean)) {
        if (!engine->load_irb(clean.toStdString())) {
            if (!quiet) {
                QMessageBox::critical(this, "Impulse Response",
                                      "Failed to load IR (slot B):\n" + clean + "\n\n" +
                                          QString::fromStdString(engine->ir_b_load_error()));
            }
            return false;
        }
    }
    QSettings().setValue("files/lastIRB", clean);
    library->note_used(clean);
    update_hero_cards();
    return true;
}

void MainWindow::load_library_entry(LibraryEntry::Kind kind, const QString& path) {
    switch (kind) {
        case LibraryEntry::Kind::MODEL:
            load_model_file(path);
            break;
        case LibraryEntry::Kind::IR:
            load_ir_file(path);
            break;
        case LibraryEntry::Kind::PRESET:
            load_preset_file(path);
            break;
    }
}

void MainWindow::step_library(LibraryEntry::Kind kind, int step) {
    const QString current = kind == LibraryEntry::Kind::MODEL
                                ? QString::fromStdString(engine->model_path())
                                : QString::fromStdString(engine->ir_path());
    const QString next = library->neighbour(kind, current, step);
    if (!next.isEmpty() && next != QDir::cleanPath(current)) {
        load_library_entry(kind, next);
    }
}

bool MainWindow::has_loadable_urls(const QMimeData* mime) {
    if (!mime || !mime->hasUrls()) {
        return false;
    }
    for (const QUrl& u : mime->urls()) {
        bool ok = false;
        LibraryIndex::kind_for_path(u.toLocalFile(), &ok);
        if (u.isLocalFile() && ok) {
            return true;
        }
    }
    return false;
}

void MainWindow::dragEnterEvent(QDragEnterEvent* ev) {
    if (has_loadable_urls(ev->mimeData())) {
        ev->acceptProposedAction();
    }
}

void MainWindow::dropEvent(QDropEvent* ev) {
    if (!ev->mimeData()->hasUrls()) {
        return;
    }
    QStringList paths;
    for (const QUrl& u : ev->mimeData()->urls()) {
        if (u.isLocalFile()) {
            paths << u.toLocalFile();
        }
    }
    if (!has_loadable_urls(ev->mimeData())) {
        return;
    }
    ev->acceptProposedAction();
    open_paths(paths);
}

void MainWindow::open_paths(const QStringList& paths) {
    // One file per kind: the last model, the last IR, the last preset win.
    // The preset goes first so a model/IR given alongside overrides its own.
    QString model, ir, preset;
    for (const QString& p : paths) {
        bool ok = false;
        switch (LibraryIndex::kind_for_path(p, &ok)) {
            case LibraryEntry::Kind::MODEL:
                if (ok) {
                    model = p;
                }
                break;
            case LibraryEntry::Kind::IR:
                if (ok) {
                    ir = p;
                }
                break;
            case LibraryEntry::Kind::PRESET:
                if (ok) {
                    preset = p;
                }
                break;
        }
    }
    if (!preset.isEmpty()) {
        load_preset_file(preset);
    }
    if (!model.isEmpty()) {
        load_model_file(model);
    }
    if (!ir.isEmpty()) {
        load_ir_file(ir);
    }
}

void MainWindow::knob_param(const QString& group, const QString& key, KnobWidget* knob,
                            const std::function<void(double)>& apply, ParamScope scope) {
    connect(knob, &KnobWidget::value_changed, this, apply);
    connect(knob, &KnobWidget::value_changed, this, &MainWindow::schedule_session_save);
    // The widget is the truth from the start: the engine's own default need not match
    // (audit 2026-10-04, Fable item 04 — the Drive card and two Stereo switches didn't).
    apply(knob->value());
    params.push_back({group, key, knob, nullptr, knob->get_default_value(), false, scope});
    const QString card = target_label_for(knob, group, key);
    midi_mapper->add_knob("param:" + (group.isEmpty() ? key : group + "/" + key), card,
                          key == "syncNote" ? knob->get_label() + " (note)" : knob->get_label(),
                          knob);
}

void MainWindow::toggle_param(const QString& group, const QString& key, ToggleSwitch* sw,
                              const std::function<void(bool)>& apply, ParamScope scope) {
    connect(sw, &ToggleSwitch::toggled, this, apply);
    connect(sw, &ToggleSwitch::toggled, this, &MainWindow::schedule_session_save);
    apply(sw->isChecked()); // see knob_param
    params.push_back({group, key, nullptr, sw, 0.0, sw->isChecked(), scope});
    const QString label = key == "stereo" ? "Stereo"
                          : key == "sync" ? "Sync"
                          : key == "mute" ? "Mute"
                                          : "On / Off";
    midi_mapper->add_toggle("param:" + (group.isEmpty() ? key : group + "/" + key),
                            target_label_for(sw, group, key), label, sw);
}

QString MainWindow::target_label_for(QWidget* w, const QString& group, const QString& key) const {
    // The card's display name ("Delay", "Input") groups the target.
    for (QWidget* p = w; p; p = p->parentWidget()) {
        if (p->property("displayName").isValid()) {
            return p->property("displayName").toString();
        }
    }
    return group.isEmpty() ? key : group;
}

void MainWindow::setup_midi(QMenu* top_menu) {
    // Actions
    for (int i = 0; i < PresetBar::SLOT_COUNT; ++i) {
        midi_mapper->add_action(QString("action:slot%1").arg(i + 1), "Presets",
                                QString("Slot %1").arg(i + 1), [this, i] {
                                    preset_bar->recall_slot(i);
                                });
    }
    midi_mapper->add_action("action:presetNext", "Presets", "Next preset", [this] {
        step_preset(+1);
    });
    midi_mapper->add_action("action:presetPrev", "Presets", "Previous preset", [this] {
        step_preset(-1);
    });
    for (const auto kind : {LibraryEntry::Kind::MODEL, LibraryEntry::Kind::IR}) {
        const bool model = kind == LibraryEntry::Kind::MODEL;
        const QString group = model ? "Amplifier" : "Cabinet";
        const QString what = model ? "model" : "IR";
        for (const int step : {+1, -1}) {
            midi_mapper->add_action(library_step_action(kind, step), group,
                                    QString(step > 0 ? "Next %1" : "Previous %1").arg(what),
                                    [this, kind, step] {
                                        step_library(kind, step);
                                    });
        }
    }
    midi_mapper->add_action("action:abToggle", "Presets", "Switch A / B", [this] {
        switch_ab(1 - ab_active);
    });
    midi_mapper->add_action("action:metronome", "Metronome", "Start / stop", [this] {
        tempo_bar->toggle_play();
    });
    midi_mapper->add_action("action:tap", "Tempo", "Tap", [this] {
        tempo_bar->tap_tempo();
    });

    // The cards' Reverse switches flip their pedal knob's sweep.
    midi_mapper->set_reverse_switch("param:dynamicWah/position", sw_wah_reverse);
    midi_mapper->set_reverse_switch("param:transpose/semitones", sw_transpose_reverse);
    midi_mapper->set_reverse_switch("param:volume/position", sw_volume_reverse);

    // Learn entries in every context menu
    KnobWidget::set_menu_hook([this](KnobWidget* k, QMenu* menu) {
        if (const MidiTarget* t = midi_mapper->target_for(k)) {
            menu->addSeparator();
            add_learn_entries(t->id, menu);
        }
    });
    auto hook = [this](const QString& id, QMenu* menu) {
        add_learn_entries(id, menu);
    };
    preset_bar->set_learn_menu_hook(hook);
    tempo_bar->set_learn_menu_hook(hook);

    learn_esc = new QShortcut(QKeySequence(Qt::Key_Escape), this);
    learn_esc->setEnabled(false);
    learn_esc->setWhatsThis("Cancel MIDI learn");
    connect(learn_esc, &QShortcut::activated, midi_mapper, &MidiMapper::cancel_learn);
    connect(midi_mapper, &MidiMapper::learn_changed, this, &MainWindow::on_learn_changed);

    // Input
    midi = MidiInput::create(this);
    connect(midi, &MidiInput::message_received, midi_mapper, &MidiMapper::handle);
    midi_ok = midi->start();
    connect(midi_mapper, &MidiMapper::tempo_from_clock, tempo_bar, &TempoBar::set_bpm);

    // Status bar: a light that blinks on incoming MIDI.
    lbl_midi = new QLabel;
    lbl_midi->setObjectName("statusItem");
    lbl_midi->setTextFormat(Qt::RichText);
    statusBar()->addWidget(lbl_midi);
    midi_blink = new QTimer(this);
    midi_blink->setSingleShot(true);
    midi_blink->setInterval(120);
    connect(midi_blink, &QTimer::timeout, this, [this] {
        show_midi_light(false);
    });
    connect(midi_mapper, &MidiMapper::activity, this, &MainWindow::on_midi_activity);
    show_midi_light(false);
    lbl_midi->setToolTip(
        midi_ok ? QString("MIDI input (%1) — MIDI → Mappings…").arg(midi->backend_name())
                : QString("MIDI is not available on this system"));

    // Menu
    connect(top_menu->addAction("Mappings…"), &QAction::triggered, this, [this] {
        open_midi_mappings();
    });
    QMenu* devices = top_menu->addMenu("Devices");
    connect(devices, &QMenu::aboutToShow, this, [this, devices] {
        populate_midi_devices_menu(devices);
    });
    QAction* clock = top_menu->addAction("Follow MIDI Clock");
    clock->setCheckable(true);
    connect(top_menu, &QMenu::aboutToShow, clock, [this, clock] {
        clock->setChecked(midi_mapper->get_follow_clock());
    });
    connect(clock, &QAction::toggled, midi_mapper, &MidiMapper::set_follow_clock);
}

void MainWindow::open_settings(SettingsDialog::Page page) {
    if (!settings_dialog) {
        SettingsTargets targets{
            .engine = *engine,
            .status_bar = *audio_bar,
            .midi = midi_ok ? midi : nullptr,
            .midi_mapper = *midi_mapper,
            .library_index = *library_index,
            .tuner_reference = *tuner_reference_box,
            .tuner_display = *tuner_display,
            .set_tuner_show_hz =
                [this](bool on) {
                    set_tuner_show_hz(on);
                },
            .window = *this,
            .open_midi_mappings =
                [this] {
                    open_midi_mappings();
                },
            .restart_audio =
                [this] {
                    restart_audio_with_current_devices();
                },
            .set_normalize_models =
                [this](bool on) {
                    QSettings().setValue("audio/normalizeModels", on);
                    engine->get_nam().set_normalize(on);
                    update_hero_cards();
                },
        };
        settings_dialog = new SettingsDialog(std::move(targets), this);
    }
    settings_dialog->show_page(page);
}

void MainWindow::open_midi_mappings() {
    MidiMappingsDialog dlg(*midi_mapper, midi_ok ? midi : nullptr, this);
    dlg.exec();
}

void MainWindow::populate_midi_devices_menu(QMenu* devices) {
    devices->clear();
    const QStringList list = midi_ok ? midi->devices() : QStringList();
    if (list.isEmpty()) {
        devices->addAction(midi_ok ? "No MIDI devices found" : "MIDI not available")
            ->setEnabled(false);
    }
    for (const QString& d : list) {
        QAction* a = devices->addAction(d);
        a->setCheckable(true);
        a->setChecked(midi->is_enabled(d));
        connect(a, &QAction::toggled, this, [this, d](bool on) {
            midi->set_enabled(d, on);
        });
    }
}

void MainWindow::add_learn_entries(const QString& target_id, QMenu* menu) {
    const MidiTarget* t = midi_mapper->target(target_id);
    if (!t) {
        return;
    }
    connect(menu->addAction("MIDI Learn"), &QAction::triggered, this, [this, target_id] {
        start_learn(target_id);
    });
    if (midi_mapper->has_mapping(target_id)) {
        connect(menu->addAction("Forget MIDI (" + midi_mapper->mapping_summary(target_id) + ")"),
                &QAction::triggered, this, [this, target_id] {
                    midi_mapper->forget(target_id);
                });
    }
}

QWidget* MainWindow::widget_for_target(const QString& target_id) const {
    if (const MidiTarget* t = midi_mapper->target(target_id)) {
        if (t->knob) {
            return t->knob;
        }
        if (t->toggle) {
            return t->toggle;
        }
    }
    if (QWidget* w = preset_bar->action_widget(target_id)) {
        return w;
    }
    if (QWidget* w = library_arrows.value(target_id)) {
        return w;
    }
    return tempo_bar->action_widget(target_id);
}

void MainWindow::start_learn(const QString& target_id) {
    if (!midi_ok) {
        QMessageBox::information(this, "MIDI Learn", "MIDI input is not available on this system.");
        return;
    }
    midi_mapper->learn(target_id);
}

// Synced: the note-value knob replaces the free one.
static void show_synced_knob(KnobWidget* free_knob, KnobWidget* note, bool on) {
    free_knob->setVisible(!on);
    note->setVisible(on);
}

void MainWindow::on_learn_changed() {
    // Drop the previous highlight.
    if (learn_widget) {
        learn_widget->setGraphicsEffect(nullptr);
        learn_widget = nullptr;
        update_inactive_controls(); // the glow replaced a dimmed control's fade
    }
    const QString target = midi_mapper->learning();
    learn_esc->setEnabled(!target.isEmpty());
    if (target.isEmpty()) {
        if (!learn_target.isEmpty()) {
            const MidiTarget* t = midi_mapper->target(learn_target);
            const QString summary = midi_mapper->mapping_summary(learn_target);
            statusBar()->showMessage(
                summary.isEmpty() || !t
                    ? QString("MIDI Learn cancelled")
                    : QString("MIDI: %1 → %2 · %3").arg(summary, t->group, t->label),
                4000);
        }
        learn_target.clear();
        return;
    }
    learn_target = target;
    const MidiTarget* t = midi_mapper->target(target);
    statusBar()->showMessage(
        QString("MIDI Learn: move a control on your MIDI device for %1 · %2 — Esc cancels")
            .arg(t ? t->group : QString(), t ? t->label : target));
    if (QWidget* w = widget_for_target(target)) {
        auto* glow = new QGraphicsDropShadowEffect(w);
        glow->setColor(Theme::status_warn());
        glow->setBlurRadius(22);
        glow->setOffset(0, 0);
        w->setGraphicsEffect(glow);
        learn_widget = w;
    }
}

void MainWindow::add_tempo_sync(QWidget* card, KnobWidget* free_knob, const QString& label,
                                bool is_time, int default_note, double min, double max,
                                std::function<void(double)> push, ToggleSwitch* shared_sync) {
    // The free knob's own row: the card's main row, or one of its ▾ detail rows.
    auto* lay = static_cast<QHBoxLayout*>(free_knob->parentWidget()->layout());

    // Note knob in the free knob's place, shown while synced.
    auto* note =
        new KnobWidget(label, 0, static_cast<double>(TempoSync::NOTES.size() - 1), default_note);
    note->set_snap(1.0);
    note->set_value_formatter([](double v) {
        return TempoSync::label(v);
    });
    note->setToolTip(
        is_time ? QString("%1 as a note value at the global tempo (capped at %2 ms)")
                      .arg(label)
                      .arg(max)
                : QString("%1: one LFO cycle per note value at the global tempo").arg(label));
    note->hide();
    lay->insertWidget(lay->indexOf(free_knob) + 1, note, 0, Qt::AlignVCenter);

    // Sync switch in the main row's Sync column, right of Stereo — also for a knob that
    // sits in a ▾ detail row (Reverb Pre-delay). A second synced knob on the row (Delay
    // R Time) follows the switch already there.
    ToggleSwitch* sw = shared_sync;
    if (sw) {
        connect(sw, &ToggleSwitch::toggled, this, [free_knob, note](bool on) {
            show_synced_knob(free_knob, note, on);
        });
        synced.push_back({free_knob, note, sw, is_time, min, max, std::move(push)});
        return;
    }
    sw = new ToggleSwitch;
    sw->setCheckable(true);
    sw->setToolTip(QString("Sync %1 to the global tempo").arg(label));
    auto* cap = new QLabel("Sync");
    cap->setObjectName("toggleCaption");
    QWidget* slot = card->findChild<QWidget*>("syncSlot");
    auto* sl = static_cast<QHBoxLayout*>(slot->layout());
    sl->addWidget(sw, 0, Qt::AlignVCenter);
    sl->addWidget(cap, 0, Qt::AlignVCenter);
    sl->addStretch();

    connect(sw, &ToggleSwitch::toggled, this, [free_knob, note](bool on) {
        show_synced_knob(free_knob, note, on);
    });
    synced.push_back({free_knob, note, sw, is_time, min, max, std::move(push)});
}

MainWindow::SyncedParam& MainWindow::sync_of(KnobWidget* free_knob) {
    for (auto& s : synced) {
        if (s.free_knob == free_knob) {
            return s;
        }
    }
    Q_UNREACHABLE();
}

void MainWindow::push_synced(KnobWidget* free_knob) {
    const SyncedParam& s = sync_of(free_knob);
    if (!s.sync->isChecked()) {
        s.push(s.free_knob->value());
        return;
    }
    const double idx = s.note_knob->value();
    const double v = s.is_time ? TempoSync::note_ms(bpm, idx) : TempoSync::note_hz(bpm, idx);
    s.push(std::clamp(v, s.min, s.max));
}

void MainWindow::set_tempo(double new_bpm) {
    bpm = new_bpm;
    for (auto& s : synced) {
        if (s.sync->isChecked()) {
            push_synced(s.free_knob);
        }
    }
    schedule_session_save(); // a preset that syncs keeps its tempo: refresh its `*`
}

void MainWindow::schedule_session_save() {
    if (session_save_timer) {
        session_save_timer->start();
    }
    if (preset_state_timer) {
        preset_state_timer->start();
    }
}

void MainWindow::save_session_state() {
    QSettings s;
    for (auto it = pending_settings.cbegin(); it != pending_settings.cend(); ++it) {
        s.setValue(it.key(), it.value());
    }
    pending_settings.clear();
    s.beginGroup("session");
    for (const auto& p : params) {
        const QString path = p.group.isEmpty() ? p.key : p.group + "/" + p.key;
        s.setValue(path, p.knob ? QVariant(p.knob->value()) : QVariant(p.toggle->isChecked()));
    }
    QStringList order;
    for (const auto& id : engine->chain_ids()) {
        order << QString::fromStdString(id);
    }
    s.setValue("effectOrder", order);
    // The current preset and the state it was loaded with, so the name and
    // its `*` come back exactly after a restart.
    s.setValue("presetPath", preset_path);
    s.setValue(
        "presetBaseline",
        preset_path.isEmpty()
            ? QString()
            : QString::fromUtf8(QJsonDocument(preset_baseline).toJson(QJsonDocument::Compact)));
    s.endGroup();
}

void MainWindow::restore_session_state() {
    QSettings s;
    s.beginGroup("session");
    // Session keys are preset keys: an old session's Delay R Time goes through the
    // same upgrade as an old preset's.
    if (s.contains("delay/rightRatio")) {
        QJsonObject delay;
        for (const char* key : {"time", "syncNote", "rightRatio", "rightTime", "rightSyncNote"}) {
            if (s.contains(QString("delay/") + key)) {
                delay[key] = s.value(QString("delay/") + key).toDouble();
            }
        }
        delay = PresetSerializer::upgrade(QJsonObject{{"delay", delay}})["delay"].toObject();
        s.setValue("delay/rightTime", delay["rightTime"].toDouble());
        s.setValue("delay/rightSyncNote", delay["rightSyncNote"].toDouble());
        s.remove("delay/rightRatio");
    }
    for (const auto& p : params) {
        const QString path = p.group.isEmpty() ? p.key : p.group + "/" + p.key;
        if (!s.contains(path)) {
            continue; // first run: widgets keep their defaults
        }
        if (p.knob) {
            p.knob->set_value(s.value(path, p.knob_default).toDouble());
        } else {
            p.toggle->setChecked(s.value(path, p.toggle_default).toBool());
        }
    }
    const QStringList order = s.value("effectOrder").toStringList();
    if (!order.isEmpty()) {
        apply_chain_order(order);
    }
    s.endGroup();
}

// Every user-facing parameter, registered exactly once. Runs after setupUI so
// the captured widget states are the defaults (they mirror the engine's).
// Group/key names are the v1 preset schema; an empty group means the key sits
// at the JSON root.
void MainWindow::register_parameters() {
    AudioEngine* e = engine.get();
    // Time-based knobs: every change of free value, sync toggle or note value
    // re-pushes the effective value (see pushSynced).
    auto synced_handler = [this](KnobWidget* k) {
        return [this, k](double) {
            push_synced(k);
        };
    };

    // Input/Output match the interface and the speakers, not a sound: global, like the
    // limiter (user, 2026-10-24).
    knob_param(
        "", "inputGain", knob_input_gain,
        [e](double v) {
            e->set_input_gain(static_cast<float>(v));
        },
        ParamScope::GLOBAL);
    knob_param(
        "", "outputGain", knob_output_gain,
        [e](double v) {
            e->set_output_gain(static_cast<float>(v));
        },
        ParamScope::GLOBAL);

    toggle_param("tuner", "enabled", sw_tuner_enable, [e](bool b) {
        e->get_tuner().set_enabled(b);
    });
    toggle_param("tuner", "mute", sw_tuner_mute, [e](bool b) {
        e->get_tuner().set_mute(b);
    });

    toggle_param("transpose", "enabled", sw_transpose_enable, [e](bool b) {
        e->get_transpose().set_enabled(b);
    });
    // Registered before Semitones (a late knob), so a preset's fractional value
    // isn't rounded by the discrete snap on its way in.
    toggle_param("transpose", "continuous", sw_transpose_continuous, [this](bool b) {
        set_transpose_continuous(b);
    });
    // Reverse: read by the MIDI mapper (MidiTarget::reverse), nothing for the engine.
    toggle_param("transpose", "reverse", sw_transpose_reverse, [](bool) {});

    toggle_param("octave", "enabled", sw_octave_enable, [e](bool b) {
        e->get_octave().set_enabled(b);
    });

    toggle_param("noiseGate", "enabled", sw_gate_enable, [e](bool b) {
        e->get_gate().set_enabled(b);
    });
    knob_param("noiseGate", "threshold", knob_gate_thresh, [e](double v) {
        e->get_gate().set_threshold(static_cast<float>(v));
    });
    knob_param("noiseGate", "attack", knob_gate_attack, [e](double v) {
        e->get_gate().set_attack(static_cast<float>(v));
    });
    knob_param("noiseGate", "release", knob_gate_release, [e](double v) {
        e->get_gate().set_release(static_cast<float>(v));
    });

    toggle_param("compressor", "enabled", sw_comp_enable, [e](bool b) {
        e->get_comp().set_enabled(b);
    });
    knob_param("compressor", "threshold", knob_comp_thresh, [e](double v) {
        e->get_comp().set_threshold(static_cast<float>(v));
    });
    knob_param("compressor", "ratio", knob_comp_ratio, [e](double v) {
        e->get_comp().set_ratio(static_cast<float>(v));
    });
    knob_param("compressor", "attack", knob_comp_attack, [e](double v) {
        e->get_comp().set_attack(static_cast<float>(v));
    });
    knob_param("compressor", "release", knob_comp_release, [e](double v) {
        e->get_comp().set_release(static_cast<float>(v));
    });
    knob_param("compressor", "makeup", knob_comp_makeup, [e](double v) {
        e->get_comp().set_makeup(static_cast<float>(v));
    });

    toggle_param("dynamicWah", "enabled", sw_wah_enable, [e](bool b) {
        e->get_wah().set_enabled(b);
    });
    toggle_param("dynamicWah", "mode", sw_wah_manual, [e](bool b) {
        e->get_wah().set_pedal_mode(b);
    });
    // Reverse: read by the MIDI mapper (MidiTarget::reverse), nothing for the engine.
    toggle_param("dynamicWah", "reverse", sw_wah_reverse, [](bool) {});
    knob_param("dynamicWah", "sensitivity", knob_wah_sens, [e](double v) {
        e->get_wah().set_sensitivity_pct(static_cast<float>(v));
    });
    knob_param("dynamicWah", "resonance", knob_wah_res, [e](double v) {
        e->get_wah().set_resonance_pct(static_cast<float>(v));
    });
    knob_param("dynamicWah", "mix", knob_wah_mix, [e](double v) {
        e->get_wah().set_mix_pct(static_cast<float>(v));
    });

    toggle_param("flanger", "enabled", sw_flanger_enable, [e](bool b) {
        e->get_flanger().set_enabled(b);
    });
    toggle_param("flanger", "stereo", sw_flanger_stereo, [e](bool b) {
        e->get_flanger().set_stereo_mode(b);
    });
    knob_param("flanger", "rate", knob_fl_rate, synced_handler(knob_fl_rate));
    toggle_param("flanger", "sync", sync_of(knob_fl_rate).sync, synced_handler(knob_fl_rate));
    knob_param("flanger", "syncNote", sync_of(knob_fl_rate).note_knob,
               synced_handler(knob_fl_rate));
    knob_param("flanger", "depth", knob_fl_depth, [e](double v) {
        e->get_flanger().set_depth_pct(static_cast<float>(v));
    });
    knob_param("flanger", "feedback", knob_fl_feedback, [e](double v) {
        e->get_flanger().set_feedback_pct(static_cast<float>(v));
    });
    knob_param("flanger", "mix", knob_fl_mix, [e](double v) {
        e->get_flanger().set_mix_pct(static_cast<float>(v));
    });

    toggle_param("phaser", "enabled", sw_phaser_enable, [e](bool b) {
        e->get_phaser().set_enabled(b);
    });
    toggle_param("phaser", "stereo", sw_phaser_stereo, [e](bool b) {
        e->get_phaser().set_stereo_mode(b);
    });
    knob_param("phaser", "rate", knob_ph_rate, synced_handler(knob_ph_rate));
    toggle_param("phaser", "sync", sync_of(knob_ph_rate).sync, synced_handler(knob_ph_rate));
    knob_param("phaser", "syncNote", sync_of(knob_ph_rate).note_knob, synced_handler(knob_ph_rate));
    knob_param("phaser", "depth", knob_ph_depth, [e](double v) {
        e->get_phaser().set_depth_pct(static_cast<float>(v));
    });
    knob_param("phaser", "feedback", knob_ph_feedback, [e](double v) {
        e->get_phaser().set_feedback_pct(static_cast<float>(v));
    });
    knob_param("phaser", "mix", knob_ph_mix, [e](double v) {
        e->get_phaser().set_mix_pct(static_cast<float>(v));
    });

    toggle_param("drive", "enabled", sw_drive_enable, [e](bool b) {
        e->get_drive().set_enabled(b);
    });
    knob_param("drive", "drive", knob_drive, [e](double v) {
        e->get_drive().set_drive_pct(static_cast<float>(v));
    });
    knob_param("drive", "tone", knob_drive_tone, [e](double v) {
        e->get_drive().set_tone_pct(static_cast<float>(v));
    });
    knob_param("drive", "level", knob_drive_level, [e](double v) {
        e->get_drive().set_level(static_cast<float>(v));
    });

    toggle_param("", "namEnabled", sw_nam_enable, [e](bool b) {
        e->get_nam().set_enabled(b);
    });
    knob_param("nam", "input", knob_nam_input, [e](double v) {
        e->get_nam().set_input_db(static_cast<float>(v));
    });
    knob_param("nam", "output", knob_nam_output, [e](double v) {
        e->get_nam().set_output_db(static_cast<float>(v));
    });

    toggle_param("eq", "enabled", sw_eq_enable, [e](bool b) {
        e->get_eq().set_enabled(b);
    });
    knob_param("eq", "low", knob_low, [e](double v) {
        e->get_eq().set_low_gain(v);
    });
    knob_param("eq", "mid", knob_mid, [e](double v) {
        e->get_eq().set_mid_gain(v);
    });
    knob_param("eq", "treble", knob_treble, [e](double v) {
        e->get_eq().set_treble_gain(v);
    });

    toggle_param("rotary", "enabled", sw_rotary_enable, [e](bool b) {
        e->get_rotary().set_enabled(b);
    });
    toggle_param("rotary", "stereo", sw_rotary_stereo, [e](bool b) {
        e->get_rotary().set_stereo_mode(b);
    });
    toggle_param("rotary", "fast", sw_rotary_fast, [e](bool b) {
        e->get_rotary().set_fast(b);
    });
    toggle_param("chorus", "enabled", sw_chorus_enable, [e](bool b) {
        e->get_chorus().set_enabled(b);
    });
    toggle_param("chorus", "stereo", sw_chorus_stereo, [e](bool b) {
        e->get_chorus().set_stereo_mode(b);
    });
    knob_param("chorus", "rate", knob_ch_rate, synced_handler(knob_ch_rate));
    toggle_param("chorus", "sync", sync_of(knob_ch_rate).sync, synced_handler(knob_ch_rate));
    knob_param("chorus", "syncNote", sync_of(knob_ch_rate).note_knob, synced_handler(knob_ch_rate));
    knob_param("chorus", "depth", knob_ch_depth, [e](double v) {
        e->get_chorus().set_depth_pct(static_cast<float>(v));
    });
    knob_param("chorus", "mix", knob_ch_mix, [e](double v) {
        e->get_chorus().set_mix_pct(static_cast<float>(v));
    });

    toggle_param("tremolo", "enabled", sw_tremolo_enable, [e](bool b) {
        e->get_tremolo().set_enabled(b);
    });
    toggle_param("tremolo", "stereo", sw_tremolo_stereo, [e](bool b) {
        e->get_tremolo().set_stereo_mode(b);
    });
    knob_param("tremolo", "rate", knob_tr_rate, synced_handler(knob_tr_rate));
    toggle_param("tremolo", "sync", sync_of(knob_tr_rate).sync, synced_handler(knob_tr_rate));
    knob_param("tremolo", "syncNote", sync_of(knob_tr_rate).note_knob,
               synced_handler(knob_tr_rate));
    knob_param("tremolo", "depth", knob_tr_depth, [e](double v) {
        e->get_tremolo().set_depth_pct(static_cast<float>(v));
    });

    toggle_param("delay", "enabled", sw_delay_enable, [e](bool b) {
        e->get_delay().set_enabled(b);
    });
    toggle_param("delay", "stereo", sw_delay_stereo, [e](bool b) {
        e->get_delay().set_stereo_mode(b);
    });
    knob_param("delay", "time", knob_del_time, synced_handler(knob_del_time));
    toggle_param("delay", "sync", sync_of(knob_del_time).sync, [this](bool) {
        push_synced(knob_del_time);
        push_synced(knob_del_right_time);
    });
    knob_param("delay", "syncNote", sync_of(knob_del_time).note_knob,
               synced_handler(knob_del_time));
    knob_param("delay", "rightTime", knob_del_right_time, synced_handler(knob_del_right_time));
    knob_param("delay", "rightSyncNote", sync_of(knob_del_right_time).note_knob,
               synced_handler(knob_del_right_time));
    knob_param("delay", "feedback", knob_del_feedback, [e](double v) {
        e->get_delay().set_feedback_pct(static_cast<float>(v));
    });
    knob_param("delay", "mix", knob_del_mix, [e](double v) {
        e->get_delay().set_mix_pct(static_cast<float>(v));
    });

    toggle_param("reverb", "enabled", sw_reverb_enable, [e](bool b) {
        e->get_reverb().set_enabled(b);
    });
    knob_param("reverb", "roomSize", knob_rev_room, [e](double v) {
        e->get_reverb().set_room_size_pct(static_cast<float>(v));
    });
    knob_param("reverb", "damping", knob_rev_damping, [e](double v) {
        e->get_reverb().set_damping_pct(static_cast<float>(v));
    });
    knob_param("reverb", "width", knob_rev_width, [e](double v) {
        e->get_reverb().set_width_pct(static_cast<float>(v));
    });
    knob_param("reverb", "mix", knob_rev_mix, [e](double v) {
        e->get_reverb().set_mix_pct(static_cast<float>(v));
    });
    knob_param("reverb", "preDelay", knob_rev_pre, synced_handler(knob_rev_pre));
    toggle_param("reverb", "preDelaySync", sync_of(knob_rev_pre).sync,
                 synced_handler(knob_rev_pre));
    knob_param("reverb", "preDelaySyncNote", sync_of(knob_rev_pre).note_knob,
               synced_handler(knob_rev_pre));

    toggle_param("", "irEnabled", sw_ir_enable, [e](bool b) {
        e->get_ir().set_enabled(b);
    });

    toggle_param("volume", "enabled", sw_volume_enable, [e](bool b) {
        e->get_volume().set_enabled(b);
    });
    // Reverse: read by the MIDI mapper (MidiTarget::reverse), nothing for the engine.
    toggle_param("volume", "reverse", sw_volume_reverse, [](bool) {});
    knob_param("volume", "position", knob_vol_pos, [e](double v) {
        e->get_volume().set_position_pct(static_cast<float>(v));
    });
    knob_param("volume", "mid", knob_vol_mid, [e](double v) {
        e->get_volume().set_mid(static_cast<float>(v));
    });

    toggle_param(
        "", "limiter", sw_limiter,
        [e](bool b) {
            e->get_limiter().set_enabled(b);
        },
        ParamScope::GLOBAL);

    for (auto& reg : late_params) {
        reg();
    }
    late_params.clear();
}

void MainWindow::update_meters() {
    if (engine->take_restart_request()) { // the driver's buffer or rate changed (ASIO)
        restart_audio_with_current_devices();
    }
    meter_in->set_peak(engine->take_input_peak());
    meter_out->set_peaks(engine->take_output_peak(0), engine->take_output_peak(1));
    gr_gate->set_reduction(engine->get_gate().take_gain_reduction_db());
    gr_comp->set_reduction(engine->get_comp().take_gain_reduction_db());
    tempo_bar->poll();
}

void MainWindow::update_meter_timer() {
    if (!meter_timer) {
        return;
    }
    const bool visible = isVisible() && !isMinimized();
    if (visible && !meter_timer->isActive()) {
        meter_timer->start();
    } else if (!visible) {
        meter_timer->stop();
    }
}

void MainWindow::changeEvent(QEvent* ev) {
    QMainWindow::changeEvent(ev);
    if (ev->type() == QEvent::WindowStateChange) {
        update_meter_timer();
    }
    // Theme::apply_to sets the stylesheet (the card names' size), or the system font
    // changed.
    if (ev->type() == QEvent::StyleChange || ev->type() == QEvent::FontChange) {
        fit_to_font();
    }
    // The menu bar takes the window colour while the window is inactive, like KDE's
    // Header (Fusion's stylesheet: QMenuBar[inactive]).
    if (ev->type() == QEvent::ActivationChange) {
        menuBar()->setProperty("inactive", !isActiveWindow());
        menuBar()->style()->unpolish(menuBar());
        menuBar()->style()->polish(menuBar());
    }
    // A theme change: the status bar's dots are HTML text, coloured when they were set.
    if (ev->type() == QEvent::StyleChange && lbl_midi && lbl_rig_status) {
        update_rig_status();
        show_midi_light(false);
    }
}

void MainWindow::showEvent(QShowEvent* ev) {
    QMainWindow::showEvent(ev);
    update_meter_timer();
}

void MainWindow::hideEvent(QHideEvent* ev) {
    QMainWindow::hideEvent(ev);
    update_meter_timer();
}

// "48 kHz", "44.1 kHz".
static QString format_rate(double hz) {
    const double khz = hz / 1000.0;
    return QString("%1 kHz").arg(khz, 0, 'f', std::fmod(khz, 1.0) == 0.0 ? 0 : 1);
}

void MainWindow::update_status() {
    audio_bar->update_metrics(); // PipeWire can change the quantum while running
    if (audio_ok && !engine->is_running()) {
        audio_ok = false;
        audio_bar->set_error("Disconnected");
    }

    if (const int blocks = engine->take_non_finite_blocks(); blocks > 0) {
        non_finite_total += blocks;
        set_notice("nonFinite",
                   QString("Invalid audio (NaN/inf) scrubbed %1 time(s): effects were reset")
                       .arg(non_finite_total),
                   "A sample that wasn't a number reached the output. It came from the "
                   "input, the amp model or an effect; it was replaced with silence and "
                   "every effect's state cleared so it couldn't stick in echoes and "
                   "reverb tails.");
    }

    const double model_rate = engine->get_nam().get_resampled_model_rate();
    const double device_rate = engine->sample_rate();
    if (model_rate > 0.0 && device_rate > 0.0) {
        set_notice("sampleRate",
                   QString("Model sample rate (%1) doesn't match the device (%2): resampling "
                           "uses more CPU")
                       .arg(format_rate(model_rate), format_rate(device_rate)),
                   QString("The amp model was trained at %1. Set the audio device to %1 for the "
                           "lowest CPU use and latency.")
                       .arg(format_rate(model_rate)));
    } else {
        set_notice("sampleRate", {});
    }
}

void MainWindow::set_notice(const QString& key, const QString& text, const QString& tip) {
    const auto it = std::find_if(notices.begin(), notices.end(), [&](const Notice& n) {
        return n.key == key;
    });
    const bool present = it != notices.end();
    if ((present && it->text == text && it->tip == tip) || (!present && text.isEmpty())) {
        return; // polled every 50 ms: only touch the label on a change
    }
    if (present) {
        notices.erase(it);
    }
    if (!text.isEmpty()) {
        notices.push_back({key, text, tip});
    }
    QStringList texts, tips;
    for (const Notice& n : notices) {
        texts << n.text;
        if (!n.tip.isEmpty()) {
            tips << n.tip;
        }
    }
    lbl_notice->setText(texts.join("  ·  "));
    lbl_notice->setToolTip(tips.join("\n"));
}

void MainWindow::update_tuner() {
    const float freq =
        engine->get_tuner().is_enabled() ? engine->get_tuner().get_last_pitch() : 0.0f;
    if (freq <= 0.0f) {
        tuner_display->set_reading("-", 0.0f, false);
        return;
    }

    const float ref = static_cast<float>(tuner_ref_hz);
    const int midi_note = TunerProcessor::freq_to_midi(freq, ref);
    const float cents = TunerProcessor::cents_offset(freq, ref);
    tuner_display->set_reading(QString::fromStdString(TunerProcessor::midi_to_name(midi_note)),
                               cents, true, freq);
}

void MainWindow::restore_last_files() {
    QSettings s;

    const QString nam = s.value("files/lastNAM").toString();
    if (!nam.isEmpty() && QFile::exists(nam)) {
        load_model_file(nam, /*quiet=*/true);
    }

    const QString ir = s.value("files/lastIR").toString();
    if (!ir.isEmpty() && QFile::exists(ir)) {
        load_ir_file(ir, /*quiet=*/true);
    }

    // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): slot B has no
    // controls while the Cabinet's advanced options are off, so it isn't restored.
    // const QString ir_b = s.value("files/lastIRB").toString();
    // if (!ir_b.isEmpty() && QFile::exists(ir_b)) {
    //     load_irb_file(ir_b, /*quiet=*/true);
    // }

    update_hero_cards();
}

void MainWindow::restore_connections() {
    QSettings s;
    if (!s.contains("connections/saved")) {
        // First run: wire the default system ports so a new user hears sound
        // without opening a patchbay. Failed connects (no such port) are
        // harmless no-ops, and the user's own routing is saved on exit.
        AudioEngine::PortConnections c;
        c.input_sources = {"system:capture_1"};
        c.output_l_dests = {"system:playback_1"};
        c.output_r_dests = {"system:playback_2"};
        engine->apply_connections(c);
        return;
    }

    AudioEngine::PortConnections c;
    c.input_sources = to_std_strings(s.value("connections/inputSources").toStringList());
    c.output_l_dests = to_std_strings(s.value("connections/outputLDests").toStringList());
    c.output_r_dests = to_std_strings(s.value("connections/outputRDests").toStringList());
    engine->apply_connections(c);
}

static QStringList to_string_list(const vector<string>& v) {
    QStringList l;
    l.reserve(static_cast<int>(v.size()));
    for (const auto& x : v) {
        l << QString::fromStdString(x);
    }
    return l;
}

void MainWindow::save_connections() {
    if (!engine->is_running() || !engine->supports_port_routing()) {
        return;
    }

    // A device unplugged mid-session takes its links with it; saving only the live ones
    // would launch next time without the guitar or the headphones. Saved ports that no
    // longer exist are kept, so they connect again once the device is back.
    QSettings s;
    const auto save = [&](const char* key, const vector<string>& live) {
        QStringList ports = to_string_list(live);
        for (const QString& saved : s.value(key).toStringList()) {
            if (!ports.contains(saved) && !engine->has_port(saved.toStdString())) {
                ports << saved;
            }
        }
        s.setValue(key, ports);
    };
    const IAudioBackend::PortConnections c = engine->current_connections();
    save("connections/inputSources", c.input_sources);
    save("connections/outputLDests", c.output_l_dests);
    save("connections/outputRDests", c.output_r_dests);
    s.setValue("connections/saved", true);
}

void MainWindow::update_hero_cards() {
    show_file_status(lbl_nam_status, lbl_nam_meta, engine->is_model_loaded(),
                     QString::fromStdString(engine->model_path()), "No model loaded");
    if (const std::optional<double> db = engine->get_nam().get_normalization_db()) {
        lbl_nam_meta->setToolTip(
            lbl_nam_meta->toolTip() +
            QString("\nNormalized: %1%2 dB").arg(*db >= 0.0 ? "+" : "").arg(*db, 0, 'f', 1));
    }
    show_file_status(lbl_ir_status, lbl_ir_meta, engine->is_ir_loaded(),
                     QString::fromStdString(engine->ir_path()), "No impulse response loaded");
    if (lbl_irb_status) {
        const bool b = engine->is_irb_loaded();
        const QString p = QString::fromStdString(engine->ir_path_b());
        lbl_irb_status->setText(b ? lbl_irb_status->fontMetrics().elidedText(
                                        QFileInfo(p).completeBaseName(), Qt::ElideMiddle, 300)
                                  : QString("Empty — Choose… or ‹ ›"));
        lbl_irb_status->setToolTip(b ? QDir::toNativeSeparators(p) : QString());
        lbl_irb_status->setObjectName(b ? "fileStatusOk" : "fileStatus");
        lbl_irb_status->style()->unpolish(lbl_irb_status);
        lbl_irb_status->style()->polish(lbl_irb_status);
    }
    // Every model/IR change lands here — it counts toward the preset `*`.
    if (preset_state_timer) {
        preset_state_timer->start();
    }
    update_rig_status();
}

// Fills one hero row (name, metadata) for a loaded file or its empty state.
void MainWindow::show_file_status(QLabel* name, QLabel* meta, bool loaded, const QString& path,
                                  const QString& empty_text) {
    if (!loaded) {
        name->setText(empty_text);
        name->setObjectName("fileStatus");
        name->setToolTip({});
        meta->clear();
        meta->setToolTip({});
    } else {
        // Metadata comes from the index when the file is in the library,
        // otherwise it is read now (one-off imports, dropped files).
        const LibraryEntry* e = library_index->find(path);
        const LibraryEntry fresh = e ? *e : describe_cached(path);
        // File names and metadata are untrusted: plain text, never HTML.
        name->setTextFormat(Qt::PlainText);
        meta->setTextFormat(Qt::PlainText);
        name->setText(
            name->fontMetrics().elidedText(fresh.name, Qt::ElideMiddle, HERO_NAME_MAX_WIDTH));
        name->setObjectName("fileStatusOk");
        name->setToolTip(Theme::plain_tooltip(QDir::toNativeSeparators(fresh.path)));
        meta->setText(fresh.summary);
        meta->setToolTip(Theme::plain_tooltip(fresh.details));
    }
    name->style()->unpolish(name);
    name->style()->polish(name);
}

// LibraryIndex::describe() for a file outside the library roots, parsed once per
// path and modification time instead of on every hero-row refresh (audit 2026-10-04,
// Fable item 25: a big model re-read on each preset load or A/B switch).
// A non-registry setting written as often as a control moves (the tuner reference
// field): queued for the session save's debounce instead of a file write per tick
// (audit 2026-10-04, Fable item 27).
void MainWindow::persist_setting(const QString& key, const QVariant& value) {
    pending_settings[key] = value;
    schedule_session_save();
}

LibraryEntry MainWindow::describe_cached(const QString& path) {
    const qint64 mtime = QFileInfo(path).lastModified().toMSecsSinceEpoch();
    const auto it = described.constFind(path);
    if (it != described.constEnd() && it->first == mtime) {
        return it->second;
    }
    if (described.size() > 16) {
        described.clear();
    }
    const LibraryEntry e = LibraryIndex::describe(path);
    described.insert(path, {mtime, e});
    return e;
}

void MainWindow::update_rig_status() {
    auto item = [](bool on, const QString& text) {
        return QString("<span style=\"color:%1\">●</span> %2")
            .arg((on ? Theme::status_ok() : Theme::track()).name(), text.toHtmlEscaped());
    };
    const bool model = engine->is_model_loaded();
    const bool ir = engine->is_ir_loaded();

    lbl_rig_status->setText(item(model, "Model") + "&nbsp;&nbsp;&nbsp;" + item(ir, "IR"));
    lbl_rig_status->setToolTip(
        QString("Model: %1\nIR: %2")
            .arg(model ? QFileInfo(QString::fromStdString(engine->model_path())).completeBaseName()
                       : "none",
                 ir ? QFileInfo(QString::fromStdString(engine->ir_path())).completeBaseName()
                    : "none"));
}

void MainWindow::seed_starter_presets() {
    // Once per config: copy the bundled starters into <presets>/Starter so a
    // first run isn't empty. They carry no model/IR — loading one keeps the
    // current rig. Deleting them sticks: the flag stops a re-seed.
    QSettings s;
    if (s.value("presets/starterSeeded").toBool()) {
        return;
    }
    const QString dir = LibraryRoots::default_preset_dir() + "/Starter";
    QDir().mkpath(dir);
    for (const QFileInfo& fi : QDir(":/presets").entryInfoList({"*.nampreset"}, QDir::Files)) {
        const QString dest = dir + "/" + fi.fileName();
        if (QFile::exists(dest) || !QFile::copy(fi.filePath(), dest)) {
            continue;
        }
        // Resource files copy read-only.
        QFile::setPermissions(dest, QFile::permissions(dest) | QFile::WriteOwner);
    }
    // Only once the starters are really there: a read-only or not-yet-mounted
    // presets folder gets another try next launch (audit 2026-10-04, Fable item 30).
    if (!QDir(dir).entryList({"*.nampreset"}, QDir::Files).isEmpty()) {
        s.setValue("presets/starterSeeded", true);
    }
}

QJsonObject MainWindow::current_preset_json() const {
    // The tempo only matters to a preset that syncs something to it; one that doesn't
    // leaves the tempo (and the metronome) as they are when it loads.
    const bool syncs = std::ranges::any_of(synced, [](const SyncedParam& s) {
        return s.sync->isChecked();
    });
    return PresetSerializer::to_json(params, *engine,
                                     syncs ? std::optional<double>(bpm) : std::nullopt);
}

// Atomic: the old file stays untouched unless the new one was written completely
// (QSaveFile writes a temporary and renames it over the target on commit()).
bool MainWindow::write_preset_file(const QString& path) {
    const QByteArray json = QJsonDocument(current_preset_json()).toJson();
    QSaveFile f(path);
    if (!f.open(QIODevice::WriteOnly) || f.write(json) != json.size() || !f.commit()) {
        QMessageBox::critical(this, "Preset",
                              "Cannot write preset:\n" + path + "\n\n" + f.errorString());
        return false;
    }
    return true;
}

// Save-dialog path with the .nampreset suffix; empty when cancelled.
static QString ask_preset_save_path(QWidget* parent, const QString& title, const QString& start) {
    QString path = QFileDialog::getSaveFileName(
        parent, title, start, "NAM Preset (*.nampreset);;JSON (*.json);;All Files (*)");
    if (!path.isEmpty() && QFileInfo(path).suffix().isEmpty()) {
        path += ".nampreset"; // portal dialogs don't append the filter's suffix
    }
    return path;
}

void MainWindow::on_save_preset() {
    if (preset_path.isEmpty() || !QFile::exists(preset_path)) {
        on_save_preset_as();
        return;
    }
    if (write_preset_file(preset_path)) {
        set_current_preset(preset_path);
    }
}

void MainWindow::on_save_preset_as() {
    // Default to the library's presets folder so a saved preset shows up in
    // the list right away (the folder watcher picks it up).
    QString start = preset_path;
    if (start.isEmpty()) {
        start = LibraryRoots::default_preset_dir();
        QDir().mkpath(start);
    }
    QString path = ask_preset_save_path(nullptr, "Save Preset As", start);
    if (path.isEmpty() || !write_preset_file(path)) {
        return;
    }

    path = QDir::cleanPath(path);
    QSettings().setValue("files/lastPreset", path);
    library->note_used(path);
    library->set_loaded_path(LibraryEntry::Kind::PRESET, path);
    set_current_preset(path);
}

void MainWindow::on_export_preset() {
    const QString name =
        preset_path.isEmpty() ? QString("Untitled.nampreset") : QFileInfo(preset_path).fileName();
    const QString path = ask_preset_save_path(
        nullptr, "Export Preset",
        QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation) + "/" + name);
    if (!path.isEmpty()) {
        write_preset_file(path); // a copy — the current preset stays
    }
}

void MainWindow::on_import_presets() {
    const QStringList files = QFileDialog::getOpenFileNames(
        nullptr, "Import Presets",
        QStandardPaths::writableLocation(QStandardPaths::DownloadLocation),
        "NAM Preset (*.nampreset);;JSON (*.json);;All Files (*)");
    if (files.isEmpty()) {
        return;
    }

    const QString dir = LibraryRoots::default_preset_dir();
    QDir().mkpath(dir);
    QString last;
    QStringList failed;
    for (const QString& src : files) {
        const QFileInfo fi(src);
        if (QDir::cleanPath(fi.absolutePath()) == QDir::cleanPath(dir)) {
            last = src;
            continue;
        }
        // Never overwrite: "Name.nampreset" → "Name (2).nampreset" …
        QString dest = dir + "/" + fi.fileName();
        for (int n = 2; QFile::exists(dest); ++n) {
            dest = QString("%1/%2 (%3).%4").arg(dir, fi.completeBaseName()).arg(n).arg(fi.suffix());
        }
        if (QFile::copy(src, dest)) {
            last = dest;
        } else {
            failed << src;
        }
    }
    if (!failed.isEmpty()) {
        QMessageBox::warning(this, "Import Presets", "Could not copy:\n" + failed.join('\n'));
    }
    if (!last.isEmpty()) {
        load_preset_file(last);
    }
}

void MainWindow::on_delete_preset() {
    if (preset_path.isEmpty() || !QFile::exists(preset_path)) {
        return;
    }
    const QString name = QFileInfo(preset_path).completeBaseName();
    if (QMessageBox::question(this, "Delete Preset",
                              "Move the preset \"" + name +
                                  "\" to the trash?\n"
                                  "The current sound is kept as an untitled state.") !=
        QMessageBox::Yes) {
        return;
    }
    if (!QFile::moveToTrash(preset_path) && !QFile::remove(preset_path)) {
        QMessageBox::critical(this, "Delete Preset", "Cannot delete:\n" + preset_path);
        return;
    }
    library->set_loaded_path(LibraryEntry::Kind::PRESET, {});
    set_current_preset({});
}

void MainWindow::on_locate_preset() {
    const QString dir = preset_path.isEmpty() ? LibraryRoots::default_preset_dir()
                                              : QFileInfo(preset_path).absolutePath();
    QDir().mkpath(dir);
    QDesktopServices::openUrl(QUrl::fromLocalFile(dir));
}

void MainWindow::set_current_preset(const QString& path) {
    preset_path = path;
    preset_baseline = current_preset_json();
    ab[0] = ab[1] = QJsonObject();
    ab_active = 0;
    preset_bar->set_ab_state(0);
    update_preset_state();
    schedule_session_save();
}

// Preset state equality with a tolerance on numbers: a knob's dial
// quantizes values (and tapers/resolutions change between versions), so a
// value can come back a hair off what the file says without anyone
// touching it. 1e-3 relative is far below anything audible or displayed.
static bool same_state(const QJsonValue& a, const QJsonValue& b) {
    if (a.isDouble() && b.isDouble()) {
        const double x = a.toDouble(), y = b.toDouble();
        return std::abs(x - y) <= 1e-3 * std::max({1.0, std::abs(x), std::abs(y)});
    }
    if (a.isObject() && b.isObject()) {
        const QJsonObject oa = a.toObject(), ob = b.toObject();
        if (oa.size() != ob.size()) {
            return false;
        }
        for (auto it = oa.begin(); it != oa.end(); ++it) {
            if (!ob.contains(it.key()) || !same_state(it.value(), ob.value(it.key()))) {
                return false;
            }
        }
        return true;
    }
    if (a.isArray() && b.isArray()) {
        const QJsonArray xa = a.toArray(), xb = b.toArray();
        if (xa.size() != xb.size()) {
            return false;
        }
        for (int i = 0; i < xa.size(); ++i) {
            if (!same_state(xa[i], xb[i])) {
                return false;
            }
        }
        return true;
    }
    return a == b;
}

void MainWindow::update_preset_state() {
    const bool modified =
        !preset_path.isEmpty() && !same_state(current_preset_json(), preset_baseline);
    if (preset_path == shown_preset_path && modified == shown_preset_modified) {
        return; // the bar repolishes and stats the quick slots on every call
    }
    shown_preset_path = preset_path;
    shown_preset_modified = modified;
    preset_bar->set_preset(preset_path, modified);
    setWindowTitle(preset_path.isEmpty()
                       ? QString("NAM-X")
                       : QString("%1%2 — NAM-X")
                             .arg(QFileInfo(preset_path).completeBaseName(), modified ? "*" : ""));
}

// `base` plus whatever `live` has that `base` lacks (recursively), so keys added
// since a baseline was saved don't count as edits.
static QJsonObject merge_new_keys(QJsonObject base, const QJsonObject& live) {
    for (auto it = live.begin(); it != live.end(); ++it) {
        if (!base.contains(it.key())) {
            base.insert(it.key(), it.value());
        } else if (it.key() == "effectOrder" && it.value().isArray()) {
            // Effects added since (new IDs) sit in the live order at
            // their default slots: if the live order is the saved one
            // plus new IDs, adopt it.
            const QJsonArray saved = base.value(it.key()).toArray();
            QJsonArray known;
            for (const auto& id : it.value().toArray()) {
                if (saved.contains(id)) {
                    known.append(id);
                }
            }
            if (known == saved) {
                base.insert(it.key(), it.value());
            }
        } else if (it.value().isObject() && base.value(it.key()).isObject()) {
            base.insert(it.key(),
                        merge_new_keys(base.value(it.key()).toObject(), it.value().toObject()));
        }
    }
    return base;
}

void MainWindow::restore_preset_state() {
    QSettings s;
    const QString path = s.value("session/presetPath").toString();
    if (path.isEmpty() || !QFile::exists(path)) {
        update_preset_state();
        return;
    }
    preset_path = path;
    // A baseline saved by an older version lacks parameters added since;
    // those take the live (= restored) values, so an upgrade alone never
    // marks the preset modified.
    QJsonObject saved_baseline = PresetSerializer::upgrade(
        QJsonDocument::fromJson(s.value("session/presetBaseline").toString().toUtf8()).object());
    // Baselines saved before Input/Output and the limiter became global still hold them.
    for (const auto& p : params) {
        if (p.scope != ParamScope::GLOBAL) {
            continue;
        }
        if (p.group.isEmpty()) {
            saved_baseline.remove(p.key);
        } else {
            QJsonObject group = saved_baseline[p.group].toObject();
            group.remove(p.key);
            saved_baseline[p.group] = group;
        }
    }
    preset_baseline = merge_new_keys(saved_baseline, current_preset_json());
    library->set_loaded_path(LibraryEntry::Kind::PRESET, path);
    update_preset_state();
}

void MainWindow::step_preset(int step) {
    const QString next = library->neighbour(LibraryEntry::Kind::PRESET, preset_path, step);
    if (!next.isEmpty() && next != preset_path) {
        load_preset_file(next);
    }
}

void MainWindow::switch_ab(int side) {
    if (side == ab_active) {
        return;
    }
    // The side being left keeps the live state; the other side starts as a
    // copy of it the first time it is visited.
    const QJsonObject live = current_preset_json();
    ab[ab_active] = live;
    ab_active = side;
    if (ab[side].isEmpty()) {
        ab[side] = live;
    } else {
        // A snapshot restores exactly, an absent model or cabinet included — unlike
        // a preset file, where an empty path keeps what is loaded (audit 2026-10-04
        // item 06). A file that went missing meanwhile keeps the current one.
        const PresetSerializer::Applied applied = apply_preset_params(ab[side]);
        if (applied.nam_path.isEmpty()) {
            if (engine->is_model_loaded()) {
                on_unload_nam();
            }
        } else if (QFile::exists(applied.nam_path)) {
            load_model_file(applied.nam_path, true);
        }
        if (applied.ir_path.isEmpty()) {
            if (engine->is_ir_loaded()) {
                on_unload_ir();
            }
        } else if (QFile::exists(applied.ir_path)) {
            load_ir_file(applied.ir_path, true);
        }
    }
    preset_bar->set_ab_state(side);
    schedule_session_save();
}

void MainWindow::copy_ab() {
    ab[1 - ab_active] = current_preset_json();
}

void MainWindow::on_reset_all() {
    if (QMessageBox::question(this, "Reset All",
                              "Reset all effects, gains, the chain order, the tempo and "
                              "metronome, and the tuner reference to their defaults?\n"
                              "The loaded model and IR are kept.") != QMessageBox::Yes) {
        return;
    }

    // Registry defaults through the widgets — the engine follows via the
    // registry connections, exactly like a preset load.
    for (const auto& p : params) {
        if (p.knob) {
            p.knob->set_value(p.knob_default);
        } else {
            p.toggle->setChecked(p.toggle_default);
        }
    }

    QStringList order;
    for (const auto& id : engine->default_chain_ids()) {
        order << QString::fromStdString(id);
    }
    apply_chain_order(order);
    // Not in presets, but "all" means all (user, 2026-10-04: a 7/8 left behind).
    tempo_bar->reset_to_defaults();
    tuner_reference_box->set_value(440); // its handler → set_tuner_reference
    schedule_session_save();
}

void MainWindow::on_load_preset() {
    QString start = QSettings().value("files/lastPreset").toString();
    if (start.isEmpty()) {
        start = LibraryRoots::default_preset_dir();
    }
    const QString path = QFileDialog::getOpenFileName(
        nullptr, "Load Preset", start, "NAM Preset (*.nampreset);;JSON (*.json);;All Files (*)");
    if (!path.isEmpty()) {
        load_preset_file(path);
    }
}

bool MainWindow::load_preset_file(const QString& path_in) {
    // Persist CLI paths independently of the working directory on the next launch.
    const QString path = QDir::cleanPath(QFileInfo(path_in).absoluteFilePath());
    QFile f(path);
    if (!f.open(QIODevice::ReadOnly)) {
        QMessageBox::critical(this, "Preset", "Cannot read preset:\n" + path);
        return false;
    }
    // A preset is a few KB; whatever is bigger than this isn't one (audit 2026-10-04
    // item 09 — the parse costs several times the file).
    constexpr qint64 MAX_PRESET_BYTES = 4 * 1024 * 1024;
    if (f.size() > MAX_PRESET_BYTES) {
        QMessageBox::critical(this, "Preset",
                              QString("Invalid preset:\n%1\n\nlarger than %2 MB")
                                  .arg(path)
                                  .arg(MAX_PRESET_BYTES / (1024 * 1024)));
        return false;
    }
    QJsonParseError err;
    QJsonDocument doc = QJsonDocument::fromJson(f.readAll(), &err);
    if (!doc.isObject()) {
        QMessageBox::critical(
            this, "Preset",
            "Invalid preset:\n" + path + "\n\n" +
                (doc.isNull() ? err.errorString() : QStringLiteral("not a JSON object")));
        return false;
    }
    // Checked before anything changes: a rejected file leaves the current sound,
    // the recents and the last-preset setting as they were.
    if (const expected<void, QString> valid = PresetSerializer::validate(doc.object(), params);
        !valid) {
        QMessageBox::critical(this, "Preset",
                              "This preset can't be loaded:\n" + path + "\n\n" + valid.error());
        return false;
    }
    QSettings settings;
    settings.setValue("files/lastPreset", path);
    library->note_used(path);
    library->set_loaded_path(LibraryEntry::Kind::PRESET, path);

    const PresetSerializer::Applied applied = apply_preset_params(doc.object());

    // v2 presets embed the model/IR paths. Only a non-empty path acts — a
    // preset saved without a model must not unload the current one — and when
    // the referenced file is missing or fails to load, the current one stays.
    // (Presets saved with the TONE3000 integration also carry a "tone3000" object;
    // it is ignored.)
    QStringList failed;
    if (!applied.nam_path.isEmpty() &&
        !try_load_referenced_file(applied.nam_path, LibraryEntry::Kind::MODEL)) {
        failed << applied.nam_path;
    }
    if (!applied.ir_path.isEmpty() &&
        !try_load_referenced_file(applied.ir_path, LibraryEntry::Kind::IR)) {
        failed << applied.ir_path;
    }
    // GUIDELINE EXCEPTION (commented-out code, user's call 2026-10-01): slot B has no
    // controls while the Cabinet's advanced options are off, so presets don't load it.
    // // Slot B: presets made before the dual cab don't mention it (left alone);
    // // newer ones say exactly what slot B holds, empty included.
    // if (applied.has_ir_path_b) {
    //     if (applied.ir_path_b.isEmpty()) {
    //         engine->unload_irb();
    //         QSettings().remove("files/lastIRB");
    //     } else if (!(QFile::exists(applied.ir_path_b) && load_irb_file(applied.ir_path_b, true))) {
    //         failed << applied.ir_path_b;
    //     }
    // }

    update_hero_cards();
    set_current_preset(path);
    if (!failed.isEmpty()) {
        QMessageBox::warning(this, "Preset",
                             "The preset references files that could not be loaded "
                             "(the current model/IR was kept):\n" +
                                 failed.join('\n'));
    }
    return failed.isEmpty();
}

PresetSerializer::Applied MainWindow::apply_preset_params(const QJsonObject& obj) {
    // Widgets first (engine follows via the registry connections), then the
    // chain order (engine-side sanitizer handles unknown/missing IDs).
    // A preset without an order (v1 files) gets the default one, like a missing
    // group gets its defaults — not whatever the previous preset left (audit
    // 2026-10-04 item 07); the sanitizer fills an empty list with every effect.
    const PresetSerializer::Applied applied = PresetSerializer::apply(obj, params);
    apply_chain_order(applied.effect_order);
    if (applied.tempo) {
        tempo_bar->set_bpm(*applied.tempo); // → set_tempo, which re-pushes the synced times
    }
    return applied;
}

void MainWindow::offer_desktop_integration() {
    if (!appimage::is_running_as_appimage()) {
        return;
    }
    appimage::refresh_launcher_path(); // the file moved or was updated since
    QSettings settings;
    if (settings.value("appimage/offerAnswered").toBool() || appimage::is_integrated_by_anyone()) {
        return;
    }
    QMessageBox box(QMessageBox::Question, "Applications Menu",
                    "Add NAM-X to your applications menu?", QMessageBox::NoButton, this);
    box.setInformativeText("It will start from the menu and open .nam and .nampreset files. "
                           "Settings → Remove from Applications Menu undoes it.");
    QPushButton* add = box.addButton("Add to Menu", QMessageBox::AcceptRole);
    box.addButton("Not Now", QMessageBox::RejectRole);
    box.exec();
    settings.setValue("appimage/offerAnswered", true);
    if (box.clickedButton() == add) {
        if (expected<void, QString> done = appimage::add_to_menu(); !done) {
            QMessageBox::warning(this, "Applications Menu", done.error());
        }
    }
}

QStringList MainWindow::controls_missing_from_presets() const {
    QSet<const QWidget*> saved;
    for (const auto& p : params) {
        saved.insert(p.knob ? static_cast<const QWidget*>(p.knob) : p.toggle);
    }
    // The tempo bar (BPM, metronome) is a machine setting, not part of a sound.
    auto missing = [&](const QWidget* w) {
        return !saved.contains(w) && !tempo_bar->isAncestorOf(w);
    };
    auto card_of = [](const QWidget* w) {
        for (; w; w = w->parentWidget()) {
            if (w->property("displayName").isValid()) {
                return w->property("displayName").toString();
            }
        }
        return QString("(no card)");
    };
    QStringList out;
    for (const KnobWidget* k : findChildren<KnobWidget*>()) {
        if (missing(k)) {
            out << card_of(k) + ": knob " + k->get_label();
        }
    }
    for (const ToggleSwitch* t : findChildren<ToggleSwitch*>()) {
        if (missing(t)) {
            out << card_of(t) + ": switch \"" + t->toolTip() + "\"";
        }
    }
    return out;
}

// A model/IR path a preset references: loaded if the file is there.
bool MainWindow::try_load_referenced_file(const QString& path, LibraryEntry::Kind kind) {
    if (path.isEmpty() || !QFile::exists(path)) {
        return false;
    }
    return kind == LibraryEntry::Kind::MODEL ? load_model_file(path, true)
                                             : load_ir_file(path, true);
}

// Status bar MIDI light: lit briefly on activity, grey without MIDI.
void MainWindow::show_midi_light(bool lit) {
    const QColor c = !midi_ok ? Theme::track() : lit ? Theme::status_warn() : Theme::status_ok();
    lbl_midi->setText(QString("<span style=\"color:%1\">●</span> MIDI").arg(c.name()));
}

void MainWindow::on_midi_activity(const QString& what) {
    show_midi_light(true);
    midi_blink->start();
    lbl_midi->setToolTip("Last MIDI message: " + what);
}

} // namespace namx
