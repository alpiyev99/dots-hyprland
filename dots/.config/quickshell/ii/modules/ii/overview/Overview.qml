import qs
import qs.services
import qs.modules.common
import qs.modules.common.widgets
import Qt.labs.synchronizer
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland

Scope {
    id: overviewScope
    property bool dontAutoCancelSearch: false

    // Окно на мониторе, где сейчас фокус (там и должно открыться меню).
    function activePanel() {
        return overviewVariants.instances.find(w => w.monitorIsFocused)
            ?? overviewVariants.instances[0] ?? null;
    }

    // Побочные эффекты открытия/закрытия должны выполняться ОДИН раз,
    // а не по разу на каждое окно-монитор — поэтому живут на уровне Scope.
    Connections {
        target: GlobalStates
        function onOverviewOpenChanged() {
            if (!GlobalStates.overviewOpen) {
                // Закрытие: вернуть раскладку, что была до открытия поиска
                Quickshell.execDetached(["bash", "-c", "hyprctl switchxkblayout all $(cat /tmp/hypr_search_kb 2>/dev/null || echo 0)"]);
                overviewScope.dontAutoCancelSearch = false;
                GlobalFocusGrab.dismiss();
            } else {
                // Открытие: запомнить текущую раскладку и переключиться на английскую (0 = us)
                Quickshell.execDetached(["bash", "-c", "hyprctl -j devices | jq -r '.keyboards[]|select(.main).active_layout_index' > /tmp/hypr_search_kb; hyprctl switchxkblayout all 0"]);
            }
        }
    }

    Connections {
        target: GlobalFocusGrab
        function onDismissed() {
            GlobalStates.overviewOpen = false;
        }
    }

    Variants {
        id: overviewVariants
        model: Quickshell.screens

        PanelWindow {
            id: panelWindow
            required property var modelData
            screen: modelData
            property string searchingText: ""
            readonly property HyprlandMonitor monitor: Hyprland.monitorFor(panelWindow.screen)
            property bool monitorIsFocused: (Hyprland.focusedMonitor?.id == monitor?.id)
            // Фиксируется в момент открытия: меню держится на мониторе, где был
            // фокус при нажатии, и не прыгает, если фокус мониторов меняется.
            property bool showHere: false
            readonly property bool active: GlobalStates.overviewOpen && showHere
            // Окно создаётся только на время открытия. Раньше оно было всегда создано (visible: true) на каждом
            // мониторе, чтобы EGL-поверхность выделялась один раз. Но при почти полной видеопамяти Nvidia
            // отказывает в буферах (EGL_BAD_ALLOC 0x3003, "Failed to allocate NVKMS memory for GEM object")
            // уже при старте, и такое окно оставалось пустым навсегда: поиск не рисовался до перезапуска.
            // Теперь неудачное выделение лечится следующим открытием, а VRAM не держится впустую.
            visible: panelWindow.active

            WlrLayershell.namespace: "quickshell:overview"
            WlrLayershell.layer: WlrLayer.Top
            WlrLayershell.keyboardFocus: panelWindow.active ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None
            color: "transparent"

            mask: Region {
                item: panelWindow.active ? columnLayout : null
            }

            anchors {
                top: true
                bottom: true
                left: true
                right: true
            }

            Connections {
                target: GlobalStates
                function onOverviewOpenChanged() {
                    if (!GlobalStates.overviewOpen) {
                        panelWindow.showHere = false;
                        searchWidget.disableExpandAnimation();
                    } else {
                        panelWindow.showHere = panelWindow.monitorIsFocused;
                        if (!overviewScope.dontAutoCancelSearch) {
                            searchWidget.cancelSearch();
                        }
                        if (panelWindow.showHere) {
                            GlobalFocusGrab.addDismissable(panelWindow);
                        }
                    }
                }
            }

            implicitWidth: columnLayout.implicitWidth
            implicitHeight: columnLayout.implicitHeight

            function setSearchingText(text) {
                searchWidget.setSearchingText(text);
                searchWidget.focusFirstItem();
            }

            Column {
                id: columnLayout
                visible: panelWindow.active
                anchors {
                    horizontalCenter: parent.horizontalCenter
                    top: parent.top
                }
                spacing: -8

                Keys.onPressed: event => {
                    if (event.key === Qt.Key_Escape) {
                        GlobalStates.overviewOpen = false;
                    } else if (event.key === Qt.Key_Left) {
                        if (!panelWindow.searchingText)
                            Hyprland.dispatch(`hl.plugin.hyprwssync.switch("rel -1") and hl.dsp.no_op()`);
                    } else if (event.key === Qt.Key_Right) {
                        if (!panelWindow.searchingText)
                            Hyprland.dispatch(`hl.plugin.hyprwssync.switch("rel 1") and hl.dsp.no_op()`);
                    }
                }

                SearchWidget {
                    id: searchWidget
                    anchors.horizontalCenter: parent.horizontalCenter
                    Synchronizer on searchingText {
                        property alias source: panelWindow.searchingText
                    }
                }

                Loader {
                    id: overviewLoader
                    anchors.horizontalCenter: parent.horizontalCenter
                    active: panelWindow.active && (Config?.options.overview.enable ?? true)
                    sourceComponent: OverviewWidget {
                        screen: panelWindow.screen
                        visible: (panelWindow.searchingText == "")
                    }
                }
            }
        }
    }

    function toggleClipboard() {
        if (GlobalStates.overviewOpen && overviewScope.dontAutoCancelSearch) {
            GlobalStates.overviewOpen = false;
            return;
        }
        overviewScope.dontAutoCancelSearch = true;
        activePanel()?.setSearchingText(Config.options.search.prefix.clipboard);
        GlobalStates.overviewOpen = true;
    }

    function toggleEmojis() {
        if (GlobalStates.overviewOpen && overviewScope.dontAutoCancelSearch) {
            GlobalStates.overviewOpen = false;
            return;
        }
        overviewScope.dontAutoCancelSearch = true;
        activePanel()?.setSearchingText(Config.options.search.prefix.emojis);
        GlobalStates.overviewOpen = true;
    }

    IpcHandler {
        target: "search"

        function toggle() {
            GlobalStates.overviewOpen = !GlobalStates.overviewOpen;
        }
        function workspacesToggle() {
            GlobalStates.overviewOpen = !GlobalStates.overviewOpen;
        }
        function close() {
            GlobalStates.overviewOpen = false;
        }
        function open() {
            GlobalStates.overviewOpen = true;
        }
        function toggleReleaseInterrupt() {
            GlobalStates.superReleaseMightTrigger = false;
        }
        function clipboardToggle() {
            overviewScope.toggleClipboard();
        }
    }

    GlobalShortcut {
        name: "searchToggle"
        description: "Toggles search on press"

        onPressed: {
            GlobalStates.overviewOpen = !GlobalStates.overviewOpen;
        }
    }
    GlobalShortcut {
        name: "overviewWorkspacesClose"
        description: "Closes overview on press"

        onPressed: {
            GlobalStates.overviewOpen = false;
        }
    }
    GlobalShortcut {
        name: "overviewWorkspacesToggle"
        description: "Toggles overview on press"

        onPressed: {
            GlobalStates.overviewOpen = !GlobalStates.overviewOpen;
        }
    }
    GlobalShortcut {
        name: "searchToggleRelease"
        description: "Launches fuzzel app launcher on release (replaces overview search)"

        onPressed: {
            GlobalStates.superReleaseMightTrigger = true;
        }

        onReleased: {
            if (!GlobalStates.superReleaseMightTrigger) {
                GlobalStates.superReleaseMightTrigger = true;
                return;
            }
            Quickshell.execDetached(["/home/next/.config/hypr/hyprland/scripts/walker-en.sh"]);
        }
    }
    GlobalShortcut {
        name: "searchToggleReleaseInterrupt"
        description: "Interrupts possibility of search being toggled on release. " + "This is necessary because GlobalShortcut.onReleased in quickshell triggers whether or not you press something else while holding the key. " + "To make sure this works consistently, use binditn = MODKEYS, catchall in an automatically triggered submap that includes everything."

        onPressed: {
            GlobalStates.superReleaseMightTrigger = false;
        }
    }
    GlobalShortcut {
        name: "overviewClipboardToggle"
        description: "Toggle clipboard query on overview widget"

        onPressed: {
            overviewScope.toggleClipboard();
        }
    }

    GlobalShortcut {
        name: "overviewEmojiToggle"
        description: "Toggle emoji query on overview widget"

        onPressed: {
            overviewScope.toggleEmojis();
        }
    }
}
