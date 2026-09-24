-- Checks hypr/custom/desk_coords.lua against coords.tsv. Run by tests/coords/run.sh:
--   lua check_lua.lua <desk_coords.lua> <coords.tsv>
local coords = dofile(arg[1])
local rows, bad = 0, 0

local function fail(...)
    bad = bad + 1
    if bad <= 5 then io.stderr:write(string.format(...), "\n") end
end

for line in io.lines(arg[2]) do
    local monitor, x, y, z, id = line:match("^(%-?%d+)\t(%-?%d+)\t(%-?%d+)\t(%-?%d+)\t(%-?%d+)$")
    if monitor then
        rows = rows + 1
        monitor, x, y, z, id = tonumber(monitor), tonumber(x), tonumber(y), tonumber(z), tonumber(id)
        local m, dx, dy, dz = coords.decode(id)
        if coords.encode(monitor, x, y, z) ~= id or m ~= monitor or dx ~= x or dy ~= y or dz ~= z then
            fail("mismatch: %d %d %d %d -> %d, got %s", monitor, x, y, z, id, tostring(coords.encode(monitor, x, y, z)))
        end
        if coords.slot_of(id) ~= coords.slot(x, y, z) then fail("slot mismatch for id %d", id) end
    end
end

local lo, hi = coords.range_of("HDMI-A-1")
local checks = {
    coords.encode("DP-1", 0, 0, 0) == 1,
    coords.encode("moonlight", 0, 0, 0) == 268435457,
    coords.encode(0, 256, 0, 0) == nil,
    coords.decode(0) == nil and coords.decode(-1337) == nil and coords.decode(3 * (1 << 27) + 1) == nil,
    lo == 134217729 and hi == 268435456,
}
for i, ok in ipairs(checks) do
    if not ok then fail("check %d failed", i) end
end

print(string.format("Lua: %d rows, %d mismatches", rows, bad))
os.exit(bad == 0 and rows > 0 and 0 or 1)
