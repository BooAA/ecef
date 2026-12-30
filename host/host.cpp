// SPDX-License-Identifier: GPL-3.0-or-later
#include "host.h"

#include "cef_task_util.h"
#include "chromium_flags.h"
#include "diag.h"
#include "ecef_proto.h"

#include "include/cef_app.h"
#include "include/cef_cookie.h"
#include "include/cef_request_context.h"
#include "include/cef_version.h"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <limits>
#include <dirent.h>
#include <fstream>
#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <sys/resource.h>

#ifndef ECEF_VERSION_STR
#define ECEF_VERSION_STR "1.6.0"
#endif
#ifndef ECEF_CEF_BUILD_ID
#define ECEF_CEF_BUILD_ID "unknown"
#endif
#ifndef ECEF_PATCH_SET
#define ECEF_PATCH_SET "unknown"
#endif

namespace ecef {

namespace {

std::string normalizeOriginKey(const std::string &s)
{
    std::string out = s;
    while (!out.empty() && (out.back() == ' ' || out.back() == '\t')) out.pop_back();
    size_t start = 0;
    while (start < out.size() && (out[start] == ' ' || out[start] == '\t')) ++start;
    if (start > 0) out.erase(0, start);
    while (!out.empty() && out.back() == '/') out.pop_back();
    return out;
}

bool originMatchesFilter(const std::string &candidate, const std::string &filter, bool exactOnly)
{
    if (filter.empty()) return true;
    const std::string c = normalizeOriginKey(candidate);
    if (exactOnly) return c == filter;
    return c.rfind(filter, 0) == 0;
}

std::atomic<Host *> g_activeHost{nullptr};
std::atomic<bool> g_cefReady{false};

class CookieFlushCb final : public CefCompletionCallback {
public:
    explicit CookieFlushCb(std::weak_ptr<std::atomic<bool>> alive)
        : alive_(std::move(alive)) {}

    void OnComplete() override
    {
        auto alive = alive_.lock();
        if (!alive || !alive->load(std::memory_order_acquire)) return;
        if (Host *h = Host::activeHost()) {
            h->onCookieFlushComplete();
        }
    }

private:
    std::weak_ptr<std::atomic<bool>> alive_;
    IMPLEMENT_REFCOUNTING(CookieFlushCb);
};

} // namespace

Host *Host::activeHost()
{
    return g_activeHost.load(std::memory_order_acquire);
}

void Host::setCefReady(bool ready)
{
    g_cefReady.store(ready, std::memory_order_release);
}

bool Host::isCefReady()
{
    return g_cefReady.load(std::memory_order_acquire);
}

Host::Host(int ipcFd, bool debug, bool wayland, bool hwVideoDecode, bool hwAccel, bool pdfViewer,
           bool enableGeolocation, std::string widevineCdmPath, std::string widevineVersion,
           int remoteDebuggingPort, bool persistSessionCookies)
    : ipcFd_(ipcFd), debug_(debug), wayland_(wayland), hwVideoDecode_(hwVideoDecode),
      hwAccel_(hwAccel), pdfViewer_(pdfViewer), geolocationEnabled_(enableGeolocation),
      widevineCdmPath_(std::move(widevineCdmPath)),
      widevineVersion_(std::move(widevineVersion)),
      remoteDebuggingPort_(remoteDebuggingPort),
      persistSessionCookies_(persistSessionCookies)
{
    g_activeHost.store(this, std::memory_order_release);
}

Host::~Host()
{
    alive_->store(false, std::memory_order_release);
    Host *expected = this;
    g_activeHost.compare_exchange_strong(expected, nullptr, std::memory_order_release);
    if (ipc_) {
        ipc_->stop();
    }
    for (auto &kv : views_) {
        if (kv.second) kv.second->detachHost();
    }
    views_.clear();
}

bool Host::start()
{
    if (!wayland_) {
        x11_ = std::make_unique<X11Embed>();
        X11Callbacks cbs;
        cbs.onConfigure = [this](Window w, int width, int height) {
            if (View *v = findViewByContainer(w)) v->onX11Configure(width, height);
        };
        cbs.onButtonPress = [this](Window w, unsigned int button) {
            if (View *v = findViewByContainer(w)) v->onX11ButtonPress(button);
        };
        cbs.onFocusIn = [this](Window w, int detail) {
            if (View *v = findViewByContainer(w)) v->onX11FocusIn(detail);
        };
        cbs.onFocusOut = [this](Window w, int mode, int detail, unsigned long serial) {
            if (View *v = findViewByContainer(w)) v->onX11FocusOut(mode, detail, serial);
        };
        cbs.onMap = [this](Window w) {
            if (View *v = findViewByContainer(w)) v->onX11Mapped();
        };
        cbs.onUnmap = [this](Window w) {
            if (View *v = findViewByContainer(w)) v->onX11Unmapped();
        };
        cbs.onDestroy = [this](Window w) {
            nonBrowserWindows_.erase(w);
        };
        cbs.onPropertyNotify = [this](Window w, Atom atom, bool deleted) {
            for (auto &kv : views_) {
                if (kv.second && !kv.second->isToplevel() && kv.second->outerXid() == w) {
                    kv.second->onX11FrameProperty(atom, deleted);
                }
            }
        };
        cbs.onXSettingsChanged = [this]() {
            for (auto &kv : views_) {
                if (kv.second) kv.second->onXSettingsChanged();
            }
        };
        cbs.onButtonRelease = [this](Window w) {
            if (View *v = findViewByContainer(w)) v->flushDeferredUiRequests();
        };
        cbs.onCloseRequest = [this](Window w) {
            if (View *v = findViewByContainer(w)) v->onX11CloseRequest();
        };
        if (!x11_->init(std::move(cbs))) {
            return false;
        }
    }

    ipc_ = std::make_unique<Ipc>(
        ipcFd_, debug_,
        [this](std::vector<IpcFrame> &&frames) { onFrames(std::move(frames)); },
        [this]() { onDisconnect(); });

    if (x11_ && x11_->connectionFd() >= 0) {
        ipc_->setX11Fd(x11_->connectionFd(), [this]() { onX11Readable(); });
    } else if (wayland_) {
        waylandClip_ = std::make_unique<WaylandClipboard>();
        const bool clipOk = waylandClip_->init();
        // WHY: xdg_toplevel::state::suspended was added in xdg_wm_base v6.
        // Record the compositor's advertised version even if data-control
        // clipboard globals are absent so View::setVisible can skip hiding
        // CefBrowserView on v6+ compositors (avoiding blank tab-switch flashes)
        // while keeping the SetVisible(false) throttling fallback on older ones.
        waylandSupportsSuspended_ = (waylandClip_->xdgWmBaseVersion() >= 6);
        if (clipOk && waylandClip_->fd() >= 0) {
            ipc_->setX11Fd(waylandClip_->fd(), [this]() { onWaylandClipReadable(); });
        } else {
            waylandClip_.reset();
        }
    }

    ipc_->start();
    mediaDownloader_ = std::make_unique<MediaDownloader>(this);

    // Allow concurrent/automatic downloads; render inline PDFs with Chromium's
    // built-in PDFium viewer by default (matching Chrome) unless disabled via
    // --no-pdf-viewer / ECEF_PDF_VIEWER=0.  Content-Disposition: attachment
    // PDFs always download regardless of this preference.
    if (CefRefPtr<CefRequestContext> ctx = CefRequestContext::GetGlobalContext()) {
        CefRefPtr<CefValue> allow = CefValue::Create();
        allow->SetInt(1);
        CefString err;
        ctx->SetPreference("profile.default_content_setting_values.automatic_downloads", allow, err);

        CefRefPtr<CefValue> pdfExt = CefValue::Create();
        pdfExt->SetBool(!pdfViewer_);
        ctx->SetPreference("plugins.always_open_pdf_externally", pdfExt, err);
    }
    return true;
}

void Host::flushCookiesAndQuit()
{
    if (cookieFlushDone_) {
        CefQuitMessageLoop();
        return;
    }
    if (cookieFlushStarted_) return;
    cookieFlushStarted_ = true;
    CefRefPtr<CefCookieManager> cm = CefCookieManager::GetGlobalManager(nullptr);
    if (!cm || !cm->FlushStore(new CookieFlushCb(alive_))) {
        cookieFlushDone_ = true;
        CefQuitMessageLoop();
        return;
    }
    std::weak_ptr<std::atomic<bool>> aliveWeak = alive_;
    postUiDelayedTask(500, [aliveWeak]() {
        auto alive = aliveWeak.lock();
        if (!alive || !alive->load(std::memory_order_acquire)) return;
        Host *h = Host::activeHost();
        if (!h || !h->isShuttingDown() || h->cookieFlushDone_) return;
        h->cookieFlushDone_ = true;
        CefQuitMessageLoop();
    });
}

void Host::onCookieFlushComplete()
{
    cookieFlushDone_ = true;
    if (shuttingDown_ && views_.empty()) {
        CefQuitMessageLoop();
    }
}

void Host::shutdown()
{
    if (shuttingDown_) return;
    shuttingDown_ = true;
    if (mediaDownloader_) {
        mediaDownloader_->shutdown();
    }
    if (views_.empty()) {
        flushCookiesAndQuit();
        return;
    }
    std::vector<CefRefPtr<View>> toClose;
    toClose.reserve(views_.size());
    for (auto &kv : views_) {
        toClose.push_back(kv.second);
    }
    for (auto &v : toClose) {
        if (v) v->destroy();
    }
    if (views_.empty()) {
        flushCookiesAndQuit();
        return;
    }
    // Bounded fallback timer if any broken browser fails to emit OnBeforeClose.
    std::weak_ptr<std::atomic<bool>> aliveWeak = alive_;
    postUiDelayedTask(3000, [aliveWeak]() {
        auto alive = aliveWeak.lock();
        if (!alive || !alive->load(std::memory_order_acquire)) return;
        Host *h = Host::activeHost();
        if (!h || !h->isShuttingDown() || h->viewCount() == 0) return;
        std::fprintf(stderr,
                     "ecef-host: shutdown timeout with %zu view(s) still open; forcing exit\n",
                     h->viewCount());
        CefQuitMessageLoop();
    });
}

uint32_t Host::allocSerial()
{
    uint32_t s = nextSerial_++;
    if (s == 0) s = nextSerial_++;
    return s;
}

uint32_t Host::allocHostViewId()
{
    uint32_t id = nextHostViewId_++;
    if ((id & ECEF_VIEW_HOST_BIT) == 0) {
        nextHostViewId_ = ECEF_VIEW_HOST_BIT | 1u;
        id = nextHostViewId_++;
    }
    return id;
}

uint32_t Host::allocDownloadId()
{
    uint32_t id = nextDownloadId_++;
    if (id == 0) id = nextDownloadId_++;
    return id;
}

CefRefPtr<View> Host::createPopupView(uint32_t openerId, const std::string &url,
                                      const std::string &disposition)
{
    const uint32_t newId = allocHostViewId();
    auto itOp = views_.find(openerId);
    const bool popupToplevel = wayland_ ||
        (itOp != views_.end() && itOp->second && itOp->second->isToplevel());
    CefRefPtr<View> v = new View(newId, this, popupToplevel);
    if (itOp != views_.end() && itOp->second && itOp->second->scale() > 0.0) {
        v->setScale(itOp->second->scale());
    }
    if (!v->preparePopup()) {
        return nullptr;
    }
    views_[newId] = v;
    lastCreatedViewId_ = newId;
    nonBrowserWindows_.clear();

    auto d = CefDictionaryValue::Create();
    d->SetInt("opener", static_cast<int>(openerId));
    d->SetString("url", url);
    d->SetString("disposition", disposition);
    ipc_->sendDict(ECEF_EVT_NEW_VIEW, newId, 0, d, ECEF_FLAG_ESSENTIAL);
    v->reportPopupWindow();
    return v;
}

void Host::setProfileUserAgent(const std::string &ua)
{
    if (uaStore_) uaStore_->setProfileUserAgent(ua);
    for (auto &kv : views_) {
        if (kv.second) kv.second->refreshUserAgent();
    }
}

void Host::setSiteUserAgent(const std::string &host, const std::string &ua)
{
    if (uaStore_) uaStore_->setSiteUserAgent(host, ua);
    for (auto &kv : views_) {
        if (kv.second) kv.second->refreshUserAgent();
    }
}

std::string Host::resolveUserAgent(const std::string &urlHost, const std::string &viewUa) const
{
    if (!uaStore_) return viewUa;
    return uaStore_->resolveUserAgent(urlHost, viewUa);
}

void Host::recordPermissionOrigin(const std::string &origin)
{
    const std::string norm = normalizeOriginKey(origin);
    if (!norm.empty()) {
        permissionOrigins_.insert(norm);
    }
}

void Host::clearPermissions(const std::string &originFilter, const std::string &permission)
{
    const std::string filter = normalizeOriginKey(originFilter);
    bool exactOnly = !filter.empty() && permissionOrigins_.count(filter) > 0;

    std::vector<std::string> targets;
    for (const std::string &orig : permissionOrigins_) {
        if (originMatchesFilter(orig, filter, exactOnly)) {
            targets.push_back(orig);
        }
    }
    if (!filter.empty() && targets.empty()) {
        targets.push_back(filter);
    }

    std::vector<cef_content_setting_types_t> permTypes;
    if (permission.empty()) {
        permTypes = {
            CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS,
            CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC,
            CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA,
            CEF_CONTENT_SETTING_TYPE_GEOLOCATION,
            CEF_CONTENT_SETTING_TYPE_CLIPBOARD_READ_WRITE,
        };
    } else if (permission == "notifications") {
        permTypes = {CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS};
    } else if (permission == "mic") {
        permTypes = {CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC};
    } else if (permission == "camera") {
        permTypes = {CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA};
    } else if (permission == "camera+mic") {
        permTypes = {
            CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA,
            CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC,
        };
    } else if (permission == "geolocation") {
        permTypes = {CEF_CONTENT_SETTING_TYPE_GEOLOCATION};
    } else if (permission == "clipboard") {
        permTypes = {CEF_CONTENT_SETTING_TYPE_CLIPBOARD_READ_WRITE};
    }

    if (!permTypes.empty()) {
        if (CefRefPtr<CefRequestContext> ctx = CefRequestContext::GetGlobalContext()) {
            for (const std::string &orig : targets) {
                if (orig.find("://") == std::string::npos) continue;
                const std::string url = orig + "/";
                for (const auto t : permTypes) {
                    ctx->SetContentSetting(url, url, t, CEF_CONTENT_SETTING_VALUE_DEFAULT);
                }
            }
        }
    }

    // WHY: Only drop origin tracking when clearing all permissions for the
    // origin; single-permission revocations may leave other grants active.
    if (permission.empty()) {
        for (const std::string &orig : targets) {
            permissionOrigins_.erase(orig);
        }
    }
}

void Host::setClipboardText(const std::string &text)
{
    if (x11_) {
        x11_->setClipboardText(text);
    } else if (waylandClip_) {
        waylandClip_->setText(text);
    }
}

void Host::onWaylandClipReadable()
{
    bool alive = waylandClip_ && waylandClip_->drainEvents();
    if (alive && ipc_ && !shuttingDown_) {
        ipc_->rearmX11Fd();
    }
}

void Host::onViewClosed(uint32_t viewId, View *view)
{
    auto it = views_.find(viewId);
    if (it != views_.end() && (view == nullptr || it->second.get() == view)) {
        views_.erase(it);
        nonBrowserWindows_.clear();
    }
    if (shuttingDown_ && views_.empty()) {
        flushCookiesAndQuit();
        return;
    }
    scheduleReclaimResources();
}

// Debounce malloc_trim(0) by 500 ms after view closes so burst tab closes
// coalesce into one arena trim instead of trimming on every close; harmless
// no-op when CEF is built with PartitionAlloc-Everywhere.
void Host::scheduleReclaimResources()
{
#ifdef __GLIBC__
    const uint32_t tok = ++reclaimToken_;
    postUiDelayedTask(500, [tok]() {
        if (Host *h = Host::activeHost()) {
            h->reclaimResources(tok);
        }
    });
#endif
}

void Host::reclaimResources(uint32_t token)
{
    if (shuttingDown_ || token != reclaimToken_) return;
#ifdef __GLIBC__
    ::malloc_trim(0);
#endif
}

void Host::unfocusOtherViews(View *except)
{
    for (auto &kv : views_) {
        View *v = kv.second.get();
        if (v && v != except && !v->isToplevel() && v->isFocused()) {
            v->setFocus(false, false);
        }
    }
}

bool Host::shouldAllowImeCommit() const
{
    bool anyFocused = false;
    for (const auto &kv : views_) {
        const View *v = kv.second.get();
        if (!v) continue;
        if (v->isPendingBlur()) {
            return false;
        }
        if (v->isFocused() || v->isHoldingFocusForPermission()) {
            anyFocused = true;
        }
    }
    return anyFocused;
}

View *Host::findViewByContainer(Window win) const
{
    for (const auto &kv : views_) {
        if (kv.second && kv.second->containerXid() == win) {
            return kv.second.get();
        }
    }
    return nullptr;
}

void Host::forgetNonBrowserWindow(Window win)
{
    if (win != None) {
        nonBrowserWindows_.erase(win);
    }
}

bool Host::hasVisibleSibling(const View *incoming, Window parentXid) const
{
    if (parentXid == None) return false;
    for (const auto &kv : views_) {
        const View *v = kv.second.get();
        if (v && v != incoming && v->alive() && !v->isToplevel() &&
            v->parentXid() == parentXid && v->isVisible() &&
            v->containerXid() != None) {
            return true;
        }
    }
    return false;
}

bool Host::hasSiblingAwaitingSwap(const View *outgoing, Window parentXid) const
{
    if (parentXid == None) return false;
    for (const auto &kv : views_) {
        const View *v = kv.second.get();
        if (v && v != outgoing && v->alive() && !v->isToplevel() &&
            v->parentXid() == parentXid && v->isAwaitingFirstPaint()) {
            return true;
        }
    }
    return false;
}

void Host::flushDeferredHides(Window parentXid, const View *ready)
{
    if (parentXid == None) return;
    std::vector<CefRefPtr<View>> deferred;
    for (auto &kv : views_) {
        View *v = kv.second.get();
        if (v && v != ready && v->alive() && !v->isToplevel() &&
            v->parentXid() == parentXid && v->isDeferredHide()) {
            deferred.push_back(kv.second);
        }
    }
    for (auto &v : deferred) {
        if (v) v->finishDeferredHide();
    }
}

View *Host::findViewByBrowserWindow(Window win)
{
    if (win == None) return nullptr;
    for (const auto &kv : views_) {
        View *v = kv.second.get();
        if (v && (v->browserXid() == win || v->browserChildXid() == win)) {
            return v;
        }
    }
    if (nonBrowserWindows_.count(win) > 0 || !x11_) return nullptr;
    for (const auto &kv : views_) {
        View *v = kv.second.get();
        if (v && (v->containerXid() == win || v->parentXid() == win || v->outerXid() == win)) {
            return nullptr;
        }
    }
    Window p = x11_->parentWindow(win);
    if (p != None) {
        for (const auto &kv : views_) {
            View *v = kv.second.get();
            if (v && v->browserXid() == p) {
                v->setBrowserChildXid(win);
                nonBrowserWindows_.erase(win);
                return v;
            }
        }
    }
    if (nonBrowserWindows_.size() >= 256) {
        nonBrowserWindows_.clear();
    }
    nonBrowserWindows_.insert(win);
    return nullptr;
}

void Host::onX11Readable()
{
    if (x11_) {
        x11_->drainEvents();
    }
    if (ipc_ && !shuttingDown_) {
        ipc_->rearmX11Fd();
    }
}

void Host::onDisconnect()
{
    if (debug_) {
        std::fprintf(stderr, "ecef-host: IPC disconnected, shutting down\n");
    }
    shutdown();
}

void Host::onFrames(std::vector<IpcFrame> &&frames)
{
    for (const auto &f : frames) {
        handleFrame(f);
        if (shuttingDown_) break;
    }
}

void Host::handleFrame(const IpcFrame &f)
{
    switch (f.type) {
    case ECEF_MSG_HELLO: {
        struct rlimit nofile{};
        getrlimit(RLIMIT_NOFILE, &nofile);
        auto d = CefDictionaryValue::Create();
        d->SetInt("version", static_cast<int>(ECEF_PROTO_VERSION));
        d->SetBool("ok", true);
        d->SetString("backend", "cef");
        d->SetString("ecef_version", ECEF_VERSION_STR);
        d->SetString("cef", CEF_VERSION);
        d->SetString("chromium", std::to_string(CHROME_VERSION_MAJOR) + "." +
                                 std::to_string(CHROME_VERSION_MINOR) + "." +
                                 std::to_string(CHROME_VERSION_BUILD) + "." +
                                 std::to_string(CHROME_VERSION_PATCH));
        d->SetString("cef_build_id", ECEF_CEF_BUILD_ID);
        d->SetString("patch_set", ECEF_PATCH_SET);
        d->SetString("platform", wayland_ ? "wayland" : "x11");
        d->SetBool("hw_accel", hwAccel_);
        d->SetBool("vaapi_requested", hwVideoDecode_ && hwAccel_);
        d->SetBool("pdf_viewer", pdfViewer_);
        d->SetBool("geolocation_enabled", geolocationEnabled_);
        d->SetBool("pipewire", true);
        d->SetBool("widevine_enabled", !widevineCdmPath_.empty());
        d->SetString("widevine_cdm_path", widevineCdmPath_);
        d->SetString("widevine_cdm_version", widevineVersion_);
        d->SetInt("remote_debugging_port", remoteDebuggingPort_);
        d->SetBool("persist_session_cookies", persistSessionCookies_);
        d->SetInt("nofile_soft", static_cast<int>(nofile.rlim_cur > 0x7fffffffULL ? 0x7fffffffULL : nofile.rlim_cur));
        d->SetInt("nofile_hard", static_cast<int>(nofile.rlim_max > 0x7fffffffULL ? 0x7fffffffULL : nofile.rlim_max));
        d->SetString("error", "");
        ipc_->sendDict(ECEF_MSG_HELLO_REPLY, 0, f.serial, d, ECEF_FLAG_ESSENTIAL);
        return;
    }
    case ECEF_MSG_PING:
        ipc_->sendRaw(ECEF_MSG_PONG, 0, f.serial, f.payload,
                      ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL);
        return;
    case ECEF_MSG_SHUTDOWN:
        shutdown();
        return;
    default:
        break;
    }

    auto obj = Ipc::jsonToDict(f.payload);

    switch (f.type) {
    case ECEF_CMD_CREATE_VIEW: {
        const std::string url = obj->HasKey("url") ? obj->GetString("url").ToString() : "about:blank";
        const bool toplevel = obj->HasKey("toplevel") && obj->GetBool("toplevel");
        if (auto existing = views_.find(f.viewId); existing != views_.end()) {
            CefRefPtr<View> old = existing->second;
            views_.erase(existing);
            if (old) old->destroy();
        }
        CefRefPtr<View> view = new View(f.viewId, this, toplevel);
        views_[f.viewId] = view;
        lastCreatedViewId_ = f.viewId;
        nonBrowserWindows_.clear();
        if (obj->HasKey("scale")) {
            view->setScale(obj->GetDouble("scale"));
        }
        if (obj->HasKey("audio_muted")) {
            view->setAudioMuted(obj->GetBool("audio_muted"));
        }
        if (obj->HasKey("playback_requires_gesture")) {
            view->setPlaybackRequiresGesture(obj->GetBool("playback_requires_gesture"));
        }
        if (obj->HasKey("javascript")) {
            view->setJavascriptEnabled(obj->GetBool("javascript"));
        }
        if (obj->HasKey("console_log")) {
            view->setConsoleLogEnabled(obj->GetBool("console_log"));
        }
        InitialPlacement placement;
        auto getWin = [&obj](const char *key) -> Window {
            if (!obj->HasKey(key)) return None;
            auto t = obj->GetType(key);
            if (t == VTYPE_INT) return static_cast<Window>(static_cast<uint32_t>(obj->GetInt(key)));
            if (t == VTYPE_DOUBLE) {
                const double dv = obj->GetDouble(key);
                if (std::isfinite(dv) && dv >= 0.0 &&
                    dv <= static_cast<double>(std::numeric_limits<uint32_t>::max())) {
                    return static_cast<Window>(dv);
                }
                return None;
            }
            return None;
        };
        placement.parent = getWin("parent");
        placement.outer = getWin("outer");
        if (placement.outer == None) placement.outer = placement.parent;
        if (obj->HasKey("w") && obj->HasKey("h")) {
            placement.x = obj->HasKey("x") ? obj->GetInt("x") : 0;
            placement.y = obj->HasKey("y") ? obj->GetInt("y") : 0;
            placement.w = obj->GetInt("w");
            placement.h = obj->GetInt("h");
            placement.hasGeom = true;
        }
        placement.visible = obj->HasKey("visible") && obj->GetBool("visible");
        if (!view->init(url, placement)) {
            views_.erase(f.viewId);
        }
        return;
    }
    case ECEF_CMD_DESTROY_VIEW: {
        auto it = views_.find(f.viewId);
        if (it != views_.end()) {
            it->second->destroy();
        }
        return;
    }
    case ECEF_CMD_SET_KEYS: {
        std::vector<KeySpec> unfocus, forward;
        auto parseList = [](CefRefPtr<CefListValue> arr, std::vector<KeySpec> &out) {
            if (!arr) return;
            for (size_t i = 0; i < arr->GetSize(); ++i) {
                std::string s;
                if (arr->GetType(i) == VTYPE_STRING) {
                    s = arr->GetString(i).ToString();
                } else if (arr->GetType(i) == VTYPE_DICTIONARY) {
                    auto d = arr->GetDictionary(i);
                    if (d->HasKey("spec")) s = d->GetString("spec").ToString();
                    else if (d->HasKey("key")) s = d->GetString("key").ToString();
                }
                KeySpec ks;
                if (!s.empty() && parseEmacsKeySpec(s, ks)) {
                    out.push_back(std::move(ks));
                }
            }
        };
        if (obj->HasKey("unfocus") && obj->GetType("unfocus") == VTYPE_LIST) {
            parseList(obj->GetList("unfocus"), unfocus);
        }
        if (obj->HasKey("forward") && obj->GetType("forward") == VTYPE_LIST) {
            parseList(obj->GetList("forward"), forward);
        }
        keyMatcher_.setKeys(std::move(unfocus), std::move(forward));
        return;
    }
    case ECEF_CMD_DOWNLOAD_ACTION: {
        uint32_t dlId = obj->HasKey("id") ? static_cast<uint32_t>(obj->GetInt("id")) : 0;
        std::string action = obj->HasKey("action") ? obj->GetString("action").ToString() : "";
        std::string path = obj->HasKey("path") ? obj->GetString("path").ToString() : "";
        if (mediaDownloader_) {
            if (action == "cancel" && mediaDownloader_->cancelDownload(dlId)) {
                return;
            }
            if (action == "cleanup" && mediaDownloader_->cleanupDownload(dlId)) {
                return;
            }
        }
        for (auto &kv : views_) {
            if (kv.second && kv.second->handleDownloadAction(dlId, action, path)) {
                break;
            }
        }
        return;
    }
    case ECEF_CMD_SET_USER_AGENT: {
        std::string ua = obj->HasKey("user_agent") ? obj->GetString("user_agent").ToString() : "";
        if (obj->HasKey("host")) {
            setSiteUserAgent(obj->GetString("host").ToString(), ua);
            return;
        }
        std::string scope = obj->HasKey("scope") ? obj->GetString("scope").ToString() : "";
        if (f.viewId == 0 || scope == "profile") {
            setProfileUserAgent(ua);
            return;
        }
        auto itv = views_.find(f.viewId);
        if (itv != views_.end() && itv->second) {
            itv->second->setUserAgent(ua);
        }
        return;
    }
    case ECEF_CMD_CLEAR_PERMISSIONS: {
        std::string origin = obj->HasKey("origin") ? obj->GetString("origin").ToString() : "";
        std::string permission = obj->HasKey("permission") ? obj->GetString("permission").ToString() : "";
        clearPermissions(origin, permission);
        return;
    }
    case ECEF_CMD_CLIPBOARD: {
        std::string text = obj->HasKey("text") ? obj->GetString("text").ToString() : "";
        bool paste = obj->HasKey("paste") && obj->GetBool("paste");
        if (!text.empty()) {
            setClipboardText(text);
        }
        if (f.viewId != 0) {
            auto itv = views_.find(f.viewId);
            if (itv != views_.end() && itv->second) {
                itv->second->clipboard(text, paste);
            }
        }
        return;
    }
    case ECEF_CMD_DIAG: {
        auto d = CefDictionaryValue::Create();
        auto c = CefDictionaryValue::Create();
        c->SetString("cef", CEF_VERSION);
        c->SetString("chromium", std::to_string(CHROME_VERSION_MAJOR) + "." +
                                 std::to_string(CHROME_VERSION_MINOR) + "." +
                                 std::to_string(CHROME_VERSION_BUILD) + "." +
                                 std::to_string(CHROME_VERSION_PATCH));
        c->SetString("cef_build_id", ECEF_CEF_BUILD_ID);
        c->SetString("patch_set", ECEF_PATCH_SET);
        ChromiumFlagOptions flagOpts;
        flagOpts.wayland = wayland_;
        flagOpts.hwVideoDecode = hwVideoDecode_;
        c->SetString("flags", formatChromiumSwitches(defaultChromiumSwitches(flagOpts)));
        d->SetDictionary("chromium", c);

        auto h = CefDictionaryValue::Create();
        h->SetString("platform", wayland_ ? "wayland" : "x11");
        h->SetBool("hw_video_decode", hwVideoDecode_);
        h->SetBool("pdf_viewer", pdfViewer_);
        d->SetDictionary("host", h);

        auto wv = CefDictionaryValue::Create();
        wv->SetBool("enabled", !widevineCdmPath_.empty());
        wv->SetString("path", widevineCdmPath_);
        wv->SetString("version", widevineVersion_);
        d->SetDictionary("widevine", wv);

        d->SetDictionary("gl", probeGlInfo(x11_ ? x11_->display() : nullptr));
        d->SetList("drm", probeDrmNodes());

        if (!wayland_ && x11_ && x11_->display()) {
            d->SetDictionary("x11", probeX11Info(x11_->display()));
            x11_->scheduleDrainEvents();
        }

        std::string shotPath = obj->HasKey("screenshot_path")
            ? obj->GetString("screenshot_path").ToString() : "";
        CefRefPtr<View> shotView;
        if (!shotPath.empty() && f.viewId != 0) {
            auto itv = views_.find(f.viewId);
            if (itv != views_.end() && itv->second) {
                shotView = itv->second;
            }
        }

        struct DiagJoin {
            uint32_t vid = 0;
            uint32_t ser = 0;
            int remaining = 0;
            std::weak_ptr<std::atomic<bool>> aliveWeak;
            CefRefPtr<CefDictionaryValue> dict;
        };
        auto join = std::make_shared<DiagJoin>();
        join->vid = f.viewId;
        join->ser = f.serial;
        join->remaining = shotView ? 2 : 1;
        join->aliveWeak = alive_;
        join->dict = d;

        auto maybeSend = [join]() {
            if (--join->remaining == 0) {
                auto alive = join->aliveWeak.lock();
                if (!alive || !alive->load(std::memory_order_acquire)) return;
                if (Host *h = Host::activeHost(); h && h->ipc()) {
                    h->ipc()->sendDict(ECEF_EVT_DIAG, join->vid, join->ser, join->dict);
                }
            }
        };

        collectVaapiDiagnostics(2000, hwVideoDecode_ && hwAccel_, getpid(),
                                [join, maybeSend](CefRefPtr<CefDictionaryValue> va) {
            join->dict->SetDictionary("vaapi", va);
            maybeSend();
        });

        if (shotView) {
            shotView->captureScreenshot(shotPath, [join, maybeSend](bool ok) {
                join->dict->SetBool("screenshot_ok", ok);
                maybeSend();
            });
        }
        return;
    }
    default:
        break;
    }

    auto it = views_.find(f.viewId);
    if (it == views_.end() || !it->second) return;
    View *v = it->second.get();

    switch (f.type) {
    case ECEF_CMD_REPARENT: {
        auto getWin = [&obj](const char *key) -> Window {
            if (!obj->HasKey(key)) return None;
            auto t = obj->GetType(key);
            if (t == VTYPE_INT) return static_cast<Window>(static_cast<uint32_t>(obj->GetInt(key)));
            if (t == VTYPE_DOUBLE) {
                const double dv = obj->GetDouble(key);
                if (std::isfinite(dv) && dv >= 0.0 &&
                    dv <= static_cast<double>(std::numeric_limits<uint32_t>::max())) {
                    return static_cast<Window>(dv);
                }
                return None;
            }
            return None;
        };
        Window parent = getWin("parent");
        Window outer = getWin("outer");
        if (outer == None) outer = parent;
        v->reparent(parent, outer, f.serial);
        break;
    }
    case ECEF_CMD_RESIZE: {
        int x = obj->HasKey("x") ? obj->GetInt("x") : 0;
        int y = obj->HasKey("y") ? obj->GetInt("y") : 0;
        int w = obj->HasKey("w") ? obj->GetInt("w") : 800;
        int h = obj->HasKey("h") ? obj->GetInt("h") : 600;
        if (x11_ && !x11_->hasXSettingsOwner() && x11_->refreshXSettings()) {
            for (auto &kv : views_) {
                if (kv.second) kv.second->onXSettingsChanged();
            }
        }
        if (obj->HasKey("scale")) {
            v->setScale(obj->GetDouble("scale"));
        }
        v->resize(x, y, w, h);
        break;
    }
    case ECEF_CMD_SET_VISIBLE:
        v->setVisible(obj->HasKey("visible") && obj->GetBool("visible"));
        break;
    case ECEF_CMD_SET_FOCUS: {
        const bool hasHold = obj->HasKey("hold_focus");
        const bool hasFocused = obj->HasKey("focused");
        if (hasHold) {
            v->setHoldFocus(obj->GetBool("hold_focus"));
        }
        if (hasFocused || !hasHold) {
            bool focused = hasFocused && obj->GetBool("focused");
            bool returnFocus = !obj->HasKey("return_focus") || obj->GetBool("return_focus");
            if (debug_) {
                std::fprintf(stderr, "ecef-host: IPC SET_FOCUS view=%u focused=%d ret=%d ser=%u\n",
                             f.viewId, focused ? 1 : 0, returnFocus ? 1 : 0, f.serial);
            }
            v->setFocus(focused, returnFocus, f.serial);
        }
        break;
    }
    case ECEF_CMD_LOAD_URL:
        if (obj->HasKey("url")) v->loadUrl(obj->GetString("url").ToString());
        break;
    case ECEF_CMD_NAVIGATE:
        if (obj->HasKey("action")) v->navigate(obj->GetString("action").ToString());
        break;
    case ECEF_CMD_SET_ZOOM:
        if (obj->HasKey("zoom")) v->setZoom(obj->GetDouble("zoom"));
        break;
    case ECEF_CMD_FIND_TEXT: {
        std::string q = obj->HasKey("query") ? obj->GetString("query").ToString() : "";
        bool backward = obj->HasKey("backward") && obj->GetBool("backward");
        bool cs = obj->HasKey("case_sensitive") && obj->GetBool("case_sensitive");
        v->findText(q, backward, cs);
        break;
    }
    case ECEF_CMD_EXEC_JS: {
        std::string code = obj->HasKey("code") ? obj->GetString("code").ToString() : "";
        uint32_t world = obj->HasKey("world") ? static_cast<uint32_t>(obj->GetInt("world")) : 0;
        v->execJs(f.serial, code, world);
        break;
    }
    case ECEF_CMD_CLICK: {
        double x = obj->HasKey("x") ? obj->GetDouble("x") : 0.0;
        double y = obj->HasKey("y") ? obj->GetDouble("y") : 0.0;
        int btn = obj->HasKey("button") ? obj->GetInt("button") : 1;
        v->click(x, y, btn);
        break;
    }
    case ECEF_CMD_POINTER_MOVE: {
        double x = obj->HasKey("x") ? obj->GetDouble("x") : 0.0;
        double y = obj->HasKey("y") ? obj->GetDouble("y") : 0.0;
        v->pointerMove(x, y);
        break;
    }
    case ECEF_CMD_WHEEL: {
        double x = obj->HasKey("x") ? obj->GetDouble("x") : 0.0;
        double y = obj->HasKey("y") ? obj->GetDouble("y") : 0.0;
        double dx = obj->HasKey("dx") ? obj->GetDouble("dx") : 0.0;
        double dy = obj->HasKey("dy") ? obj->GetDouble("dy") : 0.0;
        v->wheel(x, y, dx, dy);
        break;
    }
    case ECEF_CMD_PRINT_TO_PDF: {
        std::string path = obj->HasKey("path") ? obj->GetString("path").ToString() : "";
        v->printToPdf(f.serial, path, obj);
        break;
    }
    case ECEF_CMD_SET_AUDIO_MUTED:
        v->setAudioMuted(obj->HasKey("muted") && obj->GetBool("muted"));
        break;
    case ECEF_CMD_SET_SETTINGS: {
        if (obj->HasKey("audio_muted")) {
            v->setAudioMuted(obj->GetBool("audio_muted"));
        }
        if (obj->HasKey("playback_requires_gesture")) {
            v->setPlaybackRequiresGesture(obj->GetBool("playback_requires_gesture"));
        }
        if (obj->HasKey("javascript")) {
            v->setJavascriptEnabled(obj->GetBool("javascript"));
        }
        if (obj->HasKey("console_log")) {
            v->setConsoleLogEnabled(obj->GetBool("console_log"));
        }
        break;
    }
    case ECEF_CMD_DEVTOOLS: {
        std::string action = obj->HasKey("action") ? obj->GetString("action").ToString() : "toggle";
        int x = obj->HasKey("x") ? obj->GetInt("x") : 0;
        int y = obj->HasKey("y") ? obj->GetInt("y") : 0;
        v->toggleDevTools(action, x, y);
        break;
    }
    case ECEF_CMD_UI_REPLY: {
        bool accepted = obj->HasKey("accepted") && obj->GetBool("accepted");
        bool reset = !accepted && obj->HasKey("reset") && obj->GetBool("reset");
        CefRefPtr<CefValue> val = obj->HasKey("value") ? obj->GetValue("value") : nullptr;
        v->handleUiReply(f.serial, accepted, val, reset);
        break;
    }
    case ECEF_CMD_USER_SCRIPT: {
        std::string op = obj->HasKey("op") ? obj->GetString("op").ToString() : "add";
        std::string source = obj->HasKey("source") ? obj->GetString("source").ToString() : "";
        uint32_t world = obj->HasKey("world") ? static_cast<uint32_t>(obj->GetInt("world")) : 0;
        std::string point = obj->HasKey("point") ? obj->GetString("point").ToString() : "document_ready";
        bool subframes = obj->HasKey("subframes") && obj->GetBool("subframes");
        v->userScript(op, source, world, point, subframes);
        break;
    }
    case ECEF_CMD_MEDIA_LIST: {
        if (mediaDownloader_) {
            auto items = v->sniffedMediaSnapshot();
            std::string ua = v->effectiveUserAgentForUrl(
                items.empty() ? std::string() : items.front().url);
            mediaDownloader_->probeAndEmitMediaList(
                f.viewId, f.serial, v->lastTitle(), std::move(items),
                v->requestContext(), ua);
        }
        break;
    }
    case ECEF_CMD_MEDIA_DOWNLOAD: {
        std::string kind = obj->HasKey("kind") ? obj->GetString("kind").ToString() : "hls";
        std::string url = obj->HasKey("url") ? obj->GetString("url").ToString() : "";
        std::string audioUrl = obj->HasKey("audio_url") ? obj->GetString("audio_url").ToString() : "";
        std::string referrer = obj->HasKey("referrer") ? obj->GetString("referrer").ToString() : "";
        std::string outputPath = obj->HasKey("path") ? obj->GetString("path").ToString() : "";
        std::string filename = obj->HasKey("filename") ? obj->GetString("filename").ToString() : "";
        int concurrency = obj->HasKey("concurrency") ? obj->GetInt("concurrency") : MediaDownloader::kDefaultConcurrency;
        if (kind == "direct") {
            v->startDirectMediaDownload(url, outputPath);
        } else if (mediaDownloader_) {
            mediaDownloader_->startHlsDownload(
                f.viewId, url, audioUrl, referrer, outputPath, filename,
                concurrency, v->requestContext(), v->effectiveUserAgentForUrl(url));
        }
        break;
    }
    default:
        break;
    }
}

} // namespace ecef
