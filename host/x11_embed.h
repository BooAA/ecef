// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <X11/Xlib.h>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace ecef {

struct DesktopSource {
    std::string mediaId;
    std::string name;
};

struct XSettingsScale {
    int gdkScale = 0;
    double xftDpiScale = 0.0;
    bool hasUnscaledDpi = false;
    double unscaledDpiScale = 0.0;
};

struct X11Callbacks {
    std::function<void(Window win, int w, int h)> onConfigure;
    std::function<void(Window win, unsigned int button)> onButtonPress;
    std::function<void(Window win, int detail)> onFocusIn;
    std::function<void(Window win, int mode, int detail, unsigned long serial)> onFocusOut;
    std::function<void(Window win)> onMap;
    std::function<void(Window win)> onUnmap;
    std::function<void(Window win)> onDestroy;
    std::function<void(Window win, Atom atom, bool deleted)> onPropertyNotify;
    std::function<void()> onXSettingsChanged;
    std::function<void(Window win)> onButtonRelease;
    std::function<void(Window win)> onCloseRequest;
};

class X11Embed {
public:
    X11Embed();
    ~X11Embed();

    bool init(X11Callbacks cbs);
    Display *display() const { return dpy_; }
    void *xcbConnection() const;
    int connectionFd() const { return dpy_ ? ConnectionNumber(dpy_) : -1; }

    Window createContainer(bool toplevel, int w, int h);
    void destroyContainer(Window win);
    void destroyContainerWhenEmpty(Window win);
    void reparentTo(Window container, Window parent, int x, int y);
    void parkContainer(Window container);
    void moveResize(Window win, int x, int y, int w, int h);
    void mapWindow(Window win);
    void unmapWindow(Window win);
    void lowerWindow(Window win);
    void raiseWindow(Window win);
    void flush();
    void setWindowHiddenState(Window win, bool hidden, Window cachedChild = None);
    void clearWindowHiddenStateCache(Window win);
    unsigned long setInputFocus(Window win, bool descend = false, Window *resolvedTargetOut = nullptr);
    void sendKeyPress(Window target, unsigned int keycode, unsigned int state);
    bool translateKeyEvent(unsigned int keycode, unsigned int x11State,
                           int *vkeyOut, uint32_t *cefModsOut, bool *isModOut = nullptr) const;
    void setWindowTitle(Window win, const char *title);
    void setClipboardText(const std::string &text);
    void watchFrameProperties(Window outer);
    void unwatchWindow(Window win);
    bool readFrameHiddenProp(Window outer, Atom atom) const;
    bool anyMouseButtonDown() const;
    bool isPointerInside(Window win) const;
    Window parentWindow(Window win) const;
    bool hasChildren(Window win) const;
    std::vector<DesktopSource> desktopScreens() const;
    std::vector<DesktopSource> desktopWindows() const;
    Atom wmStateAtom() const { return wmState_; }
    Atom netWmStateAtom() const { return netWmState_; }
    int xiOpcode() const { return xiOpcode_; }
    const XSettingsScale &xsettings() const { return xsettings_; }
    bool hasXSettingsOwner() const { return xsettingsOwner_ != None; }
    bool refreshXSettings();
    static XSettingsScale probeXSettingsScale();
    void sync();

    void drainEvents();
    void scheduleDrainEvents() const;

private:
    struct IncrKey {
        Window requestor = None;
        Atom property = None;
        bool operator==(const IncrKey &o) const {
            return requestor == o.requestor && property == o.property;
        }
    };
    struct IncrKeyHash {
        size_t operator()(const IncrKey &k) const noexcept {
            return (static_cast<size_t>(k.requestor) * 1315423911u) ^
                   static_cast<size_t>(k.property);
        }
    };
    struct IncrTransfer {
        Window requestor = None;
        Atom property = None;
        Atom target = None;
        std::string data;
        size_t offset = 0;
        size_t chunkSize = 131072;
        std::chrono::steady_clock::time_point lastActivity;
    };

    void handleSelectionRequest(const XSelectionRequestEvent &req);
    void handleIncrPropertyDelete(Window win, Atom prop);
    void pruneStaleIncrTransfers();
    void applyHiddenAtom(Window target, bool hidden);
    void onWindowDestroyed(Window win);
    void onScheduledDrain();

    Display *dpy_ = nullptr;
    Window parkingWin_ = None;
    Atom wmProtocols_ = None;
    Atom wmDeleteWindow_ = None;
    Atom netWmName_ = None;
    Atom utf8String_ = None;
    Atom clipboardAtom_ = None;
    Atom targetsAtom_ = None;
    Atom textAtom_ = None;
    Atom incrAtom_ = None;
    std::string clipboardText_;
    std::unordered_map<IncrKey, IncrTransfer, IncrKeyHash> incrTransfers_;
    Atom wmState_ = None;
    Atom netWmState_ = None;
    Atom netWmStateHidden_ = None;
    Atom netClientList_ = None;
    Atom netWmWindowType_ = None;
    Atom netWmWindowTypeDock_ = None;
    Atom netWmWindowTypeDesktop_ = None;
    Atom netWmWindowTypeSplash_ = None;
    Atom netWmWindowTypeNormal_ = None;
    struct FrameHiddenCache {
        bool hasWmState = false;
        bool wmIconic = false;
        bool hasNetWmState = false;
        bool netHidden = false;
    };
    struct NetWmStateCache {
        bool initialized = false;
        bool hasHidden = false;
        std::vector<Atom> otherAtoms;
    };

    std::unordered_set<Window> watchedWindows_;
    mutable std::unordered_map<Window, FrameHiddenCache> frameHiddenCache_;
    std::unordered_map<Window, NetWmStateCache> hiddenStateCache_;
    std::unordered_set<Window> pendingDestroyContainers_;
    std::unordered_map<Window, std::vector<Window>> cachedDescendants_;
    int xiOpcode_ = -1;
    Atom xsettingsSel_ = None;
    Atom xsettingsProp_ = None;
    Window xsettingsOwner_ = None;
    XSettingsScale xsettings_;
    X11Callbacks cbs_;
    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);
    mutable bool drainScheduled_ = false;
    bool draining_ = false;
};

} // namespace ecef
