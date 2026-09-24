#!/usr/bin/env bash

# Helper to keep keyboard layout sane around lock/unlock
# Works with per_window_layout.sh state to avoid breaking per-window switching

STATE_DIR="$HOME/.local/share"
STATE_FILE="$STATE_DIR/hypr_per_window_layouts"
LAST_WINDOW_FILE="$STATE_DIR/hypr_last_active_window"
LAYOUT_FILE="$STATE_DIR/hypr_layout_before_lock"
LOCK_FLAG="$STATE_DIR/hypr_layout_lock_active"

mkdir -p "$STATE_DIR"

# Return active layout index for main keyboard (0, 1, ...)
get_current_layout() {
  hyprctl -j devices 2>/dev/null \
    | jq '.keyboards[] | select(.main == true) | .active_layout_index' 2>/dev/null \
    | head -n1
}

# Return active window address (or empty)
get_active_address() {
  hyprctl -j activewindow 2>/dev/null | jq -r '.address // empty' 2>/dev/null
}

# Persist layout for a window into the per-window state file
persist_window_layout() {
  local addr="$1" layout="$2"
  [[ -z "$addr" || "$addr" == "0x0" || -z "$layout" ]] && return

  local tmp="$STATE_FILE.tmp"
  grep -v "^$addr " "$STATE_FILE" 2>/dev/null > "$tmp" || true
  printf "%s %s\n" "$addr" "$layout" >> "$tmp"
  mv "$tmp" "$STATE_FILE"
}

case "$1" in
  lock-start)
    current=$(get_current_layout)
    [[ -n "$current" ]] && printf "%s\n" "$current" > "$LAYOUT_FILE"

    addr=$(get_active_address)
    if [[ -n "$addr" && "$addr" != "0x0" && -n "$current" ]]; then
      persist_window_layout "$addr" "$current"
      printf "%s\n" "$addr" > "$LAST_WINDOW_FILE"
    fi

    touch "$LOCK_FLAG"
    hyprctl switchxkblayout all 0 >/dev/null 2>&1 || true
    ;;

  unlock-restore)
    layout=$(cat "$LAYOUT_FILE" 2>/dev/null)
    [[ -z "$layout" ]] && layout=0

    hyprctl switchxkblayout all "$layout" >/dev/null 2>&1 || true
    rm -f "$LOCK_FLAG"
    ;;

  *)
    echo "Usage: $0 lock-start|unlock-restore"
    exit 1
    ;;
esac
