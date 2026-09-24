#!/usr/bin/env bash
# Agent window routing (custom/agent_workspaces.lua) and the desk helper (custom/scripts/agent-ws)
# in a nested Hyprland: its own windows, workspaces and desk file; the host session is left alone.
# A session's terminal is a foot window, its Claude Code process the `sleep` that foot runs; that
# pid goes into CLAUDE_PID of the agent's windows.
#
# Desks are written the way they used to be numbered, w <layer * 600 + monitor offset + cell>
# (layer 5 was the home layer, cell 11 of it is home now), and turned into workspace ids of the
# desk coordinate scheme by the reference codec; e <x> <y> <z> gives an id straight from
# coordinates.
#
# usage: hypr/custom/tests/agent-workspaces-nested.sh [--off]
#   default  expects 0 failures (31 checks)
#   --off    baseline with the module disabled: 24 failures
set -u
HYPR=$(cd "$(dirname "$0")/../.." && pwd)
AGENT_WS=$HYPR/custom/scripts/agent-ws
WORK=$(mktemp -d)
CONF=$WORK/hyprland.lua
LOG=$WORK/hyprland.out
FAILS=0
PIDS=()
declare -A SESSION
ENABLED=true
[ "${1:-}" = "--off" ] && ENABLED=false

cat >"$CONF" <<EOF
package.path = "$HYPR/?.lua;" .. package.path
hl.monitor({ output = "", mode = "1600x1000", position = "0x0", scale = 1 })
hl.config({
    misc = { disable_hyprland_logo = true, disable_splash_rendering = true, focus_on_activate = false },
    ecosystem = { no_update_news = true, no_donation_nag = true },
    animations = { enabled = false },
})
hl.window_rule({ match = { class = "^(ruled)$" }, workspace = "special:ruled silent" })
require("custom.agent_workspaces").enabled = $ENABLED
EOF

# The agent marker makes the host route the nested window silently to an agent desk (this very
# module), so the user's view never jumps. Clients below set their env explicitly.
CLAUDE_PID=${CLAUDE_PID:-$$} Hyprland -c "$CONF" >"$LOG" 2>&1 &
HPID=$!
trap 'kill "${PIDS[@]}" 2>/dev/null; kill $HPID 2>/dev/null; rm -rf "$WORK"' EXIT

SIG=""
for _ in $(seq 60); do
    SIG=$(hyprctl instances -j 2>/dev/null | jq -r --argjson p "$HPID" '.[] | select(.pid == $p) | .instance')
    [ -n "$SIG" ] && hyprctl -i "$SIG" monitors >/dev/null 2>&1 && break
    SIG=""
    sleep 0.2
done
[ -z "$SIG" ] && { echo "nested Hyprland did not start"; tail -20 "$LOG"; exit 1; }
WLS=$(hyprctl instances -j | jq -r --argjson p "$HPID" '.[] | select(.pid == $p) | .wl_socket')
STATE=$XDG_RUNTIME_DIR/hypr/$SIG/agent-workspaces

# Host without that rule: the window opened on a visible workspace, park it on 77 so the
# host pointer never enters it.
for _ in $(seq 40); do
    HWS=$(hyprctl clients -j | jq -r --argjson p "$HPID" '[.[] | select(.pid == $p)][0].workspace.id // empty')
    if [ -n "$HWS" ]; then
        if hyprctl monitors -j | jq -e --argjson w "$HWS" 'any(.[]; .activeWorkspace.id == $w)' >/dev/null; then
            echo "host: nested window opened on visible workspace $HWS, parking on 77"
            hyprctl dispatch "hl.dsp.window.move({ workspace = 77, follow = false, window = \"pid:$HPID\" })" >/dev/null
        else
            echo "host: nested window on hidden workspace $HWS"
        fi
        break
    fi
    sleep 0.1
done

CODEC=$HYPR/hypr-wssync-plugin/tests/coords
w() { python3 -c "import sys; sys.path.insert(0, '$CODEC'); import reference as r; print(r.from_old($1))"; }
e() { python3 -c "import sys; sys.path.insert(0, '$CODEC'); import reference as r; print(r.encode(${4:-0}, $1, $2, $3))"; }
H() { hyprctl -i "$SIG" "$@"; }
d() { hyprctl -i "$SIG" dispatch "$@" >/dev/null; }
view() { d "hl.dsp.focus({ workspace = $1 })"; sleep 0.2; }
active() { H activewindow -j | jq -r '.class // "-"'; }
ws_of() { H clients -j | jq -r --arg c "$1" '[.[] | select(.class == $c)][0].workspace.id // "-"'; }
addr_of() { H clients -j | jq -r --arg c "$1" '[.[] | select(.class == $c)][0].address // "-"'; }
mon_of() { H workspaces -j | jq -r --argjson w "$(ws_of "$1")" '.[] | select(.id == $w) | .monitor'; }
wait_client() {
    for _ in $(seq 50); do
        H clients -j | jq -e --arg c "$1" 'any(.[]; .class == $c)' >/dev/null && { sleep 0.3; return; }
        sleep 0.1
    done
    echo "client $1 did not appear"
}
# session <name>: a Claude Code process without a terminal window. Create sessions in the main
# shell, never inside $(...): the substitution would wait for the sleep to close its stdout.
session() {
    if [ -z "${SESSION[$1]:-}" ]; then
        sleep 3600 >/dev/null 2>&1 &
        SESSION[$1]=$!
        PIDS+=($!)
    fi
}
# terminal <name> <app-id>: a terminal window whose child process is the session's Claude Code
terminal() {
    env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID WAYLAND_DISPLAY="$WLS" foot --app-id="$2" sleep 3600 >/dev/null 2>&1 &
    local foot=$!
    PIDS+=($foot)
    wait_client "$2"
    SESSION[$1]=$(pgrep -P "$foot" -x sleep | head -1)
    [ -n "${SESSION[$1]}" ] || echo "terminal $2: no child process"
}
# spawn <app-id> <session name | -> : a foot window with or without the agent marker
spawn() {
    local -a envs=(-u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID)
    if [ "$2" != - ]; then
        session "$2"
        envs=(-u CLAUDE_CODE_SESSION_ID CLAUDE_PID="${SESSION[$2]}")
    fi
    env "${envs[@]}" WAYLAND_DISPLAY="$WLS" foot --app-id="$1" sleep 600 >/dev/null 2>&1 &
    PIDS+=($!)
    wait_client "$1"
}
# footserver <socket> <session name | ->, footc <socket> <app-id>: one process, many windows
footserver() {
    local -a envs=(-u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID)
    if [ "$2" != - ]; then
        session "$2"
        envs=(-u CLAUDE_CODE_SESSION_ID CLAUDE_PID="${SESSION[$2]}")
    fi
    env "${envs[@]}" WAYLAND_DISPLAY="$WLS" foot --server="$WORK/$1" >/dev/null 2>&1 &
    FOOTSERVER=$!
    PIDS+=($!)
    sleep 0.5
}
footc() {
    env -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID WAYLAND_DISPLAY="$WLS" footclient --server-socket="$WORK/$1" --app-id="$2" sleep 600 >/dev/null 2>&1 &
    PIDS+=($!)
    wait_client "$2"
}
close_client() {
    kill "$(H clients -j | jq -r --arg c "$1" '.[] | select(.class == $c) | .pid')"
    for _ in $(seq 50); do
        H clients -j | jq -e --arg c "$1" 'any(.[]; .class == $c)' >/dev/null || return
        sleep 0.1
    done
}
# agent_ws <session name> <args...>: the desk helper as that session sees it
agent_ws() {
    HYPRLAND_INSTANCE_SIGNATURE=$SIG CLAUDE_PID=${SESSION[$1]} "$AGENT_WS" "${@:2}"
}
# check <name> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        echo "PASS  $1 ($3)"
    else
        echo "FAIL  $1 (expected=$2 actual=$3)"
        FAILS=$((FAILS + 1))
    fi
}

view "$(w 3001)"
spawn plain -
check "T1 window without marker stays where it opens" "$(w 3001)" "$(ws_of plain)"

terminal A tA
spawn a1 A
check "T2 agent window goes under the session's terminal (z-1)" "$(w 2401)" "$(ws_of a1)"
check "T2 view stays" "$(w 3001)" "$(H activeworkspace -j | jq .id)"
check "T2 focus is not taken" tA "$(active)"
spawn a2 A
check "T3 same session: same desk" "$(w 2401)" "$(ws_of a2)"

terminal B tB
spawn b1 B
check "T4 another session of the same terminal cell shares the desk" "$(w 2401)" "$(ws_of b1)"

spawn u1 -
d "hl.dsp.window.move({ workspace = $(w 2401), follow = false, window = \"class:u1\" })"
sleep 0.3
spawn a3 A
check "T5 a window of the user's on the desk: one layer down" "$(w 1801)" "$(ws_of a3)"
spawn b2 B
check "T6 the other session follows to the same new desk" "$(w 1801)" "$(ws_of b2)"

view "$(w 3003)"
d 'hl.dsp.workspace.toggle_special("scratch")'
sleep 0.3
terminal D tD
spawn d1 D
check "T7 terminal on an open special workspace: under the grid workspace beneath" "$(w 2403)" "$(ws_of d1)"
check "T7 special view stays" special:scratch "$(H monitors -j | jq -r '.[0].specialWorkspace.name')"
check "T7 focus is not taken" tD "$(active)"
d 'hl.dsp.workspace.toggle_special("scratch")'
sleep 0.3

view "$(w 3006)"
spawn agent-browser -
check "T8 agent-browser without a session: under the viewed workspace" "$(w 2406)" "$(ws_of agent-browser)"
agent_ws A browser
sleep 0.3
check "T9 agent-ws browser moves the browser to that session's desk" "$(w 1801)" "$(ws_of agent-browser)"
# A slot is the desk's workspace id on the first monitor
check "T9 the browser's desk is recorded" "$(w 1801)" "$(awk '$1 == "class:agent-browser" { print $2 }' "$STATE")"

# The old bottom layer (z = -5): the grid has no bottom any more, the desk is one layer down
view "$(w 10)"
terminal I tI
spawn i1 I
check "T10 terminal on what used to be the bottom layer: still one layer down" "$(e -1 0 -6)" "$(ws_of i1)"

view "$(w 3007)"
footserver g.sock G
footc g.sock g1
check "T11 marker read from the window's process, no terminal: under the view" "$(w 2407)" "$(ws_of g1)"
d "hl.dsp.window.move({ workspace = $(w 3007), follow = false, window = \"class:g1\" })"
sleep 0.3
footc g.sock g2
check "T11 another window of the same process joins it" "$(w 3007)" "$(ws_of g2)"

view "$(w 3008)"
footserver s.sock -
footc s.sock s1
footc s.sock s2
SESSION[S]=$(pgrep -P "$FOOTSERVER" -x sleep | head -1)
view "$(w 3009)"
spawn x1 S
check "T12 terminal process with several windows, none remembered: under the view" "$(w 2409)" "$(ws_of x1)"
session S2
echo "pid:${SESSION[S2]} $(addr_of s1)" >>"$STATE-terminals"
spawn y1 S2
check "T13 the remembered terminal window wins over the ambiguity" "$(w 2408)" "$(ws_of y1)"

spawn ruled R
check "T14 static rule to a hidden special workspace wins" special:ruled \
    "$(H clients -j | jq -r '[.[] | select(.class == "ruled")][0].workspace.name')"

MON1=$(H monitors -j | jq -r '.[0].name')
H output create headless >/dev/null
sleep 0.8
MON2=$(H monitors -j | jq -r --arg m "$MON1" '.[] | select(.name != $m) | .name' | head -1)
H eval "require('custom.desk_coords').monitors = { ['$MON1'] = 0, ['$MON2'] = 1 }" >/dev/null
SPAN=134217728
H eval "hl.workspace_rule({ workspace = 'r[1-$SPAN]', monitor = '$MON1' })" >/dev/null
H eval "hl.workspace_rule({ workspace = 'r[$((SPAN + 1))-$((SPAN * 2))]', monitor = '$MON2' })" >/dev/null
# The terminal sits on the second monitor (its desk (-1, 0, 0) is shown there) while the focus, and so the new
# window, stays on the first one.
d "hl.dsp.focus({ monitor = \"$MON2\" })"
view "$(w 3210)"
view "$(w 3009)"
terminal H tH
d "hl.dsp.window.move({ workspace = $(w 3210), follow = false, window = \"class:tH\" })"
sleep 0.3
spawn h1 H
check "T15 terminal on the second monitor: under it, with that monitor's offset" "$(w 2610)" "$(ws_of h1)"
check "T16 the desk follows the terminal's monitor, not the focused one" "$MON2" "$(mon_of h1)"

d 'hl.dsp.focus({ window = "class:d1" })'
sleep 0.3
check "T17 routed window can be focused later" d1 "$(active)"

check "T18 desk file lives in the nested instance" yes "$([ -f "$STATE" ] && echo yes || echo no)"
view "$(w 3012)"
terminal K tK
CONTEXT=$(echo '{"source":"startup"}' | agent_ws K hook session-start | jq -r '.hookSpecificOutput.additionalContext // "-"')
check "T19 SessionStart hook reserves the desk under the terminal and names it" \
    "workspace $(w 2412) на $MON1, workspace $(w 2612) на $MON2" \
    "$(grep -o "workspace $(w 2412) на [^,]*, workspace $(w 2612) на [^ ]*" <<<"$CONTEXT")"
view "$(w 3013)"
spawn k1 K
check "T20 the first window goes to the reserved desk" "$(w 2412)" "$(ws_of k1)"
check "T21 agent-ws --json: desk workspace on the monitor" "$(w 2412)" \
    "$(agent_ws K --json | jq --arg m "$MON1" '.workspaces[] | select(.monitor == $m) | .workspace')"
check "T21 agent-ws --json: the session's windows" k1 "$(agent_ws K --json | jq -r '[.windows[].class] | join(",")')"
agent_ws K show >/dev/null
sleep 0.3
check "T22 agent-ws show switches the view to the desk" "$(w 2412)" "$(H activeworkspace -j | jq .id)"
echo '{"reason":"clear"}' | agent_ws K hook session-end
check "T23 /clear keeps the desk" "$(w 2412)" \
    "$(agent_ws K --json 2>/dev/null | jq --arg m "$MON1" '.workspaces[] | select(.monitor == $m) | .workspace')"
echo '{"reason":"prompt_input_exit"}' | agent_ws K hook session-end
agent_ws K --json >/dev/null 2>&1
check "T24 session end releases the desk" 1 "$?"

grep -iE 'lua.*(error|fail)|error.*lua' "$LOG" | head -5
echo "failures: $FAILS"
[ "$FAILS" -eq 0 ]
