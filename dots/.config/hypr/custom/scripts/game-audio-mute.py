#!/usr/bin/env python3
"""Mute a game's audio streams while the compositor keeps its window off screen.

Hyprland has no "minimized" state: a window parked on an inactive workspace or
on a closed special workspace keeps running and keeps playing sound.  Source
games additionally stop getting frame callbacks there, so the audio thread
starves and the sound degrades into stutter instead of just being unwanted.

This daemon follows socket2, works out whether the game window is actually on
screen, and mutes/unmutes the matching PipeWire streams via pactl.

Visibility is derived from the monitors' active/special workspace ids on
purpose: the `visible` field of `hyprctl clients` stays true for windows on a
special workspace that is not currently open, so it cannot be used here.

Env:
  GAME_MUTE_CLASSES  comma-separated window-class regexes (default ^hl2_linux$)
Flags:
  --classes RE[,RE]  same as the env var
  --dry-run          log the decisions, never touch the volume
  --once             evaluate a single time and exit
"""

import json
import os
import re
import select
import socket
import subprocess
import sys
import time

DEFAULT_CLASSES = r"^hl2_linux$"

# Events that can change which windows are on screen.  Focus changes alone are
# deliberately not in the list: an unfocused but visible game keeps its sound.
EVENTS = frozenset(
    """
    workspace workspacev2 focusedmon focusedmonv2 activespecial activespecialv2
    movewindow movewindowv2 openwindow closewindow fullscreen monitoradded
    monitoraddedv2 monitorremoved monitorremovedv2 moveworkspace moveworkspacev2
    createworkspace createworkspacev2 destroyworkspace destroyworkspacev2
    changefloatingmode pin configreloaded
    """.split()
)

POLL_HIDDEN = 2.0  # while a game is hidden, re-check for streams it just opened
POLL_IDLE = 30.0
# A workspace toggle passes through intermediate states, so a window can read as
# hidden for a fraction of a second while it is on its way back on screen.
# Muting is deferred until the window has stayed hidden this long; unmuting is
# always immediate, so coming back to the game is never delayed.
HIDE_DEBOUNCE = 0.6


def log(msg):
    print(f"{time.strftime('%H:%M:%S')} {msg}", flush=True)


def hypr_dir():
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    base = os.path.join(runtime, "hypr")
    sig = os.environ.get("HYPRLAND_INSTANCE_SIGNATURE")
    if sig and os.path.isdir(os.path.join(base, sig)):
        return os.path.join(base, sig)
    try:
        entries = [os.path.join(base, e) for e in os.listdir(base)]
    except OSError:
        return None
    entries = [e for e in entries if os.path.exists(os.path.join(e, ".socket2.sock"))]
    if not entries:
        return None
    return max(entries, key=os.path.getmtime)


def hypr_request(cmd):
    """One request on socket1; returns parsed json or None."""
    d = hypr_dir()
    if not d:
        return None
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(2.0)
            s.connect(os.path.join(d, ".socket.sock"))
            s.sendall(cmd.encode())
            chunks = []
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                chunks.append(chunk)
        return json.loads(b"".join(chunks))
    except (OSError, ValueError):
        return None


def ppid_of(pid):
    try:
        with open(f"/proc/{pid}/stat", "rb") as f:
            data = f.read()
    except OSError:
        return None
    try:
        # comm may contain spaces and parens, so parse after the last ')'
        return int(data[data.rindex(b")") + 2:].split()[1])
    except (ValueError, IndexError):
        return None


def owning_pid(pid, game_pids):
    """Walk the parent chain: a stream may belong to a child of the window pid."""
    depth = 0
    while pid and pid > 1 and depth < 24:
        if pid in game_pids:
            return pid
        pid = ppid_of(pid)
        depth += 1
    return None


def sink_inputs():
    """[(index, pid, muted)] for every playback stream that has a pid."""
    try:
        out = subprocess.run(
            ["pactl", "-f", "json", "list", "sink-inputs"],
            capture_output=True, timeout=5, check=True,
        ).stdout
        items = json.loads(out)
    except (OSError, subprocess.SubprocessError, ValueError) as e:
        log(f"pactl list failed: {e}")
        return []
    result = []
    for item in items:
        try:
            pid = int(item.get("properties", {}).get("application.process.id"))
        except (TypeError, ValueError):
            continue
        result.append((int(item["index"]), pid, bool(item.get("mute"))))
    return result


class Muter:
    def __init__(self, class_res, dry_run=False):
        self.class_res = class_res
        self.dry_run = dry_run
        self.ours = set()      # sink-input indices we muted ourselves
        self.pending = {}      # pid -> when it was first seen hidden
        self.first_pass = True
        self.hidden_now = False

    def set_mute(self, index, mute):
        if self.dry_run:
            log(f"[dry-run] would {'mute' if mute else 'unmute'} sink-input {index}")
            return True
        try:
            subprocess.run(
                ["pactl", "set-sink-input-mute", str(index), "1" if mute else "0"],
                capture_output=True, timeout=5, check=True,
            )
            return True
        except (OSError, subprocess.SubprocessError) as e:
            log(f"pactl set-mute {index} failed: {e}")
            return False

    def game_pids(self):
        """(hidden pids, on-screen pids) for windows matching the class list."""
        clients = hypr_request("j/clients")
        monitors = hypr_request("j/monitors")
        if clients is None or monitors is None:
            return None
        on_screen_ws = set()
        for m in monitors:
            if m.get("disabled"):
                continue
            on_screen_ws.add(m["activeWorkspace"]["id"])
            special = (m.get("specialWorkspace") or {}).get("id") or 0
            if special:
                on_screen_ws.add(special)
        hidden, shown = set(), set()
        for c in clients:
            cls = c.get("class") or ""
            if not any(r.search(cls) for r in self.class_res):
                continue
            pid = c.get("pid") or 0
            if pid <= 0:
                continue
            target = shown if c["workspace"]["id"] in on_screen_ws else hidden
            target.add(pid)
        return hidden - shown, shown

    def wakeup_in(self):
        """How long the event loop may sleep before the state needs re-checking."""
        if self.pending:
            return HIDE_DEBOUNCE / 3
        return POLL_HIDDEN if self.hidden_now else POLL_IDLE

    def evaluate(self):
        pids = self.game_pids()
        if pids is None:
            return
        hidden, shown = pids
        self.hidden_now = bool(hidden)
        if not hidden and not shown:
            self.ours.clear()
            self.pending.clear()
            self.first_pass = False
            return

        now = time.monotonic()
        for pid in shown:
            self.pending.pop(pid, None)
        for pid in hidden:
            self.pending.setdefault(pid, now)
        for pid in list(self.pending):
            if pid not in hidden:
                del self.pending[pid]
        # only windows that have been hidden long enough actually get muted
        hidden = {pid for pid in hidden if now - self.pending[pid] >= HIDE_DEBOUNCE}

        sinks = sink_inputs()
        tracked = hidden | shown
        for index, pid, muted in sinks:
            owner = owning_pid(pid, tracked)
            if owner is None:
                continue
            if owner in hidden:
                if not muted and self.set_mute(index, True):
                    log(f"muted sink-input {index} (pid {pid}) — window hidden")
                self.ours.add(index)
            elif index in self.ours or (self.first_pass and muted):
                # first_pass also adopts a stream left muted by a previous run,
                # so a restart of this daemon can never strand the game silent.
                if muted and self.set_mute(index, False):
                    log(f"unmuted sink-input {index} (pid {pid}) — window on screen")
                self.ours.discard(index)
        self.ours &= {index for index, _, _ in sinks}
        self.first_pass = False


def socket2_lines(sock, buf):
    """Yield complete event names from the stream, keeping the remainder."""
    data = sock.recv(8192)
    if not data:
        raise ConnectionError("socket2 closed")
    buf += data
    *lines, rest = buf.split(b"\n")
    return [ln.split(b">>", 1)[0].decode("utf-8", "replace") for ln in lines], rest


def main():
    args = sys.argv[1:]
    dry_run = "--dry-run" in args
    once = "--once" in args
    classes = os.environ.get("GAME_MUTE_CLASSES", DEFAULT_CLASSES)
    if "--classes" in args:
        classes = args[args.index("--classes") + 1]
    class_res = [re.compile(p) for p in classes.split(",") if p]
    log(f"watching classes: {classes}" + (" (dry-run)" if dry_run else ""))

    muter = Muter(class_res, dry_run=dry_run)
    if once:
        # two passes so that --once still sees past the hide debounce
        muter.evaluate()
        time.sleep(HIDE_DEBOUNCE + 0.1)
        muter.evaluate()
        return

    while True:
        d = hypr_dir()
        if not d:
            time.sleep(2.0)
            continue
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(os.path.join(d, ".socket2.sock"))
        except OSError:
            time.sleep(2.0)
            continue
        log("connected to socket2")
        buf = b""
        muter.evaluate()
        try:
            while True:
                ready, _, _ = select.select([sock], [], [], muter.wakeup_in())
                dirty = not ready  # timeout -> periodic re-check
                if ready:
                    events, buf = socket2_lines(sock, buf)
                    if any(e in EVENTS for e in events):
                        dirty = True
                        time.sleep(0.08)  # coalesce the burst a toggle produces
                        try:
                            while select.select([sock], [], [], 0)[0]:
                                _, buf = socket2_lines(sock, buf)
                        except ConnectionError:
                            pass
                if dirty:
                    muter.evaluate()
        except (ConnectionError, OSError) as e:
            log(f"socket2 lost ({e}), reconnecting")
        finally:
            sock.close()
        time.sleep(1.0)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
