#!/usr/bin/env bash
# grim + slurp + satty wrapper
# usage: screenshot.sh {area|full|window}
set -euo pipefail

mode="${1:-area}"
shotdir="$(xdg-user-dir PICTURES)/Screenshots"
mkdir -p "$shotdir"
outfile="$shotdir/Screenshot_$(date '+%Y-%m-%d_%H.%M.%S').png"

freeze_pid=""
invisible_saved=""
frozen_img="$(mktemp -t screenshot-frozen-XXXXXX.png)"

cleanup() {
    [[ -n "$freeze_pid" ]] && kill "$freeze_pid" 2>/dev/null || true
    rm -f "$frozen_img"
    # вернуть курсор в видимое состояние при любом исходе, включая Esc
    [[ -n "$invisible_saved" ]] &&
        hyprctl eval "hl.config({ cursor = { invisible = $([ "${invisible_saved:-0}" = 1 ] && echo true || echo false) } })" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Курсор попадает в снимок только на выходах без аппаратного курсорного слоя
# (виртуальный monitor для стрима). Там Hyprland рисует его прямо в кадр, и
# его подхватывают и hyprpicker, и grim. Уводить курсор в сторону бесполезно:
# Moonlight непрерывно шлёт абсолютные координаты и возвращает его обратно.
# Работает только штатное cursor:invisible.
cursor_hide() {
    [[ -z "$invisible_saved" ]] &&
        invisible_saved=$(hyprctl getoption -j cursor:invisible 2>/dev/null | jq -r '.int // 0')
    hyprctl eval "hl.config({ cursor = { invisible = true } })" >/dev/null 2>&1 || true
    sleep 0.15
}

cursor_show() {
    hyprctl eval "hl.config({ cursor = { invisible = $([ "${invisible_saved:-0}" = 1 ] && echo true || echo false) } })" >/dev/null 2>&1 || true
}

freeze() {
    # -r = render (freeze) displays, -z = без лупы, -q = без логов.
    # Флаг -c (включить курсор в стоп-кадр) НЕ передаём.
    hyprpicker -r -z -q >/dev/null 2>&1 &
    freeze_pid=$!
    # даём слою появиться, иначе slurp успеет отрисоваться раньше заморозки
    sleep 0.2
}

capture() {
    case "$1" in
        area)
            local geometry offx offy pos size
            cursor_hide     # иначе курсор впечатается в стоп-кадр
            freeze
            # Чистый кадр снимаем СЕЙЧАС, пока курсор скрыт. Позже это уже
            # невозможно: slurp рисует свой крестик через wl_pointer set_cursor,
            # а cursor:invisible клиентский курсор не подавляет.
            grim "$frozen_img"
            cursor_show     # во время выделения курсор нужен видимым
            geometry=$(slurp -d) || exit 0
            # slurp отдаёт координаты в глобальном пространстве, а начало
            # холста grim — это левый верхний угол самого крайнего монитора.
            read -r offx offy < <(
                hyprctl -j monitors | jq -r '"\([.[].x] | min) \([.[].y] | min)"'
            )
            pos=${geometry% *}; size=${geometry#* }
            magick "$frozen_img" \
                -crop "${size}+$(( ${pos%,*} - offx ))+$(( ${pos#*,} - offy ))" \
                +repage png:-
            ;;
        full)
            cursor_hide
            grim -
            ;;
        window)
            local geometry
            geometry=$(hyprctl -j activewindow | jq -r '"\(.at[0]),\(.at[1]) \(.size[0])x\(.size[1])"') || exit 1
            cursor_hide
            grim -g "$geometry" -
            ;;
        *)
            echo "usage: $0 {area|full|window}" >&2
            exit 2
            ;;
    esac
}

# Без конвейера: в конвейере capture ушёл бы в подоболочку и сохранённое
# в ней состояние курсора не дожило бы до trap cleanup.
capture "$mode" > "$outfile"
wl-copy --type image/png < "$outfile"
notify-send -i "$outfile" "Screenshot" "Saved to $outfile" 2>/dev/null || true
