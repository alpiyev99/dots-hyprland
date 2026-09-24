#!/usr/bin/env python3
"""Reference implementation of the hyprwssync workspace id codec, and the generator of
coords.tsv, the table every other implementation (plugin.cpp, HyprlandData.qml,
agent_workspaces.lua) is checked against.

The grid of desks is unbounded in every direction, the home desk is (0, 0, 0):
x grows to the right, y grows downwards (a row further down), z grows towards the viewer.

    id = monitor * 2^27 + morton3(zz(x), zz(y), zz(z)) + 1

zz      ZigZag: 0, -1, 1, -2, 2 ... -> 0, 1, 2, 3, 4 ..., so desks near home get small ids and
        negative coordinates need no bias or "huge number".
morton3 Z-order: the bits of the three values interleaved (x in bit 3i, y in 3i+1, z in 3i+2),
        so the id grows with the distance from home along any axis.
monitor Index in the sync set, in the high bits: Hyprland's workspace rules bind workspaces to
        monitors by id *range* (r[a-b]), which needs every monitor's ids to be contiguous.

Nine bits per axis (coordinates -256..255) make ids up to 3 * 2^27 = 402 653 184, below 2^31,
the limit of the 32 bit ids Quickshell works with. Hyprland itself keeps negative ids for
special and named workspaces, which is why a signed coordinate cannot be used as it is.
"""
import random
import sys

AXIS_BITS = 9
MONITOR_SPAN = 1 << (3 * AXIS_BITS)  # 2^27
COORD_MIN, COORD_MAX = -(1 << (AXIS_BITS - 1)), (1 << (AXIS_BITS - 1)) - 1  # -256..255
MONITORS = 3


def zigzag(n):
    return 2 * n if n >= 0 else -2 * n - 1


def unzigzag(u):
    return u // 2 if u % 2 == 0 else -(u + 1) // 2


def morton3(a, b, c):
    m = 0
    for i in range(AXIS_BITS):
        m |= ((a >> i) & 1) << (3 * i)
        m |= ((b >> i) & 1) << (3 * i + 1)
        m |= ((c >> i) & 1) << (3 * i + 2)
    return m


def unmorton3(m):
    a = b = c = 0
    for i in range(AXIS_BITS):
        a |= ((m >> (3 * i)) & 1) << i
        b |= ((m >> (3 * i + 1)) & 1) << i
        c |= ((m >> (3 * i + 2)) & 1) << i
    return a, b, c


def in_range(x, y, z):
    return all(COORD_MIN <= v <= COORD_MAX for v in (x, y, z))


def encode(monitor, x, y, z):
    assert 0 <= monitor < MONITORS and in_range(x, y, z)
    return monitor * MONITOR_SPAN + morton3(zigzag(x), zigzag(y), zigzag(z)) + 1


def decode(workspace_id):
    """(monitor, x, y, z), or None for an id outside the grid."""
    if workspace_id < 1 or workspace_id > MONITORS * MONITOR_SPAN:
        return None
    monitor, m = divmod(workspace_id - 1, MONITOR_SPAN)
    a, b, c = unmorton3(m)
    return monitor, unzigzag(a), unzigzag(b), unzigzag(c)


# The scheme this one replaces: 20 x 10 cells per layer, 11 layers, 200 ids per monitor.
# Home (0, 0, 0) is the login desk: cell 11 of the layer z = 0.
OLD_RANGE, OLD_SPAN, OLD_LAYERS, OLD_HOME_LAYER, OLD_COLUMNS = 200, 600, 11, 5, 20
OLD_HOME_COLUMN = 10  # cell 11


def from_old(old_id):
    """New id of an id of the old scheme, or None if it was not a grid workspace."""
    if old_id < 1 or old_id > OLD_SPAN * OLD_LAYERS:
        return None
    layer, in_layer = divmod(old_id - 1, OLD_SPAN)
    monitor, cell = divmod(in_layer, OLD_RANGE)
    row, column = divmod(cell, OLD_COLUMNS)
    return encode(monitor, column - OLD_HOME_COLUMN, row, layer - OLD_HOME_LAYER)


def table():
    rows = set()
    edge = (COORD_MIN, COORD_MIN + 1, -2, -1, 0, 1, 2, COORD_MAX - 1, COORD_MAX)
    for monitor in range(MONITORS):
        for x in edge:
            for y in edge:
                for z in edge:
                    rows.add((monitor, x, y, z))
    rng = random.Random(20260918)
    for _ in range(400):
        rows.add((rng.randrange(MONITORS), rng.randint(COORD_MIN, COORD_MAX),
                  rng.randint(COORD_MIN, COORD_MAX), rng.randint(COORD_MIN, COORD_MAX)))
    for _ in range(200):  # near home, where real desks live
        rows.add((rng.randrange(MONITORS), rng.randint(-12, 12), rng.randint(-6, 6), rng.randint(-5, 5)))
    return sorted(rows)


def main():
    for monitor, x, y, z in table():
        workspace_id = encode(monitor, x, y, z)
        assert decode(workspace_id) == (monitor, x, y, z)
        print(f"{monitor}\t{x}\t{y}\t{z}\t{workspace_id}")
    # sanity of the scheme itself
    assert encode(0, 0, 0, 0) == 1
    assert encode(MONITORS - 1, COORD_MIN, COORD_MIN, COORD_MIN) == MONITORS * MONITOR_SPAN < 2 ** 31
    assert from_old(3011) == 1 and decode(from_old(3071)) == (0, 0, 3, 0)
    assert decode(from_old(3211)) == (1, 0, 0, 0) and decode(from_old(2471)) == (0, 0, 3, -1)
    assert len({encode(m, x, y, z) for m, x, y, z in table()}) == len(table())
    print(f"# {len(table())} rows, max id {MONITORS * MONITOR_SPAN}", file=sys.stderr)


if __name__ == "__main__":
    main()
