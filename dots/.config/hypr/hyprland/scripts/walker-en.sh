#!/usr/bin/env bash
# Open walker with forced English layout, restore previous layout when closed.
set -e

device=$(hyprctl devices -j | jq -r '.keyboards[] | select(.main==true) | .name')
prev=$(hyprctl devices -j | jq -r --arg d "$device" '.keyboards[] | select(.name==$d) | .active_keymap')

hyprctl switchxkblayout "$device" 0 >/dev/null

walker

(
    while hyprctl layers -j 2>/dev/null | grep -q '"namespace": "walker"'; do
        sleep 0.2
    done
    case "$prev" in
        "English (US)") hyprctl switchxkblayout "$device" 0 ;;
        "Russian")      hyprctl switchxkblayout "$device" 1 ;;
    esac >/dev/null
) &
disown
