#!/usr/bin/env bash
# Печатает hl.monitor({...}) для указанного вывода из ~/.config/hypr/monitors.lua
# (nwg-displays / ручной). Код возврата 1, если вывода в файле нет.
# Использование: hyprctl eval "$(monitor-lua-rule.sh moonlight || echo "$FALLBACK_LUA")"
name="${1:?output name}"
python3 - "$name" "${MONITORS_LUA:-$HOME/.config/hypr/monitors.lua}" <<'PY'
import re, sys
name, path = sys.argv[1], sys.argv[2]
try:
    src = open(path).read()
except OSError:
    sys.exit(1)
for m in re.finditer(r'hl\.monitor\(\s*\{(.*?)\}\s*\)', src, re.S):
    if re.search(r'output\s*=\s*"' + re.escape(name) + r'"', m.group(1)):
        print('hl.monitor({' + m.group(1).strip() + '})')
        sys.exit(0)
sys.exit(1)
PY
