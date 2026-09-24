#!/usr/bin/env bash
# Single-instance launcher for the Quickshell (illogical-impulse) settings window.
# If the settings window already exists, focus it instead of spawning a duplicate.
# Fixes: repeated clicks spawning multiple `qs -p settings.qml` processes.

SETTINGS_QML="${1:-$HOME/.config/quickshell/ii/settings.qml}"
WIN_TITLE="illogical-impulse Settings"

# Serialize concurrent clicks so a fast double-click can't race two launches.
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/qs-settings-launch.lock"
flock -w 3 9

# Already have a settings window mapped? Just focus it (switches to its workspace).
if command -v hyprctl >/dev/null 2>&1 &&
   hyprctl clients -j 2>/dev/null | grep -q "$WIN_TITLE"; then
    hyprctl dispatch "hl.dsp.focus({ window = \"title:^${WIN_TITLE}$\" })" >/dev/null 2>&1
    exit 0
fi

# Process running but window not mapped yet (e.g. still starting): don't stack another.
# Match the actual `qs -p .../settings.qml` invocation, not just any settings.qml mention.
if pgrep -f "qs -p .*settings\.qml" >/dev/null 2>&1; then
    exit 0
fi

flock -u 9
exec qs -p "$SETTINGS_QML"
