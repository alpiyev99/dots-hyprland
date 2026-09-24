-- Workspace id <-> desk coordinates. Desks live on an unbounded 3D grid, home is (0, 0, 0):
-- x grows to the right, y downwards (a row further down), z towards the viewer.
--
--     id = monitor * 2^27 + morton3(zigzag(x), zigzag(y), zigzag(z)) + 1
--
-- Keep in sync with hypr/hypr-wssync-plugin/src/coords.hpp (the explanation is there) and
-- quickshell/ii/services/HyprlandData.qml; hypr-wssync-plugin/tests/coords/coords.tsv checks
-- all three (tests/coords/run.sh).

local M = {
    axis_bits = 9,
    monitor_span = 1 << 27,
    coord_min = -256,
    coord_max = 255,
    -- Index of a synced monitor in the high bits of the id (SYNC_SET of the plugin)
    monitors = { ["DP-1"] = 0, ["HDMI-A-1"] = 1, ["moonlight"] = 2, ["eDP-1"] = 3 },
    monitor_count = 4,
}

local function zigzag(n)
    return n >= 0 and 2 * n or -2 * n - 1
end

local function unzigzag(u)
    return (u & 1) == 1 and -((u + 1) >> 1) or (u >> 1)
end

function M.in_range(x, y, z)
    return x >= M.coord_min and x <= M.coord_max and y >= M.coord_min and y <= M.coord_max
        and z >= M.coord_min and z <= M.coord_max
end

-- A desk as one number that does not depend on the monitor: its workspace id on monitor 0.
-- nil outside the coordinate range.
function M.slot(x, y, z)
    if not M.in_range(x, y, z) then return nil end
    local a, b, c, m = zigzag(x), zigzag(y), zigzag(z), 0
    for i = 0, M.axis_bits - 1 do
        m = m | (((a >> i) & 1) << (3 * i)) | (((b >> i) & 1) << (3 * i + 1)) | (((c >> i) & 1) << (3 * i + 2))
    end
    return m + 1
end

-- x, y, z of a slot
function M.desk(slot)
    local m, a, b, c = slot - 1, 0, 0, 0
    for i = 0, M.axis_bits - 1 do
        a = a | (((m >> (3 * i)) & 1) << i)
        b = b | (((m >> (3 * i + 1)) & 1) << i)
        c = c | (((m >> (3 * i + 2)) & 1) << i)
    end
    return unzigzag(a), unzigzag(b), unzigzag(c)
end

-- Workspace id of desk (x, y, z) on a monitor, given by name or by index; nil out of range.
function M.encode(monitor, x, y, z)
    local index = type(monitor) == "number" and monitor or M.monitors[monitor] or 0
    local slot = M.slot(x, y, z)
    return slot and index * M.monitor_span + slot
end

-- monitor index, x, y, z of a workspace id; nil for an id outside the grid (special and
-- named workspaces have negative ids).
function M.decode(id)
    if not id or id < 1 or id > M.monitor_count * M.monitor_span then return nil end
    local x, y, z = M.desk((id - 1) % M.monitor_span + 1)
    return (id - 1) // M.monitor_span, x, y, z
end

-- The slot of a workspace id, nil outside the grid
function M.slot_of(id)
    if not id or id < 1 or id > M.monitor_count * M.monitor_span then return nil end
    return (id - 1) % M.monitor_span + 1
end

-- First and last workspace id of a monitor, for the workspace rules
function M.range_of(monitor)
    local index = type(monitor) == "number" and monitor or M.monitors[monitor] or 0
    return index * M.monitor_span + 1, (index + 1) * M.monitor_span
end

return M
