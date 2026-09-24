pragma ComponentBehavior: Bound
import qs
import qs.services
import qs.modules.common
import qs.modules.common.widgets
import qs.modules.common.functions
import QtQuick
import QtQuick3D
import Quickshell
import Quickshell.Wayland
import Quickshell.Hyprland

// One occupied cell of the grid: a panel per synced monitor and the live windows on them.
Node {
    id: root
    required property var scene
    required property string deskKey // "layer:local"

    readonly property int layer: parseInt(deskKey.split(":")[0])
    readonly property int local: parseInt(deskKey.split(":")[1])
    readonly property var windows: scene.deskWindows[deskKey] ?? []
    readonly property bool isActive: layer === scene.activeLayer && local === scene.activeLocal

    readonly property bool dragged: scene.dragKind === "desk" && scene.dragKey === deskKey
    x: scene.cellX(local) + (dragged ? scene.dragDX : 0)
    y: scene.cellY(local) + (dragged ? scene.dragDY : 0)
    z: scene.layerZ(layer) + (dragged ? scene.dragDZ + 6 : 0)

    readonly property real distance: Qt.vector3d(x, y, z).minus(scene.camPos).length()
    // Panels the camera is about to fly through fade out instead of popping
    readonly property real depth: Qt.vector3d(x, y, z).minus(scene.camPos).dotProduct(scene.camForward)
    readonly property real nearFade: Math.max(0, Math.min(1, (depth - scene.minDistance * 0.25) / (scene.minDistance * 0.5)))
    // Screen pixels per world unit at this desk, 0 when it is out of view: decides how
    // sharp the previews of its windows have to be
    readonly property real pixelsPerUnit: {
        if (depth <= 1)
            return 0;
        const v = Qt.vector3d(x, y, z).minus(scene.camPos);
        const sx = v.dotProduct(scene.camRight) / (depth * scene.tanHalfFov * scene.aspect);
        const sy = v.dotProduct(scene.camUp) / (depth * scene.tanHalfFov);
        if (Math.abs(sx) > 1.4 || Math.abs(sy) > 1.4)
            return 0;
        return scene.height / (2 * depth * scene.tanHalfFov);
    }
    readonly property real farFade: Math.max(0.35, Math.min(1, 1.6 - distance / (scene.pitchZ * 6)))
    visible: nearFade > 0.01

    Item {
        id: desk
        x: -root.scene.panoWidth / 2
        y: -root.scene.panoHeight / 2
        width: root.scene.panoWidth
        height: root.scene.panoHeight
        // The active desk stays solid so that opening and closing match the real screen
        opacity: root.isActive ? Math.max(root.nearFade, 1 - root.scene.dim) : root.nearFade * root.farFade

        Repeater { // Monitor panels
            model: root.scene.panels
            delegate: Rectangle {
                id: panel
                required property var modelData
                x: modelData.x - root.scene.panoLeft
                y: modelData.y - root.scene.panoTop
                width: modelData.width
                height: modelData.height
                radius: root.scene.panoHeight * 0.025
                // On the desk the overview opens on, the panel comes in with the backdrop: solid
                // from the first frame it would black out the bar and the gaps between the
                // windows of the real desk, which is still in plain view underneath
                opacity: root.isActive ? root.scene.dim : 1
                color: Appearance.colors.colSurfaceContainerLow
                border.width: root.scene.panoHeight * 0.003
                border.color: ColorUtils.transparentize(Appearance.m3colors.m3outline, 0.6)
                clip: true

                Image {
                    anchors.fill: parent
                    visible: source != ""
                    source: Config.options.background.wallpaperPath
                    sourceSize.width: 640 // one small shared texture for every panel
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    // A hint of the wallpaper, no more. At half strength it was far brighter than
                    // the windows it stands in for until their previews arrive, and it loads a
                    // moment late: opening the overview flashed the wallpaper into a dark desk.
                    opacity: status === Image.Ready ? 0.14 : 0
                    Behavior on opacity {
                        NumberAnimation {
                            duration: 250
                        }
                    }
                }
            }
        }

        Repeater { // Windows
            model: ScriptModel {
                values: root.windows.map(win => win.address)
            }
            delegate: Item {
                id: window
                required property string modelData
                readonly property var windowData: HyprlandData.windowByAddress[modelData]
                readonly property var toplevel: ToplevelManager.toplevels.values.find(t => `0x${t.HyprlandToplevel?.address}` === modelData) ?? null
                readonly property bool dragged: root.scene.dragKind === "window" && root.scene.dragSource?.window?.address === modelData
                // Tinted: under the cursor, being dragged, or about to swap places with the dragged one
                readonly property bool hovered: dragged || root.scene.swapWindow?.address === modelData
                    || (root.scene.dragKind === "" && !root.scene.quiet && root.scene.hit?.window?.address === modelData)

                x: (windowData?.at[0] ?? 0) - root.scene.panoLeft
                y: (windowData?.at[1] ?? 0) - root.scene.panoTop
                z: (windowData?.floating ? 1 : 0) + (windowData?.fullscreen ? 2 : 0)
                // While dragged it stays put and dims: the scene draws a ghost that follows the cursor
                opacity: dragged ? 0.35 : 1
                width: windowData?.size[0] ?? 0
                height: windowData?.size[1] ?? 0

                // A full-size capture costs two window-sized buffers, and VRAM is routinely short
                // here. So a window is captured only for as long as it takes to squeeze one frame
                // into a small texture, a couple of windows at a time (scene.captureActive).
                // Live only while the cursor rests on this very window (scene.liveAddress)
                readonly property bool isLive: root.scene.liveAddress === modelData
                readonly property bool myTurn: root.scene.captureActive.indexOf(modelData) !== -1
                property bool thumbReady: false

                // Preview resolution follows the size on screen, with a base that keeps far away
                // windows crisp as well: 1600 px from afar, 1920 px closer up, the native size when
                // the window is large in view. A change is
                // a new turn in the capture queue (refreshing); the texture is resized only once
                // the capture has content again, never over an empty source. Moving away or out
                // of view shrinks the preview back, so sharp textures do not pile up in VRAM.
                readonly property int baseWidth: 1600
                // A texture wider than the window itself would only waste VRAM
                readonly property int nativeWidth: Math.max(320, Math.min(2560, Math.round(width)))
                // The smallest step with 2.5 times the pixels the window takes on screen: supersampled
                // and mipmapped, text stays legible at a distance and is never stretched up close.
                // Stepping down waits until the need has halved, so a small zoom out does not
                // cost a capture.
                readonly property int wantWidth: {
                    const needed = Math.min(nativeWidth, width * root.pixelsPerUnit * 2.5);
                    if (needed <= thumbWidth && needed > thumbWidth * 0.5)
                        return thumbWidth;
                    for (const step of [baseWidth, 1920]) {
                        if (step >= needed)
                            return Math.min(step, nativeWidth);
                    }
                    return nativeWidth;
                }
                // Plain values, not bindings: the texture must only ever be resized while the
                // capture has content (see the capture below)
                property int thumbWidth: 1600
                property int pendingWidth: 1600
                property bool refreshing: false
                property int failedWidth: 0 // a size the capture timed out at is not retried in a loop

                Timer { // Debounced: zooming passes through sizes that are not worth a capture
                    interval: 450
                    running: window.thumbReady && !window.refreshing && !window.isLive && window.wantWidth !== window.thumbWidth
                        && window.wantWidth !== window.failedWidth
                    onTriggered: {
                        window.pendingWidth = window.wantWidth;
                        window.refreshing = true;
                        root.scene.captureForget(window.modelData);
                    }
                }

                // A rearranged window changes its shape: the old preview would be stretched over it
                // Only once it has a preview: the size it is given on creation counts as a change
                // too, and made every window be captured a second time shortly after opening,
                // its preview blinking as the texture was redone.
                onWidthChanged: {
                    if (thumbReady)
                        reshoot.restart();
                }
                onHeightChanged: {
                    if (thumbReady)
                        reshoot.restart();
                }
                Timer {
                    id: reshoot
                    interval: 350
                    onTriggered: {
                        if (!window.thumbReady || window.refreshing || window.isLive)
                            return;
                        window.pendingWidth = window.wantWidth;
                        window.refreshing = true;
                        root.scene.captureForget(window.modelData);
                    }
                }

                Rectangle { // Shown until the thumbnail arrives, or if the window cannot be captured
                    anchors.fill: parent
                    radius: root.scene.panoHeight * 0.012
                    // Solid and dark, so the wallpaper never shows where a window is about to
                    // appear; the preview eases in over it rather than popping
                    color: Appearance.colors.colLayer2
                    border.width: 1
                    border.color: ColorUtils.transparentize(Appearance.m3colors.m3outline, 0.7)
                }

                // The capture is never shown directly: the texture below is the only thing drawn.
                // While the desk is hovered the texture is live and sharp; when the hover ends it
                // is squeezed back into a thumbnail first, and only then the capture is released
                // (hold). Releasing first re-rendered the texture from an already empty source,
                // which blanked the window until the next hover.
                property bool hold: false
                Component.onCompleted: {
                    thumbWidth = pendingWidth = Math.min(baseWidth, nativeWidth);
                    hold = window.isLive;
                    root.scene.captureForget(modelData);
                }

                ScreencopyView {
                    id: capture
                    anchors.fill: parent
                    captureSource: (window.isLive || window.hold || (window.myTurn && (!window.thumbReady || window.refreshing))) ? window.toplevel : null
                    live: window.isLive
                    onHasContentChanged: {
                        if (!hasContent || window.isLive)
                            return;
                        if (window.refreshing)
                            window.thumbWidth = window.pendingWidth;
                        thumbnail.scheduleUpdate();
                    }
                }

                onIsLiveChanged: {
                    // Raised when the live capture starts, so that its end leaves no gap
                    // during which the source is already released
                    if (isLive)
                        hold = true;
                    else if (capture.hasContent)
                        thumbnail.scheduleUpdate();
                    else
                        hold = false;
                }

                Timer { // The hold must never outlive a lost update
                    interval: 600
                    running: window.hold && !window.isLive
                    onTriggered: window.hold = false
                }

                ShaderEffectSource {
                    id: thumbnail
                    anchors.fill: parent
                    sourceItem: capture
                    hideSource: true
                    // The first preview eases in instead of popping over the placeholder. Never
                    // exactly 0 before that: the scene graph drops a fully transparent subtree,
                    // the texture would never be rendered, and the preview would never be ready.
                    opacity: (window.thumbReady || (window.isLive && capture.hasContent)) ? 1 : 0.01
                    Behavior on opacity {
                        NumberAnimation {
                            duration: 140
                            easing.type: Easing.OutCubic
                        }
                    }
                    // Previews are mostly drawn smaller than their texture: without mipmaps
                    // text shimmers and breaks up while the camera moves
                    mipmap: true
                    smooth: true
                    live: window.isLive && capture.hasContent
                    readonly property real texWidth: window.isLive ? window.nativeWidth : window.thumbWidth
                    textureSize: Qt.size(texWidth, Math.max(1, Math.round(texWidth * window.height / Math.max(1, window.width))))
                    onScheduledUpdateCompleted: {
                        if (!capture.hasContent)
                            return;
                        if (!window.isLive)
                            window.hold = false;
                        if (!window.thumbReady || window.refreshing) {
                            window.thumbReady = true;
                            window.refreshing = false;
                            root.scene.captureFinished(window.modelData);
                        }
                    }
                }

                Timer { // A window that never delivers a frame must not stall the queue
                    interval: 900
                    running: window.myTurn && (!window.thumbReady || window.refreshing)
                    onTriggered: {
                        if (window.refreshing)
                            window.failedWidth = window.pendingWidth;
                        window.refreshing = false;
                        root.scene.captureFinished(window.modelData);
                    }
                }

                Rectangle { // Hover tint
                    anchors.fill: parent
                    visible: window.hovered
                    color: "transparent" // a frame only, the content stays unobscured
                    border.width: root.scene.panoHeight * 0.004
                    border.color: Appearance.colors.colPrimary
                }

                StyledImage {
                    readonly property bool badge: window.thumbReady || capture.hasContent
                    readonly property real size: Math.min(window.width, window.height) * (badge ? 0.18 : 0.45)
                    // Corner badge over a preview, centred when there is no preview
                    x: badge ? size * 0.2 : (window.width - size) / 2
                    y: badge ? size * 0.2 : (window.height - size) / 2
                    width: size
                    height: size
                    mipmap: true
                    source: Quickshell.iconPath(AppSearch.guessIcon(window.windowData?.class), "image-missing")
                }
            }
        }

        Rectangle { // Tab on the top left corner: the cell number, and the handle that drags the desk
            id: handle
            readonly property bool hot: root.dragged || (root.scene.dragKind === "" && !root.scene.quiet && root.scene.hit?.handle === true
                && root.scene.hit.layer === root.layer && root.scene.hit.local === root.local)
            x: 0
            y: -height
            width: root.scene.handleWidth
            height: root.scene.handleHeight
            topLeftRadius: height * 0.4
            topRightRadius: height * 0.4
            color: hot ? Appearance.colors.colPrimary : root.isActive ? Appearance.colors.colSecondaryContainer : Appearance.colors.colLayer2

            Row {
                anchors.centerIn: parent
                spacing: handle.height * 0.18
                MaterialSymbol {
                    anchors.verticalCenter: parent.verticalCenter
                    text: "drag_indicator"
                    iconSize: handle.height * 0.62
                    color: handle.hot ? Appearance.colors.colOnPrimary : Appearance.colors.colOnLayer2
                }
                StyledText {
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.scene.cellLabel(root.local)
                    font.pixelSize: handle.height * 0.6
                    font.weight: Font.DemiBold
                    color: handle.hot ? Appearance.colors.colOnPrimary : root.isActive ? Appearance.colors.colOnSecondaryContainer : Appearance.colors.colOnLayer2
                }
            }
        }
    }
}
