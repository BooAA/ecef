// SPDX-License-Identifier: GPL-3.0-or-later
//
// Filters Chromium UI-thread XCB / XInput2 events in ecef-host before libcef
// processes them for embedded X11 parity:
// 1. Suppresses spurious ancestor FocusOut events (both core XCB_FOCUS_OUT and
//    XInput2 XCB_INPUT_FOCUS_OUT) on a focused view while the pointer remains
//    inside containerXid_ (keeping DOM menus/dropdowns open), and drops WM
//    click-to-focus grab/ungrab boundary Enter/Leave events.
//
// Event timestamps and modifier masks are never mutated here (multi-window
// click-count isolation is handled in Chromium's X11 event translation via
// scripts/patches/chromium-x11-window-click-isolation.patch).

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "host.h"
#include "view.h"

#include "include/cef_task.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <vector>
#include <xcb/xcb.h>
#include <xcb/xinput.h>

namespace {

using XcbPollFn = xcb_generic_event_t *(*)(xcb_connection_t *);
using GSignalConnectDataFn = unsigned long (*)(void *, const char *, void (*)(void),
                                               void *, void (*)(void *, void *), int);

struct CommitTrap {
    void *instance;
    void (*realCb)(void *, char *, void *);
    void *realData;
    void (*realDestroy)(void *, void *);
};

struct ImCtxEntry {
    void *ctx;
    uint32_t viewId;
};

// Tracked on TID_UI: live GtkIMContext instances registered via "commit".
std::vector<ImCtxEntry> &imContexts()
{
    static std::vector<ImCtxEntry> v;
    return v;
}

using GtkImFocusFn = void (*)(void *);
using GtkImGetPreeditFn = void (*)(void *, char **, void **, int *);
using GFreeFn = void (*)(void *);
using PangoAttrListUnrefFn = void (*)(void *);
using GtkImGetTypeFn = unsigned long (*)();
using GTypeCheckIsAFn = int (*)(void *, unsigned long);

void *gtkHandle()
{
    static void *h = nullptr;
    if (!h) {
        h = dlopen("libgtk-3.so.0", RTLD_LAZY | RTLD_NOLOAD);
        if (!h) h = dlopen("libgtk-4.so.1", RTLD_LAZY | RTLD_NOLOAD);
    }
    return h;
}

GtkImFocusFn resolveGtkImFocusIn()
{
    static GtkImFocusFn fn = nullptr;
    if (!fn) {
        if (void *h = gtkHandle()) {
            fn = reinterpret_cast<GtkImFocusFn>(dlsym(h, "gtk_im_context_focus_in"));
        }
        if (!fn) {
            fn = reinterpret_cast<GtkImFocusFn>(dlsym(RTLD_DEFAULT, "gtk_im_context_focus_in"));
        }
    }
    return fn;
}

GtkImFocusFn resolveGtkImFocusOut()
{
    static GtkImFocusFn fn = nullptr;
    if (!fn) {
        if (void *h = gtkHandle()) {
            fn = reinterpret_cast<GtkImFocusFn>(dlsym(h, "gtk_im_context_focus_out"));
        }
        if (!fn) {
            fn = reinterpret_cast<GtkImFocusFn>(dlsym(RTLD_DEFAULT, "gtk_im_context_focus_out"));
        }
    }
    return fn;
}

GtkImGetPreeditFn resolveGtkImGetPreedit()
{
    static GtkImGetPreeditFn fn = nullptr;
    if (!fn) {
        if (void *h = gtkHandle()) {
            fn = reinterpret_cast<GtkImGetPreeditFn>(dlsym(h, "gtk_im_context_get_preedit_string"));
        }
        if (!fn) {
            fn = reinterpret_cast<GtkImGetPreeditFn>(dlsym(RTLD_DEFAULT, "gtk_im_context_get_preedit_string"));
        }
    }
    return fn;
}

GFreeFn resolveGFree()
{
    static GFreeFn fn = nullptr;
    if (!fn) {
        if (void *h = dlopen("libglib-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD)) {
            fn = reinterpret_cast<GFreeFn>(dlsym(h, "g_free"));
        }
        if (!fn) {
            fn = reinterpret_cast<GFreeFn>(dlsym(RTLD_DEFAULT, "g_free"));
        }
    }
    return fn;
}

PangoAttrListUnrefFn resolvePangoAttrListUnref()
{
    static PangoAttrListUnrefFn fn = nullptr;
    if (!fn) {
        if (void *h = dlopen("libpango-1.0.so.0", RTLD_LAZY | RTLD_NOLOAD)) {
            fn = reinterpret_cast<PangoAttrListUnrefFn>(dlsym(h, "pango_attr_list_unref"));
        }
        if (!fn) {
            fn = reinterpret_cast<PangoAttrListUnrefFn>(dlsym(RTLD_DEFAULT, "pango_attr_list_unref"));
        }
    }
    return fn;
}

bool isGtkImContext(void *instance)
{
    if (!instance) return false;
    static GtkImGetTypeFn getType = nullptr;
    static GTypeCheckIsAFn checkIsA = nullptr;
    if (!getType) {
        if (void *h = gtkHandle()) {
            getType = reinterpret_cast<GtkImGetTypeFn>(dlsym(h, "gtk_im_context_get_type"));
        }
        if (!getType) {
            getType = reinterpret_cast<GtkImGetTypeFn>(dlsym(RTLD_DEFAULT, "gtk_im_context_get_type"));
        }
    }
    if (!checkIsA) {
        void *h = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD);
        if (h) {
            checkIsA = reinterpret_cast<GTypeCheckIsAFn>(dlsym(h, "g_type_check_instance_is_a"));
        }
        if (!checkIsA) {
            checkIsA = reinterpret_cast<GTypeCheckIsAFn>(dlsym(RTLD_DEFAULT, "g_type_check_instance_is_a"));
        }
    }
    if (!getType || !checkIsA) return false;
    return checkIsA(instance, getType()) != 0;
}

GSignalConnectDataFn realGSignalConnectData()
{
    static GSignalConnectDataFn fn = []() -> GSignalConnectDataFn {
        void *sym = dlsym(RTLD_NEXT, "g_signal_connect_data");
        if (!sym) {
            if (void *h = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD)) {
                sym = dlsym(h, "g_signal_connect_data");
            }
        }
        return reinterpret_cast<GSignalConnectDataFn>(sym);
    }();
    return fn;
}

void wrappedCommitCb(void *instance, char *str, void *userData)
{
    auto *trap = static_cast<CommitTrap *>(userData);
    if (!trap || !trap->realCb) return;
    ecef::Host *host = ecef::Host::activeHost();
    if (host && ecef::Host::isCefReady() && CefCurrentlyOn(TID_UI) &&
        !host->shouldAllowImeCommit()) {
        if (host->debug()) {
            std::fprintf(stderr, "ecef-host: dropping unfocused IME commit str=\"%s\"\n",
                         str ? str : "");
        }
        return;
    }
    trap->realCb(instance, str, trap->realData);
}

void wrappedCommitDestroy(void *userData, void *closure)
{
    auto *trap = static_cast<CommitTrap *>(userData);
    if (!trap) return;
    if (trap->instance) {
        auto &v = imContexts();
        v.erase(std::remove_if(v.begin(), v.end(),
                               [&](const ImCtxEntry &e) { return e.ctx == trap->instance; }),
                v.end());
    }
    if (trap->realDestroy) {
        trap->realDestroy(trap->realData, closure);
    }
    delete trap;
}

XcbPollFn realPollForEvent()
{
    static XcbPollFn fn = reinterpret_cast<XcbPollFn>(dlsym(RTLD_NEXT, "xcb_poll_for_event"));
    return fn;
}

XcbPollFn realPollForQueuedEvent()
{
    static XcbPollFn fn = reinterpret_cast<XcbPollFn>(dlsym(RTLD_NEXT, "xcb_poll_for_queued_event"));
    return fn;
}

bool handleFocusOut(ecef::Host *host, Window win, int mode, int detail)
{
    ecef::View *v = host->findViewByBrowserWindow(win);
    if (v && v->shouldSuppressBrowserFocusOut(mode, detail)) {
        if (detail != NotifyPointer && !v->isHoldingFocusForPermission()) {
            v->reassertBrowserFocus();
        }
        return true;
    }
    return false;
}

bool handleKeyPress(ecef::Host *host, Window win, unsigned int keycode, unsigned int state)
{
    ecef::View *v = host->findViewByBrowserWindow(win);
    return v && v->handleBrowserX11KeyPress(keycode, state);
}

bool handleKeyRelease(ecef::Host *host, Window win)
{
    ecef::View *v = host->findViewByBrowserWindow(win);
    return v && v->handleBrowserX11KeyRelease();
}

bool handleMouseBackForward(ecef::Host *host, Window win, uint32_t button, bool isPress)
{
    if (button != 8u && button != 9u) return false;
    ecef::View *v = host->findViewByBrowserWindow(win);
    if (!v) return false;
    if (isPress) {
        v->navigate(button == 8u ? "back" : "forward");
    }
    return true;
}

bool filterBrowserXcbEvent(xcb_connection_t *c, xcb_generic_event_t *ev)
{
    if (!ev) return false;
    thread_local bool inFilter = false;
    if (inFilter) return false;
    ecef::Host *host = ecef::Host::activeHost();
    if (!host || host->isWayland() || !ecef::Host::isCefReady() || !CefCurrentlyOn(TID_UI)) {
        return false;
    }
    // Never intercept libX11's internal xcb_poll_for_event calls on X11Embed's
    // own Display connection: calling Xlib (e.g. XQueryTree) while libX11 holds
    // dpy_->lock self-deadlocks TID_UI.
    if (host->x11() && c == host->x11()->xcbConnection()) {
        return false;
    }
    struct Guard {
        bool &flag;
        explicit Guard(bool &f) : flag(f) { flag = true; }
        ~Guard() { flag = false; }
    } guard(inFilter);

    const auto type = static_cast<uint8_t>(ev->response_type & 0x7fu);
    if (type == XCB_GE_GENERIC) {
        auto *ge = reinterpret_cast<xcb_ge_generic_event_t *>(ev);
        const int xiOp = host->x11() ? host->x11()->xiOpcode() : -1;
        if (xiOp >= 0 && ge->extension == static_cast<uint8_t>(xiOp)) {
            if (ge->event_type == XCB_INPUT_KEY_PRESS) {
                auto *kp = reinterpret_cast<xcb_input_key_press_event_t *>(ev);
                const unsigned int state =
                    (static_cast<unsigned int>(kp->mods.effective) & 0xFFu) |
                    ((static_cast<unsigned int>(kp->group.effective) & 0x3u) << 13);
                return handleKeyPress(host, static_cast<Window>(kp->event),
                                      static_cast<unsigned int>(kp->detail), state);
            }
            if (ge->event_type == XCB_INPUT_KEY_RELEASE) {
                auto *kr = reinterpret_cast<xcb_input_key_release_event_t *>(ev);
                return handleKeyRelease(host, static_cast<Window>(kr->event));
            }
            if (ge->event_type == XCB_INPUT_BUTTON_PRESS ||
                ge->event_type == XCB_INPUT_BUTTON_RELEASE) {
                auto *bp = reinterpret_cast<xcb_input_button_press_event_t *>(ev);
                if (handleMouseBackForward(host, static_cast<Window>(bp->event),
                                           static_cast<uint32_t>(bp->detail),
                                           ge->event_type == XCB_INPUT_BUTTON_PRESS)) {
                    return true;
                }
            }
            if (ge->event_type == XCB_INPUT_FOCUS_OUT) {
                auto *fo = reinterpret_cast<xcb_input_focus_out_event_t *>(ev);
                return handleFocusOut(host, static_cast<Window>(fo->event),
                                      fo->mode, fo->detail);
            }
            if (ge->event_type == XCB_INPUT_ENTER || ge->event_type == XCB_INPUT_LEAVE) {
                auto *en = reinterpret_cast<xcb_input_enter_event_t *>(ev);
                if ((en->mode == XCB_INPUT_NOTIFY_MODE_GRAB ||
                     en->mode == XCB_INPUT_NOTIFY_MODE_UNGRAB) &&
                    host->findViewByBrowserWindow(static_cast<Window>(en->event))) {
                    // Drop WM click-to-focus grab/ungrab boundary events so
                    // AllowEvents(ReplayPointer) does not synthesize a spurious
                    // mousemove with buttons=1 before mousedown.
                    return true;
                }
            }
        }
        return false;
    }

    if (type == XCB_KEY_PRESS) {
        auto *kp = reinterpret_cast<xcb_key_press_event_t *>(ev);
        return handleKeyPress(host, static_cast<Window>(kp->event),
                              static_cast<unsigned int>(kp->detail),
                              static_cast<unsigned int>(kp->state));
    }
    if (type == XCB_KEY_RELEASE) {
        auto *kr = reinterpret_cast<xcb_key_release_event_t *>(ev);
        return handleKeyRelease(host, static_cast<Window>(kr->event));
    }
    if (type == XCB_BUTTON_PRESS || type == XCB_BUTTON_RELEASE) {
        auto *bp = reinterpret_cast<xcb_button_press_event_t *>(ev);
        if (handleMouseBackForward(host, static_cast<Window>(bp->event),
                                   static_cast<uint32_t>(bp->detail),
                                   type == XCB_BUTTON_PRESS)) {
            return true;
        }
    }
    if (type == XCB_FOCUS_OUT) {
        auto *fo = reinterpret_cast<xcb_focus_out_event_t *>(ev);
        return handleFocusOut(host, static_cast<Window>(fo->event), fo->mode, fo->detail);
    }
    if (type == XCB_ENTER_NOTIFY || type == XCB_LEAVE_NOTIFY) {
        auto *en = reinterpret_cast<xcb_enter_notify_event_t *>(ev);
        if ((en->mode == XCB_NOTIFY_MODE_GRAB || en->mode == XCB_NOTIFY_MODE_UNGRAB) &&
            host->findViewByBrowserWindow(static_cast<Window>(en->event))) {
            return true;
        }
    }
    return false;
}

xcb_generic_event_t *pollFiltered(xcb_connection_t *c, XcbPollFn realFn)
{
    if (!realFn) return nullptr;
    while (true) {
        xcb_generic_event_t *ev = realFn(c);
        if (!ev) return nullptr;
        if (!filterBrowserXcbEvent(c, ev)) {
            return ev;
        }
        std::free(ev);
    }
}

} // namespace

namespace ecef {

// WHY: In embedded X11 Alloy mode, CefBrowserHost::SetFocus(false) does not
// blur Chromium's GtkIMContext (its InputMethodAuraLinux keeps has_focus_ true),
// so Emacs's XIM FocusIn/FocusOut steals fcitx5/IBus server-side focus while
// GtkIMContextFcitx still believes it is focused and suppresses D-Bus FocusIn
// on subsequent ecef-insert-mode refocus.  Explicitly driving
// gtk_im_context_focus_out/in on the view's tracked GtkIMContext keeps
// fcitx5/IBus IC focus in lockstep with ecef insert-mode transitions.
void notifyGtkImFocusOut(uint32_t viewId)
{
    if (!Host::isCefReady() || !CefCurrentlyOn(TID_UI)) return;
    GtkImFocusFn fn = resolveGtkImFocusOut();
    if (!fn) return;
    auto &v = imContexts();
    bool matched = false;
    for (const auto &e : v) {
        if (viewId != 0 && e.viewId == viewId) {
            fn(e.ctx);
            matched = true;
        }
    }
    if (!matched) {
        for (const auto &e : v) {
            fn(e.ctx);
        }
    }
}

void notifyGtkImFocusIn(uint32_t viewId)
{
    if (!Host::isCefReady() || !CefCurrentlyOn(TID_UI)) return;
    GtkImFocusFn fn = resolveGtkImFocusIn();
    if (!fn) return;
    auto &v = imContexts();
    bool matched = false;
    for (const auto &e : v) {
        if (viewId != 0 && e.viewId == viewId) {
            fn(e.ctx);
            matched = true;
        }
    }
    if (!matched && !v.empty()) {
        fn(v.back().ctx);
    }
}

// WHY: Querying the tracked GtkIMContext lets View::setFocus(false) skip the
// async CDP Input.imeSetComposition + 40 ms blur barrier when no X11 preedit
// string is active, while preserving preedit discard whenever composition is
// in flight (fail-safe true if GTK/GLib/Pango symbols cannot be resolved).
bool hasActiveGtkImPreedit(uint32_t viewId)
{
    if (!Host::isCefReady() || !CefCurrentlyOn(TID_UI)) return true;
    const auto &v = imContexts();
    if (v.empty()) return false;
    GtkImGetPreeditFn getPreedit = resolveGtkImGetPreedit();
    GFreeFn gFreeFn = resolveGFree();
    PangoAttrListUnrefFn pangoUnrefFn = resolvePangoAttrListUnref();
    if (!getPreedit || !gFreeFn || !pangoUnrefFn) return true;

    auto ctxHasPreedit = [&](void *ctx) -> bool {
        char *str = nullptr;
        void *attrs = nullptr;
        int cursorPos = 0;
        getPreedit(ctx, &str, &attrs, &cursorPos);
        const bool active = (str != nullptr && str[0] != '\0');
        if (str) gFreeFn(str);
        if (attrs) pangoUnrefFn(attrs);
        return active;
    };

    bool matched = false;
    for (const auto &e : v) {
        if (viewId != 0 && e.viewId == viewId) {
            matched = true;
            if (ctxHasPreedit(e.ctx)) return true;
        }
    }
    if (!matched) {
        for (const auto &e : v) {
            if (ctxHasPreedit(e.ctx)) return true;
        }
    }
    return false;
}

} // namespace ecef

extern "C" {

__attribute__((visibility("default")))
xcb_generic_event_t *xcb_poll_for_event(xcb_connection_t *c)
{
    return pollFiltered(c, realPollForEvent());
}

__attribute__((visibility("default")))
xcb_generic_event_t *xcb_poll_for_queued_event(xcb_connection_t *c)
{
    return pollFiltered(c, realPollForQueuedEvent());
}

// Interpose g_signal_connect_data to wrap GtkIMContext "commit" callbacks:
// fcitx5's D-Bus notify-focus-out can asynchronously auto-commit in-flight
// preedit after SetFocus(false), leaking uncommitted text across buffer
// switches.  wrappedCommitCb checks shouldAllowImeCommit() on TID_UI and drops
// commits when no view holds insert focus or a blur is in flight.
// Drop condition: if Chromium/GtkIMContext stops committing on async focus-out.
// See tests/ime*.el and docs/DECISIONS.md.
__attribute__((visibility("default")))
unsigned long g_signal_connect_data(void *instance,
                                    const char *detailed_signal,
                                    void (*c_handler)(void),
                                    void *data,
                                    void (*destroy_data)(void *, void *),
                                    int connect_flags)
{
    GSignalConnectDataFn realFn = realGSignalConnectData();
    if (!realFn) return 0;
    constexpr int kGConnectSwapped = 1 << 1;
    if (detailed_signal && std::strcmp(detailed_signal, "commit") == 0 &&
        c_handler && (connect_flags & kGConnectSwapped) == 0) {
        void *tracked = nullptr;
        if (isGtkImContext(instance)) {
            tracked = instance;
            ecef::Host *host = ecef::Host::activeHost();
            uint32_t vid = host ? host->lastCreatedViewId() : 0;
            auto &v = imContexts();
            auto it = std::find_if(v.begin(), v.end(),
                                   [&](const ImCtxEntry &e) { return e.ctx == instance; });
            if (it == v.end()) {
                v.push_back({instance, vid});
            } else if (vid != 0) {
                it->viewId = vid;
            }
        }
        auto *trap = new CommitTrap{
            tracked,
            reinterpret_cast<void (*)(void *, char *, void *)>(c_handler),
            data,
            destroy_data,
        };
        return realFn(instance,
                      detailed_signal,
                      reinterpret_cast<void (*)(void)>(wrappedCommitCb),
                      trap,
                      wrappedCommitDestroy,
                      connect_flags);
    }
    return realFn(instance, detailed_signal, c_handler, data, destroy_data, connect_flags);
}

} // extern "C"
