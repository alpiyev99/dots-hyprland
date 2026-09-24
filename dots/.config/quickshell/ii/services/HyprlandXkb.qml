pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.modules.common

/**
 * Exposes the active Hyprland Xkb keyboard layout name and code for indicators.
 *
 * Hyprland keeps a separate xkb group per keyboard device, and `activelayout` events are
 * emitted by every device (including virtual ones: ydotoold, rustdesk, input-remapper),
 * prefixed with the device name. Devices can easily sit in different groups, so only the
 * keyboard Hyprland reports as `main` (the last used one, i.e. the one you actually type
 * with) may drive the indicator. `main` also moves between devices without any event,
 * hence the re-sync below.
 */
Singleton {
    id: root
    // You can read these
    property list<string> layoutCodes: []
    property var cachedLayoutCodes: ({})
    property string currentLayoutName: ""
    property string currentLayoutCode: ""
    // For the service
    property var baseLayoutFilePath: "/usr/share/X11/xkb/rules/base.lst"
    // Keyboard Hyprland currently considers active; events from other devices are ignored
    property string mainKeyboardName: ""
    // Layout index of that keyboard, used as a fallback when base.lst has no matching description
    property int currentLayoutIndex: -1

    function setLayoutName(layoutName) {
        if (!layoutName || layoutName === root.currentLayoutName)
            return;
        root.currentLayoutName = layoutName;

        // Update layout for on-screen keyboard (osk)
        if (Config.options?.osk)
            Config.options.osk.layout = layoutName.split(" (")[0];
    }

    // Re-read which keyboard is active and what it is set to.
    // Debounced, because `switchxkblayout all` emits one event per device.
    function refreshLayouts() {
        refreshTimer.restart();
    }

    Timer {
        id: refreshTimer
        interval: 120
        repeat: false
        onTriggered: {
            if (fetchLayoutsProc.running) {
                refreshTimer.restart();
                return;
            }
            fetchLayoutsProc.running = true;
        }
    }

    // Keyboards can appear (input-remapper, rustdesk, a freshly plugged one) and become the
    // active device without emitting anything, so re-check while an indicator is on screen.
    Timer {
        interval: 10000
        repeat: true
        running: root.layoutCodes.length > 1
        onTriggered: root.refreshLayouts()
    }

    // Update the layout code according to the layout name (Hyprland gives the name not the code)
    onCurrentLayoutNameChanged: root.updateLayoutCode()
    function updateLayoutCode() {
        if (cachedLayoutCodes.hasOwnProperty(currentLayoutName)) {
            root.currentLayoutCode = cachedLayoutCodes[currentLayoutName];
        } else {
            getLayoutProc.running = true;
        }
    }

    // Get the layout code from the base.lst file by grabbing the line with the current layout name
    Process {
        id: getLayoutProc
        command: ["cat", root.baseLayoutFilePath]

        stdout: StdioCollector {
            id: layoutCollector

            onStreamFinished: {
                const lines = layoutCollector.text.split("\n");
                const targetDescription = root.currentLayoutName;
                const foundLine = lines.find(line => {
                    // Skip comment lines and empty lines
                    if (!line.trim() || line.trim().startsWith('!'))
                        return false;

                    // Match layout: (whitespace + ) key + whitespace + description
                    const matchLayout = line.match(/^\s*(\S+)\s+(.+)$/);
                    if (matchLayout && matchLayout[2] === targetDescription) {
                        root.cachedLayoutCodes[matchLayout[2]] = matchLayout[1];
                        root.currentLayoutCode = matchLayout[1];
                        return true;
                    }

                    // Match variant: (whitespace + ) variant + whitespace + key + whitespace + description
                    const matchVariant = line.match(/^\s*(\S+)\s+(\S+)\s+(.+)$/);
                    if (matchVariant && matchVariant[3] === targetDescription) {
                        const complexLayout = matchVariant[2] + matchVariant[1];
                        root.cachedLayoutCodes[matchVariant[3]] = complexLayout;
                        root.currentLayoutCode = complexLayout;
                        return true;
                    }

                    return false;
                });
                // Unknown description: fall back to the code Hyprland itself reports,
                // so the indicator never keeps showing the previous layout.
                if (!foundLine && root.currentLayoutIndex >= 0 && root.currentLayoutIndex < root.layoutCodes.length) {
                    root.currentLayoutCode = root.layoutCodes[root.currentLayoutIndex];
                }
                // console.log("[HyprlandXkb] Found line:", foundLine);
                // console.log("[HyprlandXkb] Layout:", root.currentLayoutName, "| Code:", root.currentLayoutCode);
                // console.log("[HyprlandXkb] Cached layout codes:", JSON.stringify(root.cachedLayoutCodes, null, 2));
            }
        }
    }

    // Find out available layouts, the active keyboard and its current layout
    Process {
        id: fetchLayoutsProc
        running: true
        command: ["hyprctl", "-j", "devices"]

        stdout: StdioCollector {
            id: devicesCollector
            onStreamFinished: {
                let parsedOutput;
                try {
                    parsedOutput = JSON.parse(devicesCollector.text);
                } catch (e) {
                    console.log("[HyprlandXkb] Could not parse hyprctl devices output:", e);
                    return;
                }
                const keyboards = parsedOutput?.keyboards ?? [];
                if (keyboards.length === 0)
                    return;

                // `main` is the keyboard Hyprland routes input from; it can be missing right
                // after startup, in which case any keyboard is a better guess than nothing.
                const hyprlandKeyboard = keyboards.find(kb => kb.main === true) ?? keyboards[0];
                root.mainKeyboardName = hyprlandKeyboard.name ?? "";
                root.layoutCodes = (hyprlandKeyboard.layout ?? "").split(",").map(code => code.trim()).filter(code => code.length > 0);
                root.currentLayoutIndex = hyprlandKeyboard.active_layout_index ?? -1;
                root.setLayoutName(hyprlandKeyboard.active_keymap);
                // console.log("[HyprlandXkb] Fetched | Layouts (multiple: " + (root.layoutCodes.length > 1) + "): "
                //     + root.layoutCodes.join(", ") + " | Active: " + root.currentLayoutName
                //     + " | Keyboard: " + root.mainKeyboardName);
            }
        }
    }

    // Update the layout name when it changes
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name === "activelayout") {
                // Data is "<keyboard name>,<layout name>"
                const dataString = event.data ?? "";
                const separatorIndex = dataString.indexOf(",");
                if (separatorIndex < 0)
                    return;
                const deviceName = dataString.substring(0, separatorIndex);
                const layoutName = dataString.substring(separatorIndex + 1);

                // Other devices may be in another group entirely; only the active one counts
                if (root.mainKeyboardName === "" || deviceName === root.mainKeyboardName)
                    root.setLayoutName(layoutName);

                // Switching also moves `main` around, so re-check who is active now
                root.refreshLayouts();
            } else if (event.name === "configreloaded") {
                // Layout list and per-device groups are reapplied on reload
                root.refreshLayouts();
            }
        }
    }
}
