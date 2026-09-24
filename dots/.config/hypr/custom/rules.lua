-- Перенесено из custom/rules.conf + правок hyprland/rules.conf (23.08.2026)
-- Window rules: https://wiki.hypr.land/Configuring/Window-Rules/

-- Keep browsers fully opaque while preserving global window transparency.
hl.window_rule({ match = { class = "^(firefox|librewolf|zen-browser|chromium|brave-browser|Brave-browser|google-chrome|Google-chrome|microsoft-edge|Microsoft-edge)$" }, opacity = "1.0 override 1.0 override" })
-- Playwright/agent browsers (Chrome for Testing) must never steal focus from the user.
hl.window_rule({ match = { class = "^(chromium-browser)$", title = ".*Google Chrome for Testing$" }, no_initial_focus = true })
-- Shared agents' browser window (systemd --user relay-local-chromium, --class=agent-browser).
hl.window_rule({ match = { class = "^(agent-browser)$" }, no_initial_focus = true })
-- Keep Steam and Steam-launched games fully opaque
hl.window_rule({ match = { class = "^(steam|steamwebhelper|steam_app_[0-9]+|gamescope)$" }, opacity = "1.0 override 1.0 override" })
-- Steam and games open on the default special workspace (scratchpad, Ctrl+Super+S),
-- silently: the current view and focus stay where they are.
hl.window_rule({ match = { class = "^(steam|steamwebhelper|steam_app_[0-9]+|gamescope)$" }, workspace = "special silent" })
hl.window_rule({ match = { class = "^(steam|steamwebhelper|steam_app_[0-9]+|gamescope)$" }, focus_on_activate = false })

-- Windows of Steam-launched games whose class is not steam_app_N (native games like dota2/cs2,
-- launchers): Steam puts SteamAppId into the game's environment. Static rules are already
-- resolved when window.open_early fires, so the window is moved from Lua. no_focus stops the
-- initial focus (it would open the special workspace) and is lifted in window.open, which
-- fires after that decision.
local function launched_by_steam(pid)
    if not pid or pid <= 0 then return false end
    local f = io.open("/proc/" .. pid .. "/environ", "rb")
    if not f then return false end
    local env = f:read("a") or ""
    f:close()
    return ("\0" .. env):find("\0SteamAppId=", 1, true) ~= nil
end

local steam_routed = {}
hl.on("window.open_early", function(w)
    if (w.workspace and w.workspace.name) == "special:special" or not launched_by_steam(w.pid) then return end
    steam_routed[w.address] = true
    hl.dispatch(hl.dsp.window.set_prop({ prop = "no_focus", value = "1", window = w }))
    hl.dispatch(hl.dsp.window.set_prop({ prop = "focus_on_activate", value = "0", window = w }))
    hl.dispatch(hl.dsp.window.move({ workspace = "special", follow = false, window = w }))
end)
hl.on("window.open", function(w)
    if not steam_routed[w.address] then return end
    steam_routed[w.address] = nil
    hl.dispatch(hl.dsp.window.set_prop({ prop = "no_focus", value = "unset", window = w }))
end)

-- Windows opened by AI agents (Claude Code sessions, agent-browser) go to a free workspace.
-- After the Steam hooks, so games already routed to special are skipped.
require("custom.agent_workspaces")

-- Keep GIMP / JetBrains fully opaque
hl.window_rule({ match = { class = "^(org\\.gimp\\.GIMP)$" }, opacity = "1.0 override 1.0 override" })
hl.window_rule({ match = { class = "^(jetbrains-.*)$" }, opacity = "1.0 override 1.0 override" })

hl.window_rule({ match = { title = "^(Recent Sessions)$" }, float = true })
hl.window_rule({ match = { title = "^(Recent Sessions)$" }, center = true })
hl.window_rule({ match = { title = "^(Recent Sessions)$" }, size = { "(monitor_w*.45)", "(monitor_h*.45)" } })

-- Local AI assistant (GTK3 on Wayland capitalizes the app id: "Com.localai.remote_assistant_app")
hl.window_rule({ match = { initial_class = "^([Cc]om\\.localai\\.remote_assistant_app)$" }, workspace = "special:pad silent" })

-- GTA V — плавающее окно; позицией рулит ~/.config/hypr/scripts/gta-window-rescue.py (Lutris).
hl.window_rule({ match = { title = "^(Grand Theft Auto V)$" }, float = true })
-- Игра идёт внутри gamescope (1920x1280, оконный режим) — плавающее по центру.
hl.window_rule({ match = { class = "^(gamescope)$" }, float = true })
hl.window_rule({ match = { class = "^(gamescope)$" }, center = true })
-- (из hyprland/rules.conf)
hl.window_rule({ match = { class = "^(steam_app_489830)$" }, float = true })
hl.window_rule({ match = { class = "^(steam_app_489830)$" }, center = true })

-- 3D-обзор столов (quickshell/ii/modules/ii/overview3d): размытие рабочего стола под ним.
-- xray = false: общее правило в hyprland/rules.lua ставит xray всем слоям, а с ним размывались
-- бы только обои, без окон. ignore_alpha: пока обзор ещё прозрачен (ждёт превью, гаснет),
-- размытия нет. no_anim: у обзора свои проявление и гашение, анимация слоя легла бы второй.
hl.layer_rule({ match = { namespace = "quickshell:overview3d" }, blur = true })
hl.layer_rule({ match = { namespace = "quickshell:overview3d" }, xray = false })
hl.layer_rule({ match = { namespace = "quickshell:overview3d" }, ignore_alpha = 0.1 })
hl.layer_rule({ match = { namespace = "quickshell:overview3d" }, no_anim = true })
