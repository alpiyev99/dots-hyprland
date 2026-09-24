#!/usr/bin/env bash
# The desk coordinate codec exists three times: C++ (the plugin), JS (Quickshell) and Lua (the
# Hyprland config). All three are checked against coords.tsv, which reference.py generates.
#
# usage: tests/coords/run.sh            expects every line to report 0 mismatches
#        tests/coords/run.sh --regen    rewrite coords.tsv from reference.py first
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../../.." && pwd)
TABLE=$HERE/coords.tsv
FAILS=0

[ "${1:-}" = "--regen" ] && python3 "$HERE/reference.py" >"$TABLE"

if python3 "$HERE/reference.py" 2>/dev/null | cmp -s - "$TABLE"; then
    echo "reference: coords.tsv is up to date"
else
    echo "reference: coords.tsv differs from reference.py (run with --regen)"
    FAILS=$((FAILS + 1))
fi

BIN=$(mktemp)
trap 'rm -f "$BIN"' EXIT
if g++ -std=c++23 -O1 -Wall -Wextra -o "$BIN" "$HERE/check_cpp.cpp"; then
    "$BIN" "$TABLE" || FAILS=$((FAILS + 1))
else
    echo "C++: does not compile"
    FAILS=$((FAILS + 1))
fi

LUA=$(command -v lua || command -v lua5.4 || true)
if [ -n "$LUA" ]; then
    "$LUA" "$HERE/check_lua.lua" "$REPO/hypr/custom/desk_coords.lua" "$TABLE" || FAILS=$((FAILS + 1))
else
    echo "Lua: no interpreter found, skipped"
fi

if command -v qs >/dev/null; then
    OUT=$(COORDS_TSV=$TABLE timeout 40 qs -p "$REPO/quickshell/ii/desk-coords-test.qml" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -o 'QML: .*')
    echo "${OUT:-QML: no result}"
    case "$OUT" in *" 0 mismatches"*) ;; *) FAILS=$((FAILS + 1)) ;; esac
else
    echo "QML: qs not found, skipped"
fi

echo "failures: $FAILS"
[ "$FAILS" -eq 0 ]
