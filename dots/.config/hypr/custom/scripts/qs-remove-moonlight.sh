#!/usr/bin/env bash
# quickshell.service ExecStartPre: drop the headless "moonlight" output before
# QuickShell starts (clean NVIDIA EGL alloc for the overview). MUST NOT hang -
# every GPU query is wrapped in `timeout` so start-pre can never stall.
#
# Safety: if a Moonlight client is (or might be) streaming, keep the output so
# the session is not disrupted; only remove it when we are SURE nothing streams.
export HYPRLAND_INSTANCE_SIGNATURE="${HYPRLAND_INSTANCE_SIGNATURE:-$(ls -t /run/user/$(id -u)/hypr/ 2>/dev/null | head -1)}"

SUN_PID=$(pgrep -x sunshine | head -1)
if [ -n "$SUN_PID" ]; then
  sess=$(timeout 2 nvidia-smi encodersessions 2>/dev/null | awk '{print $3}')
  # empty => query timed out/failed (be conservative); match => actively streaming
  if [ -z "$sess" ] || grep -qx "$SUN_PID" <<<"$sess"; then
    exit 0
  fi
fi

timeout 3 hyprctl output remove "${MOONLIGHT_OUTPUT:-moonlight}" >/dev/null 2>&1 || true

# Wait until Hyprland's monitor state settles after the removal. QuickShell
# starting mid-reflow reads NaN monitor sizes and the overview window is never
# created (Super+Space dead until a qs restart). Bounded to ~5.5s total.
for _ in $(seq 1 20); do
  mons=$(timeout 2 hyprctl monitors -j 2>/dev/null) || { sleep 0.25; continue; }
  if jq -e 'length > 0 and all(.[]; .name != "moonlight" and .width > 0 and .height > 0)' <<<"$mons" >/dev/null 2>&1; then
    sleep 0.5
    exit 0
  fi
  sleep 0.25
done
exit 0
