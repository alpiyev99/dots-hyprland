#pragma once
// Workspace id <-> desk coordinates. The grid of desks is unbounded in every direction, the
// home desk is (0, 0, 0): x grows to the right, y downwards (a row further down), z towards
// the viewer.
//
//     id = monitor * 2^27 + morton3(zigzag(x), zigzag(y), zigzag(z)) + 1
//
// ZigZag folds the sign away (0, -1, 1, -2 ... -> 0, 1, 2, 3 ...), so negative coordinates
// need no bias and desks near home get small ids; Hyprland keeps negative ids for special and
// named workspaces. Morton interleaves the bits of the three values, so the id grows with the
// distance from home along any axis. The monitor sits in the high bits because workspace
// rules bind workspaces to monitors by id range, which needs each monitor's ids contiguous.
// Nine bits per axis (-256..255) keep ids below 2^31, the limit of Quickshell's 32 bit ids.
//
// Keep in sync with quickshell/ii/services/HyprlandData.qml and hypr/custom/desk_coords.lua;
// tests/coords/coords.tsv (made by tests/coords/reference.py) checks all three.

#include <cstdint>
#include <optional>

namespace coords {
    constexpr int     AXIS_BITS    = 9;
    constexpr int64_t MONITOR_SPAN = int64_t{1} << (3 * AXIS_BITS); // 2^27
    constexpr int     COORD_MIN    = -(1 << (AXIS_BITS - 1));       // -256
    constexpr int     COORD_MAX    = (1 << (AXIS_BITS - 1)) - 1;    //  255

    struct Desk {
        int  x = 0, y = 0, z = 0;
        bool operator==(const Desk&) const = default;
    };

    struct Decoded {
        int  monitor = 0;
        Desk desk;
    };

    constexpr bool inRange(const Desk d) {
        return d.x >= COORD_MIN && d.x <= COORD_MAX && d.y >= COORD_MIN && d.y <= COORD_MAX && d.z >= COORD_MIN && d.z <= COORD_MAX;
    }

    constexpr uint32_t zigzag(const int n) {
        return n >= 0 ? static_cast<uint32_t>(n) * 2 : static_cast<uint32_t>(-n) * 2 - 1;
    }

    constexpr int unzigzag(const uint32_t u) {
        return (u & 1) ? -static_cast<int>((u + 1) / 2) : static_cast<int>(u / 2);
    }

    constexpr uint32_t morton3(const uint32_t a, const uint32_t b, const uint32_t c) {
        uint32_t m = 0;
        for (int i = 0; i < AXIS_BITS; ++i) {
            m |= ((a >> i) & 1u) << (3 * i);
            m |= ((b >> i) & 1u) << (3 * i + 1);
            m |= ((c >> i) & 1u) << (3 * i + 2);
        }
        return m;
    }

    // Workspace id of a desk on the monitor with that index in the sync set; 0 if the desk is
    // outside the coordinate range.
    constexpr int64_t encode(const int monitor, const Desk d) {
        if (monitor < 0 || !inRange(d))
            return 0;
        return monitor * MONITOR_SPAN + morton3(zigzag(d.x), zigzag(d.y), zigzag(d.z)) + 1;
    }

    // Monitor index and desk of a workspace id; nothing for an id outside the grid
    // (monitorCount monitors take part in it).
    constexpr std::optional<Decoded> decode(const int64_t id, const int monitorCount) {
        if (id < 1 || id > monitorCount * MONITOR_SPAN)
            return std::nullopt;
        const auto     monitor = static_cast<int>((id - 1) / MONITOR_SPAN);
        const auto     m       = static_cast<uint32_t>((id - 1) % MONITOR_SPAN);
        uint32_t       a = 0, b = 0, c = 0;
        for (int i = 0; i < AXIS_BITS; ++i) {
            a |= ((m >> (3 * i)) & 1u) << i;
            b |= ((m >> (3 * i + 1)) & 1u) << i;
            c |= ((m >> (3 * i + 2)) & 1u) << i;
        }
        return Decoded{.monitor = monitor, .desk = {.x = unzigzag(a), .y = unzigzag(b), .z = unzigzag(c)}};
    }

    // The scheme this one replaced numbered 20 x 10 cells per layer, and the binds still say
    // "num 1".."num 10": cell n of the row of the login desk, which was cell 11 and is home now.
    constexpr int  LEGACY_COLUMNS     = 20;
    constexpr int  LEGACY_CELLS       = 200;
    constexpr int  LEGACY_HOME_COLUMN = 10;

    constexpr std::optional<Desk> fromLegacyCell(const int cell, const int z) {
        if (cell < 1 || cell > LEGACY_CELLS)
            return std::nullopt;
        return Desk{.x = (cell - 1) % LEGACY_COLUMNS - LEGACY_HOME_COLUMN, .y = (cell - 1) / LEGACY_COLUMNS, .z = z};
    }
}
