#!/usr/bin/env bash
# Гибернация с обходом блокировки от memfd_secret.
#
# Если процесс держит открытым memfd_secret, ядро выключает гибернацию целиком:
# /sys/power/disk = [disabled], /sys/power/state без "disk". logind отказывает
# ещё на проверке CanHibernate, т.е. до запуска systemd-hibernate.service, —
# хуки в /usr/lib/systemd/system-sleep/ туда просто не успевают, лечить можно
# только на стороне триггера. На этой машине единственный такой процесс —
# десктопный Bitwarden (он так прячет ключ хранилища от попадания в образ).
#
# Порядок: гасим Bitwarden -> ждём освобождения fd -> гибернация -> после
# пробуждения поднимаем его обратно.

set -uo pipefail

APP_ID=com.bitwarden.desktop
WAIT_SECS=10

notify() {
    command -v notify-send >/dev/null 2>&1 && notify-send -a Hibernate "$@"
}

blocked() {
    [ "$(cat /sys/power/disk 2>/dev/null)" = "[disabled]" ]
}

# PID'ы, которые держат memfd_secret (видны только свои процессы — этого хватает,
# блокировщики тут всегда пользовательские)
secretmem_pids() {
    grep -l secretmem /proc/[0-9]*/maps 2>/dev/null |
        sed 's#/proc/\([0-9]*\)/maps#\1#'
}

bitwarden_running() {
    pgrep -f 'bitwarden-app' >/dev/null 2>&1
}

stop_bitwarden() {
    if command -v flatpak >/dev/null 2>&1 && flatpak kill "$APP_ID" 2>/dev/null; then
        :
    else
        pkill -f 'bitwarden-app'
    fi

    for _ in $(seq $((WAIT_SECS * 2))); do
        bitwarden_running || return 0
        sleep 0.5
    done

    pkill -KILL -f 'bitwarden-app'
    sleep 1
}

restart_bitwarden() {
    if command -v flatpak >/dev/null 2>&1; then
        setsid flatpak run "$APP_ID" --autostart >/dev/null 2>&1 &
    fi
}

restore_bitwarden=0

if blocked && bitwarden_running; then
    restore_bitwarden=1
    stop_bitwarden

    # fd освобождается асинхронно при разрушении mm, ждём пока ядро снимет запрет
    for _ in $(seq $((WAIT_SECS * 2))); do
        blocked || break
        sleep 0.5
    done
fi

if blocked; then
    blockers=""
    for pid in $(secretmem_pids); do
        blockers+="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-60) (PID $pid)\n"
    done
    [ -n "$blockers" ] || blockers="причина неизвестна (проверь nohibernate в cmdline и lockdown)"
    echo -e "hibernate-safe: гибернация запрещена ядром. Держат memfd_secret:\n$blockers" >&2
    notify -u critical "Гибернация недоступна" "$(echo -e "$blockers")"
    [ "$restore_bitwarden" = 1 ] && restart_bitwarden
    exit 1
fi

# Блокирует до пробуждения
systemctl hibernate || loginctl hibernate
rc=$?

[ "$restore_bitwarden" = 1 ] && restart_bitwarden

exit $rc
