# hyprwssync

Local Hyprland plugin for synchronized multi-monitor workspaces.
Monitors that are not currently present are skipped, so the sync set
degrades gracefully when, e.g., the Moonlight virtual output is gone.

A synced monitor that connects joins the current slot of the others; the
first one (login) opens its `default` workspace rule. The workspace Hyprland
picks for a connecting monitor never leads the sync, and neither do outputs
outside the sync set (the fallback output at startup, a nested session).

## Dispatchers

- `hyprwssync:switch, xrel 1` / `yrel 1` / `zrel 1` — that many desks along an axis
  (x to the right, y downwards, z towards the viewer); `rel 1` is `xrel 1`
- `hyprwssync:switch, znum -2` — the layer z, same x and y
- `hyprwssync:switch, at 3 -1 2` — the desk x y z
- `hyprwssync:switch, num 1` — cell `1..200` of the 20 x 10 sheet the grid used to be, on the
  current layer; kept for the Super+1..0 binds (cell 11 is home, so `num 10` is x = -1)
- `hyprwssync:move, <mode> <value...>` — same addressing, window only

The grid has no edges to wrap around or stop at. A step beyond the coordinate range
(-256..255 per axis) is refused.
- `hyprwssync:sync`
- `hyprwssync:togglespecial, <name>` — `togglespecialworkspace` + перенос окна, чей Super+drag прервала клавиша

## Strict focus

Keyboard focus follows the window under the cursor even when the pointer
does not move. Stock Hyprland (`follow_mouse = 1`) only refocuses on real
pointer motion, so switching workspaces, toggling a special workspace,
closing a window or closing an overview handed focus to the last-focused or
layout-neighbour window instead.

- After those events (once layout animations settle) the window under the
  cursor is focused.
- A newly opened window and explicit keyboard focus (`movefocus`,
  `focuswindow`, group tabs) keep focus until the pointer moves.
- Nothing under the cursor (empty workspace, bar or panel, outside the
  windows of an open special workspace): Hyprland's choice stays — a forced
  refocus there would drop keyboard focus altogether.
- Skipped while locked, with an exclusive layer (overview, launcher), an open
  popup menu, a pointer constraint or a mouse button held.

Runtime toggle: `hl.plugin.hyprwssync.strict_focus("on" | "off")`;
`hl.plugin.hyprwssync.status()` reports it. Decisions are logged at debug
level with the `[hyprwssync] strict focus:` prefix.

Regression test in a nested Hyprland (host session untouched):

```
tests/strict-focus-nested.sh              # with ../build/libhyprwssync.so, expects 0 failures
tests/strict-focus-nested.sh --no-plugin  # baseline: T1, T3b, T6 fail on stock Hyprland
tests/coords-nested.sh                    # desk addressing on three monitors, expects 0 failures
tests/coords/run.sh                       # the id codec in C++, QML/JS and Lua against coords.tsv
```

## Desk coordinates

Desks live on an unbounded 3D grid. Home is `(0, 0, 0)`, the desk a session logs in to;
every synced monitor shows the same desk.

```
workspace id = monitor * 2^27 + morton3(zigzag(x), zigzag(y), zigzag(z)) + 1
```

- ZigZag folds the sign away (`0, -1, 1, -2 ...` -> `0, 1, 2, 3 ...`): negative coordinates need
  no bias, and Hyprland keeps negative ids for special and named workspaces anyway.
- Morton interleaves the bits of the three values, so ids grow with the distance from home
  along any axis: home is `1`, its neighbours are `2`, `5`, `9`, `17`, `33`.
- The monitor index (`DP-1` 0, `HDMI-A-1` 1, `moonlight` 2) sits in the high bits, because
  workspace rules bind workspaces to monitors by id range: `r[1-134217728]` is `DP-1`.
- Nine bits per axis keep ids below 2^31, the limit of Quickshell's 32 bit ids.

`src/coords.hpp` is the codec; `quickshell/ii/services/HyprlandData.qml` and
`hypr/custom/desk_coords.lua` carry the same one, and `tests/coords/coords.tsv` (made by
`tests/coords/reference.py`) checks all three.

`hl.plugin.hyprwssync.status()` reports the current `x`, `y` and `z`.
