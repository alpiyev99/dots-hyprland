import qs.modules.common
import qs.modules.common.widgets
import qs.services
import Quickshell
import Quickshell.Io

QuickToggleButton {
    id: root
    buttonIcon: "gamepad"
    toggled: toggled

    function suspendInputRemapper() {
        Quickshell.execDetached(["bash", "-c", `input-remapper-control --command hello >/dev/null 2>&1 && input-remapper-control --command stop-all >/dev/null 2>&1 || true`])
    }

    function restoreInputRemapper() {
        Quickshell.execDetached(["bash", "-c", `input-remapper-control --command hello >/dev/null 2>&1 && input-remapper-control --command autoload >/dev/null 2>&1 || true`])
    }

    function unbindMouseDrag() {
        Quickshell.execDetached(["bash", "-c",
            `hyprctl eval 'hl.unbind("SUPER + mouse:272") hl.unbind("SUPER + mouse:274") hl.unbind("SUPER + mouse:273")' >/dev/null 2>&1 || true`])
    }

    onClicked: {
        root.toggled = !root.toggled
        if (root.toggled) {
            root.suspendInputRemapper()
            root.unbindMouseDrag()
            Quickshell.execDetached(["bash", "-c", `hyprctl eval 'hl.config({ animations = { enabled = false }, decoration = { shadow = { enabled = false }, blur = { enabled = false }, rounding = 0 }, general = { gaps_in = 0, gaps_out = 0, border_size = 1, allow_tearing = true } })'`])
        } else {
            root.restoreInputRemapper()
            Quickshell.execDetached(["hyprctl", "reload"])
        }
    }

    Process {
        id: fetchActiveState
        running: true
        command: ["bash", "-c", `test "$(hyprctl getoption animations:enabled -j | jq ".int")" -ne 0`]
        onExited: (exitCode, exitStatus) => {
            root.toggled = exitCode !== 0 // Inverted because enabled = nonzero exit
        }
    }
    StyledToolTip {
        text: Translation.tr("Game mode")
    }
}
