// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "desktop_portal.h"
#include "media_sniffer.h"
#include "include/cef_client.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_dialog_handler.h"
#include "include/cef_display_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_find_handler.h"
#include "include/cef_focus_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_permission_handler.h"
#include "include/cef_print_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/views/cef_browser_view.h"
#include "include/views/cef_window.h"

#include <X11/Xlib.h>
#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace ecef {

inline std::string asciiToLower(std::string s)
{
    for (char &ch : s) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return s;
}

// Thread-safe User-Agent store jointly owned by Host and each View so
// View::OnBeforeResourceLoad on TID_IO never touches raw Host*.
struct UserAgentStore {
    mutable std::mutex mu;
    std::string profileUserAgent;
    std::unordered_map<std::string, std::string> siteUserAgents;
    std::atomic<bool> hasSiteUa{false};
    std::atomic<bool> hasAnyUa{false};

    void setProfileUserAgent(const std::string &ua) {
        std::lock_guard<std::mutex> lk(mu);
        profileUserAgent = ua;
        hasAnyUa.store(!profileUserAgent.empty() || !siteUserAgents.empty(),
                       std::memory_order_release);
    }

    void setSiteUserAgent(const std::string &host, const std::string &ua) {
        const std::string key = asciiToLower(host);
        std::lock_guard<std::mutex> lk(mu);
        if (ua.empty()) {
            siteUserAgents.erase(key);
        } else {
            siteUserAgents[key] = ua;
        }
        hasSiteUa.store(!siteUserAgents.empty(), std::memory_order_release);
        hasAnyUa.store(!profileUserAgent.empty() || !siteUserAgents.empty(),
                       std::memory_order_release);
    }

    bool hasSiteUserAgents() const { return hasSiteUa.load(std::memory_order_acquire); }
    bool hasAnyUserAgent() const { return hasAnyUa.load(std::memory_order_acquire); }

    std::string resolveUserAgent(const std::string &urlHost, const std::string &viewUa) const {
        if (viewUa.empty() && !hasAnyUa.load(std::memory_order_acquire)) {
            return {};
        }
        std::lock_guard<std::mutex> lk(mu);
        if (!urlHost.empty() && !siteUserAgents.empty()) {
            auto it = siteUserAgents.find(urlHost);
            if (it != siteUserAgents.end() && !it->second.empty()) {
                return it->second;
            }
        }
        if (!viewUa.empty()) return viewUa;
        return profileUserAgent;
    }
};

class Host;

struct InitialPlacement {
    Window parent = None;
    Window outer = None;
    int x = 0;
    int y = 0;
    int w = 800;
    int h = 600;
    bool hasGeom = false;
    bool visible = false;
};

class View : public CefClient,
             public CefLifeSpanHandler,
             public CefDisplayHandler,
             public CefLoadHandler,
             public CefKeyboardHandler,
             public CefFocusHandler,
             public CefRequestHandler,
             public CefResourceRequestHandler,
             public CefFindHandler,
             public CefJSDialogHandler,
             public CefDialogHandler,
             public CefContextMenuHandler,
             public CefDownloadHandler,
             public CefPermissionHandler,
             public CefPrintHandler {
public:
    View(uint32_t id, Host *host, bool toplevel);
    ~View() override;

    bool init(const std::string &initialUrl, const InitialPlacement &placement = {});
    bool preparePopup();
    void reportPopupWindow();

    uint32_t id() const { return id_; }
    Window containerXid() const { return containerXid_; }
    Window browserXid() const { return browserXid_; }
    Window browserChildXid() const { return browserChildXid_; }
    void setBrowserChildXid(Window win);
    Window parentXid() const { return parentXid_; }
    Window outerXid() const { return outerXid_; }
    bool isToplevel() const { return toplevel_; }
    bool isVisible() const { return visible_; }
    bool isAwaitingFirstPaint() const { return awaitingFirstPaint_; }
    bool isDeferredHide() const { return deferredHide_; }
    void finishDeferredHide();
    void finishFirstPaintWait(uint32_t token);
    void onXSettingsRefreshTimeout(uint32_t token);
    bool isFocused() const { return focused_; }
    bool isPendingBlur() const { return pendingBlur_; }
    bool isClosed() const { return closed_; }
    double scale() const { return scale_; }
    const std::string &bridgeToken() const { return bridgeToken_; }
    bool isHoldingFocusForPermission() const { return !pendingFocusPermSerials_.empty() || holdFocus_; }
    CefRefPtr<View> takePendingDevToolsView() {
        CefRefPtr<View> v = std::move(pendingDevToolsView_);
        pendingDevToolsView_ = nullptr;
        return v;
    }
    void setHoldFocus(bool hold);
    bool shouldSuppressBrowserFocusOut(int mode, int detail) const;
    void reassertBrowserFocus();
    bool handleBrowserX11KeyPress(unsigned int keycode, unsigned int x11State);
    bool handleBrowserX11KeyRelease() const;

    // Commands from Host (all on TID_UI)
    bool alive() const { return !destroying_ && !closed_ && host_ != nullptr; }
    void destroy();
    void detachHost() { destroying_ = true; host_ = nullptr; }
    void reparent(Window parentXid, Window outerXid, uint32_t serial = 0);
    void resize(int x, int y, int w, int h);
    void setVisible(bool visible);
    void setFocus(bool focused, bool returnFocus = true, uint32_t serial = 0);
    void loadUrl(const std::string &url);
    void navigate(const std::string &action);
    void setZoom(double factor);
    void setScale(double scale);
    void onXSettingsChanged();
    void findText(const std::string &query, bool backward, bool caseSensitive);
    void execJs(uint32_t serial, const std::string &code, uint32_t world);
    void userScript(const std::string &op, const std::string &source, uint32_t world,
                    const std::string &point, bool subframes);
    void click(double x, double y, int button = 1);
    void pointerMove(double x, double y);
    void wheel(double x, double y, double dx, double dy);
    void setAudioMuted(bool muted);
    void setPlaybackRequiresGesture(bool required);
    void setUserAgent(const std::string &ua);
    void refreshUserAgent();
    void setJavascriptEnabled(bool enabled);
    void setConsoleLogEnabled(bool enabled) { consoleLogEnabled_ = enabled; }
    void toggleDevTools(const std::string &action, int x = 0, int y = 0);
    void markBrowserCreating() { browserCreating_ = true; }
    void clipboard(const std::string &text, bool paste);
    void printToPdf(uint32_t serial, const std::string &path,
                    CefRefPtr<CefDictionaryValue> opts = nullptr);
    void onPdfPrintFinished(uint32_t serial, const std::string &path, bool ok);
    void handleUiReply(uint32_t serial, bool accepted, CefRefPtr<CefValue> value, bool reset = false);
    void finishWaylandDesktopMediaPermission(const std::string &origin,
                                             uint32_t requestedPermissions,
                                             bool desktopAudio,
                                             CefRefPtr<CefMediaAccessCallback> callback,
                                             ecef::PortalProbeResult probe);
    bool handleDownloadAction(uint32_t dlId, const std::string &action, const std::string &path);
    void captureScreenshot(const std::string &path, std::function<void(bool)> done);
    std::vector<SniffedMedia> sniffedMediaSnapshot() const { return mediaList_.snapshot(); }
    const std::string &lastTitle() const { return lastTitle_; }
    CefRefPtr<CefRequestContext> requestContext() const;
    std::string effectiveUserAgentForUrl(const std::string &url) const;
    void startDirectMediaDownload(const std::string &url, const std::string &outputPath);

    // X11 / Wayland events forwarded from Host / WindowDelegate
    void onX11Configure(int w, int h);
    void onX11ButtonPress(unsigned int button);
    void onX11FocusIn(int detail);
    void onX11FocusOut(int mode, int detail, unsigned long serial);
    void onX11Mapped();
    void onX11Unmapped();
    void onX11FrameProperty(Atom atom, bool deleted);
    void flushDeferredUiRequests();
    void onX11CloseRequest();
    void onHeartbeatTick();
    void onTitleThrottleTimeout(uint32_t token);
    void onFreezeTimeout(uint32_t gen);
    void onWaylandWindowCreated(CefRefPtr<CefWindow> window);
    void onWaylandWindowDestroyed();
    void onWaylandActivationChanged(bool active);
    void refocusWaylandWebContentsIfNeeded();
    void onWaylandScaleMayHaveChanged();
    bool onWaylandCanClose();

    // CefClient
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
    CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
    CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
    CefRefPtr<CefDialogHandler> GetDialogHandler() override { return this; }
    CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
    CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
    CefRefPtr<CefPrintHandler> GetPrintHandler() override { return this; }
    bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                  CefRefPtr<CefFrame> frame,
                                  CefProcessId source_process,
                                  CefRefPtr<CefProcessMessage> message) override;

    // CefLifeSpanHandler
    bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       int popup_id,
                       const CefString &target_url,
                       const CefString &target_frame_name,
                       cef_window_open_disposition_t target_disposition,
                       bool user_gesture,
                       const CefPopupFeatures &popupFeatures,
                       CefWindowInfo &windowInfo,
                       CefRefPtr<CefClient> &client,
                       CefBrowserSettings &settings,
                       CefRefPtr<CefDictionaryValue> &extra_info,
                       bool *no_javascript_access) override;
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
    bool DoClose(CefRefPtr<CefBrowser> browser) override;
    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;

    // CefDisplayHandler
    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override;
    void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                         const CefString &url) override;
    void OnStatusMessage(CefRefPtr<CefBrowser> browser, const CefString &value) override;
    bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                          cef_log_severity_t level,
                          const CefString &message,
                          const CefString &source,
                          int line) override;
    void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override;
    void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser, bool fullscreen) override;
    void OnMediaAccessChange(CefRefPtr<CefBrowser> browser,
                             bool has_video_access,
                             bool has_audio_access) override;
    void OnAudioStateChanged(CefRefPtr<CefBrowser> browser, bool audible) override;
    void OnMediaPlayingChanged(CefRefPtr<CefBrowser> browser, bool playing) override;
#ifdef CEF_HAS_NATIVE_BROWSER_APIS
    void OnWebRtcStateChanged(CefRefPtr<CefBrowser> browser, bool active) override;
    void OnWebNotification(CefRefPtr<CefBrowser> browser,
                           const CefString &title,
                           const CefString &body,
                           const CefString &tag,
                           const CefString &origin) override;
    void OnPointerLockChanged(CefRefPtr<CefBrowser> browser, bool locked) override;
#endif

    // CefLoadHandler
    void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                     TransitionType transition_type) override;
    void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                   int httpStatusCode) override;
    void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode, const CefString &errorText,
                     const CefString &failedUrl) override;

    // CefKeyboardHandler
    bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent &event,
                       CefEventHandle os_event, bool *is_keyboard_shortcut) override;

    // CefFocusHandler
    bool OnSetFocus(CefRefPtr<CefBrowser> browser, FocusSource source) override;
    void OnGotFocus(CefRefPtr<CefBrowser> browser) override;

    // CefRequestHandler
    bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefRequest> request,
                        bool user_gesture,
                        bool is_redirect) override;
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        CefRefPtr<CefRequest> /*request*/,
        bool /*is_navigation*/,
        bool /*is_download*/,
        const CefString & /*request_initiator*/,
        bool & /*disable_default_handling*/) override { return this; }
    bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          const CefString &target_url,
                          cef_window_open_disposition_t target_disposition,
                          bool user_gesture) override;
    bool GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                            const CefString &origin_url,
                            bool isProxy,
                            const CefString &host,
                            int port,
                            const CefString &realm,
                            const CefString &scheme,
                            CefRefPtr<CefAuthCallback> callback) override;
    bool OnCertificateError(CefRefPtr<CefBrowser> browser,
                            cef_errorcode_t cert_error,
                            const CefString &request_url,
                            CefRefPtr<CefSSLInfo> ssl_info,
                            CefRefPtr<CefCallback> callback) override;
    void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                   TerminationStatus status,
                                   int error_code,
                                   const CefString &error_string) override;

    // CefResourceRequestHandler
    ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                     CefRefPtr<CefFrame> frame,
                                     CefRefPtr<CefRequest> request,
                                     CefRefPtr<CefCallback> callback) override;
    bool OnResourceResponse(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefRequest> request,
                            CefRefPtr<CefResponse> response) override;
    void OnProtocolExecution(CefRefPtr<CefBrowser> browser,
                             CefRefPtr<CefFrame> frame,
                             CefRefPtr<CefRequest> request,
                             bool &allow_os_execution) override;

    // CefFindHandler
    void OnFindResult(CefRefPtr<CefBrowser> browser,
                      int identifier,
                      int count,
                      const CefRect &selectionRect,
                      int activeMatchOrdinal,
                      bool finalUpdate) override;

    // CefJSDialogHandler
    bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                    const CefString &origin_url,
                    JSDialogType dialog_type,
                    const CefString &message_text,
                    const CefString &default_prompt_text,
                    CefRefPtr<CefJSDialogCallback> callback,
                    bool &suppress_message) override;
    bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                              const CefString &message_text,
                              bool is_reload,
                              CefRefPtr<CefJSDialogCallback> callback) override;
    void OnResetDialogState(CefRefPtr<CefBrowser> browser) override;

    // CefDialogHandler
    bool OnFileDialog(CefRefPtr<CefBrowser> browser,
                      FileDialogMode mode,
                      const CefString &title,
                      const CefString &default_file_path,
                      const std::vector<CefString> &accept_filters,
                      const std::vector<CefString> &accept_extensions,
                      const std::vector<CefString> &accept_descriptions,
                      CefRefPtr<CefFileDialogCallback> callback) override;

    // CefContextMenuHandler
    bool RunContextMenu(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefContextMenuParams> params,
                        CefRefPtr<CefMenuModel> model,
                        CefRefPtr<CefRunContextMenuCallback> callback) override;

    // CefDownloadHandler
    bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefDownloadItem> download_item,
                          const CefString &suggested_name,
                          CefRefPtr<CefBeforeDownloadCallback> callback) override;
    void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefDownloadItem> download_item,
                           CefRefPtr<CefDownloadItemCallback> callback) override;

    // CefPermissionHandler
    bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser,
                                        CefRefPtr<CefFrame> frame,
                                        const CefString &requesting_origin,
                                        uint32_t requested_permissions,
                                        CefRefPtr<CefMediaAccessCallback> callback) override;
    bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser,
                                uint64_t prompt_id,
                                const CefString &requesting_origin,
                                uint32_t requested_permissions,
                                CefRefPtr<CefPermissionPromptCallback> callback) override;

    // CefPrintHandler
    void OnPrintStart(CefRefPtr<CefBrowser> browser) override;
    void OnPrintSettings(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefPrintSettings> settings,
                         bool get_defaults) override;
    bool OnPrintDialog(CefRefPtr<CefBrowser> browser,
                       bool has_selection,
                       CefRefPtr<CefPrintDialogCallback> callback) override;
    bool OnPrintJob(CefRefPtr<CefBrowser> browser,
                    const CefString &document_name,
                    const CefString &pdf_file_path,
                    CefRefPtr<CefPrintJobCallback> callback) override;
    void OnPrintReset(CefRefPtr<CefBrowser> browser) override;
    CefSize GetPdfPaperSize(CefRefPtr<CefBrowser> browser,
                            int device_units_per_inch) override;

    void onDevToolsResult(int msgId, bool success, const void *result, size_t resultSize);
    void onDevToolsDetached();
    void onEscapeModalTimeout(uint32_t token);
    void finishPendingBlur(uint32_t token);

private:
    struct PendingJs {
        uint32_t serial = 0;
        std::string code;
        uint32_t world = 0;
        bool retried = false;
    };

    struct UserScriptEntry {
        std::string source;
        uint32_t world = 0;
        std::string point;
        bool subframes = false;
    };

    struct PendingDownload {
        uint32_t dlId = 0;
        uint32_t cefId = 0;
        CefRefPtr<CefBeforeDownloadCallback> beforeCb;
        CefRefPtr<CefDownloadItemCallback> itemCb;
        std::string path;
        std::string targetPath;
        bool completed = false;
        bool acceptedWithPath = false;
        int64_t received = 0;
        int64_t total = 0;
    };

    void syncBrowserGeometry();
    unsigned long focusBrowserWindow(bool syncAfter = false);
    void flushPendingWindowTitle();
    void finishMovedDownload(uint32_t dlId);
    void pruneCompletedDownloads();
    double effectiveZoom() const;
    void applyZoom(bool force = false);
    void hideX11ContainerNow();
    void cancelFirstPaintWait();
    void flushPendingJs();
    void pushUserScriptsToRenderer();
    void seedIsolatedUserScripts();
    void scheduleHeartbeat();
    bool hasPendingUiRequests() const;
    bool hasActiveDownloads() const;
    bool canFreeze() const;
    void scheduleFreezeIfHidden();
    void resumeFromFreeze();
    void applyEffectiveVisibility();
    void scheduleDeferredUiPoll();
    void rejectAllPending();
    void ensureDevToolsObserver();
    void applyUserAgentOverride(const std::string &url);
    void applyJavascriptEnabled();
    int sendDevTools(const std::string &method,
                     CefRefPtr<CefDictionaryValue> params,
                     std::function<void(bool, CefRefPtr<CefDictionaryValue>)> cb,
                     bool parseResult = true);
    void ensureIsolatedWorld();
    void evalIsolatedJs(uint32_t serial, const std::string &code, bool retried = false);
    bool handleEscapeUnfocus();
    void onEscapeModalResult(uint32_t token, bool modal);
    void forwardX11KeyEvent(const CefKeyEvent &event);
    void releasePointerLock(bool silentError = true);

    uint32_t id_ = 0;
    Host *host_ = nullptr;
    std::shared_ptr<UserAgentStore> uaStore_;
    bool toplevel_ = false;
    bool browserCreating_ = false;
    bool destroying_ = false;
    bool wmCloseRequested_ = false;
    bool closed_ = false;

    Window containerXid_ = None;
    Window browserXid_ = None;
    Window browserChildXid_ = None;
    Window parentXid_ = None;
    Window outerXid_ = None;

    int x_ = 0;
    int y_ = 0;
    int w_ = 800;
    int h_ = 600;
    bool visible_ = false;
    bool lispVisible_ = false;
    bool wmIconic_ = false;
    bool netHidden_ = false;
    bool focused_ = false;
    bool settingFocus_ = false;
    bool x11Focused_ = false;
    bool forwardingKeys_ = false;
    bool pendingClickFocus_ = false;
    bool pointerLocked_ = false;
    bool fullscreen_ = false;
    bool hasEffectiveVisible_ = false;
    bool hasLastZoomLevel_ = false;
    double lastZoomLevel_ = 0.0;
    double zoom_ = 1.0;
    double scale_ = 0.0;
    unsigned long lastFocusSeq_ = 0;
    uint32_t focusSerial_ = 0;

    bool pendingBlur_ = false;
    bool pendingHideAfterBlur_ = false;
    bool pendingHideForceBrowserView_ = false;
    bool waylandNeedsWebContentsRefocus_ = false;
    bool waylandBrowserViewHidden_ = false;
    bool awaitingFirstPaint_ = false;
    bool hasLoadedOnce_ = false;
    bool deferredHide_ = false;
    uint32_t paintWaitToken_ = 0;
    uint32_t xsettingsToken_ = 0;
    bool blurReturnFocus_ = true;
    uint32_t blurToken_ = 0;

    bool escapeCheckInFlight_ = false;
    uint32_t escapeCheckToken_ = 0;
    bool pendingEscape_ = false;
    bool sawEscapeRelease_ = false;
    bool suppressNextEscapeRelease_ = false;
    int64_t suppressClickFocusUntilUs_ = 0;
    struct DeferredUiReq {
        uint32_t serial = 0;
        CefRefPtr<CefDictionaryValue> dict;
    };
    std::vector<DeferredUiReq> deferredUiRequests_;
    bool deferredUiPollScheduled_ = false;
    int deferredUiPollTicks_ = 0;

    int rendererPid_ = 0;
    std::string rendererPidNs_;
    int hbIntervalMs_ = 5000;
    int hbMissMax_ = 3;
    int hbMisses_ = 0;
    int hbToken_ = 0;
    bool hbPending_ = false;
    bool hbRunning_ = false;
    bool unresponsiveKilled_ = false;
    // Match Chrome's ~5 min background-tab freeze delay (tests/lifecycle.el).
    int freezeDelayMs_ = 300000;
    uint32_t freezeGen_ = 0;
    bool frozen_ = false;
    bool isLoading_ = false;
    bool audible_ = false;
    bool hasPlayingMedia_ = false;
    bool hasMediaCapture_ = false;
    bool audioMuted_ = false;
    int playbackRequiresGesture_ = -1;
    bool notifGranted_ = false;
    bool hasActiveRtc_ = false;
    bool forwardingEscape_ = false;
    std::string bridgeToken_;

    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<CefBrowserView> browserView_;
    CefRefPtr<CefWindow> cefWindow_;
    std::string pairToken_;
    std::string pendingWaylandTitle_;
    std::string pendingWinTitle_;
    std::string lastWinTitle_;
    bool hasPendingWinTitle_ = false;
    bool titleThrottleActive_ = false;
    uint32_t titleThrottleToken_ = 0;
    bool waylandTitleReady_ = false;
    bool hasLastTitle_ = false;
    std::string lastTitle_;
    bool hasLastUrl_ = false;
    std::string lastUrl_;
    bool hasLastStatus_ = false;
    std::string lastStatus_;
    int lastProgress_ = -1;
    std::string pendingUrl_;
    std::string viewUserAgent_;
    std::string appliedUserAgent_;
    mutable std::mutex viewUaMu_;
    std::atomic<bool> hasViewUa_{false};
    bool jsEnabled_ = true;
    bool consoleLogEnabled_ = false;
    bool jsSettingInFlight_ = false;
    std::string lastMainFrameNavUrl_;
    std::string lastExternalSchemeUrl_;
    int64_t lastExternalSchemeUs_ = 0;
    std::string pendingReloadAfterJs_;
    std::vector<PendingJs> pendingJs_;
    std::vector<PendingJs> pendingIsoJs_;
    std::vector<UserScriptEntry> userScripts_;

    struct DevToolsCb {
        std::function<void(bool, CefRefPtr<CefDictionaryValue>)> cb;
        bool parseResult = true;
    };

    // Unified DevTools Protocol observer for isolated-world JS, screenshots, settings
    CefRefPtr<CefRegistration> devToolsReg_;
    int nextDevToolsId_ = 1;
    std::unordered_map<int, DevToolsCb> devToolsCbs_;
    int isolatedCtxId_ = 0;
    int isoWorldSeededCtxId_ = 0;
    bool creatingIsoWorld_ = false;

    struct PendingPicker {
        int pickId = 0;
        CefRefPtr<CefFrame> frame;
    };

    struct PendingContextMenu {
        CefRefPtr<CefRunContextMenuCallback> cb;
        std::string linkUrl;
        std::string selectedText;
    };

    struct PendingMediaPerm {
        CefRefPtr<CefMediaAccessCallback> callback;
        uint32_t requestedPermissions = 0;
        bool isDesktop = false;
        bool isWaylandPortal = false;
        std::vector<std::string> screenMediaIds;
        std::vector<std::string> windowMediaIds;
    };

    // Pending UI requests keyed by protocol serial
    std::unordered_map<uint32_t, CefRefPtr<CefJSDialogCallback>> pendingJsDialogs_;
    std::unordered_map<uint32_t, CefRefPtr<CefFileDialogCallback>> pendingFileDialogs_;
    std::unordered_map<uint32_t, PendingContextMenu> pendingContextMenus_;
    std::unordered_map<uint32_t, PendingMediaPerm> pendingMediaPerms_;
    std::unordered_map<uint32_t, CefRefPtr<CefPermissionPromptCallback>> pendingPerms_;
    std::unordered_set<uint32_t> pendingFocusPermSerials_;
    bool holdFocus_ = false;
    uint64_t holdFocusToken_ = 0;
    CefRefPtr<View> pendingDevToolsView_;
    std::unordered_set<uint32_t> pendingNotifPermSerials_;
    std::unordered_map<uint32_t, CefRefPtr<CefAuthCallback>> pendingAuths_;
    std::unordered_map<uint32_t, CefRefPtr<CefCallback>> pendingCerts_;
    std::unordered_map<uint32_t, PendingPicker> pendingPickers_;
    std::unordered_set<uint32_t> pendingPrintSerials_;

    // Downloads keyed by our dlId, plus cef download ID -> dlId
    std::unordered_map<uint32_t, PendingDownload> downloads_;
    std::unordered_map<uint32_t, uint32_t> cefToDlId_;
    std::unordered_map<std::string, std::string> pendingDirectMediaPaths_;

    // Thread-safe sniffed media list (written on TID_IO, read/cleared on TID_UI)
    MediaSnifferList mediaList_;

    IMPLEMENT_REFCOUNTING(View);
};

} // namespace ecef
