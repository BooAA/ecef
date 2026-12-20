// SPDX-License-Identifier: GPL-3.0-or-later
//
// Wayland desktop-portal availability check for getDisplayMedia.
// Pure C++ + dynamic libgio-2.0 lookup (no extra link-time dependencies).
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <string>
#include <unistd.h>

namespace ecef {

// Returns true when Chromium's WebRTC screen capturer will use the Wayland
// PipeWire/xdg-desktop-portal backend rather than X11 capture.
// WHY: On X11 without WAYLAND_DISPLAY (or outside a Wayland session), X11
// capture works without xdg-desktop-portal, so only gate when both
// XDG_SESSION_TYPE=wayland and WAYLAND_DISPLAY (or --wayland) are active.
inline bool waylandCaptureSession(bool hostWayland,
                                  const char *waylandDisplay,
                                  const char *xdgSessionType)
{
    if (hostWayland) return true;
    if (!waylandDisplay || !*waylandDisplay) return false;
    return xdgSessionType && std::strcmp(xdgSessionType, "wayland") == 0;
}

struct PortalProbeResult {
    bool available = false;
    std::string detail;
};

namespace detail {

// ABI-stable prefix of GLib's GError struct (glib/gerror.h).
struct MinimalGError {
    uint32_t domain;
    int code;
    char *message;
};

inline std::string takeGErrorMessage(void *&err, void (*errFree)(void *))
{
    if (!err) return {};
    const auto *ge = static_cast<const MinimalGError *>(err);
    std::string msg = (ge->message && *ge->message) ? std::string(ge->message) : "unknown GError";
    if (errFree) errFree(err);
    err = nullptr;
    return msg;
}

struct GioDbusApi {
    using AddressForBusFn = char *(*)(int, void *, void **);
    using ConnForAddrFn = void *(*)(const char *, int, void *, void *, void **);
    using CallSyncFn = void *(*)(void *, const char *, const char *, const char *,
                                 const char *, void *, const void *, int, int,
                                 void *, void **);
    using CloseSyncFn = int (*)(void *, void *, void **);
    using VariantNewFn = void *(*)(const char *, ...);
    using VariantGetFn = void (*)(void *, const char *, ...);
    using VariantTypeStrFn = const char *(*)(void *);
    using VariantGetChildValFn = void *(*)(void *, size_t);
    using VariantNChildrenFn = size_t (*)(void *);
    using VariantGetChildFn = void (*)(void *, size_t, const char *, ...);
    using VariantGetVariantFn = void *(*)(void *);
    using VariantGetUint32Fn = uint32_t (*)(void *);
    using UnrefFn = void (*)(void *);
    using FreeFn = void (*)(void *);

    AddressForBusFn addrForBus = nullptr;
    ConnForAddrFn connForAddr = nullptr;
    CallSyncFn callSync = nullptr;
    CloseSyncFn closeSync = nullptr;
    VariantNewFn variantNew = nullptr;
    VariantGetFn variantGet = nullptr;
    VariantTypeStrFn variantTypeStr = nullptr;
    VariantGetChildValFn variantChildVal = nullptr;
    VariantNChildrenFn variantNChildren = nullptr;
    VariantGetChildFn variantGetChild = nullptr;
    VariantGetVariantFn variantGetVariant = nullptr;
    VariantGetUint32Fn variantGetUint32 = nullptr;
    UnrefFn variantUnref = nullptr;
    UnrefFn objectUnref = nullptr;
    FreeFn gFree = nullptr;
    FreeFn errFree = nullptr;

    bool load() {
        void *gio = dlopen("libgio-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD);
        if (!gio) gio = dlopen("libgio-2.0.so.0", RTLD_LAZY);
        if (!gio) return false;
        addrForBus = reinterpret_cast<AddressForBusFn>(dlsym(gio, "g_dbus_address_get_for_bus_sync"));
        connForAddr = reinterpret_cast<ConnForAddrFn>(dlsym(gio, "g_dbus_connection_new_for_address_sync"));
        callSync = reinterpret_cast<CallSyncFn>(dlsym(gio, "g_dbus_connection_call_sync"));
        closeSync = reinterpret_cast<CloseSyncFn>(dlsym(gio, "g_dbus_connection_close_sync"));
        variantNew = reinterpret_cast<VariantNewFn>(dlsym(gio, "g_variant_new"));
        variantGet = reinterpret_cast<VariantGetFn>(dlsym(gio, "g_variant_get"));
        variantTypeStr = reinterpret_cast<VariantTypeStrFn>(dlsym(gio, "g_variant_get_type_string"));
        variantChildVal = reinterpret_cast<VariantGetChildValFn>(dlsym(gio, "g_variant_get_child_value"));
        variantNChildren = reinterpret_cast<VariantNChildrenFn>(dlsym(gio, "g_variant_n_children"));
        variantGetChild = reinterpret_cast<VariantGetChildFn>(dlsym(gio, "g_variant_get_child"));
        variantGetVariant = reinterpret_cast<VariantGetVariantFn>(dlsym(gio, "g_variant_get_variant"));
        variantGetUint32 = reinterpret_cast<VariantGetUint32Fn>(dlsym(gio, "g_variant_get_uint32"));
        variantUnref = reinterpret_cast<UnrefFn>(dlsym(gio, "g_variant_unref"));
        objectUnref = reinterpret_cast<UnrefFn>(dlsym(gio, "g_object_unref"));
        gFree = reinterpret_cast<FreeFn>(dlsym(gio, "g_free"));
        errFree = reinterpret_cast<FreeFn>(dlsym(gio, "g_error_free"));
        return addrForBus && connForAddr && callSync && closeSync && variantNew &&
               variantGet && variantTypeStr && variantChildVal && variantNChildren &&
               variantGetChild && variantGetVariant && variantGetUint32 &&
               variantUnref && objectUnref && gFree && errFree;
    }

    void *openSessionBus(std::string *errOut = nullptr) const {
        constexpr int kBusTypeSession = 2;              // G_BUS_TYPE_SESSION
        constexpr int kConnFlags = (1 << 0) | (1 << 3); // AUTHENTICATION_CLIENT | MESSAGE_BUS_CONNECTION
        void *err = nullptr;
        char *addr = addrForBus(kBusTypeSession, nullptr, &err);
        if (err) {
            if (errOut) *errOut = "g_dbus_address_get_for_bus_sync: " + takeGErrorMessage(err, errFree);
            else errFree(err);
            err = nullptr;
        }
        if (!addr) return nullptr;
        void *conn = connForAddr(addr, kConnFlags, nullptr, nullptr, &err);
        gFree(addr);
        if (err) {
            if (errOut) *errOut = "g_dbus_connection_new_for_address_sync: " + takeGErrorMessage(err, errFree);
            else errFree(err);
            err = nullptr;
        }
        return conn;
    }

    void closeSessionBus(void *conn) const {
        if (!conn) return;
        void *err = nullptr;
        closeSync(conn, nullptr, &err);
        if (err) errFree(err);
        objectUnref(conn);
    }

    bool hasServiceOnBus(void *conn,
                         const char *serviceName,
                         int timeoutMs,
                         std::string *errOut = nullptr) const {
        constexpr int kCallFlagsNone = 0;
        void *err = nullptr;
        bool found = false;

        // 1. Fast path: already owned on the session bus.
        void *hasOwnerRes = callSync(conn,
                                     "org.freedesktop.DBus",
                                     "/org/freedesktop/DBus",
                                     "org.freedesktop.DBus",
                                     "NameHasOwner",
                                     variantNew("(s)", serviceName),
                                     nullptr,
                                     kCallFlagsNone,
                                     timeoutMs,
                                     nullptr,
                                     &err);
        if (err) {
            if (errOut) *errOut = "NameHasOwner: " + takeGErrorMessage(err, errFree);
            else errFree(err);
            return false;
        }
        if (hasOwnerRes) {
            const char *ts = variantTypeStr(hasOwnerRes);
            if (ts && std::strcmp(ts, "(b)") == 0) {
                int owned = 0;
                variantGet(hasOwnerRes, "(b)", &owned);
                found = (owned != 0);
            }
            variantUnref(hasOwnerRes);
        }

        // 2. Fallback: D-Bus activatable service (not yet started, e.g. fresh desktop).
        if (!found) {
            void *actRes = callSync(conn,
                                    "org.freedesktop.DBus",
                                    "/org/freedesktop/DBus",
                                    "org.freedesktop.DBus",
                                    "ListActivatableNames",
                                    nullptr,
                                    nullptr,
                                    kCallFlagsNone,
                                    timeoutMs,
                                    nullptr,
                                    &err);
            if (err) {
                if (errOut) *errOut = "ListActivatableNames: " + takeGErrorMessage(err, errFree);
                else errFree(err);
                return false;
            }
            if (actRes) {
                const char *ts = variantTypeStr(actRes);
                if (ts && std::strcmp(ts, "(as)") == 0) {
                    void *arr = variantChildVal(actRes, 0);
                    if (arr) {
                        const size_t n = variantNChildren(arr);
                        for (size_t i = 0; i < n; ++i) {
                            const char *name = nullptr;
                            variantGetChild(arr, i, "&s", &name);
                            if (name && std::strcmp(name, serviceName) == 0) {
                                found = true;
                                break;
                            }
                        }
                        variantUnref(arr);
                    }
                }
                variantUnref(actRes);
            }
        }
        return found;
    }
};

} // namespace detail

// Verifies that org.freedesktop.portal.Desktop is present AND actually exports
// org.freedesktop.portal.ScreenCast (version >= 1) on /org/freedesktop/portal/desktop,
// returning structured diagnostic detail (failing stage + GError message).
// WHY: Minimal desktops or portals started before the compositor can own
// org.freedesktop.portal.Desktop without any ScreenCast backend; checking
// ScreenCast version prevents getDisplayMedia() from resolving with a dead
// track and lets ecef explain the exact refusal to the user.
// NOTE: Call off TID_UI (e.g., TID_FILE_USER_BLOCKING) so slow D-Bus activation
// never stalls UI/IPC or triggers the module watchdog.
inline PortalProbeResult probeScreenCastPortal(int timeoutMs = 3000)
{
    detail::GioDbusApi api;
    if (!api.load()) {
        // Fail open only if libgio-2.0 is unavailable (matching v1.1).
        return {true, "libgio-2.0.so.0 unavailable"};
    }

    std::string busErr;
    void *conn = api.openSessionBus(&busErr);
    if (!conn) {
        return {false, busErr.empty() ? "openSessionBus failed" : busErr};
    }

    PortalProbeResult result{false, ""};
    std::string svcErr;
    if (!api.hasServiceOnBus(conn, "org.freedesktop.portal.Desktop", timeoutMs, &svcErr)) {
        result.detail = svcErr.empty()
            ? "org.freedesktop.portal.Desktop not owned or activatable on session D-Bus"
            : svcErr;
    } else {
        constexpr int kCallFlagsNone = 0;
        void *err = nullptr;
        void *res = api.callSync(conn,
                                 "org.freedesktop.portal.Desktop",
                                 "/org/freedesktop/portal/desktop",
                                 "org.freedesktop.DBus.Properties",
                                 "Get",
                                 api.variantNew("(ss)", "org.freedesktop.portal.ScreenCast", "version"),
                                 nullptr,
                                 kCallFlagsNone,
                                 timeoutMs,
                                 nullptr,
                                 &err);
        if (err) {
            result.detail = "Properties.Get(ScreenCast, version): " +
                            detail::takeGErrorMessage(err, api.errFree);
        } else if (res) {
            const char *ts = api.variantTypeStr(res);
            if (ts && std::strcmp(ts, "(v)") == 0) {
                void *boxed = api.variantChildVal(res, 0);
                if (boxed) {
                    void *inner = api.variantGetVariant(boxed);
                    if (inner) {
                        const char *its = api.variantTypeStr(inner);
                        if (its && std::strcmp(its, "u") == 0) {
                            const uint32_t ver = api.variantGetUint32(inner);
                            if (ver >= 1) {
                                result.available = true;
                                result.detail = "ScreenCast version=" + std::to_string(ver);
                            } else {
                                result.detail = "ScreenCast version=0";
                            }
                        } else {
                            result.detail = std::string("unexpected ScreenCast version type: ") +
                                            (its ? its : "<null>");
                        }
                        api.variantUnref(inner);
                    }
                    api.variantUnref(boxed);
                }
            } else {
                result.detail = std::string("unexpected Properties.Get reply type: ") +
                                (ts ? ts : "<null>");
            }
            api.variantUnref(res);
        } else {
            result.detail = "Properties.Get returned null without GError";
        }
    }

    api.closeSessionBus(conn);
    return result;
}

inline bool isScreenCastPortalAvailable(int timeoutMs = 3000)
{
    return probeScreenCastPortal(timeoutMs).available;
}

// Build a user-facing hint when org.freedesktop.portal.ScreenCast is
// unavailable on a Wayland session. Never restarts user services.
inline std::string buildScreenCastMissingHint(
    const std::string & /*detail*/,
    const char *xdgCurrentDesktop = nullptr,
    const char *portalDir = "/usr/share/xdg-desktop-portal/portals",
    bool isWaylandHost = false)
{
    const char *desk = xdgCurrentDesktop ? xdgCurrentDesktop : std::getenv("XDG_CURRENT_DESKTOP");
    bool isGnome = false;
    bool isEwm = false;
    if (desk && *desk) {
        std::string upper(desk);
        for (char &ch : upper) {
            if (ch >= 'a' && ch <= 'z') ch = static_cast<char>(ch - 'a' + 'A');
        }
        size_t pos = 0;
        while (pos <= upper.size()) {
            size_t sep = upper.find(':', pos);
            std::string tok = (sep == std::string::npos)
                ? upper.substr(pos)
                : upper.substr(pos, sep - pos);
            if (tok == "EWM") isEwm = true;
            if (tok.find("GNOME") != std::string::npos) isGnome = true;
            if (sep == std::string::npos) break;
            pos = sep + 1;
        }
    }
    if (isEwm || (isWaylandHost && !isGnome)) {
        return "Screen sharing unavailable: xdg-desktop-portal has no ScreenCast backend. "
               "Start EWM through its session launcher (ewm-session / ewm.service) or "
               "contrib/ewm-ecef-session so xdg-desktop-portal-gnome can run, and install "
               "EWM's ewm-portals.conf.";
    }
    bool gnomePortalPresent = false;
    if (portalDir && *portalDir) {
        std::string gp = std::string(portalDir) + "/gnome.portal";
        gnomePortalPresent = (access(gp.c_str(), F_OK) == 0);
    }
    if (isGnome && gnomePortalPresent) {
        return "Screen sharing unavailable: xdg-desktop-portal is running without a "
               "ScreenCast backend (xdg-desktop-portal-gnome inactive). Try: "
               "systemctl --user restart xdg-desktop-portal-gnome xdg-desktop-portal";
    }
    return "Screen sharing unavailable: xdg-desktop-portal ScreenCast backend is "
           "missing. Install or enable a portal backend with ScreenCast "
           "(e.g. xdg-desktop-portal-gnome, xdg-desktop-portal-kde, or xdg-desktop-portal-wlr).";
}

} // namespace ecef
