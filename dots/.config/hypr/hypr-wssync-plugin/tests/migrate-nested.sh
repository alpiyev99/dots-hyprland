#!/usr/bin/env bash
# migrate-to-coords.sh in a nested Hyprland: windows on workspaces numbered the old way, among
# them a pair whose old and new ids collide (3071 becomes 145, and 145 is occupied), and a desk
# with two tiled windows whose layout must survive. The host session is left alone.
#
# usage: tests/migrate-nested.sh     expects 0 failures
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
LOG=$WORK/hyprland.out
FAILS=0

# A Lua config, like the real session: hl.dsp.* dispatchers do not exist under a legacy .conf
cat >"$WORK/hyprland.lua" <<EOF
hl.monitor({ output = "", mode = "1280x800", position = "0x0", scale = 1 })
hl.config({
    misc = { disable_hyprland_logo = true, disable_splash_rendering = true },
    ecosystem = { no_update_news = true, no_donation_nag = true },
    animations = { enabled = false },
})
EOF

Hyprland -c "$WORK/hyprland.lua" >"$LOG" 2>&1 &
HPID=$!
trap 'kill $HPID 2>/dev/null; rm -rf "$WORK"' EXIT

SIG=""
for _ in $(seq 60); do
    SIG=$(hyprctl instances -j 2>/dev/null | jq -r --argjson p "$HPID" '.[] | select(.pid == $p) | .instance')
    [ -n "$SIG" ] && hyprctl -i "$SIG" monitors >/dev/null 2>&1 && break
    SIG=""
    sleep 0.2
done
[ -z "$SIG" ] && { echo "nested Hyprland did not start"; tail -20 "$LOG"; exit 1; }
for _ in $(seq 40); do
    if hyprctl clients -j | jq -e --argjson p "$HPID" 'any(.[]; .pid == $p)' >/dev/null; then
        hyprctl dispatch "hl.dsp.window.move({ workspace = 77, silent = true, window = \"pid:$HPID\" })" >/dev/null
        break
    fi
    sleep 0.1
done

H() { hyprctl -i "$SIG" "$@"; }
ws_of() { H clients -j | jq -r --arg c "$1" '[.[] | select(.class == $c)][0].workspace.id // "-"'; }
# Who sits where on a desk, left to right then top to bottom. Not pixels: the host may resize the
# nested output while the test runs.
layout_of() { H clients -j | jq -r --argjson w "$1" '[.[] | select(.workspace.id == $w)] | sort_by(.at[0], .at[1]) | map(.class) | join(" ")'; }
id() { python3 -c "import sys; sys.path.insert(0, '$ROOT/tests/coords'); import reference as r; print(r.encode($1, $2, $3, $4))"; }
check() {
    if [ "$2" = "$3" ]; then
        echo "PASS  $1 ($3)"
    else
        echo "FAIL  $1 (expected=$2 actual=$3)"
        FAILS=$((FAILS + 1))
    fi
}
open() { # open <class> <workspace>
    H dispatch "hl.dsp.focus({ workspace = $2 })" >/dev/null
    sleep 0.2
    H dispatch "hl.dsp.exec_cmd(\"foot --app-id=$1\")" >/dev/null
    for _ in $(seq 50); do
        H clients -j | jq -e --arg c "$1" 'any(.[]; .class == $c)' >/dev/null && break
        sleep 0.1
    done
    sleep 0.3
}

open home 3011   # the login desk: becomes home, id 1
open a1 3071     # becomes 145 ...
open a2 3071     # ... together with its neighbour in the layout
open clash 145   # ... which is where this one lives, in the old numbering
open deep 2471   # one layer down
open other 99    # the old bottom layer
BEFORE=$(layout_of 3071)
H dispatch "hl.dsp.focus({ workspace = 3071 })" >/dev/null
sleep 0.2

HYPRLAND_INSTANCE_SIGNATURE=$SIG "$ROOT/migrate-to-coords.sh" | sed 's/^/    /'

check "M1 the login desk is home" "$(id 0 0 0 0)" "$(ws_of home)"
check "M2 desk 71 of the home layer is (0, 3, 0)" "$(id 0 0 3 0)" "$(ws_of a1)"
check "M2 its second window came along" "$(id 0 0 3 0)" "$(ws_of a2)"
check "M3 the workspace that held the colliding id moved away" "$(id 0 -6 7 -5)" "$(ws_of clash)"
check "M4 one layer down" "$(id 0 0 3 -1)" "$(ws_of deep)"
check "M5 the old bottom layer is z = -5" "$(id 0 8 4 -5)" "$(ws_of other)"
check "M6 the windows of a desk keep their places in the layout" "$BEFORE" "$(layout_of "$(id 0 0 3 0)")"
check "M7 the view stayed on the same desk" "$(id 0 0 3 0)" "$(H activeworkspace -j | jq .id)"
check "M8 no workspace of the old numbering or a temporary id is left" 0 \
    "$(H workspaces -j | jq --argjson home "$(id 0 0 0 0)" '[.[] | select(.id >= 100000000 and .id < 100010000)] | length')"
HYPRLAND_INSTANCE_SIGNATURE=$SIG "$ROOT/migrate-to-coords.sh" >/dev/null
check "M9 a second run is refused" 1 "$?"
check "M9 and changes nothing" "$(id 0 0 3 0)" "$(ws_of a1)"

HYPRLAND_INSTANCE_SIGNATURE=$SIG "$ROOT/migrate-to-coords.sh" --undo | sed 's/^/    /'
check "M10 undo puts the old numbering back" "3011 3071 3071 145 2471 99" \
    "$(ws_of home) $(ws_of a1) $(ws_of a2) $(ws_of clash) $(ws_of deep) $(ws_of other)"
check "M10 and the view with it" 3071 "$(H activeworkspace -j | jq .id)"

H dispatch "hl.dsp.exit()" >/dev/null
echo "failures: $FAILS"
[ "$FAILS" -eq 0 ]
