#!/usr/bin/env python3
"""
Спасатель окна GTA V для Hyprland.

Игра создаёт окно раньше, чем выставляет заголовок, поэтому статичные
windowrule по title его не ловят — и окно уезжает в скрытый воркспейс
или за пределы экранов. Скрипт некоторое время следит за окном и, если
оно спрятано/за экраном, возвращает его на монитор, ГДЕ СЕЙЧАС КУРСОР:
делает плавающим и ставит на место (по центру, а если окно больше
монитора — в левый-верхний угол, чтобы было видно меню).

Запускается Lutris как pre-launch скрипт. Сам уходит в фон (fork),
поэтому работает независимо от «Wait for completion».

Тест в foreground:  python3 gta-window-rescue.py --fg 5
"""
import json
import os
import subprocess
import sys
import time

TITLE = "Grand Theft Auto V"
WATCH_SECONDS = 600   # сколько секунд после старта присматривать за окном
                      # (с запасом: лаунчер + загрузка игры могут занять время)
INTERVAL = 0.7        # как часто проверять
INSET = 8             # отступ от края при прижатии к углу


def hypr(*args):
    return subprocess.run(["hyprctl", *args], capture_output=True, text=True).stdout


def getj(cmd):
    return json.loads(hypr(cmd, "-j"))


def cursor_pos():
    x, y = (int(p) for p in hypr("cursorpos").strip().replace(",", " ").split()[:2])
    return x, y


def mon_geom(m):
    return m["x"], m["y"], m["width"] / m["scale"], m["height"] / m["scale"]


def monitor_at(x, y, mons):
    for m in mons:
        mx, my, mw, mh = mon_geom(m)
        if mx <= x < mx + mw and my <= y < my + mh:
            return m
    return None


def cursor_monitor(mons):
    cx, cy = cursor_pos()
    return monitor_at(cx, cy, mons) \
        or next((m for m in mons if m.get("focused")), mons[0])


def find_gta():
    for c in getj("clients"):
        if c.get("title") == TITLE:
            return c
    return None


def should_fix(c, mons):
    # чиним, если окно на спец-воркспейсе или его центр вне всех мониторов
    if c["workspace"]["name"].startswith("special"):
        return True
    cx = c["at"][0] + c["size"][0] / 2
    cy = c["at"][1] + c["size"][1] / 2
    return monitor_at(cx, cy, mons) is None


def target_pos(size, mon):
    mx, my, mw, mh = mon_geom(mon)
    w, h = size
    if w <= mw and h <= mh:
        return int(mx + (mw - w) / 2), int(my + (mh - h) / 2)  # по центру
    return int(mx + INSET), int(my + INSET)                    # окно больше — в угол


def place(addr, mon):
    """Перенести окно на монитор mon: floating + точная позиция."""
    wsid = mon["activeWorkspace"]["id"]
    hypr("dispatch", "movetoworkspace", f"{wsid},address:{addr}")
    hypr("dispatch", "setfloating", f"address:{addr}")
    time.sleep(0.15)  # дать floating примениться, иначе exact-move мажет
    c = find_gta()
    size = c["size"] if c else [1280, 720]
    tx, ty = target_pos(size, mon)
    hypr("dispatch", "movewindowpixel", f"exact {tx} {ty},address:{addr}")


def watch(seconds):
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            c = find_gta()
            if c:
                mons = getj("monitors")
                if should_fix(c, mons):
                    place(c["address"], cursor_monitor(mons))
        except Exception:
            pass  # Hyprland моргнул — просто пробуем снова
        time.sleep(INTERVAL)


def main():
    args = sys.argv[1:]
    foreground = "--fg" in args
    secs = next((int(a) for a in args if a.isdigit()), WATCH_SECONDS)

    if not foreground:
        if os.fork() > 0:   # уходим в фон, чтобы не зависеть от Lutris
            sys.exit(0)
        os.setsid()

    watch(secs)


if __name__ == "__main__":
    main()
