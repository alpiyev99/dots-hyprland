-- Перенесено из custom/general.conf + правок hyprland/general.conf (23.08.2026)

-- Локальный плагин синхронизации воркспейсов DP-1 <-> HDMI-A-1.
-- Путь должен быть абсолютным. Диспетчеры доступны как hyprwssync:* (hyprctl)
-- и как hl.plugin.hyprwssync.{switch,move,sync,togglespecial}(args) из Lua.
hl.plugin.load(HOME .. "/.local/lib/hyprland/libhyprwssync.so")

hl.config({
    input = {
        kb_layout = "us,ru",
        -- Command на Mac-клавиатуре работает как Super.
        -- Без grp:alt_space_toggle: XKB переключал раскладку в обход биндов, а Alt+Space занят
        -- поиском (раскладка — Super+Space в custom/keybinds.lua и правый Ctrl).
        kb_options = "grp:rctrl_toggle",
        touchpad = { scroll_factor = 0.1 },
    },
    general = {
        -- Минимальный зазор между окнами: только в нём Hyprland позволяет тянуть границу
        -- мышью (processMouseDownNormal требует точку вне geometricBox окна, а
        -- extend_border_grab_area расширяет хитбокс лишь у внешних краёв монитора).
        gaps_in = 1,
        -- У краёв экрана ни зазора, ни рамки: бросок мышью в верхний край попадает
        -- во вкладки браузера (закон Фиттса).
        gaps_out = 0,
        border_size = 0,
        snap = { window_gap = 0, monitor_gap = 0 },
    },
    decoration = {
        rounding = 12,
        active_opacity = 1.0,
        inactive_opacity = 1.0,
        fullscreen_opacity = 1.0,
    },
    dwindle = { smart_resizing = true },
    -- Фокус только под курсором: приложения не перетягивают его сами (станут urgent).
    -- Остальное держит плагин hyprwssync (strict focus, см. plugin.cpp).
    misc = { focus_on_activate = false },
    -- Keep XWayland applications sharp with fractional monitor scaling.
    xwayland = { force_zero_scaling = true },
})

-- Анимации, которые были выключены в hyprland/general.conf
hl.animation({ leaf = "border", enabled = false })
hl.animation({ leaf = "workspaces", enabled = false })

-- Keep the workspaces of every synced monitor on that monitor.
-- Столы живут на безграничной сетке (x, y, z), дом = (0, 0, 0); номер воркспейса считает
-- custom/desk_coords.lua (то же самое в плагине hyprwssync и в HyprlandData.qml):
-- номер = индекс монитора * 2^27 + morton(x, y, z) + 1, то есть у каждого монитора свой
-- сплошной диапазон номеров.
local deskCoords = require("custom.desk_coords")
for name in pairs(deskCoords.monitors) do
    local first, last = deskCoords.range_of(name)
    hl.workspace_rule({ workspace = string.format("r[%d-%d]", first, last), monitor = name })
    -- Воркспейс первого подключившегося монитора (логин): дом. На DP-1 это воркспейс 1, тот
    -- самый, что Hyprland открывает сам; следующие мониторы встают на текущий стол остальных.
    hl.workspace_rule({ workspace = tostring(deskCoords.encode(name, 0, 0, 0)), monitor = name, default = true })
end
