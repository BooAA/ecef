// SPDX-License-Identifier: GPL-3.0-or-later
//
// Wayland desktop-portal availability check for getDisplayMedia.
// Pure C++ + dynamic libgio-2.0 lookup (no extra link-time dependencies).
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <dlfcn.h>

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

namespace detail {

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

    bool gioMissing = false;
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
        if (!gio) {
            gioMissing = true;
            return false;
        }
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
        if (!addrForBus || !connForAddr || !callSync || !closeSync || !variantNew ||
            !variantGet || !variantTypeStr || !variantChildVal || !variantNChildren ||
            !variantGetChild || !variantGetVariant || !variantGetUint32 ||
            !variantUnref || !objectUnref || !gFree || !errFree) {
            gioMissing = true;
            return false;
        }
        return true;
    }

    void *openSessionBus() const {
        constexpr int kBusTypeSession = 2;              // G_BUS_TYPE_SESSION
        constexpr int kConnFlags = (1 << 0) | (1 << 3); // AUTHENTICATION_CLIENT | MESSAGE_BUS_CONNECTION
        void *err = nullptr;
        char *addr = addrForBus(kBusTypeSession, nullptr, &err);
        if (err) {
            errFree(err);
            err = nullptr;
        }
        if (!addr) return nullptr;
        void *conn = connForAddr(addr, kConnFlags, nullptr, nullptr, &err);
        gFree(addr);
        if (err) {
            errFree(err);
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

    bool hasServiceOnBus(void *conn, const char *serviceName, int timeoutMs) const {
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
            errFree(err);
            err = nullptr;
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
                errFree(err);
                err = nullptr;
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

// Queries the active D-Bus session bus to check whether `serviceName`
// (typically "org.freedesktop.portal.Desktop") is currently owned or
// activatable.  Uses a fresh private GDBusConnection from the current
// DBUS_SESSION_BUS_ADDRESS so it never shares or caches a singleton bus.
inline bool isDbusServiceAvailable(const char *serviceName, int timeoutMs = 500)
{
    if (!serviceName || !*serviceName) return false;

    detail::GioDbusApi api;
    if (!api.load()) return api.gioMissing; // Fail open if GIO is unavailable.

    void *conn = api.openSessionBus();
    if (!conn) return false;

    bool found = api.hasServiceOnBus(conn, serviceName, timeoutMs);
    api.closeSessionBus(conn);
    return found;
}

// Verifies that org.freedesktop.portal.Desktop is present AND actually exports
// org.freedesktop.portal.ScreenCast (version >= 1) on /org/freedesktop/portal/desktop.
// WHY: Minimal desktops can own org.freedesktop.portal.Desktop (e.g. for
// FileChooser/Settings) without any ScreenCast backend; checking ScreenCast
// version prevents getDisplayMedia() from resolving with a dead track.
inline bool isScreenCastPortalAvailable(int timeoutMs = 500)
{
    detail::GioDbusApi api;
    if (!api.load()) return api.gioMissing; // Fail open if GIO is unavailable.

    void *conn = api.openSessionBus();
    if (!conn) return false;

    bool ok = false;
    if (api.hasServiceOnBus(conn, "org.freedesktop.portal.Desktop", timeoutMs)) {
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
            api.errFree(err);
            err = nullptr;
        }
        if (res) {
            const char *ts = api.variantTypeStr(res);
            if (ts && std::strcmp(ts, "(v)") == 0) {
                void *boxed = api.variantChildVal(res, 0);
                if (boxed) {
                    void *inner = api.variantGetVariant(boxed);
                    if (inner) {
                        const char *its = api.variantTypeStr(inner);
                        if (its && std::strcmp(its, "u") == 0) {
                            ok = (api.variantGetUint32(inner) >= 1);
                        }
                        api.variantUnref(inner);
                    }
                    api.variantUnref(boxed);
                }
            }
            api.variantUnref(res);
        }
    }

    api.closeSessionBus(conn);
    return ok;
}

} // namespace ecef
