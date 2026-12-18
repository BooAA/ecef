// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pre-zygote Widevine CDM discovery and Chromium Linux hint-file registration.
// Pure C++20 (no CEF headers) so it can be unit-tested independently.
#pragma once

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <unistd.h>
#include <vector>

namespace ecef {

inline constexpr const char *kWidevineCdmPathArg = "--widevine-cdm-path";
inline constexpr const char *kWidevineCdmPathEnv = "ECEF_WIDEVINE_CDM_PATH";

inline const char *widevinePlatformSubdir()
{
#if defined(__aarch64__)
    return "_platform_specific/linux_arm64/libwidevinecdm.so";
#else
    return "_platform_specific/linux_x64/libwidevinecdm.so";
#endif
}

inline std::string validateWidevineCdmDir(const std::string &dir)
{
    if (dir.empty()) return {};
    namespace fs = std::filesystem;
    std::error_code ec;
    fs::path base(dir);
    if (!fs::is_directory(base, ec)) return {};
    if (!fs::is_regular_file(base / "manifest.json", ec)) return {};
    if (!fs::is_regular_file(base / widevinePlatformSubdir(), ec)) return {};
    fs::path canon = fs::canonical(base, ec);
    if (ec) return base.lexically_normal().string();
    return canon.string();
}

inline bool isWidevineDisabledToken(const std::string &val)
{
    return val == "none" || val == "off" || val == "0" || val == "false";
}

inline std::string defaultUserWidevineCdmDir(const char *xdgDataHome = nullptr,
                                             const char *homeDir = nullptr)
{
    namespace fs = std::filesystem;
    if (xdgDataHome && *xdgDataHome) {
        return (fs::path(xdgDataHome) / "ecef" / "WidevineCdm").string();
    }
    if (homeDir && *homeDir) {
        return (fs::path(homeDir) / ".local" / "share" / "ecef" / "WidevineCdm").string();
    }
    return {};
}

// Resolves the Widevine CDM directory.
// Priority:
//   1. explicitArg (--widevine-cdm-path) unless empty or "auto"
//   2. envValue (ECEF_WIDEVINE_CDM_PATH) unless empty or "auto"
//   3. Auto-detect order:
//      a. ${XDG_DATA_HOME:-$HOME/.local/share}/ecef/WidevineCdm (per-user fetch-widevine install)
//      b. <exeDir>/WidevineCdm (bundle-local alongside ecef-host/libcef.so)
//      c. <exeDir>/../../WidevineCdm (bundle root WidevineCdm/)
//      d. /opt/google/chrome/WidevineCdm
inline std::string detectWidevineCdmDir(const std::string &exeDir,
                                        const std::string &explicitArg,
                                        const char *envValue,
                                        const char *xdgDataHome = std::getenv("XDG_DATA_HOME"),
                                        const char *homeDir = std::getenv("HOME"))
{
    if (!explicitArg.empty() && explicitArg != "auto") {
        if (isWidevineDisabledToken(explicitArg)) return {};
        return validateWidevineCdmDir(explicitArg);
    }
    if (envValue && *envValue && std::strcmp(envValue, "auto") != 0) {
        std::string envStr(envValue);
        if (isWidevineDisabledToken(envStr)) return {};
        return validateWidevineCdmDir(envStr);
    }

    namespace fs = std::filesystem;
    std::vector<std::string> candidates;
    std::string userDir = defaultUserWidevineCdmDir(xdgDataHome, homeDir);
    if (!userDir.empty()) {
        candidates.push_back(std::move(userDir));
    }
    if (!exeDir.empty()) {
        candidates.push_back((fs::path(exeDir) / "WidevineCdm").string());
        candidates.push_back((fs::path(exeDir) / ".." / ".." / "WidevineCdm").string());
    }
    candidates.push_back("/opt/google/chrome/WidevineCdm");

    for (const auto &cand : candidates) {
        std::string valid = validateWidevineCdmDir(cand);
        if (!valid.empty()) return valid;
    }
    return {};
}

inline std::string jsonEscapeString(const std::string &in)
{
    std::string out;
    out.reserve(in.size() + 8);
    for (char ch : in) {
        const auto c = static_cast<unsigned char>(ch);
        switch (c) {
        case '"':  out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n";  break;
        case '\r': out += "\\r";  break;
        case '\t': out += "\\t";  break;
        default:
            if (c < 0x20) {
                char buf[8];
                std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                out += buf;
            } else {
                out.push_back(static_cast<char>(c));
            }
            break;
        }
    }
    return out;
}

// Writes (or removes, when cdmDir is empty) Chromium's Linux pre-zygote
// Widevine hint file: <profileDir>/WidevineCdm/latest-component-updated-widevine-cdm
// Must be called BEFORE CefInitialize() so ChromeMainDelegate / cdm_registration.cc
// registers the CDM before the zygote forks renderer/utility processes.
inline bool prepareWidevineHintFile(const std::string &profileDir,
                                    const std::string &cdmDir)
{
    if (profileDir.empty()) return false;
    namespace fs = std::filesystem;
    std::error_code ec;
    fs::path wvDir = fs::path(profileDir) / "WidevineCdm";
    fs::path hintPath = wvDir / "latest-component-updated-widevine-cdm";

    if (cdmDir.empty()) {
        fs::remove(hintPath, ec);
        return true;
    }

    fs::create_directories(wvDir, ec);
    if (ec) return false;

    fs::path tmpPath = wvDir / ("latest-component-updated-widevine-cdm.tmp." +
                                std::to_string(static_cast<long>(getpid())));
    {
        std::ofstream ofs(tmpPath, std::ios::binary | std::ios::trunc);
        if (!ofs) return false;
        ofs << "{\"Path\":\"" << jsonEscapeString(cdmDir) << "\"}\n";
        ofs.flush();
        if (!ofs.good()) {
            ofs.close();
            fs::remove(tmpPath, ec);
            return false;
        }
    }
    fs::rename(tmpPath, hintPath, ec);
    if (ec) {
        fs::remove(tmpPath, ec);
        return false;
    }
    return true;
}

inline std::string readWidevineVersion(const std::string &cdmDir)
{
    if (cdmDir.empty()) return {};
    std::ifstream ifs(std::filesystem::path(cdmDir) / "manifest.json", std::ios::binary);
    if (!ifs) return {};
    std::string content((std::istreambuf_iterator<char>(ifs)),
                        std::istreambuf_iterator<char>());
    // Locate top-level "version" field (avoiding "manifest_version" / "minimum_chrome_version").
    size_t pos = 0;
    while ((pos = content.find("\"version\"", pos)) != std::string::npos) {
        size_t colon = content.find(':', pos + 9);
        if (colon == std::string::npos) break;
        size_t q1 = content.find('"', colon + 1);
        if (q1 == std::string::npos) break;
        size_t q2 = content.find('"', q1 + 1);
        if (q2 == std::string::npos) break;
        return content.substr(q1 + 1, q2 - q1 - 1);
    }
    return {};
}

} // namespace ecef
