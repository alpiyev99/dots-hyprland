-- Перенесено из custom/execs.conf + правок hyprland/execs.conf (23.08.2026)
-- Автозапуск, специфичный для машины, — в hosts/<host>/init.lua
hl.on("hyprland.start", function()
    -- Launcher backend
    hl.exec_cmd("elephant")
    hl.exec_cmd("walker --gapplication-service")
end)
