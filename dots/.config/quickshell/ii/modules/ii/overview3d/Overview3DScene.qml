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

// The hyprwssync grid of desks as a 3D space. It has no edges: a desk is a coordinate
// (x, y, z), home is (0, 0, 0) and sits at the origin of the scene (HyprlandData has the codec).
// World units are logical pixels. A desk is the panorama of all synced monitors; desk x grows
// to the right, desk y downwards (world y is up, so a row further down is lower in the
// scene), and a bigger z is closer to the viewer.
Item {
    id: root
    required property var screen
    signal closeRequested
    // A mouse press anywhere in the scene: the overview takes the keyboard back with it
    signal interacted
    // The current desk changed under the open overview (a workspace shortcut)
    signal deskSwitched
    // Set while something else (a dialog) holds the focus: keys do not reach the overview then
    property bool keyboardLost: false

    readonly property HyprlandMonitor monitor: Hyprland.monitorFor(screen)

    // ---- Grid constants (HyprlandData keeps them in sync with the plugin) ----
    // Inside this file a desk is a `layer` (its z) and a `local`: x and y packed into one
    // number, so that a desk stays a pair of plain values, a key is "layer:local", and two
    // desks compare with ===. packCell / cellCol / cellRow are the only ones that know how.
    readonly property int coordMin: HyprlandData.deskCoordMin
    readonly property int coordMax: HyprlandData.deskCoordMax
    readonly property int coordSpan: coordMax - coordMin + 1
    readonly property int homeLayer: 0
    function clampCoord(v) { return Math.max(coordMin, Math.min(coordMax, v)); }
    function packCell(x, y) { return (y - coordMin) * coordSpan + (x - coordMin); }
    function cellCol(local) { return local % coordSpan + coordMin; } // desk x
    function cellRow(local) { return Math.floor(local / coordSpan) + coordMin; } // desk y
    function cellLabel(local) { return `${cellCol(local)}, ${cellRow(local)}`; }
    function inGrid(col, row) { return col >= coordMin && col <= coordMax && row >= coordMin && row <= coordMax; }
    function localOfWorkspace(id) {
        const desk = HyprlandData.deskOf(id);
        return desk ? packCell(desk.x, desk.y) : packCell(0, 0);
    }

    // ---- Panorama of the synced monitors, logical pixels ----
    readonly property var panels: {
        const list = [];
        for (const m of HyprlandData.monitors) {
            if (HyprlandData.monitorWorkspaceOffsets[m.name] === undefined)
                continue;
            const rotated = m.transform % 2 === 1;
            list.push({
                id: m.id,
                name: m.name,
                x: m.x,
                y: m.y,
                width: (rotated ? m.height : m.width) / m.scale,
                height: (rotated ? m.width : m.height) / m.scale,
            });
        }
        return list;
    }
    readonly property real panoLeft: panels.length ? Math.min(...panels.map(p => p.x)) : 0
    readonly property real panoTop: panels.length ? Math.min(...panels.map(p => p.y)) : 0
    readonly property real panoWidth: panels.length ? Math.max(...panels.map(p => p.x + p.width)) - panoLeft : 1920
    readonly property real panoHeight: panels.length ? Math.max(...panels.map(p => p.y + p.height)) - panoTop : 1080
    // The panel of the monitor this overview is shown on: flights start and end framing it
    readonly property var homePanel: panels.find(p => p.name === monitor?.name) ?? panels[0]
        ?? ({ x: 0, y: 0, width: panoWidth, height: panoHeight })

    readonly property real pitchX: panoWidth * 1.15
    readonly property real pitchY: panoHeight * 1.3
    // Layers are a little further apart than the overview distance, so the layer in
    // front of the browsed one is always behind the camera, and the next one is half size
    readonly property real pitchZ: overviewDistance * 1.05

    // ---- Where the user is right now ----
    // The event driven id first; HyprlandData polls hyprctl and lags by a round trip
    readonly property int activeWorkspaceId: {
        const live = monitor?.activeWorkspace?.id;
        if (live !== undefined && HyprlandData.isGridWorkspaceId(live))
            return live;
        return HyprlandData.monitors.find(m => m.id === monitor?.id)?.activeWorkspace?.id ?? 1;
    }
    readonly property int activeLayer: HyprlandData.layerForWorkspaceId(activeWorkspaceId)
    readonly property int activeLocal: localOfWorkspace(activeWorkspaceId)

    function cellX(local) { return cellCol(local) * pitchX; }
    function cellY(local) { return -cellRow(local) * pitchY; }
    function layerZ(layer) { return layer * pitchZ; }
    function localAt(col, row) { return packCell(col, row); }

    // ---- Occupied cells ----
    // deskWindows: "layer:local" -> windows of every synced monitor in that cell
    readonly property var deskWindows: {
        const map = {};
        for (const win of HyprlandData.windowList) {
            const id = win?.workspace?.id;
            if (!win.mapped || win.hidden || !HyprlandData.isGridWorkspaceId(id))
                continue;
            const key = `${HyprlandData.layerForWorkspaceId(id)}:${localOfWorkspace(id)}`;
            if (!map[key])
                map[key] = [];
            map[key].push(win);
        }
        return map;
    }
    readonly property var deskKeys: Object.keys(deskWindows).sort()
    // The layers that hold at least one desk, nearest to the viewer first
    readonly property var deskLayers: [...new Set(deskKeys.map(key => parseInt(key.split(":")[0])))].sort((a, b) => b - a)

    // ---- Thumbnail queue (see Overview3DDesk) ----
    // Windows are captured one at a time, nearest desks first.
    // Capture buffers and the surface of this very window come from the same scarce pool
    // (NVKMS memory). Captures that start right away starve the swapchain: the third frame
    // fails with EGL_BAD_ALLOC and the overview dies. So nothing is captured until the
    // window has presented enough frames to own all of its buffers; after that a failed
    // capture merely leaves a window without a preview.
    readonly property int captureConcurrency: 1
    // A swapchain has its three or four buffers after as many frames; waiting for a dozen
    // only kept the previews away for another tenth of a second
    readonly property bool captureEnabled: swappedFrames >= 4
    property var captureDone: ({})
    readonly property var captureActive: {
        if (!captureEnabled)
            return [];
        const home = pivotTarget; // what the camera looks at is served first
        const pending = [];
        for (const key of deskKeys) {
            const parts = key.split(":");
            const layer = parseInt(parts[0]), local = parseInt(parts[1]);
            const distance = Qt.vector3d(cellX(local), cellY(local), layerZ(layer)).minus(home).length();
            for (const win of deskWindows[key]) {
                if (!captureDone[win.address])
                    pending.push({ address: win.address, distance });
            }
        }
        pending.sort((a, b) => a.distance - b.distance);
        // The desk the overview opens on fills the view at first: its windows are taken all
        // at once, so that it is complete while the opening fade is still playing. Everything
        // else keeps to one capture at a time.
        const activeKey = `${activeLayer}:${activeLocal}`;
        const first = (deskWindows[activeKey] ?? []).filter(win => !captureDone[win.address]).map(win => win.address);
        if (first.length > 0)
            return first.slice(0, 6);
        return pending.slice(0, captureConcurrency).map(entry => entry.address);
    }
    function captureForget(address) {
        if (!captureDone[address])
            return;
        const done = Object.assign({}, captureDone);
        delete done[address];
        captureDone = done;
    }
    function captureFinished(address) {
        if (captureDone[address])
            return;
        const done = Object.assign({}, captureDone);
        done[address] = true;
        captureDone = done;
    }

    // ---- Camera ----
    readonly property real fov: 50
    readonly property real tanHalfFov: Math.tan(fov * Math.PI / 360)
    readonly property real aspect: width / Math.max(1, height)
    // Distance at which a w x h rectangle fills the view
    function fitDistance(w, h) {
        return Math.max(h / 2, w / 2 / aspect) / tanHalfFov;
    }
    readonly property real homeDistance: fitDistance(homePanel.width, homePanel.height)
    readonly property real overviewDistance: fitDistance(pitchX * 3.2, pitchY * 3.2)
    // Where the camera settles on opening, and on coming back to the current desk, as a share
    // of overviewDistance. Kept apart from it because that one also sets the spacing of the
    // layers (pitchZ): opening closer or further must not squash the scene. 0.6 and 0.8 were
    // tried and found too close.
    readonly property real openDistance: overviewDistance * 1.0
    readonly property real minDistance: homeDistance * 0.55

    // Offset of the home panel centre from the cell centre
    readonly property real homeOffsetX: homePanel.x - panoLeft + homePanel.width / 2 - panoWidth / 2
    readonly property real homeOffsetY: -(homePanel.y - panoTop + homePanel.height / 2 - panoHeight / 2)

    // Blender-style viewport camera: it orbits a pivot at some distance. The current pose
    // follows the target pose with exponential smoothing.
    property vector3d pivot: Qt.vector3d(0, 0, 0)
    property vector3d pivotTarget: Qt.vector3d(0, 0, 0)
    property real dist: 1
    property real distTarget: 1
    property real yaw: 0
    property real pitch: 0
    property real yawTarget: 0
    property real pitchTarget: 0
    property real dim: 0
    readonly property real orbitGain: 0.4 // degrees per pixel
    // Exponential smoothing rates, 1/s: 63 % of the way in 1/rate seconds
    readonly property real followRate: 20 // navigation and the opening pull-back
    readonly property real panGain: 3 // 1 = the scene follows the cursor one to one, too slow for a grid this big
    readonly property real maxPitch: 89
    readonly property real maxDistance: overviewDistance * 8

    // A positive yaw turns the camera left, a positive pitch makes it look up
    function forwardOf(yawDeg, pitchDeg) {
        const p = pitchDeg * Math.PI / 180, y = yawDeg * Math.PI / 180;
        return Qt.vector3d(-Math.cos(p) * Math.sin(y), Math.sin(p), -Math.cos(p) * Math.cos(y));
    }
    readonly property vector3d camForward: forwardOf(yaw, pitch)
    readonly property vector3d camRight: Qt.vector3d(Math.cos(yaw * Math.PI / 180), 0, -Math.sin(yaw * Math.PI / 180))
    readonly property vector3d camUp: camRight.crossProduct(camForward)
    readonly property vector3d camPos: pivot.minus(camForward.times(dist))

    // The layer the pivot sits on
    readonly property int focusLayer: clampCoord(Math.round(pivotTarget.z / pitchZ))

    // Centre of the home panel of a cell
    function cellPivot(layer, local) {
        return Qt.vector3d(cellX(local) + homeOffsetX, cellY(local) + homeOffsetY, layerZ(layer));
    }

    // The grid has no edges; only the range of the coordinates themselves ends it, far
    // beyond anything a camera gets to
    function clampTarget() {
        pivotTarget = Qt.vector3d(
            Math.max(coordMin * pitchX, Math.min(coordMax * pitchX, pivotTarget.x)),
            Math.max(-coordMax * pitchY, Math.min(-coordMin * pitchY, pivotTarget.y)),
            Math.max(coordMin * pitchZ, Math.min(coordMax * pitchZ, pivotTarget.z)));
        distTarget = Math.max(minDistance, Math.min(maxDistance, distTarget));
    }

    // Front view without unwinding the turns already made
    function frontYaw() {
        return Math.round(yawTarget / 360) * 360;
    }

    function reset() {
        selecting = false;
        pivot = pivotTarget = cellPivot(activeLayer, activeLocal);
        dist = homeDistance;
        distTarget = openDistance;
        yaw = yawTarget = pitch = pitchTarget = 0;
        dim = 0;
        hit = null;
        // Opened by Super+Shift+wheel: no pull-back, the camera starts on the desk itself and
        // the notches that opened the overview move it from there, as if the desk had been
        // part of the scene all along
        if (pendingScroll !== 0) {
            distTarget = homeDistance;
            zoomBy(pendingScroll, width / 2, height / 2);
            pendingScroll = 0;
        }
    }
    // Super+Shift+wheel (hypr/custom/keybinds.lua): Hyprland's bind takes the wheel before the
    // overview sees it, so the notches come here through a global shortcut, and they do what
    // the plain wheel does. The ones that arrive before the first pose wait for reset().
    property real pendingScroll: 0
    function scroll(notches) {
        if (!started) {
            pendingScroll += notches;
            return;
        }
        if (selecting)
            return;
        const mx = pointer.containsMouse ? pointer.mouseX : width / 2;
        const my = pointer.containsMouse ? pointer.mouseY : height / 2;
        if (dragKind !== "") {
            dragScroll(notches * 120, mx, my);
            return;
        }
        zoomBy(notches, mx, my);
        hit = pick(mx, my);
    }
    // The first pose needs the real view size, which is not known on completion
    property bool started: false
    // ---- Seamless opening ----
    // Any placeholder shown where a window is about to appear is a flash: grey, wallpaper
    // and dark ones were all tried. So nothing at all is drawn until the windows of the desk
    // the overview opens on have their previews. Until then the user keeps looking at the
    // real desk; the camera frames that desk exactly, so the previews then appear right on
    // top of the windows they show, and only then does the camera pull back.
    property bool ready: false
    readonly property bool activeDeskCaptured: (deskWindows[`${activeLayer}:${activeLocal}`] ?? []).every(win => captureDone[win.address] === true)
    onActiveDeskCapturedChanged: revealIfCaptured()
    onStartedChanged: revealIfCaptured()
    function revealIfCaptured() {
        if (started && activeDeskCaptured)
            ready = true;
    }
    Timer { // A capture that is slow or fails must not keep the overview invisible
        interval: 350
        running: root.started && !root.ready
        onTriggered: root.ready = true
    }
    // Eases the scene in once it is ready. Until then it is drawn at one percent, which is
    // as good as invisible; at exactly zero the scene graph would drop the whole subtree, the
    // previews would never be rendered, and the opening would always wait for the timeout.
    property real reveal: ready ? 1 : 0.01
    Behavior on reveal {
        NumberAnimation {
            duration: 110
            easing.type: Easing.OutCubic
        }
    }

    FrameAnimation {
        running: root.visible
        onTriggered: {
            if (!root.started) {
                if (root.width <= 0 || root.height <= 0)
                    return;
                root.reset();
                root.started = true;
            }
            if (!root.ready) // Hold the opening pose, the pull-back starts with the reveal
                return;
            const k = 1 - Math.exp(-frameTime * root.followRate);
            root.pivot = root.pivot.plus(root.pivotTarget.minus(root.pivot).times(k));
            root.dist += (root.distTarget - root.dist) * k;
            root.yaw += (root.yawTarget - root.yaw) * k;
            root.pitch += (root.pitchTarget - root.pitch) * k;
            root.dim += ((root.selecting ? 0 : 1) - root.dim) * k;
        }
    }

    // ---- Render watchdog ----
    // When VRAM is short the EGL surface is not created (EGL_BAD_ALLOC): the window stays
    // invisible while still holding the keyboard and the pointer. No swapped frames soon
    // after opening means exactly that, so bail out and tell the user why.
    property int swappedFrames: 0
    Connections {
        target: root.Window.window
        function onFrameSwapped() {
            root.swappedFrames++;
        }
    }
    Timer {
        id: watchdog
        interval: 1500
        running: true
        onTriggered: {
            if (root.swappedFrames >= 3)
                return;
            console.warn(`[Overview3D] no frames rendered (${root.swappedFrames}), closing: most likely out of VRAM`);
            Quickshell.execDetached(["notify-send", "-a", "Shell", "-u", "critical",
                Translation.tr("3D overview could not be drawn"),
                Translation.tr("The GPU refused to allocate the window, video memory is most likely full.")]);
            root.closeRequested();
        }
    }

    // ---- Picking: ray from the cursor against the layer planes ----
    // hit: { layer, local, occupied, window } or null
    property var hit: null
    property bool selecting: false

    function rayDirection(mx, my) {
        const nx = (2 * mx / width - 1) * tanHalfFov * aspect;
        const ny = (1 - 2 * my / height) * tanHalfFov;
        const p = pitch * Math.PI / 180, y = yaw * Math.PI / 180;
        // camera space (nx, ny, -1), rotated around X by pitch, then around Y by yaw
        const y1 = ny * Math.cos(p) + Math.sin(p);
        const z1 = ny * Math.sin(p) - Math.cos(p);
        return Qt.vector3d(nx * Math.cos(y) + z1 * Math.sin(y), y1, -nx * Math.sin(y) + z1 * Math.cos(y));
    }

    function windowAt(windows, px, py) {
        let best = null, bestRank = -1;
        for (const win of windows) {
            const x = win.at[0] - panoLeft, y = win.at[1] - panoTop;
            if (px < x || py < y || px > x + win.size[0] || py > y + win.size[1])
                continue;
            const rank = (win.fullscreen ? 2 : 0) + (win.floating ? 1 : 0);
            if (rank > bestRank) {
                best = win;
                bestRank = rank;
            }
        }
        return best;
    }

    function pick(mx, my) {
        const dir = rayDirection(mx, my);
        if (Math.abs(dir.z) < 1e-4)
            return null;
        // The camera may look at the layers from either side, so the nearest hit wins
        let best = null, bestT = Infinity;
        for (const layer of deskLayers) {
            const t = (layerZ(layer) - camPos.z) / dir.z;
            if (t <= minDistance * 0.2 || t >= bestT)
                continue;
            const hx = camPos.x + dir.x * t, hy = camPos.y + dir.y * t;
            const col = Math.round(hx / pitchX), row = Math.round(-hy / pitchY);
            if (!inGrid(col, row))
                continue;
            const px = hx - col * pitchX + panoWidth / 2;
            const py = -(hy + row * pitchY) + panoHeight / 2;
            const onHandle = px >= 0 && px <= handleWidth && py >= -handleHeight && py < 0;
            if (!onHandle && (px < 0 || py < 0 || px > panoWidth || py > panoHeight))
                continue;
            const local = localAt(col, row);
            const windows = deskWindows[`${layer}:${local}`];
            if (!windows)
                continue;
            best = { layer, local, occupied: true, handle: onHandle, px, py, window: onHandle ? null : windowAt(windows, px, py) };
            bestT = t;
        }
        return best;
    }

    // Hover frames get in the way of a click: they go the moment a button is pressed and stay
    // away while the camera flies to the chosen desk. A drag keeps its own frames (drop target,
    // swap target), those are what the drag is aimed with.
    readonly property bool quiet: selecting || (pointer.pressedButtons !== Qt.NoButton && dragKind === "")

    // ---- Live preview ----
    // Only the window the cursor rests on is captured live, never a whole desk
    property string liveAddress: ""
    readonly property string hoveredAddress: (captureEnabled && dragKind === "" && !selecting) ? (hit?.window?.address ?? "") : ""
    onHoveredAddressChanged: {
        liveAddress = "";
        liveDwell.restart();
    }
    Timer {
        id: liveDwell
        interval: 350
        onTriggered: root.liveAddress = root.hoveredAddress
    }

    // ---- Drag and drop ----
    // The tab above the top left corner of a desk drags the whole desk to another cell,
    // a window is dragged to another desk. As in Blender, the dragged thing moves in the plane
    // that faces the camera: seen from the front that is x/y inside a layer, seen from the
    // side it is z, across the layers. It lands in the nearest cell of the 3D grid.
    readonly property real handleWidth: panoHeight * 0.34
    readonly property real handleHeight: panoHeight * 0.11
    property string dragKind: "" // "", "desk" or "window"
    property var dragSource: null // the hit the drag started from
    property real dragDX: 0 // world offset of the dragged thing
    property real dragDY: 0
    property real dragDZ: 0
    property var dropTarget: null // { layer, local, occupied, px, py }
    readonly property string dragKey: dragSource ? `${dragSource.layer}:${dragSource.local}` : ""

    // Where the cursor ray crosses the plane of a layer
    function planePoint(mx, my, layer) {
        const dir = rayDirection(mx, my);
        if (Math.abs(dir.z) < 1e-4)
            return null;
        const t = (layerZ(layer) - camPos.z) / dir.z;
        return t > 0 ? Qt.vector3d(camPos.x + dir.x * t, camPos.y + dir.y * t, layerZ(layer)) : null;
    }

    // The point of the dragged thing that decides where it lands: the centre of a desk,
    // the grabbed point of a window
    readonly property vector3d dragAnchor: {
        if (!dragSource)
            return Qt.vector3d(0, 0, 0);
        if (dragKind === "desk")
            return Qt.vector3d(cellX(dragSource.local), cellY(dragSource.local), layerZ(dragSource.layer));
        return Qt.vector3d(cellX(dragSource.local) - panoWidth / 2 + dragSource.px,
            cellY(dragSource.local) + panoHeight / 2 - dragSource.py, layerZ(dragSource.layer));
    }

    // The cell of the 3D grid nearest to the dragged thing
    property var dragCell: null // { layer, col, row }
    // The cell of the grid nearest to the dragged thing. The grid has no edges, so it is always
    // there: a drag simply carries on into cells that hold nothing yet.
    function snapCell() {
        const x = dragAnchor.x + dragDX, y = dragAnchor.y + dragDY, z = dragAnchor.z + dragDZ;
        const col = Math.round(x / pitchX), row = Math.round(-y / pitchY);
        if (!inGrid(col, row))
            return null;
        return { layer: clampCoord(Math.round(z / pitchZ)), col, row };
    }

    // Another desk under the cursor wins; otherwise the snapped cell, empty or not
    function dropTargetAt(mx, my) {
        const over = pick(mx, my);
        if (over && over.layer === dragLayer && !(over.layer === dragSource.layer && over.local === dragSource.local))
            return over;
        if (!dragCell)
            return null;
        const local = localAt(dragCell.col, dragCell.row);
        return {
            layer: dragCell.layer,
            local,
            occupied: !!deskWindows[`${dragCell.layer}:${local}`],
            px: dragAnchor.x + dragDX - dragCell.col * pitchX + panoWidth / 2,
            py: -(dragAnchor.y + dragDY + dragCell.row * pitchY) + panoHeight / 2,
        };
    }

    // Dropped inside its own desk, a window is arranged rather than sent away: a tiled one
    // swaps places with the window it lands on, a floating one moves by the dragged offset.
    readonly property bool arranging: dragKind === "window" && dropTarget !== null
        && dropTarget.layer === dragSource.layer && dropTarget.local === dragSource.local
    readonly property var swapWindow: {
        if (!arranging || dragSource.window.floating)
            return null;
        // The nearest tiled window within a small reach, so that a drop into the gap between
        // two windows still counts
        let best = null, bestDistance = 48;
        for (const win of deskWindows[dragKey] ?? []) {
            if (win.address === dragSource.window.address || win.floating)
                continue;
            const x = win.at[0] - panoLeft, y = win.at[1] - panoTop;
            const dx = Math.max(x - dropTarget.px, 0, dropTarget.px - (x + win.size[0]));
            const dy = Math.max(y - dropTarget.py, 0, dropTarget.py - (y + win.size[1]));
            const distance = Math.hypot(dx, dy);
            if (distance < bestDistance) {
                best = win;
                bestDistance = distance;
            }
        }
        return best;
    }

    // Guide grid: the cells around the snapped one, along every axis. Only the neighbourhood
    // of the dragged thing is drawn, fading with the distance from it.
    readonly property int gridReachX: 2
    readonly property int gridReachY: 1
    readonly property int gridReachZ: 1
    readonly property var dragGridCells: {
        if (!dragCell)
            return [];
        const cells = [];
        for (let dl = -gridReachZ; dl <= gridReachZ; dl++) {
            const layer = dragCell.layer + dl;
            if (layer < coordMin || layer > coordMax)
                continue;
            for (let dr = -gridReachY; dr <= gridReachY; dr++) {
                const row = dragCell.row + dr;
                for (let dc = -gridReachX; dc <= gridReachX; dc++) {
                    const col = dragCell.col + dc;
                    if (!inGrid(col, row))
                        continue;
                    const local = localAt(col, row);
                    cells.push({
                        layer,
                        local,
                        occupied: !!deskWindows[`${layer}:${local}`],
                        weight: 1 / (1 + Math.abs(dc) * 0.7 + Math.abs(dr) * 0.9 + Math.abs(dl) * 1.1),
                    });
                }
            }
        }
        return cells;
    }
    // The column of layers the z guide lines run through
    readonly property int gridLayerFrom: dragCell ? clampCoord(dragCell.layer - gridReachZ) : 0
    readonly property int gridLayerTo: dragCell ? clampCoord(dragCell.layer + gridReachZ) : 0

    // Where the cursor ray crosses the plane through the grab point that faces the camera
    function viewPlanePoint(mx, my) {
        const dir = rayDirection(mx, my);
        const along = dir.dotProduct(camForward);
        if (along < 1e-4)
            return null;
        return camPos.plus(dir.times(dragOrigin.minus(camPos).dotProduct(camForward) / along));
    }

    function dragStart(source, mx, my) {
        dragSource = source;
        dragKind = source.handle ? "desk" : "window";
        // pick() found it on its layer plane, so that plane is not edge-on here
        dragOrigin = planePoint(mx, my, source.layer)
            ?? Qt.vector3d(cellX(source.local), cellY(source.local), layerZ(source.layer));
        dragDX = dragDY = dragDZ = 0;
        dragLayerOffset = 0;
        dragWheelRest = 0;
        dropTarget = null;
        dragCell = snapCell();
    }
    property var dragOrigin: null

    // While dragging, the layer is chosen with the wheel and with nothing else: one notch, one
    // layer, and the camera travels along so the chosen layer stays framed as it was. It used
    // to follow the tilt of the camera, which made it hard to tell where a thing would land.
    property int dragLayerOffset: 0
    readonly property int dragLayer: dragSource ? clampCoord(dragSource.layer + dragLayerOffset) : 0
    property real dragWheelRest: 0 // touchpads scroll in fractions of a notch
    function dragScroll(angleDelta, mx, my) {
        dragWheelRest += angleDelta;
        const notches = Math.trunc(dragWheelRest / 120);
        if (notches === 0)
            return;
        dragWheelRest -= notches * 120;
        // Wheel up goes into the scene, towards the deeper layers, as the zoom does
        const before = dragLayer;
        dragLayerOffset = clampCoord(dragSource.layer + dragLayerOffset - notches) - dragSource.layer;
        if (dragLayer === before)
            return;
        pivotTarget = Qt.vector3d(pivotTarget.x, pivotTarget.y, pivotTarget.z + (dragLayer - before) * pitchZ);
        clampTarget();
        dragMove(mx, my);
    }

    // The world point under the cursor while dragging: where the cursor ray meets the plane of
    // the chosen layer, so the cell it falls into is the very cell the cursor points at, from
    // any camera angle. A ray that grazes the layers (a side view) cannot be met with them;
    // x and y are then taken from the plane that faces the camera.
    // Measured from the pose the camera is heading to: right after a wheel notch the camera is
    // still travelling to the new layer, and from the pose it is leaving the same cursor
    // points at another cell of that layer, which then stuck until the mouse moved again.
    function dragPointAt(mx, my) {
        const z = layerZ(dragLayer);
        const dir = rayDirection(mx, my);
        if (Math.abs(dir.z) / dir.length() >= 0.3) {
            const eye = pivotTarget.minus(forwardOf(yawTarget, pitchTarget).times(distTarget));
            const t = (z - eye.z) / dir.z;
            if (t > 0)
                return Qt.vector3d(eye.x + dir.x * t, eye.y + dir.y * t, z);
        }
        const inView = viewPlanePoint(mx, my);
        return inView ? Qt.vector3d(inView.x, inView.y, z) : null;
    }

    function dragMove(mx, my) {
        const point = dragPointAt(mx, my);
        if (point) {
            dragDX = point.x - dragOrigin.x;
            dragDY = point.y - dragOrigin.y;
            dragDZ = point.z - dragOrigin.z;
        }
        const cell = snapCell();
        if (cell?.layer !== dragCell?.layer || cell?.col !== dragCell?.col || cell?.row !== dragCell?.row)
            dragCell = cell;
        dropTarget = dropTargetAt(mx, my);
    }

    function dragCancel() {
        dragKind = "";
        dragSource = null;
        dropTarget = null;
        dragCell = null;
        dragDX = dragDY = dragDZ = 0;
        dragLayerOffset = 0;
    }

    // Index of the synced monitor a workspace belongs to
    function monitorIndexOf(workspaceId) {
        return HyprlandData.deskOf(workspaceId)?.monitor ?? 0;
    }
    // Workspace id of a desk of this scene on the monitor with that index
    function workspaceIdOf(monitorIndex, layer, local) {
        return HyprlandData.deskId(monitorIndex, cellCol(local), cellRow(local), layer);
    }

    function moveWindow(win, workspaceId) {
        if (win.workspace.id === workspaceId)
            return;
        Hyprland.dispatch(`hl.dsp.window.move({ workspace = ${workspaceId}, follow = false, window = "address:${win.address}" })`);
    }

    function dragDrop() {
        const source = dragSource, target = dropTarget, kind = dragKind;
        const swapWith = swapWindow, dx = dragDX, dy = dragDY;
        dragCancel();
        if (!source || !target)
            return;
        if (target.layer === source.layer && target.local === source.local) {
            if (kind !== "window")
                return;
            const address = source.window.address;
            if (source.window.floating) // world y grows upwards, screen y downwards
                Hyprland.dispatch(`hl.dsp.window.move({ x = ${Math.round(dx)}, y = ${Math.round(-dy)}, relative = true, window = "address:${address}" })`);
            else if (swapWith)
                Hyprland.dispatch(`hl.dsp.window.swap({ target = "address:${swapWith.address}", window = "address:${address}" })`);
            return;
        }
        if (kind === "window") {
            // Dropped on a monitor panel: that monitor; anywhere else: the monitor it was on
            const panel = panels.find(p => target.px >= p.x - panoLeft && target.px <= p.x - panoLeft + p.width
                && target.py >= p.y - panoTop && target.py <= p.y - panoTop + p.height);
            const index = panel ? HyprlandData.monitorWorkspaceOffsets[panel.name] : monitorIndexOf(source.window.workspace.id);
            moveWindow(source.window, workspaceIdOf(index, target.layer, target.local));
            return;
        }
        // A desk: every window keeps its monitor; an occupied target swaps places with it
        const moving = deskWindows[`${source.layer}:${source.local}`] ?? [];
        const swapped = deskWindows[`${target.layer}:${target.local}`] ?? [];
        for (const win of moving)
            moveWindow(win, workspaceIdOf(monitorIndexOf(win.workspace.id), target.layer, target.local));
        for (const win of swapped)
            moveWindow(win, workspaceIdOf(monitorIndexOf(win.workspace.id), source.layer, source.local));
    }

    // ---- Actions ----
    // Closes the window under the cursor. Nothing under the cursor closes nothing: falling back
    // to the focused window would kill one the user is not even looking at.
    // Zed windows go through the same confirmation as Super+Q outside the overview
    // (hypr/custom/keybinds.lua): Zed itself only asks on Ctrl+Q.
    readonly property var confirmCloseClasses: ["dev.zed.Zed"]
    function closeHovered() {
        const win = dragKind === "" && !selecting ? hit?.window : null;
        if (!win)
            return;
        if (confirmCloseClasses.indexOf(win.class) !== -1)
            Quickshell.execDetached([Quickshell.env("HOME") + "/.config/hypr/custom/scripts/confirm-close-window.sh", win.address]);
        else
            Hyprland.dispatch(`hl.dsp.window.close({ window = "address:${win.address}" })`);
        hit = null;
    }

    // Going to a desk is instant, and free of flicker: the switch is dispatched at once, and the
    // overview hides when Hyprland reports that the workspace has really changed. Hiding in
    // the same event raced the switch, and the old desk flashed for a frame or two.
    property int awaitedWorkspace: -1
    function select(target) {
        if (!target || selecting)
            return;
        selecting = true;
        // Only the desk is switched, the clicked window is not focused: hl.dsp.focus warps the
        // cursor to the middle of the window (cursor:no_warps is off here), and with
        // hyprwssync's strict focus the keyboard follows the window under the cursor anyway,
        // so a forced focus would be gone with the first mouse move.
        Hyprland.dispatch(`hl.plugin.hyprwssync.switch("at ${cellCol(target.local)} ${cellRow(target.local)} ${target.layer}") and hl.dsp.no_op()`);
        awaitedWorkspace = workspaceIdOf(HyprlandData.workspaceOffsetForMonitor(monitor?.name ?? ""), target.layer, target.local);
        if (liveWorkspaceId === awaitedWorkspace)
            closeRequested();
        else
            switchTimeout.restart();
    }
    // Event driven, unlike HyprlandData which polls hyprctl
    readonly property int liveWorkspaceId: monitor?.activeWorkspace?.id ?? -1
    onLiveWorkspaceIdChanged: {
        if (selecting) {
            if (liveWorkspaceId === awaitedWorkspace) {
                switchTimeout.stop();
                closeRequested();
            }
            return;
        }
        followActiveDesk();
    }

    // The workspace shortcuts keep working while the overview is up, they are Hyprland's binds
    // (Ctrl+Super+arrows, Super+1..0, the z layer ones). The scene goes along: the camera flies
    // to the desk that has just become current, keeping its distance and its angle. Not while
    // dragging: the camera must hold still under a drag, and it moves with the wheel then.
    function followActiveDesk() {
        if (!started || !ready || dragKind !== "" || !HyprlandData.isGridWorkspaceId(liveWorkspaceId))
            return;
        pivotTarget = cellPivot(HyprlandData.layerForWorkspaceId(liveWorkspaceId), localOfWorkspace(liveWorkspaceId));
        clampTarget();
        deskSwitched();
    }
    Timer { // Never stay open over a switch that was refused or went unreported
        id: switchTimeout
        interval: 250
        onTriggered: root.closeRequested()
    }

    function flyBy(cols, rowsDown, layers) {
        pivotTarget = Qt.vector3d(pivotTarget.x + cols * pitchX, pivotTarget.y - rowsDown * pitchY, pivotTarget.z + layers * pitchZ);
        clampTarget();
    }

    // Blender's Home: every occupied desk in view
    function frameAll() {
        if (deskKeys.length === 0)
            return;
        let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity, minZ = Infinity, maxZ = -Infinity;
        for (const key of deskKeys) {
            const parts = key.split(":");
            const x = cellX(parseInt(parts[1])), y = cellY(parseInt(parts[1])), z = layerZ(parseInt(parts[0]));
            minX = Math.min(minX, x); maxX = Math.max(maxX, x);
            minY = Math.min(minY, y); maxY = Math.max(maxY, y);
            minZ = Math.min(minZ, z); maxZ = Math.max(maxZ, z);
        }
        pivotTarget = Qt.vector3d((minX + maxX) / 2, (minY + maxY) / 2, (minZ + maxZ) / 2);
        distTarget = fitDistance(maxX - minX + pitchX, maxY - minY + pitchY) + (maxZ - minZ) / 2;
        clampTarget();
    }

    // Blender's numpad period: back to the desk the user is on
    function frameActive() {
        pivotTarget = cellPivot(activeLayer, activeLocal);
        distTarget = openDistance;
        yawTarget = frontYaw();
        pitchTarget = 0;
    }

    function orbitBy(yawDelta, pitchDelta) {
        yawTarget += yawDelta;
        pitchTarget = Math.max(-maxPitch, Math.min(maxPitch, pitchTarget + pitchDelta));
    }

    // Blender's zoom only shrinks the distance to the pivot, so it crawls and then stalls at
    // the pivot. Here the wheel never hits that wall: the camera always travels at least
    // zoomMinStride along the ray under the cursor, and whatever the distance limits cannot
    // absorb moves the pivot itself (a dolly), forwards through the layers or backwards.
    //
    // One notch of the wheel: the distance shrinks by zoomStep, and the camera travels at
    // least zoomMinStride. Both are half of what they first were: a notch felt like a jump.
    readonly property real zoomStep: 0.894 // sqrt(0.8): two notches make the old one
    readonly property real zoomMinStride: pitchZ * 0.1
    readonly property real dollyStride: pitchZ * 0.25 // Shift + wheel
    function zoomBy(notches, mx, my) {
        const dir = rayDirection(mx, my); // its component along the view is 1
        const wanted = distTarget * Math.pow(zoomStep, notches);
        // How far the camera should travel along the view: positive is forwards
        let travel = distTarget - wanted;
        if (Math.abs(travel) < zoomMinStride * Math.abs(notches))
            travel = zoomMinStride * notches;
        const next = Math.max(minDistance, Math.min(maxDistance, distTarget - travel));
        const zoomed = distTarget - next; // the part an ordinary zoom can take
        // Zoom towards the point under the cursor on the pivot plane. Measured from the pose
        // the camera is heading to, not the one it is still catching up from: fast scrolling
        // would otherwise bend the path.
        const eye = pivotTarget.minus(forwardOf(yawTarget, pitchTarget).times(distTarget));
        const under = eye.plus(dir.times(distTarget));
        pivotTarget = under.plus(pivotTarget.minus(under).times(next / distTarget));
        distTarget = next;
        // The rest carries the pivot along the ray
        pivotTarget = pivotTarget.plus(dir.times(travel - zoomed));
        clampTarget();
    }

    // The desk the pivot is on, for Enter; empty cells cannot be selected
    function centredCell() {
        const col = clampCoord(Math.round((pivotTarget.x - homeOffsetX) / pitchX));
        const row = clampCoord(Math.round(-(pivotTarget.y - homeOffsetY) / pitchY));
        const local = localAt(col, row);
        return deskWindows[`${focusLayer}:${local}`] ? { layer: focusLayer, local, occupied: true, window: null } : null;
    }

    focus: true
    Keys.onPressed: event => {
        const step = (event.modifiers & Qt.ShiftModifier) ? 5 : 1;
        const ctrl = event.modifiers & Qt.ControlModifier;
        const numpad = event.modifiers & Qt.KeypadModifier;
        switch (event.key) {
        case Qt.Key_Escape:
            if (root.dragKind !== "")
                root.dragCancel();
            else
                root.closeRequested();
            break;
        case Qt.Key_Left: case Qt.Key_A: flyBy(-step, 0, 0); break;
        case Qt.Key_Right: case Qt.Key_D: flyBy(step, 0, 0); break;
        case Qt.Key_Up: case Qt.Key_W: flyBy(0, -step, 0); break;
        case Qt.Key_Down: case Qt.Key_S: flyBy(0, step, 0); break;
        case Qt.Key_PageUp: case Qt.Key_E: flyBy(0, 0, -1); break;
        case Qt.Key_PageDown: case Qt.Key_Q: flyBy(0, 0, 1); break;
        case Qt.Key_Home: frameAll(); break;
        case Qt.Key_Period: case Qt.Key_Delete: frameActive(); break;
        case Qt.Key_Plus: case Qt.Key_Equal: zoomBy(1, width / 2, height / 2); break;
        case Qt.Key_Minus: zoomBy(-1, width / 2, height / 2); break;
        // Numpad views, as in Blender: 1 front, 3 side, 7 top (Ctrl: the opposite one), 2/4/6/8 orbit
        case Qt.Key_1: if (!numpad) return; yawTarget = frontYaw() + (ctrl ? 180 : 0); pitchTarget = 0; break;
        case Qt.Key_3: if (!numpad) return; yawTarget = frontYaw() + (ctrl ? -90 : 90); pitchTarget = 0; break;
        case Qt.Key_7: if (!numpad) return; yawTarget = frontYaw(); pitchTarget = ctrl ? maxPitch : -maxPitch; break;
        case Qt.Key_4: if (!numpad) return; orbitBy(-15, 0); break;
        case Qt.Key_6: if (!numpad) return; orbitBy(15, 0); break;
        case Qt.Key_8: if (!numpad) return; orbitBy(0, -15); break;
        case Qt.Key_2: if (!numpad) return; orbitBy(0, 15); break;
        case Qt.Key_Return: case Qt.Key_Enter: case Qt.Key_Space: select(root.hit ?? centredCell()); break;
        default: return;
        }
        event.accepted = true;
    }

    // ---- Backdrop ----
    // The current desk stays in view as the background, dimmed so that the grid in front of it
    // reads clearly. The veil comes in with `dim`, that is once the opening is ready.
    // 0 leaves the desk untouched, 0.88 was the original near-opaque curtain.
    // The blur of the desk underneath is Hyprland's doing: layer rules in hypr/custom/rules.lua
    readonly property real backdropStrength: 0.75
    Rectangle {
        anchors.fill: parent
        color: ColorUtils.transparentize(Appearance.m3colors.m3background, 1 - root.backdropStrength * root.dim)
    }

    View3D {
        id: view
        anchors.fill: parent
        // Not before the first pose is set: that frame would show a camera sitting at the origin
        visible: root.started
        opacity: root.reveal
        environment: SceneEnvironment {
            backgroundMode: SceneEnvironment.Transparent
            // 2x MSAA: the edges of the panels, the frames and the guide lines are staircases
            // without it as soon as the camera is turned. 2x rather than 4x because VRAM is
            // routinely short here (EGL_BAD_ALLOC): this costs about 60 MB for a 2560x1440
            // target, 4x twice that.
            antialiasingMode: SceneEnvironment.MSAA
            antialiasingQuality: SceneEnvironment.Medium
        }
        camera: camera

        PerspectiveCamera {
            id: camera
            position: root.camPos
            eulerRotation: Qt.vector3d(root.pitch, root.yaw, 0)
            fieldOfView: root.fov
            clipNear: 10
            clipFar: root.pitchZ * ((root.deskLayers.length ? root.deskLayers[0] - root.deskLayers[root.deskLayers.length - 1] : 0) + 12) + root.maxDistance
        }

        // Occupied cells
        Repeater3D {
            model: ScriptModel {
                values: root.deskKeys
            }
            delegate: Overview3DDesk {
                required property string modelData
                scene: root
                deskKey: modelData
            }
        }

        // Guide grid around the dragged thing
        Repeater3D {
            model: root.dragGridCells
            delegate: Node {
                id: gridCell
                required property var modelData
                x: root.cellX(modelData.local)
                y: root.cellY(modelData.local)
                z: root.layerZ(modelData.layer) - 1
                Rectangle {
                    x: -root.panoWidth / 2
                    y: -root.panoHeight / 2
                    width: root.panoWidth
                    height: root.panoHeight
                    radius: root.panoHeight * 0.03
                    opacity: gridCell.modelData.weight
                    // An occupied cell already shows its desk: only the outline is added
                    color: gridCell.modelData.occupied ? "transparent" : ColorUtils.transparentize(Appearance.colors.colLayer1, 0.88)
                    border.width: root.panoHeight * 0.006
                    border.color: ColorUtils.transparentize(Appearance.colors.colPrimary, 0.25)

                    StyledText {
                        visible: !gridCell.modelData.occupied
                        anchors.centerIn: parent
                        text: root.cellLabel(gridCell.modelData.local)
                        font.pixelSize: root.panoHeight * 0.2
                        font.weight: Font.DemiBold
                        color: ColorUtils.transparentize(Appearance.colors.colOnLayer1, 0.55)
                    }
                }
            }
        }
        // z guides: four lines through the corners of the snapped cell, across the layers
        Repeater3D {
            model: root.dragCell && root.gridLayerTo > root.gridLayerFrom ? 4 : 0
            delegate: Model {
                required property int index
                readonly property real thickness: root.panoHeight * 0.008
                readonly property real span: root.layerZ(root.gridLayerTo) - root.layerZ(root.gridLayerFrom)
                source: "#Cube" // 100 units a side
                x: (root.dragCell?.col ?? 0) * root.pitchX + (index % 2 ? 0.5 : -0.5) * root.panoWidth
                y: -(root.dragCell?.row ?? 0) * root.pitchY + (index < 2 ? 0.5 : -0.5) * root.panoHeight
                z: (root.layerZ(root.gridLayerTo) + root.layerZ(root.gridLayerFrom)) / 2
                scale: Qt.vector3d(thickness / 100, thickness / 100, span / 100)
                castsShadows: false
                receivesShadows: false
                materials: PrincipledMaterial {
                    baseColor: Appearance.colors.colPrimary
                    lighting: PrincipledMaterial.NoLighting
                    opacity: 0.7
                }
            }
        }

        // A window item cannot leave the plane of its desk, so a dragged window is
        // represented by a ghost that moves freely in 3D
        Node {
            id: dragGhost
            readonly property var win: root.dragKind === "window" ? root.dragSource.window : null
            visible: win !== null
            x: win ? root.cellX(root.dragSource.local) - root.panoWidth / 2 + (win.at[0] - root.panoLeft) + root.dragDX : 0
            y: win ? root.cellY(root.dragSource.local) + root.panoHeight / 2 - (win.at[1] - root.panoTop) + root.dragDY : 0
            z: win ? root.layerZ(root.dragSource.layer) + root.dragDZ + 8 : 0
            Rectangle {
                width: dragGhost.win?.size[0] ?? 0
                height: dragGhost.win?.size[1] ?? 0
                radius: root.panoHeight * 0.012
                color: ColorUtils.transparentize(Appearance.colors.colPrimary, 0.55)
                border.width: root.panoHeight * 0.005
                border.color: Appearance.colors.colPrimary

                StyledImage {
                    readonly property real size: Math.min(parent.width, parent.height) * 0.4
                    anchors.centerIn: parent
                    width: size
                    height: size
                    mipmap: true
                    source: Quickshell.iconPath(AppSearch.guessIcon(dragGhost.win?.class), "image-missing")
                }
            }
        }

        // Hover / drop target and current-cell frames
        Node {
            id: marker
            readonly property var cell: root.dragKind !== "" ? root.dropTarget : root.hit
            visible: cell !== null && !root.quiet
            x: cell ? root.cellX(cell.local) : 0
            y: cell ? root.cellY(cell.local) : 0
            z: cell ? root.layerZ(cell.layer) + 2 : 0
            Rectangle {
                readonly property real grow: root.panoHeight * 0.025
                x: -root.panoWidth / 2 - grow
                y: -root.panoHeight / 2 - grow
                width: root.panoWidth + grow * 2
                height: root.panoHeight + grow * 2
                radius: root.panoHeight * 0.04
                color: "transparent" // a frame only, the desk stays unobscured
                border.width: root.panoHeight * 0.008
                border.color: Appearance.colors.colPrimary
            }
        }
        Node {
            x: root.cellX(root.activeLocal)
            y: root.cellY(root.activeLocal)
            z: root.layerZ(root.activeLayer) + 1
            Rectangle {
                readonly property real grow: root.panoHeight * 0.012
                x: -root.panoWidth / 2 - grow
                y: -root.panoHeight / 2 - grow
                width: root.panoWidth + grow * 2
                height: root.panoHeight + grow * 2
                radius: root.panoHeight * 0.035
                visible: !root.selecting
                opacity: root.dim
                color: "transparent"
                border.width: root.panoHeight * 0.006
                border.color: Appearance.colors.colSecondary
            }
        }
    }

    // ---- Mouse flight ----
    MouseArea {
        id: pointer
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
        property point last
        property real travelled: 0
        readonly property real dragThreshold: 6

        onPositionChanged: mouse => {
            const dx = mouse.x - last.x, dy = mouse.y - last.y;
            last = Qt.point(mouse.x, mouse.y);
            if (root.selecting)
                return;
            if (pressedButtons === Qt.NoButton) {
                root.hit = root.pick(mouse.x, mouse.y);
                return;
            }
            travelled += Math.abs(dx) + Math.abs(dy);
            if (travelled < dragThreshold)
                return;
            if (root.dragKind === "" && pressHit && (pressedButtons & Qt.LeftButton))
                root.dragStart(pressHit, pressPos.x, pressPos.y);
            if (root.dragKind !== "") {
                root.dragMove(mouse.x, mouse.y);
                return;
            }
            const perPixel = 2 * root.dist * root.tanHalfFov / root.height * root.panGain;
            const middle = pressedButtons & Qt.MiddleButton;
            if (middle && (mouse.modifiers & Qt.ControlModifier)) {
                // Ctrl + middle drag: zoom
                root.distTarget *= Math.exp(dy * 0.005);
                root.clampTarget();
            } else if (middle && !(mouse.modifiers & Qt.ShiftModifier)) {
                // Middle drag: orbit around the pivot, the scene turns with the cursor
                root.orbitBy(-dx * root.orbitGain, -dy * root.orbitGain);
            } else {
                // Shift + middle drag, or a left / right drag: pan, the scene follows the cursor
                root.pivotTarget = root.pivotTarget.minus(root.camRight.times(dx * perPixel)).plus(root.camUp.times(dy * perPixel));
                root.clampTarget();
            }
        }
        // What a left press landed on, if it can be dragged: a desk handle or a window
        property var pressHit: null
        property point pressPos

        onPressed: mouse => {
            root.interacted();
            last = pressPos = Qt.point(mouse.x, mouse.y);
            travelled = 0;
            const over = mouse.button === Qt.LeftButton && !root.selecting ? root.pick(mouse.x, mouse.y) : null;
            pressHit = over && (over.handle || over.window) ? over : null;
        }
        onCanceled: root.dragCancel()
        onReleased: mouse => {
            pressHit = null;
            if (root.dragKind !== "") {
                root.dragDrop();
                root.hit = root.pick(mouse.x, mouse.y);
                return;
            }
            if (travelled >= dragThreshold || root.selecting)
                return;
            if (mouse.button === Qt.LeftButton)
                root.select(root.pick(mouse.x, mouse.y));
        }
        onWheel: wheel => {
            if (root.selecting)
                return;
            if (root.dragKind !== "") { // Dragging: the wheel picks the layer instead of zooming
                root.dragScroll(wheel.angleDelta.y, wheel.x, wheel.y);
                return;
            }
            const notches = wheel.angleDelta.y / 120;
            if (wheel.modifiers & Qt.ShiftModifier) {
                // Shift + wheel: push the pivot through the layers along the view
                root.pivotTarget = root.pivotTarget.plus(root.camForward.times(root.dollyStride * notches));
                root.clampTarget();
            } else {
                root.zoomBy(notches, wheel.x, wheel.y);
            }
            root.hit = root.pick(wheel.x, wheel.y);
        }
    }

    // ---- HUD ----
    Rectangle {
        anchors {
            horizontalCenter: parent.horizontalCenter
            bottom: parent.bottom
            bottomMargin: 24
        }
        opacity: root.dim
        implicitWidth: hud.implicitWidth + 32
        implicitHeight: hud.implicitHeight + 16
        radius: Appearance.rounding.full
        color: Appearance.m3colors.m3secondaryContainer

        Row {
            id: hud
            anchors.centerIn: parent
            spacing: 18
            function zText(layer) {
                const z = layer - root.homeLayer;
                return `z ${z > 0 ? "+" : z < 0 ? "−" : ""}${Math.abs(z)}`;
            }
            StyledText {
                // While dragging: where the thing would land, so the layer picked with the wheel reads at a glance
                readonly property var cell: root.dragKind !== "" ? root.dropTarget : root.hit
                text: cell ? `${root.dragKind !== "" ? "→ " : ""}${root.cellLabel(cell.local)} · ${hud.zText(cell.layer)}`
                    : hud.zText(root.dragKind !== "" ? root.dragLayer : root.focusLayer)
                font.pixelSize: Appearance.font.pixelSize.normal
                font.weight: Font.DemiBold
                color: Appearance.m3colors.m3onSecondaryContainer
            }
            StyledText {
                visible: !!root.hit?.window
                text: root.hit?.window?.title ?? ""
                elide: Text.ElideRight
                width: Math.min(implicitWidth, 420)
                font.pixelSize: Appearance.font.pixelSize.normal
                color: Appearance.m3colors.m3onSecondaryContainer
            }
            StyledText {
                visible: root.keyboardLost
                text: Translation.tr("Keyboard is elsewhere · click to take it back")
                font.pixelSize: Appearance.font.pixelSize.small
                font.weight: Font.DemiBold
                color: Appearance.m3colors.m3onSecondaryContainer
                anchors.verticalCenter: parent.verticalCenter
            }
            StyledText {
                text: Translation.tr("Middle drag: orbit · Shift+middle / drag: pan · Wheel: zoom · Drag a window: move or rearrange, wheel while dragging: layer · Desk tab: move desk · Click: go")
                font.pixelSize: Appearance.font.pixelSize.small
                color: ColorUtils.transparentize(Appearance.m3colors.m3onSecondaryContainer, 0.35)
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }
}
