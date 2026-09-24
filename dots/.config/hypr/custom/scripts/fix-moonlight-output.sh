#!/usr/bin/env bash
# Manual recovery hotkey. Restarting QuickShell is now enough: the service
# drop-in removes the ghost Moonlight output before start (clean NVIDIA EGL
# allocation) and recreates it once QuickShell is ready.
systemctl --user restart quickshell.service >/dev/null 2>&1 || true
