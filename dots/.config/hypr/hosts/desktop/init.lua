-- Профиль desktop: x86 + NVIDIA, мониторы DP-1 / HDMI-A-1 / moonlight (Sunshine).
-- Подключается из hyprland.lua через симлинк ~/.config/hypr/host -> hosts/desktop
-- (его ставит ./setup install-host desktop).

require("host.monitors")

hl.on("hyprland.start", function()
    -- Reset input-remapper state on each Hyprland login (stale grabs after KDE -> SDDM -> Hyprland).
    hl.exec_cmd("sleep 2 && input-remapper-control --command stop-all && input-remapper-control --command autoload")
    -- Restore external monitor brightness after login
    hl.exec_cmd("sleep 3 && $HOME/.config/hypr/custom/scripts/restore_monitor_brightness.sh 100")
    hl.exec_cmd("sleep 10 && systemctl --user start hypr-brightness.service")
    -- Remote Assistant (special:pad) is WantedBy=graphical-session.target, which only the uwsm
    -- session reaches; with plain hyprland.desktop it never starts. No-op when already running.
    hl.exec_cmd("sleep 10 && systemctl --user start local-ai_remote_assistant.service")
end)

-- Яркость: fallback через hypr-brightness (DDC внешних мониторов)
local qs = "qs -c $qsConfig ipc call"
hl.unbind("XF86MonBrightnessUp")
hl.unbind("XF86MonBrightnessDown")
hl.bind("XF86MonBrightnessUp", hl.dsp.exec_cmd(qs .. " brightness increment || $HOME/.local/bin/hypr-brightness step 5"), { locked = true, repeating = true })
hl.bind("XF86MonBrightnessDown", hl.dsp.exec_cmd(qs .. " brightness decrement || $HOME/.local/bin/hypr-brightness step -5"), { locked = true, repeating = true })
