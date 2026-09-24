#!/usr/bin/env bash
# Strict focus regression test in a nested Hyprland: its own windows, cursor
# and workspaces, the host session is left alone (the nested window is parked
# on host workspace 77 so the host pointer never enters it).
#
# usage: tests/strict-focus-nested.sh [--no-plugin]
#   default      loads ../build/libhyprwssync.so, expects 0 failures
#   --no-plugin  baseline: T1, T3b and T6 fail on stock Hyprland
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LABEL=plugin
PLUGIN_LINE="plugin = $ROOT/build/libhyprwssync.so"
if [ "${1:-}" = "--no-plugin" ]; then
    LABEL=noplugin
    PLUGIN_LINE=""
fi

WORK=$(mktemp -d)
CONF=$WORK/hyprland.conf
LOG=$WORK/hyprland.out
FAILS=0

cat >"$CONF" <<EOF
monitor = , 1600x1000, 0x0, 1
$PLUGIN_LINE
input {
    follow_mouse = 1
}
cursor {
    no_warps = true
}
general {
    gaps_in = 0
    gaps_out = 0
    border_size = 2
}
misc {
    disable_hyprland_logo = true
    disable_splash_rendering = true
    focus_on_activate = false
}
animations {
    enabled = true
}
ecosystem {
    no_update_news = true
    no_donation_nag = true
}
EOF

Hyprland -c "$CONF" >"$LOG" 2>&1 &
HPID=$!
trap 'kill $HPID 2>/dev/null; rm -rf "$WORK"' EXIT

SIG=""
for _ in $(seq 60); do
    SIG=$(hyprctl instances -j 2>/dev/null | jq -r --argjson p "$HPID" '.[] | select(.pid == $p) | .instance')
    [ -n "$SIG" ] && hyprctl -i "$SIG" monitors >/dev/null 2>&1 && break
    SIG=""
    sleep 0.2
done
[ -z "$SIG" ] && { echo "[$LABEL] nested Hyprland did not start"; tail -20 "$LOG"; exit 1; }

for _ in $(seq 40); do
    if hyprctl clients -j | jq -e --argjson p "$HPID" 'any(.[]; .pid == $p)' >/dev/null; then
        hyprctl dispatch "hl.dsp.window.move({ workspace = 77, silent = true, window = \"pid:$HPID\" })" >/dev/null
        break
    fi
    sleep 0.1
done

H() { hyprctl -i "$SIG" "$@"; }
d() { hyprctl -i "$SIG" dispatch "$@" >/dev/null; }
active() { H activewindow -j | jq -r '.class // "-"'; }
# Wait for the client and its open animation, otherwise window centres are off.
spawn() {
    d exec "foot --app-id=$1"
    for _ in $(seq 50); do
        H clients -j | jq -e --arg c "$1" 'any(.[]; .class == $c)' >/dev/null && { sleep 1.5; return; }
        sleep 0.1
    done
    echo "[$LABEL] client $1 did not appear"
}
# Warp the nested cursor to the centre of a window (no real pointer motion).
cursor_to() {
    local xy
    xy=$(H clients -j | jq -r --arg c "$1" '.[] | select(.class == $c) | "\(.at[0] + (.size[0] / 2 | floor)) \(.at[1] + (.size[1] / 2 | floor))"')
    d movecursor $xy
}
under() {
    local c m
    c=$(H cursorpos -j)
    m=$(H monitors -j)
    H clients -j | jq -r --argjson c "$c" --argjson m "$m" '
        ($m[0].specialWorkspace.id) as $sp | ($m[0].activeWorkspace.id) as $ws |
        (if $sp != 0 then $sp else $ws end) as $vis |
        [ .[] | select(.mapped and (.hidden | not) and .workspace.id == $vis)
              | select($c.x >= .at[0] and $c.x < .at[0] + .size[0] and $c.y >= .at[1] and $c.y < .at[1] + .size[1]) ]
        | (map(select(.floating)) + map(select(.floating | not))) | .[0].class // "-"'
}
# check <name> <expected active> [<expected window under cursor>]
check() {
    local name=$1 expected=$2 act und
    act=$(active)
    und=$(under)
    if [ $# -ge 3 ] && [ "$3" != "$und" ]; then
        echo "[$LABEL] BADTEST $name (cursor is over $und, test assumed $3)"
        FAILS=$((FAILS + 1))
    elif [ "$expected" = "$act" ]; then
        echo "[$LABEL] PASS  $name (active=$act under=$und)"
    else
        echo "[$LABEL] FAIL  $name (expected=$expected active=$act under=$und)"
        FAILS=$((FAILS + 1))
    fi
}

spawn tA
spawn tB
cursor_to tB
sleep 0.8
d focuswindow class:tA
sleep 0.8
check "T0 explicit keyboard focus kept while pointer rests" tA tB

d workspace 2
sleep 0.4
d workspace 1
sleep 1.0
check "T1 workspace switch -> window under cursor" tB tB

spawn tC
cursor_to tA
sleep 0.8
d focuswindow class:tC
sleep 0.5
d closewindow class:tC
sleep 1.2
check "T2 closing focused window -> window under cursor" tA tA

spawn tS
d movetoworkspacesilent special,class:tS
sleep 0.8
cursor_to tA
sleep 0.8
d focuswindow class:tB
sleep 0.5
d togglespecialworkspace
sleep 1.0
check "T3a special opened -> window under cursor" "$(under)"
d togglespecialworkspace
sleep 1.0
check "T3b special closed -> window under cursor" tA tA

cursor_to tA
sleep 0.8
d focuswindow class:tB
sleep 0.3
spawn tD
sleep 0.8
check "T4 new window keeps focus" tD
d setfloating class:tA
sleep 1.0
check "T5 layout change keeps new window focus while pointer rests" tD
cursor_to tB
sleep 0.8
d settiled class:tA
sleep 1.2
check "T6 pointer moved, then layout change -> window under cursor" "$(under)"

d workspace 3
sleep 0.3
spawn tF
d setfloating class:tF
d resizewindowpixel "exact 300 300,class:tF"
d movewindowpixel "exact 50 50,class:tF"
sleep 0.5
d movecursor 1000 700
sleep 0.8
d focuswindow class:tF
sleep 0.3
d workspace 1
sleep 0.4
d workspace 3
sleep 1.0
check "T7 nothing under cursor -> Hyprland's choice kept" tF -

d exit
echo "[$LABEL] failures: $FAILS"
[ "$FAILS" -eq 0 ]
