#!/usr/bin/env bash
# Keep the headless "moonlight" wl_output registered LAST, so SDL clients
# (Dota 2 and friends) enumerate DP-1 as display #1.
#
# Wayland exposes no setting for display order: clients see outputs in the order
# the compositor created the wl_output globals. Nothing in monitors.conf or
# Hyprland pins this. When DP-1 drops and re-registers -- DP link loss when the
# monitor sleeps, or a `hyprctl reload` -- its global is recreated AFTER
# moonlight's, and DP-1 silently becomes display #2 for every client started
# from then on.
#
# This watcher listens for monitor hotplug on Hyprland's socket2 and re-creates
# the moonlight output whenever a real monitor has re-registered ahead of it,
# putting moonlight back at the end of the registry.
#
# Note: clients read the display list once at startup, so a game already running
# when the reorder happens still needs a restart to see the new numbering.

set -uo pipefail

MOON="${MOONLIGHT_OUTPUT:-moonlight}"
MONITORS_LUA="$HOME/.config/hypr/monitors.lua"
FALLBACK_RULE="hl.monitor({ output = \"$MOON\", mode = \"1920x1200@120\", position = \"1585x1440\", scale = 1 })"
DEBOUNCE=15
last_fix=0
# Set when a needed reorder was postponed because a stream was live; the idle
# tick retries until the stream ends. Keeps polling scoped to that window only.
pending=0

log() { printf '%s moonlight-order: %s\n' "$(date +%H:%M:%S)" "$*"; }

resolve_his() {
    export HYPRLAND_INSTANCE_SIGNATURE="${HYPRLAND_INSTANCE_SIGNATURE:-$(ls -t "/run/user/$(id -u)/hypr/" 2>/dev/null | head -1)}"
    SOCK="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hypr/${HYPRLAND_INSTANCE_SIGNATURE}/.socket2.sock"
}

# A Moonlight client streaming right now? Then never touch the output.
# Mirrors the conservative check in qs-remove-moonlight.sh: a failed/timed-out
# GPU query counts as "might be streaming".
streaming() {
    local pid sess
    pid=$(pgrep -x sunshine | head -1)
    [ -n "$pid" ] || return 1
    sess=$(timeout 3 nvidia-smi encodersessions 2>/dev/null | awk '{print $3}')
    [ -z "$sess" ] && return 0
    grep -qx "$pid" <<<"$sess"
}

# moonlight's wl_output global older than a real monitor's => wrong order.
# Headless outputs advertise an empty description; real monitors never do.
needs_reorder() {
    local info parsed moon_name real_min
    info=$(timeout 5 wayland-info 2>/dev/null) || return 1
    parsed=$(awk '
        /interface: .wl_output./ { n=$0; sub(/.*name:[ \t]*/,"",n); gsub(/[^0-9]/,"",n); cur=n; have=1; next }
        have && /description:/   { d=$0; sub(/^[ \t]*description:[ \t]*/,"",d); print cur "|" d; have=0 }
    ' <<<"$info")
    [ -n "$parsed" ] || return 1
    moon_name=$(awk -F'|' '$2 == "" { print $1; exit }' <<<"$parsed")
    real_min=$(awk -F'|' '$2 != "" { print $1 }' <<<"$parsed" | sort -n | head -1)
    [ -n "$moon_name" ] && [ -n "$real_min" ] && [ "$moon_name" -lt "$real_min" ]
}

recreate_moonlight() {
    local rule
    rule=$(MONITORS_LUA="$MONITORS_LUA" "$HOME/.config/hypr/custom/scripts/monitor-lua-rule.sh" "$MOON" 2>/dev/null || true)
    timeout 3 hyprctl output remove "$MOON" >/dev/null 2>&1 || true
    # Let Hyprland settle the reflow before re-adding: QuickShell reads NaN
    # monitor sizes mid-reflow (same hazard qs-remove-moonlight.sh guards).
    for _ in $(seq 1 20); do
        timeout 2 hyprctl monitors -j 2>/dev/null \
            | jq -e --arg m "$MOON" 'all(.[]; .name != $m and .width > 0)' >/dev/null 2>&1 && break
        sleep 0.25
    done
    timeout 3 hyprctl output create headless "$MOON" >/dev/null 2>&1 || true
    # Position comes from monitors.lua (nwg-displays output), same as
    # create-moonlight-output.sh, so the layout can never drift.
    timeout 3 hyprctl eval "${rule:-$FALLBACK_RULE}" >/dev/null 2>&1 || true
}

maybe_fix() {
    local now
    now=$(date +%s)
    (( now - last_fix < DEBOUNCE )) && return 0
    # No moonlight output at all -> nothing to order.
    hyprctl monitors 2>/dev/null | grep -q "^Monitor ${MOON} " || return 0
    if streaming; then
        # Never disrupt a live stream. The reload that broke the order usually
        # IS the stream starting, so remember the debt and settle it on a later
        # tick once the stream is over.
        if needs_reorder; then
            pending=1
            log "порядок сбит, но идёт стрим Moonlight — отложено до конца стрима"
        fi
        return 0
    fi
    if ! needs_reorder; then
        pending=0
        return 0
    fi
    log "moonlight зарегистрирован раньше физического монитора, пересоздаю"
    recreate_moonlight
    last_fix=$(date +%s)
    if needs_reorder; then
        pending=1
        log "порядок всё ещё неверный (пересоздание не помогло)"
    else
        pending=0
        log "порядок восстановлен: физический монитор первый"
    fi
}

resolve_his
log "старт, слушаю ${SOCK}"

while :; do
    if [ ! -S "$SOCK" ]; then
        sleep 2
        unset HYPRLAND_INSTANCE_SIGNATURE
        resolve_his
        continue
    fi
    # Process substitution, not a pipe: a pipeline would run the loop in a
    # subshell and silently discard every last_fix/pending update.
    while :; do
        if IFS= read -r -t 30 line; then
            case "$line" in
                monitoradded\>\>*)
                    name=${line#monitoradded>>}
                    # Our own re-add, or a stale event for it: never self-trigger.
                    [ "$name" = "$MOON" ] && continue
                    sleep 1
                    maybe_fix
                    ;;
                configreloaded*)
                    # The actual culprit: Sunshine's start-dp1.sh / start-virtual.sh
                    # run `hyprctl reload` a few seconds after a stream starts, which
                    # re-creates the physical monitor's wl_output global AFTER
                    # moonlight's. A reload can do that without emitting
                    # monitoradded, so this event must be handled on its own.
                    sleep 2
                    maybe_fix
                    ;;
            esac
        else
            # rc > 128 is the read timeout (idle tick); anything else is EOF or
            # a socket error -> break out and reconnect.
            (( $? > 128 )) || break
            # Only poll while we actually owe a fix that a stream postponed;
            # otherwise this stays purely event-driven and never touches outputs
            # at a random moment mid-game.
            (( pending )) && maybe_fix
        fi
    done < <(socat -u "UNIX-CONNECT:$SOCK" - 2>/dev/null)
    sleep 2
done
