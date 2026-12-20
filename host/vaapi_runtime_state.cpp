// SPDX-License-Identifier: GPL-3.0-or-later
#include "vaapi_runtime_state.h"

#include <cerrno>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <string>

namespace ecef {

namespace {

constexpr uint64_t kDrmFormatModInvalid = 0x00ffffffffffffffULL;

std::string envOrEmpty(const char *name)
{
    const char *v = std::getenv(name);
    return v ? std::string(v) : std::string();
}

std::string trimRight(std::string s)
{
    while (!s.empty() && (s.back() == '\n' || s.back() == '\r' ||
                          s.back() == ' ' || s.back() == '\t')) {
        s.pop_back();
    }
    return s;
}

std::string extractHexModifier(const std::string &s)
{
    size_t pos = s.find("0x");
    if (pos == std::string::npos) pos = s.find("0X");
    if (pos == std::string::npos) return {};
    size_t end = pos + 2;
    while (end < s.size() &&
           ((s[end] >= '0' && s[end] <= '9') ||
            (s[end] >= 'a' && s[end] <= 'f') ||
            (s[end] >= 'A' && s[end] <= 'F'))) {
        ++end;
    }
    if (end == pos + 2) return {};
    std::string hex = s.substr(pos, end - pos);
    hex[1] = 'x';
    for (size_t i = 2; i < hex.size(); ++i) {
        if (hex[i] >= 'A' && hex[i] <= 'F') {
            hex[i] = static_cast<char>(hex[i] - 'A' + 'a');
        }
    }
    return hex;
}

std::string classifyExportedModifier(const std::string &mod)
{
    errno = 0;
    char *end = nullptr;
    const unsigned long long val = std::strtoull(mod.c_str(), &end, 16);
    if (errno == 0 && end && *end == '\0') {
        if (val == 0ULL) return "hw + LINEAR";
        if (val == kDrmFormatModInvalid) return "hw + implicit";
    }
    return "hw + " + mod;
}

} // namespace

VaapiRuntimeState probeVaapiRuntimeState(const std::string &logFile, pid_t hostPid)
{
    VaapiRuntimeState st;
    std::string path = logFile;
    if (path.empty()) {
        path = envOrEmpty("ECEF_HOST_LOG_FILE");
    }
    if (path.empty()) return st;

    std::ifstream f(path);
    if (!f.is_open()) return st;

    const std::string pidTag = hostPid > 0 ? ("pid=" + std::to_string(static_cast<long>(hostPid))) : "";
    bool sawOwnSession = false;
    std::string dri3FallbackReason;

    std::string line;
    while (std::getline(f, line)) {
        if (line.find("==== ecef-host ") != std::string::npos) {
            // Reset at every session boundary so stale warnings from an older
            // host run in an appended host.log never leak into this session.
            st = VaapiRuntimeState{};
            dri3FallbackReason.clear();
            if (!pidTag.empty() && line.find(pidTag) != std::string::npos) {
                sawOwnSession = true;
            } else if (sawOwnSession) {
                // Another host started after us in the same log file; stop.
                break;
            }
            continue;
        }

        const size_t disPos = line.find("hw decode disabled:");
        if (disPos != std::string::npos) {
            st.disabledReason = trimRight(line.substr(disPos));
            const std::string mod = extractHexModifier(st.disabledReason);
            if (!mod.empty()) {
                st.vppModifier = mod;
            }
            st.decodePath = "sw-fallback";
            continue;
        }

        if (line.find("latching LINEAR fallback") != std::string::npos &&
            (line.find("DRI3 1.2 modifier") != std::string::npos ||
             line.find("DRI3 1.2 PixmapFromBuffers failed") != std::string::npos)) {
            const size_t lp = line.find('(');
            const size_t rp = (lp != std::string::npos) ? line.find(')', lp + 1) : std::string::npos;
            if (lp != std::string::npos && rp != std::string::npos && rp > lp + 1) {
                dri3FallbackReason = line.substr(lp + 1, rp - lp - 1);
            } else {
                dri3FallbackReason = "modifier rejected";
            }
            continue;
        }

        // Only post-export modifier lines prove the actual VPP output layout;
        // CreateSurfaces success alone never proves LINEAR (e.g. Intel iHD
        // ignores VASurfaceAttribDRMFormatModifiers).
        if (line.find("VPP output layout safe for X11 import") != std::string::npos ||
            line.find("VPP output layout DRI3 1.2") != std::string::npos ||
            line.find("DRI3 1.2 PixmapFromBuffers import active") != std::string::npos ||
            line.find("VPP output layout native") != std::string::npos ||
            (line.find("ecef-vaapi:") != std::string::npos &&
             line.find("modifier 0x") != std::string::npos)) {
            const std::string mod = extractHexModifier(line);
            if (!mod.empty()) {
                st.vppModifier = mod;
                if (st.disabledReason.empty()) {
                    std::string base = classifyExportedModifier(mod);
                    if (!dri3FallbackReason.empty()) {
                        st.decodePath = base + " (dri3-modifier-import failed: " + dri3FallbackReason + ")";
                    } else if (line.find("DRI3 1.2") != std::string::npos &&
                               base != "hw + implicit") {
                        st.decodePath = base + " (DRI3 1.2)";
                    } else {
                        st.decodePath = base;
                    }
                }
            }
        }
    }
    return st;
}

} // namespace ecef
