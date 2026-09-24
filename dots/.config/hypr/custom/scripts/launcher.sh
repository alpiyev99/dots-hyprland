#!/usr/bin/env bash
# Lightweight app launcher (fuzzel) — replaces quickshell's search overview,
# which lags under load and mis-renders with the headless Moonlight output on
# NVIDIA. fuzzel opens on the focused output (the monitor under the mouse with
# follow_mouse), so it appears where you're looking. Toggles closed if open.
pkill -x fuzzel >/dev/null 2>&1 && exit 0
exec fuzzel
