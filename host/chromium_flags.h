// SPDX-License-Identifier: GPL-3.0-or-later
//
// Default Chromium switches for ecef-host.  Pure C++ (no CEF headers) so it
// can be unit-tested independently.
#pragma once

#include <cctype>
#include <cstdlib>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

namespace ecef {

struct ChromiumFlagOptions {
    bool wayland = false;
    bool hwVideoDecode = false;
};

inline constexpr const char *kHwVideoDecodeArg = "--hw-video-decode";
inline constexpr const char *kHwVideoDecodeEnv = "ECEF_HW_VIDEO_DECODE";
inline constexpr const char *kPdfViewerArg = "--pdf-viewer";
inline constexpr const char *kNoPdfViewerArg = "--no-pdf-viewer";
inline constexpr const char *kPdfViewerEnv = "ECEF_PDF_VIEWER";
inline constexpr const char *kEnableGeolocationArg = "--enable-geolocation";
inline constexpr const char *kEnableGeolocationEnv = "ECEF_ENABLE_GEOLOCATION";
inline constexpr const char *kRemoteDebuggingPortArg = "--remote-debugging-port";
inline constexpr const char *kPersistSessionCookiesArg = "--persist-session-cookies";
inline constexpr const char *kPersistSessionCookiesEnv = "ECEF_PERSIST_SESSION_COOKIES";

inline bool geolocationRequested(int argc, char *const *argv, const char *envValue)
{
    for (int i = 1; i < argc; ++i) {
        if (argv[i] && std::strcmp(argv[i], kEnableGeolocationArg) == 0)
            return true;
    }
    return envValue && std::strcmp(envValue, "1") == 0;
}

inline bool persistSessionCookiesRequested(int argc, char *const *argv, const char *envValue)
{
    for (int i = 1; i < argc; ++i) {
        if (argv[i] && std::strcmp(argv[i], kPersistSessionCookiesArg) == 0)
            return true;
    }
    return envValue && std::strcmp(envValue, "1") == 0;
}

inline int parseRemoteDebuggingPort(int argc, char *const *argv)
{
    auto parsePort = [](const char *s) -> int {
        if (!s || !*s) return 0;
        char *end = nullptr;
        errno = 0;
        long v = std::strtol(s, &end, 10);
        if (errno != 0 || end == s || *end != '\0' || v < 1 || v > 65535) return 0;
        return static_cast<int>(v);
    };
    int port = 0;
    for (int i = 1; i < argc; ++i) {
        if (!argv[i]) continue;
        if (std::strcmp(argv[i], kRemoteDebuggingPortArg) == 0 && i + 1 < argc) {
            int p = parsePort(argv[++i]);
            if (p > 0) port = p;
        } else if (std::strncmp(argv[i], "--remote-debugging-port=", 24) == 0) {
            int p = parsePort(argv[i] + 24);
            if (p > 0) port = p;
        }
    }
    return port;
}

// Apply a single "KEY=VALUE" string to the current process environment.
// WHY: ecef-module spawns ecef-host via C environ; passing extra env vars via
// --env=KEY=VALUE lets Emacs scope IM/session vars (e.g. XMODIFIERS) to
// ecef-host without mutating Emacs's own X11/Wayland environment.
inline bool applyEnvAssignment(const char *spec)
{
    if (!spec || !*spec) return false;
    const char *eq = std::strchr(spec, '=');
    if (!eq || eq == spec) return false;
    std::string key(spec, static_cast<size_t>(eq - spec));
    return setenv(key.c_str(), eq + 1, 1) == 0;
}

inline void applyEnvArgs(int argc, char *const *argv)
{
    for (int i = 1; i < argc; ++i) {
        if (!argv[i]) continue;
        if (std::strcmp(argv[i], "--env") == 0 && i + 1 < argc) {
            applyEnvAssignment(argv[++i]);
        } else if (std::strncmp(argv[i], "--env=", 6) == 0) {
            applyEnvAssignment(argv[i] + 6);
        }
    }
}

inline bool hwVideoDecodeRequested(int argc, char *const *argv, const char *envValue)
{
    for (int i = 1; i < argc; ++i) {
        if (argv[i] && std::strcmp(argv[i], kHwVideoDecodeArg) == 0)
            return true;
    }
    return envValue && std::strcmp(envValue, "1") == 0;
}

// True iff ecef-host runs Ozone/X11 (Xorg or Xwayland), where ANGLE/GLX
// imports VA-API VPP ARGB surfaces through modifier-less DRI3 1.0
// PixmapFromBuffer. False on native Wayland (--wayland, i.e. pwayl/pgtk + EWM),
// where Ozone/Wayland imports DMA-BUFs with explicit modifiers via
// EGL_EXT_image_dma_buf_import_modifiers and zwp_linux_dmabuf_v1.
inline bool shouldUseImplicitVaapiLayout(const ChromiumFlagOptions &o)
{
    return !o.wayland;
}

inline bool pdfViewerRequested(int argc, char *const *argv, const char *envValue)
{
    int cliOverride = -1;
    for (int i = 1; i < argc; ++i) {
        if (!argv[i]) continue;
        if (std::strcmp(argv[i], kPdfViewerArg) == 0) {
            cliOverride = 1;
        } else if (std::strcmp(argv[i], kNoPdfViewerArg) == 0) {
            cliOverride = 0;
        }
    }
    if (cliOverride >= 0) return cliOverride == 1;
    if (envValue && std::strcmp(envValue, "0") == 0) return false;
    if (envValue && std::strcmp(envValue, "1") == 0) return true;
    return true;
}

// Returns list of (switch_name, switch_value) pairs to append to CefCommandLine.
// An empty switch_value means a bare boolean switch (--name).
inline std::vector<std::pair<std::string, std::string>> defaultChromiumSwitches(
    const ChromiumFlagOptions &o)
{
    std::vector<std::pair<std::string, std::string>> sw;
    // GPU-only policy: no SwiftShader software fallback.
    sw.emplace_back("disable-software-rasterizer", "");
    // Strict site isolation with Chromium's default spare renderer (~5.5 MB PSS,
    // cuts warm first paint by ~32% from 66 ms to 45 ms).
    sw.emplace_back("site-per-process", "");
    // Disable EnableOopPrintDrivers (CEF #3729) so CefPrintHandler fires on
    // Linux instead of routing print requests past our handler.
    std::string disableFeatures =
        "SuppressFullscreenFromUnfocusedView,"
        "MediaRouter,OptimizationHints,Translate,EnableOopPrintDrivers";
    sw.emplace_back("no-first-run", "");
    sw.emplace_back("no-default-browser-check", "");
    sw.emplace_back("disable-background-networking", "");
    sw.emplace_back("disable-component-update", "");
    sw.emplace_back("disable-sync", "");
    sw.emplace_back("disable-default-apps", "");
    sw.emplace_back("disable-domain-reliability", "");
    sw.emplace_back("no-pings", "");
    // Avoid blocking startup/auth on GNOME Keyring or KWallet prompts in
    // headless or minimal WM sessions.
    sw.emplace_back("password-store", "basic");
    // Delegate HTTP 401/407 auth challenges to CefRequestHandler::GetAuthCredentials.
    sw.emplace_back("disable-chrome-login-prompt", "");
    // Avoid eagerly spawning an idle --extension-process renderer for unused
    // Chrome component extensions while keeping PDFium lazy on demand.
    sw.emplace_back("disable-component-extensions-with-background-pages", "");

    if (o.wayland) {
        sw.emplace_back("ozone-platform", "wayland");
        sw.emplace_back("class", "org.gnu.emacs.ecef");
        sw.emplace_back("enable-wayland-ime", "");
    } else {
        sw.emplace_back("ozone-platform", "x11");
    }

    // Leave Chromium's built-in MemoryPurgeInBackground at its upstream 1-4 min
    // default (matching Chrome) rather than forcing aggressive 10-15 s cache
    // eviction on short buffer switches (see docs/DECISIONS.md).
    std::string features;
    if (o.wayland) {
        // Use Viz CopyFromSurface directly on Wayland instead of blocking
        // Page.captureScreenshot on wp_presentation feedback, and map
        // xdg_toplevel::suspended to native window occlusion so hidden EWM
        // surfaces throttle without hiding CefBrowserView (avoiding blank
        // background flashes on tab switch-back).
        features = "CDPScreenshotNewSurface,WaylandWindowOcclusion";
        // Keep the last in-viewport video frame on occluded Wayland surfaces
        // instead of letting VideoFrameSubmitter::SubmitEmptyFrame() overwrite
        // the suspended wl_buffer with a blank video box at +500 ms.
        disableFeatures += ",SubmitEmptyVideoFrameWhenPageHidden";
    }
    if (o.hwVideoDecode) {
        if (!features.empty()) features += ',';
        features += "AcceleratedVideoDecodeLinuxGL";
    } else {
        // Chromium 140+ enables VA-API hardware video decode by default; disable
        // it explicitly when the user opts out (ECEF_HW_VIDEO_DECODE=0).
        sw.emplace_back("disable-accelerated-video-decode", "");
        disableFeatures += ",AcceleratedVideoDecodeLinuxGL";
    }
    sw.emplace_back("disable-features", disableFeatures);
    if (!features.empty()) {
        sw.emplace_back("enable-features", features);
    }
    return sw;
}

inline std::vector<std::pair<std::string, std::string>> parseChromiumFlagsEnv(
    const char *envValue)
{
    std::vector<std::pair<std::string, std::string>> out;
    if (!envValue || !*envValue) return out;
    const char *p = envValue;
    while (*p) {
        while (*p && std::isspace(static_cast<unsigned char>(*p))) ++p;
        if (!*p) break;
        const char *start = p;
        while (*p && !std::isspace(static_cast<unsigned char>(*p))) ++p;
        std::string tok(start, static_cast<size_t>(p - start));
        if (tok.rfind("--", 0) == 0) {
            tok.erase(0, 2);
        }
        if (tok.empty()) continue;
        size_t eq = tok.find('=');
        if (eq == std::string::npos) {
            out.emplace_back(tok, "");
        } else {
            out.emplace_back(tok.substr(0, eq), tok.substr(eq + 1));
        }
    }
    return out;
}

inline std::string mergeFeatureList(const std::string &baseList, const std::string &extraList)
{
    if (extraList.empty()) return baseList;
    if (baseList.empty()) return extraList;
    std::string out = baseList;
    size_t start = 0;
    while (start <= extraList.size()) {
        size_t comma = extraList.find(',', start);
        std::string tok = (comma == std::string::npos)
            ? extraList.substr(start)
            : extraList.substr(start, comma - start);
        if (!tok.empty()) {
            bool present = false;
            size_t bpos = 0;
            while (bpos <= out.size()) {
                size_t bcomma = out.find(',', bpos);
                std::string btok = (bcomma == std::string::npos)
                    ? out.substr(bpos)
                    : out.substr(bpos, bcomma - bpos);
                if (btok == tok) {
                    present = true;
                    break;
                }
                if (bcomma == std::string::npos) break;
                bpos = bcomma + 1;
            }
            if (!present) {
                if (!out.empty()) out.push_back(',');
                out += tok;
            }
        }
        if (comma == std::string::npos) break;
        start = comma + 1;
    }
    return out;
}

inline std::vector<std::pair<std::string, std::string>> mergeChromiumSwitches(
    const ChromiumFlagOptions &o,
    const char *envValue)
{
    auto sw = defaultChromiumSwitches(o);
    for (const auto &kv : parseChromiumFlagsEnv(envValue)) {
        bool found = false;
        for (auto &existing : sw) {
            if (existing.first != kv.first) continue;
            found = true;
            if ((kv.first == "enable-features" || kv.first == "disable-features") &&
                !kv.second.empty()) {
                existing.second = mergeFeatureList(existing.second, kv.second);
            } else {
                existing.second = kv.second;
            }
            break;
        }
        if (!found) {
            sw.push_back(kv);
        }
    }
    return sw;
}

inline std::string formatChromiumSwitches(
    const std::vector<std::pair<std::string, std::string>> &sw)
{
    std::string out;
    for (size_t i = 0; i < sw.size(); ++i) {
        if (i > 0) out += ' ';
        out += "--" + sw[i].first;
        if (!sw[i].second.empty()) {
            out += '=' + sw[i].second;
        }
    }
    return out;
}

} // namespace ecef
