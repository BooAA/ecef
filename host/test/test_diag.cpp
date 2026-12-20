// SPDX-License-Identifier: GPL-3.0-or-later
//
// Unit tests for probeVaapiRuntimeState() (host.log VA-API modifier parsing).
#include "vaapi_runtime_state.h"

#include <cassert>
#include <cstdio>
#include <fstream>
#include <string>
#include <unistd.h>

namespace {

struct TempLog {
    std::string path;
    explicit TempLog(const std::string &content)
    {
        char tmpl[] = "/tmp/ecef-test-diag-XXXXXX";
        int fd = mkstemp(tmpl);
        assert(fd >= 0);
        close(fd);
        path = tmpl;
        std::ofstream out(path, std::ios::trunc);
        assert(out.is_open());
        out << content;
    }
    ~TempLog()
    {
        std::remove(path.c_str());
    }
};

} // namespace

int main()
{
    // 1. CreateSurfaces success alone must NOT claim hw + LINEAR.
    {
        TempLog log(
            "==== ecef-host 2026-12-19 01:00:00 pid=101 ====\n"
            "ecef-vaapi: ARGB CreateSurfaces usage_hints=0x0 attrs=2 linear_req=1 status=0(success)\n"
            "ecef-vaapi: VPP output: 1 LINEAR 1920x1080 surfaces\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 101);
        assert(st.decodePath.empty());
        assert(st.vppModifier.empty());
        assert(st.disabledReason.empty());
    }

    // 2. Post-export modifier 0x0 -> hw + LINEAR.
    {
        TempLog log(
            "==== ecef-host 2026-12-19 01:01:00 pid=102 ====\n"
            "ecef-vaapi: ARGB CreateSurfaces usage_hints=0x0 attrs=2 linear_req=1 status=0(success)\n"
            "ecef-vaapi: VPP output layout safe for X11 import (modifier 0x0)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 102);
        assert(st.decodePath == "hw + LINEAR");
        assert(st.vppModifier == "0x0");
        assert(st.disabledReason.empty());
    }

    // 3. Post-export modifier 0xffffffffffffff (DRM_FORMAT_MOD_INVALID) -> hw + implicit.
    {
        TempLog log(
            "==== ecef-host 2026-12-19 01:02:00 pid=103 ====\n"
            "ecef-vaapi: VPP output layout safe for X11 import (modifier 0xffffffffffffff)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 103);
        assert(st.decodePath == "hw + implicit");
        assert(st.vppModifier == "0xffffffffffffff");
        assert(st.disabledReason.empty());
    }

    // 4. Native Wayland tiled modifier -> hw + 0x100000000000009 (NOT forced linear, NOT sw-fallback).
    {
        TempLog log(
            "==== ecef-host 2026-12-19 01:03:00 pid=104 ====\n"
            "ecef-vaapi: ARGB CreateSurfaces usage_hints=0x4 attrs=1 linear_req=0 status=0(success)\n"
            "ecef-vaapi: VPP output layout native (modifier 0x100000000000009)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 104);
        assert(st.decodePath == "hw + 0x100000000000009");
        assert(st.vppModifier == "0x100000000000009");
        assert(st.disabledReason.empty());
    }

    // 5. X11 unsafe non-linear modifier -> sw-fallback with disabled reason.
    {
        TempLog log(
            "==== ecef-host 2026-12-19 01:04:00 pid=105 ====\n"
            "ecef-vaapi: hw decode disabled: non-linear modifier 0x100000000000009 "
            "on implicit-layout X11 import; falling back to software decode\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 105);
        assert(st.decodePath == "sw-fallback");
        assert(st.vppModifier == "0x100000000000009");
        assert(st.disabledReason.find("hw decode disabled: non-linear modifier 0x100000000000009") == 0);
    }

    // 6. Session boundary isolation: older session disabled does not leak into newer session.
    {
        TempLog log(
            "==== ecef-host 2026-12-19 01:05:00 pid=106 ====\n"
            "ecef-vaapi: hw decode disabled: non-linear modifier 0xdeadbeef\n"
            "==== ecef-host 2026-12-19 01:06:00 pid=107 ====\n"
            "ecef-vaapi: VPP output layout safe for X11 import (modifier 0x0)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 107);
        assert(st.decodePath == "hw + LINEAR");
        assert(st.vppModifier == "0x0");
        assert(st.disabledReason.empty());
    }

    // 7. DRI3 1.2 tiled zero-copy import on X11.
    {
        TempLog log(
            "==== ecef-host 2026-12-20 01:00:00 pid=108 ====\n"
            "ecef-vaapi: VPP output layout DRI3 1.2 (modifier 0x100000000000009)\n"
            "ecef-vaapi: DRI3 1.2 PixmapFromBuffers import active (modifier 0x100000000000009, planes=1)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 108);
        assert(st.decodePath == "hw + 0x100000000000009 (DRI3 1.2)");
        assert(st.vppModifier == "0x100000000000009");
        assert(st.disabledReason.empty());
    }

    // 8. DRI3 1.2 modifier rejected -> latched LINEAR fallback with reason surfaced.
    {
        TempLog log(
            "==== ecef-host 2026-12-20 01:01:00 pid=109 ====\n"
            "ecef-vaapi: DRI3 1.2 modifier 0x100000000000009 rejected (forced test failure); latching LINEAR fallback\n"
            "ecef-vaapi: VPP output layout safe for X11 import (modifier 0x0)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 109);
        assert(st.decodePath == "hw + LINEAR (dri3-modifier-import failed: forced test failure)");
        assert(st.vppModifier == "0x0");
        assert(st.disabledReason.empty());
    }

    // 9. DRI3 1.2 PixmapFromBuffers runtime failure -> latched LINEAR fallback reason.
    {
        TempLog log(
            "==== ecef-host 2026-12-20 01:02:00 pid=110 ====\n"
            "ecef-vaapi: DRI3 1.2 PixmapFromBuffers failed (modifier 0x100000000000009: BadMatch); latching LINEAR fallback\n"
            "ecef-vaapi: VPP output layout safe for X11 import (modifier 0x0)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 110);
        assert(st.decodePath == "hw + LINEAR (dri3-modifier-import failed: modifier 0x100000000000009: BadMatch)");
        assert(st.vppModifier == "0x0");
    }

    // 10. AMD implicit modifier under DRI3 1.2 -> hw + implicit.
    {
        TempLog log(
            "==== ecef-host 2026-12-20 01:03:00 pid=111 ====\n"
            "ecef-vaapi: VPP output layout DRI3 1.2 (modifier 0xffffffffffffff)\n");
        const auto st = ecef::probeVaapiRuntimeState(log.path, 111);
        assert(st.decodePath == "hw + implicit");
        assert(st.vppModifier == "0xffffffffffffff");
    }

    std::printf("test_diag: all assertions passed\n");
    return 0;
}
