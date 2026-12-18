// SPDX-License-Identifier: GPL-3.0-or-later
//
// Wayland desktop-portal availability check for getDisplayMedia.
// Pure C++ + dynamic libgio-2.0 lookup (no extra link-time dependencies).
#pragma once

#include <cstddef>
#include <cstring>
#include <dlfcn.h>

namespace ecef {

// Returns true when Chromium's WebRTC screen capturer will use the Wayland
// PipeWire/xdg-desktop-portal backend rather than X11 capture.
// WHY: On X11/Xwayland (where main.cpp unsets WAYLAND_DISPLAY when !wayland),
// XDG_SESSION_TYPE=wayland may still be inherited from a parent session; X11
// capture works without xdg-desktop-portal, so only gate when Wayland is active.
inline bool waylandCaptureSession(bool hostWayland,
                                  const char *waylandDisplay,
                                  const char *xdgSessionType)
{
    if (hostWayland) return true;
    if (!waylandDisplay || !*waylandDisplay) return false;
    return xdgSessionType && std::strcmp(xdgSessionType, "wayland") == 0;
}

// Queries the active D-Bus session bus to check whether `serviceName`
// (typically "org.freedesktop.portal.Desktop") is currently owned or
// activatable.  Uses a fresh private GDBusConnection from the current
// DBUS_SESSION_BUS_ADDRESS so it never shares or caches a singleton bus.
inline bool isDbusServiceAvailable(const char *serviceName, int timeoutMs = 500)
{
    if (!serviceName || !*serviceName) return false;

    void *gio = dlopen("libgio-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD);
    if (!gio) gio = dlopen("libgio-2.0.so.0", RTLD_LAZY);
    if (!gio) return true; // Fail open if GIO is unavailable on host.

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
    using UnrefFn = void (*)(void *);
    using FreeFn = void (*)(void *);

    auto addrForBus = reinterpret_cast<AddressForBusFn>(dlsym(gio, "g_dbus_address_get_for_bus_sync"));
    auto connForAddr = reinterpret_cast<ConnForAddrFn>(dlsym(gio, "g_dbus_connection_new_for_address_sync"));
    auto callSync = reinterpret_cast<CallSyncFn>(dlsym(gio, "g_dbus_connection_call_sync"));
    auto closeSync = reinterpret_cast<CloseSyncFn>(dlsym(gio, "g_dbus_connection_close_sync"));
    auto variantNew = reinterpret_cast<VariantNewFn>(dlsym(gio, "g_variant_new"));
    auto variantGet = reinterpret_cast<VariantGetFn>(dlsym(gio, "g_variant_get"));
    auto variantTypeStr = reinterpret_cast<VariantTypeStrFn>(dlsym(gio, "g_variant_get_type_string"));
    auto variantChildVal = reinterpret_cast<VariantGetChildValFn>(dlsym(gio, "g_variant_get_child_value"));
    auto variantNChildren = reinterpret_cast<VariantNChildrenFn>(dlsym(gio, "g_variant_n_children"));
    auto variantGetChild = reinterpret_cast<VariantGetChildFn>(dlsym(gio, "g_variant_get_child"));
    auto variantUnref = reinterpret_cast<UnrefFn>(dlsym(gio, "g_variant_unref"));
    auto objectUnref = reinterpret_cast<UnrefFn>(dlsym(gio, "g_object_unref"));
    auto gFree = reinterpret_cast<FreeFn>(dlsym(gio, "g_free"));
    auto errFree = reinterpret_cast<FreeFn>(dlsym(gio, "g_error_free"));

    if (!addrForBus || !connForAddr || !callSync || !closeSync || !variantNew ||
        !variantGet || !variantTypeStr || !variantChildVal || !variantNChildren ||
        !variantGetChild || !variantUnref || !objectUnref || !gFree || !errFree) {
        return true;
    }

    constexpr int kBusTypeSession = 2;             // G_BUS_TYPE_SESSION
    constexpr int kConnFlags = (1 << 0) | (1 << 3); // AUTHENTICATION_CLIENT | MESSAGE_BUS_CONNECTION
    constexpr int kCallFlagsNone = 0;

    void *err = nullptr;
    char *addr = addrForBus(kBusTypeSession, nullptr, &err);
    if (err) {
        errFree(err);
        err = nullptr;
    }
    if (!addr) return false;

    void *conn = connForAddr(addr, kConnFlags, nullptr, nullptr, &err);
    gFree(addr);
    if (err) {
        errFree(err);
        err = nullptr;
    }
    if (!conn) return false;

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

    closeSync(conn, nullptr, &err);
    if (err) errFree(err);
    objectUnref(conn);
    return found;
}

} // namespace ecef
