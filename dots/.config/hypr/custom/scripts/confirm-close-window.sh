#!/usr/bin/env bash
# Закрыть окно после подтверждения. Вызывается из custom/keybinds.lua (Super+Q)
# для приложений, которые сами не спрашивают при закрытии окна (Zed: confirm_quit
# срабатывает только на Ctrl+Q).
# Аргумент: адрес окна (0x...), как его отдаёт hl.get_active_window().address.
#
# Вопрос задаётся через rofi, а не zenity: GTK4-диалог появляется ~950 мс, rofi ~70 мс.
# Тема — отрендеренная из палитры обоев тема менеджера буфера обмена
# (quickshell/ii/scripts/clipboard/cliphist-rofi.sh), без неё — тема rofi по умолчанию.
set -euo pipefail

addr="$1"
title=$(hyprctl clients -j | jq -r --arg a "$addr" '.[] | select(.address == $a) | .title')
[ -n "$title" ] || exit 0

# -mesg разбирается как Pango-разметка
title=${title//&/&amp;}
title=${title//</&lt;}
title=${title//>/&gt;}

theme_args=()
theme="${XDG_STATE_HOME:-$HOME/.local/state}/quickshell/user/generated/rofi/clipboard.rasi"
[ -s "$theme" ] && theme_args=(-theme "$theme")

font=$(jq -r '.appearance.fonts.monospace // empty' \
    "${XDG_CONFIG_HOME:-$HOME/.config}/illogical-impulse/config.json" 2>/dev/null || true)

choice=$(printf 'Закрыть\nОтмена\n' | rofi -dmenu \
    "${theme_args[@]}" \
    -theme-str "* { font: \"${font:-JetBrains Mono NF} 11\"; }" \
    -theme-str 'window { width: 28em; }' \
    -theme-str 'mainbox { children: [ "message", "listview" ]; }' \
    -theme-str 'listview { lines: 2; scrollbar: false; }' \
    -mesg "Закрыть окно «${title}»?" \
    -no-custom -format i -selected-row 0 -monitor -1) || exit 0

[ "$choice" = 0 ] || exit 0
hyprctl dispatch "hl.dsp.window.close({ window = \"address:${addr}\" })" >/dev/null
