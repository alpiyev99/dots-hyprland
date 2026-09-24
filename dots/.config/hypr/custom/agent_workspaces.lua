-- Windows opened by AI agents go to the agents' desk under the session's terminal, silently.
--
-- Claude Code exports CLAUDE_PID to everything it runs (Bash, MCP servers, subagents, hooks), so an
-- agent window is recognised by its process environment. The shared agents' browser is started by
-- systemd and is matched by class instead; M.attach points it at the desk of the session that drives
-- it (a Claude Code PreToolUse hook on the Playwright tools runs `agent-ws browser`).
--
-- The desk is one desk of the hyprwssync grid: the one under the session's terminal, same x and y,
-- one layer down (z-1). Every agent started from the same column of desks shares it; only the
-- user's own windows push it down, one layer at a time, and after M.search_layers of those the
-- layers above the terminal are tried. The terminal is the window agent-ws remembered when the session started, else a window of
-- an ancestor process of Claude Code (the active one first, a single one otherwise); without one,
-- and for a class, the workspace the focused monitor shows. A special workspace stands for the grid
-- workspace under it.
--
-- An agent holds its desk while its process lives or its own windows are there, and keeps it while
-- no window of the user's sits on it. More windows of the same process (dialogs, second windows)
-- join the existing one wherever it is now. Windows a static rule already sent to a special
-- workspace are left alone (an open special workspace, where new windows land by default, is not
-- such a rule).
--
-- Desks are kept in $XDG_RUNTIME_DIR/hypr/<instance>/agent-workspaces, read by custom/scripts/agent-ws,
-- whose Claude Code SessionStart hook reserves a desk while the terminal is still the active window:
-- hyprctl eval 'require("custom.agent_workspaces").reserve(<CLAUDE_PID>)'.
--
-- Off switch: hyprctl eval 'require("custom.agent_workspaces").enabled = false'
-- Test: custom/tests/agent-workspaces-nested.sh

-- Desk coordinates and workspace ids: the codec shared with hyprwssync and Quickshell.
local coords = require("custom.desk_coords")

local M = {
    enabled = true,
    -- The grid has no bottom, so the search for a free layer under (then above) the terminal
    -- has to stop somewhere.
    search_layers = 10,
    classes = { ["agent-browser"] = true },
}

local agents = {} -- "pid:<CLAUDE_PID>" | "class:<class>" -> { slot, pid, start, monitor }
local routed = {} -- window address -> true while its initial focus is suppressed

local function state_path()
    local dir, sig = os.getenv("XDG_RUNTIME_DIR"), os.getenv("HYPRLAND_INSTANCE_SIGNATURE")
    if not dir or not sig then return nil end
    return dir .. "/hypr/" .. sig .. "/agent-workspaces"
end

-- Field `n` of /proc/<pid>/stat, counted after the command name: 2 = ppid, 20 = start time.
local function stat_field(pid, n)
    local f = io.open("/proc/" .. pid .. "/stat", "r")
    if not f then return nil end
    local rest = (f:read("a") or ""):match("%) (.*)$")
    f:close()
    if not rest then return nil end
    local i = 0
    for field in rest:gmatch("%S+") do
        i = i + 1
        if i == n then return field end
    end
    return nil
end

-- The start time guards against a reused pid.
local function alive(agent)
    return agent.start ~= nil and stat_field(agent.pid, 20) == agent.start
end

-- agent-ws reads this file and does no decoding of its own: the header carries what turns a slot
-- into a workspace id (monitor index * monitor_span + slot), every line the desk's x, y and z.
local function save()
    local path = state_path()
    local f = path and io.open(path .. ".tmp", "w")
    if not f then return end
    local monitors = {}
    for name, index in pairs(coords.monitors) do monitors[#monitors + 1] = name .. "=" .. index end
    table.sort(monitors)
    f:write(string.format("# scheme=coords monitor_span=%d monitors=%s\n", coords.monitor_span,
        table.concat(monitors, ",")))
    for key, agent in pairs(agents) do
        local x, y, z = coords.desk(agent.slot)
        f:write(string.format("%s %d %s %s %s %d %d %d\n", key, agent.slot, agent.pid or "-", agent.start or "-",
            agent.monitor or "-", x, y, z))
    end
    f:close()
    os.rename(path .. ".tmp", path)
end

local function load()
    local path = state_path()
    local f = path and io.open(path, "r")
    if not f then return end
    -- A file of the scheme before desk coordinates numbers its slots differently: start over.
    local header = f:read("l") or ""
    if not header:find("scheme=coords", 1, true) then
        f:close()
        return
    end
    for line in f:lines() do
        local key, slot, pid, start, monitor = line:match("^(%S+) (%d+) (%S+) (%S+) ?(%S*)")
        if key then
            agents[key] = {
                slot = tonumber(slot),
                pid = tonumber(pid),
                start = start ~= "-" and start or nil,
                monitor = monitor ~= "" and monitor ~= "-" and monitor or nil,
            }
        end
    end
    f:close()
end

-- The terminal window agent-ws remembered when the session started (kitty and Zed run many
-- windows in one process, so their windows cannot be told apart by pid).
local function remembered_terminal(pid)
    local path = state_path()
    local f = path and io.open(path .. "-terminals", "r")
    if not f then return nil end
    local address
    for line in f:lines() do
        local key, addr = line:match("^(%S+) (%S+)$")
        if key == "pid:" .. pid then address = addr end
    end
    f:close()
    return address
end

local function agent_of(w)
    for _, class in ipairs({ w.class or "", w.initial_class or "" }) do
        if M.classes[class] then return "class:" .. class end
    end
    if not w.pid or w.pid <= 0 then return nil end
    local f = io.open("/proc/" .. w.pid .. "/environ", "rb")
    if not f then return nil end
    local pid = ("\0" .. (f:read("a") or "")):match("\0CLAUDE_PID=(%d+)")
    f:close()
    if pid then return "pid:" .. pid, tonumber(pid) end
    return nil
end

-- A slot is a desk of the grid as one number, the same on every synced monitor: its workspace id
-- on monitor 0 (custom/desk_coords.lua).
local function slot_of(id)
    return coords.slot_of(id)
end

-- The column of desks a slot is in: same x and y on every layer.
local function column_of(slot)
    local x, y = coords.desk(slot)
    return x .. ":" .. y
end

local function workspace_of(slot, monitor_name)
    return (coords.monitors[monitor_name] or 0) * coords.monitor_span + slot
end

local function view_layer(monitor)
    local active = monitor and monitor.active_workspace
    local slot = active and slot_of(active.id)
    if not slot then return 0 end
    local _, _, z = coords.desk(slot)
    return z
end

local function monitor_exists(name)
    for _, monitor in ipairs(hl.get_monitors()) do
        if monitor.name == name then return true end
    end
    return false
end

-- Grid slot and monitor of the session's terminal.
local function reference(pid, windows)
    local terminal
    local address = pid and remembered_terminal(pid)
    if address then
        for _, win in ipairs(windows) do
            if win.address == address and win.mapped then terminal = win end
        end
    end
    if not terminal then
        local ancestors, p = {}, pid
        for _ = 1, 64 do
            p = p and math.tointeger(tonumber(stat_field(p, 2)))
            if not p or p <= 1 then break end
            ancestors[p] = true
        end
        terminal = hl.get_active_window()
        if not (terminal and ancestors[terminal.pid]) then
            terminal = nil
            local count = 0
            for _, win in ipairs(windows) do
                if ancestors[win.pid] then terminal, count = win, count + 1 end
            end
            -- A terminal process with several windows and none remembered: which one is unknown.
            if count > 1 then terminal = nil end
        end
    end
    local monitor = terminal and terminal.monitor or hl.get_active_monitor()
    local ws = terminal and terminal.workspace or (monitor and monitor.active_workspace)
    if ws and ws.id < 1 then ws = monitor and monitor.active_workspace end
    return ws and slot_of(ws.id), monitor and monitor.name
end

-- The desk of agent `key`, reserving one when it has none. Agents share a desk; only the user's
-- windows make one move. `except` is the window being opened: it still sits on the workspace it
-- would have opened on.
local function assign(key, pid, windows, except)
    local usage = {}
    for _, win in ipairs(windows) do
        local s = win.address ~= except and win.workspace and slot_of(win.workspace.id)
        if s then
            usage[s] = usage[s] or {}
            table.insert(usage[s], win)
        end
    end
    -- Taken by the user: a window there belongs to no agent at all.
    local function taken(slot)
        for _, win in ipairs(usage[slot] or {}) do
            if not agent_of(win) then return true end
        end
        return false
    end
    local function has_own(k, slot)
        for _, win in ipairs(usage[slot] or {}) do
            if agent_of(win) == k then return true end
        end
        return false
    end

    for k, agent in pairs(agents) do
        if not alive(agent) and not has_own(k, agent.slot) then agents[k] = nil end
    end
    local agent = agents[key]
    if agent and taken(agent.slot) then agent, agents[key] = nil, nil end
    if not agent then
        local ref, monitor = reference(pid, windows)
        local slot
        -- The desk another agent of the same terminal cell already uses.
        if ref then
            for _, other in pairs(agents) do
                if column_of(other.slot) == column_of(ref) and other.monitor == monitor and not taken(other.slot) then
                    slot = other.slot
                    break
                end
            end
        end
        if not slot and ref then
            local x, y, layer = coords.desk(ref)
            local layers = {}
            for l = layer - 1, layer - M.search_layers, -1 do layers[#layers + 1] = l end
            for l = layer + 1, layer + M.search_layers do layers[#layers + 1] = l end
            for _, l in ipairs(layers) do
                local s = coords.slot(x, y, l)
                if s and not taken(s) then
                    slot = s
                    break
                end
            end
        end
        if not slot then
            -- No grid under the terminal, or the user holds the whole column: a free desk of the
            -- layer the focused monitor shows, far from home (the corner of the 20 x 10 sheet the
            -- grid used to be, walking back towards home).
            local busy = {}
            for s in pairs(usage) do busy[s] = true end
            for _, other in pairs(agents) do busy[other.slot] = true end
            for _, m in ipairs(hl.get_monitors()) do
                local s = m.active_workspace and slot_of(m.active_workspace.id)
                if s then busy[s] = true end
            end
            local layer = view_layer(hl.get_active_monitor())
            for y = 9, 0, -1 do
                for x = 9, -10, -1 do
                    local s = coords.slot(x, y, layer)
                    if s and not busy[s] then
                        slot = s
                        break
                    end
                end
                if slot then break end
            end
        end
        if slot then
            agent = { slot = slot, pid = pid, start = pid and stat_field(pid, 20), monitor = monitor }
            agents[key] = agent
        end
    end
    save()
    return agent
end

-- Move a window to `target`, keeping the workspace on the desk's monitor: a workspace created by the
-- move lands on the window's monitor, whatever the workspace rules say. Handing it over while it is
-- hidden changes no view.
local function move_to(w, target, monitor)
    hl.dispatch(hl.dsp.window.move({ workspace = target, follow = false, window = w }))
    local created = monitor and hl.get_workspace(target)
    local on = created and created.monitor
    if on and on.name ~= monitor and not (on.active_workspace and on.active_workspace.id == target) then
        hl.dispatch(hl.dsp.workspace.move({ workspace = target, monitor = monitor }))
    end
end

local function desk_workspace(agent, fallback_monitor)
    local monitor = agent.monitor
    if not (monitor and monitor_exists(monitor)) then monitor = fallback_monitor end
    return workspace_of(agent.slot, monitor), monitor
end

local function route(w)
    if not M.enabled then return end
    local ws = w.workspace
    if not ws then return end
    if ws.id < 1 then
        -- A special workspace that is open on the monitor is where new windows land by
        -- default; any other one was chosen by a static rule.
        local open = w.monitor and w.monitor.active_special_workspace
        if not open or open.id ~= ws.id then return end
    end
    local key, pid = agent_of(w)
    if not key then return end

    local windows = hl.get_windows()
    local target, monitor
    if w.pid and w.pid > 0 then
        for _, other in ipairs(windows) do
            if other.pid == w.pid and other.address ~= w.address and other.workspace then
                target = other.workspace.id
                break
            end
        end
    end
    if not target then
        local agent = assign(key, pid, windows, w.address)
        if not agent then return end
        target, monitor = desk_workspace(agent, w.monitor and w.monitor.name)
    end
    if target == ws.id then return end

    routed[w.address] = true
    hl.dispatch(hl.dsp.window.set_prop({ prop = "no_focus", value = "1", window = w }))
    move_to(w, target, monitor)
end

-- Reserve a desk for a Claude Code process before it opens any window (SessionStart hook).
function M.reserve(pid)
    pid = math.tointeger(tonumber(pid))
    if not M.enabled or not pid or pid <= 0 then return end
    assign("pid:" .. pid, pid, hl.get_windows(), nil)
end

function M.release(pid)
    pid = math.tointeger(tonumber(pid))
    if not pid then return end
    agents["pid:" .. pid] = nil
    save()
end

-- Point a shared window class (the agents' browser) at the desk of the session using it, and take
-- the windows it already has along. Called from `agent-ws browser`.
function M.attach(class, pid)
    pid = math.tointeger(tonumber(pid))
    if not M.enabled or not M.classes[class] or not pid or pid <= 0 then return end
    local windows = hl.get_windows()
    local agent = assign("pid:" .. pid, pid, windows, nil)
    if not agent then return end
    agents["class:" .. class] = { slot = agent.slot, monitor = agent.monitor }
    save()
    local target, monitor = desk_workspace(agent, nil)
    for _, win in ipairs(windows) do
        if (win.class == class or win.initial_class == class) and win.workspace and win.workspace.id ~= target then
            move_to(win, target, monitor)
        end
    end
end

load()
hl.on("window.open_early", route)
hl.on("window.open", function(w)
    if not routed[w.address] then return end
    routed[w.address] = nil
    hl.dispatch(hl.dsp.window.set_prop({ prop = "no_focus", value = "unset", window = w }))
end)

return M
