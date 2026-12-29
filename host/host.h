// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "ipc.h"
#include "keys.h"
#include "media_downloader.h"
#include "view.h"
#include "wayland_clipboard.h"
#include "x11_embed.h"

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace ecef {

class Host {
public:
    Host(int ipcFd, bool debug, bool wayland, bool hwVideoDecode,
         bool hwAccel = true, bool pdfViewer = true,
         bool enableGeolocation = false,
         std::string widevineCdmPath = {}, std::string widevineVersion = {},
         int remoteDebuggingPort = 0, bool persistSessionCookies = false);
    ~Host();

    bool start();
    void shutdown();

    Ipc *ipc() const { return ipc_.get(); }
    X11Embed *x11() const { return x11_.get(); }
    const KeyMatcher &keyMatcher() const { return keyMatcher_; }
    bool debug() const { return debug_; }
    bool isWayland() const { return wayland_; }
    bool supportsWaylandSuspended() const { return waylandSupportsSuspended_; }
    bool geolocationEnabled() const { return geolocationEnabled_; }
    bool isShuttingDown() const { return shuttingDown_; }
    size_t viewCount() const { return views_.size(); }

    uint32_t allocSerial();
    uint32_t allocHostViewId();
    uint32_t allocDownloadId();
    CefRefPtr<View> createPopupView(uint32_t openerId, const std::string &url,
                                    const std::string &disposition);

    void onViewClosed(uint32_t viewId, View *view = nullptr);
    void onCookieFlushComplete();
    void unfocusOtherViews(View *except);
    bool shouldAllowImeCommit() const;
    uint32_t lastCreatedViewId() const { return lastCreatedViewId_; }
    void recordPermissionOrigin(const std::string &origin);
    void clearPermissions(const std::string &originFilter, const std::string &permission = "");
    void setClipboardText(const std::string &text);

    static Host *activeHost();
    static void setCefReady(bool ready);
    static bool isCefReady();
    View *findViewByBrowserWindow(Window win);
    void forgetNonBrowserWindow(Window win);
    bool hasVisibleSibling(const View *incoming, Window parentXid) const;
    bool hasSiblingAwaitingSwap(const View *outgoing, Window parentXid) const;
    void flushDeferredHides(Window parentXid, const View *ready = nullptr);

    // Thread-safe User-Agent lookup (shared with Views for TID_IO OnBeforeResourceLoad)
    std::shared_ptr<UserAgentStore> userAgentStore() const { return uaStore_; }
    void setProfileUserAgent(const std::string &ua);
    void setSiteUserAgent(const std::string &host, const std::string &ua);
    bool hasSiteUserAgents() const { return uaStore_ && uaStore_->hasSiteUserAgents(); }
    bool hasAnyUserAgent() const { return uaStore_ && uaStore_->hasAnyUserAgent(); }
    std::string resolveUserAgent(const std::string &urlHost, const std::string &viewUa) const;
    void scheduleReclaimResources();
    void reclaimResources(uint32_t token);

private:
    void onFrames(std::vector<IpcFrame> &&frames);
    void handleFrame(const IpcFrame &f);
    void onDisconnect();
    void onX11Readable();
    void onWaylandClipReadable();
    void flushCookiesAndQuit();
    View *findViewByContainer(Window win) const;

    int ipcFd_ = -1;
    bool debug_ = false;
    bool wayland_ = false;
    bool waylandSupportsSuspended_ = false;
    bool hwVideoDecode_ = false;
    bool hwAccel_ = true;
    bool pdfViewer_ = true;
    bool geolocationEnabled_ = false;
    std::string widevineCdmPath_;
    std::string widevineVersion_;
    int remoteDebuggingPort_ = 0;
    bool persistSessionCookies_ = false;
    bool shuttingDown_ = false;
    bool cookieFlushStarted_ = false;
    bool cookieFlushDone_ = false;

    std::unique_ptr<Ipc> ipc_;
    std::unique_ptr<X11Embed> x11_;
    std::unique_ptr<WaylandClipboard> waylandClip_;
    std::unique_ptr<MediaDownloader> mediaDownloader_;
    KeyMatcher keyMatcher_;
    std::unordered_map<uint32_t, CefRefPtr<View>> views_;
    std::unordered_set<Window> nonBrowserWindows_;
    std::unordered_set<std::string> permissionOrigins_;
    std::shared_ptr<UserAgentStore> uaStore_ = std::make_shared<UserAgentStore>();
    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);
    uint32_t reclaimToken_ = 0;
    uint32_t nextSerial_ = 1u;
    uint32_t nextHostViewId_ = ECEF_VIEW_HOST_BIT | 1u;
    uint32_t lastCreatedViewId_ = 0;
    uint32_t nextDownloadId_ = 1u;
};

// Implemented in xcb_filter.cpp: sync Chromium's GtkIMContext focus state on X11.
void notifyGtkImFocusIn(uint32_t viewId);
void notifyGtkImFocusOut(uint32_t viewId);
bool hasActiveGtkImPreedit(uint32_t viewId);

} // namespace ecef
