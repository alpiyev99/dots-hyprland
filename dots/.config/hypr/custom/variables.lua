-- User overrides of hyprland/variables.lua (loaded after it, see hyprland/keybinds.lua)
hl.env("qsConfig", "ii")
-- Ваши предпочтения приложений (были в custom/keybinds.conf)
browser = "librewolf"
codeEditor = HOME .. "/.local/bin/zed --new"
workspaceGroupSize = 10
-- Терминал: kitty (single-instance), как было через $TERMINAL в старом конфиге; upstream ставит foot первым
terminal = "kitty -1"
