import QtQuick
import qs.modules.common.models.hyprland
import qs.services
import Quickshell

QuickToggleModel {
    id: root
    name: Translation.tr("Game mode")
    toggled: !confOpt.value
    icon: "gamepad"

    readonly property var localAiUnits: ["local-ai_asr.service"]

    function suspendInputRemapper() {
        Quickshell.execDetached(["bash", "-c", `input-remapper-control --command hello >/dev/null 2>&1 && input-remapper-control --command stop-all >/dev/null 2>&1 || true`])
    }

    function restoreInputRemapper() {
        Quickshell.execDetached(["bash", "-c", `input-remapper-control --command hello >/dev/null 2>&1 && input-remapper-control --command autoload >/dev/null 2>&1 || true`])
    }

    function stopLocalAi() {
        Quickshell.execDetached(["systemctl", "stop"].concat(root.localAiUnits))
    }

    function startLocalAi() {
        Quickshell.execDetached(["systemctl", "start"].concat(root.localAiUnits))
    }

    // Disable Super+mouse drag/resize while game mode is on (re-bind on disable).
    // Hyprland 0.56 (Lua-конфиг): keyword недоступен, бинды правим через hyprctl eval.
    function unbindMouseDrag() {
        Quickshell.execDetached(["bash", "-c",
            `hyprctl eval 'hl.unbind("SUPER + mouse:272") hl.unbind("SUPER + mouse:274") hl.unbind("SUPER + mouse:273")' >/dev/null 2>&1 || true`])
    }

    function rebindMouseDrag() {
        Quickshell.execDetached(["bash", "-c",
            `hyprctl eval 'hl.bind("SUPER + mouse:272", hl.dsp.window.drag(), { mouse = true }) hl.bind("SUPER + mouse:274", hl.dsp.window.drag(), { mouse = true }) hl.bind("SUPER + mouse:273", hl.dsp.window.resize(), { mouse = true })' >/dev/null 2>&1 || true`])
    }

    mainAction: () => {
        root.toggled = !root.toggled;
        if (root.toggled) {
            root.suspendInputRemapper()
            root.stopLocalAi()
            root.unbindMouseDrag()
            HyprlandConfig.setMany({
                "animations:enabled": 0,
                "decoration:shadow:enabled": 0,
                "decoration:blur:enabled": 0,
                "general:gaps_in": 0,
                "general:gaps_out": 0,
                "general:border_size": 1,
                "decoration:rounding": 0,
                "general:allow_tearing": 1
            });
        } else {
            root.restoreInputRemapper()
            root.startLocalAi()
            root.rebindMouseDrag()
            HyprlandConfig.resetMany([ //
                "animations:enabled", //
                "decoration:shadow:enabled", //
                "decoration:blur:enabled", //
                "general:gaps_in", //
                "general:gaps_out", //
                "general:border_size", //
                "decoration:rounding", //
                "general:allow_tearing", //
            ]);
        }
    }

    HyprlandConfigOption {
        id: confOpt
        key: "animations:enabled"
    }

    tooltipText: Translation.tr("Game mode")
}
