#!/usr/bin/env bash
set -u

target="${1:-100}"
attempts="${MONITOR_BRIGHTNESS_ATTEMPTS:-5}"
pause="${MONITOR_BRIGHTNESS_PAUSE:-2}"

command -v ddcutil >/dev/null 2>&1 || exit 0

for ((attempt = 1; attempt <= attempts; attempt++)); do
    mapfile -t buses < <(
        ddcutil detect 2>/dev/null |
            sed -n 's#.*I2C bus:[[:space:]]*/dev/i2c-\([0-9]\+\).*#\1#p'
    )

    if ((${#buses[@]} > 0)); then
        for bus in "${buses[@]}"; do
            ddcutil --bus="$bus" setvcp 10 "$target" >/dev/null 2>&1 || true
        done
        exit 0
    fi

    sleep "$pause"
done
