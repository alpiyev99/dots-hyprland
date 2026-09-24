#!/usr/bin/env bash
set -euo pipefail

window=$(hyprctl activewindow -j)
address=$(jq -r '.address' <<<"$window")
monitor=$(jq -r '.monitor' <<<"$window")
workspace=$(jq -r '.workspace.name' <<<"$window")

if [[ -z "$address" || "$address" == "null" ]]; then
    exit 0
fi

if [[ "$workspace" == "special:assistant" ]]; then
    target=$(hyprctl monitors -j | jq -r --argjson monitor "$monitor" '.[] | select(.id == $monitor) | .activeWorkspace.id')
    hyprctl dispatch "hl.dsp.window.move({ workspace = ${target}, window = \"address:${address}\" })"
    hyprctl dispatch "hl.dsp.workspace.toggle_special(\"assistant\")"
else
    hyprctl dispatch "hl.dsp.window.move({ workspace = \"special:assistant\", window = \"address:${address}\" })"
fi
