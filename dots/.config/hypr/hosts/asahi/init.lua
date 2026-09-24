-- Профиль asahi: MacBook на Apple Silicon (M1/M2) под Fedora Asahi Remix.
-- Подключается из hyprland.lua через симлинк ~/.config/hypr/host -> hosts/asahi.

-- Встроенная панель: родное разрешение, масштаб 2 (Retina). Внешний монитор — справа, авто.
hl.monitor({ output = "eDP-1", mode = "preferred", position = "0x0", scale = 2 })
hl.monitor({ output = "", mode = "preferred", position = "auto-right", scale = "auto" })

hl.config({
    input = {
        touchpad = {
            natural_scroll = true,
            -- Клик двумя пальцами = ПКМ, как в macOS
            clickfinger_behavior = true,
            tap_to_click = true,
            scroll_factor = 0.3,
            disable_while_typing = true,
        },
    },
})

-- Яркость экрана — штатные бинды end-4 (quickshell / brightnessctl), подсветка клавиатуры — здесь
hl.bind("XF86KbdBrightnessUp", hl.dsp.exec_cmd("brightnessctl -d kbd_backlight set 10%+"), { repeating = true, locked = true })
hl.bind("XF86KbdBrightnessDown", hl.dsp.exec_cmd("brightnessctl -d kbd_backlight set 10%-"), { repeating = true, locked = true })
