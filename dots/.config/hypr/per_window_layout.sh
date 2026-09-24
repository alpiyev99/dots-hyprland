#!/usr/bin/env bash
# Deprecated: use Hyprland/XKB layout switching directly from config instead.
# Пер-окненная раскладка для Hyprland

STATE_FILE="$HOME/.local/share/hypr_per_window_layouts"
LAST_WINDOW_FILE="$HOME/.local/share/hypr_last_active_window"
LOCK_FLAG="$HOME/.local/share/hypr_layout_lock_active"
mkdir -p "$(dirname "$STATE_FILE")"

# Получить id текущей раскладки (0, 1, ...)
get_current_layout() {
  hyprctl -j devices 2>/dev/null \
    | jq '.keyboards[] | select(.main == true) | .active_layout_index' 2>/dev/null \
    | head -n1
}

# Адрес активного окна
get_active_address() {
  hyprctl -j activewindow 2>/dev/null | jq -r '.address // empty' 2>/dev/null
}

subscribe_activewindow_events() {
  local socket
  if [[ -z "$HYPRLAND_INSTANCE_SIGNATURE" ]]; then
    echo "HYPRLAND_INSTANCE_SIGNATURE is not set" >&2
    return 1
  fi

  socket="$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"
  if [[ ! -S "$socket" ]]; then
    echo "Hyprland event socket not found: $socket" >&2
    return 1
  fi

  socat -u UNIX-CONNECT:"$socket" - 2>/dev/null \
    | while read -r line; do
        case "$line" in
          'activewindowv2>>'*)
            printf '0x%s\n' "${line#*>>}"
            ;;
        esac
      done
}

# Переключить раскладку вперёд (циклично) и вернуть индекс
toggle_layout() {
  local idx
  idx=$(get_current_layout)
  if [[ -z "$idx" ]]; then
    idx=0
  fi

  # предполагаем две раскладки: 0 и 1
  local next=$(( (idx + 1) % 2 ))
  hyprctl switchxkblayout all "$next" >/dev/null 2>&1
  echo "$next"
}

# Записать раскладку для окна
set_layout_for_window() {
  local addr="$1"
  local layout="$2"
  [[ -z "$addr" || -z "$layout" ]] && return

  grep -v "^$addr " "$STATE_FILE" 2>/dev/null > "$STATE_FILE.tmp" || true
  printf "%s %s\n" "$addr" "$layout" >> "$STATE_FILE.tmp"
  mv "$STATE_FILE.tmp" "$STATE_FILE"
}

# Получить раскладку для окна или -1
get_layout_for_window() {
  local addr="$1"
  if [[ ! -f "$STATE_FILE" ]]; then
    echo "-1"
    return
  fi
  local line
  line=$(grep "^$addr " "$STATE_FILE" 2>/dev/null || true)
  if [[ -z "$line" ]]; then
    echo "-1"
  else
    echo "$line" | awk '{print $2}'
  fi
}

case "$1" in
  toggle-active)
    echo "Deprecated: use built-in Hyprland/XKB layout switching instead of per_window_layout.sh" >&2
    # Вызывается хоткеем: переключить раскладку + сохранить для текущего (или последнего) окна
    addr=$(get_active_address)
    # Если активного окна нет (например, открыт rofi/меню), берем последнее активное окно
    if [[ -z "$addr" || "$addr" == "0x0" ]]; then
      if [[ -f "$LAST_WINDOW_FILE" ]]; then
        addr=$(<"$LAST_WINDOW_FILE")
      fi
    fi

    new_layout=$(toggle_layout)
    # Если получилось определить окно — сохраняем раскладку для него
    if [[ -n "$addr" && "$addr" != "0x0" ]]; then
      set_layout_for_window "$addr" "$new_layout"
    fi
    ;;

  daemon)
    echo "Deprecated: use built-in Hyprland/XKB layout switching instead of per_window_layout.sh" >&2
    # Демон: слушает смену активного окна и восстанавливает раскладку
    subscribe_activewindow_events \
      | while read -r addr; do
          # Игнорируем пустые и "нулевые" адреса
          [[ -z "$addr" || "$addr" == "0x0" ]] && continue
          # Пропускаем события, пока активен локскрин (чтобы не портить адрес последнего окна)
          [[ -f "$LOCK_FLAG" ]] && continue
          # Запоминаем последнее реальное активное окно
          echo "$addr" > "$LAST_WINDOW_FILE"
          target_layout=$(get_layout_for_window "$addr")
          if [[ "$target_layout" != "-1" ]]; then
            hyprctl switchxkblayout all "$target_layout" >/dev/null 2>&1
          fi
        done
    ;;

  *)
    echo "Usage:"
    echo "  per_window_layout.sh toggle-active   # вызывать из бинда"
    echo "  per_window_layout.sh daemon          # запускать из exec-once"
    ;;
esac
