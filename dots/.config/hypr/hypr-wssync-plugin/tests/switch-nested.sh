#!/usr/bin/env bash
# switch-to-coords.sh in a nested Hyprland: the plugin the session runs today is loaded there,
# windows sit on workspaces numbered the old way, and the whole cutover is played through: the
# unload, the swap of the .so, the renumbering, the load. The host session is left alone.
#
# usage: OLD_SO=/path/to/libhyprwssync-0.3.so tests/switch-nested.sh     expects 0 failures
#        (OLD_SO defaults to the installed plugin, which must still be 0.3.x then)
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OLD_SO=${OLD_SO:-$HOME/.local/lib/hyprland/libhyprwssync.so}
WORK=$(mktemp -d)
LOG=$WORK/hyprland.out
FAILS=0

cp "$OLD_SO" "$WORK/libhyprwssync.so" || { echo "no old plugin at $OLD_SO"; exit 1; }
cat >"$WORK/hyprland.lua" <<EOF
hl.monitor({ output = "", mode = "1280x800", position = "0x0", scale = 1 })
hl.config({
    misc = { disable_hyprland_logo = true, disable_splash_rendering = true },
    ecosystem = { no_update_news = true, no_donation_nag = true },
    animations = { enabled = false },
})
hl.plugin.load("$WORK/libhyprwssync.so")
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
version() { H plugin list | sed -n 's/.*Version: \([0-9.]*\).*/\1/p' | head -1; }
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
    # Wherever the focus happened to be when it mapped: the test needs it on that workspace
    H dispatch "hl.dsp.window.move({ workspace = $2, follow = false, window = \"class:$1\" })" >/dev/null
    sleep 0.3
}

# The plugin only drives the monitors of its sync set
H output create headless DP-1 >/dev/null
sleep 1
H dispatch "hl.dsp.focus({ monitor = \"DP-1\" })" >/dev/null
sleep 0.3
on_dp1() { H monitors -j | jq -r '.[] | select(.name == "DP-1") | .activeWorkspace.id'; }

case "$(version)" in
    0.3*) echo "nested session runs hyprwssync $(version)" ;;
    *) echo "the old plugin did not load (version: $(version))"; tail -20 "$LOG"; exit 1 ;;
esac

open a1 3071
open b1 3011
open c1 2471
H dispatch "hl.dsp.focus({ workspace = 3071 })" >/dev/null
sleep 0.3

# The script checks that the live config is on coordinates: point it at this checkout's
HYPRLAND_INSTANCE_SIGNATURE=$SIG HYPRWSSYNC_SO=$WORK/libhyprwssync.so HYPR_CUSTOM_DIR=$ROOT/../custom \
    "$ROOT/switch-to-coords.sh" 2>&1 | sed 's/^/    /'
check "S1 the cutover reports success" 0 "${PIPESTATUS[0]}"

check "S2 Hyprland is still alive" yes "$(kill -0 $HPID 2>/dev/null && echo yes || echo no)"
check "S3 hyprwssync 0.4 is loaded" 0.4.0 "$(version)"
check "S4 the old plugin is kept" yes "$([ -f "$WORK/libhyprwssync.so.bak-0.3.1" ] && echo yes || echo "no ($(ls "$WORK" | tr '\n' ' '))")"
check "S5 the windows were renumbered with their workspaces" "$(id 0 0 3 0) $(id 0 0 0 0) $(id 0 0 3 -1)" "$(ws_of a1) $(ws_of b1) $(ws_of c1)"
check "S6 the view stayed on the same desk" "$(id 0 0 3 0)" "$(on_dp1)"
H dispatch "hl.plugin.hyprwssync.switch(\"xrel 1\") and hl.dsp.no_op()" >/dev/null
sleep 0.3
check "S7 the new plugin switches by coordinates from where the session was" "$(id 0 1 3 0)" "$(on_dp1)"
H dispatch "hl.plugin.hyprwssync.switch(\"at 0 0 0\") and hl.dsp.no_op()" >/dev/null
sleep 0.3
check "S8 home is the login desk with its window" "b1" "$(H activewindow -j | jq -r '.class // "-"')"
HYPRLAND_INSTANCE_SIGNATURE=$SIG HYPRWSSYNC_SO=$WORK/libhyprwssync.so HYPR_CUSTOM_DIR=$ROOT/../custom \
    "$ROOT/switch-to-coords.sh" >/dev/null 2>&1
check "S9 a second cutover is refused" 1 "$?"
H reload >/dev/null
sleep 1
check "S10 a config reload leaves one plugin, the new one" "0.4.0" "$(H plugin list | sed -n 's/.*Version: \([0-9.]*\).*/\1/p' | tr '\n' ' ' | sed 's/ $//')"
H dispatch "hl.plugin.hyprwssync.switch(\"yrel -2\") and hl.dsp.no_op()" >/dev/null
sleep 0.3
check "S10 and it still switches" "$(id 0 0 -2 0)" "$(on_dp1)"

H dispatch "hl.dsp.exit()" >/dev/null
echo "failures: $FAILS"
[ "$FAILS" -eq 0 ]
