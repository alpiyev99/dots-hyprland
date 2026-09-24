#!/usr/bin/env bash
set -euo pipefail

ACTION="${1:-switch}"
VALUE="${2:-}"

[[ "$ACTION" == "switch" || "$ACTION" == "move" ]] || exit 1

prompt_value() {
  local prompt="$1"
  if command -v rofi >/dev/null 2>&1; then
    rofi -dmenu -p "$prompt" -mesg "Enter workspace 1..200" -theme-str 'entry { placeholder: "e.g. 42"; } listview { lines: 0; }'
    return
  fi

  if command -v zenity >/dev/null 2>&1; then
    zenity --entry --title="Hyprland workspace" --text="$prompt (1..200)"
    return
  fi

  printf 'No prompt tool found\n' >&2
  return 1
}

if [[ -z "$VALUE" ]]; then
  VALUE="$(prompt_value "Workspace number")" || exit 0
fi

VALUE="$(printf '%s' "$VALUE" | tr -d '[:space:]')"
[[ "$VALUE" =~ ^[0-9]+$ ]] || exit 0
(( VALUE >= 1 && VALUE <= 200 )) || exit 0

hyprctl dispatch "hl.plugin.hyprwssync.${ACTION}(\"num ${VALUE}\") and hl.dsp.no_op()" >/dev/null
