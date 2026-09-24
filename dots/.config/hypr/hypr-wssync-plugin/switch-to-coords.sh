#!/usr/bin/env bash
# The cutover of a running session from hyprwssync 0.3.x (20 x 10 x 11 grid) to 0.4 (desk
# coordinates). Run it once, right after the branch with the new config and Quickshell code has
# been merged into the checkout the session runs from: from that moment the config and the shell
# speak coordinates while the loaded plugin and the workspace ids still speak the old grid.
#
# Order, and why:
#   1. build the new plugin            nothing is touched while that can still fail
#   2. unload the old plugin           BEFORE its .so is replaced: copying over a loaded plugin and
#                                      unloading it afterwards segfaults Hyprland, windows and all
#   3. install the new .so             by rename, never by copying over the file: an unloaded
#                                      plugin stays mapped in Hyprland, and rewriting its inode in
#                                      place makes the next dlopen/dlsym of that path crash (seen
#                                      in tests/switch-nested.sh). The old one is kept as
#                                      .bak-<version>
#   4. renumber the workspaces         with no plugin loaded: either one would misread the ids
#   5. load the new plugin             from a copy under another file name. Under the name it was
#                                      loaded from before, dlopen hands back the library that is
#                                      still mapped, that is the old code (seen in
#                                      tests/switch-nested.sh). The config keeps naming the usual
#                                      path, which holds the new plugin for the next login; a
#                                      config reload leaves the session copy alone. The copy can
#                                      be deleted after the next login.
#                                      It reads the desks from the ids as they are now.
#   6. forget the agent desks          their file is numbered the old way; sessions reserve anew
# If step 5 fails the workspaces are put back and the old plugin is loaded again.
#
# usage: switch-to-coords.sh [--check]     --check: preconditions and the migration plan only
set -u
set -o pipefail # the steps below are piped through sed for indentation: their status must survive it
HERE=$(cd "$(dirname "$0")" && pwd)
INSTALLED=${HYPRWSSYNC_SO:-$HOME/.local/lib/hyprland/libhyprwssync.so}
BUILD=$HERE/build
CHECK=0
[ "${1:-}" = "--check" ] && CHECK=1

die() { echo "switch-to-coords: $*" >&2; exit 1; }
# Put a plugin file in place under a new inode (see step 3 above)
install_so() { cp -f "$1" "$INSTALLED.new" && mv -f "$INSTALLED.new" "$INSTALLED"; }
# hyprctl exits 0 on errors too: only its words tell
plugin_line() { hyprctl plugin list | grep -A3 '^Plugin hyprwssync' | tr '\n' ' '; }

[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || die "no Hyprland session in the environment"
MARK=$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/desk-scheme
[ -f "$MARK" ] && die "this session is on desk coordinates already"
[ -f "$HERE/src/coords.hpp" ] || die "this checkout has no src/coords.hpp: merge the branch first"
[ -f "$INSTALLED" ] || die "no installed plugin at $INSTALLED"
CUSTOM=${HYPR_CUSTOM_DIR:-$HOME/.config/hypr/custom} # the config the session runs from
grep -q 'desk_coords' "$CUSTOM/general.lua" 2>/dev/null \
    || die "the live config ($CUSTOM/general.lua) is not on desk coordinates yet: merge the branch first"
OLD_LINE=$(plugin_line)
case "$OLD_LINE" in
    *"Version: 0.3"*) ;;
    *"Version: 0.4"*) die "hyprwssync 0.4 is loaded already" ;;
    *) die "hyprwssync 0.3.x is not loaded: $OLD_LINE" ;;
esac
OLD_VERSION=$(sed -n 's/.*Version: \([0-9.]*\).*/\1/p' <<<"$OLD_LINE")

echo "== 1. build"
mkdir -p "$BUILD" # the logs go inside it, where the repository ignores them
cmake -S "$HERE" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release >"$BUILD/cmake.log" 2>&1 || die "cmake failed, see $BUILD/cmake.log"
cmake --build "$BUILD" -j"$(nproc)" >"$BUILD/build.log" 2>&1 || die "the build failed, see $BUILD/build.log"
[ -f "$BUILD/libhyprwssync.so" ] || die "no $BUILD/libhyprwssync.so after the build"
"$HERE/tests/coords/run.sh" >/dev/null 2>&1 || die "the codec check fails (tests/coords/run.sh)"

echo "== migration plan"
"$HERE/migrate-to-coords.sh" --dry-run | sed 's/^/   /'
if [ "$CHECK" = 1 ]; then
    echo "check only: nothing changed. Loaded: hyprwssync $OLD_VERSION; built: $BUILD/libhyprwssync.so"
    exit 0
fi

echo "== 2. unload hyprwssync $OLD_VERSION"
OUT=$(hyprctl plugin unload "$INSTALLED")
[ "$OUT" = "ok" ] || die "unload said: $OUT (nothing was changed)"
[ -z "$(plugin_line)" ] || die "hyprwssync is still listed after the unload (nothing else was changed)"

echo "== 3. install"
cp -f "$INSTALLED" "$INSTALLED.bak-$OLD_VERSION" || die "cannot back the old plugin up"
install_so "$BUILD/libhyprwssync.so" || die "cannot install the new plugin; the old one is at $INSTALLED.bak-$OLD_VERSION"

echo "== 4. renumber the workspaces"
if ! "$HERE/migrate-to-coords.sh" | sed 's/^/   /'; then
    echo "   the renumbering failed: putting things back"
    "$HERE/migrate-to-coords.sh" --undo | sed 's/^/   /'
    install_so "$INSTALLED.bak-$OLD_VERSION"
    hyprctl plugin load "$INSTALLED"
    die "rolled back to hyprwssync $OLD_VERSION. The config and the shell are on coordinates: revert the merge"
fi

echo "== 5. load hyprwssync 0.4"
SESSION_SO=${INSTALLED%.so}-session-$(date +%s)-040.so
cp -f "$BUILD/libhyprwssync.so" "$SESSION_SO" || die "cannot write $SESSION_SO"
OUT=$(hyprctl plugin load "$SESSION_SO")
NEW_LINE=$(plugin_line)
case "$NEW_LINE" in
    *"Version: 0.4"*) echo "   $OUT: $(sed -n 's/.*\(Version: [0-9.]*\).*/\1/p' <<<"$NEW_LINE")" ;;
    *)
        echo "   load said: $OUT; listed: ${NEW_LINE:-nothing}. Putting things back"
        "$HERE/migrate-to-coords.sh" --undo | sed 's/^/   /'
        install_so "$INSTALLED.bak-$OLD_VERSION"
        hyprctl plugin load "$INSTALLED"
        die "rolled back to hyprwssync $OLD_VERSION. The config and the shell are on coordinates: revert the merge"
        ;;
esac

echo "== 6. agent desks"
rm -f "$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/agent-workspaces"
hyprctl dispatch "hl.plugin.hyprwssync.sync() and hl.dsp.no_op()" >/dev/null 2>&1

echo "done: $(hyprctl monitors -j | jq -r '.[] | "\(.name) shows workspace \(.activeWorkspace.id)"' | tr '\n' ';')"
echo "the old plugin is kept at $INSTALLED.bak-$OLD_VERSION"
echo "this session runs $SESSION_SO: delete it after the next login"
