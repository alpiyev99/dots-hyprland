#!/usr/bin/env bash
# Create the persistent Moonlight virtual output, but ONLY after QuickShell's
# windows are confirmed alive. QuickShell starting mid-monitor-reflow gets NaN
# sizes and its panel windows are never created at all. That end state is
# caught here and healed with one automatic quickshell restart (flag-guarded
# against loops). The overview is no longer always-mapped (it only exists while
# the search is open), so the bar layer is the liveness probe.
export HYPRLAND_INSTANCE_SIGNATURE="${HYPRLAND_INSTANCE_SIGNATURE:-$(ls -t /run/user/$(id -u)/hypr/ 2>/dev/null | head -1)}"

# Already there (e.g. ExecStartPre skipped removal during an active stream) -> nothing to do.
if hyprctl monitors 2>/dev/null | grep -q "^Monitor moonlight "; then
  exit 0
fi

shell_alive() {
  hyprctl layers 2>/dev/null | grep -q "quickshell:bar"
}

# Restart quickshell at most once per 2 minutes; a persistent failure degrades
# gracefully (returns and lets the caller continue) instead of restart-looping.
self_heal() {
  FLAG="/tmp/qs-overview-selfheal-$(id -u)"
  last=$(stat -c %Y "$FLAG" 2>/dev/null || echo 0)
  if [ $(( $(date +%s) - last )) -gt 120 ]; then
    touch "$FLAG"
    systemctl --user restart quickshell --no-block
    exit 0
  fi
}

# 1) Wait for QuickShell IPC (up to 30s).
for _ in $(seq 1 60); do
  qs -c ii ipc show >/dev/null 2>&1 && break
  sleep 0.5
done

# 2) Wait for the bar layer = QML windows are being created (up to 30s).
ok=0
for _ in $(seq 1 60); do
  shell_alive && { ok=1; break; }
  sleep 0.5
done
# Layer never appeared -> NaN-monitor startup race, windows were never created.
# Restart quickshell once instead of shipping a dead shell.
[ "$ok" = 1 ] || self_heal

hyprctl output create headless moonlight >/dev/null 2>&1 || true
# Position comes from monitors.lua (nwg-displays output) so this script can
# never drift from the canonical layout again. Fallback: below DP-1.
MOON_RULE=$(/home/next/.config/hypr/custom/scripts/monitor-lua-rule.sh moonlight 2>/dev/null || true)
if [ -z "$MOON_RULE" ]; then
  MOON_RULE="hl.monitor({ output = \"moonlight\", mode = \"1920x1200@120\", position = \"1585x1440\", scale = 1 })"
fi
hyprctl eval "$MOON_RULE" >/dev/null 2>&1 || true

# 3) Adding the output must not take the shell down; verify once more and
#    self-heal if it died.
sleep 2
shell_alive || self_heal
exit 0
