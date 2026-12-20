// SPDX-License-Identifier: GPL-3.0-or-later
//
// Diagnostics for `ecef-bug-report' (ECEF_CMD_DIAG -> ECEF_EVT_DIAG): GPU, DRM
// render nodes, VA-API driver, and X server configuration.  Collected only on
// request, never at startup.
#pragma once

#include "vaapi_runtime_state.h"

#include "include/cef_values.h"

#include <X11/Xlib.h>
#include <functional>
#include <string>

namespace ecef {

// Synchronous, cheap facts (UI thread): GL vendor/renderer/version strings via
// dynamic EGL / GLX offscreen pbuffer context.
CefRefPtr<CefDictionaryValue> probeGlInfo(Display *x11Dpy);

// Synchronous DRM render node inventory from /sys/class/drm/renderD*.
CefRefPtr<CefListValue> probeDrmNodes();

// Synchronous X11 server vendor, release, and extension presence (DRI3,
// Present, XWAYLAND, GLX).  Returns empty dict when dpy is null.
CefRefPtr<CefDictionaryValue> probeX11Info(Display *dpy);

// VA-API facts via dlopen(libva.so.2 / libva-drm.so.2) plus host-log VA-API
// runtime state parsing on a worker thread (off TID_UI).  DONE is invoked on
// TID_UI exactly once, with {"status":"timeout"} after TIMEOUT_MS.
void collectVaapiDiagnostics(int timeoutMs,
                             bool hwDecodeActive,
                             pid_t hostPid,
                             std::function<void(CefRefPtr<CefDictionaryValue>)> done);

} // namespace ecef
