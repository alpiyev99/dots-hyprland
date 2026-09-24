#!/usr/bin/env bash
# Desk coordinates regression test in a nested Hyprland: headless outputs named like the
# synced monitors, the host session is left alone (the nested window is parked on host
# workspace 77). Replaces z-layers-nested.sh, which tested the 20 x 10 x 11 grid.
#
# usage: tests/coords-nested.sh            loads ../build/libhyprwssync.so
#        PLUGIN_SO=/path/to/lib.so tests/coords-nested.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PLUGIN_SO=${PLUGIN_SO:-$ROOT/build/libhyprwssync.so}
WORK=$(mktemp -d)
CONF=$WORK/hyprland.conf
LOG=$WORK/hyprland.out
FAILS=0

# Workspace id of desk (x, y, z) on the monitor with that index, from the reference codec.
id() { python3 -c "import sys; sys.path.insert(0, '$ROOT/tests/coords'); import reference as r; print(r.encode($1, $2, $3, $4))"; }
SPAN=134217728

cat >"$CONF" <<EOF
monitor = , 1280x800, 0x0, 1
plugin = $PLUGIN_SO
misc {
    disable_hyprland_logo = true
    disable_splash_rendering = true
}
animations {
    enabled = false
}
ecosystem {
    no_update_news = true
    no_donation_nag = true
}
# Same rules as custom/general.lua: one id range per monitor, home is the default workspace.
workspace = r[1-$SPAN], monitor:DP-1
workspace = r[$((SPAN + 1))-$((SPAN * 2))], monitor:HDMI-A-1
workspace = r[$((SPAN * 2 + 1))-$((SPAN * 3))], monitor:moonlight
workspace = 1, monitor:DP-1, default:true
workspace = $((SPAN + 1)), monitor:HDMI-A-1, default:true
workspace = $((SPAN * 2 + 1)), monitor:moonlight, default:true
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
[ -z "$SIG" ] && { echo "nested Hyprland did not start"; tail -20 "$LOG"; exit 1; }

for _ in $(seq 40); do
    if hyprctl clients -j | jq -e --argjson p "$HPID" 'any(.[]; .pid == $p)' >/dev/null; then
        hyprctl dispatch "hl.dsp.window.move({ workspace = 77, silent = true, window = \"pid:$HPID\" })" >/dev/null
        break
    fi
    sleep 0.1
done

H() { hyprctl -i "$SIG" "$@"; }
d() { hyprctl -i "$SIG" dispatch "$@" >/dev/null; }
ws_on() { H monitors -j | jq -r --arg m "$1" '.[] | select(.name == $m) | .activeWorkspace.id'; }
both() { echo "$(ws_on DP-1)/$(ws_on HDMI-A-1)"; }
at() { echo "$(id 0 "$@")/$(id 1 "$@")"; }     # the ids both monitors show on desk x y z
at3() { echo "$(at "$@")/$(id 2 "$@")"; }
sw() { d hyprwssync:switch "$*"; sleep 0.3; }
check() {
    if [ "$2" = "$3" ]; then
        echo "PASS  $1 ($3)"
    else
        echo "FAIL  $1 (expected=$2 actual=$3)"
        FAILS=$((FAILS + 1))
    fi
}

H plugin list | grep -q 'hyprwssync' || { echo "plugin did not load"; tail -20 "$LOG"; exit 1; }

# Login: workspace 1 is home on DP-1 and its default workspace, so Hyprland keeps it for DP-1
# and gives the start output the next free id.
check "T0 the start output does not take home" 2 "$(ws_on WAYLAND-1)"
H output create headless DP-1 >/dev/null
sleep 1
check "T0 first synced monitor opens home" "$(id 0 0 0 0)" "$(ws_on DP-1)"
d focusmonitor DP-1
sleep 0.3
sw xrel 1
H output create headless HDMI-A-1 >/dev/null
sleep 1
check "T0 next monitor joins the slot, not its default" "$(at 1 0 0)" "$(both)"
d focusmonitor DP-1
sleep 0.3

sw num 10
check "T1 num 10 is the old cell 10: one desk left of home" "$(at -1 0 0)" "$(both)"
sw zrel 1
check "T2 zrel +1 keeps x and y" "$(at -1 0 1)" "$(both)"
sw zrel 300
check "T3 a step beyond the coordinate range is refused" "$(at -1 0 1)" "$(both)"
sw znum -3
check "T4 znum -3" "$(at -1 0 -3)" "$(both)"
sw yrel 2
check "T5 yrel +2 goes two rows down" "$(at -1 2 -3)" "$(both)"
sw xrel -40
check "T6 xrel -40 does not wrap, the grid has no edge there" "$(at -41 2 -3)" "$(both)"
sw rel 1
check "T7 rel is xrel" "$(at -40 2 -3)" "$(both)"
sw at 5 -2 1
check "T8 at x y z, negative y" "$(at 5 -2 1)" "$(both)"
sw at 300 0 0
check "T9 at beyond the range changes nothing" "$(at 5 -2 1)" "$(both)"
sw num 31
check "T10 num 31 is the old cell 31: home column, one row down, same z" "$(at 0 1 1)" "$(both)"

d exec "foot --app-id=zt"
for _ in $(seq 50); do
    H clients -j | jq -e 'any(.[]; .class == "zt")' >/dev/null && break
    sleep 0.1
done
sleep 0.5
zt_ws() { H clients -j | jq -r '[.[] | select(.class == "zt")][0].workspace.id'; }
d hyprwssync:move "zrel -1"
sleep 0.3
check "T11 move zrel -1 sends the window one layer back" "$(id 0 0 1 0)" "$(zt_ws)"
check "T11 view stays" "$(at 0 1 1)" "$(both)"
# A move takes the active window, and that one has just left: follow it first
sw zrel -1
d hyprwssync:move "at -3 -4 -5"
sleep 0.3
check "T12 move at x y z, all negative" "$(id 0 -3 -4 -5)" "$(zt_ws)"
check "T12 view stays" "$(at 0 1 0)" "$(both)"

d focusmonitor HDMI-A-1
sleep 0.3
d workspace "$(id 1 3 1 0)"
sleep 0.5
check "T13 native switch on HDMI-A-1 syncs DP-1" "$(at 3 1 0)" "$(both)"

# Sunshine creates and recreates the moonlight output while the user works.
H output create headless moonlight >/dev/null
sleep 1
check "T14 moonlight joins the current slot, the others stay" "$(at3 3 1 0)" "$(both)/$(ws_on moonlight)"
H output remove moonlight >/dev/null
sleep 0.5
sw xrel 1
H output create headless moonlight >/dev/null
sleep 1
check "T15 recreated moonlight joins the moved slot" "$(at3 4 1 0)" "$(both)/$(ws_on moonlight)"
H output remove HDMI-A-1 >/dev/null
sleep 0.5
sw zrel 1
H output create headless HDMI-A-1 >/dev/null
sleep 1
check "T16 reconnected HDMI-A-1 joins the slot" "$(at3 4 1 1)" "$(both)/$(ws_on moonlight)"

d exit
echo "failures: $FAILS"
[ "$FAILS" -eq 0 ]
