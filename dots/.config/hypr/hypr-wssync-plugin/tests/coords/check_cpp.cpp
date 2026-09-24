// Checks src/coords.hpp against coords.tsv. Build and run: tests/coords/run.sh
#include "../../src/coords.hpp"

#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>

static_assert(coords::encode(0, {0, 0, 0}) == 1);
static_assert(coords::encode(2, {coords::COORD_MIN, coords::COORD_MIN, coords::COORD_MIN}) == 3 * coords::MONITOR_SPAN);
static_assert(coords::encode(0, {coords::COORD_MAX + 1, 0, 0}) == 0);
static_assert(coords::fromLegacyCell(11, 0) == coords::Desk{0, 0, 0});
static_assert(coords::fromLegacyCell(71, -1) == coords::Desk{0, 3, -1});
static_assert(coords::fromLegacyCell(1, 0) == coords::Desk{-10, 0, 0});

int main(int argc, char** argv) {
    std::ifstream table(argc > 1 ? argv[1] : "coords.tsv");
    if (!table) {
        std::fprintf(stderr, "cannot open the table\n");
        return 2;
    }
    int         rows = 0, bad = 0;
    std::string line;
    while (std::getline(table, line)) {
        std::istringstream in(line);
        int                monitor, x, y, z;
        long long          id;
        if (!(in >> monitor >> x >> y >> z >> id))
            continue;
        ++rows;
        const auto encoded = coords::encode(monitor, {x, y, z});
        const auto decoded = coords::decode(id, 3);
        if (encoded != id || !decoded || decoded->monitor != monitor || !(decoded->desk == coords::Desk{x, y, z})) {
            if (++bad <= 5)
                std::fprintf(stderr, "mismatch: %d %d %d %d -> %lld, got %lld\n", monitor, x, y, z, id, static_cast<long long>(encoded));
        }
    }
    if (coords::decode(0, 3) || coords::decode(3 * coords::MONITOR_SPAN + 1, 3) || coords::decode(-5, 3))
        ++bad, std::fprintf(stderr, "ids outside the grid must not decode\n");
    std::printf("C++: %d rows, %d mismatches\n", rows, bad);
    return bad == 0 && rows > 0 ? 0 : 1;
}
