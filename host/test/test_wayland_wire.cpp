// SPDX-License-Identifier: GPL-3.0-or-later
#include "wayland_clipboard.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::exit(1); \
    } \
} while (0)

static void appendU32(std::vector<uint8_t> &out, uint32_t v)
{
    uint8_t b[4];
    std::memcpy(b, &v, 4);
    out.insert(out.end(), b, b + 4);
}

static void appendWireStr(std::vector<uint8_t> &out, const char *s)
{
    uint32_t len = static_cast<uint32_t>(std::strlen(s) + 1);
    appendU32(out, len);
    out.insert(out.end(), reinterpret_cast<const uint8_t *>(s),
               reinterpret_cast<const uint8_t *>(s) + len);
    while (out.size() % 4 != 0) out.push_back(0);
}

static void appendWlMsg(std::vector<uint8_t> &out, uint32_t objId, uint16_t opcode,
                        const std::vector<uint8_t> &payload)
{
    uint32_t total = static_cast<uint32_t>(8 + payload.size());
    appendU32(out, objId);
    appendU32(out, (total << 16) | static_cast<uint32_t>(opcode));
    out.insert(out.end(), payload.begin(), payload.end());
}

// Verify WaylandClipboard::init() records xdg_wm_base version even when the
// compositor omits data-control clipboard globals (testing v5 fallback vs v6).
static void testXdgWmBaseVersionProbe(uint32_t advertisedVer)
{
    char dirTmpl[] = "/tmp/ecef-wl-wire-XXXXXX";
    char *dir = mkdtemp(dirTmpl);
    CHECK(dir != nullptr);
    std::string sockPath = std::string(dir) + "/wl-0";

    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    CHECK(srv >= 0);
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::memcpy(addr.sun_path, sockPath.c_str(), sockPath.size() + 1);
    CHECK(bind(srv, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
    CHECK(listen(srv, 1) == 0);

    std::thread server([srv, advertisedVer]() {
        int cli = accept(srv, nullptr, nullptr);
        if (cli >= 0) {
            uint8_t req[64];
            (void)recv(cli, req, sizeof(req), 0);
            std::vector<uint8_t> reply;
            std::vector<uint8_t> g1;
            appendU32(g1, 1);
            appendWireStr(g1, "xdg_wm_base");
            appendU32(g1, advertisedVer);
            appendWlMsg(reply, 2 /* registryId */, 0 /* global */, g1);
            std::vector<uint8_t> done;
            appendU32(done, 1);
            appendWlMsg(reply, 3 /* syncCbId */, 0 /* done */, done);
            (void)send(cli, reply.data(), reply.size(), MSG_NOSIGNAL);
            // Wait briefly for client to read before closing.
            uint8_t drain[16];
            (void)recv(cli, drain, sizeof(drain), 0);
            close(cli);
        }
        close(srv);
    });

    setenv("XDG_RUNTIME_DIR", dir, 1);
    setenv("WAYLAND_DISPLAY", "wl-0", 1);
    ecef::WaylandClipboard clip;
    bool clipOk = clip.init();
    CHECK(!clipOk); // No data-control global advertised
    CHECK(clip.xdgWmBaseVersion() == advertisedVer);

    server.join();
    unlink(sockPath.c_str());
    rmdir(dir);
}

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

    testXdgWmBaseVersionProbe(5);
    testXdgWmBaseVersionProbe(6);

    std::printf("ecef-wayland-wire-test: PASS\n");
    return 0;
}
