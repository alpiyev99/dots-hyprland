-- Пользовательские бинды. Перенесено из custom/keybinds.conf + правок hyprland/keybinds.conf (23.08.2026).
-- Формат: hl.bind("MODS + KEY", dispatcher, { description = "Раздел: Описание" })
-- Документация: https://wiki.hypr.land/Configuring/Basics/Binds/

local qs = "qs -c $qsConfig ipc call"
local qsIsAlive = qs .. " TEST_ALIVE"
local hyprScripts = "$HOME/.config/hypr/hyprland/scripts"
local customScripts = "$HOME/.config/hypr/custom/scripts"

-- Вызов диспетчера плагина hyprwssync из Lua. Плагин грузится в custom/general.lua,
-- но проверяем в момент нажатия — на холодном старте конфиг парсится раньше плагинов.
local function wssync(fn, args)
    return function()
        local p = hl.plugin.hyprwssync
        if p ~= nil and p[fn] ~= nil then
            p[fn](args)
        else
            hl.dispatch(hl.dsp.exec_cmd("hyprctl dispatch hyprwssync:" .. fn .. " " .. args))
        end
    end
end

--#!
--##! User
hl.unbind("CTRL + SUPER + Slash")
hl.bind("CTRL + SUPER + Slash", hl.dsp.exec_cmd("xdg-open ~/.config/illogical-impulse/config.json"), { description = "User: Edit shell config" })
hl.unbind("CTRL + SUPER + ALT + Slash")
hl.bind("CTRL + SUPER + ALT + Slash", hl.dsp.exec_cmd("xdg-open ~/.config/hypr/custom/keybinds.lua"), { description = "User: Edit extra keybinds" })

-- Тап по Super не открывает поиск; Super+Space — переключение раскладки, Alt+Space — поиск
-- приложений с обзором рабочих столов (Space не зависит от раскладки).
-- switch-layout.sh вместо `switchxkblayout all next`: абсолютный индекс держит все
-- клавиатуры (включая виртуальные) в одной группе, иначе индикатор в баре врёт.
hl.unbind("SUPER + SUPER_L")
hl.unbind("SUPER + SUPER_R")
hl.unbind("SUPER + Space")
hl.bind("SUPER + Space", hl.dsp.exec_cmd(customScripts .. "/switch-layout.sh"), { description = "User: Switch keyboard layout" })
hl.bind("ALT + Space", hl.dsp.global("quickshell:searchToggle"), { description = "Shell: Toggle search" })
-- Super+Tab — 3D-обзор сетки столов (modules/ii/overview3d); плоский обзор остался на Alt+Space
hl.unbind("SUPER + Tab")
hl.bind("SUPER + Tab", hl.dsp.global("quickshell:overview3dToggle"), { description = "Shell: Toggle 3D overview" })
-- Super+A тоже поиск (вместо левой панели; откреплённая панель осталась на Super+Alt+A)
hl.unbind("SUPER + A")
hl.bind("SUPER + A", hl.dsp.global("quickshell:searchToggle"), { description = "Shell: Toggle search" })

-- Super+Q: окна Zed закрываются только после подтверждения (у Zed confirm_quit
-- срабатывает лишь на Ctrl+Q, на закрытие окна настройки нет). Остальные — сразу.
local confirmCloseClasses = { ["dev.zed.Zed"] = true }
-- Пока открыт 3D-обзор столов, Super+Q относится к окну под курсором в обзоре, а не к
-- активному окну на столе под ним: бинд Hyprland перехватывает клавишу раньше обзора, поэтому
-- передаём её обзору сами. pcall: при любой ошибке API Super+Q работает по-старому.
local function overview3dOpen()
    local ok, open = pcall(function()
        for _, layer in ipairs(hl.get_layers()) do
            if layer.namespace == "quickshell:overview3d" and layer.mapped then
                return true
            end
        end
        return false
    end)
    return ok and open
end
hl.unbind("SUPER + Q")
hl.bind("SUPER + Q", function()
    if overview3dOpen() then
        hl.dispatch(hl.dsp.global("quickshell:overview3dCloseHovered"))
        return
    end
    local w = hl.get_active_window()
    if w ~= nil and confirmCloseClasses[w.class] then
        hl.dispatch(hl.dsp.exec_cmd(customScripts .. "/confirm-close-window.sh " .. w.address))
    else
        hl.dispatch(hl.dsp.window.close())
    end
end, { description = "Window: Close" })

-- Super+Shift+колесо — открыть 3D-обзор и лететь в нём дальше тем же колесом: вверх вперёд,
-- вниз назад (modules/ii/overview3d). Бинд перехватывает колесо и над открытым обзором,
-- поэтому шаги передаются обзору глобальными шорткатами. Заменяет апстримный перенос окна.
for k, dir in pairs({ mouse_up = "Forward", mouse_down = "Backward" }) do
    hl.unbind("SUPER + SHIFT + " .. k)
    hl.bind("SUPER + SHIFT + " .. k, hl.dsp.global("quickshell:overview3dScroll" .. dir),
        { description = (k == "mouse_up") and "Shell: 3D overview, open and fly (scroll)" or nil })
end

hl.unbind("SUPER + L")
hl.bind("SUPER + L", hl.dsp.exec_cmd(qs .. " lock activate"), { description = "Session: Lock" })
-- Кнопка питания → гибернация (hibernate-safe.sh гасит Bitwarden: memfd_secret запрещает гибернацию)
hl.bind("XF86PowerOff", hl.dsp.exec_cmd(customScripts .. "/hibernate-safe.sh"), { description = "Session: Hibernate" })
hl.unbind("CTRL + SUPER + L")
hl.bind("CTRL + SUPER + L", hl.dsp.exec_cmd("pkill -USR1 -f remote_assistant_app"), { description = "User: Trigger Remote Assistant recording" })
hl.unbind("CTRL + SUPER + P")
hl.bind("CTRL + SUPER + P", hl.dsp.exec_cmd(hyprScripts .. "/screenshot.sh area"), { description = "Utilities: Region screenshot (satty)" })

-- Apple Fn приходит через Moonlight/Sunshine как Print (evdev KEY_SYSRQ) → переключение раскладки.
hl.unbind("Print")
hl.bind("Print", hl.dsp.exec_cmd(customScripts .. "/switch-layout.sh"), { release = true, description = "User: Switch keyboard layout from Moonlight Fn" })
-- Fallback переключения раскладки с Mac через Moonlight (Option+Shift+Space там = физический Alt+Shift+Space)
hl.bind("SUPER + SHIFT + Space", hl.dsp.exec_cmd(customScripts .. "/switch-layout.sh"), { description = "User: Switch keyboard layout" })

-- Screenshots: ваш screenshot.sh вместо hyprshot; Print без привязки к монитору
hl.unbind("SUPER + SHIFT + S")
hl.bind("SUPER + SHIFT + S", hl.dsp.global("quickshell:regionScreenshot"), { description = "Utilities: Screen snip" })
hl.bind("SUPER + SHIFT + S", hl.dsp.exec_cmd(qsIsAlive .. " || pidof slurp || " .. hyprScripts .. "/screenshot.sh area"))
hl.unbind("CTRL + Print")
hl.bind("CTRL + Print", hl.dsp.exec_cmd("mkdir -p $(xdg-user-dir PICTURES)/Screenshots && grim $(xdg-user-dir PICTURES)/Screenshots/Screenshot_\"$(date '+%Y-%m-%d_%H.%M.%S')\".png"), { locked = true, non_consuming = true, description = "Utilities: Screenshot >> clipboard & file" })
hl.bind("CTRL + Print", hl.dsp.exec_cmd("grim - | wl-copy"), { locked = true, non_consuming = true })
-- Super+Shift+T = OCR (а не перевод экрана)
hl.unbind("SUPER + SHIFT + T")
hl.bind("SUPER + SHIFT + T", hl.dsp.global("quickshell:regionOcr"), { description = "Utilities: Character recognition >> clipboard" })

-- Яркость: переопределения по машинам — в hosts/<host>/init.lua

-- Restart widgets: хоткей убран (перезапуск quickshell только вручную:
-- systemctl --user restart quickshell.service)
hl.unbind("CTRL + SUPER + R")

--##! Apps (Mac-style: Cmd = Super)
hl.unbind("SUPER + B")
hl.unbind("SUPER + C")
hl.unbind("SUPER + Z")
hl.unbind("SUPER + V")
hl.unbind("SUPER + W")
hl.unbind("SUPER + ALT + B")
hl.unbind("SUPER + N")
hl.unbind("SUPER + R")
hl.unbind("SUPER + Return")
hl.bind("SUPER + Z", hl.dsp.exec_cmd(codeEditor), { description = "App: Zed" })
hl.bind("SUPER + C", hl.dsp.exec_cmd("kitty -1 --directory $HOME $HOME/.local/bin/claude"), { description = "App: Claude Code" })
hl.bind("SUPER + V", hl.dsp.send_shortcut({ mods = "CTRL", key = "V", window = "activewindow" }), { description = "App: Paste" })
hl.bind("SUPER + R", hl.dsp.send_shortcut({ mods = "CTRL", key = "R", window = "activewindow" }), { description = "App: Reload" })
hl.bind("SUPER + B", hl.dsp.exec_cmd("librewolf"), { description = "App: Browser (LibreWolf)" })
hl.bind("SUPER + ALT + B", hl.dsp.exec_cmd("chromium"), { description = "App: Ungoogled Chromium" })
hl.bind("CTRL + SUPER + B", hl.dsp.exec_cmd("google-chrome-stable --new-window"), { description = "App: Google Chrome" })
-- Отключено: сервис remote_assistant запускался этим биндом вопреки systemctl disable
-- hl.bind("SUPER + W", hl.dsp.exec_cmd("systemctl --user start local-ai_remote_assistant.service"), { description = "App: Remote Assistant" })
hl.bind("SUPER + N", hl.dsp.exec_cmd("xdg-open \"https://app.notion.com/p/alisheralpiyev/Workflow-3b95e284889280f29527cc4f0e7590fa\""), { description = "App: Notion Workflow" })
hl.bind("SUPER + ALT + V", hl.dsp.exec_cmd("$HOME/.config/quickshell/ii/scripts/clipboard/cliphist-rofi.sh -c"), { description = "Utilities: Clipboard history (Cmd+Opt+V)" })

-- Эмодзи и шпаргалка по keycode, а не по keysym: в ru-раскладке физический "/" даёт ".",
-- и Hyprland матчил его и на Period, и на Slash. code:60 = физ. ".", code:61 = физ. "/".
hl.unbind("SUPER + Period")
hl.unbind("SUPER + Slash")
hl.bind("SUPER + code:60", hl.dsp.global("quickshell:overviewEmojiToggle"), { description = "Utilities: Emoji >> clipboard" })
hl.bind("SUPER + code:60", hl.dsp.exec_cmd(qsIsAlive .. " || pkill fuzzel || " .. hyprScripts .. "/fuzzel-emoji.sh copy"))
hl.bind("SUPER + code:61", hl.dsp.global("quickshell:cheatsheetToggle"), { description = "Shell: Keybinds cheatsheet" })

--##! Special workspaces (через hyprwssync: тащит окно, если зажат Super+drag)
hl.unbind("SUPER + S")
hl.unbind("SUPER + SHIFT + S")
hl.unbind("SUPER + ALT + S")
hl.unbind("CTRL + SUPER + S")
hl.bind("SUPER + S", wssync("togglespecial", "assistant"), { description = "Workspace: Local AI assistant" })
hl.bind("SUPER + SHIFT + S", hl.dsp.exec_cmd(customScripts .. "/toggle-assistant-window.sh"), { description = "Window: Move to/from assistant workspace" })
hl.bind("SUPER + ALT + S", hl.dsp.window.move({ workspace = "special:assistant", follow = false }), { description = "Window: Send to assistant workspace silently" })
hl.bind("CTRL + SUPER + S", wssync("togglespecial", ""), { description = "Workspace: Toggle scratchpad" })
hl.bind("CTRL + SUPER + SHIFT + S", hl.dsp.window.move({ workspace = "special" }), { description = "Window: Send to scratchpad" })
hl.bind("CTRL + SUPER + ALT + S", hl.dsp.window.move({ workspace = "special", follow = false }), { description = "Window: Send to scratchpad silently" })

-- Второй special-воркспейс "pad" на Super+P (Pin переехал на Ctrl+Super+Alt+P)
hl.unbind("SUPER + P")
hl.unbind("SUPER + ALT + P")
hl.bind("SUPER + P", wssync("togglespecial", "pad"), { description = "Workspace: Toggle pad" })
hl.bind("SUPER + ALT + P", hl.dsp.window.move({ workspace = "special:pad", follow = false }), { description = "Window: Send to pad silently" })
hl.bind("CTRL + SUPER + ALT + P", hl.dsp.window.pin(), { description = "Window: Pin" })

-- Третий special-воркспейс "o" на Super+O (левый сайдбар остаётся на Super+A)
hl.unbind("SUPER + O")
hl.bind("SUPER + O", wssync("togglespecial", "o"), { description = "Workspace: Toggle special o" })
hl.bind("SUPER + ALT + O", hl.dsp.window.move({ workspace = "special:o", follow = false }), { description = "Window: Send to special o silently" })

--##! Workspaces (grid 20x10 in 11 z layers, synced dual-monitor: rows of 20, z -5..+5)
hl.unbind("SUPER + D")
hl.unbind("SUPER + ALT + D")
hl.bind("SUPER + D", hl.dsp.exec_cmd(customScripts .. "/ws_number_prompt.sh switch"), { description = "Workspace: Prompt workspace" })
hl.bind("SUPER + ALT + D", hl.dsp.exec_cmd(customScripts .. "/ws_number_prompt.sh move"), { description = "Workspace: Prompt send to workspace" })

for _, k in ipairs({ "Left", "Right", "Up", "Down", "Page_Up", "Page_Down", "BracketLeft", "BracketRight", "mouse_up", "mouse_down" }) do
    hl.unbind("CTRL + SUPER + " .. k)
end
for _, k in ipairs({ "Left", "Right", "Up", "Down", "Page_Up", "Page_Down" }) do
    hl.unbind("CTRL + SUPER + SHIFT + " .. k)
end
for _, k in ipairs({ "Up", "Down" }) do
    hl.unbind("CTRL + SUPER + ALT + " .. k)
    hl.unbind("CTRL + SUPER + SHIFT + ALT + " .. k)
end
for i = 1, 10 do
    hl.unbind("SUPER + " .. (i % 10))
    hl.unbind("SUPER + ALT + " .. (i % 10))
    hl.unbind("SUPER + code:" .. (9 + i))
    hl.unbind("SUPER + ALT + code:" .. (9 + i))
end
-- Прямой доступ к первому ряду + numpad
local numpad = { 87, 88, 89, 83, 84, 85, 79, 80, 81, 90 }
for i = 1, 10 do
    hl.unbind("SUPER + code:" .. numpad[i])
    hl.unbind("SUPER + ALT + code:" .. numpad[i])
    hl.bind("SUPER + code:" .. (9 + i), wssync("switch", "num " .. i), { description = (i == 1) and "Workspace: Focus 1..10 (synced)" or nil })
    hl.bind("SUPER + ALT + code:" .. (9 + i), wssync("move", "num " .. i), { description = (i == 1) and "Window: Send to workspace 1..10 (synced)" or nil })
    hl.bind("SUPER + code:" .. numpad[i], wssync("switch", "num " .. i))
    hl.bind("SUPER + ALT + code:" .. numpad[i], wssync("move", "num " .. i))
end
hl.bind("CTRL + SUPER + Left", wssync("switch", "rel -1"), { description = "Workspace: Left" })
hl.bind("CTRL + SUPER + Right", wssync("switch", "rel 1"), { description = "Workspace: Right" })
-- Вверх и вниз — соседний ряд (y); сетка без краёв, перескока через край нет
hl.bind("CTRL + SUPER + Up", wssync("switch", "yrel -1"), { description = "Workspace: Up (row)" })
hl.bind("CTRL + SUPER + Down", wssync("switch", "yrel 1"), { description = "Workspace: Down (row)" })
hl.bind("CTRL + SUPER + SHIFT + Left", wssync("move", "rel -1"), { description = "Window: Send left" })
hl.bind("CTRL + SUPER + SHIFT + Right", wssync("move", "rel 1"), { description = "Window: Send right" })
-- Перенос окна на ряд: Shift+Up/Down заняты слоями z
hl.bind("CTRL + SUPER + SHIFT + ALT + Up", wssync("move", "yrel -1"), { description = "Window: Send up (row)" })
hl.bind("CTRL + SUPER + SHIFT + ALT + Down", wssync("move", "yrel 1"), { description = "Window: Send down (row)" })
-- Слои по z (без краёв); x и y стола сохраняются.
-- Стрелки, а не PgUp/PgDn: с Mac через Moonlight PgUp/PgDn не набрать (Fn занят раскладкой).
hl.bind("CTRL + SUPER + SHIFT + Up", wssync("switch", "zrel -1"), { description = "Workspace: Previous z layer" })
hl.bind("CTRL + SUPER + SHIFT + Down", wssync("switch", "zrel 1"), { description = "Workspace: Next z layer" })
hl.bind("CTRL + SUPER + ALT + Up", wssync("move", "zrel -1"), { description = "Window: Send to previous z layer" })
hl.bind("CTRL + SUPER + ALT + Down", wssync("move", "zrel 1"), { description = "Window: Send to next z layer" })
hl.bind("CTRL + SUPER + Page_Up", wssync("switch", "zrel -1"))
hl.bind("CTRL + SUPER + Page_Down", wssync("switch", "zrel 1"))
hl.bind("CTRL + SUPER + BracketLeft", wssync("switch", "rel -1"))
hl.bind("CTRL + SUPER + BracketRight", wssync("switch", "rel 1"))
hl.bind("CTRL + SUPER + mouse_down", wssync("switch", "rel -1"))
hl.bind("CTRL + SUPER + mouse_up", wssync("switch", "rel 1"))

-- Восстановление зависшего вывода Moonlight: хоткей убран (перезапускал quickshell
-- при случайном нажатии). Запуск вручную: custom/scripts/fix-moonlight-output.sh
hl.unbind("SUPER + SHIFT + Backspace")
