import qs.services
import QtQuick
import Quickshell
import Quickshell.Io

// Checks the desk coordinate codec of services/HyprlandData.qml against the table shared
// with the plugin and the Lua side. Not part of the shell; run by
// hypr/hypr-wssync-plugin/tests/coords/run.sh as `COORDS_TSV=... qs -p desk-coords-test.qml`.
ShellRoot {
    FileView {
        path: Quickshell.env("COORDS_TSV")
        blockLoading: true
        onLoaded: {
            let rows = 0, bad = 0;
            for (const line of text().split("\n")) {
                const f = line.split("\t").map(Number);
                if (f.length !== 5 || f.some(isNaN))
                    continue;
                rows++;
                const [monitor, x, y, z, id] = f;
                const desk = HyprlandData.deskOf(id);
                if (HyprlandData.deskId(monitor, x, y, z) !== id || !desk || desk.monitor !== monitor || desk.x !== x || desk.y !== y || desk.z !== z) {
                    if (++bad <= 5)
                        console.log(`mismatch: ${monitor} ${x} ${y} ${z} -> ${id}, got ${HyprlandData.deskId(monitor, x, y, z)} / ${JSON.stringify(desk)}`);
                }
            }
            const strip = [
                HyprlandData.toLocalWorkspaceId(HyprlandData.deskId(0, 0, 0, 0)) === 11,
                HyprlandData.toLocalWorkspaceId(HyprlandData.deskId(0, -10, 4, -2)) === 1,
                HyprlandData.workspaceIdForMonitor(1, "DP-1", -2, 4) === HyprlandData.deskId(0, -10, 4, -2),
                HyprlandData.workspaceIdForMonitor(11, "HDMI-A-1", 0, 0) === 134217729,
                HyprlandData.stripGroup(-5, 10) === -1 && HyprlandData.stripIndexInGroup(-5, 10) === 4,
                HyprlandData.deskOf(0) === null && HyprlandData.deskOf(-1337) === null && HyprlandData.deskOf(3 * 134217728 + 1) === null,
                HyprlandData.deskId(0, 256, 0, 0) === 0,
            ];
            bad += strip.filter(ok => !ok).length;
            console.log(`QML: ${rows} rows, ${bad} mismatches (strip helpers ${JSON.stringify(strip)})`);
            Qt.exit(bad === 0 && rows > 0 ? 0 : 1);
        }
        onLoadFailed: error => {
            console.log("cannot read the table:", error);
            Qt.exit(2);
        }
    }
}
