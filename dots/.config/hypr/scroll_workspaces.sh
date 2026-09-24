#!/usr/bin/env bash

# Ускоренная прокрутка рабочих столов:
# медленный скролл  → ±1,
# быстрый подряд в ту же сторону → ±2…3.

STATE_FILE="${XDG_RUNTIME_DIR:-/tmp}/hypr_scroll_ws_state"
dir="$1" # next | prev

case "$dir" in
  next|prev) ;;
  *) exit 0 ;;
esac

now_ms=$(date +%s%3N 2>/dev/null || date +%s000)

last_ts=0
last_dir=""
if [[ -f "$STATE_FILE" ]]; then
  read -r last_ts last_dir < "$STATE_FILE" 2>/dev/null || true
fi

delta=$(( now_ms - last_ts ))
step=1

if [[ "$last_dir" == "$dir" && $delta -lt 250 ]]; then
  step=3
elif [[ "$last_dir" == "$dir" && $delta -lt 600 ]]; then
  step=2
fi

echo "$now_ms $dir" > "$STATE_FILE"

if [[ "$dir" == "next" ]]; then
  delta="${step}"
else
  delta="-$step"
fi

hyprctl dispatch hyprwssync:switch "rel ${delta}" >/dev/null
