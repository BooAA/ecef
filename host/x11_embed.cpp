// SPDX-License-Identifier: GPL-3.0-or-later
#include "x11_embed.h"

#include "cef_task_util.h"

#include "include/internal/cef_types.h"

#include <X11/XKBlib.h>
#include <X11/Xatom.h>
#include <X11/Xlib-xcb.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>

namespace ecef {

namespace {

int silentXErrorHandler(Display * /*dpy*/, XErrorEvent * /*ev*/)
{
    // Benign X11 races (e.g., BadWindow when Emacs destroys a frame while
    // reparenting/focusing) must never abort ecef-host.
    return 0;
}

struct PostSyncDrain {
    const X11Embed *embed;
    ~PostSyncDrain() {
        if (embed) embed->scheduleDrainEvents();
    }
};

} // namespace

X11Embed::X11Embed() = default;

void *X11Embed::xcbConnection() const
{
    return dpy_ ? static_cast<void *>(XGetXCBConnection(dpy_)) : nullptr;
}

X11Embed::~X11Embed()
{
    alive_->store(false, std::memory_order_release);
    if (dpy_) {
        if (parkingWin_ != None) {
            XDestroyWindow(dpy_, parkingWin_);
            parkingWin_ = None;
        }
        XCloseDisplay(dpy_);
        dpy_ = nullptr;
    }
}

void X11Embed::scheduleDrainEvents() const
{
    if (!dpy_ || draining_ || drainScheduled_ ||
        !alive_->load(std::memory_order_acquire)) {
        return;
    }
    if (XEventsQueued(dpy_, QueuedAlready) <= 0) {
        return;
    }
    drainScheduled_ = true;
    auto alive = alive_;
    X11Embed *self = const_cast<X11Embed *>(this);
    postUiTask([alive = std::move(alive), self]() {
        if (!alive->load(std::memory_order_acquire)) return;
        self->onScheduledDrain();
    });
}

void X11Embed::onScheduledDrain()
{
    drainScheduled_ = false;
    drainEvents();
}

bool X11Embed::init(X11Callbacks cbs)
{
    cbs_ = std::move(cbs);
    XSetErrorHandler(silentXErrorHandler);
    dpy_ = XOpenDisplay(nullptr);
    if (!dpy_) {
        std::fprintf(stderr, "ecef-host: XOpenDisplay failed\n");
        return false;
    }

    PostSyncDrain postDrain{this};

    int screen = DefaultScreen(dpy_);
    Window root = RootWindow(dpy_, screen);

    XSetWindowAttributes attrs{};
    attrs.override_redirect = True;
    parkingWin_ = XCreateWindow(dpy_, root, -100, -100, 1, 1, 0,
                                CopyFromParent, InputOutput, CopyFromParent,
                                CWOverrideRedirect, &attrs);

    static const char *const kAtomNames[19] = {
        "WM_PROTOCOLS",
        "WM_DELETE_WINDOW",
        "_NET_WM_NAME",
        "UTF8_STRING",
        "CLIPBOARD",
        "TARGETS",
        "TEXT",
        "INCR",
        "WM_STATE",
        "_NET_WM_STATE",
        "_NET_WM_STATE_HIDDEN",
        "_NET_CLIENT_LIST",
        "_XSETTINGS_S0",
        "_XSETTINGS_SETTINGS",
        "_NET_WM_WINDOW_TYPE",
        "_NET_WM_WINDOW_TYPE_DOCK",
        "_NET_WM_WINDOW_TYPE_DESKTOP",
        "_NET_WM_WINDOW_TYPE_SPLASH",
        "_NET_WM_WINDOW_TYPE_NORMAL",
    };
    char *atomNamePtrs[19];
    for (int i = 0; i < 19; ++i) {
        atomNamePtrs[i] = const_cast<char *>(kAtomNames[i]);
    }
    Atom atoms[19] = {};
    XInternAtoms(dpy_, atomNamePtrs, 19, False, atoms);
    wmProtocols_            = atoms[0];
    wmDeleteWindow_         = atoms[1];
    netWmName_              = atoms[2];
    utf8String_             = atoms[3];
    clipboardAtom_          = atoms[4];
    targetsAtom_            = atoms[5];
    textAtom_               = atoms[6];
    incrAtom_               = atoms[7];
    wmState_                = atoms[8];
    netWmState_             = atoms[9];
    netWmStateHidden_       = atoms[10];
    netClientList_          = atoms[11];
    xsettingsSel_           = atoms[12];
    xsettingsProp_          = atoms[13];
    netWmWindowType_        = atoms[14];
    netWmWindowTypeDock_    = atoms[15];
    netWmWindowTypeDesktop_ = atoms[16];
    netWmWindowTypeSplash_  = atoms[17];
    netWmWindowTypeNormal_  = atoms[18];

    int xiEv = 0, xiErr = 0;
    if (!XQueryExtension(dpy_, "XInputExtension", &xiOpcode_, &xiEv, &xiErr)) {
        xiOpcode_ = -1;
    }
    refreshXSettings();
    XFlush(dpy_);
    return true;
}

Window X11Embed::createContainer(bool toplevel, int w, int h)
{
    if (!dpy_) return None;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    int screen = DefaultScreen(dpy_);
    Window parent = toplevel ? RootWindow(dpy_, screen) : parkingWin_;

    XSetWindowAttributes attrs{};
    attrs.background_pixel = BlackPixel(dpy_, screen);
    attrs.event_mask = StructureNotifyMask | FocusChangeMask | ButtonPressMask |
                       ButtonReleaseMask | SubstructureNotifyMask;

    Window win = XCreateWindow(dpy_, parent, 0, 0,
                               static_cast<unsigned int>(w),
                               static_cast<unsigned int>(h),
                               0, CopyFromParent, InputOutput, CopyFromParent,
                               CWBackPixel | CWEventMask, &attrs);

    if (toplevel) {
        XClassHint *ch = XAllocClassHint();
        if (ch) {
            char resName[] = "ecef";
            char resClass[] = "Ecef";
            ch->res_name = resName;
            ch->res_class = resClass;
            XSetClassHint(dpy_, win, ch);
            XFree(ch);
        }
        if (wmDeleteWindow_ != None) {
            XSetWMProtocols(dpy_, win, &wmDeleteWindow_, 1);
        }
    }
    XFlush(dpy_);
    return win;
}

void X11Embed::destroyContainer(Window win)
{
    if (!dpy_ || win == None) return;
    onWindowDestroyed(win);
    XDestroyWindow(dpy_, win);
    XFlush(dpy_);
}

void X11Embed::destroyContainerWhenEmpty(Window win)
{
    if (!dpy_ || win == None) return;
    if (!hasChildren(win)) {
        destroyContainer(win);
        return;
    }
    if (!pendingDestroyContainers_.insert(win).second) return;
    auto alive = alive_;
    postUiDelayedTask(2000, [alive = std::move(alive), this, win]() {
        if (!alive->load(std::memory_order_acquire)) return;
        if (pendingDestroyContainers_.erase(win) > 0) {
            destroyContainer(win);
        }
    });
}

void X11Embed::reparentTo(Window container, Window parent, int x, int y)
{
    if (!dpy_ || container == None || parent == None) return;
    XReparentWindow(dpy_, container, parent, x, y);
    XFlush(dpy_);
}

void X11Embed::parkContainer(Window container)
{
    if (!dpy_ || container == None || parkingWin_ == None) return;
    PostSyncDrain postDrain{this};
    XUnmapWindow(dpy_, container);
    XReparentWindow(dpy_, container, parkingWin_, 0, 0);
    // Sync so Emacs can safely destroy the old frame right after reparent(0).
    XSync(dpy_, False);
}

void X11Embed::moveResize(Window win, int x, int y, int w, int h)
{
    if (!dpy_ || win == None) return;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    XMoveResizeWindow(dpy_, win, x, y,
                      static_cast<unsigned int>(w),
                      static_cast<unsigned int>(h));
    XFlush(dpy_);
}

void X11Embed::mapWindow(Window win)
{
    if (!dpy_ || win == None) return;
    XMapWindow(dpy_, win);
    XFlush(dpy_);
}

void X11Embed::unmapWindow(Window win)
{
    if (!dpy_ || win == None) return;
    XUnmapWindow(dpy_, win);
    XFlush(dpy_);
}

void X11Embed::lowerWindow(Window win)
{
    if (!dpy_ || win == None) return;
    XLowerWindow(dpy_, win);
}

void X11Embed::raiseWindow(Window win)
{
    if (!dpy_ || win == None) return;
    XRaiseWindow(dpy_, win);
}

void X11Embed::flush()
{
    if (!dpy_) return;
    XFlush(dpy_);
}

void X11Embed::applyHiddenAtom(Window target, bool hidden)
{
    if (!dpy_ || target == None || netWmState_ == None || netWmStateHidden_ == None) return;
    // WHY: Browser child windows are not WM-managed, so caching
    // _NET_WM_STATE_HIDDEN and any other _NET_WM_STATE atoms avoids 2x
    // synchronous XGetWindowProperty round-trips on every show/hide switch.
    auto &entry = hiddenStateCache_[target];
    if (!entry.initialized) {
        Atom actualType = None;
        int actualFormat = 0;
        unsigned long nitems = 0;
        unsigned long bytesAfter = 0;
        unsigned char *data = nullptr;
        entry.hasHidden = false;
        entry.otherAtoms.clear();
        if (XGetWindowProperty(dpy_, target, netWmState_, 0, 64, False, XA_ATOM,
                               &actualType, &actualFormat, &nitems, &bytesAfter, &data) == Success &&
            data) {
            if (actualFormat == 32 && nitems > 0) {
                const Atom *src = reinterpret_cast<const Atom *>(data);
                entry.otherAtoms.reserve(nitems);
                for (unsigned long i = 0; i < nitems; ++i) {
                    if (src[i] == netWmStateHidden_) {
                        entry.hasHidden = true;
                    } else {
                        entry.otherAtoms.push_back(src[i]);
                    }
                }
            }
            XFree(data);
        }
        entry.initialized = true;
    }

    if (entry.hasHidden == hidden) return;
    entry.hasHidden = hidden;

    if (hidden) {
        std::vector<Atom> atoms = entry.otherAtoms;
        atoms.push_back(netWmStateHidden_);
        XChangeProperty(dpy_, target, netWmState_, XA_ATOM, 32, PropModeReplace,
                        reinterpret_cast<const unsigned char *>(atoms.data()),
                        static_cast<int>(atoms.size()));
    } else if (entry.otherAtoms.empty()) {
        XDeleteProperty(dpy_, target, netWmState_);
    } else {
        XChangeProperty(dpy_, target, netWmState_, XA_ATOM, 32, PropModeReplace,
                        reinterpret_cast<const unsigned char *>(entry.otherAtoms.data()),
                        static_cast<int>(entry.otherAtoms.size()));
    }
}

void X11Embed::clearWindowHiddenStateCache(Window win)
{
    if (win == None) return;
    hiddenStateCache_.erase(win);
    if (auto it = cachedDescendants_.find(win); it != cachedDescendants_.end()) {
        for (Window desc : it->second) {
            hiddenStateCache_.erase(desc);
        }
        // WHY: Drop the cached descendant list along with its hidden-state
        // entries so destroyed or torn-down browser XIDs never linger in
        // cachedDescendants_ when clearWindowHiddenStateCache is called
        // directly from View teardown.
        cachedDescendants_.erase(it);
    }
}

void X11Embed::setWindowHiddenState(Window win, bool hidden, Window cachedChild)
{
    if (!dpy_ || win == None || netWmState_ == None || netWmStateHidden_ == None) return;
    PostSyncDrain postDrain{this};
    // Apply _NET_WM_STATE_HIDDEN to win and its Aura X11Window descendants so
    // Chromium's X11Window::OnXWindowStateChanged drives WebContents visibility
    // (document.visibilityState, visibilitychange, rAF throttling) natively,
    // while preserving other _NET_WM_STATE atoms (e.g. _NET_WM_STATE_FULLSCREEN).
    if (cachedChild != None) {
        applyHiddenAtom(win, hidden);
        if (cachedChild != win) {
            applyHiddenAtom(cachedChild, hidden);
        }
        XFlush(dpy_);
        return;
    }

    auto it = cachedDescendants_.find(win);
    if (it != cachedDescendants_.end()) {
        applyHiddenAtom(win, hidden);
        for (Window desc : it->second) {
            applyHiddenAtom(desc, hidden);
        }
        XFlush(dpy_);
        return;
    }

    std::vector<Window> descs;
    Window cur = win;
    for (int depth = 0; depth < 4 && cur != None; ++depth) {
        applyHiddenAtom(cur, hidden);
        Window root = None, parent = None;
        Window *children = nullptr;
        unsigned int nchildren = 0;
        if (!XQueryTree(dpy_, cur, &root, &parent, &children, &nchildren)) break;
        Window next = (children && nchildren > 0) ? children[nchildren - 1] : None;
        if (children) XFree(children);
        if (next != None) {
            descs.push_back(next);
        }
        cur = next;
    }
    if (!descs.empty()) {
        cachedDescendants_[win] = std::move(descs);
    }
    XFlush(dpy_);
}

unsigned long X11Embed::setInputFocus(Window win, bool descend, Window *resolvedTargetOut)
{
    if (!dpy_ || win == None) return 0;
    PostSyncDrain postDrain{descend ? this : nullptr};
    Window target = win;
    if (descend) {
        for (int depth = 0; depth < 4; ++depth) {
            Window root = None, parent = None;
            Window *children = nullptr;
            unsigned int nchildren = 0;
            if (!XQueryTree(dpy_, target, &root, &parent, &children, &nchildren)) {
                break;
            }
            Window next = None;
            if (children && nchildren > 0) {
                next = children[nchildren - 1];
            }
            if (children) XFree(children);
            if (next == None) break;
            target = next;
        }
    }
    if (resolvedTargetOut) {
        *resolvedTargetOut = target;
    }
    unsigned long seq = NextRequest(dpy_);
    XSetInputFocus(dpy_, target, RevertToParent, CurrentTime);
    XFlush(dpy_);
    return seq;
}

void X11Embed::sendKeyPress(Window target, unsigned int keycode, unsigned int state)
{
    if (!dpy_ || target == None || keycode == 0) return;
    XKeyEvent ev{};
    ev.type = KeyPress;
    ev.display = dpy_;
    ev.window = target;
    ev.root = DefaultRootWindow(dpy_);
    ev.subwindow = None;
    ev.time = CurrentTime;
    ev.x = 1;
    ev.y = 1;
    ev.x_root = 1;
    ev.y_root = 1;
    ev.state = state;
    ev.keycode = keycode;
    ev.same_screen = True;
    XSendEvent(dpy_, target, True, KeyPressMask, reinterpret_cast<XEvent *>(&ev));
    XFlush(dpy_);
}

bool X11Embed::translateKeyEvent(unsigned int keycode, unsigned int x11State,
                                 int *vkeyOut, uint32_t *cefModsOut,
                                 bool *isModOut) const
{
    if (vkeyOut) *vkeyOut = 0;
    if (cefModsOut) *cefModsOut = 0;
    if (isModOut) *isModOut = false;
    if (!dpy_ || keycode == 0) return false;

    KeySym sym = XkbKeycodeToKeysym(dpy_, static_cast<KeyCode>(keycode), 0, 0);
    if (sym == NoSymbol) return false;
    if (IsModifierKey(sym) || sym == XK_ISO_Level3_Shift || sym == XK_ISO_Level5_Shift) {
        if (isModOut) *isModOut = true;
        return false;
    }

    int vk = 0;
    if (sym >= XK_a && sym <= XK_z) {
        vk = 'A' + static_cast<int>(sym - XK_a);
    } else if (sym >= XK_A && sym <= XK_Z) {
        vk = static_cast<int>(sym);
    } else if (sym >= XK_0 && sym <= XK_9) {
        vk = static_cast<int>(sym);
    } else if (sym >= XK_F1 && sym <= XK_F12) {
        vk = 0x70 + static_cast<int>(sym - XK_F1);
    } else {
        switch (sym) {
        case XK_Escape:    vk = 0x1B; break;
        case XK_Return:
        case XK_KP_Enter:  vk = 0x0D; break;
        case XK_Tab:
        case XK_ISO_Left_Tab: vk = 0x09; break;
        case XK_space:     vk = 0x20; break;
        case XK_BackSpace: vk = 0x08; break;
        case XK_Delete:    vk = 0x2E; break;
        case XK_Left:      vk = 0x25; break;
        case XK_Up:        vk = 0x26; break;
        case XK_Right:     vk = 0x27; break;
        case XK_Down:      vk = 0x28; break;
        case XK_Home:      vk = 0x24; break;
        case XK_End:       vk = 0x23; break;
        case XK_Prior:     vk = 0x21; break;
        case XK_Next:      vk = 0x22; break;
        default: break;
        }
    }

    uint32_t mods = 0;
    if (x11State & ShiftMask)   mods |= EVENTFLAG_SHIFT_DOWN;
    if (x11State & ControlMask) mods |= EVENTFLAG_CONTROL_DOWN;
    if (x11State & Mod1Mask)    mods |= EVENTFLAG_ALT_DOWN;
    if (x11State & Mod4Mask)    mods |= EVENTFLAG_COMMAND_DOWN;

    if (vkeyOut) *vkeyOut = vk;
    if (cefModsOut) *cefModsOut = mods;
    return vk != 0;
}

void X11Embed::setWindowTitle(Window win, const char *title)
{
    if (!dpy_ || win == None || !title) return;
    XStoreName(dpy_, win, title);
    if (netWmName_ != None && utf8String_ != None) {
        XChangeProperty(dpy_, win, netWmName_, utf8String_, 8, PropModeReplace,
                        reinterpret_cast<const unsigned char *>(title),
                        static_cast<int>(std::strlen(title)));
    }
    XFlush(dpy_);
}

void X11Embed::setClipboardText(const std::string &text)
{
    clipboardText_ = text;
    if (!dpy_ || parkingWin_ == None || clipboardAtom_ == None) return;
    XSetSelectionOwner(dpy_, clipboardAtom_, parkingWin_, CurrentTime);
    XFlush(dpy_);
}

void X11Embed::pruneStaleIncrTransfers()
{
    const auto now = std::chrono::steady_clock::now();
    for (auto it = incrTransfers_.begin(); it != incrTransfers_.end(); ) {
        if (now - it->second.lastActivity > std::chrono::seconds(30)) {
            it = incrTransfers_.erase(it);
        } else {
            ++it;
        }
    }
    constexpr size_t kMaxIncrTransfers = 16;
    while (incrTransfers_.size() >= kMaxIncrTransfers) {
        auto oldest = incrTransfers_.begin();
        for (auto it = incrTransfers_.begin(); it != incrTransfers_.end(); ++it) {
            if (it->second.lastActivity < oldest->second.lastActivity) {
                oldest = it;
            }
        }
        incrTransfers_.erase(oldest);
    }
}

void X11Embed::handleSelectionRequest(const XSelectionRequestEvent &req)
{
    if (!dpy_) return;
    PostSyncDrain postDrain{this};
    XSelectionEvent reply{};
    reply.type = SelectionNotify;
    reply.display = dpy_;
    reply.requestor = req.requestor;
    reply.selection = req.selection;
    reply.target = req.target;
    reply.time = req.time;
    reply.property = None;

    if (req.selection == clipboardAtom_) {
        Atom prop = (req.property != None) ? req.property : req.target;
        if (req.target == targetsAtom_) {
            Atom supported[] = {targetsAtom_, utf8String_, XA_STRING, textAtom_};
            XChangeProperty(dpy_, req.requestor, prop, XA_ATOM, 32, PropModeReplace,
                            reinterpret_cast<const unsigned char *>(supported), 4);
            reply.property = prop;
        } else if (req.target == utf8String_ || req.target == XA_STRING || req.target == textAtom_) {
            const long maxReqUnits = XMaxRequestSize(dpy_);
            const size_t halfMaxReq = (maxReqUnits > 0)
                ? (static_cast<size_t>(maxReqUnits) * 4u) / 2u
                : 131072u;
            const size_t chunkSize = std::max<size_t>(4096u, std::min<size_t>(halfMaxReq, 131072u));

            if (clipboardText_.size() > chunkSize && incrAtom_ != None) {
                pruneStaleIncrTransfers();
                XWindowAttributes wa{};
                long mask = PropertyChangeMask | StructureNotifyMask;
                if (XGetWindowAttributes(dpy_, req.requestor, &wa)) {
                    mask = wa.your_event_mask | PropertyChangeMask | StructureNotifyMask;
                }
                XSelectInput(dpy_, req.requestor, mask);

                unsigned long lowerBound = static_cast<unsigned long>(clipboardText_.size());
                XChangeProperty(dpy_, req.requestor, prop, incrAtom_, 32, PropModeReplace,
                                reinterpret_cast<const unsigned char *>(&lowerBound), 1);

                IncrTransfer tr;
                tr.requestor = req.requestor;
                tr.property = prop;
                tr.target = req.target;
                tr.data = clipboardText_;
                tr.offset = 0;
                tr.chunkSize = chunkSize;
                tr.lastActivity = std::chrono::steady_clock::now();
                incrTransfers_[IncrKey{req.requestor, prop}] = std::move(tr);
                reply.property = prop;
            } else {
                XChangeProperty(dpy_, req.requestor, prop, req.target, 8, PropModeReplace,
                                reinterpret_cast<const unsigned char *>(clipboardText_.data()),
                                static_cast<int>(clipboardText_.size()));
                reply.property = prop;
            }
        }
    }

    XSendEvent(dpy_, req.requestor, False, 0, reinterpret_cast<XEvent *>(&reply));
    XFlush(dpy_);
}

void X11Embed::handleIncrPropertyDelete(Window win, Atom prop)
{
    if (!dpy_) return;
    auto it = incrTransfers_.find(IncrKey{win, prop});
    if (it == incrTransfers_.end()) return;

    IncrTransfer &tr = it->second;
    if (tr.offset < tr.data.size()) {
        const size_t len = std::min(tr.chunkSize, tr.data.size() - tr.offset);
        XChangeProperty(dpy_, tr.requestor, tr.property, tr.target, 8, PropModeReplace,
                        reinterpret_cast<const unsigned char *>(tr.data.data() + tr.offset),
                        static_cast<int>(len));
        tr.offset += len;
        tr.lastActivity = std::chrono::steady_clock::now();
    } else {
        XChangeProperty(dpy_, tr.requestor, tr.property, tr.target, 8, PropModeReplace,
                        nullptr, 0);
        incrTransfers_.erase(it);
    }
    XFlush(dpy_);
}

void X11Embed::watchFrameProperties(Window outer)
{
    if (!dpy_ || outer == None) return;
    if (watchedWindows_.count(outer) > 0) return;
    PostSyncDrain postDrain{this};
    XWindowAttributes wa{};
    long mask = PropertyChangeMask | StructureNotifyMask;
    if (XGetWindowAttributes(dpy_, outer, &wa)) {
        mask = wa.your_event_mask | PropertyChangeMask | StructureNotifyMask;
    }
    watchedWindows_.insert(outer);
    XSelectInput(dpy_, outer, mask);
    XFlush(dpy_);
}

void X11Embed::unwatchWindow(Window win)
{
    if (win == None) return;
    watchedWindows_.erase(win);
    frameHiddenCache_.erase(win);
    hiddenStateCache_.erase(win);
}

void X11Embed::onWindowDestroyed(Window win)
{
    if (win == None) return;
    watchedWindows_.erase(win);
    frameHiddenCache_.erase(win);
    clearWindowHiddenStateCache(win);
    pendingDestroyContainers_.erase(win);
    if (xsettingsOwner_ == win) {
        xsettingsOwner_ = None;
    }
    for (auto it = cachedDescendants_.begin(); it != cachedDescendants_.end(); ) {
        const auto &vec = it->second;
        if (std::find(vec.begin(), vec.end(), win) != vec.end()) {
            it = cachedDescendants_.erase(it);
        } else {
            ++it;
        }
    }
    for (auto it = incrTransfers_.begin(); it != incrTransfers_.end(); ) {
        if (it->first.requestor == win) {
            it = incrTransfers_.erase(it);
        } else {
            ++it;
        }
    }
}

bool X11Embed::readFrameHiddenProp(Window outer, Atom atom) const
{
    if (!dpy_ || outer == None || atom == None) return false;
    const bool watched = (watchedWindows_.count(outer) > 0);
    if (watched) {
        auto it = frameHiddenCache_.find(outer);
        if (it != frameHiddenCache_.end()) {
            if (atom == wmState_ && it->second.hasWmState) {
                return it->second.wmIconic;
            }
            if (atom == netWmState_ && it->second.hasNetWmState) {
                return it->second.netHidden;
            }
        }
    }
    PostSyncDrain postDrain{this};
    Atom actualType = None;
    int actualFormat = 0;
    unsigned long nitems = 0;
    unsigned long bytesAfter = 0;
    unsigned char *data = nullptr;
    bool hidden = false;
    if (XGetWindowProperty(dpy_, outer, atom, 0, 64, False, AnyPropertyType,
                           &actualType, &actualFormat, &nitems, &bytesAfter, &data) == Success &&
        data) {
        if (atom == wmState_ && actualFormat == 32 && nitems >= 1) {
            const long *vals = reinterpret_cast<const long *>(data);
            hidden = (vals[0] == 3);  // IconicState == 3
        } else if (atom == netWmState_ && actualFormat == 32 && netWmStateHidden_ != None) {
            const Atom *atoms = reinterpret_cast<const Atom *>(data);
            for (unsigned long i = 0; i < nitems; ++i) {
                if (atoms[i] == netWmStateHidden_) {
                    hidden = true;
                    break;
                }
            }
        }
        XFree(data);
    }
    if (watched) {
        auto &entry = frameHiddenCache_[outer];
        if (atom == wmState_) {
            entry.hasWmState = true;
            entry.wmIconic = hidden;
        } else if (atom == netWmState_) {
            entry.hasNetWmState = true;
            entry.netHidden = hidden;
        }
    }
    return hidden;
}

bool X11Embed::anyMouseButtonDown() const
{
    if (!dpy_) return false;
    PostSyncDrain postDrain{this};
    Window rootRet = None, childRet = None;
    int rx = 0, ry = 0, wx = 0, wy = 0;
    unsigned int mask = 0;
    if (!XQueryPointer(dpy_, DefaultRootWindow(dpy_), &rootRet, &childRet,
                       &rx, &ry, &wx, &wy, &mask)) {
        return false;
    }
    return (mask & (Button1Mask | Button2Mask | Button3Mask)) != 0;
}

bool X11Embed::isPointerInside(Window win) const
{
    if (!dpy_ || win == None) return false;
    PostSyncDrain postDrain{this};
    Window rootRet = None, childRet = None;
    int rootX = 0, rootY = 0, winX = 0, winY = 0;
    unsigned int mask = 0;
    if (!XQueryPointer(dpy_, win, &rootRet, &childRet, &rootX, &rootY, &winX, &winY, &mask)) {
        return false;
    }
    Window geomRoot = None;
    int gx = 0, gy = 0;
    unsigned int gw = 0, gh = 0, border = 0, depth = 0;
    if (!XGetGeometry(dpy_, win, &geomRoot, &gx, &gy, &gw, &gh, &border, &depth)) {
        return false;
    }
    return winX >= 0 && winY >= 0 &&
           winX < static_cast<int>(gw) &&
           winY < static_cast<int>(gh);
}

Window X11Embed::parentWindow(Window win) const
{
    if (!dpy_ || win == None) return None;
    PostSyncDrain postDrain{this};
    Window root = None, parent = None;
    Window *children = nullptr;
    unsigned int nchildren = 0;
    if (!XQueryTree(dpy_, win, &root, &parent, &children, &nchildren)) {
        return None;
    }
    if (children) XFree(children);
    return parent;
}

bool X11Embed::hasChildren(Window win) const
{
    if (!dpy_ || win == None) return false;
    PostSyncDrain postDrain{this};
    Window root = None, parent = None;
    Window *children = nullptr;
    unsigned int nchildren = 0;
    if (!XQueryTree(dpy_, win, &root, &parent, &children, &nchildren)) {
        return false;
    }
    if (children) XFree(children);
    return nchildren > 0;
}

std::vector<DesktopSource> X11Embed::desktopScreens() const
{
    std::vector<DesktopSource> out;
    if (!dpy_) return out;
    PostSyncDrain postDrain{this};

    Screen *defScr = DefaultScreenOfDisplay(dpy_);
    const int fullW = defScr ? XWidthOfScreen(defScr) : 0;
    const int fullH = defScr ? XHeightOfScreen(defScr) : 0;

    // WHY: WebRTC ScreenCapturerX11 identifies monitors by XRRMonitorInfo::name
    // (an X11 Atom, not a 0..N index) and uses -1 for the entire virtual desktop.
    // Load libXrandr via dlopen to avoid adding a link-time dependency.
    struct XrrMonitorInfo {
        Atom name;
        Bool primary;
        Bool automatic;
        int noutput;
        int x;
        int y;
        int width;
        int height;
        int mwidth;
        int mheight;
        unsigned long *outputs;
    };
    struct XrandrApi {
        using QueryExtFn = Bool (*)(Display *, int *, int *);
        using QueryVerFn = Status (*)(Display *, int *, int *);
        using GetMonFn = XrrMonitorInfo *(*)(Display *, Window, Bool, int *);
        using FreeMonFn = void (*)(XrrMonitorInfo *);
        QueryExtFn queryExt = nullptr;
        QueryVerFn queryVer = nullptr;
        GetMonFn getMonitors = nullptr;
        FreeMonFn freeMonitors = nullptr;
        bool loaded = false;

        XrandrApi() {
            void *lib = dlopen("libXrandr.so.2", RTLD_LAZY | RTLD_NOLOAD);
            if (!lib) lib = dlopen("libXrandr.so.2", RTLD_LAZY | RTLD_LOCAL);
            if (!lib) return;
            queryExt = reinterpret_cast<QueryExtFn>(dlsym(lib, "XRRQueryExtension"));
            queryVer = reinterpret_cast<QueryVerFn>(dlsym(lib, "XRRQueryVersion"));
            getMonitors = reinterpret_cast<GetMonFn>(dlsym(lib, "XRRGetMonitors"));
            freeMonitors = reinterpret_cast<FreeMonFn>(dlsym(lib, "XRRFreeMonitors"));
            loaded = (queryExt && queryVer && getMonitors && freeMonitors);
        }
    };
    static const XrandrApi xrandr;
    if (xrandr.loaded) {
        int evBase = 0, errBase = 0, maj = 0, min = 0;
        if (xrandr.queryExt(dpy_, &evBase, &errBase) &&
            xrandr.queryVer(dpy_, &maj, &min) &&
            (maj > 1 || (maj == 1 && min >= 5))) {
            int nmon = 0;
            XrrMonitorInfo *monitors = xrandr.getMonitors(dpy_, DefaultRootWindow(dpy_), True, &nmon);
            if (monitors && nmon > 0) {
                out.push_back({"screen:-1:0",
                               "Entire desktop (" + std::to_string(fullW) + "x" +
                               std::to_string(fullH) + ")"});
                for (int i = 0; i < nmon; ++i) {
                    std::string mname;
                    if (monitors[i].name != None) {
                        char *aname = XGetAtomName(dpy_, monitors[i].name);
                        if (aname) {
                            mname = aname;
                            XFree(aname);
                        }
                    }
                    if (mname.empty()) {
                        mname = "Monitor " + std::to_string(i + 1);
                    }
                    std::string label = mname + " (" + std::to_string(monitors[i].width) + "x" +
                                        std::to_string(monitors[i].height) + ")";
                    if (monitors[i].primary) label += ", primary";
                    out.push_back({"screen:" + std::to_string(static_cast<int64_t>(monitors[i].name)) + ":0",
                                   std::move(label)});
                }
                xrandr.freeMonitors(monitors);
                return out;
            }
            if (monitors) xrandr.freeMonitors(monitors);
        }
    }

    const int n = ScreenCount(dpy_);
    for (int i = 0; i < n; ++i) {
        Screen *scr = ScreenOfDisplay(dpy_, i);
        if (!scr) continue;
        out.push_back({"screen:-1:0",
                       "Screen " + std::to_string(i + 1) + " (" +
                       std::to_string(XWidthOfScreen(scr)) + "x" +
                       std::to_string(XHeightOfScreen(scr)) + ")"});
    }
    return out;
}

std::vector<DesktopSource> X11Embed::desktopWindows() const
{
    std::vector<DesktopSource> out;
    if (!dpy_) return out;
    PostSyncDrain postDrain{this};
    Window root = DefaultRootWindow(dpy_);

    auto readTitle = [&](Window w) -> std::string {
        if (w == None || w == parkingWin_) return "";
        Atom actualType = None;
        int actualFormat = 0;
        unsigned long nitems = 0, bytesAfter = 0;
        unsigned char *data = nullptr;
        if (netWmName_ != None && utf8String_ != None &&
            XGetWindowProperty(dpy_, w, netWmName_, 0, 256, False, utf8String_,
                               &actualType, &actualFormat, &nitems, &bytesAfter, &data) == Success &&
            data && nitems > 0) {
            std::string s(reinterpret_cast<const char *>(data), nitems);
            XFree(data);
            return s;
        }
        if (data) XFree(data);
        char *wmName = nullptr;
        if (XFetchName(dpy_, w, &wmName) && wmName) {
            std::string s(wmName);
            XFree(wmName);
            return s;
        }
        if (wmName) XFree(wmName);
        return "";
    };

    auto isDesktopElement = [&](Window w) -> bool {
        if (netWmWindowType_ == None) return false;
        Atom actualType = None;
        int actualFormat = 0;
        unsigned long nitems = 0, bytesAfter = 0;
        unsigned char *data = nullptr;
        bool skip = false;
        if (XGetWindowProperty(dpy_, w, netWmWindowType_, 0, 16, False, XA_ATOM,
                               &actualType, &actualFormat, &nitems, &bytesAfter, &data) == Success &&
            data && actualFormat == 32 && nitems > 0) {
            const auto *types = reinterpret_cast<const Atom *>(data);
            bool hasSpecial = false;
            bool hasNormal = false;
            for (unsigned long i = 0; i < nitems; ++i) {
                if (types[i] == netWmWindowTypeNormal_) hasNormal = true;
                if (types[i] == netWmWindowTypeDock_ ||
                    types[i] == netWmWindowTypeDesktop_ ||
                    types[i] == netWmWindowTypeSplash_) {
                    hasSpecial = true;
                }
            }
            skip = hasSpecial && !hasNormal;
        }
        if (data) XFree(data);
        return skip;
    };

    auto isViewableIo = [&](Window w) -> bool {
        XWindowAttributes wa{};
        if (!XGetWindowAttributes(dpy_, w, &wa)) return false;
        return wa.c_class == InputOutput && wa.map_state == IsViewable &&
               wa.width > 0 && wa.height > 0;
    };

    std::unordered_set<Window> seen;
    auto tryPush = [&](Window w) {
        if (w == None || w == parkingWin_ || out.size() >= 64) return;
        if (!seen.insert(w).second) return;
        if (!isViewableIo(w) || isDesktopElement(w)) return;
        std::string t = readTitle(w);
        if (!t.empty()) {
            out.push_back({"window:" + std::to_string(static_cast<int64_t>(w)) + ":0",
                           std::move(t)});
        }
    };

    bool hadClientList = false;
    if (netClientList_ != None) {
        Atom actualType = None;
        int actualFormat = 0;
        unsigned long nitems = 0, bytesAfter = 0;
        unsigned char *data = nullptr;
        if (XGetWindowProperty(dpy_, root, netClientList_, 0, 1024, False, XA_WINDOW,
                               &actualType, &actualFormat, &nitems, &bytesAfter, &data) == Success &&
            data && actualFormat == 32 && nitems > 0) {
            hadClientList = true;
            const auto *wins = reinterpret_cast<const Window *>(data);
            for (unsigned long i = 0; i < nitems && out.size() < 64; ++i) {
                tryPush(wins[i]);
            }
        }
        if (data) XFree(data);
    }

    if (!hadClientList) {
        Window qroot = None, qparent = None;
        Window *children = nullptr;
        unsigned int nchildren = 0;
        if (XQueryTree(dpy_, root, &qroot, &qparent, &children, &nchildren) && children) {
            for (unsigned int i = nchildren; i > 0 && out.size() < 64; --i) {
                tryPush(children[i - 1]);
            }
            XFree(children);
        }
    }
    return out;
}

void X11Embed::sync()
{
    if (!dpy_) return;
    PostSyncDrain postDrain{this};
    XSync(dpy_, False);
}

static XSettingsScale parseXSettingsProperty(Display *dpy, Window owner, Atom prop)
{
    XSettingsScale next{};
    if (!dpy || owner == None || prop == None) return next;
    Atom actualType = None;
    int actualFormat = 0;
    unsigned long nitems = 0;
    unsigned long bytesAfter = 0;
    unsigned char *data = nullptr;
    if (XGetWindowProperty(dpy, owner, prop, 0, 4096, False, AnyPropertyType,
                           &actualType, &actualFormat, &nitems, &bytesAfter, &data) == Success &&
        data) {
        const unsigned long len = (actualFormat == 8) ? nitems : 0;
        if (len >= 12) {
            const bool be = (data[0] != 0);
            auto rd16 = [data, be](size_t off) -> uint16_t {
                return be ? static_cast<uint16_t>((data[off] << 8) | data[off + 1])
                          : static_cast<uint16_t>(data[off] | (data[off + 1] << 8));
            };
            auto rd32 = [data, be](size_t off) -> uint32_t {
                return be ? ((static_cast<uint32_t>(data[off]) << 24) |
                             (static_cast<uint32_t>(data[off + 1]) << 16) |
                             (static_cast<uint32_t>(data[off + 2]) << 8) |
                             static_cast<uint32_t>(data[off + 3]))
                          : (static_cast<uint32_t>(data[off]) |
                             (static_cast<uint32_t>(data[off + 1]) << 8) |
                             (static_cast<uint32_t>(data[off + 2]) << 16) |
                             (static_cast<uint32_t>(data[off + 3]) << 24));
            };
            uint32_t count = rd32(8);
            size_t p = 12;
            for (uint32_t i = 0; i < count && p + 4 <= len; ++i) {
                uint8_t type = data[p];
                uint16_t nameLen = rd16(p + 2);
                p += 4;
                if (p + nameLen > len) break;
                std::string name(reinterpret_cast<const char *>(data + p), nameLen);
                p += (nameLen + 3) & ~size_t(3);
                if (p + 4 > len) break;
                p += 4;  // serial
                if (type == 0) {
                    if (p + 4 > len) break;
                    int32_t val = static_cast<int32_t>(rd32(p));
                    p += 4;
                    if (name == "Gdk/WindowScalingFactor" && val > 0) {
                        next.gdkScale = val;
                    } else if (name == "Xft/DPI" && val > 0) {
                        next.xftDpiScale = static_cast<double>(val) / (96.0 * 1024.0);
                    } else if (name == "Gdk/UnscaledDPI" && val > 0) {
                        next.hasUnscaledDpi = true;
                        next.unscaledDpiScale = static_cast<double>(val) / (96.0 * 1024.0);
                    }
                } else if (type == 1) {
                    if (p + 4 > len) break;
                    uint32_t slen = rd32(p);
                    p += 4;
                    size_t adv = (static_cast<size_t>(slen) + 3) & ~size_t(3);
                    if (p + adv > len) break;
                    p += adv;
                } else if (type == 2) {
                    if (p + 8 > len) break;
                    p += 8;
                } else {
                    break;
                }
            }
        }
        XFree(data);
    }
    return next;
}

XSettingsScale X11Embed::probeXSettingsScale()
{
    XSettingsScale out{};
    Display *dpy = XOpenDisplay(nullptr);
    if (!dpy) return out;
    auto noopHandler = +[](Display *, XErrorEvent *) -> int { return 0; };
    XErrorHandler prevHandler = XSetErrorHandler(noopHandler);
    int screen = DefaultScreen(dpy);
    std::string selName = "_XSETTINGS_S" + std::to_string(screen);
    Atom selAtom = XInternAtom(dpy, selName.c_str(), False);
    Atom propAtom = XInternAtom(dpy, "_XSETTINGS_SETTINGS", False);
    Window owner = (selAtom != None) ? XGetSelectionOwner(dpy, selAtom) : None;
    if (owner != None && propAtom != None) {
        out = parseXSettingsProperty(dpy, owner, propAtom);
    }
    XSync(dpy, False);
    XSetErrorHandler(prevHandler);
    XCloseDisplay(dpy);
    return out;
}

bool X11Embed::refreshXSettings()
{
    if (!dpy_ || xsettingsSel_ == None || xsettingsProp_ == None) return false;
    PostSyncDrain postDrain{this};
    Window owner = XGetSelectionOwner(dpy_, xsettingsSel_);
    if (owner != xsettingsOwner_) {
        if (xsettingsOwner_ != None) {
            unwatchWindow(xsettingsOwner_);
        }
        xsettingsOwner_ = owner;
        if (owner != None) {
            watchFrameProperties(owner);
        }
    }
    XSettingsScale next = parseXSettingsProperty(dpy_, owner, xsettingsProp_);
    bool changed = (next.gdkScale != xsettings_.gdkScale ||
                    next.hasUnscaledDpi != xsettings_.hasUnscaledDpi ||
                    std::abs(next.xftDpiScale - xsettings_.xftDpiScale) > 0.01);
    xsettings_ = next;
    return changed;
}

void X11Embed::drainEvents()
{
    if (!dpy_ || draining_) return;
    draining_ = true;
    struct ResetGuard {
        bool &flag;
        explicit ResetGuard(bool &f) : flag(f) {}
        ~ResetGuard() { flag = false; }
    } guard(draining_);

    while (XPending(dpy_) > 0) {
        XEvent ev{};
        XNextEvent(dpy_, &ev);
        switch (ev.type) {
        case ConfigureNotify:
            if (cbs_.onConfigure) {
                cbs_.onConfigure(ev.xconfigure.window,
                                 ev.xconfigure.width,
                                 ev.xconfigure.height);
            }
            break;
        case ButtonPress:
            if (cbs_.onButtonPress) cbs_.onButtonPress(ev.xbutton.window, ev.xbutton.button);
            break;
        case ButtonRelease:
            if (cbs_.onButtonRelease) cbs_.onButtonRelease(ev.xbutton.window);
            break;
        case PropertyNotify:
            if (ev.xproperty.state == PropertyDelete && !incrTransfers_.empty()) {
                handleIncrPropertyDelete(ev.xproperty.window, ev.xproperty.atom);
            }
            if (auto hIt = hiddenStateCache_.find(ev.xproperty.window);
                hIt != hiddenStateCache_.end() && ev.xproperty.atom == netWmState_) {
                hiddenStateCache_.erase(hIt);
            }
            if (auto it = frameHiddenCache_.find(ev.xproperty.window);
                it != frameHiddenCache_.end()) {
                if (ev.xproperty.atom == wmState_) {
                    if (ev.xproperty.state == PropertyDelete) {
                        it->second.hasWmState = true;
                        it->second.wmIconic = false;
                    } else {
                        it->second.hasWmState = false;
                    }
                } else if (ev.xproperty.atom == netWmState_) {
                    if (ev.xproperty.state == PropertyDelete) {
                        it->second.hasNetWmState = true;
                        it->second.netHidden = false;
                    } else {
                        it->second.hasNetWmState = false;
                    }
                }
            }
            if (xsettingsOwner_ != None && ev.xproperty.window == xsettingsOwner_ &&
                ev.xproperty.atom == xsettingsProp_) {
                if (refreshXSettings() && cbs_.onXSettingsChanged) {
                    cbs_.onXSettingsChanged();
                }
            }
            if (cbs_.onPropertyNotify) {
                cbs_.onPropertyNotify(ev.xproperty.window, ev.xproperty.atom,
                                      ev.xproperty.state == PropertyDelete);
            }
            break;
        case DestroyNotify:
            onWindowDestroyed(ev.xdestroywindow.window);
            if (ev.xdestroywindow.event != ev.xdestroywindow.window &&
                pendingDestroyContainers_.count(ev.xdestroywindow.event) > 0 &&
                !hasChildren(ev.xdestroywindow.event)) {
                pendingDestroyContainers_.erase(ev.xdestroywindow.event);
                destroyContainer(ev.xdestroywindow.event);
            }
            if (cbs_.onDestroy) {
                cbs_.onDestroy(ev.xdestroywindow.window);
            }
            break;
        case FocusIn:
            if (ev.xfocus.mode == NotifyGrab || ev.xfocus.mode == NotifyUngrab) {
                break;
            }
            if (cbs_.onFocusIn) cbs_.onFocusIn(ev.xfocus.window, ev.xfocus.detail);
            break;
        case FocusOut:
            if (ev.xfocus.detail == NotifyInferior ||
                ev.xfocus.detail == NotifyPointer ||
                ev.xfocus.mode == NotifyGrab ||
                ev.xfocus.mode == NotifyUngrab) {
                break;
            }
            if (cbs_.onFocusOut) {
                cbs_.onFocusOut(ev.xfocus.window, ev.xfocus.mode, ev.xfocus.detail,
                                ev.xfocus.serial);
            }
            break;
        case MapNotify:
            if (cbs_.onMap) cbs_.onMap(ev.xmap.window);
            break;
        case UnmapNotify:
            if (cbs_.onUnmap) cbs_.onUnmap(ev.xunmap.window);
            break;
        case SelectionRequest:
            handleSelectionRequest(ev.xselectionrequest);
            break;
        case ClientMessage:
            if (ev.xclient.message_type == wmProtocols_ &&
                static_cast<Atom>(ev.xclient.data.l[0]) == wmDeleteWindow_) {
                if (cbs_.onCloseRequest) cbs_.onCloseRequest(ev.xclient.window);
            }
            break;
        default:
            break;
        }
    }
}

} // namespace ecef
