#pragma once

#include <array>
#include <optional>

#include <QJsonObject>
#include <QString>
#include <QStringList>

#include "Common.h"
#include "ParamRegistry.h"

namespace namx
{

class AudioEngine;

// Preset schema v2 (.nampreset JSON) — the one place that maps the
// parameter registry + engine state to and from JSON. v1 files (no
// "version" key) load through the same path. Any absent key — or whole group,
// e.g. an effect newer than the file — falls back to the registered default.
// GLOBAL parameters are neither written nor applied (files from before 2026-10-24
// still carry inputGain, outputGain and limiter; they're ignored).
namespace PresetSerializer
{

// `tempo` (BPM) is saved only when given: the caller passes it while a Sync switch is
// on, so the synced times sound the same when the preset comes back.
QJsonObject to_json(const ParamRegistry& params, AudioEngine& engine,
                    std::optional<double> tempo = {});

// Everything apply() cannot do itself — the caller owns chain rebuild and
// model/IR loading (dialogs, buttons, session keys).
struct Applied
{
    QStringList effect_order; // empty = key absent from the file
    QString nam_path; // empty = absent or saved with no model
    QString ir_path;
    bool has_ir_path_b = false; // presets before the dual cab leave slot B alone
    QString ir_path_b; // "" with hasIrPathB = slot B empty in the preset
    std::optional<double> tempo; // absent = the preset leaves the tempo as it is
};

// Newest schema this build reads and writes.
// 3 (2026-11-09): the Tremolo's Depth and Wave are plain curves over the TR-2's range; until
// then they were positions on its knobs (`upgrade` converts).
// 10 (2026-11-21): the Flanger and the Phaser have an Amount knob (key `mix`, 100 % = the
// pedal alone); a `mix` an older file carries there is the removed classic effects'
// (`upgrade` drops it).
inline constexpr int VERSION = 10;

// Checks that `obj` is a preset this build can apply, before anything changes:
// a supported `version` (absent = v1), at least one known setting, and the right
// JSON type for every known key (groups are objects, knobs numbers, switches
// booleans, paths strings, effectOrder a list of strings, tempo a number). Unknown keys are allowed.
// The error says what's wrong, for the user.
expected<void, QString> validate(const QJsonObject& obj, const ParamRegistry& params);

// Rewrites keys older builds saved into today's (also for session state, which uses the
// same keys): the Delay's `rightRatio` (R Time as a % of Time, until 2026-10-12) becomes
// `rightTime` in ms and `rightSyncNote` (the note nearest that share of the Time note); the
// Reverb's own Plate, Hall and Room (`type` 0–2, until 2026-11-03) become the RV-6's; the
// Equalizer's sliders on the GE-7's printed scale (until 2026-11-09) become dB;
// before version 3, the Tremolo's Depth and Wave (positions on the TR-2's knobs) become today's.
QJsonObject upgrade(QJsonObject obj);

// The Equalizer's sliders as saved until 2026-11-09 (the GE-7's printed scale), in slider
// order, and the key each one has now (dB): `upgrade` converts them.
inline constexpr std::array<const char*, 8> EQ_PRINTED_KEYS{
    "ge7Hz100",  "ge7Hz200",  "ge7Hz400",  "ge7Hz800",
    "ge7Hz1600", "ge7Hz3200", "ge7Hz6400", "ge7Level",
};
QString eq_slider_key(size_t slider);

// Applies all registry parameters to their widgets (the engine follows via
// the registry's signal connections) and returns the rest. Call validate() first.
Applied apply(const QJsonObject& obj, const ParamRegistry& params);

} // namespace PresetSerializer

} // namespace namx
