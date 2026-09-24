pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland

/**
 * Provides access to some Hyprland data not available in Quickshell.Hyprland.
 */
Singleton {
    id: root
    property var windowList: []
    property var addresses: []
    property var windowByAddress: ({})
    property var workspaces: []
    property var workspaceIds: []
    property var workspaceById: ({})
    property var activeWorkspace: null
    property var monitors: []
    property var layers: ({})

    // Convenient stuff

    // ---- Desk coordinates ----
    // Desks live on an unbounded 3D grid, home is (0, 0, 0): x grows to the right, y downwards
    // (a row further down), z towards the viewer. Every synced monitor shows the same desk.
    //
    //     workspace id = monitor * 2^27 + morton3(zigzag(x), zigzag(y), zigzag(z)) + 1
    //
    // Keep in sync with hypr/hypr-wssync-plugin/src/coords.hpp (the explanation is there) and
    // hypr/custom/desk_coords.lua; hypr-wssync-plugin/tests/coords/coords.tsv checks all three.
    readonly property int deskAxisBits: 9
    readonly property int deskMonitorSpan: 134217728 // 2^27
    readonly property int deskCoordMin: -256
    readonly property int deskCoordMax: 255
    // Index of a synced monitor in the high bits of the id
    readonly property var monitorWorkspaceOffsets: ({
        "DP-1": 0,
        "HDMI-A-1": 1,
        "moonlight": 2,
        "eDP-1": 3,
    })
    readonly property int deskMonitorCount: 4

    function deskZigzag(n) {
        return n >= 0 ? 2 * n : -2 * n - 1;
    }
    function deskUnzigzag(u) {
        return (u & 1) ? -((u + 1) >> 1) : (u >> 1);
    }
    function deskInRange(x, y, z) {
        return x >= deskCoordMin && x <= deskCoordMax && y >= deskCoordMin && y <= deskCoordMax && z >= deskCoordMin && z <= deskCoordMax;
    }

    // Workspace id of desk (x, y, z) on a monitor, given by name or by index; 0 if out of range.
    function deskId(monitor, x, y, z) {
        const index = typeof monitor === "number" ? monitor : (root.monitorWorkspaceOffsets[monitor] ?? 0);
        if (!deskInRange(x, y, z))
            return 0;
        const a = deskZigzag(x), b = deskZigzag(y), c = deskZigzag(z);
        let m = 0;
        for (let i = 0; i < deskAxisBits; i++) {
            m |= ((a >> i) & 1) << (3 * i);
            m |= ((b >> i) & 1) << (3 * i + 1);
            m |= ((c >> i) & 1) << (3 * i + 2);
        }
        return index * deskMonitorSpan + m + 1;
    }

    // { monitor, x, y, z } of a workspace id, null for an id outside the grid
    // (special and named workspaces have negative ids).
    function deskOf(workspaceId) {
        if (workspaceId === undefined || workspaceId === null || workspaceId < 1 || workspaceId > deskMonitorCount * deskMonitorSpan)
            return null;
        const m = (workspaceId - 1) % deskMonitorSpan;
        let a = 0, b = 0, c = 0;
        for (let i = 0; i < deskAxisBits; i++) {
            a |= ((m >> (3 * i)) & 1) << i;
            b |= ((m >> (3 * i + 1)) & 1) << i;
            c |= ((m >> (3 * i + 2)) & 1) << i;
        }
        return { monitor: Math.floor((workspaceId - 1) / deskMonitorSpan), x: deskUnzigzag(a), y: deskUnzigzag(b), z: deskUnzigzag(c) };
    }

    function workspaceOffsetForMonitor(monitorName) {
        const offset = root.monitorWorkspaceOffsets[monitorName];
        return offset === undefined ? 0 : offset;
    }

    function isGridWorkspaceId(workspaceId) {
        return deskOf(workspaceId) !== null;
    }

    // ---- The bar and the flat overview ----
    // They show one row of one layer as a strip of numbered desks, in groups. The number is
    // x + 11: along the home row these are the numbers the desks always had (home is 11, and
    // Super+1..0 are 1..10), and every other row is numbered the same way. It runs on in
    // both directions, so it may be zero or negative far to the left.
    readonly property int deskStripHome: 11
    // z and y of a workspace; the home layer is z = 0
    readonly property int workspaceHomeLayer: 0

    function toLocalWorkspaceId(workspaceId) {
        const desk = deskOf(workspaceId);
        return desk ? desk.x + deskStripHome : deskStripHome;
    }

    function layerForWorkspaceId(workspaceId) {
        return deskOf(workspaceId)?.z ?? 0;
    }

    function rowForWorkspaceId(workspaceId) {
        return deskOf(workspaceId)?.y ?? 0;
    }

    // Floor division and a modulo that stay right for the negative strip numbers
    function stripGroup(localWorkspaceId, groupSize) {
        return Math.floor((localWorkspaceId - 1) / groupSize);
    }
    function stripIndexInGroup(localWorkspaceId, groupSize) {
        return (((localWorkspaceId - 1) % groupSize) + groupSize) % groupSize;
    }

    function workspaceIdForMonitor(localWorkspaceId, monitorName, layer, row) {
        return deskId(monitorName, (localWorkspaceId ?? deskStripHome) - deskStripHome, row ?? 0, layer ?? 0);
    }

    function toplevelsForWorkspace(workspace) {
        return ToplevelManager.toplevels.values.filter(toplevel => {
            const address = `0x${toplevel.HyprlandToplevel?.address}`;
            var win = HyprlandData.windowByAddress[address];
            return win?.workspace?.id === workspace;
        })
    }

    function hyprlandClientsForWorkspace(workspace) {
        return root.windowList.filter(win => win.workspace.id === workspace);
    }

    function clientForToplevel(toplevel) {
        if (!toplevel || !toplevel.HyprlandToplevel) {
            return null;
        }
        const address = `0x${toplevel?.HyprlandToplevel?.address}`;
        return root.windowByAddress[address];
    }

    // Internals

    function updateWindowList() {
        getClients.running = true;
    }

    function updateLayers() {
        getLayers.running = true;
    }

    function updateMonitors() {
        getMonitors.running = true;
    }

    function updateWorkspaces() {
        getWorkspaces.running = true;
        getActiveWorkspace.running = true;
    }

    function updateAll() {
        updateWindowList();
        updateMonitors();
        updateLayers();
        updateWorkspaces();
    }

    function biggestWindowForWorkspace(workspaceId) {
        const windowsInThisWorkspace = HyprlandData.windowList.filter(w => w.workspace.id == workspaceId);
        return windowsInThisWorkspace.reduce((maxWin, win) => {
            const maxArea = (maxWin?.size?.[0] ?? 0) * (maxWin?.size?.[1] ?? 0);
            const winArea = (win?.size?.[0] ?? 0) * (win?.size?.[1] ?? 0);
            return winArea > maxArea ? win : maxWin;
        }, null);
    }

    Component.onCompleted: {
        updateAll();
    }

    Connections {
        target: Hyprland

        function onRawEvent(event) {
            // console.log("Hyprland raw event:", event.name);
            if (["openlayer", "closelayer", "screencast"].includes(event.name)) return;
            updateAll()
        }
    }

    Process {
        id: getClients
        command: ["hyprctl", "clients", "-j"]
        stdout: StdioCollector {
            id: clientsCollector
            onStreamFinished: {
                root.windowList = JSON.parse(clientsCollector.text)
                let tempWinByAddress = {};
                for (var i = 0; i < root.windowList.length; ++i) {
                    var win = root.windowList[i];
                    tempWinByAddress[win.address] = win;
                }
                root.windowByAddress = tempWinByAddress;
                root.addresses = root.windowList.map(win => win.address);
            }
        }
    }

    Process {
        id: getMonitors
        command: ["hyprctl", "monitors", "-j"]
        stdout: StdioCollector {
            id: monitorsCollector
            onStreamFinished: {
                root.monitors = JSON.parse(monitorsCollector.text);
            }
        }
    }

    Process {
        id: getLayers
        command: ["hyprctl", "layers", "-j"]
        stdout: StdioCollector {
            id: layersCollector
            onStreamFinished: {
                root.layers = JSON.parse(layersCollector.text);
            }
        }
    }

    Process {
        id: getWorkspaces
        command: ["hyprctl", "workspaces", "-j"]
        stdout: StdioCollector {
            id: workspacesCollector
            onStreamFinished: {
                var rawWorkspaces = JSON.parse(workspacesCollector.text);
                // Filter out invalid workspace ids (e.g. lock-screen temp workspace 2147483647 - N)
                root.workspaces = rawWorkspaces.filter(ws => root.isGridWorkspaceId(ws.id));
                let tempWorkspaceById = {};
                for (var i = 0; i < root.workspaces.length; ++i) {
                    var ws = root.workspaces[i];
                    tempWorkspaceById[ws.id] = ws;
                }
                root.workspaceById = tempWorkspaceById;
                root.workspaceIds = root.workspaces.map(ws => ws.id);
            }
        }
    }

    Process {
        id: getActiveWorkspace
        command: ["hyprctl", "activeworkspace", "-j"]
        stdout: StdioCollector {
            id: activeWorkspaceCollector
            onStreamFinished: {
                root.activeWorkspace = JSON.parse(activeWorkspaceCollector.text);
            }
        }
    }
}
