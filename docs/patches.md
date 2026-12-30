# Engine Patches

`ecef` carries eleven narrowly scoped patches against CEF and Chromium, each added only when no command-line flag, CEF setting, or host-side fix exists. Every patch is hashed into `BUILD-MANIFEST` and carries an explicit upstream drop condition.

---

## 1. `cef-audible-state.patch` — Track audio and playing video without intercepting sound

**What it fixes:** Hidden buffers playing audio (`<audio>`, `<video>`, Web Audio API, or WebRTC audio) or playing muted video must never be frozen when backgrounded, and the Emacs mode line needs a live audible indicator.

**Root cause:** CEF 160's `AlloyBrowserHostImpl` already observes `content::WebContentsObserver::OnAudioStateChanged(bool audible)` (including Chromium's 2-second `kRecentlyAudibleTimeout` debounce) and `MediaStartedPlaying` / `MediaStoppedPlaying`, but only wires `OnAudioStateChanged` internally to start or stop `CefAudioHandler`. CEF exposes neither passive audible state nor active media-playing state on `CefDisplayHandler`.

**Why non-patch alternatives failed:** `CefAudioHandler` captures and silences speaker output rather than observing it passively. Monkeypatching `AudioContext` or `<video>` in page world 0 is observable to sites, breaks under strict CSP, and misses WebRTC and cross-origin subframes; polling via DevTools adds continuous IPC wakeups.

**Chrome comparison and verification:** Chrome natively tracks both audible state (tab speaker icon) and active media playback to exempt playing tabs from background freezing. Verified by `tests/hidden-resources.el` across `xfwm4`, `exwm`, and EWM (`pwayl` and PGTK).

**Covered by (existing tests):** `hidden-resources`, `hidden-resources-ewm-pwayl`, `ceftests` (`AudioOutputTest.*`, `DisplayTest.*`).

**Drop condition:** Upstream CEF exposes passive audible and playing-media callbacks on `CefDisplayHandler` (check `include/cef_display_handler.h` for both `OnAudioStateChanged` and `OnMediaPlayingChanged`; see CEF Issue #4333 / PR #4335, which was not in CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` and did not cover muted video).

---

## 2. `cef-autoplay-policy.patch` — Control media autoplay per buffer instead of globally

**What it fixes:** Per-view autoplay control (`ecef-autoplay` = `'allow`, `'muted`, `'deny`). `'allow` lets media start without a prior user gesture, while `'deny` blocks unmuted autoplay across `<video autoplay>`, `HTMLMediaElement.prototype.play()`, new realms, and cross-origin iframes.

**Root cause:** CEF 160 does not expose Blink's per-`WebContents` `WebPreferences::autoplay_policy` on `CefBrowserSettings` or `CefBrowserHost`.

**Why non-patch alternatives failed:** `--autoplay-policy=no-user-gesture-required` is process-global and breaks per-view `'deny'`. `CefRequestContext::SetContentSetting(CEF_CONTENT_SETTING_TYPE_AUTOPLAY)` is ignored by Blink on desktop Linux. Wrapping `HTMLMediaElement.prototype.play` in page world 0 is observable to websites and bypassable via HTML attributes, new realms, or cross-origin frames.

**Chrome comparison and verification:** Chrome manages per-site autoplay in `WebPreferences::autoplay_policy` inside `OverrideWebPreferences`. This patch wires `CefBrowserSettings::playback_requires_gesture` and `CefBrowserHost::SetPlaybackRequiresGesture(bool)` into `ChromeContentBrowserClientCef::OverrideWebPreferences`. Verified by `tests/video.el` and `tests/yt-nav.el`.

**Covered by (existing tests):** `video`, `ceftests` (`BrowserSettingsTest.*`, `PreferenceTest.*`).

**Drop condition:** Upstream CEF exposes per-browser autoplay policy control on `CefBrowserHost` (check `include/cef_browser.h` for `SetPlaybackRequiresGesture` or `SetAutoplayPolicy`).

---

## 3. `cef-native-browser-apis.patch` — Expose WebRTC, notifications, pointer lock, and Wayland prompt focus natively

**What it fixes:** Four browser-side capabilities in Alloy / Views mode without page-world JavaScript monkeypatching or a Wayland wire proxy:

1. `CefDisplayHandler::OnWebRtcStateChanged` — exposes `content::PeerConnectionTrackerHostObserver` so active WebRTC calls and DataChannels across any frame exempt hidden buffers from freezing.
2. `CefDisplayHandler::OnWebNotification` — exposes `NotificationDisplayService::Observer` so granted Web Notifications forward title, body, tag, and origin to Emacs (`ECEF_EVT_NOTIFICATION`).
3. `CefDisplayHandler::OnPointerLockChanged` + `CefBrowserHost::UnlockPointer()` — implements `AlloyBrowserHostImpl::RequestPointerLock` / `LostPointerLock` with Aura cursor lock, preserving Blink's native `document.pointerLockElement`, `pointerlockchange`, and `event.isTrusted === true`, while allowing Emacs to unlock cleanly on `<escape>`, `M-x`, or `C-g`.
4. `CefWindowDelegate::CanDeactivate` — overrides `views::Widget::ShouldHandleNativeWidgetActivationChanged` so Wayland compositor keyboard-redirect during an `ecef` minibuffer permission prompt does not fire a spurious `window.blur` on the page (while switching to another Emacs buffer such as `*scratch*` still blurs normally).

**Why non-patch alternatives failed:** Page-world `Proxy` wrappers on `RTCPeerConnection`, `Notification`, or `requestPointerLock` are detectable by sites, fragile under CSP, miss workers/subframes, and produce untrusted (`isTrusted === false`) pointer-lock mouse events. Wayland wire proxies are brittle and break compositor invariants.

**Chrome comparison and verification:** Chrome supports all four natively (including in-process permission bubbles that do not blur the page). Verified by `tests/webrtc.el`, `tests/permissions.el`, `tests/perm-edge.el`, `tests/perm-edge-exwm.el`, `tests/ewm-perm-edge.el` (`blurs=0` on prompt, `blurs=1` on buffer switch), and `tests/mouse-ext.el`.

**Covered by (existing tests):** `webrtc`, `permissions`, `perm-edge`, `ewm-perm-edge-pwayl`, `mouse-ext`, `ceftests` (`PermissionPromptTest.*`, `LifeSpanTest.*`).

**Drop condition:** Upstream CEF exposes these four callbacks on `CefDisplayHandler`, `CefBrowserHost`, and `CefWindowDelegate` (check `include/cef_display_handler.h` for `OnWebRtcStateChanged`, `OnWebNotification`, and `OnPointerLockChanged`).

---

## 4. `cef-x11-window-destroy-order.patch` — Tear down GLX before destroying the X11 window to stop resource leaks

**What it fixes:** Closing an X11 browser view in CEF Alloy mode leaked one X11 `GLXServerIDRes` per closed view inside `ecef-helper --type=gpu-process` (measured: `+10` across 10 blank views, `+132.8` / `+21.25%` in a 60-minute `xfwm4` soak, never reclaimed on idle until GPU process exit).

**Root cause:** In `cef/libcef/browser/native/window_x11.cc`, `CefWindowX11::ProcessXEvent` handled `WM_DELETE_WINDOW` by calling `connection_->DestroyWindow({xwindow_})` *before* `AlloyBrowserHostImpl::WindowDestroyed()` (which tears down the compositor and ANGLE's `WindowSurfaceGLX` -> `glXDestroyWindow`). Once the underlying X11 `Window` is gone, Xorg/Xwayland rejects `X_GLXDestroyWindow` with `GLXBadDrawable`, leaving the `GLXServerIDRes` permanently allocated on the X server.

**Why non-patch alternatives failed:** `CefWindowX11` owns `xwindow_` inside `libcef.so` and runs `DestroyWindow` immediately on `WM_DELETE_WINDOW`. `ecef-host` already defers destroying `containerXid_` until `xwindow_` is gone, so no host-side ordering change can fix the internal destroy sequence inside `CefWindowX11`.

**Chrome comparison and verification:** Google Chrome (`--ozone-platform=x11`) does not leak `GLXServerIDRes` because it tears down the compositor and GLX surface before `XDestroyWindow`. Verified with a standalone X11/GLX C reproducer (`glxfirst` leaks 0, `winfirst` leaks 10/10) and `soak-x-resources` (`+10 -> +0` on 10-view churn, 0% growth in 60-minute soak).

**Covered by (existing tests):** `lifecycle`, `ceftests` (`OwnedWidgetShutdownTest.*`, `BrowserReuseTest.*`).

**Drop condition:** Upstream CEF tears down the compositor / calls `WindowDestroyed()` before `connection_->DestroyWindow()` in `CefWindowX11::ProcessXEvent` (check `libcef/browser/native/window_x11.cc` for `host->CloseNow()` or compositor teardown before `DestroyWindow`).

---

## 5. `chromium-angle-glx-window-check.patch` — Guard ANGLE against a closed X11 window during GPU startup

**What it fixes:** Rapidly closing a newly created X11 popup or browser view could crash `ecef-helper --type=gpu-process` with `SIGSEGV` in `rx::WindowSurfaceGLX::initialize`, stalling `TID_UI` in synchronous `DestroyCompositorFrameSink()` past the watchdog deadline.

**Root cause:** In `third_party/angle/src/libANGLE/renderer/gl/glx/WindowSurfaceGLX.cpp`, `WindowSurfaceGLX::initialize` called `XGetWindowAttributes(mDisplay, mParent, &windowAttributes)` without checking its `Status` return value and immediately dereferenced `windowAttributes.visual->visualid`. When `CefWindowX11` destroyed `xwindow_` while the GPU process was still initializing the GLX surface, `XGetWindowAttributes` failed (`BadWindow`) and left `windowAttributes.visual` uninitialized.

**Why non-patch alternatives failed:** The GPU process runs `Reshape` asynchronously relative to `CefWindowX11`'s X11 window teardown, independent of `ecef-host`'s container lifecycle.

**Chrome comparison and verification:** Confirmed upstream bug in Chromium 160's ANGLE (`getWindowDimensions()` 25 lines below in the same file already checks `XGetWindowAttributes`'s return status). This 5-line guard returns `egl::Error(EGL_BAD_NATIVE_WINDOW, ...)` cleanly. Verified by `popups@xfwm4` and `qa` teardown stress.

**Covered by (existing tests):** `popups`, `ceftests` (`OwnedWidgetShutdownTest.*`, `BrowserReuseTest.*`).

**Drop condition:** Upstream ANGLE checks `XGetWindowAttributes` status and non-null `visual` in `WindowSurfaceGLX::initialize` (check `third_party/angle/src/libANGLE/renderer/gl/glx/WindowSurfaceGLX.cpp` for `if (!XGetWindowAttributes(mDisplay, mParent, &windowAttributes)`).

---

## 6. `chromium-x11-window-click-isolation.patch` — Keep clicks in two Emacs frames from merging into a double-click

**What it fixes:** Clicking at identical window-local `(x, y)` coordinates across two distinct X11 Emacs frames within 500 ms caused Chromium to promote a single click in the second frame (or back in the first) into a double or triple click (`click_count = 2` or `3`), selecting all text in an input field.

**Root cause:** `ui::MouseEvent::GetRepeatCount` (`ui/events/event.cc`) keeps a process-global `last_click_event_` and compares window-local `location()` without checking whether the target `x11::Window` changed.

**Why non-patch alternatives failed:** Shifting X11 timestamps backward in `xcb_filter.cpp` broke Blink's `SoftNavigationHeuristics` / `PerformanceEventTiming` monotonic clock check and caused `SIGTRAP` crashes on SPAs. Mutating X11 modifier bits (`Mod3`) broke real keyboard layouts (such as Neo2's `ISO_Level5_Shift`). Perturbing `(x, y)` shifted the actual click target, and `libcef.so` does not export `ResetLastClickForTest()`.

**Chrome comparison and verification:** Google Chrome on X11 exhibits the same upstream bug when clicking matching local coordinates across two side-by-side windows within 500 ms. In `ui::CreateMouseEvent` (`ui/events/x/x11_event_translation.cc`), this patch resets `last_click_event_` whenever `kMousePressed` targets a different `x11::Window`, leaving timestamps, modifiers, and coordinates untouched. Verified by `tests/mouse-ext.el`, `tests/focus.el`, `tests/youtube-ui.el`, and `tests/yt-nav.el`.

**Covered by (existing tests):** `mouse-ext`, `focus`, `ceftests` (`MouseGestureInputTest.*`).

**Drop condition:** Upstream Chromium scopes `ui::MouseEvent::last_click_event_` by `x11::Window` (check `ui/events/x/x11_event_translation.cc` for window-scoped click tracking such as `last_press_window` / `last_click_window`).

---

## 7. `cef-thinlto-optimize-max.patch` — Match Chrome's ThinLTO optimization level on `libcef.so`

**What it fixes:** Official `ecef` builds trailed Google Chrome significantly on CPU- and graphics-bound benchmarks (Speedometer 3.1, MotionMark) and used ~10–16% more CPU during scrolling and animation despite running the same Chromium 160 source with PGO enabled.

**Root cause:** `chrome/BUILD.gn` applies Chromium's `thinlto_optimize_max` config (`-Wl,--lto-O2`) to all four main browser targets, whereas `cef/BUILD.gn` omitted it because upstream CEF builds with `use_thin_lto=false` (verified across 3,749 upstream CEF commits: zero commits mention `thinlto`). Under `is_official_build=true`, `libcef.so` therefore linked at ThinLTO's default lower optimization level.

**Why non-patch alternatives failed:** GN `args.gn` alone cannot add `//build/config/compiler:thinlto_optimize_max` to the `libcef` target inside `cef/BUILD.gn`.

**Chrome comparison and verification:** Matches `chrome/BUILD.gn` directly. A quiet interleaved 7+5 round A/B/C study showed Speedometer 3.1 +19.8% (`16.84 -> 20.18`, 7/7 wins), MotionMark 1.3.2 +31.8% (`2,710.9 -> 3,573.0`, 7/7 wins, ahead of Chrome 159's `3,491`), JetStream 3.0 +2.6% (`606.95 -> 622.48`, 5/7 wins, matching Chrome 159's `625`), warm first paint -16.4% (`43.57 -> 36.44 ms`, ahead of Chrome 159's `37.4 ms`), scroll/animation/720p-video CPU -13.9% / -16.1% / -10.1%, and 1-view/5-view PSS -9.7 / -9.2 MB.

**Covered by (existing tests):** `perf`, `lifecycle`.

**Drop condition:** Upstream `cef/BUILD.gn` adds `thinlto_optimize_max` to `libcef` when `is_official_build && use_thin_lto` (check `cef/BUILD.gn` for `thinlto_optimize_max`).

---

## 8. `cef-desktop-capture-source.patch` — Select a specific monitor or window for `getDisplayMedia()`

**What it fixes:** When a page calls `navigator.mediaDevices.getDisplayMedia()` and the user chooses a specific window or monitor in Emacs (or chooses Screen vs. Window for the Wayland `xdg-desktop-portal`), CEF ignored the selection and always captured the entire virtual desktop (`"screen:-1:0"`).

**Root cause:** CEF 160's `CefMediaAccessCallback` only exposes `Continue(allowed_permissions)` and `Cancel()`. In `cef/libcef/browser/media_access_query.cc`, `CefMediaAccessQuery::GetRequestedMediaDevices()` has no parameter for a chosen `DesktopMediaID` and unconditionally falls back to `DesktopMediaID(TYPE_SCREEN, -1)` whenever `request_.requested_video_device_ids` is empty (which is always true for `getDisplayMedia()`). It also omits `MediaStreamDevice::display_media_info`, leaving `track.getSettings().displaySurface` unset.

**Why non-patch alternatives failed:** `CefMediaAccessCallback` has no other method to supply a `DesktopMediaID`. Chromium's `--auto-select-desktop-capture-source` flag is startup-only and is not consulted by `media_access_query.cc`. Legacy `getUserMedia({video: {mandatory: {chromeMediaSourceId}}})` does not apply to real sites calling `getDisplayMedia()`, and monkeypatching `navigator.mediaDevices.getDisplayMedia` in page world 0 is observable to websites and cannot pass a `DesktopMediaID` to the browser process.

**Chrome comparison and verification:** Google Chrome natively supports per-request monitor and window selection in `getDisplayMedia()` and populates `MediaStreamDevice::display_media_info` so `MediaStreamTrack.getSettings().displaySurface` matches the chosen source. This patch adds `CefMediaAccessCallback::ContinueWithDesktopSource(allowed_permissions, desktop_media_id)` and sets `display_media_info`. Verified by `tests/screen-share-source.el` (`screen-share-source@xfwm4` and `screen-share-source@exwm`) and Wayland/Xwayland portal capture tests.

**Covered by (existing tests):** `screen-share-source`, `ceftests` (`MediaAccessTest.*`).

**Drop condition:** Upstream CEF exposes per-request `DesktopMediaID` selection on `CefMediaAccessCallback` or an equivalent `getDisplayMedia` source selector (check `include/cef_permission_handler.h` for `ContinueWithDesktopSource` or `DesktopMediaID`).

---

## 9. `chromium-vaapi-linear-x11-import.patch` — Request LINEAR VPP ARGB surfaces and guard X11 VA-API import

**What it fixes:** Hardware VA-API video playback under X11/Xwayland on Intel GPUs using `iHD_drv_video.so` (such as Meteor Lake / Gen12.5+) displayed full-frame stripes across the entire video surface in Chromium 160.

**Root cause:** Chromium 160 added `ClearVASurfaceWithVpp(*surface)` in `media/gpu/vaapi/vaapi_video_decoder.cc` and added `VaapiWrapper::SurfaceUsageHint::kVideoProcessWrite` (`VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE`) to `AllocateCustomFrame()` for `PIXEL_FORMAT_ARGB`. On Linux X11 with ANGLE/GLX (`NativePixmapSupportType::kX11Pixmap`), `VaapiImageProcessor` converts NV12 to ARGB and `NativePixmapEGLX11Binding` imports the surface via modifier-less DRI3 1.0 `PixmapFromBuffer()`. Adding `kVideoProcessWrite` caused Intel `iHD` to allocate the RGB32 VPP output surface as Tile4 (`I915_FORMAT_MOD_4_TILED`, `0x0100000000000009`) instead of linear; X11/Xwayland then sampled the tiled buffer as linear, producing full-frame stripes.

**Why non-patch alternatives failed:** Every zero-patch Chromium flag alternative broke either GL or hardware VA-API on X11: `--use-angle=gl-egl` failed with `No suitable EGL configs found`; `--use-angle=vulkan` failed every frame with `OzoneImageBacking::ProduceSkiaGanesh failed to create GL representation`; `--enable-features=Vulkan,DefaultANGLEVulkan,VulkanFromANGLE` silently disabled VA-API completely; and `--disable-accelerated-video-decode` violates default-on hardware video decode. Furthermore, Intel `media-driver` (`iHD`) ignores `VASurfaceAttribDRMFormatModifiers` in `vaCreateSurfaces` (`intel/media-driver#1993`) and only forces `TILING_NONE` (LINEAR) for RGB32 when `VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE` is absent (`media_libva_util.cpp`).

**Chrome comparison and verification:** Chrome on Linux X11 with default ANGLE/GLX hits the same `kX11Pixmap` + `VaapiImageProcessor` + DRI3 1.0 `PixmapFromBuffer()` path on Chromium 160. This patch (1) restores Chromium 158's `{SurfaceUsageHint::kGeneric}` (omitting `kVideoProcessWrite`) for `PIXEL_FORMAT_ARGB` strictly when `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` (X11 mode) while keeping `ClearVASurfaceWithVpp` intact, (2) requests `DRM_FORMAT_MOD_LINEAR` via `VASurfaceAttribDRMFormatModifiers` for `VA_RT_FORMAT_RGB32` strictly when `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` as defense in depth (zero LINEAR forcing on native Wayland or NV12/P010 decoder reference surfaces), and (3) logs the actual post-export `GetFormatModifier()` factually on both X11 and native Wayland, with an X11 runtime safety net (`ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1`) that falls back cleanly to software decode if a driver ever exports a non-linear explicit modifier. Verified by `tests/vaapi/vaapi_modifier_test.py` (both live exported `LINEAR`/implicit modifier and forced `ECEF_VAAPI_TEST_FAKE_MODIFIER=0x0100000000000009` software fallback).

**Covered by (existing tests):** `vaapi-modifier`, `video-pixels`, `hwdec-mse`, `tests/vaapi/vaapi_modifier_test.py`, `tests/vaapi/ihd_contract_test.py`.

**Drop condition:** Upstream Chromium's X11 Ozone/ANGLE path imports DMA-bufs with explicit DRM format modifiers (`EGL_EXT_image_dma_buf_import_modifiers` or DRI3 1.2 `PixmapFromBuffers` in `ui/ozone/platform/x11/native_pixmap_egl_x11_binding.cc`).

---

## 10. `chromium-x11-dri3-modifiers.patch` — DRI3 >= 1.2 `PixmapFromBuffers` with explicit DRM format modifiers on X11/Xwayland

**What it fixes:** Restores native tiled zero-copy VA-API video decode on X11/Xwayland servers supporting DRI3 >= 1.2 instead of forcing `LINEAR` VPP RGB32 output surfaces, while retaining Patch #9's `LINEAR` path and pre-frame-1 software-decode safety net as automatic fallbacks.

**Root cause:** `ui/ozone/platform/x11/native_pixmap_egl_x11_binding.cc` (`gl::XPixmapFromNativePixmap`) calls DRI3 1.0 `PixmapFromBuffer` (1 plane, offset 0, no modifier), even though `ui/gfx/x/generated_protos/dri3.{h,cc}` already generates DRI3 1.2 `Dri3::PixmapFromBuffers` and `Dri3::GetSupportedModifiers`, and Xorg (>= 1.20) / Xwayland (>= 21.1) + Mesa GLX DRI3 (`xcb_dri3_buffers_from_pixmap`) natively import explicit modifiers.

**Fix and fallback ladder:**
1. `OzonePlatformX11::InitializeGPU()` probes `Dri3::QueryVersion(1, 2)` and `Dri3::GetSupportedModifiers(24/32, 32)` once on the GPU main thread and exposes thread-safe read-only `SupportsX11Dri3Modifiers()`, `IsX11Dri3ModifierSupported()`, and the atomic `LatchX11Dri3LinearFallback()` / `IsX11Dri3LinearFallbackLatched()` virtuals on `OzonePlatform`.
2. When DRI3 >= 1.2 is available (and `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` / `ECEF_VAAPI_TEST_FORCE_DRI3_10=1` are not set), `VaapiVideoDecoder::AllocateCustomFrame()` keeps upstream `{kGeneric, kVideoProcessWrite}` (native tiled) and `XPixmapFromNativePixmap()` imports explicit modifiers via `Dri3::PixmapFromBuffers` (leaving `DRM_FORMAT_MOD_INVALID` + 1 plane + offset 0 on existing DRI3 1.0 `PixmapFromBuffer`).
3. If a modifier is not advertised by `GetSupportedModifiers` (or `PixmapFromBuffers` fails, or `ECEF_VAAPI_TEST_FAIL_DRI3_MODIFIER=1` is set), the decoder calls `LatchX11Dri3LinearFallback()` and immediately re-allocates the frame via Patch #9's `LINEAR` path (with Patch #9's pre-frame-1 `sw-fallback` safety net still active), surfacing the fallback reason in `ECEF_EVT_DIAG` and `M-x ecef-info` without displaying black frames or stripes.

**Verification:** `tests/vaapi/ihd_contract_test.py`, `tests/vaapi/dri3_pixmap_test.cpp` (real GBM BO with explicit `DRM_FORMAT_MOD_LINEAR` -> `xcb_dri3_pixmap_from_buffers` -> 4-quadrant RGB pixel readback), `tests/vaapi/vaapi_modifier_test.py` (DRI3 1.2 default, forced DRI3 1.0 fallback, forced `PixmapFromBuffers` failure fallback, and forced Tile4 software fallback), `tests/wayland-xwayland-session.sh`, and real-hardware Intel verification.

**Covered by (existing tests):** `vaapi-modifier`, `video-pixels`, `tests/vaapi/vaapi_modifier_test.py`, `tests/vaapi/ihd_contract_test.py`, `tests/vaapi/dri3_pixmap_test.cpp`.

**Drop condition:** Upstream Chromium Ozone/X11 imports explicit DRM format modifiers by default via DRI3 1.2 `PixmapFromBuffers` + `GetSupportedModifiers` (check `ui/ozone/platform/x11/native_pixmap_egl_x11_binding.cc`) or EGL DMA-BUF import.

---

## 11. `chromium-skip-empty-video-frame-on-page-hide.patch` — Preserve in-viewport video frames on occluded Wayland surfaces

**What it fixes:** Under EWM / Wayland with `WaylandWindowOcclusion`, switching away from a tab playing HTML5 `<video>` (such as YouTube) for more than 500 ms and switching back flashed the video rectangle blank (revealing the page or container CSS background while the surrounding DOM remained intact) for 1–2 frames (~16–50 ms).

**Root cause:** `WaylandWindowOcclusion` maps `xdg_toplevel::State::Suspended` to `PlatformWindowOcclusionState::kOccluded` -> `WebContents` `Visibility::OCCLUDED` -> `VideoFrameSubmitter::SetIsPageVisible(false)` while `ui::Compositor` remains visible (`NativeOcclusionAffectsVisibility()` is Windows-only). Exactly 500 ms later, `VideoFrameSubmitter::UpdateSubmissionState()`'s `empty_frame_timer_` calls `SubmitEmptyFrame()` with `viz::BeginFrameAck::CreateManualAckWithDamage()`. Because `ui::Compositor` is still visible, Viz aggregates the empty video surface and `WaylandFrameManager` commits a new `wl_buffer` with `damage(<video rect>)` onto the suspended `wl_surface`, overwriting the video box with the container background. On switch-back, the compositor displays that buffer until Chromium's un-suspend repaint arrives.

**Why non-patch alternatives failed:** No upstream Chromium flag gates `VideoFrameSubmitter::SubmitEmptyFrame()`. Disabling `WaylandWindowOcclusion` eliminates the flash but breaks `document.visibilityState = "hidden"`, `rAF` stopping, and background throttling. No CEF host API suppresses `SubmitEmptyFrame()`, and hiding `CefBrowserView` causes the `#f6f5f4` full-window flash. Deferring Wayland commits or toggling `ui::Compositor::SetVisible(false)` while suspended still lets `SubmitEmptyFrame()` replace Viz's video surface at +500 ms, leaving an un-suspend race before the renderer's async `SubmitSingleFrame()` IPC arrives.

**Chrome comparison and verification:** Google Chrome 159 on the same EWM compositor shows 0/20 flashes on a local barcoded `<video>` page and 0/5 on YouTube (Chrome 159 does not yet enable `WaylandWindowOcclusion`), and internal Chrome tab switches detach hidden tabs from the active `ui::Compositor` (0/4 flashes on YouTube). This patch adds `BASE_FEATURE(kSubmitEmptyVideoFrameWhenPageHidden, FEATURE_ENABLED_BY_DEFAULT)` in `third_party/blink/renderer/platform/graphics/video_frame_submitter.cc` and skips `SubmitEmptyFrame()` when `!is_page_visible_ && is_surface_visible_` and the feature is disabled (disabled by `ecef-host` on Wayland in `host/chromium_flags.h`). Offscreen scrolled videos (`!is_surface_visible_`) still evict, `SetNeedsBeginFrame(false)` and `WebMediaPlayerImpl` background pause / 10 s track-disable still throttle hidden CPU, and retained GPU memory is bounded to at most 1 last `VideoFrame` per in-viewport `<video>` while occluded.

**Covered by (existing tests):** `ewm-real-pwayl` (`ewm-tab-bar-video-switch-no-flash`), `hidden-resources-ewm-pwayl`, `ecef-chromium-flags-test`, upstream `blink_platform_unittests` (`VideoFrameSubmitter*`).

**Rebase note for CEF bumps:** Small 2-hunk patch on `third_party/blink/renderer/platform/graphics/video_frame_submitter.cc` (feature declaration + 4-line guard in `SubmitEmptyFrameIfNeeded()`). Re-verify `SubmitEmptyFrameIfNeeded()` still checks `is_page_visible_` / `is_surface_visible_`.

**Drop condition:** Upstream Chromium avoids overwriting an occluded/suspended Wayland surface's video quad with an empty frame (or exposes a built-in flag/mechanism to preserve the last in-viewport video frame while occluded).
