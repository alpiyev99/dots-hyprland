#!/usr/bin/env bash
# Clipboard manager (cliphist + rofi), themed from the current wallpaper palette.
#
# Self-contained: no hyde-shell / HyDE cache required. clipboard.rasi next to
# this script is a template whose `$name #` placeholders are filled from
# quickshell's generated material_colors.scss; the rendered theme is cached in
# $XDG_STATE_HOME/quickshell/user/generated/rofi/ and re-rendered whenever the
# palette or the template changes.

set -o pipefail

# toggle: a second press closes the menu
pkill -u "$USER" rofi && exit 0

XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
XDG_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="$XDG_STATE_HOME/quickshell"
GENERATED_DIR="$STATE_DIR/user/generated"
PALETTE="$GENERATED_DIR/material_colors.scss"
THEME_TEMPLATE="$SCRIPT_DIR/clipboard.rasi"
THEME="$GENERATED_DIR/rofi/clipboard.rasi"

favorites_file="$STATE_DIR/user/clipboard_favorites"
[ -f "$HOME/.cliphist_favorites" ] && favorites_file="$HOME/.cliphist_favorites"
ignore_paste_file="$STATE_DIR/user/clipboard_paste_ignore"

del_mode=false

# ---------------------------------------------------------------- theming ---

# Fill the template's `$name #` placeholders from material_colors.scss.
render_theme() {
    mkdir -p "$(dirname "$THEME")"
    python3 - "$PALETTE" "$THEME_TEMPLATE" "$THEME" <<'PYEOF'
import re, sys

palette_path, template_path, out_path = sys.argv[1:4]

colors = {}
with open(palette_path) as f:
    for line in f:
        m = re.match(r'\s*(\$[A-Za-z0-9_]+)\s*:\s*(#[0-9A-Fa-f]{6})\s*;', line)
        if m:
            colors[m.group(1)] = m.group(2)

with open(template_path) as f:
    text = f.read()

missing = []

def sub(m):
    name = m.group(1)
    if name in colors:
        return colors[name][1:]
    missing.append(name)
    return m.group(0)

# `#$surfaceContainer #` -> `#1F2022`, matching quickshell's own template format
text = re.sub(r'(\$[A-Za-z0-9_]+) #', sub, text)

if missing:
    sys.stderr.write("unresolved palette keys: %s\n" % ", ".join(sorted(set(missing))))

with open(out_path, "w") as f:
    f.write(text)
PYEOF
}

# Re-render when the cached theme is missing or stale w.r.t. palette/template.
ensure_theme() {
    if [ ! -f "$PALETTE" ]; then
        # No palette yet (fresh install, wallpaper never switched): fall back to
        # the template, which still carries a usable dark theme structure.
        THEME="$THEME_TEMPLATE"
        return
    fi
    if [ ! -f "$THEME" ] || [ "$THEME_TEMPLATE" -nt "$THEME" ] || [ "$PALETTE" -nt "$THEME" ]; then
        render_theme || THEME="$THEME_TEMPLATE"
    fi
    [ -s "$THEME" ] || THEME="$THEME_TEMPLATE"
}

setup_rofi_config() {
    ensure_theme

    local font_name font_scale
    font_name="$(jq -r '.appearance.fonts.monospace // empty' \
        "$XDG_CONFIG_HOME/illogical-impulse/config.json" 2>/dev/null)"
    font_name="${ROFI_CLIPHIST_FONT:-${font_name:-JetBrains Mono NF}}"
    font_scale="${ROFI_CLIPHIST_SCALE:-11}"
    [[ "$font_scale" =~ ^[0-9]+$ ]] || font_scale=11

    font_override="* {font: \"${font_name} ${font_scale}\";}"
}

run_rofi() {
    local placeholder="$1"
    shift

    rofi -dmenu \
        -theme-str "entry { placeholder: \"${placeholder}\";}" \
        -theme-str "${font_override}" \
        -theme "${THEME}" \
        -monitor -1 \
        "$@"
}

# ---------------------------------------------------------------- pasting ---

# wl-copy forks a background owner process; firing wtype Ctrl+V before it
# registers makes the first paste deliver the previous clipboard contents.
wait_for_clipboard() {
    local expected="$1" i
    for ((i = 0; i < 40; i++)); do
        [[ "$(wl-paste -n 2>/dev/null)" == "${expected}" ]] && return 0
        sleep 0.01
    done
    return 0
}

paste_string() {
    command -v wtype >/dev/null || return 0
    [ -t 1 ] && return 0

    mkdir -p "$(dirname "$ignore_paste_file")"
    if [[ ! -e "${ignore_paste_file}" ]]; then
        cat <<'EOF' >"${ignore_paste_file}"
kitty
org.kde.konsole
terminator
XTerm
Alacritty
foot
org.wezfurlong.wezterm
EOF
    fi

    local ignore_class class
    ignore_class=$(echo "$@" | awk -F'--ignore=' '{print $2}')
    if [ -n "${ignore_class}" ]; then
        echo "${ignore_class}" >>"${ignore_paste_file}"
        notify-send "Clipboard" "Added '${ignore_class}' to the no-autopaste list."
        exit 0
    fi

    class=$(hyprctl -j activewindow 2>/dev/null | jq -r '.initialClass // empty')
    [ -n "$class" ] || return 0
    if ! grep -qxF "${class}" "${ignore_paste_file}"; then
        hyprctl -q dispatch exec 'wtype -M ctrl V -m ctrl'
    fi
}

# ------------------------------------------------------------- selections ---

process_selections() {
    if [ true != "${del_mode}" ]; then
        mapfile -t lines
        local total_lines=${#lines[@]}

        case "${lines[0]}" in
        ":d:e:l:e:t:e:"*) "${0}" --delete; return ;;
        ":w:i:p:e:"*)     "${0}" --wipe;   return ;;
        ":f:a:v:"*)       "${0}" --favorites; return ;;
        ":o:p:t:"*)       "${0}";          return ;;
        ":b:a:r:"* | *":c:o:p:y:"*) "${0}" --copy; return ;;
        esac

        local output="" i line decoded_line
        for ((i = 0; i < total_lines; i++)); do
            line="${lines[$i]}"
            decoded_line="$(echo -e "$line\t" | cliphist decode)"
            if [ $i -lt $((total_lines - 1)) ]; then
                printf -v output '%s%s\n' "$output" "$decoded_line"
            else
                printf -v output '%s%s' "$output" "$decoded_line"
            fi
        done
        echo -n "$output"
    else
        while IFS= read -r line; do
            if [[ "${line}" = ":w:i:p:e:"* ]]; then
                "${0}" --wipe
                break
            elif [[ "${line}" = ":b:a:r:"* ]]; then
                "${0}" --delete
                break
            elif [ -n "$line" ]; then
                cliphist delete <<<"${line}"
                notify-send "Clipboard" "Deleted: ${line:0:80}"
            fi
        done
        exit 0
    fi
}

# Returns 1 (and copies straight away) when the entry is binary/image data.
check_content() {
    local line
    read -r line
    if [[ ${line} == *"[[ binary data"* ]]; then
        cliphist decode <<<"$line" | wl-copy
        local img_idx temp_preview
        img_idx=$(awk -F '\t' '{print $1}' <<<"$line")
        temp_preview="${XDG_RUNTIME_DIR}/clipboard-preview_${img_idx}"
        wl-paste >"${temp_preview}"
        notify-send -a "Clipboard" "Copied image #${img_idx}" -i "${temp_preview}" -t 2000
        return 1
    fi
}

# -------------------------------------------------------------- favorites ---

ensure_favorites_dir() {
    mkdir -p "$(dirname "$favorites_file")"
}

prepare_favorites_for_display() {
    [ -s "$favorites_file" ] || return 1

    mapfile -t favorites <"$favorites_file"

    decoded_lines=()
    local favorite decoded_favorite
    for favorite in "${favorites[@]}"; do
        decoded_favorite=$(echo "$favorite" | base64 --decode)
        decoded_lines+=("$(echo "$decoded_favorite" | tr '\n' ' ')")
    done
}

view_favorites() {
    prepare_favorites_for_display || {
        notify-send "Clipboard" "No favorites yet."
        return
    }

    local selected_favorite index selected_encoded_favorite fav_content
    selected_favorite=$(printf "%s\n" "${decoded_lines[@]}" | run_rofi "📌 Favorites...")
    [ -n "$selected_favorite" ] || return

    index=$(printf "%s\n" "${decoded_lines[@]}" | grep -nxF "$selected_favorite" | cut -d: -f1 | head -1)
    if [ -z "$index" ]; then
        notify-send "Clipboard" "Selected favorite not found."
        return
    fi

    selected_encoded_favorite="${favorites[$((index - 1))]}"
    fav_content="$(echo "$selected_encoded_favorite" | base64 --decode)"
    printf '%s' "${fav_content}" | wl-copy
    wait_for_clipboard "${fav_content}"
    paste_string "${@}"
}

add_to_favorites() {
    ensure_favorites_dir

    local item full_item encoded_item
    item=$(cliphist list | run_rofi "➕ Add to favorites..." -i -display-columns 2)
    [ -n "$item" ] || return

    full_item=$(echo "$item" | cliphist decode)
    encoded_item=$(echo "$full_item" | base64 -w 0)

    if [ -f "$favorites_file" ] && grep -Fxq "$encoded_item" "$favorites_file"; then
        notify-send "Clipboard" "Already in favorites."
    else
        echo "$encoded_item" >>"$favorites_file"
        notify-send "Clipboard" "Added to favorites."
    fi
}

delete_from_favorites() {
    prepare_favorites_for_display || {
        notify-send "Clipboard" "No favorites to remove."
        return
    }

    local selected_favorite index selected_encoded_favorite
    selected_favorite=$(printf "%s\n" "${decoded_lines[@]}" | run_rofi "➖ Remove from favorites...")
    [ -n "$selected_favorite" ] || return

    index=$(printf "%s\n" "${decoded_lines[@]}" | grep -nxF "$selected_favorite" | cut -d: -f1 | head -1)
    if [ -z "$index" ]; then
        notify-send "Clipboard" "Selected favorite not found."
        return
    fi

    selected_encoded_favorite="${favorites[$((index - 1))]}"
    grep -vFx "$selected_encoded_favorite" "$favorites_file" >"${favorites_file}.tmp"
    mv "${favorites_file}.tmp" "$favorites_file"
    notify-send "Clipboard" "Removed from favorites."
}

clear_favorites() {
    if [ ! -s "$favorites_file" ]; then
        notify-send "Clipboard" "No favorites to delete."
        return
    fi
    local confirm
    confirm=$(echo -e "No\nYes" | run_rofi "☢️ Clear all favorites?")
    if [ "$confirm" = "Yes" ]; then
        : >"$favorites_file"
        notify-send "Clipboard" "All favorites deleted."
    fi
}

manage_favorites() {
    local manage_action
    manage_action=$(echo -e "Add to Favorites\nDelete from Favorites\nClear All Favorites" |
        run_rofi "📓 Manage favorites")

    case "${manage_action}" in
    "Add to Favorites")      add_to_favorites ;;
    "Delete from Favorites") delete_from_favorites ;;
    "Clear All Favorites")   clear_favorites ;;
    *)                       return 0 ;;
    esac
}

# ---------------------------------------------------------------- history ---

show_history() {
    local selected_item clip_content
    selected_item=$( (
        echo -e ":f:a:v:\t📌 Favorites"
        echo -e ":o:p:t:\t⚙️ Options"
        cliphist list
    ) | run_rofi "📜 Clipboard history..." -multi-select -i -display-columns 2 -selected-row 2)

    [ -n "${selected_item}" ] || exit 0

    if echo -e "${selected_item}" | check_content; then
        clip_content="$(process_selections <<<"${selected_item}")"
        [ -n "${clip_content}" ] || exit 0
        printf '%s' "${clip_content}" | wl-copy
        wait_for_clipboard "${clip_content}"
        paste_string "${@}"
        # move the entry back to the top of the history
        echo -e "${selected_item}\t" | cliphist delete
    else
        paste_string "${@}"
        exit 0
    fi
}

delete_items() {
    export del_mode=true
    cliphist list | run_rofi "🗑️ Delete entries" -multi-select -i -display-columns 2 | process_selections
}

clear_history() {
    local confirm
    confirm=$(echo -e "No\nYes" | run_rofi "☢️ Clear clipboard history?")
    if [ "$confirm" = "Yes" ]; then
        cliphist wipe
        notify-send "Clipboard" "History cleared."
    fi
}

show_help() {
    cat <<EOF
Usage: $(basename "$0") [option]

  -c  | --copy | History              Show clipboard history and copy the selection
  -d  | --delete | Delete             Delete entries from the history
  -f  | --favorites | View Favorites  Browse favorite clipboard entries
  -mf | --manage-fav                  Add / remove / clear favorites
  -w  | --wipe | Clear History        Wipe the clipboard history
  -h  | --help                        This message

Autopaste needs 'wtype'. Apps listed in
  ${ignore_paste_file}
are copied to but never auto-pasted into.
EOF
    exit 0
}

main() {
    setup_rofi_config

    local main_action
    if [ $# -eq 0 ]; then
        main_action=$(echo -e "History\nDelete\nView Favorites\nManage Favorites\nClear History" |
            run_rofi "🔎 Choose action")
    else
        main_action="$1"
    fi

    case "${main_action}" in
    -c | --copy | "History")                     show_history "$@" ;;
    -d | --delete | "Delete")                    delete_items ;;
    -f | --favorites | "View Favorites")         view_favorites "$@" ;;
    -mf | --manage-fav | "Manage Favorites")     manage_favorites ;;
    -w | --wipe | "Clear History")               clear_history ;;
    "")                                          exit 0 ;;
    *)                                           show_help ;;
    esac
}

main "$@"
