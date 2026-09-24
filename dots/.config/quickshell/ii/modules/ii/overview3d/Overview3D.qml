import qs
import qs.services
import qs.modules.common
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland

// Fly-through overview of the hyprwssync workspace grid (see Overview3DScene).
Scope {
    id: root

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: panelWindow
            required property var modelData
            screen: modelData
            readonly property HyprlandMonitor monitor: Hyprland.monitorFor(panelWindow.screen)
            // Latched on open: the overview stays on the monitor that had focus
            property bool showHere: false
            readonly property bool active: GlobalStates.overview3dOpen && showHere
            // Closing is a short fade-out, so the window stays up until it has played. Going to a
            // desk closes the same way, but by then Hyprland already shows the new desk behind the
            // overview, so the very same fade is that desk fading in.
            readonly property int fadeDuration: 180
            // Opening fades in, together with the camera pulling back and the backdrop dimming
            readonly property int fadeInDuration: 160
            // Set by hand, not bound to fadeOut.running: a binding would drop to false for an
            // instant between "closed" and "the fade has started", and rebuild the window
            property bool shown: false
            // Created only while shown, so a failed EGL allocation heals on the next open and
            // no surface or swapchain is held in between (see modules/ii/overview/Overview.qml)
            visible: shown
            // A fading overview must not swallow clicks meant for the desk underneath
            mask: Region {
                item: panelWindow.active ? sceneLoader : null
            }

            WlrLayershell.namespace: "quickshell:overview3d"
            WlrLayershell.layer: WlrLayer.Overlay
            // OnDemand + the shared focus grab, as the flat overview does: when the grab is
            // released Hyprland gives the focus back to exactly the window that had it. With
            // Exclusive it picked one from the focus history instead, which could be a window
            // on a special workspace, and that popped the special workspace open.
            WlrLayershell.keyboardFocus: active ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None
            exclusionMode: ExclusionMode.Ignore
            color: "transparent"

            anchors {
                top: true
                bottom: true
                left: true
                right: true
            }

            Connections {
                target: GlobalStates
                function onOverview3dOpenChanged() {
                    panelWindow.showHere = GlobalStates.overview3dOpen && Hyprland.focusedMonitor?.id == panelWindow.monitor?.id;
                    if (panelWindow.showHere)
                        panelWindow.grab();
                }
            }

            // The shared focus grab is what gives the overview the keyboard and what hands the
            // focus back to the right window on close. Something else taking the focus clears
            // it: a confirmation dialog (rofi sits on the same layer and is drawn over the
            // overview), a polkit prompt, a window an application pops up. That must not
            // close the overview, which used to drop the user back on the desk with the dialog.
            // The overview stays, and takes the grab back on the next click inside it.
            property bool grabbed: false
            Timer { // Once Hyprland has settled the focus on the new desk
                id: regrab
                interval: 90
                onTriggered: {
                    if (panelWindow.active && !panelWindow.grabbed)
                        panelWindow.grab();
                }
            }
            function grab() {
                GlobalFocusGrab.addDismissable(panelWindow);
                grabbed = true;
            }
            Connections {
                target: GlobalFocusGrab
                function onDismissed() {
                    panelWindow.grabbed = false;
                }
            }

            onActiveChanged: {
                if (active) {
                    fadeOut.stop();
                    // A fresh window starts transparent; one reopened while it was fading out
                    // (same window, same scene) comes back from wherever that fade had got to
                    if (!shown)
                        sceneLoader.opacity = 0;
                    shown = true;
                    fadeIn.restart();
                } else if (shown) {
                    fadeIn.stop();
                    fadeOut.restart();
                }
            }
            NumberAnimation {
                id: fadeIn
                target: sceneLoader
                property: "opacity"
                to: 1
                duration: panelWindow.fadeInDuration
                easing.type: Easing.OutCubic
            }
            NumberAnimation {
                id: fadeOut
                target: sceneLoader
                property: "opacity"
                to: 0
                duration: panelWindow.fadeDuration
                easing.type: Easing.OutCubic
                onFinished: {
                    if (!panelWindow.active)
                        panelWindow.shown = false;
                }
            }

            // The scene lives exactly as long as the window is shown, not a moment longer.
            // Quickshell creates a fresh QQuickWindow every time a panel becomes visible and
            // reparents the content into it, and a View3D does not survive that move: it
            // segfaults in QQuick3DSceneManager::setWindow. Keeping the scene across openings
            // (to keep the previews) did exactly that on the second open.
            Connections {
                target: root
                function onCloseHoveredRequested() {
                    if (panelWindow.active && sceneLoader.item)
                        sceneLoader.item.closeHovered();
                }
                function onScrollRequested(notches) {
                    if (panelWindow.active && sceneLoader.item)
                        sceneLoader.item.scroll(notches);
                }
            }

            Loader {
                id: sceneLoader
                anchors.fill: parent
                // Bound to the very condition the window is: never one without the other
                active: panelWindow.shown
                opacity: 0 // driven by fadeIn / fadeOut
                focus: true
                sourceComponent: Overview3DScene {
                    screen: panelWindow.screen
                    keyboardLost: panelWindow.active && !panelWindow.grabbed
                    onCloseRequested: GlobalStates.overview3dOpen = false
                    onInteracted: {
                        if (panelWindow.active && !panelWindow.grabbed)
                            panelWindow.grab();
                    }
                    // Switching desks hands the focus to a window of the new desk, which clears
                    // the grab just as a dialog does. Here it was the user's own shortcut, not
                    // something asking for attention, so the overview takes the keyboard back.
                    onDeskSwitched: regrab.restart()
                }
            }
        }
    }

    // Once, not per monitor window
    Connections {
        target: GlobalStates
        function onOverview3dOpenChanged() {
            if (!GlobalStates.overview3dOpen)
                GlobalFocusGrab.dismiss();
        }
    }

    // Every open builds a window, a 3D scene and its captures, every close tears them down.
    // A key held down or hammered would do that many times a second, so requests that come
    // sooner than this after the last change of state are dropped. Closing from inside the
    // overview (Escape, choosing a desk, the focus grab) is not throttled.
    readonly property int minToggleInterval: 350
    property real lastChange: 0
    Connections {
        target: GlobalStates
        function onOverview3dOpenChanged() {
            root.lastChange = Date.now();
        }
    }
    function request(open) {
        if (GlobalStates.overview3dOpen === open || Date.now() - lastChange < minToggleInterval)
            return;
        GlobalStates.overview3dOpen = open;
    }

    IpcHandler {
        target: "overview3d"

        function toggle() {
            root.request(!GlobalStates.overview3dOpen);
        }
        function open() {
            root.request(true);
        }
        function close() {
            GlobalStates.overview3dOpen = false;
        }
    }

    // Super+Q while the overview is up: hypr/custom/keybinds.lua hands the key over, since
    // Hyprland's own bind would close the focused window of the desk underneath instead
    signal closeHoveredRequested
    GlobalShortcut {
        name: "overview3dCloseHovered"
        description: "Closes the window under the cursor in the 3D workspace overview"

        onPressed: root.closeHoveredRequested()
    }

    // Super+Shift+wheel: opens the overview and keeps flying in it, one notch at a time
    // (wheel up goes forwards). Hyprland's bind catches the wheel even over the overview.
    signal scrollRequested(real notches)
    function scrollBy(notches) {
        if (!GlobalStates.overview3dOpen)
            request(true);
        // The scene of a fresh window is created by then; it keeps the notches until its first pose
        if (GlobalStates.overview3dOpen)
            scrollRequested(notches);
    }
    GlobalShortcut {
        name: "overview3dScrollForward"
        description: "Opens the 3D workspace overview and flies forwards"

        onPressed: root.scrollBy(1)
    }
    GlobalShortcut {
        name: "overview3dScrollBackward"
        description: "Opens the 3D workspace overview and flies backwards"

        onPressed: root.scrollBy(-1)
    }

    GlobalShortcut {
        name: "overview3dToggle"
        description: "Toggles the 3D workspace overview"

        onPressed: root.request(!GlobalStates.overview3dOpen)
    }
}
