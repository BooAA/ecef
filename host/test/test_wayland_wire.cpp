// SPDX-License-Identifier: GPL-3.0-or-later
#include "wayland_clipboard.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::exit(1); \
    } \
} while (0)

int main()
{
    // Regression: 32-bit ~3u mask previously wrapped len >= 0xFFFFFFFD to padded == 0,
    // bypassing bounds check and triggering a 4 GiB heap over-read/OOM.
    for (uint32_t badLen : {0xFFFFFFFDu, 0xFFFFFFFEu, 0xFFFFFFFFu}) {
        uint8_t buf[16]{};
        std::memcpy(buf, &badLen, 4);
        size_t consumed = 0;
        std::string s = ecef::parseWaylandWireString(buf, sizeof(buf), &consumed);
        CHECK(s.empty());
        CHECK(consumed == sizeof(buf));
    }

    // Valid NUL-terminated Wayland wire string ("wl_seat" -> len=8, padded=8)
    {
        uint8_t buf[12]{};
        uint32_t len = 8;
        std::memcpy(buf, &len, 4);
        std::memcpy(buf + 4, "wl_seat\0", 8);
        size_t consumed = 0;
        std::string s = ecef::parseWaylandWireString(buf, sizeof(buf), &consumed);
        CHECK(s == "wl_seat");
        CHECK(consumed == 12);
    }

    // Empty / truncated / zero-length inputs
    {
        uint8_t buf[8]{};
        size_t consumed = 99;
        CHECK(ecef::parseWaylandWireString(buf, 3, &consumed).empty());
        CHECK(consumed == 3);
        CHECK(ecef::parseWaylandWireString(buf, 4, &consumed).empty());
        CHECK(consumed == 4);
    }

    std::printf("ecef-wayland-wire-test: PASS\n");
    return 0;
}
