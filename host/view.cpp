// SPDX-License-Identifier: GPL-3.0-or-later
#include "view.h"

#include "cef_task_util.h"
#include "desktop_portal.h"
#include "ecef_proto.h"
#include "hls_parser.h"
#include "host.h"
#include "ipc.h"
#include "x11_embed.h"

#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/cef_x509_certificate.h"
#include "include/views/cef_browser_view_delegate.h"
#include "include/views/cef_display.h"
#include "include/views/cef_window_delegate.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <dirent.h>
#include <filesystem>
#include <fstream>
#include <set>
#include <sstream>
#include <sys/random.h>
#include <time.h>
#include <unistd.h>

namespace ecef {

namespace {

int64_t monotonicUs()
{
    struct timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000000LL + ts.tv_nsec / 1000LL;
}

std::string extractLowerHost(const std::string &url)
{
    if (url.empty()) return {};
    CefURLParts parts;
    if (!CefParseURL(url, parts)) return {};
    return asciiToLower(CefString(&parts.host).ToString());
}

std::string extractUrlScheme(const std::string &url)
{
    const size_t colon = url.find(':');
    if (colon == std::string::npos || colon == 0) return {};
    for (size_t i = 0; i < colon; ++i) {
        const unsigned char c = static_cast<unsigned char>(url[i]);
        if (i == 0) {
            if (!std::isalpha(c)) return {};
        } else if (!std::isalnum(c) && c != '+' && c != '-' && c != '.') {
            return {};
        }
    }
    return asciiToLower(url.substr(0, colon));
}

bool isInternalBrowserScheme(const std::string &scheme)
{
    if (scheme.empty()) return true;
    static const char *const kAllowed[] = {
        "http", "https", "file", "about", "data", "blob", "javascript",
        "chrome", "chrome-extension", "chrome-untrusted", "chrome-error",
        "devtools", "view-source", "ws", "wss"
    };
    for (const char *s : kAllowed) {
        if (scheme == s) return true;
    }
    return false;
}

std::string certErrorName(cef_errorcode_t code)
{
    switch (code) {
    case ERR_CERT_COMMON_NAME_INVALID: return "ERR_CERT_COMMON_NAME_INVALID";
    case ERR_CERT_DATE_INVALID: return "ERR_CERT_DATE_INVALID";
    case ERR_CERT_AUTHORITY_INVALID: return "ERR_CERT_AUTHORITY_INVALID";
    case ERR_CERT_CONTAINS_ERRORS: return "ERR_CERT_CONTAINS_ERRORS";
    case ERR_CERT_NO_REVOCATION_MECHANISM: return "ERR_CERT_NO_REVOCATION_MECHANISM";
    case ERR_CERT_UNABLE_TO_CHECK_REVOCATION: return "ERR_CERT_UNABLE_TO_CHECK_REVOCATION";
    case ERR_CERT_REVOKED: return "ERR_CERT_REVOKED";
    case ERR_CERT_INVALID: return "ERR_CERT_INVALID";
    case ERR_CERT_WEAK_SIGNATURE_ALGORITHM: return "ERR_CERT_WEAK_SIGNATURE_ALGORITHM";
    case ERR_CERT_NON_UNIQUE_NAME: return "ERR_CERT_NON_UNIQUE_NAME";
    case ERR_CERT_WEAK_KEY: return "ERR_CERT_WEAK_KEY";
    case ERR_CERT_NAME_CONSTRAINT_VIOLATION: return "ERR_CERT_NAME_CONSTRAINT_VIOLATION";
    case ERR_CERT_VALIDITY_TOO_LONG: return "ERR_CERT_VALIDITY_TOO_LONG";
    default: return "SSL_ERROR_" + std::to_string(static_cast<int>(code));
    }
}

std::string formatIsoDate(const CefBaseTime &bt)
{
    if (bt.val == 0) return {};
    cef_time_t t{};
    if (!cef_time_from_basetime(bt, &t) || t.year <= 0) return {};
    char buf[32]{};
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d", t.year, t.month, t.day_of_month);
    return std::string(buf);
}

std::string generateBridgeToken()
{
    uint8_t bytes[16]{};
    ssize_t got = 0;
    while (got < static_cast<ssize_t>(sizeof(bytes))) {
        ssize_t n = getrandom(bytes + got, sizeof(bytes) - static_cast<size_t>(got), 0);
        if (n > 0) {
            got += n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        std::ifstream urandom("/dev/urandom", std::ios::binary);
        urandom.read(reinterpret_cast<char *>(bytes + got),
                     static_cast<std::streamsize>(sizeof(bytes) - static_cast<size_t>(got)));
        break;
    }
    static const char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(32);
    for (uint8_t b : bytes) {
        out.push_back(kHex[(b >> 4) & 0x0f]);
        out.push_back(kHex[b & 0x0f]);
    }
    return out;
}

bool constantTimeEquals(const std::string &a, const std::string &b)
{
    if (a.size() != b.size()) return false;
    unsigned char diff = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        diff |= static_cast<unsigned char>(a[i] ^ b[i]);
    }
    return diff == 0;
}

std::string originFromUrl(const std::string &url)
{
    if (url.empty()) return {};
    CefURLParts parts;
    if (!CefParseURL(url, parts)) return {};
    std::string scheme = CefString(&parts.scheme).ToString();
    std::string host = CefString(&parts.host).ToString();
    std::string port = CefString(&parts.port).ToString();
    if (scheme.empty() || host.empty()) return {};
    std::string origin = scheme + "://" + host;
    if (!port.empty()) {
        origin += ":" + port;
    }
    return origin;
}

bool isEcefRendererPid(pid_t pid)
{
    if (pid <= 1) return false;
    std::ifstream cmdf("/proc/" + std::to_string(pid) + "/cmdline", std::ios::binary);
    if (!cmdf) return false;
    std::string cmd((std::istreambuf_iterator<char>(cmdf)), std::istreambuf_iterator<char>());
    return cmd.find("ecef-helper") != std::string::npos &&
           cmd.find("--type=renderer") != std::string::npos;
}

pid_t findEcefRendererHostPid(pid_t hostPid, int nsPid, const std::string &pidNs)
{
    std::set<pid_t> seen;
    std::vector<pid_t> stack{hostPid};
    std::vector<pid_t> candidates;
    while (!stack.empty()) {
        pid_t cur = stack.back();
        stack.pop_back();
        if (cur <= 1 || !seen.insert(cur).second) continue;
        std::string taskDir = "/proc/" + std::to_string(cur) + "/task";
        if (DIR *td = opendir(taskDir.c_str())) {
            while (struct dirent *ent = readdir(td)) {
                if (ent->d_name[0] == '.') continue;
                std::ifstream ch(taskDir + "/" + ent->d_name + "/children");
                pid_t child = 0;
                while (ch >> child) stack.push_back(child);
            }
            closedir(td);
        }
        if (!isEcefRendererPid(cur)) continue;
        if (!pidNs.empty()) {
            char nsBuf[128];
            ssize_t n = readlink(("/proc/" + std::to_string(cur) + "/ns/pid").c_str(),
                                 nsBuf, sizeof(nsBuf) - 1);
            if (n <= 0) continue;
            nsBuf[n] = '\0';
            if (pidNs != nsBuf) continue;
        }
        if (nsPid > 0) {
            std::ifstream stf("/proc/" + std::to_string(cur) + "/status");
            std::string line;
            bool nsMatch = true;
            while (std::getline(stf, line)) {
                if (line.rfind("NSpid:", 0) == 0) {
                    size_t sp = line.find_last_of(" \t");
                    std::string tail = (sp == std::string::npos) ? "" : line.substr(sp + 1);
                    nsMatch = (tail == std::to_string(nsPid));
                    break;
                }
            }
            if (!nsMatch) continue;
        }
        if (!pidNs.empty() || nsPid > 1) {
            return cur;
        }
        candidates.push_back(cur);
    }
    if (candidates.size() == 1) {
        return candidates[0];
    }
    // Chromium's sandboxed chroot hides /proc/self/ns/pid so nsPid==1 for every
    // renderer under this host; pick a descendant renderer actively spinning ('R').
    for (pid_t cand : candidates) {
        std::ifstream sf("/proc/" + std::to_string(cand) + "/stat");
        std::string line;
        if (std::getline(sf, line)) {
            size_t rp = line.rfind(')');
            if (rp != std::string::npos && rp + 2 < line.size() && line[rp + 2] == 'R') {
                return cand;
            }
        }
    }
    return 0;
}

class WaylandWindowDelegate : public CefWindowDelegate {
public:
    WaylandWindowDelegate(CefRefPtr<View> view,
                          CefRefPtr<CefBrowserView> bv,
                          int w,
                          int h,
                          cef_runtime_style_t runtimeStyle = CEF_RUNTIME_STYLE_ALLOY)
        : view_(std::move(view)), browserView_(std::move(bv)),
          w_(w), h_(h), runtimeStyle_(runtimeStyle) {}

    cef_runtime_style_t GetWindowRuntimeStyle() override {
        return runtimeStyle_;
    }

    bool IsFrameless(CefRefPtr<CefWindow> /*window*/) override {
        return true;
    }

    CefRect GetInitialBounds(CefRefPtr<CefWindow> /*window*/) override {
        return CefRect(0, 0, w_, h_);
    }

    bool GetLinuxWindowProperties(CefRefPtr<CefWindow> /*window*/,
                                  CefLinuxWindowProperties &properties) override {
        CefString(&properties.wayland_app_id) = "org.gnu.emacs.ecef";
        return true;
    }

    void OnWindowCreated(CefRefPtr<CefWindow> window) override {
        window->AddChildView(browserView_);
        if (view_) view_->onWaylandWindowCreated(window);
    }

    void OnWindowDestroyed(CefRefPtr<CefWindow> /*window*/) override {
        browserView_ = nullptr;
        if (view_) view_->onWaylandWindowDestroyed();
        view_ = nullptr;
    }

    void OnWindowActivationChanged(CefRefPtr<CefWindow> /*window*/, bool active) override {
        if (view_) view_->onWaylandActivationChanged(active);
    }

    void OnWindowBoundsChanged(CefRefPtr<CefWindow> /*window*/,
                               const CefRect & /*new_bounds*/) override {
        if (view_) view_->onWaylandScaleMayHaveChanged();
    }

    void OnLayoutChanged(CefRefPtr<CefView> /*view*/,
                         const CefRect & /*new_bounds*/) override {
        if (view_) view_->onWaylandScaleMayHaveChanged();
    }

    bool CanClose(CefRefPtr<CefWindow> /*window*/) override {
        return view_ ? view_->onWaylandCanClose() : true;
    }

#ifdef CEF_HAS_NATIVE_BROWSER_APIS
    bool CanDeactivate(CefRefPtr<CefWindow> /*window*/) override {
        return view_ ? !(view_->isVisible() && view_->isHoldingFocusForPermission()) : true;
    }
#endif

private:
    CefRefPtr<View> view_;
    CefRefPtr<CefBrowserView> browserView_;
    int w_ = 800;
    int h_ = 600;
    cef_runtime_style_t runtimeStyle_ = CEF_RUNTIME_STYLE_ALLOY;
    IMPLEMENT_REFCOUNTING(WaylandWindowDelegate);
};

class WaylandBrowserViewDelegate : public CefBrowserViewDelegate {
public:
    explicit WaylandBrowserViewDelegate(
        CefRefPtr<View> owner = nullptr,
        cef_runtime_style_t runtimeStyle = CEF_RUNTIME_STYLE_ALLOY)
        : owner_(std::move(owner)), runtimeStyle_(runtimeStyle) {}

    cef_runtime_style_t GetBrowserRuntimeStyle() override {
        return runtimeStyle_;
    }

    CefRefPtr<CefBrowserViewDelegate> GetDelegateForPopupBrowserView(
        CefRefPtr<CefBrowserView> /*browser_view*/,
        const CefBrowserSettings & /*settings*/,
        CefRefPtr<CefClient> client,
        bool is_devtools) override
    {
        if (is_devtools) {
            // WHY: CEF's browser_view_impl.cc CHECKs that DevTools popups do
            // not request Alloy style; only Chrome style is supported.  Attach
            // our paired View so OnPopupBrowserViewCreated wraps DevTools in a
            // Chrome-style WaylandWindowDelegate (Emacs buffer in EWM).
            CefRefPtr<View> pending = owner_ ? owner_->takePendingDevToolsView() : nullptr;
            CefRefPtr<View> dtView = client ? static_cast<View *>(client.get()) : pending;
            return new WaylandBrowserViewDelegate(dtView, CEF_RUNTIME_STYLE_CHROME);
        }
        CefRefPtr<View> popupView = static_cast<View *>(client.get());
        return new WaylandBrowserViewDelegate(popupView, CEF_RUNTIME_STYLE_ALLOY);
    }

    bool OnPopupBrowserViewCreated(CefRefPtr<CefBrowserView> /*browser_view*/,
                                   CefRefPtr<CefBrowserView> popup_browser_view,
                                   bool is_devtools) override
    {
        CefRefPtr<View> popupView;
        if (popup_browser_view && popup_browser_view->GetBrowser() &&
            popup_browser_view->GetBrowser()->GetHost()) {
            CefRefPtr<CefClient> c = popup_browser_view->GetBrowser()->GetHost()->GetClient();
            if (c) popupView = static_cast<View *>(c.get());
        }
        if (!popupView && is_devtools && owner_) {
            popupView = owner_->takePendingDevToolsView();
        }
        if (!popupView) popupView = owner_;
        if (!popupView) return false;
        const cef_runtime_style_t style =
            is_devtools ? CEF_RUNTIME_STYLE_CHROME : CEF_RUNTIME_STYLE_ALLOY;
        CefRefPtr<CefWindowDelegate> winDel =
            new WaylandWindowDelegate(popupView, popup_browser_view, 800, 600, style);
        CefWindow::CreateTopLevelWindow(winDel);
        return true;
    }

private:
    CefRefPtr<View> owner_;
    cef_runtime_style_t runtimeStyle_ = CEF_RUNTIME_STYLE_ALLOY;
    IMPLEMENT_REFCOUNTING(WaylandBrowserViewDelegate);
};

class ViewDevToolsObserver : public CefDevToolsMessageObserver {
public:
    explicit ViewDevToolsObserver(CefRefPtr<View> view) : view_(std::move(view)) {}

    void OnDevToolsMethodResult(CefRefPtr<CefBrowser> /*browser*/,
                                int message_id,
                                bool success,
                                const void *result,
                                size_t result_size) override {
        if (view_) view_->onDevToolsResult(message_id, success, result, result_size);
    }

    void OnDevToolsAgentDetached(CefRefPtr<CefBrowser> /*browser*/) override {
        if (view_) view_->onDevToolsDetached();
    }

private:
    CefRefPtr<View> view_;
    IMPLEMENT_REFCOUNTING(ViewDevToolsObserver);
};

} // namespace

View::View(uint32_t id, Host *host, bool toplevel)
    : id_(id), host_(host), uaStore_(host ? host->userAgentStore() : nullptr),
      toplevel_(toplevel), bridgeToken_(generateBridgeToken())
{
    if (const char *ms = std::getenv("ECEF_RENDER_HEARTBEAT_MS")) {
        int v = std::atoi(ms);
        if (v >= 50) hbIntervalMs_ = v;
    }
    if (const char *miss = std::getenv("ECEF_RENDER_HEARTBEAT_MISS")) {
        int v = std::atoi(miss);
        if (v >= 1) hbMissMax_ = v;
    }
    if (const char *fd = std::getenv("ECEF_FREEZE_DELAY_MS")) {
        int v = std::atoi(fd);
        if (v >= 0) freezeDelayMs_ = v;
    }
}

View::~View()
{
    if (containerXid_ != None && host_ && host_->x11()) {
        host_->x11()->destroyContainer(containerXid_);
        containerXid_ = None;
    }
}

bool View::init(const std::string &initialUrl, const InitialPlacement &placement)
{
    if (!alive()) return false;
    CefBrowserSettings browserSettings;
    browserSettings.playback_requires_gesture =
        (playbackRequiresGesture_ > 0) ? STATE_ENABLED : STATE_DISABLED;
    // Keep WebPreferences::javascript_enabled true so runtime
    // ECEF_CMD_SET_SETTINGS(javascript: true) via CDP
    // Emulation.setScriptExecutionDisabled(false) can always re-enable JS.
    // When created with javascript=false, load about:blank first and navigate
    // to initialUrl after Emulation.setScriptExecutionDisabled(true) applies.
    browserSettings.javascript = STATE_ENABLED;
    std::string url = initialUrl.empty() ? "about:blank" : initialUrl;
    lastMainFrameNavUrl_ = initialUrl;
    if (!jsEnabled_ && !initialUrl.empty()) {
        pendingUrl_ = initialUrl;
        url = "about:blank";
    }

    CefRefPtr<CefDictionaryValue> extra = CefDictionaryValue::Create();
    extra->SetString("bridge_token", bridgeToken_);

    if (host_->isWayland()) {
        toplevel_ = true;
        pairToken_ = "ecef-" + std::to_string(id_);
        CefRefPtr<WaylandBrowserViewDelegate> bvDel = new WaylandBrowserViewDelegate(this);
        browserView_ = CefBrowserView::CreateBrowserView(
            this, url, browserSettings, extra, nullptr, bvDel);
        if (!browserView_) {
            std::fprintf(stderr, "ecef-host: CreateBrowserView failed for view=%u\n", id_);
            return false;
        }
        CefRefPtr<WaylandWindowDelegate> winDel =
            new WaylandWindowDelegate(this, browserView_, w_, h_);
        cefWindow_ = CefWindow::CreateTopLevelWindow(winDel);
        return cefWindow_ != nullptr;
    }

    const bool hadContainer = (containerXid_ != None);
    if (host_->x11() && !hadContainer) {
        if (!toplevel_ && placement.hasGeom) {
            x_ = placement.x;
            y_ = placement.y;
            w_ = std::max(1, placement.w);
            h_ = std::max(1, placement.h);
        }
        containerXid_ = host_->x11()->createContainer(toplevel_, w_, h_);
        if (containerXid_ == None) {
            return false;
        }
        if (!toplevel_ && placement.parent != None) {
            parentXid_ = placement.parent;
            outerXid_ = (placement.outer != None) ? placement.outer : placement.parent;
            host_->x11()->reparentTo(containerXid_, parentXid_, x_, y_);
            host_->x11()->watchFrameProperties(outerXid_);
            wmIconic_ = host_->x11()->readFrameHiddenProp(outerXid_, host_->x11()->wmStateAtom());
            netHidden_ = host_->x11()->readFrameHiddenProp(outerXid_, host_->x11()->netWmStateAtom());
            if (placement.visible) {
                lispVisible_ = true;
                if (host_->hasVisibleSibling(this, parentXid_)) {
                    awaitingFirstPaint_ = true;
                    const uint32_t tok = ++paintWaitToken_;
                    host_->x11()->lowerWindow(containerXid_);
                    host_->x11()->mapWindow(containerXid_);
                    host_->x11()->lowerWindow(containerXid_);
                    CefRefPtr<View> self(this);
                    postUiDelayedTask(120, [self, tok]() {
                        if (self) self->finishFirstPaintWait(tok);
                    });
                } else {
                    host_->x11()->mapWindow(containerXid_);
                    host_->x11()->raiseWindow(containerXid_);
                }
                visible_ = (!wmIconic_ && !netHidden_);
                hasEffectiveVisible_ = true;
            }
        }
        host_->x11()->sync();
    }

    CefWindowInfo windowInfo;
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    if (containerXid_ != None) {
        double dipScale = 1.0;
        if (CefRefPtr<CefDisplay> disp = CefDisplay::GetPrimaryDisplay()) {
            float d = disp->GetDeviceScaleFactor();
            if (d > 0.05f) dipScale = static_cast<double>(d);
        }
        int dipW = std::max(1, static_cast<int>(std::lround(static_cast<double>(w_) / dipScale)));
        int dipH = std::max(1, static_cast<int>(std::lround(static_cast<double>(h_) / dipScale)));
        windowInfo.SetAsChild(containerXid_, CefRect(0, 0, dipW, dipH));
    }

    bool ok = CefBrowserHost::CreateBrowser(windowInfo, this, url, browserSettings,
                                            extra, nullptr);
    if (!ok) {
        std::fprintf(stderr, "ecef-host: CreateBrowser failed for view=%u\n", id_);
        return false;
    }
    browserCreating_ = true;

    // Report our container XID immediately as an exact JSON integer so Emacs can reparent & resize it.
    if (!hadContainer && containerXid_ != None) {
        std::string payload = "{\"xid\":" + std::to_string(static_cast<unsigned long>(containerXid_)) + "}";
        if (host_->ipc()) {
            host_->ipc()->sendRaw(ECEF_EVT_XWINDOW, id_, 0, payload, ECEF_FLAG_ESSENTIAL);
        }
        if (toplevel_ && host_->x11()) {
            // EXWM manages top-level windows upon MapRequest; map immediately.
            visible_ = true;
            host_->x11()->mapWindow(containerXid_);
        }
    }
    return true;
}

void View::onWaylandWindowCreated(CefRefPtr<CefWindow> window)
{
    if (!alive()) {
        if (window) window->Close();
        return;
    }
    cefWindow_ = window;
    window->SetTitle(pairToken_);
    window->Show();
    visible_ = true;
    auto d = CefDictionaryValue::Create();
    d->SetInt("xid", 0);
    d->SetString("token", pairToken_);
    if (host_->ipc()) {
        host_->ipc()->sendDict(ECEF_EVT_XWINDOW, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    }
}

void View::onWaylandWindowDestroyed()
{
    cefWindow_ = nullptr;
    browserView_ = nullptr;
}

void View::refocusWaylandWebContentsIfNeeded()
{
    // WHY: Hiding a Wayland CefBrowserView (SetVisible(false)) calls
    // RenderWidgetHostViewAura::HideImpl() -> Blur(), setting Blink's
    // document.hasFocus() to false, while views::FocusManager can retain
    // focused_view_ == web_view (especially when CanDeactivate suppressed
    // widget deactivation during a permission prompt).  Once shown again,
    // CefBrowserViewImpl::RequestFocusSync() -> web_view()->RequestFocus()
    // early-returns on HasFocus() == true without calling WebView::OnFocus()
    // -> web_contents_->Focus(), leaving Blink permanently blurred (breaking
    // Pointer Lock with WrongDocumentError and focus-gated APIs).  CDP
    // Page.bringToFront calls web_contents->Activate() + Focus() directly,
    // re-establishing RenderWidgetHostViewAura and Blink focus once after a
    // Wayland hide/show cycle.
    if (!waylandNeedsWebContentsRefocus_ || !visible_ || !focused_ ||
        !host_ || !host_->isWayland() || !browser_ || destroying_ || closed_) {
        return;
    }
    waylandNeedsWebContentsRefocus_ = false;
    sendDevTools("Page.bringToFront", nullptr, nullptr, false);
}

void View::onWaylandActivationChanged(bool active)
{
    if (destroying_) return;
    if (active) {
        ++blurToken_;
        pendingBlur_ = false;
        pendingHideAfterBlur_ = false;
        pendingHideForceBrowserView_ = false;
        focused_ = true;
        if (browserView_) {
            browserView_->RequestFocus();
        }
        if (browser_) {
            browser_->GetHost()->SetFocus(true);
        }
        refocusWaylandWebContentsIfNeeded();
    } else if (!pendingBlur_ && !isHoldingFocusForPermission()) {
        setFocus(false, false);
    }
}

void View::onWaylandScaleMayHaveChanged()
{
    if (destroying_) return;
    applyZoom();
}

bool View::onWaylandCanClose()
{
    if (!alive()) return true;
    if (host_->ipc()) {
        host_->ipc()->sendRaw(ECEF_EVT_CLOSE_REQUESTED, id_, 0, "{}", ECEF_FLAG_ESSENTIAL);
    }
    return false;
}

bool View::preparePopup()
{
    if (!alive()) return false;
    if (host_->isWayland()) {
        toplevel_ = true;
        pairToken_ = "ecef-" + std::to_string(id_);
        return true;
    }
    if (host_->x11()) {
        containerXid_ = host_->x11()->createContainer(toplevel_, w_, h_);
        if (containerXid_ == None) return false;
        host_->x11()->sync();
    }
    return true;
}

void View::reportPopupWindow()
{
    if (!alive() || host_->isWayland() || containerXid_ == None || !host_->x11()) return;
    std::string payload = "{\"xid\":" + std::to_string(static_cast<unsigned long>(containerXid_)) + "}";
    if (host_->ipc()) {
        host_->ipc()->sendRaw(ECEF_EVT_XWINDOW, id_, 0, payload, ECEF_FLAG_ESSENTIAL);
    }
    if (toplevel_) {
        visible_ = true;
        host_->x11()->mapWindow(containerXid_);
        host_->x11()->sync();
    }
}

void View::destroy()
{
    if (destroying_) return;
    destroying_ = true;
    ++titleThrottleToken_;
    hasPendingWinTitle_ = false;
    titleThrottleActive_ = false;
    ++blurToken_;
    pendingBlur_ = false;
    pendingHideAfterBlur_ = false;
    cancelFirstPaintWait();
    deferredHide_ = false;
    ++xsettingsToken_;
    ++escapeCheckToken_;
    escapeCheckInFlight_ = false;
    devToolsReg_ = nullptr;
    devToolsCbs_.clear();
    releasePointerLock();
    rejectAllPending();
    if (!toplevel_ && containerXid_ != None && host_ && host_->x11()) {
        host_->x11()->parkContainer(containerXid_);
    }
    if (browser_) {
        browser_->GetHost()->CloseBrowser(true);
    } else if (!browserCreating_) {
        closed_ = true;
        if (cefWindow_) {
            CefRefPtr<CefWindow> w = cefWindow_;
            cefWindow_ = nullptr;
            w->Close();
        }
        if (containerXid_ != None && host_ && host_->x11()) {
            host_->x11()->destroyContainer(containerXid_);
            containerXid_ = None;
        }
        Host *h = host_;
        host_ = nullptr;
        if (h) {
            h->onViewClosed(id_, this);
        }
    }
}

void View::setBrowserChildXid(Window win)
{
    browserChildXid_ = win;
    if (host_ && win != None) {
        host_->forgetNonBrowserWindow(win);
    }
}

void View::reparent(Window parentXid, Window outerXid, uint32_t serial)
{
    auto sendAck = [this, serial]() {
        if (serial != 0 && host_ && host_->ipc()) {
            auto d = CefDictionaryValue::Create();
            d->SetDouble("xid", static_cast<double>(containerXid_));
            host_->ipc()->sendDict(ECEF_EVT_XWINDOW, id_, serial, d, ECEF_FLAG_ESSENTIAL);
        }
    };
    if (!alive() || toplevel_ || containerXid_ == None || !host_->x11()) {
        sendAck();
        return;
    }
    parentXid_ = parentXid;
    outerXid_ = outerXid ? outerXid : parentXid;

    if (parentXid_ == None) {
        releasePointerLock();
        cancelFirstPaintWait();
        deferredHide_ = false;
        wmIconic_ = false;
        netHidden_ = false;
        visible_ = false;
        hasEffectiveVisible_ = true;
        if (browserXid_ != None) {
            host_->x11()->clearWindowHiddenStateCache(browserXid_);
            host_->x11()->unmapWindow(browserXid_);
        }
        if (browserChildXid_ != None) {
            host_->x11()->clearWindowHiddenStateCache(browserChildXid_);
        }
        host_->x11()->parkContainer(containerXid_);
        scheduleFreezeIfHidden();
    } else {
        host_->x11()->reparentTo(containerXid_, parentXid_, x_, y_);
        if (outerXid_ != None) {
            host_->x11()->watchFrameProperties(outerXid_);
            wmIconic_ = host_->x11()->readFrameHiddenProp(outerXid_, host_->x11()->wmStateAtom());
            netHidden_ = host_->x11()->readFrameHiddenProp(outerXid_, host_->x11()->netWmStateAtom());
        }
        if (lispVisible_) {
            host_->x11()->mapWindow(containerXid_);
            if (browserXid_ != None) {
                host_->x11()->mapWindow(browserXid_);
            }
        }
        hasEffectiveVisible_ = false;
        applyEffectiveVisibility();
        if (serial != 0) {
            host_->x11()->sync();
        }
    }
    sendAck();
}

void View::resize(int x, int y, int w, int h)
{
    if (destroying_) return;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    x_ = x;
    y_ = y;
    w_ = w;
    h_ = h;
    if (host_->isWayland()) {
        return;
    }
    if (containerXid_ != None && host_->x11()) {
        if (!toplevel_) {
            host_->x11()->moveResize(containerXid_, x_, y_, w_, h_);
        }
        syncBrowserGeometry();
    }
}

void View::syncBrowserGeometry()
{
    if (browserXid_ != None && host_->x11()) {
        host_->x11()->moveResize(browserXid_, 0, 0, w_, h_);
    }
    if (browser_) {
        browser_->GetHost()->NotifyMoveOrResizeStarted();
        browser_->GetHost()->WasResized();
    }
}

void View::cancelFirstPaintWait()
{
    awaitingFirstPaint_ = false;
    ++paintWaitToken_;
}

void View::finishFirstPaintWait(uint32_t token)
{
    if (!awaitingFirstPaint_ || token != paintWaitToken_) return;
    awaitingFirstPaint_ = false;
    if (destroying_ || !host_) return;
    if (!host_->isWayland() && host_->x11() && containerXid_ != None && lispVisible_) {
        host_->x11()->raiseWindow(containerXid_);
        if (parentXid_ != None) {
            host_->flushDeferredHides(parentXid_, this);
        }
        host_->x11()->flush();
    }
}

void View::hideX11ContainerNow()
{
    if (destroying_) return;
    deferredHide_ = false;
    if (!lispVisible_ && containerXid_ != None && host_ && host_->x11()) {
        host_->x11()->unmapWindow(containerXid_);
    }
    applyEffectiveVisibility();
}

void View::finishDeferredHide()
{
    if (!deferredHide_) return;
    deferredHide_ = false;
    if (destroying_ || lispVisible_) return;
    hideX11ContainerNow();
}

void View::setHoldFocus(bool hold)
{
    if (destroying_ || closed_) return;
    if (hold) {
        holdFocus_ = true;
        const uint64_t tok = ++holdFocusToken_;
        // WHY: Safety timeout guarantees a focus hold (e.g. during transient
        // hint keymaps on EWM) can never stick forever if Emacs exits the
        // session abnormally without sending hold_focus=false.
        CefRefPtr<View> self(this);
        postUiDelayedTask(15000, [self, tok]() {
            if (!self->destroying_ && !self->closed_ &&
                self->holdFocus_ && self->holdFocusToken_ == tok) {
                self->setHoldFocus(false);
            }
        });
        return;
    }
    const bool wasHeld = holdFocus_;
    holdFocus_ = false;
    ++holdFocusToken_;
    if (wasHeld && !isHoldingFocusForPermission() && !focused_ && browser_) {
        browser_->GetHost()->SetFocus(false);
    }
}

void View::setVisible(bool visible)
{
    if (destroying_) return;
    lispVisible_ = visible;
    const bool wasHolding = isHoldingFocusForPermission();
    if (!visible) {
        holdFocus_ = false;
        ++holdFocusToken_;
    }
    if (host_->isWayland()) {
        visible_ = visible;
        if (!visible && wasHolding && browser_) {
            browser_->GetHost()->SetFocus(false);
        }
        if (!visible && pendingBlur_) {
            pendingHideAfterBlur_ = true;
            pendingHideForceBrowserView_ = pendingHideForceBrowserView_ || wasHolding;
            return;
        }
        pendingHideAfterBlur_ = false;
        pendingHideForceBrowserView_ = false;
        // On Wayland/EWM (xdg_wm_base >= 6), keep CefWindow (the xdg_toplevel
        // surface) AND its child CefBrowserView visible so Views never repaints
        // the empty CefWindow background (#f6f5f4) over the surface's last
        // committed wl_buffer when hidden (which would flash blank on tab
        // switch-back).  The compositor sends xdg_toplevel::State::Suspended
        // when the surface leaves the layout; with WaylandWindowOcclusion
        // enabled, Chromium maps that to PlatformWindowOcclusionState::kOccluded
        // (updating visibilityState, stopping rAF, and allowing
        // MemoryPurgeInBackground) while keeping the last rendered page frame
        // intact.  Two cases still hide CefBrowserView:
        //   1. Legacy Wayland compositors (xdg_wm_base < 6) that cannot send
        //      Suspended, so hidden views still throttle.
        //   2. Hiding while a permission/hint focus hold was active (wasHolding):
        //      CanDeactivate() suppressed the earlier compositor deactivation,
        //      and Wayland has no client-initiated Deactivate(), so hiding
        //      CefBrowserView is needed for RenderWidgetHostViewAura to fire
        //      window.blur cleanly.
        const bool useSuspended = host_->supportsWaylandSuspended();
        if (visible) {
            if (waylandBrowserViewHidden_) {
                waylandBrowserViewHidden_ = false;
                if (browserView_) {
                    browserView_->SetVisible(true);
                }
                if (cefWindow_) {
                    cefWindow_->Layout();
                }
                if (browser_) {
                    browser_->GetHost()->WasResized();
                }
            }
            resumeFromFreeze();
            refocusWaylandWebContentsIfNeeded();
        } else {
            if (!useSuspended || wasHolding) {
                if (browserView_) {
                    browserView_->SetVisible(false);
                }
                waylandBrowserViewHidden_ = true;
                waylandNeedsWebContentsRefocus_ = true;
            }
            scheduleFreezeIfHidden();
        }
        return;
    }
    if (containerXid_ != None && host_->x11()) {
        if (visible && (toplevel_ || parentXid_ != None)) {
            pendingHideAfterBlur_ = false;
            deferredHide_ = false;
            if (awaitingFirstPaint_) {
                return;
            }
            // Anti-flicker sibling swap (tests/flicker.el): map the incoming view
            // behind the currently visible sibling and raise/hide only after it
            // paints (bounded by a 120 ms fallback).  Fresh views wait for
            // OnLoadEnd (avoiding DevTools attachment overhead); already-loaded
            // views wait for 2x requestAnimationFrame via CDP Runtime.evaluate.
            const bool waitSibling = !toplevel_ && parentXid_ != None && !visible_ &&
                                     host_->hasVisibleSibling(this, parentXid_);
            if (waitSibling) {
                awaitingFirstPaint_ = true;
                const uint32_t tok = ++paintWaitToken_;
                host_->x11()->lowerWindow(containerXid_);
                host_->x11()->mapWindow(containerXid_);
                if (browserXid_ != None) {
                    host_->x11()->mapWindow(browserXid_);
                }
                host_->x11()->lowerWindow(containerXid_);
                syncBrowserGeometry();
                applyEffectiveVisibility();
                CefRefPtr<View> self(this);
                if (!hasLoadedOnce_) {
                    // Fresh view: OnLoadEnd will call finishFirstPaintWait() without
                    // attaching DevTools or paying CDP Runtime.evaluate overhead.
                    postUiDelayedTask(120, [self, tok]() {
                        if (self) self->finishFirstPaintWait(tok);
                    });
                    return;
                }
                auto p = CefDictionaryValue::Create();
                p->SetString("expression",
                             "new Promise(function(r){requestAnimationFrame(function(){"
                             "requestAnimationFrame(function(){r(1);});});})");
                p->SetBool("awaitPromise", true);
                p->SetBool("returnByValue", true);
                int sent = sendDevTools("Runtime.evaluate", p,
                                        [self, tok](bool, CefRefPtr<CefDictionaryValue>) {
                                            if (self) self->finishFirstPaintWait(tok);
                                        });
                if (sent <= 0) {
                    finishFirstPaintWait(tok);
                } else {
                    postUiDelayedTask(120, [self, tok]() {
                        if (self) self->finishFirstPaintWait(tok);
                    });
                }
                return;
            }
            cancelFirstPaintWait();
            host_->x11()->mapWindow(containerXid_);
            if (browserXid_ != None) {
                host_->x11()->mapWindow(browserXid_);
            }
            if (!toplevel_) {
                host_->x11()->raiseWindow(containerXid_);
                host_->x11()->flush();
            }
            syncBrowserGeometry();
            applyEffectiveVisibility();
            if (!toplevel_ && parentXid_ != None) {
                host_->flushDeferredHides(parentXid_, this);
            }
            return;
        } else if (!visible) {
            releasePointerLock();
            cancelFirstPaintWait();
            if (pendingBlur_) {
                pendingHideAfterBlur_ = true;
                return;
            }
            if (!toplevel_ && parentXid_ != None &&
                host_->hasSiblingAwaitingSwap(this, parentXid_)) {
                deferredHide_ = true;
                host_->x11()->raiseWindow(containerXid_);
                host_->x11()->flush();
                return;
            }
            hideX11ContainerNow();
            return;
        }
    }
    applyEffectiveVisibility();
}

void View::applyEffectiveVisibility()
{
    if (destroying_) return;
    bool eff = toplevel_ ? lispVisible_ : (lispVisible_ && parentXid_ != None && !wmIconic_ && !netHidden_);
    if (hasEffectiveVisible_ && eff == visible_) {
        return;
    }
    hasEffectiveVisible_ = true;
    visible_ = eff;
    if (!host_->isWayland() && host_->x11() && browserXid_ != None) {
        // Windowed Alloy views must never call OSR-only CefBrowserHost::WasHidden()
        // (triggers DCHECKs).  Updating _NET_WM_STATE_HIDDEN on the Aura child
        // X11Window drives Chromium's native X11Window::OnXWindowStateChanged ->
        // WebContents visibility (document.visibilityState + rAF throttling),
        // while mapping/unmapping browserXid_ hides the surface on frame iconify
        // (tests/hidden-resources.el, tests/framehidden.el).
        host_->x11()->setWindowHiddenState(browserXid_, !eff, browserChildXid_);
        if (eff) {
            host_->x11()->mapWindow(browserXid_);
        } else {
            host_->x11()->unmapWindow(browserXid_);
        }
    }
    if (eff) {
        resumeFromFreeze();
    } else {
        scheduleFreezeIfHidden();
    }
}

void View::onX11FrameProperty(Atom atom, bool deleted)
{
    if (destroying_ || toplevel_ || !host_->x11() || outerXid_ == None) return;
    if (atom == host_->x11()->wmStateAtom()) {
        bool next = deleted ? false : host_->x11()->readFrameHiddenProp(outerXid_, atom);
        if (next != wmIconic_) {
            wmIconic_ = next;
            applyEffectiveVisibility();
        }
    } else if (atom == host_->x11()->netWmStateAtom()) {
        bool next = deleted ? false : host_->x11()->readFrameHiddenProp(outerXid_, atom);
        if (next != netHidden_) {
            netHidden_ = next;
            applyEffectiveVisibility();
        }
    }
}

void View::scheduleDeferredUiPoll()
{
    if (deferredUiPollScheduled_ || deferredUiRequests_.empty() || destroying_) return;
    deferredUiPollScheduled_ = true;
    CefRefPtr<View> self(this);
    postUiDelayedTask(50, [self]() {
        if (self) self->flushDeferredUiRequests();
    });
}

void View::flushDeferredUiRequests()
{
    deferredUiPollScheduled_ = false;
    if (destroying_ || deferredUiRequests_.empty()) {
        deferredUiPollTicks_ = 0;
        return;
    }
    constexpr int kMaxDeferredUiPollTicks = 40;
    if (host_->x11() && host_->x11()->anyMouseButtonDown() &&
        deferredUiPollTicks_ < kMaxDeferredUiPollTicks) {
        ++deferredUiPollTicks_;
        scheduleDeferredUiPoll();
        return;
    }
    deferredUiPollTicks_ = 0;
    auto pending = std::move(deferredUiRequests_);
    deferredUiRequests_.clear();
    for (auto &req : pending) {
        host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, req.serial, req.dict, ECEF_FLAG_ESSENTIAL);
    }
}

void View::scheduleHeartbeat()
{
    if (destroying_ || closed_ || hbRunning_ || !visible_ || frozen_ || rendererPid_ <= 0) return;
    hbRunning_ = true;
    CefRefPtr<View> self(this);
    postUiDelayedTask(hbIntervalMs_, [self]() {
        if (self) self->onHeartbeatTick();
    });
}

void View::onHeartbeatTick()
{
    hbRunning_ = false;
    if (destroying_ || closed_ || !browser_ || !browser_->GetMainFrame()) return;
    if (!visible_ || frozen_) {
        hbPending_ = false;
        hbMisses_ = 0;
        return;
    }

    if (hbPending_) {
        hbMisses_++;
        if (hbMisses_ >= hbMissMax_) {
            pid_t target = findEcefRendererHostPid(getpid(), rendererPid_, rendererPidNs_);
            if (target > 1) {
                unresponsiveKilled_ = true;
                hbPending_ = false;
                hbMisses_ = 0;
                kill(target, SIGKILL);
                return;
            }
            hbPending_ = false;
            hbMisses_ = 0;
        }
    }

    if (rendererPid_ > 0) {
        hbPending_ = true;
        ++hbToken_;
        CefRefPtr<CefProcessMessage> ping = CefProcessMessage::Create("ecef_ping");
        ping->GetArgumentList()->SetInt(0, hbToken_);
        browser_->GetMainFrame()->SendProcessMessage(PID_RENDERER, ping);
        scheduleHeartbeat();
    }
}

void View::finishPendingBlur(uint32_t token)
{
    if (!pendingBlur_ || token != blurToken_) return;
    pendingBlur_ = false;
    if (host_ && host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u finishPendingBlur tok=%u focused=%d destroying=%d\n",
                     id_, token, focused_ ? 1 : 0, destroying_ ? 1 : 0);
    }
    if (destroying_) {
        pendingHideAfterBlur_ = false;
        return;
    }
    if (!focused_) {
        if (browser_ && !isHoldingFocusForPermission()) {
            browser_->GetHost()->SetFocus(false);
            if (host_ && !host_->isWayland()) {
                notifyGtkImFocusOut(id_);
            }
        }
        if (blurReturnFocus_ && x11Focused_ && !toplevel_ && host_ && host_->x11() && parentXid_ != None) {
            host_->x11()->setInputFocus(parentXid_);
            x11Focused_ = false;
        }
    }
    if (pendingHideAfterBlur_) {
        pendingHideAfterBlur_ = false;
        const bool forceBrowserView = pendingHideForceBrowserView_;
        pendingHideForceBrowserView_ = false;
        if (host_ && host_->isWayland()) {
            if (!visible_) {
                if (!host_->supportsWaylandSuspended() || forceBrowserView) {
                    if (browserView_) browserView_->SetVisible(false);
                    waylandBrowserViewHidden_ = true;
                    waylandNeedsWebContentsRefocus_ = true;
                }
                scheduleFreezeIfHidden();
            }
        } else {
            if (!lispVisible_ && !toplevel_ && parentXid_ != None && host_ && host_->x11() &&
                host_->hasSiblingAwaitingSwap(this, parentXid_)) {
                deferredHide_ = true;
                host_->x11()->raiseWindow(containerXid_);
                host_->x11()->flush();
            } else {
                hideX11ContainerNow();
            }
        }
    }
}

void View::setFocus(bool focused, bool returnFocus, uint32_t serial)
{
    if (destroying_) return;
    if (host_ && host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u setFocus(%d, ret=%d, ser=%u) was=%d pl=%d\n",
                     id_, focused ? 1 : 0, returnFocus ? 1 : 0, serial,
                     focused_ ? 1 : 0, pointerLocked_ ? 1 : 0);
    }
    if (serial > 0) {
        focusSerial_ = serial;
    }
    const bool wasFocused = focused_;
    if (focused) {
        ++blurToken_;
        pendingBlur_ = false;
        pendingHideAfterBlur_ = false;
        forwardingKeys_ = false;
        if (!toplevel_) {
            host_->unfocusOtherViews(this);
        }
        focused_ = true;
        if (!wasFocused || !x11Focused_ || serial > 0) {
            settingFocus_ = true;
            if (host_->isWayland()) {
                if (cefWindow_) cefWindow_->Activate();
                if (browserView_) browserView_->RequestFocus();
            }
            if (host_->x11() && browserXid_ != None && visible_) {
                // Transfer X11 input focus BEFORE CefBrowserHost::SetFocus(true) so
                // Emacs's XIM FocusOut reaches fcitx5/IBus before Chromium's D-Bus
                // FocusIn; otherwise Emacs's delayed FocusOut clobbers the active IC.
                lastFocusSeq_ = focusBrowserWindow(true);
                x11Focused_ = true;
            }
            if (browser_) {
                if (host_->isWayland() && !wasFocused) {
                    // On headless/unactivated Wayland (e.g. compositor without
                    // seat focus yet), an async Input.imeSetComposition + SetFocus
                    // ensures Chromium's RenderWidgetHost forwards active focus to Blink.
                    auto p = CefDictionaryValue::Create();
                    p->SetString("text", "");
                    p->SetInt("selectionStart", 0);
                    p->SetInt("selectionEnd", 0);
                    CefRefPtr<View> self(this);
                    const uint32_t tok = blurToken_;
                    sendDevTools("Input.imeSetComposition", p, [self, tok](bool, CefRefPtr<CefDictionaryValue>) {
                        if (!self || self->destroying_ || self->closed_ || !self->focused_ ||
                            self->blurToken_ != tok || !self->browser_) {
                            return;
                        }
                        self->browser_->GetHost()->SetFocus(true);
                    });
                }
                browser_->GetHost()->SetFocus(true);
                if (!host_->isWayland() && x11Focused_) {
                    notifyGtkImFocusIn(id_);
                }
            }
            settingFocus_ = false;
        }
        refocusWaylandWebContentsIfNeeded();
    } else {
        focused_ = false;
        if (!isHoldingFocusForPermission()) {
            releasePointerLock();
        }
        escapeCheckInFlight_ = false;
        ++escapeCheckToken_;
        pendingEscape_ = false;
        sawEscapeRelease_ = false;
        suppressNextEscapeRelease_ = false;
        if (pendingBlur_) {
            if (!returnFocus) {
                blurReturnFocus_ = false;
            }
            return;
        }
        // WHY: Only run the async CDP Input.imeSetComposition + 40 ms blur
        // barrier when Wayland (text-input-v3) or a non-empty X11 GtkIMContext
        // preedit actually needs clearing before Blink's FocusController blur;
        // when X11 preedit is empty (>99% of blurs), blurring synchronously
        // avoids 18-40 ms busy-renderer stalls and avoids attaching DevTools.
        const bool needImeClear =
            wasFocused && browser_ && !closed_ &&
            (host_->isWayland() || hasActiveGtkImPreedit(id_));
        if (needImeClear) {
            // Clear Blink's composition text BEFORE SetFocus(false) so Blink's
            // FocusController blur does not auto-commit preedit, and defer
            // unmap/XSetInputFocus until SetFocus(false) detaches
            // InputMethodAuraLinux.  The 40 ms cap bounds the CDP round-trip so
            // blur never stalls if the renderer is busy; drop if Blink stops
            // committing preedit on blur (tests/ime*.el, docs/DECISIONS.md).
            const uint32_t tok = ++blurToken_;
            pendingBlur_ = true;
            blurReturnFocus_ = returnFocus;
            if (host_->debug()) {
                std::fprintf(stderr, "ecef-host: view %u setFocus(false) sending Input.imeSetComposition tok=%u\n",
                             id_, tok);
            }
            auto p = CefDictionaryValue::Create();
            p->SetString("text", "");
            p->SetInt("selectionStart", 0);
            p->SetInt("selectionEnd", 0);
            CefRefPtr<View> self(this);
            int sent = sendDevTools("Input.imeSetComposition", p,
                                    [self, tok](bool, CefRefPtr<CefDictionaryValue>) {
                                        if (self) self->finishPendingBlur(tok);
                                    });
            if (sent <= 0) {
                finishPendingBlur(tok);
            } else {
                postUiDelayedTask(40, [self, tok]() {
                    if (self) self->finishPendingBlur(tok);
                });
            }
        } else {
            ++blurToken_;
            pendingBlur_ = false;
            pendingHideAfterBlur_ = false;
            if (browser_ && !isHoldingFocusForPermission()) {
                browser_->GetHost()->SetFocus(false);
                if (host_ && !host_->isWayland()) {
                    notifyGtkImFocusOut(id_);
                }
            }
            if (returnFocus && x11Focused_ && !toplevel_ && host_->x11() && parentXid_ != None) {
                host_->x11()->setInputFocus(parentXid_);
                x11Focused_ = false;
            }
        }
    }
}

void View::loadUrl(const std::string &url)
{
    if (destroying_) return;
    lastMainFrameNavUrl_ = url;
    if (!browser_ || !browser_->GetMainFrame()) {
        pendingUrl_ = url;
        return;
    }
    pendingUrl_.clear();
    applyUserAgentOverride(url);
    browser_->GetMainFrame()->LoadURL(url);
}

void View::navigate(const std::string &action)
{
    if (destroying_ || !browser_) return;
    if (action == "back") {
        if (browser_->CanGoBack()) browser_->GoBack();
    } else if (action == "forward") {
        if (browser_->CanGoForward()) browser_->GoForward();
    } else if (action == "reload" || action == "reload_bypass_cache") {
        if (jsSettingInFlight_) {
            pendingReloadAfterJs_ = action;
            return;
        }
        if (action == "reload") {
            browser_->Reload();
        } else {
            browser_->ReloadIgnoreCache();
        }
    } else if (action == "stop") {
        browser_->StopLoad();
    }
}

void View::toggleDevTools(const std::string &action, int x, int y)
{
    if (destroying_ || !browser_ || !browser_->GetHost()) return;
    CefRefPtr<CefBrowserHost> host = browser_->GetHost();
    const bool hasDt = host->HasDevTools();
    if (action == "close" || (action == "toggle" && hasDt)) {
        if (hasDt) host->CloseDevTools();
        return;
    }
    if (hasDt && action == "open") return;
    CefPoint inspectAt(x, y);
    if (!host_ || host_->isWayland()) {
        CefWindowInfo windowInfo;
        // WHY: CEF requires Chrome runtime style for DevTools popups
        // (browser_view_impl.cc CHECKs against Alloy style).  Pair a new View
        // with disposition "devtools" so EWM manages DevTools as an Emacs
        // *ecef-devtools* buffer via a Chrome-style WaylandWindowDelegate.
        windowInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
        CefRefPtr<View> dtView = (!hasDt && host_)
            ? host_->createPopupView(id_, "devtools://devtools/bundled/inspector.html", "devtools")
            : nullptr;
        if (dtView) {
            dtView->markBrowserCreating();
            pendingDevToolsView_ = dtView;
        }
        host->ShowDevTools(windowInfo, dtView, CefBrowserSettings{}, inspectAt);
        return;
    }
    CefRefPtr<View> dtView = host_->createPopupView(
        id_, "devtools://devtools/bundled/inspector.html", "devtools");
    if (!dtView || dtView->containerXid() == None) {
        CefWindowInfo windowInfo;
        // WHY: DevTools popups only support Chrome runtime style in CEF.
        windowInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
        host->ShowDevTools(windowInfo, nullptr, CefBrowserSettings{}, inspectAt);
        return;
    }
    dtView->markBrowserCreating();
    CefWindowInfo windowInfo;
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
    double dipScale = 1.0;
    if (CefRefPtr<CefDisplay> disp = CefDisplay::GetPrimaryDisplay()) {
        float d = disp->GetDeviceScaleFactor();
        if (d > 0.05f) dipScale = static_cast<double>(d);
    }
    const int dipW = std::max(1, static_cast<int>(std::lround(800.0 / dipScale)));
    const int dipH = std::max(1, static_cast<int>(std::lround(600.0 / dipScale)));
    windowInfo.SetAsChild(dtView->containerXid(), CefRect(0, 0, dipW, dipH));
    host->ShowDevTools(windowInfo, dtView, CefBrowserSettings{}, inspectAt);
}

double View::effectiveZoom() const
{
    double nativeDpr = 1.0;
    CefRefPtr<CefDisplay> disp = cefWindow_ ? cefWindow_->GetDisplay() : nullptr;
    if (!disp) disp = CefDisplay::GetPrimaryDisplay();
    if (disp) {
        float d = disp->GetDeviceScaleFactor();
        if (d > 0.05f) nativeDpr = static_cast<double>(d);
    }
    double targetScale = scale_;
    if (host_ && host_->x11()) {
        const auto &xs = host_->x11()->xsettings();
        if (xs.gdkScale > 0 && xs.xftDpiScale > 0.05) {
            const char *gdkScaleEnv = std::getenv("GDK_SCALE");
            const bool gdkPinnedOne = (gdkScaleEnv && std::strcmp(gdkScaleEnv, "1") == 0);
            const double expectedNative = (xs.hasUnscaledDpi || gdkPinnedOne)
                ? xs.xftDpiScale
                : static_cast<double>(xs.gdkScale) * xs.xftDpiScale;
            if (nativeDpr <= 1.05 && expectedNative > 1.05) {
                nativeDpr = expectedNative;
            }
            if (targetScale <= 0.0) {
                targetScale = xs.xftDpiScale;
            }
        }
    }
    double effective = zoom_;
    if (targetScale > 0.0 && nativeDpr > 0.05) {
        effective = zoom_ * (targetScale / nativeDpr);
    }
    if (effective < 0.05) effective = 0.05;
    return effective;
}

void View::applyZoom(bool force)
{
    if (destroying_ || !browser_) return;
    double level = std::log(effectiveZoom()) / std::log(1.2);
    if (!force && hasLastZoomLevel_ && std::abs(level - lastZoomLevel_) < 1e-6) return;
    lastZoomLevel_ = level;
    hasLastZoomLevel_ = true;
    browser_->GetHost()->SetZoomLevel(level);
}

void View::setZoom(double factor)
{
    if (destroying_) return;
    if (factor <= 0.05) factor = 0.05;
    zoom_ = factor;
    applyZoom();
}

void View::setScale(double scale)
{
    if (destroying_ || scale < 0.0) return;
    scale_ = scale;
    applyZoom();
}

void View::onXSettingsChanged()
{
    if (destroying_) return;
    applyZoom(true);
    const uint32_t tok = ++xsettingsToken_;
    CefRefPtr<View> self(this);
    postUiDelayedTask(60, [self, tok]() {
        if (self) self->onXSettingsRefreshTimeout(tok);
    });
}

void View::onXSettingsRefreshTimeout(uint32_t token)
{
    if (destroying_ || token != xsettingsToken_) return;
    applyZoom(true);
}

void View::findText(const std::string &query, bool backward, bool caseSensitive)
{
    if (destroying_ || !browser_) return;
    if (query.empty()) {
        browser_->GetHost()->StopFinding(true);
        auto d = CefDictionaryValue::Create();
        d->SetInt("matches", 0);
        d->SetInt("active", 0);
        host_->ipc()->sendDict(ECEF_EVT_FIND_RESULT, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    } else {
        // WHY: Always pass findNext=true so incremental typing stays anchored on
        // the first match instead of jumping/resetting activeMatchOrdinal=0.
        browser_->GetHost()->Find(query, !backward, caseSensitive, true);
    }
}

void View::execJs(uint32_t serial, const std::string &code, uint32_t world)
{
    if (destroying_) return;
    if (!browser_ || !browser_->GetMainFrame()) {
        pendingJs_.push_back(PendingJs{serial, code, world});
        return;
    }
    // World 0 uses the renderer CefProcessMessage fast path (zero DevTools
    // overhead, respects javascript=false and CSP sandbox); world 1 uses CDP
    // Page.createIsolatedWorld + Runtime.evaluate so internal scripts stay
    // immune to page CSP and page JS tampering (tests/js-world.el,
    // tests/csp-sandbox.el).
    if (world != 0) {
        evalIsolatedJs(serial, code);
        return;
    }
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create("ecef_exec_js");
    CefRefPtr<CefListValue> args = msg->GetArgumentList();
    args->SetInt(0, static_cast<int>(serial));
    args->SetString(1, code);
    args->SetInt(2, static_cast<int>(world));
    args->SetBool(3, jsEnabled_);
    browser_->GetMainFrame()->SendProcessMessage(PID_RENDERER, msg);
}

void View::ensureDevToolsObserver()
{
    if (devToolsReg_ || !browser_ || !browser_->GetHost()) return;
    CefRefPtr<ViewDevToolsObserver> obs = new ViewDevToolsObserver(this);
    devToolsReg_ = browser_->GetHost()->AddDevToolsMessageObserver(obs);
    if (devToolsReg_ && !jsEnabled_) {
        applyJavascriptEnabled();
    }
}

int View::sendDevTools(const std::string &method,
                       CefRefPtr<CefDictionaryValue> params,
                       std::function<void(bool, CefRefPtr<CefDictionaryValue>)> cb,
                       bool parseResult)
{
    if (destroying_ || !browser_ || !browser_->GetHost()) {
        if (cb) cb(false, nullptr);
        return 0;
    }
    ensureDevToolsObserver();
    int id = nextDevToolsId_++;
    if (id <= 0) {
        nextDevToolsId_ = 1;
        id = nextDevToolsId_++;
    }
    if (cb) {
        devToolsCbs_[id] = DevToolsCb{std::move(cb), parseResult};
    }
    int ret = browser_->GetHost()->ExecuteDevToolsMethod(id, method, params);
    if (ret <= 0) {
        auto it = devToolsCbs_.find(id);
        if (it != devToolsCbs_.end()) {
            auto fn = std::move(it->second.cb);
            devToolsCbs_.erase(it);
            if (fn) fn(false, nullptr);
        }
        return 0;
    }
    if (ret != id) {
        auto it = devToolsCbs_.find(id);
        if (it != devToolsCbs_.end()) {
            DevToolsCb entry = std::move(it->second);
            devToolsCbs_.erase(it);
            devToolsCbs_[ret] = std::move(entry);
        }
    }
    return ret;
}

void View::onDevToolsResult(int msgId, bool success, const void *result, size_t resultSize)
{
    auto it = devToolsCbs_.find(msgId);
    if (it == devToolsCbs_.end()) return;
    DevToolsCb entry = std::move(it->second);
    devToolsCbs_.erase(it);
    CefRefPtr<CefDictionaryValue> dict;
    // WHY: Fire-and-forget calls (e.g. serial == 0 evalIsolatedJs) only inspect
    // success to detect invalidated contexts; skipping JSON string copy and
    // CefParseJSON avoids TID_UI parsing overhead on every scroll keypress.
    if (entry.parseResult && result && resultSize > 0) {
        std::string json(static_cast<const char *>(result), resultSize);
        dict = Ipc::jsonToDict(json);
    }
    if (entry.cb) entry.cb(success, dict);
}

void View::onDevToolsDetached()
{
    isolatedCtxId_ = 0;
    isoWorldSeededCtxId_ = 0;
    creatingIsoWorld_ = false;
    appliedUserAgent_.clear();
    auto cbs = std::move(devToolsCbs_);
    devToolsCbs_.clear();
    for (auto &kv : cbs) {
        if (kv.second.cb) kv.second.cb(false, nullptr);
    }
}

void View::seedIsolatedUserScripts()
{
    if (destroying_ || isolatedCtxId_ <= 0 || isoWorldSeededCtxId_ == isolatedCtxId_) return;
    isoWorldSeededCtxId_ = isolatedCtxId_;
    for (const auto &sc : userScripts_) {
        if (sc.world == 0 || sc.source.empty()) continue;
        auto p = CefDictionaryValue::Create();
        p->SetString("expression", sc.source);
        p->SetInt("contextId", isolatedCtxId_);
        p->SetBool("returnByValue", false);
        p->SetBool("awaitPromise", false);
        sendDevTools("Runtime.evaluate", p, nullptr);
    }
}

void View::ensureIsolatedWorld()
{
    if (creatingIsoWorld_ || isolatedCtxId_ > 0 || !alive() || !browser_) return;
    creatingIsoWorld_ = true;
    CefRefPtr<View> self(this);
    sendDevTools("Page.getFrameTree", nullptr, [self](bool ok, CefRefPtr<CefDictionaryValue> res) {
        if (!self) return;
        if (!self->alive() || !ok || !res || !res->HasKey("frameTree")) {
            self->creatingIsoWorld_ = false;
            auto list = std::move(self->pendingIsoJs_);
            self->pendingIsoJs_.clear();
            if (self->alive() && self->host_->ipc()) {
                for (const auto &item : list) {
                    if (item.serial != 0) {
                        auto d = CefDictionaryValue::Create();
                        d->SetNull("value");
                        d->SetString("error", "isolated world unavailable");
                        self->host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, self->id_, item.serial, d, ECEF_FLAG_ESSENTIAL);
                    }
                }
            }
            return;
        }
        auto ft = res->GetDictionary("frameTree");
        std::string frameId;
        if (ft && ft->HasKey("frame")) {
            auto fr = ft->GetDictionary("frame");
            if (fr && fr->HasKey("id")) frameId = fr->GetString("id").ToString();
        }
        if (frameId.empty()) {
            self->creatingIsoWorld_ = false;
            auto list = std::move(self->pendingIsoJs_);
            self->pendingIsoJs_.clear();
            if (self->alive() && self->host_->ipc()) {
                for (const auto &item : list) {
                    if (item.serial != 0) {
                        auto d = CefDictionaryValue::Create();
                        d->SetNull("value");
                        d->SetString("error", "isolated world unavailable");
                        self->host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, self->id_, item.serial, d, ECEF_FLAG_ESSENTIAL);
                    }
                }
            }
            return;
        }
        auto p = CefDictionaryValue::Create();
        p->SetString("frameId", frameId);
        p->SetString("worldName", "ecef_internal");
        p->SetBool("grantUniversalAccess", true);
        self->sendDevTools("Page.createIsolatedWorld", p, [self](bool ok2, CefRefPtr<CefDictionaryValue> res2) {
            if (!self) return;
            self->creatingIsoWorld_ = false;
            if (!self->alive()) {
                self->pendingIsoJs_.clear();
                return;
            }
            if (ok2 && res2 && res2->HasKey("executionContextId")) {
                self->isolatedCtxId_ = res2->GetInt("executionContextId");
                self->seedIsolatedUserScripts();
            }
            auto list = std::move(self->pendingIsoJs_);
            self->pendingIsoJs_.clear();
            for (const auto &item : list) {
                if (self->isolatedCtxId_ > 0) {
                    self->evalIsolatedJs(item.serial, item.code, item.retried);
                } else if (item.serial != 0 && self->alive() && self->host_->ipc()) {
                    auto d = CefDictionaryValue::Create();
                    d->SetNull("value");
                    d->SetString("error", "failed to create isolated world");
                    self->host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, self->id_, item.serial, d, ECEF_FLAG_ESSENTIAL);
                }
            }
        });
    });
}

void View::evalIsolatedJs(uint32_t serial, const std::string &code, bool retried)
{
    if (!alive()) return;
    if (isolatedCtxId_ <= 0) {
        pendingIsoJs_.push_back(PendingJs{serial, code, 1, retried});
        ensureIsolatedWorld();
        return;
    }
    const bool fireAndForget = (serial == 0);
    auto p = CefDictionaryValue::Create();
    p->SetString("expression", code);
    p->SetInt("contextId", isolatedCtxId_);
    // WHY: When serial == 0 (scroll and other fire-and-forget actions), Emacs
    // discards the return value; disabling returnByValue and skipping JSON
    // parsing avoids renderer serialization and TID_UI JSON work per keypress.
    p->SetBool("returnByValue", !fireAndForget);
    p->SetBool("awaitPromise", false);
    CefRefPtr<View> self(this);
    sendDevTools("Runtime.evaluate", p, [self, serial, code, retried](bool ok, CefRefPtr<CefDictionaryValue> res) {
        if (!self || !self->alive() || !self->host_->ipc()) return;
        // If context was invalidated by navigation, recreate isolated world and retry once.
        if (!ok) {
            if (!retried) {
                self->isolatedCtxId_ = 0;
                self->isoWorldSeededCtxId_ = 0;
                self->pendingIsoJs_.push_back(PendingJs{serial, code, 1, true});
                self->ensureIsolatedWorld();
                return;
            }
            if (serial != 0) {
                auto d = CefDictionaryValue::Create();
                d->SetNull("value");
                d->SetString("error", "isolated JS evaluation failed");
                self->host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, self->id_, serial, d, ECEF_FLAG_ESSENTIAL);
            }
            return;
        }
        if (serial == 0) return;
        if (res && res->HasKey("exceptionDetails")) {
            auto ex = res->GetDictionary("exceptionDetails");
            std::string err = "JS exception";
            if (ex && ex->HasKey("text")) err = ex->GetString("text").ToString();
            auto d = CefDictionaryValue::Create();
            d->SetNull("value");
            d->SetString("error", err);
            self->host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, self->id_, serial, d, ECEF_FLAG_ESSENTIAL);
            return;
        }
        std::string valJson = "null";
        if (res && res->HasKey("result")) {
            auto r = res->GetDictionary("result");
            if (r && r->HasKey("value")) {
                CefRefPtr<CefValue> v = r->GetValue("value");
                if (v) {
                    std::string s = CefWriteJSON(v, JSON_WRITER_DEFAULT).ToString();
                    if (!s.empty()) valJson = std::move(s);
                }
            }
        }
        std::string payload = "{\"value\":" + valJson + ",\"error\":null}";
        self->host_->ipc()->sendRaw(ECEF_EVT_JS_RESULT, self->id_, serial, payload, ECEF_FLAG_ESSENTIAL);
    }, !fireAndForget);
}

void View::flushPendingJs()
{
    if (!browser_ || !browser_->GetMainFrame() || pendingJs_.empty()) return;
    auto list = std::move(pendingJs_);
    pendingJs_.clear();
    for (const auto &item : list) {
        execJs(item.serial, item.code, item.world);
    }
}

void View::click(double x, double y, int button)
{
    if (destroying_ || !browser_) return;
    // Suppress spurious insert-mode promotion for 250 ms after a host-synthesized
    // hint click: SendMouseClickEvent triggers Chromium OnSetFocus(FOCUS_SOURCE_SYSTEM)
    // and renderer __ecef_focus_click, which would otherwise enter insert mode on
    // non-input links.
    suppressClickFocusUntilUs_ = monotonicUs() + 250000LL;
    const double ez = effectiveZoom();
    CefMouseEvent ev;
    ev.x = static_cast<int>(std::lround(x * ez));
    ev.y = static_cast<int>(std::lround(y * ez));
    ev.modifiers = 0;
    CefBrowserHost::MouseButtonType btn = MBT_LEFT;
    if (button == 2) btn = MBT_MIDDLE;
    else if (button == 3) btn = MBT_RIGHT;
    // Position the pointer first so Chromium updates hover/hit-test state at
    // (ev.x, ev.y) before synthesizing the press/release pair (prevents missed
    // clicks right after navigation before any real pointer motion).
    browser_->GetHost()->SendMouseMoveEvent(ev, false);
    browser_->GetHost()->SendMouseClickEvent(ev, btn, false, 1);
    browser_->GetHost()->SendMouseClickEvent(ev, btn, true, 1);
}

void View::pointerMove(double x, double y)
{
    if (destroying_ || !browser_) return;
    const double ez = effectiveZoom();
    CefMouseEvent ev;
    ev.x = static_cast<int>(std::lround(x * ez));
    ev.y = static_cast<int>(std::lround(y * ez));
    ev.modifiers = 0;
    browser_->GetHost()->SendMouseMoveEvent(ev, false);
}

void View::wheel(double x, double y, double dx, double dy)
{
    if (destroying_ || !browser_) return;
    const double ez = effectiveZoom();
    CefMouseEvent ev;
    ev.x = static_cast<int>(std::lround(x * ez));
    ev.y = static_cast<int>(std::lround(y * ez));
    ev.modifiers = 0;
    browser_->GetHost()->SendMouseWheelEvent(
        ev, static_cast<int>(std::lround(dx)), static_cast<int>(std::lround(dy)));
}

void View::setAudioMuted(bool muted)
{
    audioMuted_ = muted;
    if (destroying_ || !browser_) return;
    browser_->GetHost()->SetAudioMuted(muted);
    auto d = CefDictionaryValue::Create();
    d->SetBool("audible", audible_);
    d->SetBool("muted", audioMuted_);
    host_->ipc()->sendCoalescedDict(ECEF_EVT_AUDIO_STATE, id_, d);
}

void View::setPlaybackRequiresGesture(bool required)
{
    playbackRequiresGesture_ = required ? 1 : 0;
    if (destroying_ || !browser_) return;
    browser_->GetHost()->SetPlaybackRequiresGesture(required);
}

void View::applyUserAgentOverride(const std::string &url)
{
    if (!alive() || !browser_ || !browser_->GetHost()) return;
    const bool viewHasUa = hasViewUa_.load(std::memory_order_acquire);
    const bool storeHasAny = uaStore_ && uaStore_->hasAnyUserAgent();
    std::string ua;
    if (viewHasUa || storeHasAny) {
        std::string urlHost = (uaStore_ && uaStore_->hasSiteUserAgents())
            ? extractLowerHost(url) : std::string();
        std::string viewUa;
        if (viewHasUa) {
            std::lock_guard<std::mutex> lk(viewUaMu_);
            viewUa = viewUserAgent_;
        }
        ua = uaStore_ ? uaStore_->resolveUserAgent(urlHost, viewUa) : viewUa;
    }
    if (ua == appliedUserAgent_) return;
    appliedUserAgent_ = ua;
    auto p = CefDictionaryValue::Create();
    p->SetString("userAgent", ua);
    sendDevTools("Emulation.setUserAgentOverride", p, nullptr);
}

void View::refreshUserAgent()
{
    if (destroying_) return;
    std::string url = pendingUrl_;
    if (url.empty() && browser_ && browser_->GetMainFrame()) {
        url = browser_->GetMainFrame()->GetURL().ToString();
    }
    applyUserAgentOverride(url);
}

void View::setUserAgent(const std::string &ua)
{
    {
        std::lock_guard<std::mutex> lk(viewUaMu_);
        viewUserAgent_ = ua;
        hasViewUa_.store(!viewUserAgent_.empty(), std::memory_order_release);
    }
    refreshUserAgent();
}

void View::applyJavascriptEnabled()
{
    if (!alive() || !browser_ || !browser_->GetHost()) return;
    auto p = CefDictionaryValue::Create();
    p->SetBool("value", !jsEnabled_);
    jsSettingInFlight_ = true;
    CefRefPtr<View> self(this);
    int sent = sendDevTools("Emulation.setScriptExecutionDisabled", p,
                            [self](bool, CefRefPtr<CefDictionaryValue>) {
                                if (!self || self->destroying_ || self->closed_) return;
                                self->jsSettingInFlight_ = false;
                                if (!self->pendingUrl_.empty()) {
                                    std::string u = std::move(self->pendingUrl_);
                                    self->pendingUrl_.clear();
                                    self->loadUrl(u);
                                }
                                if (!self->pendingReloadAfterJs_.empty()) {
                                    std::string act = std::move(self->pendingReloadAfterJs_);
                                    self->pendingReloadAfterJs_.clear();
                                    self->navigate(act);
                                }
                            });
    if (sent <= 0) {
        jsSettingInFlight_ = false;
    }
}

void View::setJavascriptEnabled(bool enabled)
{
    jsEnabled_ = enabled;
    // Apply per-view via CDP Emulation.setScriptExecutionDisabled (never mutate
    // the global CefRequestContext, which would affect every open view).
    applyJavascriptEnabled();
}

void View::onX11Configure(int w, int h)
{
    if (destroying_) return;
    if (toplevel_ && (w != w_ || h != h_) && w > 0 && h > 0) {
        w_ = w;
        h_ = h;
        syncBrowserGeometry();
    }
}

void View::onX11ButtonPress(unsigned int button)
{
    if (destroying_) return;
    if (button == 8) {
        navigate("back");
        return;
    }
    if (button == 9) {
        navigate("forward");
        return;
    }
    if (!focused_) {
        ++blurToken_;
        pendingBlur_ = false;
        pendingHideAfterBlur_ = false;
        forwardingKeys_ = false;
        if (!toplevel_) {
            host_->unfocusOtherViews(this);
        }
        focused_ = true;
        settingFocus_ = true;
        if (browser_) {
            browser_->GetHost()->SetFocus(true);
        }
        if (!host_->isWayland() && host_->x11() && browserXid_ != None && visible_) {
            lastFocusSeq_ = focusBrowserWindow(true);
            x11Focused_ = true;
        }
        settingFocus_ = false;
        auto d = CefDictionaryValue::Create();
        d->SetBool("focused", true);
        d->SetBool("clicked", true);
        host_->ipc()->sendDict(ECEF_EVT_FOCUS_CHANGED, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    }
}

void View::onX11FocusIn(int detail)
{
    if (destroying_) return;
    x11Focused_ = true;
    // In EXWM (toplevel_), exwm-input--update-focus sets X11 focus onto
    // containerXid_. When in insert mode (char-mode) or holding focus for a
    // permission prompt, forward X11 focus down into browserXid_ so Escape /
    // C-g / clipboard reach Chromium.
    if (toplevel_ && (focused_ || isHoldingFocusForPermission()) && !host_->isWayland() &&
        detail != NotifyPointer && detail != NotifyPointerRoot && detail != NotifyDetailNone &&
        host_->x11() && browserXid_ != None && visible_) {
        settingFocus_ = true;
        lastFocusSeq_ = focusBrowserWindow(false);
        settingFocus_ = false;
        if (browser_) {
            browser_->GetHost()->SetFocus(true);
        }
    }
}

bool View::shouldSuppressBrowserFocusOut(int mode, int detail) const
{
    if (destroying_ || !host_ || host_->isWayland()) return false;
    if (mode == NotifyGrab || mode == NotifyUngrab) return false;
    if (isHoldingFocusForPermission() && detail != NotifyPointer) return true;
    if (toplevel_ && focused_ &&
        (detail == NotifyAncestor || detail == NotifyVirtual)) {
        return true;
    }
    return !toplevel_ && focused_ && containerXid_ != None &&
           (detail == NotifyAncestor || detail == NotifyVirtual || detail == NotifyPointer) &&
           host_->x11() && host_->x11()->isPointerInside(containerXid_);
}

unsigned long View::focusBrowserWindow(bool syncAfter)
{
    if (!host_ || !host_->x11() || browserXid_ == None) return 0;
    // WHY: Pass cached browserChildXid_ directly with descend=false so
    // focus-in skips 1-4 synchronous XQueryTree round-trips; only descend
    // when browserChildXid_ is not yet known, and cache the resolved child.
    Window target = (browserChildXid_ != None) ? browserChildXid_ : browserXid_;
    Window resolved = None;
    const bool descend = (target == browserXid_);
    unsigned long seq = host_->x11()->setInputFocus(target, descend, descend ? &resolved : nullptr);
    if (descend && resolved != None && resolved != browserXid_) {
        setBrowserChildXid(resolved);
    }
    if (syncAfter) {
        host_->x11()->sync();
    }
    return seq;
}

void View::reassertBrowserFocus()
{
    if (destroying_ || host_->isWayland() || !host_->x11() ||
        browserXid_ == None || !visible_) {
        return;
    }
    settingFocus_ = true;
    lastFocusSeq_ = focusBrowserWindow(false);
    x11Focused_ = true;
    settingFocus_ = false;
    if (browser_) {
        browser_->GetHost()->SetFocus(true);
    }
}

bool View::handleBrowserX11KeyPress(unsigned int keycode, unsigned int x11State)
{
    if (destroying_ || toplevel_ || !host_ || host_->isWayland() || !host_->x11()) {
        return false;
    }
    const unsigned int fwdState = x11State & 0xE0FFu;
    if (!focused_ || forwardingKeys_) {
        // When NOT in insert mode (or while forwarding keys after a forward
        // key like C-x/M-x), forward KeyPress to the Emacs frame without
        // using XGrabKey (which would trigger NotifyGrab/NotifyUngrab FocusOut
        // and FocusIn on the Emacs frame on every keystroke).
        if (pointerLocked_) {
            releasePointerLock();
        }
        Window target = parentXid_ ? parentXid_ : outerXid_;
        if (target != None) {
            host_->x11()->sendKeyPress(target, keycode, fwdState);
        }
        return true;
    }
    int vk = 0;
    uint32_t cefMods = 0;
    bool isMod = false;
    const bool translated = host_->x11()->translateKeyEvent(
        keycode, x11State, &vk, &cefMods, &isMod);
    if (isMod) {
        return false;
    }
    if (!translated) {
        return false;
    }
    bool isUnfocus = false;
    std::string spec;
    if (!host_->keyMatcher().matchKey(vk, cefMods, &isUnfocus, &spec)) {
        return false;
    }
    // Keep unmodified Escape routed through Chromium/IME first so IME preedit
    // cancellation, pointer-lock release, and HTML5 modal/fullscreen Escape work.
    if (isUnfocus && vk == 0x1B && cefMods == 0) {
        return false;
    }
    if (host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u XCB pre-IME intercept vk=0x%x mods=0x%x unfocus=%d spec=%s\n",
                     id_, vk, cefMods, isUnfocus ? 1 : 0, spec.c_str());
    }
    if (!isUnfocus) {
        Window target = parentXid_ ? parentXid_ : outerXid_;
        if (target != None) {
            host_->x11()->sendKeyPress(target, keycode, fwdState);
        }
        forwardingKeys_ = true;
        auto d = CefDictionaryValue::Create();
        d->SetBool("unfocus", true);
        d->SetBool("forwarded", true);
        host_->ipc()->sendDict(ECEF_EVT_KEY, id_, 0, d,
                               ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL);
        setFocus(false, true);
        return true;
    }
    auto d = CefDictionaryValue::Create();
    d->SetBool("unfocus", true);
    d->SetString("spec", "");
    host_->ipc()->sendDict(ECEF_EVT_KEY, id_, 0, d,
                           ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL);
    setFocus(false, true);
    return true;
}

bool View::handleBrowserX11KeyRelease() const
{
    if (destroying_ || toplevel_ || !host_ || host_->isWayland()) {
        return false;
    }
    return !focused_ || forwardingKeys_;
}

void View::onX11FocusOut(int mode, int detail, unsigned long serial)
{
    if (destroying_) return;
    if (lastFocusSeq_ != 0 && serial < lastFocusSeq_) {
        // Stale FocusOut from before our most recent XSetInputFocus; ignore.
        return;
    }
    if (!toplevel_ && focused_ && containerXid_ != None && host_->x11() &&
        (detail == NotifyAncestor || detail == NotifyVirtual) &&
        host_->x11()->isPointerInside(containerXid_)) {
        if (host_->debug()) {
            std::fprintf(stderr,
                         "ecef-host: view %u suppressing ancestor FocusOut (mode=%d detail=%d) while pointer inside view\n",
                         id_, mode, detail);
        }
        if (browserXid_ != None && visible_) {
            settingFocus_ = true;
            lastFocusSeq_ = focusBrowserWindow(false);
            x11Focused_ = true;
            settingFocus_ = false;
        }
        if (browser_) {
            browser_->GetHost()->SetFocus(true);
        }
        return;
    }
    x11Focused_ = false;
    forwardingKeys_ = false;
    escapeCheckInFlight_ = false;
    ++escapeCheckToken_;
    pendingEscape_ = false;
    sawEscapeRelease_ = false;
    suppressNextEscapeRelease_ = false;
    if (focused_) {
        focused_ = false;
        releasePointerLock();
        auto d = CefDictionaryValue::Create();
        d->SetBool("focused", false);
        d->SetBool("clicked", false);
        host_->ipc()->sendDict(ECEF_EVT_FOCUS_CHANGED, id_, focusSerial_, d, ECEF_FLAG_ESSENTIAL);
    }
}

bool View::hasPendingUiRequests() const
{
    return !pendingJsDialogs_.empty() || !pendingFileDialogs_.empty() ||
           !pendingContextMenus_.empty() || !pendingMediaPerms_.empty() ||
           !pendingPerms_.empty() ||
           !pendingAuths_.empty() || !pendingCerts_.empty() ||
           !pendingPickers_.empty() || !pendingPrintSerials_.empty() ||
           !deferredUiRequests_.empty();
}

bool View::hasActiveDownloads() const
{
    for (const auto &kv : downloads_) {
        if (!kv.second.completed) {
            return true;
        }
    }
    return false;
}

// 10-condition Chrome-parity guard: never freeze while visible, loading,
// prompting, downloading, fullscreen, pointer-locked, playing media/audio,
// capturing media, running WebRTC, or holding notification permission
// (tests/lifecycle.el).
bool View::canFreeze() const
{
    if (destroying_ || closed_ || visible_ || frozen_ || !browser_) return false;
    if (isLoading_ || hasPendingUiRequests() || hasActiveDownloads() ||
        fullscreen_ || pointerLocked_ || audible_ || hasPlayingMedia_ ||
        hasMediaCapture_ || hasActiveRtc_ || notifGranted_) {
        return false;
    }
    return true;
}

void View::scheduleFreezeIfHidden()
{
    if (!canFreeze()) {
        if (host_ && host_->debug() && !visible_ && !frozen_ && !destroying_ && !closed_ && browser_) {
            std::fprintf(stderr,
                "ecef-host: view %u cannot freeze: load=%d ui=%d dl=%d fs=%d pl=%d aud=%d media=%d cap=%d rtc=%d notif=%d\n",
                id_, isLoading_ ? 1 : 0, hasPendingUiRequests() ? 1 : 0, hasActiveDownloads() ? 1 : 0,
                fullscreen_ ? 1 : 0, pointerLocked_ ? 1 : 0, audible_ ? 1 : 0,
                hasPlayingMedia_ ? 1 : 0, hasMediaCapture_ ? 1 : 0, hasActiveRtc_ ? 1 : 0,
                notifGranted_ ? 1 : 0);
        }
        ++freezeGen_;
        return;
    }
    uint32_t gen = ++freezeGen_;
    CefRefPtr<View> self(this);
    postUiDelayedTask(freezeDelayMs_, [self, gen]() {
        if (self) self->onFreezeTimeout(gen);
    });
}

void View::onFreezeTimeout(uint32_t gen)
{
    if (gen != freezeGen_ || !canFreeze()) return;
    frozen_ = true;
    auto p = CefDictionaryValue::Create();
    p->SetString("state", "frozen");
    sendDevTools("Page.setWebLifecycleState", p, nullptr);
}

void View::resumeFromFreeze()
{
    ++freezeGen_;
    if (destroying_ || closed_ || !browser_) return;
    if (frozen_) {
        frozen_ = false;
        // On Wayland/EWM with xdg_toplevel::suspended (WaylandWindowOcclusion),
        // un-suspending transitions WebContents to Visibility::VISIBLE and
        // unfreezes the renderer automatically before ECEF_CMD_SET_VISIBLE
        // arrives; sending CDP Page.setWebLifecycleState("active") once
        // VISIBLE hits DCHECK_NE(Visibility::VISIBLE, GetVisibility()) in
        // WebContentsImpl::SetPageFrozen().
        if (!(host_ && host_->isWayland() && host_->supportsWaylandSuspended())) {
            auto p = CefDictionaryValue::Create();
            p->SetString("state", "active");
            sendDevTools("Page.setWebLifecycleState", p, nullptr);
        }
    }
    flushPendingWindowTitle();
    scheduleHeartbeat();
}

void View::onX11Mapped()
{
    if (destroying_) return;
    if (toplevel_ && browser_) {
        visible_ = true;
        if (host_->x11() && browserXid_ != None) {
            host_->x11()->setWindowHiddenState(browserXid_, false, browserChildXid_);
            host_->x11()->mapWindow(browserXid_);
        }
        resumeFromFreeze();
    }
}

void View::onX11Unmapped()
{
    if (destroying_) return;
    if (toplevel_ && browser_) {
        visible_ = false;
        if (host_->x11() && browserXid_ != None) {
            host_->x11()->setWindowHiddenState(browserXid_, true, browserChildXid_);
        }
        scheduleFreezeIfHidden();
    }
}

void View::onX11CloseRequest()
{
    if (destroying_) return;
    CefRefPtr<View> self(this);
    wmCloseRequested_ = true;
    destroy();
}

bool View::OnProcessMessageReceived(CefRefPtr<CefBrowser> /*browser*/,
                                    CefRefPtr<CefFrame> frame,
                                    CefProcessId /*source_process*/,
                                    CefRefPtr<CefProcessMessage> message)
{
    if (!alive()) return false;
    const std::string name = message->GetName().ToString();
    if (name == "ecef_renderer_pid") {
        auto args = message->GetArgumentList();
        rendererPid_ = args->GetInt(0);
        rendererPidNs_ = (args->GetSize() >= 2 && args->GetType(1) == VTYPE_STRING)
            ? args->GetString(1).ToString() : std::string();
        hbPending_ = false;
        hbMisses_ = 0;
        unresponsiveKilled_ = false;
        scheduleHeartbeat();
        return true;
    }
    if (name == "ecef_pong") {
        hbPending_ = false;
        hbMisses_ = 0;
        return true;
    }
    if (name == "ecef_js_result") {
        CefRefPtr<CefListValue> args = message->GetArgumentList();
        const uint32_t serial = static_cast<uint32_t>(args->GetInt(0));
        const bool ok = args->GetBool(1);
        const std::string valOrErr = args->GetString(2).ToString();
        if (ok) {
            std::string payload = "{\"value\":";
            payload += valOrErr.empty() ? "null" : valOrErr;
            payload += ",\"error\":null}";
            host_->ipc()->sendRaw(ECEF_EVT_JS_RESULT, id_, serial, payload, ECEF_FLAG_ESSENTIAL);
        } else {
            auto d = CefDictionaryValue::Create();
            d->SetNull("value");
            d->SetString("error", valOrErr);
            host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, id_, serial, d, ECEF_FLAG_ESSENTIAL);
        }
        return true;
    }
    if (name == "ecef_script_msg") {
        CefRefPtr<CefListValue> args = message->GetArgumentList();
        if (!args || args->GetSize() < 3 ||
            bridgeToken_.empty() ||
            !constantTimeEquals(args->GetString(2).ToString(), bridgeToken_)) {
            if (host_ && host_->debug()) {
                std::fprintf(stderr, "ecef-host: rejected unauthenticated ecef_script_msg on view=%u\n", id_);
            }
            return true;
        }
        const std::string msgName = args->GetString(0).ToString();
        const std::string dataJson = args->GetString(1).ToString();
        const std::string frameOrigin = frame ? originFromUrl(frame->GetURL().ToString()) : std::string();
        if (msgName == "__ecef_mouse_nav") {
            if (host_ && host_->isWayland()) {
                auto parsed = Ipc::jsonToDict(dataJson);
                const std::string action = (parsed && parsed->HasKey("action"))
                    ? parsed->GetString("action").ToString() : "";
                if (action == "back" || action == "forward") {
                    navigate(action);
                }
            }
            return true;
        }
        if (msgName == "__ecef_focus_click") {
            if (host_->debug()) {
                std::fprintf(stderr, "ecef-host: view %u __ecef_focus_click focused=%d supp=%d\n",
                             id_, focused_ ? 1 : 0,
                             (monotonicUs() < suppressClickFocusUntilUs_) ? 1 : 0);
            }
            if (monotonicUs() < suppressClickFocusUntilUs_) {
                return true;
            }
            auto parsed = Ipc::jsonToDict(dataJson);
            const bool editable = parsed && parsed->HasKey("editable") && parsed->GetBool("editable");
            if (toplevel_ && !editable && !focused_) {
                if (browser_) browser_->GetHost()->SetFocus(true);
                if (!host_->isWayland() && host_->x11() && browserXid_ != None && visible_) {
                    settingFocus_ = true;
                    lastFocusSeq_ = focusBrowserWindow(false);
                    x11Focused_ = true;
                    settingFocus_ = false;
                }
                return true;
            }
            if ((!toplevel_ || editable) && !focused_) {
                ++blurToken_;
                pendingBlur_ = false;
                pendingHideAfterBlur_ = false;
                forwardingKeys_ = false;
                if (!toplevel_) {
                    host_->unfocusOtherViews(this);
                }
                focused_ = true;
                settingFocus_ = true;
                if (browser_) browser_->GetHost()->SetFocus(true);
                if (!toplevel_ && !host_->isWayland() && host_->x11() && browserXid_ != None && visible_) {
                    lastFocusSeq_ = focusBrowserWindow(false);
                    x11Focused_ = true;
                }
                settingFocus_ = false;
                auto fd = CefDictionaryValue::Create();
                fd->SetBool("focused", true);
                fd->SetBool("clicked", true);
                host_->ipc()->sendDict(ECEF_EVT_FOCUS_CHANGED, id_, 0, fd, ECEF_FLAG_ESSENTIAL);
            }
            return true;
        }
        if (msgName == "__ecef_picker") {
            auto parsed = Ipc::jsonToDict(dataJson);
            if (parsed && host_) {
                uint32_t serial = host_->allocSerial();
                int pickId = parsed->HasKey("pick_id") ? parsed->GetInt("pick_id") : 0;
                pendingPickers_[serial] = PendingPicker{pickId, frame};
                std::string kind = parsed->HasKey("kind") ? parsed->GetString("kind").ToString() : "";
                if (kind == "select" && !host_->isWayland() && host_->x11() &&
                    host_->x11()->anyMouseButtonDown()) {
                    deferredUiRequests_.push_back(DeferredUiReq{serial, parsed});
                    scheduleDeferredUiPoll();
                } else {
                    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, parsed, ECEF_FLAG_ESSENTIAL);
                }
            }
            return true;
        }
        auto d = CefDictionaryValue::Create();
        d->SetString("name", msgName);
        if (!frameOrigin.empty()) {
            d->SetString("origin", frameOrigin);
        }
        if (CefRefPtr<CefValue> parsed = CefParseJSON(dataJson, JSON_PARSER_RFC)) {
            d->SetValue("data", parsed);
        } else {
            d->SetString("data", dataJson);
        }
        host_->ipc()->sendDict(ECEF_EVT_SCRIPT_MSG, id_, 0, d);
        return true;
    }
    return false;
}

void View::OnAfterCreated(CefRefPtr<CefBrowser> browser)
{
    browser_ = browser;
    browserCreating_ = false;
    if (!alive()) {
        browser_->GetHost()->CloseBrowser(true);
        return;
    }
    browserXid_ = static_cast<Window>(browser->GetHost()->GetWindowHandle());
    if (host_ && browserXid_ != None) {
        host_->forgetNonBrowserWindow(browserXid_);
    }
    if (!focused_ && !host_->isWayland()) {
        browser_->GetHost()->SetFocus(false);
    }
    if (audioMuted_) {
        browser_->GetHost()->SetAudioMuted(true);
    }
    hasLastZoomLevel_ = false;
    hasEffectiveVisible_ = false;
    applyZoom();
    if (playbackRequiresGesture_ >= 0) {
        setPlaybackRequiresGesture(playbackRequiresGesture_ > 0);
    }
    if (!jsEnabled_) {
        applyJavascriptEnabled();
    }
    if (!bridgeToken_.empty() && browser_->GetMainFrame()) {
        CefRefPtr<CefProcessMessage> tokMsg = CefProcessMessage::Create("ecef_set_bridge_token");
        tokMsg->GetArgumentList()->SetString(0, bridgeToken_);
        browser_->GetMainFrame()->SendProcessMessage(PID_RENDERER, tokMsg);
    }
    syncBrowserGeometry();
    if (visible_ && (toplevel_ || parentXid_ != None)) {
        if (host_->x11() && browserXid_ != None) {
            host_->x11()->setWindowHiddenState(browserXid_, false, browserChildXid_);
            host_->x11()->mapWindow(browserXid_);
        }
    } else if (!host_->isWayland() && host_->x11() && browserXid_ != None) {
        host_->x11()->setWindowHiddenState(browserXid_, true, browserChildXid_);
        host_->x11()->unmapWindow(browserXid_);
        scheduleFreezeIfHidden();
    }
    if (!userScripts_.empty()) {
        pushUserScriptsToRenderer();
    }
    refreshUserAgent();
    if (!pendingUrl_.empty() && !jsSettingInFlight_ && browser_->GetMainFrame()) {
        std::string u = std::move(pendingUrl_);
        pendingUrl_.clear();
        browser_->GetMainFrame()->LoadURL(u);
    }
    flushPendingJs();
}

bool View::DoClose(CefRefPtr<CefBrowser> /*browser*/)
{
    if (wmCloseRequested_) {
        return false;
    }
    if (!destroying_ && host_ && host_->ipc()) {
        host_->ipc()->sendRaw(ECEF_EVT_CLOSE_REQUESTED, id_, 0, "{}", ECEF_FLAG_ESSENTIAL);
        return true;
    }
    return false;
}

void View::OnBeforeClose(CefRefPtr<CefBrowser> /*browser*/)
{
    const bool wasDestroying = destroying_;
    destroying_ = true;
    if (!wasDestroying && host_ && host_->ipc()) {
        host_->ipc()->sendRaw(ECEF_EVT_CLOSE_REQUESTED, id_, 0, "{}", ECEF_FLAG_ESSENTIAL);
    }
    rejectAllPending();
    devToolsReg_ = nullptr;
    devToolsCbs_.clear();
    isolatedCtxId_ = 0;
    isoWorldSeededCtxId_ = 0;
    creatingIsoWorld_ = false;
    if (host_ && host_->x11()) {
        host_->x11()->clearWindowHiddenStateCache(browserXid_);
        host_->x11()->clearWindowHiddenStateCache(browserChildXid_);
    }
    browser_ = nullptr;
    browserXid_ = None;
    browserChildXid_ = None;
    closed_ = true;
    if (cefWindow_) {
        CefRefPtr<CefWindow> w = cefWindow_;
        cefWindow_ = nullptr;
        w->Close();
    }
    if (containerXid_ != None) {
        Window xid = containerXid_;
        containerXid_ = None;
        if (host_ && host_->x11()) {
            if (!toplevel_) {
                host_->x11()->parkContainer(xid);
            } else {
                host_->x11()->unmapWindow(xid);
            }
        }
        // Defer XDestroyWindow(containerXid_) until Chromium's async CloseNow()
        // finishes DestroyCompositorFrameSink() and destroys its child browserXid_;
        // destroying the parent synchronously races ANGLE GLX Reshape
        // (see scripts/patches/cef-x11-window-destroy-order.patch and
        // scripts/patches/chromium-angle-glx-window-check.patch).
        postUiTask([xid]() {
            if (Host *h = Host::activeHost(); h && h->x11()) {
                h->x11()->destroyContainerWhenEmpty(xid);
            }
        });
    }
    Host *h = host_;
    host_ = nullptr;
    if (h) {
        h->onViewClosed(id_, this);
    }
}

void View::flushPendingWindowTitle()
{
    if (destroying_ || !host_ || !toplevel_ || !visible_ || frozen_ ||
        !hasPendingWinTitle_ || titleThrottleActive_) {
        return;
    }
    if (host_->isWayland() && !waylandTitleReady_) return;
    hasPendingWinTitle_ = false;
    std::string next = std::move(pendingWinTitle_);
    pendingWinTitle_.clear();
    if (!next.empty() && next != lastWinTitle_) {
        if (host_->isWayland()) {
            if (cefWindow_) {
                cefWindow_->SetTitle(next);
                lastWinTitle_ = next;
            }
        } else if (containerXid_ != None && host_->x11()) {
            host_->x11()->setWindowTitle(containerXid_, next.c_str());
            lastWinTitle_ = next;
        }
    }
    titleThrottleActive_ = true;
    uint32_t tok = ++titleThrottleToken_;
    CefRefPtr<View> self(this);
    postUiDelayedTask(50, [self, tok]() {
        if (self) self->onTitleThrottleTimeout(tok);
    });
}

void View::onTitleThrottleTimeout(uint32_t token)
{
    if (destroying_ || !host_ || token != titleThrottleToken_) return;
    titleThrottleActive_ = false;
    if (!hasPendingWinTitle_ || !visible_ || frozen_) return;
    flushPendingWindowTitle();
}

void View::OnTitleChange(CefRefPtr<CefBrowser> /*browser*/, const CefString &title)
{
    if (destroying_) return;
    std::string t = title.ToString();
    if (!hasLastTitle_ || t != lastTitle_) {
        lastTitle_ = t;
        hasLastTitle_ = true;
        auto d = CefDictionaryValue::Create();
        d->SetString("title", t);
        host_->ipc()->sendCoalescedDict(ECEF_EVT_TITLE, id_, d);
    }
    if (!toplevel_) return;
    if (host_->isWayland() && !waylandTitleReady_) {
        pendingWaylandTitle_ = t;
        return;
    }
    pendingWinTitle_ = std::move(t);
    hasPendingWinTitle_ = true;
    flushPendingWindowTitle();
}

void View::OnAddressChange(CefRefPtr<CefBrowser> /*browser*/,
                           CefRefPtr<CefFrame> frame,
                           const CefString &url)
{
    if (destroying_ || !frame || !frame->IsMain()) return;
    std::string u = url.ToString();
    if (hasLastUrl_ && u == lastUrl_) return;
    lastUrl_ = u;
    hasLastUrl_ = true;
    auto d = CefDictionaryValue::Create();
    d->SetString("url", u);
    host_->ipc()->sendCoalescedDict(ECEF_EVT_URL, id_, d);
}

void View::OnStatusMessage(CefRefPtr<CefBrowser> /*browser*/, const CefString &value)
{
    if (destroying_) return;
    std::string s = value.ToString();
    if (hasLastStatus_ && s == lastStatus_) return;
    lastStatus_ = s;
    hasLastStatus_ = true;
    auto d = CefDictionaryValue::Create();
    d->SetString("url", s);
    host_->ipc()->sendCoalescedDict(ECEF_EVT_LINK_HOVERED, id_, d);
}

bool View::OnConsoleMessage(CefRefPtr<CefBrowser> /*browser*/,
                            cef_log_severity_t level,
                            const CefString &message,
                            const CefString &source,
                            int line)
{
    if (!consoleLogEnabled_ || destroying_ || !host_ || !host_->ipc()) {
        return false;
    }
    const char *lvl = "info";
    switch (level) {
    case LOGSEVERITY_VERBOSE: lvl = "debug"; break;
    case LOGSEVERITY_INFO: lvl = "info"; break;
    case LOGSEVERITY_WARNING: lvl = "warning"; break;
    case LOGSEVERITY_ERROR:
    case LOGSEVERITY_FATAL: lvl = "error"; break;
    default: break;
    }
    auto d = CefDictionaryValue::Create();
    d->SetString("level", lvl);
    d->SetString("message", message.ToString());
    d->SetString("source", source.ToString());
    d->SetInt("line", line);
    host_->ipc()->sendDict(ECEF_EVT_CONSOLE, id_, 0, d, ECEF_FLAG_NONE);
    return false;
}

void View::OnLoadingProgressChange(CefRefPtr<CefBrowser> /*browser*/, double progress)
{
    if (!alive() || !isLoading_) return;
    int pct = static_cast<int>(std::lround(progress * 100.0));
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    if (pct == lastProgress_) return;
    lastProgress_ = pct;
    auto d = CefDictionaryValue::Create();
    d->SetInt("progress", pct);
    host_->ipc()->sendCoalescedDict(ECEF_EVT_LOAD_PROGRESS, id_, d);
}

void View::OnFullscreenModeChange(CefRefPtr<CefBrowser> /*browser*/, bool fullscreen)
{
    if (destroying_) return;
    fullscreen_ = fullscreen;
    auto d = CefDictionaryValue::Create();
    d->SetBool("enter", fullscreen);
    host_->ipc()->sendDict(ECEF_EVT_FULLSCREEN, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    if (!fullscreen_ && !visible_) {
        scheduleFreezeIfHidden();
    }
}

void View::OnMediaAccessChange(CefRefPtr<CefBrowser> /*browser*/,
                               bool has_video_access,
                               bool has_audio_access)
{
    if (destroying_) return;
    hasMediaCapture_ = has_video_access || has_audio_access;
    if (!hasMediaCapture_ && !visible_) {
        scheduleFreezeIfHidden();
    } else if (hasMediaCapture_) {
        ++freezeGen_;
    }
}

void View::OnAudioStateChanged(CefRefPtr<CefBrowser> /*browser*/, bool audible)
{
    if (destroying_) return;
    if (audible != audible_) {
        audible_ = audible;
        auto d = CefDictionaryValue::Create();
        d->SetBool("audible", audible_);
        d->SetBool("muted", audioMuted_);
        host_->ipc()->sendCoalescedDict(ECEF_EVT_AUDIO_STATE, id_, d);
    }
    if (!audible_ && !visible_) {
        scheduleFreezeIfHidden();
    }
}

void View::OnMediaPlayingChanged(CefRefPtr<CefBrowser> /*browser*/, bool playing)
{
    if (destroying_) return;
    if (host_ && host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u OnMediaPlayingChanged playing=%d\n",
                     id_, playing ? 1 : 0);
    }
    hasPlayingMedia_ = playing;
    if (!hasPlayingMedia_ && !visible_) {
        scheduleFreezeIfHidden();
    }
}

#ifdef CEF_HAS_NATIVE_BROWSER_APIS
void View::OnWebRtcStateChanged(CefRefPtr<CefBrowser> /*browser*/, bool active)
{
    if (destroying_) return;
    if (host_ && host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u OnWebRtcStateChanged active=%d\n",
                     id_, active ? 1 : 0);
    }
    hasActiveRtc_ = active;
    if (!hasActiveRtc_ && !visible_) {
        scheduleFreezeIfHidden();
    }
}

void View::OnWebNotification(CefRefPtr<CefBrowser> /*browser*/,
                             const CefString &title,
                             const CefString &body,
                             const CefString &tag,
                             const CefString &origin)
{
    if (destroying_ || !host_ || !host_->ipc()) return;
    auto d = CefDictionaryValue::Create();
    d->SetString("title", title.ToString());
    d->SetString("body", body.ToString());
    d->SetString("tag", tag.ToString());
    d->SetString("origin", origin.ToString());
    host_->ipc()->sendDict(ECEF_EVT_NOTIFICATION, id_, 0, d, ECEF_FLAG_ESSENTIAL);
}

void View::OnPointerLockChanged(CefRefPtr<CefBrowser> /*browser*/, bool locked)
{
    if (destroying_) return;
    if (host_ && host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u OnPointerLockChanged locked=%d focused=%d\n",
                     id_, locked ? 1 : 0, focused_ ? 1 : 0);
    }
    pointerLocked_ = locked;
    if (!pointerLocked_ && !visible_) {
        scheduleFreezeIfHidden();
    }
}
#endif

void View::OnLoadStart(CefRefPtr<CefBrowser> /*browser*/,
                       CefRefPtr<CefFrame> frame,
                       TransitionType /*transition_type*/)
{
    if (!alive() || !frame || !frame->IsMain()) return;
    mediaList_.clear();
    isLoading_ = true;
    lastProgress_ = -1;
    ++freezeGen_;
    isolatedCtxId_ = 0;
    isoWorldSeededCtxId_ = 0;
    creatingIsoWorld_ = false;
    if (!bridgeToken_.empty()) {
        CefRefPtr<CefProcessMessage> tokMsg = CefProcessMessage::Create("ecef_set_bridge_token");
        tokMsg->GetArgumentList()->SetString(0, bridgeToken_);
        frame->SendProcessMessage(PID_RENDERER, tokMsg);
    }
    if (!userScripts_.empty()) {
        pushUserScriptsToRenderer();
    }
    applyUserAgentOverride(frame->GetURL().ToString());
    if (!jsEnabled_) {
        applyJavascriptEnabled();
    }
    applyZoom(true);
    auto d = CefDictionaryValue::Create();
    d->SetString("state", "started");
    d->SetString("url", frame->GetURL().ToString());
    d->SetString("error", "");
    host_->ipc()->sendDict(ECEF_EVT_LOAD_STATE, id_, 0, d, ECEF_FLAG_ESSENTIAL);
}

void View::OnLoadEnd(CefRefPtr<CefBrowser> /*browser*/,
                     CefRefPtr<CefFrame> frame,
                     int /*httpStatusCode*/)
{
    if (!alive() || !frame || !frame->IsMain()) return;
    isLoading_ = false;
    hasLoadedOnce_ = true;
    lastProgress_ = 100;
    if (awaitingFirstPaint_) {
        finishFirstPaintWait(paintWaitToken_);
    }
    if (!focused_ && !host_->isWayland() && !isHoldingFocusForPermission() && browser_) {
        browser_->GetHost()->SetFocus(false);
    }
    applyZoom(true);
    if (host_->isWayland() && !waylandTitleReady_) {
        waylandTitleReady_ = true;
        if (!pendingWaylandTitle_.empty() && cefWindow_) {
            cefWindow_->SetTitle(pendingWaylandTitle_);
            pendingWaylandTitle_.clear();
        }
    }
    auto d = CefDictionaryValue::Create();
    d->SetString("state", "succeeded");
    d->SetString("url", frame->GetURL().ToString());
    d->SetString("error", "");
    host_->ipc()->sendDict(ECEF_EVT_LOAD_STATE, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    if (!userScripts_.empty()) {
        pushUserScriptsToRenderer();
    }
    flushPendingJs();
    if (!visible_) {
        scheduleFreezeIfHidden();
    }
}

void View::OnLoadError(CefRefPtr<CefBrowser> /*browser*/,
                       CefRefPtr<CefFrame> frame,
                       ErrorCode errorCode,
                       const CefString &errorText,
                       const CefString &failedUrl)
{
    if (!alive() || !frame || !frame->IsMain()) return;
    isLoading_ = false;
    hasLoadedOnce_ = true;
    lastProgress_ = 100;
    if (awaitingFirstPaint_) {
        finishFirstPaintWait(paintWaitToken_);
    }
    auto d = CefDictionaryValue::Create();
    d->SetString("state", errorCode == ERR_ABORTED ? "stopped" : "failed");
    d->SetString("url", failedUrl.ToString());
    d->SetString("error", errorCode == ERR_ABORTED ? "" : errorText.ToString());
    host_->ipc()->sendDict(ECEF_EVT_LOAD_STATE, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    if (!visible_) {
        scheduleFreezeIfHidden();
    }
}

static bool isBareModifierVk(int vk)
{
    return vk == 0x10 || vk == 0x11 || vk == 0x12 ||
           vk == 0x5B || vk == 0x5C || vk == 0xA0 ||
           vk == 0xA1 || vk == 0xA2 || vk == 0xA3 ||
           vk == 0xA4 || vk == 0xA5;
}

void View::forwardX11KeyEvent(const CefKeyEvent &event)
{
    if (destroying_ || toplevel_ || !host_ || !host_->x11()) return;
    if (event.type != KEYEVENT_RAWKEYDOWN) return;
    if (isBareModifierVk(event.windows_key_code) || event.native_key_code == 0) return;
    Window target = parentXid_ ? parentXid_ : outerXid_;
    if (target == None) return;
    unsigned int state = 0;
    if (event.modifiers & EVENTFLAG_SHIFT_DOWN) state |= ShiftMask;
    if (event.modifiers & EVENTFLAG_CONTROL_DOWN) state |= ControlMask;
    if (event.modifiers & EVENTFLAG_ALT_DOWN) state |= Mod1Mask;
    if (event.modifiers & EVENTFLAG_COMMAND_DOWN) state |= Mod4Mask;
    if (event.modifiers & EVENTFLAG_CAPS_LOCK_ON) state |= LockMask;
    if (event.modifiers & EVENTFLAG_NUM_LOCK_ON) state |= Mod2Mask;
    host_->x11()->sendKeyPress(
        target, static_cast<unsigned int>(event.native_key_code), state);
}

bool View::handleEscapeUnfocus()
{
    if (destroying_ || !browser_) return false;
    if (escapeCheckInFlight_) return true;

    static const char kModalCheckJs[] =
        "(function(){"
        "function vis(e){if(!e||!e.getClientRects().length)return false;"
        "var s=getComputedStyle(e);"
        "return s.display!=='none'&&s.visibility!=='hidden'&&parseFloat(s.opacity)!==0"
        "&&!e.closest('[aria-hidden=\"true\"],[inert]');}"
        "function scan(r){"
        "var q='dialog[open],[role=\"dialog\"][aria-modal=\"true\"],[role=\"alertdialog\"],"
        "[role=\"menu\"],[role=\"combobox\"][aria-expanded=\"true\"]',els;"
        "try{els=r.querySelectorAll(q+',:popover-open');}catch(e){els=r.querySelectorAll(q);}"
        "for(var i=0;i<els.length;i++)if(vis(els[i]))return true;"
        "var a=r.activeElement;"
        "if(a){var d=a.closest&&a.closest('[role=\"dialog\"],[role=\"listbox\"],[aria-haspopup][aria-expanded=\"true\"]');"
        "if(d&&vis(d))return true;"
        "if(a.shadowRoot&&scan(a.shadowRoot))return true;"
        "if(a.tagName==='IFRAME')try{if(a.contentDocument&&scan(a.contentDocument))return true;}catch(e){}}"
        "return false;}"
        "return scan(document);})();";

    escapeCheckInFlight_ = true;
    const uint32_t tok = ++escapeCheckToken_;
    pendingEscape_ = true;
    sawEscapeRelease_ = false;
    suppressNextEscapeRelease_ = false;

    auto p = CefDictionaryValue::Create();
    p->SetString("expression", kModalCheckJs);
    p->SetBool("returnByValue", true);
    CefRefPtr<View> self(this);
    int sent = sendDevTools("Runtime.evaluate", p, [self, tok](bool ok, CefRefPtr<CefDictionaryValue> res) {
        if (!self) return;
        bool hasModal = false;
        if (ok && res && res->HasKey("result")) {
            auto r = res->GetDictionary("result");
            if (r && r->HasKey("value") && r->GetType("value") == VTYPE_BOOL) {
                hasModal = r->GetBool("value");
            }
        }
        self->onEscapeModalResult(tok, hasModal);
    });
    if (sent <= 0) {
        onEscapeModalResult(tok, false);
    } else {
        postUiDelayedTask(150, [self, tok]() {
            if (self) self->onEscapeModalTimeout(tok);
        });
    }
    return true;
}

void View::onEscapeModalTimeout(uint32_t token)
{
    if (escapeCheckInFlight_ && escapeCheckToken_ == token) {
        onEscapeModalResult(token, false);
    }
}

void View::onEscapeModalResult(uint32_t token, bool modal)
{
    if (!escapeCheckInFlight_ || token != escapeCheckToken_) return;
    escapeCheckInFlight_ = false;
    pendingEscape_ = false;
    if (destroying_ || !host_) return;
    if (modal && browser_ && browser_->GetHost()) {
        if (sawEscapeRelease_) {
            sawEscapeRelease_ = false;
        } else {
            suppressNextEscapeRelease_ = true;
        }
        forwardingEscape_ = true;
        CefKeyEvent down{};
        down.type = KEYEVENT_RAWKEYDOWN;
        down.windows_key_code = 0x1B;
        down.native_key_code = 9;
        browser_->GetHost()->SendKeyEvent(down);
        CefKeyEvent up = down;
        up.type = KEYEVENT_KEYUP;
        browser_->GetHost()->SendKeyEvent(up);
        forwardingEscape_ = false;
    } else {
        sawEscapeRelease_ = false;
        suppressNextEscapeRelease_ = false;
        auto d = CefDictionaryValue::Create();
        d->SetBool("unfocus", true);
        d->SetString("spec", "");
        host_->ipc()->sendDict(ECEF_EVT_KEY, id_, 0, d,
                               ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL);
        setFocus(false, true);
    }
}

bool View::OnPreKeyEvent(CefRefPtr<CefBrowser> /*browser*/,
                         const CefKeyEvent &event,
                         CefEventHandle /*os_event*/,
                         bool * /*is_keyboard_shortcut*/)
{
    if (destroying_ || !host_) return false;
    if (host_->debug()) {
        std::fprintf(stderr, "ecef-host: OnPreKeyEvent type=%d vk=0x%x native=%d mods=0x%x focused=%d parent=0x%lx\n",
                     event.type, event.windows_key_code, event.native_key_code,
                     event.modifiers, focused_ ? 1 : 0, static_cast<unsigned long>(parentXid_));
    }
    if (forwardingKeys_ && !host_->isWayland()) {
        forwardX11KeyEvent(event);
        return true;
    }
    if (forwardingEscape_ && event.windows_key_code == 0x1B) {
        return false;
    }
    if (event.type == KEYEVENT_KEYUP && event.windows_key_code == 0x1B) {
        if (pendingEscape_) {
            sawEscapeRelease_ = true;
            return true;
        }
        if (suppressNextEscapeRelease_) {
            suppressNextEscapeRelease_ = false;
            return true;
        }
    }
    if (pointerLocked_ && event.type == KEYEVENT_RAWKEYDOWN && event.windows_key_code == 0x1B) {
        releasePointerLock();
        return true;
    }
    if (fullscreen_ && event.type == KEYEVENT_RAWKEYDOWN && event.windows_key_code == 0x1B) {
        if (browser_ && browser_->GetMainFrame()) {
            browser_->GetMainFrame()->ExecuteJavaScript(
                "if (document.fullscreenElement) document.exitFullscreen().catch(function(){});",
                "", 0);
        }
        fullscreen_ = false;
        auto d = CefDictionaryValue::Create();
        d->SetBool("enter", false);
        host_->ipc()->sendDict(ECEF_EVT_FULLSCREEN, id_, 0, d, ECEF_FLAG_ESSENTIAL);
        return true;
    }
    if (!focused_) {
        // Outside insert mode: never leak keystrokes to the page.
        // On X11, forward physical key presses to the parent Emacs X11 window so
        // Emacs receives page-mode keys even when the pointer is over the view.
        // On Wayland, pass through KEYUP and bare modifier transitions so
        // Ozone Wayland modifier/keyboard state stays synchronized across
        // compositor-intercepted chords (e.g. C-g, C-x 5 0).
        if (!host_->isWayland()) {
            forwardX11KeyEvent(event);
            return true;
        }
        return event.type != KEYEVENT_KEYUP &&
               !isBareModifierVk(event.windows_key_code);
    }
    bool isUnfocus = false;
    std::string spec;
    if (host_->keyMatcher().match(event, &isUnfocus, &spec)) {
        if (isUnfocus && event.windows_key_code == 0x1B &&
            (event.modifiers & (EVENTFLAG_CONTROL_DOWN | EVENTFLAG_ALT_DOWN | EVENTFLAG_SHIFT_DOWN | EVENTFLAG_COMMAND_DOWN)) == 0 &&
            browser_) {
            return handleEscapeUnfocus();
        }
        if (!isUnfocus && !toplevel_ && !host_->isWayland() && event.native_key_code != 0) {
            forwardX11KeyEvent(event);
            forwardingKeys_ = true;
            auto d = CefDictionaryValue::Create();
            d->SetBool("unfocus", true);
            d->SetBool("forwarded", true);
            host_->ipc()->sendDict(ECEF_EVT_KEY, id_, 0, d,
                                   ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL);
            setFocus(false, true);
            return true;
        }
        auto d = CefDictionaryValue::Create();
        d->SetBool("unfocus", isUnfocus);
        d->SetString("spec", isUnfocus ? "" : spec);
        host_->ipc()->sendDict(ECEF_EVT_KEY, id_, 0, d,
                               ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL);
        setFocus(false, true);
        return true;
    }
    return false;
}

bool View::OnSetFocus(CefRefPtr<CefBrowser> /*browser*/, FocusSource source)
{
    if (!alive()) return false;
    // Prevent page navigation / script .focus() / stray clicks from stealing X11 focus outside insert mode.
    if (!focused_ && !settingFocus_) {
        if (source == FOCUS_SOURCE_NAVIGATION) {
            return true;
        }
        if (monotonicUs() < suppressClickFocusUntilUs_) {
            return true;
        }
        if (!toplevel_ && source == FOCUS_SOURCE_SYSTEM && !host_->isWayland()) {
            if (host_->x11() && host_->x11()->anyMouseButtonDown()) {
                pendingClickFocus_ = true;
            } else {
                // Reject non-click system focus (e.g. X11 MapNotify / un-minimize on tab switch).
                return true;
            }
        }
    }
    return false;
}

void View::OnGotFocus(CefRefPtr<CefBrowser> /*browser*/)
{
    if (destroying_) return;
    if (!focused_ && !host_->isWayland()) {
        if (pendingClickFocus_) {
            pendingClickFocus_ = false;
            ++blurToken_;
            pendingBlur_ = false;
            pendingHideAfterBlur_ = false;
            forwardingKeys_ = false;
            if (!toplevel_) {
                host_->unfocusOtherViews(this);
            }
            focused_ = true;
            if (browserXid_ != None && visible_ && host_->x11()) {
                settingFocus_ = true;
                lastFocusSeq_ = focusBrowserWindow(false);
                x11Focused_ = true;
                settingFocus_ = false;
            }
            auto d = CefDictionaryValue::Create();
            d->SetBool("focused", true);
            d->SetBool("clicked", true);
            host_->ipc()->sendDict(ECEF_EVT_FOCUS_CHANGED, id_, 0, d, ECEF_FLAG_ESSENTIAL);
        }
        return;
    }
    pendingClickFocus_ = false;
}

void View::OnRenderProcessTerminated(CefRefPtr<CefBrowser> /*browser*/,
                                     TerminationStatus status,
                                     int error_code,
                                     const CefString & /*error_string*/)
{
    if (!alive()) return;
    const bool wasUnresponsive = unresponsiveKilled_;
    unresponsiveKilled_ = false;
    hbPending_ = false;
    hbMisses_ = 0;
    rendererPid_ = 0;

    // Reset isolated world state and reject/clear all renderer-dependent pending operations.
    isolatedCtxId_ = 0;
    isoWorldSeededCtxId_ = 0;
    creatingIsoWorld_ = false;
    auto sendJsCrashErr = [this](uint32_t serial) {
        if (serial == 0 || !alive() || !host_->ipc()) return;
        auto d = CefDictionaryValue::Create();
        d->SetNull("value");
        d->SetString("error", "renderer process terminated");
        host_->ipc()->sendDict(ECEF_EVT_JS_RESULT, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    };
    auto pJs = std::move(pendingJs_);
    pendingJs_.clear();
    for (const auto &item : pJs) sendJsCrashErr(item.serial);
    auto pIso = std::move(pendingIsoJs_);
    pendingIsoJs_.clear();
    for (const auto &item : pIso) sendJsCrashErr(item.serial);
    pendingPickers_.clear();
    for (auto &kv : pendingJsDialogs_) {
        if (kv.second) kv.second->Continue(false, "");
    }
    pendingJsDialogs_.clear();
    for (auto &kv : pendingFileDialogs_) {
        if (kv.second) kv.second->Cancel();
    }
    pendingFileDialogs_.clear();
    for (auto &kv : pendingContextMenus_) {
        if (kv.second.cb) kv.second.cb->Cancel();
    }
    pendingContextMenus_.clear();

    if (focused_) {
        setFocus(false, true);
        if (host_->ipc()) {
            auto fd = CefDictionaryValue::Create();
            fd->SetBool("focused", false);
            fd->SetBool("clicked", false);
            host_->ipc()->sendDict(ECEF_EVT_FOCUS_CHANGED, id_, 0, fd, ECEF_FLAG_ESSENTIAL);
        }
    }

    const char *st = "crashed";
    if (wasUnresponsive) st = "unresponsive";
    else if (status == TS_ABNORMAL_TERMINATION) st = "abnormal";
    else if (status == TS_PROCESS_WAS_KILLED) st = "killed";
    else if (status == TS_PROCESS_OOM) st = "oom";
    if (host_->ipc()) {
        auto d = CefDictionaryValue::Create();
        d->SetString("status", st);
        d->SetInt("exit_code", wasUnresponsive ? 0 : error_code);
        host_->ipc()->sendDict(ECEF_EVT_RENDER_CRASH, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    }
}

void View::userScript(const std::string &op, const std::string &source, uint32_t world,
                      const std::string &point, bool subframes)
{
    if (destroying_) return;
    if (op == "clear") {
        userScripts_.clear();
        isoWorldSeededCtxId_ = 0;
    } else if (!source.empty()) {
        userScripts_.push_back(UserScriptEntry{source, world, point, subframes});
        if (world != 0 && isolatedCtxId_ > 0 && isoWorldSeededCtxId_ == isolatedCtxId_) {
            auto p = CefDictionaryValue::Create();
            p->SetString("expression", source);
            p->SetInt("contextId", isolatedCtxId_);
            p->SetBool("returnByValue", false);
            p->SetBool("awaitPromise", false);
            sendDevTools("Runtime.evaluate", p, nullptr);
        }
    }
    pushUserScriptsToRenderer();
}

void View::pushUserScriptsToRenderer()
{
    if (!browser_ || !browser_->GetMainFrame()) return;
    CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create("ecef_set_user_scripts");
    CefRefPtr<CefListValue> list = CefListValue::Create();
    for (size_t i = 0; i < userScripts_.size(); ++i) {
        auto d = CefDictionaryValue::Create();
        d->SetString("source", userScripts_[i].source);
        d->SetInt("world", static_cast<int>(userScripts_[i].world));
        d->SetString("point", userScripts_[i].point);
        d->SetBool("subframes", userScripts_[i].subframes);
        list->SetDictionary(i, d);
    }
    msg->GetArgumentList()->SetList(0, list);
    browser_->GetMainFrame()->SendProcessMessage(PID_RENDERER, msg);
}

void View::clipboard(const std::string &text, bool paste)
{
    if (destroying_ || !browser_ || !browser_->GetMainFrame()) return;
    if (paste) {
        if (!text.empty()) {
            // WHY: Calling GetMainFrame()->Paste() right after setClipboardText()
            // races with Chromium's ClipboardOzone sequence-number guard:
            // ClipboardCommands::Paste snapshots SequenceNumber() before the
            // cross-connection XFixesSelectionNotify / wl_data_device.selection
            // arrives, then silently aborts when the sequence number bumps during
            // the read.  CDP Input.insertText (in-process via ExecuteDevToolsMethod,
            // works with remote debugging disabled) inserts the text directly into
            // the focused editable element with zero sleep and no clipboard race,
            // behaves identically on X11 and Wayland, fires beforeinput/input, and
            // pushes onto Blink's UndoStack.
            auto params = CefDictionaryValue::Create();
            params->SetString("text", text);
            sendDevTools("Input.insertText", params, nullptr, false);
        } else {
            // Empty-text paste: preserve native rich-format paste (HTML/images).
            browser_->GetMainFrame()->Paste();
        }
    }
}

void View::rejectAllPending()
{
    for (auto &kv : pendingJsDialogs_) {
        if (kv.second) kv.second->Continue(false, "");
    }
    pendingJsDialogs_.clear();
    for (auto &kv : pendingFileDialogs_) {
        if (kv.second) kv.second->Cancel();
    }
    pendingFileDialogs_.clear();
    for (auto &kv : pendingContextMenus_) {
        if (kv.second.cb) kv.second.cb->Cancel();
    }
    pendingContextMenus_.clear();
    for (auto &kv : pendingMediaPerms_) {
        if (kv.second.callback) kv.second.callback->Cancel();
    }
    pendingMediaPerms_.clear();
    for (auto &kv : pendingPerms_) {
        if (kv.second) kv.second->Continue(CEF_PERMISSION_RESULT_DISMISS);
    }
    pendingPerms_.clear();
    for (auto &kv : pendingAuths_) {
        if (kv.second) kv.second->Cancel();
    }
    pendingAuths_.clear();
    for (auto &kv : pendingCerts_) {
        if (kv.second) kv.second->Cancel();
    }
    pendingCerts_.clear();
    pendingPickers_.clear();
    pendingPrintSerials_.clear();
    pendingFocusPermSerials_.clear();
    holdFocus_ = false;
    ++holdFocusToken_;
    pendingDevToolsView_ = nullptr;
    pendingNotifPermSerials_.clear();
}

void View::releasePointerLock(bool /*silentError*/)
{
    if (host_ && host_->debug()) {
        std::fprintf(stderr, "ecef-host: view %u releasePointerLock pl=%d browser=%d\n",
                     id_, pointerLocked_ ? 1 : 0, browser_ ? 1 : 0);
    }
#ifdef CEF_HAS_NATIVE_BROWSER_APIS
    if (browser_ && browser_->GetHost()) {
        browser_->GetHost()->UnlockPointer();
    }
#endif
    if (!pointerLocked_) return;
    pointerLocked_ = false;
    if (!visible_) {
        scheduleFreezeIfHidden();
    }
}

void View::handleUiReply(uint32_t serial, bool accepted, CefRefPtr<CefValue> value, bool reset)
{
    const bool wasFocusPerm = pendingFocusPermSerials_.erase(serial) > 0;
    const bool wasNotifPerm = pendingNotifPermSerials_.erase(serial) > 0;
    if (wasNotifPerm && accepted) {
        notifGranted_ = true;
        ++freezeGen_;
        if (browser_ && browser_->GetMainFrame()) {
            std::string url = browser_->GetMainFrame()->GetURL().ToString();
            if (!url.empty()) {
                browser_->GetHost()->GetRequestContext()->SetContentSetting(
                    url, url, CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS,
                    CEF_CONTENT_SETTING_VALUE_ALLOW);
            }
        }
    }
    auto clearFocusPermIfIdle = [this, wasFocusPerm]() {
        if (wasFocusPerm && !isHoldingFocusForPermission()) {
            if (!focused_ && browser_) {
                browser_->GetHost()->SetFocus(false);
            }
        }
    };
    if (wasFocusPerm && accepted && browser_) {
        if (toplevel_ && host_ && !host_->isWayland() && host_->x11() && browserXid_ != None && visible_) {
            settingFocus_ = true;
            lastFocusSeq_ = focusBrowserWindow(false);
            x11Focused_ = true;
            settingFocus_ = false;
        }
        browser_->GetHost()->SetFocus(true);
    }
    if (pendingPrintSerials_.erase(serial) > 0) {
        if (accepted && value) {
            if (value->GetType() == VTYPE_STRING) {
                std::string path = value->GetString().ToString();
                if (!path.empty()) printToPdf(serial, path);
            } else if (value->GetType() == VTYPE_DICTIONARY) {
                auto opts = value->GetDictionary();
                std::string path = opts->HasKey("path") ? opts->GetString("path").ToString() : "";
                if (!path.empty()) printToPdf(serial, path, opts);
            }
        }
        return;
    }
    if (auto it = pendingPickers_.find(serial); it != pendingPickers_.end()) {
        PendingPicker p = it->second;
        pendingPickers_.erase(it);
        if (p.frame && p.frame->IsValid()) {
            CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create("ecef_picker_apply");
            auto args = msg->GetArgumentList();
            args->SetInt(0, p.pickId);
            args->SetBool(1, accepted);
            std::string valJson = "null";
            if (value) {
                valJson = CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString();
                if (valJson.empty()) valJson = "null";
            }
            args->SetString(2, valJson);
            p.frame->SendProcessMessage(PID_RENDERER, msg);
        }
        return;
    }
    if (auto it = pendingJsDialogs_.find(serial); it != pendingJsDialogs_.end()) {
        auto cb = it->second;
        pendingJsDialogs_.erase(it);
        std::string text;
        if (value && value->GetType() == VTYPE_STRING) text = value->GetString().ToString();
        if (cb) cb->Continue(accepted, text);
        return;
    }
    if (auto it = pendingFileDialogs_.find(serial); it != pendingFileDialogs_.end()) {
        auto cb = it->second;
        pendingFileDialogs_.erase(it);
        if (!cb) return;
        if (!accepted) {
            cb->Cancel();
            return;
        }
        std::vector<CefString> files;
        if (value && value->GetType() == VTYPE_STRING) {
            files.emplace_back(value->GetString());
        } else if (value && value->GetType() == VTYPE_LIST) {
            auto l = value->GetList();
            for (size_t i = 0; i < l->GetSize(); ++i) {
                if (l->GetType(i) == VTYPE_STRING) files.emplace_back(l->GetString(i));
            }
        }
        if (files.empty()) cb->Cancel();
        else cb->Continue(files);
        return;
    }
    if (auto it = pendingContextMenus_.find(serial); it != pendingContextMenus_.end()) {
        PendingContextMenu cm = std::move(it->second);
        pendingContextMenus_.erase(it);
        if (accepted && value && value->GetType() == VTYPE_STRING) {
            const std::string action = value->GetString().ToString();
            if (action == "copy_link") {
                if (host_ && !cm.linkUrl.empty()) host_->setClipboardText(cm.linkUrl);
            } else if (action == "copy") {
                if (browser_ && browser_->GetMainFrame()) {
                    browser_->GetMainFrame()->Copy();
                } else if (host_ && !cm.selectedText.empty()) {
                    host_->setClipboardText(cm.selectedText);
                }
            } else if (browser_ && browser_->GetMainFrame()) {
                if (action == "cut") browser_->GetMainFrame()->Cut();
                else if (action == "paste") browser_->GetMainFrame()->Paste();
                else if (action == "select_all") browser_->GetMainFrame()->SelectAll();
                else if (action == "back") navigate("back");
                else if (action == "forward") navigate("forward");
                else if (action == "reload") navigate("reload");
            }
        }
        if (cm.cb) cm.cb->Cancel();
        return;
    }
    if (auto it = pendingMediaPerms_.find(serial); it != pendingMediaPerms_.end()) {
        PendingMediaPerm perm = std::move(it->second);
        pendingMediaPerms_.erase(it);
        if (perm.callback) {
            if (!accepted) {
                perm.callback->Cancel();
            } else if (perm.isDesktop) {
                std::string mediaId;
                if (value && value->GetType() == VTYPE_DICTIONARY) {
                    auto d = value->GetDictionary();
                    auto resolveExplicit = [](const std::string &cand) -> std::string {
                        if (cand.rfind("screen:", 0) == 0 || cand.rfind("window:", 0) == 0) {
                            return cand;
                        }
                        return {};
                    };
                    if (d->HasKey("media_id")) {
                        mediaId = resolveExplicit(d->GetString("media_id").ToString());
                    } else if (d->HasKey("id")) {
                        mediaId = resolveExplicit(d->GetString("id").ToString());
                    }
                    if (mediaId.empty()) {
                        std::string typ = d->HasKey("type") ? d->GetString("type").ToString() : "screen";
                        int idx = d->HasKey("index") ? d->GetInt("index") : 0;
                        if (perm.isWaylandPortal) {
                            mediaId = (typ == "window") ? "window:0:0" : "screen:-1:0";
                        } else if (typ == "window" && idx >= 0 &&
                                   static_cast<size_t>(idx) < perm.windowMediaIds.size()) {
                            mediaId = perm.windowMediaIds[static_cast<size_t>(idx)];
                        } else if (typ == "screen" && idx >= 0 &&
                                   static_cast<size_t>(idx) < perm.screenMediaIds.size()) {
                            mediaId = perm.screenMediaIds[static_cast<size_t>(idx)];
                        }
                    }
                }
                if (mediaId.empty()) {
                    mediaId = "screen:-1:0";
                }
#ifdef CEF_HAS_DESKTOP_CAPTURE_SOURCE
                perm.callback->ContinueWithDesktopSource(perm.requestedPermissions, mediaId);
#else
                perm.callback->Continue(perm.requestedPermissions);
#endif
            } else {
                perm.callback->Continue(perm.requestedPermissions);
            }
        }
        return;
    }
    if (auto it = pendingPerms_.find(serial); it != pendingPerms_.end()) {
        auto cb = it->second;
        pendingPerms_.erase(it);
        if (cb) {
            if (accepted) cb->Continue(CEF_PERMISSION_RESULT_ACCEPT);
            else if (reset) cb->Continue(CEF_PERMISSION_RESULT_DISMISS);
            else cb->Continue(CEF_PERMISSION_RESULT_DENY);
        }
        clearFocusPermIfIdle();
        return;
    }
    if (auto it = pendingAuths_.find(serial); it != pendingAuths_.end()) {
        auto cb = it->second;
        pendingAuths_.erase(it);
        if (!cb) return;
        if (accepted && value && value->GetType() == VTYPE_DICTIONARY) {
            auto d = value->GetDictionary();
            std::string user = d->HasKey("user") ? d->GetString("user").ToString() : "";
            std::string pass = d->HasKey("password") ? d->GetString("password").ToString() : "";
            cb->Continue(user, pass);
        } else {
            cb->Cancel();
        }
        return;
    }
    if (auto it = pendingCerts_.find(serial); it != pendingCerts_.end()) {
        auto cb = it->second;
        pendingCerts_.erase(it);
        if (cb) {
            if (accepted) cb->Continue();
            else cb->Cancel();
        }
        return;
    }
}

void View::finishMovedDownload(uint32_t dlId)
{
    auto it = downloads_.find(dlId);
    if (it == downloads_.end()) return;
    auto &entry = it->second;
    std::string err;
    std::string finalPath = entry.path;
    if (!entry.targetPath.empty() && entry.targetPath != entry.path) {
        std::error_code ec;
        std::filesystem::path src(entry.path);
        std::filesystem::path dst(entry.targetPath);
        if (dst.has_parent_path()) {
            std::filesystem::create_directories(dst.parent_path(), ec);
            ec.clear();
        }
        std::filesystem::rename(src, dst, ec);
        if (ec) {
            // Cross-device move fallback: copy + remove.
            std::error_code ec2;
            std::filesystem::copy_file(src, dst, std::filesystem::copy_options::overwrite_existing, ec2);
            if (!ec2) {
                std::error_code ec3;
                std::filesystem::remove(src, ec3);
                finalPath = entry.targetPath;
            } else {
                err = ec2.message();
            }
        } else {
            finalPath = entry.targetPath;
        }
    }
    auto d = CefDictionaryValue::Create();
    d->SetInt("id", static_cast<int>(dlId));
    d->SetString("state", "completed");
    d->SetString("path", finalPath);
    d->SetDouble("received", static_cast<double>(entry.received));
    d->SetDouble("total", static_cast<double>(entry.total));
    if (!err.empty()) {
        d->SetString("error", err);
    } else {
        entry.path = finalPath;
        downloads_.erase(it);
    }
    if (alive() && host_->ipc()) {
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    }
}

void View::pruneCompletedDownloads()
{
    constexpr size_t kMaxCompleted = 64;
    std::vector<uint32_t> completed;
    for (const auto &kv : downloads_) {
        if (kv.second.completed) completed.push_back(kv.first);
    }
    if (completed.size() <= kMaxCompleted) return;
    std::sort(completed.begin(), completed.end());
    size_t toRemove = completed.size() - kMaxCompleted;
    for (size_t i = 0; i < toRemove; ++i) {
        downloads_.erase(completed[i]);
    }
}

bool View::handleDownloadAction(uint32_t dlId, const std::string &action, const std::string &path)
{
    auto it = downloads_.find(dlId);
    if (it == downloads_.end()) return false;
    auto &entry = it->second;
    if (action == "accept") {
        if (entry.beforeCb) {
            entry.path = path;
            entry.acceptedWithPath = !path.empty();
            auto cb = entry.beforeCb;
            entry.beforeCb = nullptr;
            cb->Continue(path, false);
        } else if (entry.completed && !path.empty()) {
            entry.targetPath = path;
            finishMovedDownload(dlId);
        }
    } else if (action == "move") {
        if (!path.empty()) {
            entry.targetPath = path;
            if (entry.completed) {
                finishMovedDownload(dlId);
            }
        }
    } else if (action == "cancel") {
        if (entry.itemCb) {
            entry.itemCb->Cancel();
        } else {
            auto d = CefDictionaryValue::Create();
            d->SetInt("id", static_cast<int>(dlId));
            d->SetString("state", "cancelled");
            d->SetString("path", entry.path);
            d->SetDouble("received", 0.0);
            d->SetDouble("total", 0.0);
            if (alive() && host_->ipc()) {
                host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, 0, d, ECEF_FLAG_ESSENTIAL);
            }
            cefToDlId_.erase(entry.cefId);
            downloads_.erase(it);
        }
        return true;
    } else if (action == "pause" && entry.itemCb) {
        entry.itemCb->Pause();
    } else if (action == "resume" && entry.itemCb) {
        entry.itemCb->Resume();
    }
    return true;
}

void View::captureScreenshot(const std::string &path, std::function<void(bool)> done)
{
    if (destroying_ || !browser_ || !browser_->GetHost() || path.empty() || !visible_) {
        if (done) done(false);
        return;
    }
    auto fired = std::make_shared<bool>(false);
    auto finish = [fired, done](bool ok) {
        if (*fired) return;
        *fired = true;
        if (done) done(ok);
    };
    postUiDelayedTask(2000, [finish]() {
        std::fprintf(stderr, "ecef-host: captureScreenshot timed out after 2000ms\n");
        finish(false);
    });

    auto params = CefDictionaryValue::Create();
    params->SetString("format", "png");
    params->SetBool("fromSurface", true);
    sendDevTools("Page.captureScreenshot", params, [path, finish](bool ok, CefRefPtr<CefDictionaryValue> res) {
        bool wrote = false;
        if (ok && res && res->HasKey("data")) {
            CefRefPtr<CefBinaryValue> png = CefBase64Decode(res->GetString("data"));
            if (png && png->GetSize() > 0) {
                std::vector<uint8_t> buf(png->GetSize());
                size_t n = png->GetData(buf.data(), buf.size(), 0);
                FILE *fp = std::fopen(path.c_str(), "wb");
                if (fp) {
                    wrote = (std::fwrite(buf.data(), 1, n, fp) == n);
                    if (std::fclose(fp) != 0) wrote = false;
                }
            }
        }
        if (!wrote) {
            std::fprintf(stderr, "ecef-host: captureScreenshot failed ok=%d res=%s\n",
                         ok ? 1 : 0, res ? Ipc::dictToJson(res).substr(0, 200).c_str() : "null");
        }
        finish(wrote);
    });
    // Trigger a native compositor frame synchronization so headless Wayland/Viz
    // satisfies the CopyOutputRequest on static pages without mutating page DOM.
    if (browserView_) {
        browserView_->InvalidateLayout();
    }
    browser_->GetHost()->WasResized();
}

bool View::OnBeforePopup(CefRefPtr<CefBrowser> /*browser*/,
                         CefRefPtr<CefFrame> /*frame*/,
                         int /*popup_id*/,
                         const CefString &target_url,
                         const CefString & /*target_frame_name*/,
                         cef_window_open_disposition_t target_disposition,
                         bool /*user_gesture*/,
                         const CefPopupFeatures & /*popupFeatures*/,
                         CefWindowInfo &windowInfo,
                         CefRefPtr<CefClient> &client,
                         CefBrowserSettings &settings,
                         CefRefPtr<CefDictionaryValue> &extra_info,
                         bool * /*no_javascript_access*/)
{
    if (destroying_ || !host_) return true;
    const char *disp = "new_tab";
    if (target_disposition == CEF_WOD_NEW_POPUP) disp = "new_dialog";
    else if (target_disposition == CEF_WOD_NEW_BACKGROUND_TAB) disp = "new_background_tab";
    else if (target_disposition == CEF_WOD_NEW_WINDOW) disp = "new_window";

    CefRefPtr<View> popup = host_->createPopupView(id_, target_url.ToString(), disp);
    if (!popup) return true;

    if (!extra_info) {
        extra_info = CefDictionaryValue::Create();
    }
    extra_info->SetString("bridge_token", popup->bridgeToken());
    settings.playback_requires_gesture =
        (playbackRequiresGesture_ > 0) ? STATE_ENABLED : STATE_DISABLED;
    settings.javascript = jsEnabled_ ? STATE_ENABLED : STATE_DISABLED;
    popup->setJavascriptEnabled(jsEnabled_);
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    if (!host_->isWayland() && popup->containerXid() != None) {
        windowInfo.SetAsChild(popup->containerXid(), CefRect(0, 0, 800, 600));
    }
    client = popup;
    return false;
}

bool View::OnBeforeBrowse(CefRefPtr<CefBrowser> /*browser*/,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefRequest> request,
                          bool user_gesture,
                          bool /*is_redirect*/)
{
    if (!destroying_ && request) {
        const std::string url = request->GetURL().ToString();
        const std::string scheme = extractUrlScheme(url);
        if (!scheme.empty() && !isInternalBrowserScheme(scheme)) {
            if (host_ && host_->ipc()) {
                lastExternalSchemeUrl_ = url;
                lastExternalSchemeUs_ = monotonicUs();
                auto d = CefDictionaryValue::Create();
                d->SetString("kind", "external_scheme");
                d->SetString("url", url);
                d->SetString("scheme", scheme);
                d->SetBool("user_gesture", user_gesture);
                const uint32_t serial = host_->allocSerial();
                host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
            }
            return true;
        }
        if (frame && frame->IsMain()) {
            if (request->GetResourceType() == RT_MAIN_FRAME) {
                lastMainFrameNavUrl_ = url;
            }
            applyUserAgentOverride(url);
        }
    }
    return false;
}

void View::OnProtocolExecution(CefRefPtr<CefBrowser> /*browser*/,
                               CefRefPtr<CefFrame> /*frame*/,
                               CefRefPtr<CefRequest> request,
                               bool &allow_os_execution)
{
    // Runs on TID_IO: never spawn OS handlers silently; delegate to Emacs on TID_UI.
    allow_os_execution = false;
    if (!request) return;
    const std::string url = request->GetURL().ToString();
    const std::string scheme = extractUrlScheme(url);
    if (scheme.empty() || isInternalBrowserScheme(scheme)) return;
    CefRefPtr<View> self(this);
    postUiTask([self, url, scheme]() {
        if (!self || self->destroying_ || !self->host_ || !self->host_->ipc()) return;
        const int64_t nowUs = monotonicUs();
        if (self->lastExternalSchemeUrl_ == url &&
            (nowUs - self->lastExternalSchemeUs_) < 1000000LL) {
            return;
        }
        self->lastExternalSchemeUrl_ = url;
        self->lastExternalSchemeUs_ = nowUs;
        auto d = CefDictionaryValue::Create();
        d->SetString("kind", "external_scheme");
        d->SetString("url", url);
        d->SetString("scheme", scheme);
        d->SetBool("user_gesture", false);
        const uint32_t serial = self->host_->allocSerial();
        self->host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, self->id_, serial, d, ECEF_FLAG_ESSENTIAL);
    });
}

CefResourceRequestHandler::ReturnValue View::OnBeforeResourceLoad(
    CefRefPtr<CefBrowser> /*browser*/,
    CefRefPtr<CefFrame> /*frame*/,
    CefRefPtr<CefRequest> request,
    CefRefPtr<CefCallback> /*callback*/)
{
    // Runs on TID_IO: read ONLY thread-safe uaStore_ and viewUserAgent_ (viewUaMu_),
    // never touching raw Host *host_.
    if (!request) return RV_CONTINUE;
    const bool viewHasUa = hasViewUa_.load(std::memory_order_acquire);
    const bool storeHasAny = uaStore_ && uaStore_->hasAnyUserAgent();
    if (!viewHasUa && !storeHasAny) {
        return RV_CONTINUE;
    }
    std::string urlHost = (uaStore_ && uaStore_->hasSiteUserAgents())
        ? extractLowerHost(request->GetURL().ToString())
        : std::string();
    std::string viewUa;
    if (viewHasUa) {
        std::lock_guard<std::mutex> lk(viewUaMu_);
        viewUa = viewUserAgent_;
    }
    std::string ua = uaStore_ ? uaStore_->resolveUserAgent(urlHost, viewUa) : viewUa;
    if (!ua.empty()) {
        request->SetHeaderByName("User-Agent", ua, true);
    }
    return RV_CONTINUE;
}

bool View::OnResourceResponse(CefRefPtr<CefBrowser> /*browser*/,
                              CefRefPtr<CefFrame> frame,
                              CefRefPtr<CefRequest> request,
                              CefRefPtr<CefResponse> response)
{
    // Runs on TID_IO: only touch thread-safe mediaList_, never raw Host *host_.
    if (!request || !response) return false;
    const int status = response->GetStatus();
    if (status < 200 || status >= 300) return false;

    const std::string url = request->GetURL().ToString();
    const std::string mime = response->GetMimeType().ToString();
    std::string typeLabel;
    const MediaKind kind = classifyMedia(url, mime, &typeLabel);
    if (kind == MediaKind::Unknown) return false;

    SniffedMedia entry;
    entry.url = url;
    entry.kind = kind;
    entry.typeLabel = std::move(typeLabel);
    entry.mimeType = mime;
    entry.size = parseMediaSize(
        response->GetHeaderByName("Content-Length").ToString(),
        response->GetHeaderByName("Content-Range").ToString());
    entry.referrer = request->GetReferrerURL().ToString();
    if (entry.referrer.empty() && frame) {
        entry.referrer = frame->GetURL().ToString();
    }
    mediaList_.record(entry);
    return false;
}

CefRefPtr<CefRequestContext> View::requestContext() const
{
    if (browser_ && browser_->GetHost()) {
        if (auto ctx = browser_->GetHost()->GetRequestContext()) {
            return ctx;
        }
    }
    return CefRequestContext::GetGlobalContext();
}

std::string View::effectiveUserAgentForUrl(const std::string &url) const
{
    std::string viewUa;
    if (hasViewUa_.load(std::memory_order_acquire)) {
        std::lock_guard<std::mutex> lk(viewUaMu_);
        viewUa = viewUserAgent_;
    }
    std::string urlHost = (uaStore_ && uaStore_->hasSiteUserAgents())
        ? extractLowerHost(url)
        : std::string();
    return uaStore_ ? uaStore_->resolveUserAgent(urlHost, viewUa) : viewUa;
}

void View::startDirectMediaDownload(const std::string &url, const std::string &outputPath)
{
    if (!alive() || !browser_ || !browser_->GetHost() || !isSafeHttpUrl(url)) return;
    if (!outputPath.empty()) {
        if (pendingDirectMediaPaths_.size() >= 32) {
            pendingDirectMediaPaths_.clear();
        }
        pendingDirectMediaPaths_[url] = outputPath;
    }
    browser_->GetHost()->StartDownload(url);
}

bool View::OnOpenURLFromTab(CefRefPtr<CefBrowser> /*browser*/,
                            CefRefPtr<CefFrame> /*frame*/,
                            const CefString &target_url,
                            cef_window_open_disposition_t target_disposition,
                            bool /*user_gesture*/)
{
    if (destroying_ || !host_) return false;
    if (target_disposition == CEF_WOD_CURRENT_TAB) return false;
    const char *disp = "new_tab";
    if (target_disposition == CEF_WOD_NEW_BACKGROUND_TAB) disp = "new_background_tab";
    else if (target_disposition == CEF_WOD_NEW_POPUP) disp = "new_dialog";
    else if (target_disposition == CEF_WOD_NEW_WINDOW) disp = "new_window";

    CefRefPtr<View> popup = host_->createPopupView(id_, target_url.ToString(), disp);
    if (!popup) return true;
    popup->init(target_url.ToString());
    return true;
}

bool View::GetAuthCredentials(CefRefPtr<CefBrowser> /*browser*/,
                              const CefString &origin_url,
                              bool isProxy,
                              const CefString &host,
                              int port,
                              const CefString &realm,
                              const CefString & /*scheme*/,
                              CefRefPtr<CefAuthCallback> callback)
{
    if (destroying_ || !host_) return false;
    CefRefPtr<View> self(this);
    std::string url = origin_url.ToString();
    std::string hostStr = host.ToString();
    std::string realmStr = realm.ToString();
    auto run = [self, url = std::move(url), hostStr = std::move(hostStr),
                realmStr = std::move(realmStr), port, isProxy, callback]() {
        if (!self || self->destroying_ || !self->host_) {
            if (callback) callback->Cancel();
            return;
        }
        uint32_t serial = self->host_->allocSerial();
        self->pendingAuths_[serial] = callback;
        auto d = CefDictionaryValue::Create();
        d->SetString("kind", "auth");
        d->SetString("url", url);
        d->SetString("host", hostStr);
        d->SetInt("port", port);
        d->SetString("realm", realmStr);
        d->SetBool("is_proxy", isProxy);
        self->host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, self->id_, serial, d, ECEF_FLAG_ESSENTIAL);
    };
    if (CefCurrentlyOn(TID_UI)) {
        run();
    } else {
        postUiTask(std::move(run));
    }
    return true;
}

bool View::OnCertificateError(CefRefPtr<CefBrowser> browser,
                              cef_errorcode_t cert_error,
                              const CefString &request_url,
                              CefRefPtr<CefSSLInfo> ssl_info,
                              CefRefPtr<CefCallback> callback)
{
    if (destroying_ || !host_) return false;
    const std::string reqUrl = request_url.ToString();
    const bool isMain = (!lastMainFrameNavUrl_.empty() && reqUrl == lastMainFrameNavUrl_) ||
                        (browser && browser->GetMainFrame() &&
                         browser->GetMainFrame()->GetURL().ToString().empty());
    const std::string errName = certErrorName(cert_error);

    std::string subjectCn;
    std::string issuer;
    std::string validFrom;
    std::string validTo;
    bool selfSigned = false;
    if (CefRefPtr<CefX509Certificate> cert = ssl_info ? ssl_info->GetX509Certificate() : nullptr) {
        if (CefRefPtr<CefX509CertPrincipal> subj = cert->GetSubject()) {
            subjectCn = subj->GetCommonName().ToString();
            if (subjectCn.empty()) subjectCn = subj->GetDisplayName().ToString();
        }
        if (CefRefPtr<CefX509CertPrincipal> iss = cert->GetIssuer()) {
            issuer = iss->GetDisplayName().ToString();
            if (issuer.empty()) issuer = iss->GetCommonName().ToString();
        }
        validFrom = formatIsoDate(cert->GetValidStart());
        validTo = formatIsoDate(cert->GetValidExpiry());
        selfSigned = (cert->GetIssuerChainSize() == 0);
    }

    std::string desc = errName;
    if (!subjectCn.empty()) {
        desc += " (CN=" + subjectCn + ")";
    }

    uint32_t serial = host_->allocSerial();
    pendingCerts_[serial] = callback;
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "cert");
    d->SetString("url", reqUrl);
    d->SetString("error_name", errName);
    d->SetInt("error_code", static_cast<int>(cert_error));
    d->SetString("subject_cn", subjectCn);
    d->SetString("issuer", issuer);
    d->SetString("valid_from", validFrom);
    d->SetString("valid_to", validTo);
    d->SetBool("self_signed", selfSigned);
    d->SetString("description", desc);
    d->SetBool("is_main_frame", isMain);
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

void View::OnFindResult(CefRefPtr<CefBrowser> /*browser*/,
                        int /*identifier*/,
                        int count,
                        const CefRect & /*selectionRect*/,
                        int activeMatchOrdinal,
                        bool finalUpdate)
{
    if (destroying_ || !host_) return;
    if (!finalUpdate) return;
    auto d = CefDictionaryValue::Create();
    d->SetInt("matches", count);
    d->SetInt("active", activeMatchOrdinal);
    host_->ipc()->sendCoalescedDict(ECEF_EVT_FIND_RESULT, id_, d);
}

bool View::OnJSDialog(CefRefPtr<CefBrowser> /*browser*/,
                      const CefString &origin_url,
                      JSDialogType dialog_type,
                      const CefString &message_text,
                      const CefString &default_prompt_text,
                      CefRefPtr<CefJSDialogCallback> callback,
                      bool &suppress_message)
{
    if (destroying_ || !host_) {
        // WHY: Suppress Chromium's default native dialog during teardown so
        // killing a buffer never orphans an unclickable X11 modal window.
        suppress_message = true;
        return false;
    }
    uint32_t serial = host_->allocSerial();
    pendingJsDialogs_[serial] = callback;
    const char *dtype = "alert";
    if (dialog_type == JSDIALOGTYPE_CONFIRM) dtype = "confirm";
    else if (dialog_type == JSDIALOGTYPE_PROMPT) dtype = "prompt";
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "js_dialog");
    d->SetString("dialog_type", dtype);
    d->SetString("origin", origin_url.ToString());
    d->SetString("message", message_text.ToString());
    d->SetString("default_text", default_prompt_text.ToString());
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

bool View::OnBeforeUnloadDialog(CefRefPtr<CefBrowser> /*browser*/,
                                const CefString &message_text,
                                bool /*is_reload*/,
                                CefRefPtr<CefJSDialogCallback> callback)
{
    if (destroying_ || !host_) {
        // WHY: Returning false lets CEF spawn Chromium's native X11 "Leave site?"
        // modal dialog after Emacs already killed the buffer, stranding the
        // dialog and leaking the renderer process.  Allow the forced close.
        if (callback) callback->Continue(true, "");
        return true;
    }
    uint32_t serial = host_->allocSerial();
    pendingJsDialogs_[serial] = callback;
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "js_dialog");
    d->SetString("dialog_type", "beforeunload");
    d->SetString("message", message_text.ToString());
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

void View::OnResetDialogState(CefRefPtr<CefBrowser> /*browser*/)
{
    for (auto &kv : pendingJsDialogs_) {
        if (kv.second) kv.second->Continue(false, "");
    }
    pendingJsDialogs_.clear();
}

bool View::OnFileDialog(CefRefPtr<CefBrowser> /*browser*/,
                        FileDialogMode mode,
                        const CefString & /*title*/,
                        const CefString &default_file_path,
                        const std::vector<CefString> & /*accept_filters*/,
                        const std::vector<CefString> & /*accept_extensions*/,
                        const std::vector<CefString> & /*accept_descriptions*/,
                        CefRefPtr<CefFileDialogCallback> callback)
{
    if (destroying_ || !host_) {
        if (callback) callback->Cancel();
        return true;
    }
    uint32_t serial = host_->allocSerial();
    pendingFileDialogs_[serial] = callback;
    const char *mstr = "open";
    if (mode == FILE_DIALOG_OPEN_MULTIPLE) mstr = "open_multiple";
    else if (mode == FILE_DIALOG_OPEN_FOLDER) mstr = "open_folder";
    else if (mode == FILE_DIALOG_SAVE) mstr = "save";
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "file_dialog");
    d->SetString("mode", mstr);
    d->SetString("default_file", default_file_path.ToString());
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

bool View::RunContextMenu(CefRefPtr<CefBrowser> /*browser*/,
                          CefRefPtr<CefFrame> /*frame*/,
                          CefRefPtr<CefContextMenuParams> params,
                          CefRefPtr<CefMenuModel> /*model*/,
                          CefRefPtr<CefRunContextMenuCallback> callback)
{
    if (destroying_ || !host_) {
        if (callback) callback->Cancel();
        return true;
    }
    uint32_t serial = host_->allocSerial();
    std::string linkUrl = params ? params->GetLinkUrl().ToString() : "";
    std::string selectedText = params ? params->GetSelectionText().ToString() : "";
    pendingContextMenus_[serial] = PendingContextMenu{callback, linkUrl, selectedText};
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "context_menu");
    if (params) {
        const double ez = effectiveZoom();
        d->SetInt("x", static_cast<int>(std::lround(params->GetXCoord() / ez)));
        d->SetInt("y", static_cast<int>(std::lround(params->GetYCoord() / ez)));
        d->SetString("linkUrl", linkUrl);
        d->SetString("link_url", linkUrl);
        d->SetString("src_url", params->GetSourceUrl().ToString());
        d->SetString("selectedText", selectedText);
        d->SetString("selection_text", selectedText);
        d->SetString("page_url", params->GetPageUrl().ToString());
        d->SetBool("is_editable", params->IsEditable());
    }
    if (!host_->isWayland() && host_->x11() && host_->x11()->anyMouseButtonDown()) {
        deferredUiRequests_.push_back(DeferredUiReq{serial, d});
        scheduleDeferredUiPoll();
    } else {
        host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    }
    return true;
}

bool View::OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefDownloadItem> download_item,
                            const CefString &suggested_name,
                            CefRefPtr<CefBeforeDownloadCallback> callback)
{
    if (!alive() || !host_->ipc() || !download_item) return false;
    uint32_t dlId = host_->allocDownloadId();
    uint32_t cefId = download_item->GetId();
    const std::string dlUrl = download_item->GetURL().ToString();
    const std::string origUrl = download_item->GetOriginalUrl().ToString();
    int64_t tot = download_item->GetTotalBytes();

    // Direct media downloads initiated by ECEF_CMD_MEDIA_DOWNLOAD carry a
    // pre-validated destination path and skip the interactive save prompt.
    auto directIt = pendingDirectMediaPaths_.find(dlUrl);
    if (directIt == pendingDirectMediaPaths_.end() && !origUrl.empty()) {
        directIt = pendingDirectMediaPaths_.find(origUrl);
    }
    if (directIt != pendingDirectMediaPaths_.end()) {
        std::string targetPath = std::move(directIt->second);
        pendingDirectMediaPaths_.erase(directIt);
        downloads_[dlId] = PendingDownload{dlId, cefId, nullptr, nullptr, targetPath, targetPath, false, true, 0, tot};
        cefToDlId_[cefId] = dlId;

        size_t slash = targetPath.rfind('/');
        std::string fname = (slash == std::string::npos) ? targetPath : targetPath.substr(slash + 1);

        auto d = CefDictionaryValue::Create();
        d->SetInt("id", static_cast<int>(dlId));
        d->SetString("kind", "direct");
        d->SetString("state", "progress");
        d->SetString("url", dlUrl);
        d->SetString("filename", fname);
        d->SetString("path", targetPath);
        d->SetString("mime_type", download_item->GetMimeType().ToString());
        d->SetDouble("total", static_cast<double>(tot));
        d->SetDouble("received", 0.0);
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, dlId, d, ECEF_FLAG_ESSENTIAL);
        if (callback) callback->Continue(targetPath, false);
        return true;
    }

    downloads_[dlId] = PendingDownload{dlId, cefId, callback, nullptr, "", "", false, false, 0, 0};
    cefToDlId_[cefId] = dlId;

    auto d = CefDictionaryValue::Create();
    d->SetInt("id", static_cast<int>(dlId));
    d->SetString("state", "requested");
    d->SetString("url", dlUrl);
    if (browser && browser->GetMainFrame()) {
        d->SetString("page_url", browser->GetMainFrame()->GetURL().ToString());
    }
    d->SetString("filename", suggested_name.ToString());
    d->SetString("suggested_name", suggested_name.ToString());
    d->SetString("mime_type", download_item->GetMimeType().ToString());
    d->SetDouble("total", static_cast<double>(tot));
    d->SetDouble("received", 0.0);
    host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, 0, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

void View::OnDownloadUpdated(CefRefPtr<CefBrowser> /*browser*/,
                             CefRefPtr<CefDownloadItem> download_item,
                             CefRefPtr<CefDownloadItemCallback> callback)
{
    if (!alive() || !host_->ipc() || !download_item) return;
    auto itId = cefToDlId_.find(download_item->GetId());
    if (itId == cefToDlId_.end()) return;
    uint32_t dlId = itId->second;
    auto it = downloads_.find(dlId);
    if (it == downloads_.end()) return;
    it->second.itemCb = callback;

    const char *state = "progress";
    bool essential = false;
    if (download_item->IsComplete()) {
        state = "completed";
        essential = true;
    } else if (download_item->IsCanceled() || download_item->IsInterrupted()) {
        state = "cancelled";
        essential = true;
    }

    auto d = CefDictionaryValue::Create();
    d->SetInt("id", static_cast<int>(dlId));
    d->SetString("state", state);
    d->SetString("path", download_item->GetFullPath().ToString());
    int64_t rec = download_item->GetReceivedBytes();
    int64_t tot = download_item->GetTotalBytes();
    d->SetDouble("received", static_cast<double>(rec));
    d->SetDouble("total", static_cast<double>(tot));
    if (download_item->IsComplete()) {
        it->second.completed = true;
        it->second.itemCb = nullptr;
        it->second.path = download_item->GetFullPath().ToString();
        it->second.received = rec;
        it->second.total = tot;
        cefToDlId_.erase(download_item->GetId());
        if (!it->second.targetPath.empty() && it->second.targetPath != it->second.path) {
            finishMovedDownload(dlId);
        } else if (it->second.acceptedWithPath) {
            host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, 0, d, ECEF_FLAG_ESSENTIAL);
            downloads_.erase(dlId);
        } else {
            host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, 0, d, ECEF_FLAG_ESSENTIAL);
            pruneCompletedDownloads();
        }
    } else if (essential) {
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, id_, 0, d, ECEF_FLAG_ESSENTIAL);
        cefToDlId_.erase(download_item->GetId());
        downloads_.erase(dlId);
    } else {
        host_->ipc()->sendCoalescedDict(ECEF_EVT_DOWNLOAD, id_, d, ECEF_FLAG_COALESCABLE, dlId);
    }
    if (essential && !visible_) {
        scheduleFreezeIfHidden();
    }
}

void View::finishWaylandDesktopMediaPermission(const std::string &origin,
                                               uint32_t requestedPermissions,
                                               bool desktopAudio,
                                               CefRefPtr<CefMediaAccessCallback> callback,
                                               ecef::PortalProbeResult probe)
{
    if (destroying_ || closed_ || !host_ || !browser_) {
        if (callback) callback->Cancel();
        return;
    }
    if (!probe.available) {
        const std::string hint = ecef::buildScreenCastMissingHint(
            probe.detail, nullptr, "/usr/share/xdg-desktop-portal/portals",
            host_->isWayland());
        std::fprintf(stderr,
                     "ecef-host: rejecting desktop capture on Wayland: "
                     "org.freedesktop.portal.ScreenCast unavailable (%s) -- %s\n",
                     probe.detail.c_str(), hint.c_str());
        auto ce = CefDictionaryValue::Create();
        ce->SetString("level", "error");
        ce->SetString("message", hint + " (" + probe.detail + ")");
        ce->SetString("source", "ecef-host");
        ce->SetInt("line", 0);
        host_->ipc()->sendDict(ECEF_EVT_CONSOLE, id_, 0, ce);
        auto notice = CefDictionaryValue::Create();
        notice->SetString("kind", "desktop_media_unavailable");
        notice->SetString("message", hint);
        notice->SetString("detail", probe.detail);
        host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, 0, notice, ECEF_FLAG_ESSENTIAL);
        if (callback) callback->Cancel();
        return;
    }
    uint32_t serial = host_->allocSerial();
    PendingMediaPerm perm;
    perm.callback = callback;
    perm.requestedPermissions = requestedPermissions;
    perm.isDesktop = true;
    perm.isWaylandPortal = true;
    pendingMediaPerms_[serial] = std::move(perm);

    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "desktop_media");
    d->SetBool("wayland_portal", true);
    d->SetList("screens", CefListValue::Create());
    d->SetList("windows", CefListValue::Create());
    d->SetBool("audio", desktopAudio);
    d->SetString("origin", origin);
    host_->recordPermissionOrigin(origin);
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
}

bool View::OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> /*browser*/,
                                          CefRefPtr<CefFrame> /*frame*/,
                                          const CefString &requesting_origin,
                                          uint32_t requested_permissions,
                                          CefRefPtr<CefMediaAccessCallback> callback)
{
    if (destroying_ || !host_) return false;
    std::string perm = "media";
    bool audio = (requested_permissions & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) != 0;
    bool video = (requested_permissions & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) != 0;
    bool desktopAudio = (requested_permissions & CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE) != 0;
    bool desktopVideo = (requested_permissions & CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE) != 0;
    if (desktopAudio || desktopVideo) {
        // WHY: On Wayland, Chromium's PipeWire ScreenCast capturer contacts
        // org.freedesktop.portal.Desktop asynchronously after permission is
        // granted; when the portal (or ScreenCast interface) is absent,
        // getDisplayMedia() resolves with an immediately-ended track instead of
        // rejecting.  Probe asynchronously off TID_UI so slow/stalled D-Bus
        // activation never stalls IPC/heartbeats or triggers the watchdog.
        const bool waylandCapture = ecef::waylandCaptureSession(
            host_->isWayland(),
            std::getenv("WAYLAND_DISPLAY"),
            std::getenv("XDG_SESSION_TYPE"));
        if (waylandCapture) {
            CefRefPtr<View> self(this);
            std::string origin = requesting_origin.ToString();
            CefPostTask(
                TID_FILE_USER_BLOCKING,
                new FnCefTask([self, origin = std::move(origin),
                               requested_permissions, desktopAudio,
                               callback]() {
                    ecef::PortalProbeResult probe = ecef::probeScreenCastPortal();
                    postUiTask([self, origin, requested_permissions,
                                desktopAudio, callback, probe = std::move(probe)]() mutable {
                        self->finishWaylandDesktopMediaPermission(
                            origin, requested_permissions, desktopAudio,
                            callback, std::move(probe));
                    });
                }));
            return true;
        }
        uint32_t serial = host_->allocSerial();
        PendingMediaPerm perm;
        perm.callback = callback;
        perm.requestedPermissions = requested_permissions;
        perm.isDesktop = true;
        perm.isWaylandPortal = false;

        auto d = CefDictionaryValue::Create();
        d->SetString("kind", "desktop_media");
        CefRefPtr<CefListValue> screens = CefListValue::Create();
        CefRefPtr<CefListValue> wins = CefListValue::Create();
        if (!host_->isWayland() && host_->x11()) {
            auto sc = host_->x11()->desktopScreens();
            for (size_t i = 0; i < sc.size(); ++i) {
                auto item = CefDictionaryValue::Create();
                item->SetInt("index", static_cast<int>(i));
                item->SetString("name", sc[i].name);
                item->SetString("id", sc[i].mediaId);
                screens->SetDictionary(i, item);
                perm.screenMediaIds.push_back(sc[i].mediaId);
            }
        }
        if (screens->GetSize() == 0) {
            auto item = CefDictionaryValue::Create();
            item->SetInt("index", 0);
            item->SetString("name", "Screen 1");
            item->SetString("id", "screen:-1:0");
            screens->SetDictionary(0, item);
            perm.screenMediaIds.push_back("screen:-1:0");
        }
        if (!host_->isWayland() && host_->x11()) {
            auto wl = host_->x11()->desktopWindows();
            for (size_t i = 0; i < wl.size(); ++i) {
                auto item = CefDictionaryValue::Create();
                item->SetInt("index", static_cast<int>(i));
                item->SetString("name", wl[i].name);
                item->SetString("id", wl[i].mediaId);
                wins->SetDictionary(i, item);
                perm.windowMediaIds.push_back(wl[i].mediaId);
            }
        }
        pendingMediaPerms_[serial] = std::move(perm);
        d->SetList("screens", screens);
        d->SetList("windows", wins);
        d->SetBool("audio", desktopAudio);
        d->SetString("origin", requesting_origin.ToString());
        host_->recordPermissionOrigin(requesting_origin.ToString());
        host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
        return true;
    }
    if (audio && video) {
        perm = "camera+mic";
    } else if (video) {
        perm = "camera";
    } else if (audio) {
        perm = "mic";
    }

    uint32_t serial = host_->allocSerial();
    PendingMediaPerm mediaPerm;
    mediaPerm.callback = callback;
    mediaPerm.requestedPermissions = requested_permissions;
    pendingMediaPerms_[serial] = std::move(mediaPerm);
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "permission");
    d->SetString("permission", perm);
    d->SetString("origin", requesting_origin.ToString());
    host_->recordPermissionOrigin(requesting_origin.ToString());
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

bool View::OnShowPermissionPrompt(CefRefPtr<CefBrowser> /*browser*/,
                                  uint64_t /*prompt_id*/,
                                  const CefString &requesting_origin,
                                  uint32_t requested_permissions,
                                  CefRefPtr<CefPermissionPromptCallback> callback)
{
    if (destroying_ || !host_) return false;
    // WHY: Geolocation is off by default (`ecef-enable-geolocation` nil); deny
    // without prompting Emacs unless explicitly opted in via --enable-geolocation.
    if ((requested_permissions & CEF_PERMISSION_TYPE_GEOLOCATION) &&
        !host_->geolocationEnabled()) {
        if (callback) callback->Continue(CEF_PERMISSION_RESULT_DENY);
        return true;
    }
    uint32_t serial = host_->allocSerial();
    pendingPerms_[serial] = callback;
    std::string perm = "permission";
    if (requested_permissions & CEF_PERMISSION_TYPE_GEOLOCATION) perm = "geolocation";
    else if (requested_permissions & CEF_PERMISSION_TYPE_NOTIFICATIONS) perm = "notifications";
    else if (requested_permissions & CEF_PERMISSION_TYPE_CLIPBOARD) perm = "clipboard";
    else if (requested_permissions & CEF_PERMISSION_TYPE_CAMERA_STREAM) perm = "camera";
    else if (requested_permissions & CEF_PERMISSION_TYPE_MIC_STREAM) perm = "mic";
    else if (requested_permissions & CEF_PERMISSION_TYPE_POINTER_LOCK) perm = "pointer-lock";

    if (perm == "notifications") {
        pendingNotifPermSerials_.insert(serial);
    }
    if (perm == "clipboard" || perm == "pointer-lock") {
        pendingFocusPermSerials_.insert(serial);
    }

    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "permission");
    d->SetString("permission", perm);
    d->SetString("origin", requesting_origin.ToString());
    host_->recordPermissionOrigin(requesting_origin.ToString());
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    return true;
}

namespace {

class PdfPrintCb : public CefPdfPrintCallback {
public:
    PdfPrintCb(CefRefPtr<View> view, uint32_t serial)
        : view_(std::move(view)), serial_(serial) {}

    void OnPdfPrintFinished(const CefString &path, bool ok) override {
        if (view_) {
            view_->onPdfPrintFinished(serial_, path.ToString(), ok);
        }
    }

private:
    CefRefPtr<View> view_;
    uint32_t serial_ = 0;
    IMPLEMENT_REFCOUNTING(PdfPrintCb);
};

std::string sanitizePdfFilename(const std::string &title)
{
    std::string out;
    out.reserve(title.size() + 4);
    for (unsigned char ch : title) {
        if (ch < 0x20 || ch == '/' || ch == '\\' || ch == ':') {
            out.push_back('_');
        } else {
            out.push_back(static_cast<char>(ch));
        }
    }
    while (!out.empty() && (out.front() == ' ' || out.front() == '\t' || out.front() == '.')) {
        out.erase(out.begin());
    }
    while (!out.empty() && (out.back() == ' ' || out.back() == '\t')) {
        out.pop_back();
    }
    if (out.empty()) {
        out = "page";
    }
    if (out.size() < 4 || asciiToLower(out.substr(out.size() - 4)) != ".pdf") {
        out += ".pdf";
    }
    return out;
}

} // namespace

void View::printToPdf(uint32_t serial, const std::string &path, CefRefPtr<CefDictionaryValue> opts)
{
    if (path.empty() || !alive() || !browser_ || !browser_->GetHost()) {
        onPdfPrintFinished(serial, path, false);
        return;
    }
    CefPdfPrintSettings settings;
    settings.size = sizeof(cef_pdf_print_settings_t);
    settings.landscape = (opts && opts->HasKey("landscape") && opts->GetBool("landscape")) ? 1 : 0;
    settings.print_background =
        (!opts || !opts->HasKey("print_background") || opts->GetBool("print_background")) ? 1 : 0;
    settings.scale = (opts && opts->HasKey("scale") && opts->GetDouble("scale") > 0.0)
        ? opts->GetDouble("scale") : 0.0;
    settings.paper_width =
        (opts && opts->HasKey("paper_width") && opts->GetDouble("paper_width") > 0.0)
        ? opts->GetDouble("paper_width") : 0.0;
    settings.paper_height =
        (opts && opts->HasKey("paper_height") && opts->GetDouble("paper_height") > 0.0)
        ? opts->GetDouble("paper_height") : 0.0;
    settings.prefer_css_page_size =
        (!opts || !opts->HasKey("prefer_css_page_size") || opts->GetBool("prefer_css_page_size"))
        ? 1 : 0;
    settings.margin_type = PDF_PRINT_MARGIN_DEFAULT;
    browser_->GetHost()->PrintToPDF(path, settings, new PdfPrintCb(this, serial));
}

void View::onPdfPrintFinished(uint32_t serial, const std::string &path, bool ok)
{
    if (destroying_ || !host_ || !host_->ipc()) return;
    auto d = CefDictionaryValue::Create();
    d->SetString("path", path);
    d->SetBool("ok", ok);
    host_->ipc()->sendDict(ECEF_EVT_PRINT_RESULT, id_, serial, d, ECEF_FLAG_ESSENTIAL);
}

void View::OnPrintStart(CefRefPtr<CefBrowser> /*browser*/)
{
}

void View::OnPrintSettings(CefRefPtr<CefBrowser> /*browser*/,
                           CefRefPtr<CefPrintSettings> settings,
                           bool get_defaults)
{
    if (get_defaults && settings && settings->IsValid() && !settings->IsReadOnly()) {
        settings->SetDPI(300);
        settings->SetPrinterPrintableArea(CefSize(2550, 3300), CefRect(0, 0, 2550, 3300), false);
    }
}

bool View::OnPrintDialog(CefRefPtr<CefBrowser> /*browser*/,
                         bool has_selection,
                         CefRefPtr<CefPrintDialogCallback> /*callback*/)
{
    if (destroying_ || !host_ || !host_->ipc()) return false;
    uint32_t serial = host_->allocSerial();
    pendingPrintSerials_.insert(serial);
    auto d = CefDictionaryValue::Create();
    d->SetString("kind", "print");
    d->SetString("suggested_filename", sanitizePdfFilename(lastTitle_));
    d->SetBool("has_selection", has_selection);
    d->SetString("url", lastUrl_);
    d->SetString("title", lastTitle_);
    host_->ipc()->sendDict(ECEF_EVT_UI_REQUEST, id_, serial, d, ECEF_FLAG_ESSENTIAL);
    // Cancel the native GTK/CUPS dialog immediately so window.print() never hangs
    // or pulls in CUPS; Emacs prompts and calls PrintToPDF on acceptance.
    return false;
}

bool View::OnPrintJob(CefRefPtr<CefBrowser> /*browser*/,
                      const CefString & /*document_name*/,
                      const CefString & /*pdf_file_path*/,
                      CefRefPtr<CefPrintJobCallback> /*callback*/)
{
    return false;
}

void View::OnPrintReset(CefRefPtr<CefBrowser> /*browser*/)
{
}

CefSize View::GetPdfPaperSize(CefRefPtr<CefBrowser> /*browser*/, int device_units_per_inch)
{
    const int dpi = (device_units_per_inch > 0) ? device_units_per_inch : 300;
    return CefSize(static_cast<int>(std::lround(dpi * 8.5)),
                   static_cast<int>(std::lround(dpi * 11.0)));
}

} // namespace ecef
