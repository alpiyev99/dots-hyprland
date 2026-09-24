#!/usr/bin/env bash
# Переключение раскладки на всех клавиатурах сразу, по абсолютному индексу.
#
# `hyprctl switchxkblayout all next` сдвигает КАЖДОЕ устройство от его собственного
# индекса. Стоит одному устройству отстать (виртуальные ydotoold / rustdesk /
# input-remapper появляются в группе 0; xkb-опция grp:rctrl_toggle переключает только
# то устройство, на котором нажали) — и клавиатуры навсегда расходятся по группам,
# а индикатор в баре показывает раскладку чужого устройства.
#
# Здесь индекс считается от активной клавиатуры (main — та, на которой печатают)
# и применяется ко всем устройствам абсолютным значением, так что любой разъезд
# лечится первым же переключением.

set -euo pipefail

read -r index count <<<"$(
    hyprctl -j devices | jq -r '
        .keyboards // []
        | if length == 0 then "0 1"
          else
            (map(select(.main == true)) + .)[0]
            | "\(.active_layout_index // 0) \((.layout // "" | split(",") | length))"
          end
    '
)"

[[ "$index" =~ ^[0-9]+$ ]] || index=0
[[ "$count" =~ ^[0-9]+$ ]] && ((count > 0)) || count=1

hyprctl switchxkblayout all $(((index + 1) % count)) >/dev/null
