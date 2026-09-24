# alpiyev dots (форк end-4/dots-hyprland)

Мой Hyprland (Lua-конфиг 0.56, Quickshell ii, плагин hyprwssync) одним установщиком.
Ветка `alpiyev`; `main` зеркалит upstream.

## Установка

```bash
git clone -b alpiyev https://github.com/alpiyev99/dots-hyprland.git ~/alpiyev-dots
cd ~/alpiyev-dots
./setup install            # профиль машины определяется сам
./setup install --host asahi
```

Поддерживается: Arch (x86_64, desktop) и Fedora Asahi Remix (aarch64, MacBook M1/M2).

## Что делает поверх end-4

- `~/.config/hypr`, `~/.config/quickshell`, `~/.config/zed/keymap.json` и
  `quickshell.service` — **симлинки в репо**, а не копии: правка на любой машине = правка в git.
  Старые каталоги отодвигаются в `*.pre-alpiyev.<дата>`.
- Профиль машины: `dots/.config/hypr/hosts/<host>/init.lua` (мониторы, автозапуск, железо),
  выбирается симлинком `hypr/host` (не в git). Сменить: `./setup install-host --host desktop`.
- Плагин `hypr-wssync-plugin` собирается из исходников под установленный Hyprland
  в `~/.local/lib/hyprland/libhyprwssync.so`. Пересобрать после обновления Hyprland:
  `./setup install-host --skip-zed`.
- Zed ставится официальным скриптом в `~/.local/bin/zed`.
- Fedora aarch64: quickshell-git из COPR `errornointernet/quickshell`,
  Hyprland/matugen из `sdegler/hyprland`, walker/elephant из `errornointernet/walker`.

## Профили

| host      | машина                      | особенности |
|-----------|-----------------------------|-------------|
| `desktop` | x86_64, NVIDIA, DP-1/HDMI-A-1 | scale 0.8, DDC-яркость, input-remapper, moonlight |
| `asahi`   | MacBook M1/M2, Fedora Asahi | eDP-1 scale 2, тачпад как в macOS, подсветка клавиатуры |

Новая машина = новая папка в `hosts/`. Если у неё другое имя встроенного монитора, его нужно
добавить в трёх местах с одинаковым индексом: `hypr-wssync-plugin/src/plugin.cpp` (SYNC_SET),
`hypr/custom/desk_coords.lua`, `quickshell/ii/services/HyprlandData.qml`.

## Обновления upstream

```bash
git fetch upstream && git merge upstream/main
```
