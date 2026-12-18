# Engine Patches

`ecef` carries eight narrowly scoped patches against CEF and Chromium, each added only when no command-line flag, CEF setting, or host-side fix exists. Every patch is hashed into `BUILD-MANIFEST` and carries an explicit upstream drop condition.

---

## 1. `cef-audible-state.patch` — Track audio and playing video without intercepting sound

**What it fixes:** Hidden buffers playing audio (`<audio>`, `<video>`, Web Audio API, or WebRTC audio) or playing muted video must never be frozen when backgrounded, and the Emacs mode line needs a live audible indicator.

**Root cause:** CEF 160's `AlloyBrowserHostImpl` already observes `content::WebContentsObserver::OnAudioStateChanged(bool audible)` (including Chromium's 2-second `kRecentlyAudibleTimeout` debounce) and `MediaStartedPlaying` / `MediaStoppedPlaying`, but only wires `OnAudioStateChanged` internally to start or stop `CefAudioHandler`. CEF exposes neither passive audible state nor active media-playing state on `CefDisplayHandler`.

**Why non-patch alternatives failed:** `CefAudioHandler` captures and silences speaker output rather than observing it passively. Monkeypatching `AudioContext` or `<video>` in page world 0 is observable to sites, breaks under strict CSP, and misses WebRTC and cross-origin subframes; polling via DevTools adds continuous IPC wakeups.

**Chrome comparison and verification:** Chrome natively tracks both audible state (tab speaker icon) and active media playback to exempt playing tabs from background freezing. Verified by `tests/hidden-resources.el` across `xfwm4`, `exwm`, and EWM (`pwayl` and PGTK).

**Drop condition:** Upstream CEF exposes passive audible and playing-media callbacks on `CefDisplayHandler` (see CEF Issue #4333 / PR #4335, which was not in CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` and did not cover muted video).

---

## 2. `cef-autoplay-policy.patch` — Control media autoplay per buffer instead of globally

**What it fixes:** Per-view autoplay control (`ecef-autoplay` = `'allow`, `'muted`, `'deny`). `'allow` lets media start without a prior user gesture, while `'deny` blocks unmuted autoplay across `<video autoplay>`, `HTMLMediaElement.prototype.play()`, new realms, and cross-origin iframes.

**Root cause:** CEF 160 does not expose Blink's per-`WebContents` `WebPreferences::autoplay_policy` on `CefBrowserSettings` or `CefBrowserHost`.

**Why non-patch alternatives failed:** `--autoplay-policy=no-user-gesture-required` is process-global and breaks per-view `'deny'`. `CefRequestContext::SetContentSetting(CEF_CONTENT_SETTING_TYPE_AUTOPLAY)` is ignored by Blink on desktop Linux. Wrapping `HTMLMediaElement.prototype.play` in page world 0 is observable to websites and bypassable via HTML attributes, new realms, or cross-origin frames.

**Chrome comparison and verification:** Chrome manages per-site autoplay in `WebPreferences::autoplay_policy` inside `OverrideWebPreferences`. This patch wires `CefBrowserSettings::playback_requires_gesture` and `CefBrowserHost::SetPlaybackRequiresGesture(bool)` into `ChromeContentBrowserClientCef::OverrideWebPreferences`. Verified by `tests/video.el` and `tests/yt-nav.el`.

**Drop condition:** Upstream CEF exposes per-browser autoplay policy control.

---

## 3. `cef-native-browser-apis.patch` — Expose WebRTC, notifications, pointer lock, and Wayland prompt focus natively

**What it fixes:** Four browser-side capabilities in Alloy / Views mode without page-world JavaScript monkeypatching or a Wayland wire proxy:

1. `CefDisplayHandler::OnWebRtcStateChanged` — exposes `content::PeerConnectionTrackerHostObserver` so active WebRTC calls and DataChannels across any frame exempt hidden buffers from freezing.
2. `CefDisplayHandler::OnWebNotification` — exposes `NotificationDisplayService::Observer` so granted Web Notifications forward title, body, tag, and origin to Emacs (`ECEF_EVT_NOTIFICATION`).
3. `CefDisplayHandler::OnPointerLockChanged` + `CefBrowserHost::UnlockPointer()` — implements `AlloyBrowserHostImpl::RequestPointerLock` / `LostPointerLock` with Aura cursor lock, preserving Blink's native `document.pointerLockElement`, `pointerlockchange`, and `event.isTrusted === true`, while allowing Emacs to unlock cleanly on `<escape>`, `M-x`, or `C-g`.
4. `CefWindowDelegate::CanDeactivate` — overrides `views::Widget::ShouldHandleNativeWidgetActivationChanged` so Wayland compositor keyboard-redirect during an `ecef` minibuffer permission prompt does not fire a spurious `window.blur` on the page (while switching to another Emacs buffer such as `*scratch*` still blurs normally).

**Why non-patch alternatives failed:** Page-world `Proxy` wrappers on `RTCPeerConnection`, `Notification`, or `requestPointerLock` are detectable by sites, fragile under CSP, miss workers/subframes, and produce untrusted (`isTrusted === false`) pointer-lock mouse events. Wayland wire proxies are brittle and break compositor invariants.

**Chrome comparison and verification:** Chrome supports all four natively (including in-process permission bubbles that do not blur the page). Verified by `tests/webrtc.el`, `tests/permissions.el`, `tests/perm-edge.el`, `tests/perm-edge-exwm.el`, `tests/ewm-perm-edge.el` (`blurs=0` on prompt, `blurs=1` on buffer switch), and `tests/mouse-ext.el`.

**Drop condition:** Upstream CEF exposes these four callbacks on `CefDisplayHandler`, `CefBrowserHost`, and `CefWindowDelegate`.

---

## 4. `cef-x11-window-destroy-order.patch` — Tear down GLX before destroying the X11 window to stop resource leaks

**What it fixes:** Closing an X11 browser view in CEF Alloy mode leaked one X11 `GLXServerIDRes` per closed view inside `ecef-helper --type=gpu-process` (measured: `+10` across 10 blank views, `+132.8` / `+21.25%` in a 60-minute `xfwm4` soak, never reclaimed on idle until GPU process exit).

**Root cause:** In `cef/libcef/browser/native/window_x11.cc`, `CefWindowX11::ProcessXEvent` handled `WM_DELETE_WINDOW` by calling `connection_->DestroyWindow({xwindow_})` *before* `AlloyBrowserHostImpl::WindowDestroyed()` (which tears down the compositor and ANGLE's `WindowSurfaceGLX` -> `glXDestroyWindow`). Once the underlying X11 `Window` is gone, Xorg/Xwayland rejects `X_GLXDestroyWindow` with `GLXBadDrawable`, leaving the `GLXServerIDRes` permanently allocated on the X server.

**Why non-patch alternatives failed:** `CefWindowX11` owns `xwindow_` inside `libcef.so` and runs `DestroyWindow` immediately on `WM_DELETE_WINDOW`. `ecef-host` already defers destroying `containerXid_` until `xwindow_` is gone, so no host-side ordering change can fix the internal destroy sequence inside `CefWindowX11`.

**Chrome comparison and verification:** Google Chrome (`--ozone-platform=x11`) does not leak `GLXServerIDRes` because it tears down the compositor and GLX surface before `XDestroyWindow`. Verified with a standalone X11/GLX C reproducer (`glxfirst` leaks 0, `winfirst` leaks 10/10) and `soak-x-resources` (`+10 -> +0` on 10-view churn, 0% growth in 60-minute soak).

**Drop condition:** Upstream CEF calls `WindowDestroyed()` before `connection_->DestroyWindow()` in `CefWindowX11::ProcessXEvent`.

---

## 5. `chromium-angle-glx-window-check.patch` — Guard ANGLE against a closed X11 window during GPU startup

**What it fixes:** Rapidly closing a newly created X11 popup or browser view could crash `ecef-helper --type=gpu-process` with `SIGSEGV` in `rx::WindowSurfaceGLX::initialize`, stalling `TID_UI` in synchronous `DestroyCompositorFrameSink()` past the watchdog deadline.

**Root cause:** In `third_party/angle/src/libANGLE/renderer/gl/glx/WindowSurfaceGLX.cpp`, `WindowSurfaceGLX::initialize` called `XGetWindowAttributes(mDisplay, mParent, &windowAttributes)` without checking its `Status` return value and immediately dereferenced `windowAttributes.visual->visualid`. When `CefWindowX11` destroyed `xwindow_` while the GPU process was still initializing the GLX surface, `XGetWindowAttributes` failed (`BadWindow`) and left `windowAttributes.visual` uninitialized.

**Why non-patch alternatives failed:** The GPU process runs `Reshape` asynchronously relative to `CefWindowX11`'s X11 window teardown, independent of `ecef-host`'s container lifecycle.

**Chrome comparison and verification:** Confirmed upstream bug in Chromium 160's ANGLE (`getWindowDimensions()` 25 lines below in the same file already checks `XGetWindowAttributes`'s return status). This 5-line guard returns `egl::Error(EGL_BAD_NATIVE_WINDOW, ...)` cleanly. Verified by `popups@xfwm4` and `qa` teardown stress.

**Drop condition:** Upstream ANGLE checks `XGetWindowAttributes` status and non-null `visual` in `WindowSurfaceGLX::initialize`.

---

## 6. `chromium-x11-window-click-isolation.patch` — Keep clicks in two Emacs frames from merging into a double-click

**What it fixes:** Clicking at identical window-local `(x, y)` coordinates across two distinct X11 Emacs frames within 500 ms caused Chromium to promote a single click in the second frame (or back in the first) into a double or triple click (`click_count = 2` or `3`), selecting all text in an input field.

**Root cause:** `ui::MouseEvent::GetRepeatCount` (`ui/events/event.cc`) keeps a process-global `last_click_event_` and compares window-local `location()` without checking whether the target `x11::Window` changed.

**Why non-patch alternatives failed:** Shifting X11 timestamps backward in `xcb_filter.cpp` broke Blink's `SoftNavigationHeuristics` / `PerformanceEventTiming` monotonic clock check and caused `SIGTRAP` crashes on SPAs. Mutating X11 modifier bits (`Mod3`) broke real keyboard layouts (such as Neo2's `ISO_Level5_Shift`). Perturbing `(x, y)` shifted the actual click target, and `libcef.so` does not export `ResetLastClickForTest()`.

**Chrome comparison and verification:** Google Chrome on X11 exhibits the same upstream bug when clicking matching local coordinates across two side-by-side windows within 500 ms. In `ui::CreateMouseEvent` (`ui/events/x/x11_event_translation.cc`), this patch resets `last_click_event_` whenever `kMousePressed` targets a different `x11::Window`, leaving timestamps, modifiers, and coordinates untouched. Verified by `tests/mouse-ext.el`, `tests/focus.el`, `tests/youtube-ui.el`, and `tests/yt-nav.el`.

**Drop condition:** Upstream Chromium scopes `ui::MouseEvent::last_click_event_` by `x11::Window`.

---

## 7. `cef-thinlto-optimize-max.patch` — Match Chrome's ThinLTO optimization level on `libcef.so`

**What it fixes:** Official `ecef` builds trailed Google Chrome significantly on CPU- and graphics-bound benchmarks (Speedometer 3.1, MotionMark) and used ~10–16% more CPU during scrolling and animation despite running the same Chromium 160 source with PGO enabled.

**Root cause:** `chrome/BUILD.gn` applies Chromium's `thinlto_optimize_max` config (`-Wl,--lto-O2`) to all four main browser targets, whereas `cef/BUILD.gn` omitted it because upstream CEF builds with `use_thin_lto=false` (verified across 3,749 upstream CEF commits: zero commits mention `thinlto`). Under `is_official_build=true`, `libcef.so` therefore linked at ThinLTO's default lower optimization level.

**Why non-patch alternatives failed:** GN `args.gn` alone cannot add `//build/config/compiler:thinlto_optimize_max` to the `libcef` target inside `cef/BUILD.gn`.

**Chrome comparison and verification:** Matches `chrome/BUILD.gn` directly. A quiet interleaved 7+5 round A/B/C study showed Speedometer 3.1 +19.8% (`16.84 -> 20.18`, 7/7 wins), MotionMark 1.3.2 +31.8% (`2,710.9 -> 3,573.0`, 7/7 wins, ahead of Chrome 159's `3,491`), JetStream 3.0 +2.6% (`606.95 -> 622.48`, 5/7 wins, matching Chrome 159's `625`), warm first paint -16.4% (`43.57 -> 36.44 ms`, ahead of Chrome 159's `37.4 ms`), scroll/animation/720p-video CPU -13.9% / -16.1% / -10.1%, and 1-view/5-view PSS -9.7 / -9.2 MB.

**Drop condition:** Upstream `cef/BUILD.gn` adds `thinlto_optimize_max` to `libcef` when `is_official_build && use_thin_lto`.

---

## 8. `cef-desktop-capture-source.patch` — Select a specific monitor or window for `getDisplayMedia()`

**What it fixes:** When a page calls `navigator.mediaDevices.getDisplayMedia()` and the user chooses a specific window or monitor in Emacs (or chooses Screen vs. Window for the Wayland `xdg-desktop-portal`), CEF ignored the selection and always captured the entire virtual desktop (`"screen:-1:0"`).

**Root cause:** CEF 160's `CefMediaAccessCallback` only exposes `Continue(allowed_permissions)` and `Cancel()`. In `cef/libcef/browser/media_access_query.cc`, `CefMediaAccessQuery::GetRequestedMediaDevices()` has no parameter for a chosen `DesktopMediaID` and unconditionally falls back to `DesktopMediaID(TYPE_SCREEN, -1)` whenever `request_.requested_video_device_ids` is empty (which is always true for `getDisplayMedia()`). It also omits `MediaStreamDevice::display_media_info`, leaving `track.getSettings().displaySurface` unset.

**Why non-patch alternatives failed:** `CefMediaAccessCallback` has no other method to supply a `DesktopMediaID`. Chromium's `--auto-select-desktop-capture-source` flag is startup-only and is not consulted by `media_access_query.cc`. Legacy `getUserMedia({video: {mandatory: {chromeMediaSourceId}}})` does not apply to real sites calling `getDisplayMedia()`, and monkeypatching `navigator.mediaDevices.getDisplayMedia` in page world 0 is observable to websites and cannot pass a `DesktopMediaID` to the browser process.

**Chrome comparison and verification:** Google Chrome natively supports per-request monitor and window selection in `getDisplayMedia()` and populates `MediaStreamDevice::display_media_info` so `MediaStreamTrack.getSettings().displaySurface` matches the chosen source. This patch adds `CefMediaAccessCallback::ContinueWithDesktopSource(allowed_permissions, desktop_media_id)` and sets `display_media_info`. Verified by `tests/screen-share-source.el` (`screen-share-source@xfwm4` and `screen-share-source@exwm`) and Wayland/Xwayland portal capture tests.

**Drop condition:** Upstream CEF exposes per-request `DesktopMediaID` selection on `CefMediaAccessCallback` (or an equivalent `getDisplayMedia` source selector).
