#!/usr/bin/env bash
# One-off migration of a running session from the 20 x 10 x 11 grid (workspace id = layer * 600 +
# monitor offset + cell) to desk coordinates (src/coords.hpp). Workspaces are renumbered in place
# with hl.dsp.workspace.change_id, so every window stays where it is and keeps its place in the
# layout; nothing is moved or re-tiled.
#
# Old and new ids overlap (desk 71 of the home layer becomes 145, and 145 was a valid old id), so
# the renumbering goes through temporary ids: old -> TEMP + old, then -> new.
#
# Run it with no hyprwssync loaded: the old plugin would read the new ids as its own, the new one
# the old ids. switch-to-coords.sh does the whole cutover in the right order.
#
# usage: migrate-to-coords.sh [--dry-run | --undo]     acts on $HYPRLAND_INSTANCE_SIGNATURE
#   --undo   back to the old numbering, from the map the migration saved (for a cutover that
#            went wrong: the old plugin has to be loaded again afterwards)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
DRY=0
UNDO=0
[ "${1:-}" = "--dry-run" ] && DRY=1
[ "${1:-}" = "--undo" ] && UNDO=1
TEMP=100000000 # within the first monitor's range, a desk nobody has been to
OLD_MAX=6600   # 600 ids per layer, 11 layers

new_of() { python3 -c "import sys; sys.path.insert(0, '$HERE/tests/coords'); import reference as r; print(r.from_old($1))"; }
desk_of() { python3 -c "import sys; sys.path.insert(0, '$HERE/tests/coords'); import reference as r; m, x, y, z = r.decode($1); print(f'({x}, {y}, {z}) on monitor {m}')"; }
change() {
    local out
    out=$(hyprctl dispatch "hl.dsp.workspace.change_id({ workspace = $1, id = $2 })" 2>&1)
    [ "$out" = "ok" ] || { echo "  change_id $1 -> $2 failed: $out"; return 1; }
}

# New ids near home are small numbers, that is valid old ids too: a second run would renumber
# the desks once more, into nonsense. The marker lives with the Hyprland instance.
MARK=${XDG_RUNTIME_DIR:-/tmp}/hypr/${HYPRLAND_INSTANCE_SIGNATURE:-unknown}/desk-scheme
MAP=$MARK.map # "old new" per migrated workspace

if [ "$UNDO" = 1 ]; then
    [ -f "$MAP" ] || { echo "no migration map ($MAP): nothing to undo"; exit 1; }
    FAILS=0
    # Workspaces made after the migration are not in the map and keep their new ids
    while read -r old new; do
        hyprctl workspaces -j | jq -e --argjson w "$new" 'any(.[]; .id == $w)' >/dev/null || continue
        change "$new" $((TEMP + old)) || FAILS=$((FAILS + 1))
    done <"$MAP"
    while read -r old new; do
        hyprctl workspaces -j | jq -e --argjson w $((TEMP + old)) 'any(.[]; .id == $w)' >/dev/null || continue
        change $((TEMP + old)) "$old" || FAILS=$((FAILS + 1))
    done <"$MAP"
    [ "$FAILS" -eq 0 ] && rm -f "$MARK" "$MAP"
    echo "undone, failures: $FAILS"
    [ "$FAILS" -eq 0 ]
    exit
fi

if [ -f "$MARK" ] && [ "$DRY" = 0 ]; then
    echo "this session is on desk coordinates already ($MARK): refusing to run twice"
    exit 1
fi

mapfile -t OLD < <(hyprctl workspaces -j | jq -r --argjson max "$OLD_MAX" '.[] | select(.id >= 1 and .id <= $max) | .id' | sort -n)
if [ "${#OLD[@]}" -eq 0 ]; then
    echo "no workspaces of the old grid: nothing to migrate"
    [ "$DRY" = 0 ] && mkdir -p "$(dirname "$MARK")" && echo coords >"$MARK"
    exit 0
fi

FAILS=0
declare -A NEW
for id in "${OLD[@]}"; do
    NEW[$id]=$(new_of "$id")
    echo "workspace $id -> ${NEW[$id]}  $(desk_of "${NEW[$id]}")"
done
[ "$DRY" = 1 ] && { echo "dry run: nothing changed"; exit 0; }

for id in "${OLD[@]}"; do
    change "$id" $((TEMP + id)) || FAILS=$((FAILS + 1))
done
for id in "${OLD[@]}"; do
    change $((TEMP + id)) "${NEW[$id]}" || FAILS=$((FAILS + 1))
done

if [ "$FAILS" -eq 0 ]; then
    mkdir -p "$(dirname "$MARK")"
    echo coords >"$MARK"
    for id in "${OLD[@]}"; do echo "$id ${NEW[$id]}"; done >"$MAP"
fi
echo "migrated ${#OLD[@]} workspaces, failures: $FAILS"
[ "$FAILS" -eq 0 ]
