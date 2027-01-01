# How ecef integrates with Emacs, EWM, EXWM, CEF and the system

This guide describes how `ecef` integrates with GNU Emacs core, `pwayl` and PGTK Emacs, EWM, EXWM / `xelb`, CEF / Chromium (including `ecef`'s engine patches), and Linux system packages.

Entries are organized by **what `ecef` needs**, not by individual function names. Upstream releases often introduce cleaner or better mechanisms than what `ecef` uses today; when upgrading a dependency, start from the capability below to see why `ecef` needs it, how it works today, which existing tests verify it, and where to look upstream for newer or better ways to do it.

For the step-by-step pin-bump workflow and batch probing recipe, see [docs/agents/dependency-upgrade.md](agents/dependency-upgrade.md) (and [docs/agents/cef-upgrade.md](agents/cef-upgrade.md) for CEF/Chromium).

---

## 1. Embedding and Geometry

<a id="cap-embed-window-geometry"></a>
### Track Emacs window visibility, position, and size changes (`cap-embed-window-geometry`)

- **Why ecef needs it:** `ecef` renders Chromium out-of-process and keeps the native browser window aligned over the Emacs window displaying the buffer. Splits (`C-x 2`/`C-x 3`), buffer switches, and frame deletions rely on geometry and visibility notifications so views stay aligned and tear down cleanly.
- **How ecef does it today:**
  - **Emacs core:** `window-size-change-functions`, `window-state-change-functions`, `delete-frame-functions`, and `window-inside-pixel-edges` (`lisp/ecef.el`: `ecef--install-hooks`, `ecef--place-view`, `ecef--delete-frame`).
- **Covered by (existing tests):** `embed`, `lifecycle`, `framehidden`, `scale`.
- **Where to look for new or better ways after upgrades:** GNU Emacs `etc/NEWS`, `src/window.c` (`run_window_change_functions`), and `src/frame.c` (`delete-frame-functions`).

<a id="cap-embed-x11-reparent"></a>
### Reparent and park Chromium's native X11 browser window inside an Emacs frame (`cap-embed-x11-reparent`)

- **Why ecef needs it:** On X11 and Xwayland Emacs (no-toolkit, Lucid, GTK X11), Chromium's browser window is reparented as a child of the Emacs frame and parked in an off-screen parent when hidden or before frame teardown so `delete-frame` does not destroy a live GLX/EGL surface underneath Chromium.
- **How ecef does it today:**
  - **Emacs core:** Frame parameters `outer-window-id` (with `window-id` as fallback) and `featurep 'x-toolkit` (`lisp/ecef.el`: `ecef--frame-xids`, `ecef--no-toolkit-x-p`).
  - **X11:** `XReparentWindow`, container/parking windows (`host/x11_embed.cpp`).
  - **CEF / Chromium:** `CefWindowInfo::SetAsChild`, `scripts/patches/cef-x11-window-destroy-order.patch`, and `scripts/patches/chromium-angle-glx-window-check.patch`.
- **Covered by (existing tests):** `embed`, `lifecycle`, `framehidden`, `stress`, `ceftests`.
- **Where to look for new or better ways after upgrades:** Emacs `src/xfns.c` for frame XID parameters, and Chromium `ui/views/widget/desktop_aura/` + `third_party/angle/src/libANGLE/renderer/gl/glx/` for destroy-order fixes that allow dropping either patch.

<a id="cap-embed-ewm-wayland"></a>
### Embed a native Wayland browser surface into an Emacs window under EWM (`cap-embed-ewm-wayland`)

- **Why ecef needs it:** Wayland does not allow one client to reparent another client's window. Under EWM, `ecef-host` creates native Wayland top-level windows with `app_id` `org.gnu.emacs.ecef`, and EWM's compositor maps each surface directly into the Emacs window displaying its paired `ewm-surface-mode` buffer.
- **How ecef does it today:**
  - **`pwayl` / PGTK:** `pwayl` Emacs (`wayland-32` branch, `--with-pwayl --with-modules`) with Skia Ganesh (`libskia`), or PGTK Emacs (`--with-pgtk --with-modules`).
  - **EWM:** `ewm-mode`, `ewm-surface-mode`, `ewm-surface-id`, `ewm-surface-app`, `ewm-surface-title`, private `ewm--place-surface-buffer` (feature-detected via `fboundp`), Wayland `app_id` `org.gnu.emacs.ecef`, and EWM's `xdg_toplevel::State::Suspended` (`xdg_wm_base >= 6`) so hidden `ecef` views throttle via Chromium's `WaylandWindowOcclusion` without hiding `CefBrowserView` (avoiding blank tab-switch flashes; falls back to `CefBrowserView::SetVisible(bool)` on `xdg_wm_base < 6`).
  - **CEF Views:** `CefWindow`, `CefBrowserView`, `CefBrowserViewDelegate` (`host/view.cpp`: `WaylandWindowDelegate`).
- **Covered by (existing tests):** `ewm-real-pwayl`, `ewm-features-pwayl`, `ewm-real`, `ewm-features`.
- **Where to look for new or better ways after upgrades:** EWM `lisp/ewm.el` and `lisp/ewm-layout.el` (for public surface-pairing hooks that could replace advising `ewm--place-surface-buffer`), `pwayl`'s `wayland-32` git log, and CEF `include/views/`.

<a id="cap-embed-ewm-keep-existing-window"></a>
### Keep EWM from re-placing an already-visible `ecef` buffer (`cap-embed-ewm-keep-existing-window`)

- **Why ecef needs it:** Under EWM, `ecef` pairs a newly created surface buffer on `create-surface` before Chromium commits its first Wayland frame (`map-surface`). If the user or a window split has already placed that `ecef` buffer into a visible window before `map-surface` arrives, EWM's default placement calls `pop-to-buffer-same-window` in the currently selected window, duplicating the buffer and clobbering the other window.
- **How ecef does it today:**
  - **EWM:** Registers `ecef--ewm-keep-existing-window` on `ewm-place-surface-functions` (feature-detected with `boundp` so older EWM releases are unchanged); when the mapped buffer is an `ecef` buffer already shown in a visible window (`get-buffer-window ... 'visible`), calls `ewm-layout--refresh` (feature-detected with `fboundp`) and returns non-nil so EWM preserves the existing window layout.
- **Covered by (existing tests):** `ewm-real-pwayl` (`ewm-split-two-views`), `ewm-real` (`ewm-split-two-views`), `ecef-lisp-tests` (`ecef-test-ewm-keep-existing-window-on-late-map`).
- **Where to look for new or better ways after upgrades:** EWM `lisp/ewm.el` (`ewm--place-surface-buffer` and `ewm-place-surface-functions`).

<a id="cap-embed-exwm-toplevel"></a>
### Run Chromium as a top-level X11 window managed by EXWM (`cap-embed-exwm-toplevel`)

- **Why ecef needs it:** Inside EXWM, Emacs itself is the X11 window manager, so `ecef` creates standard top-level X11 windows (`WM_CLASS` `"ecef"` / `"Ecef"`) and pairs each EXWM buffer with its `ecef` view.
- **How ecef does it today:**
  - **EXWM / `xelb`:** `exwm-mode`, `exwm-manage-finish-hook`, `exwm-workspace-switch-hook`, `exwm-class-name`, `exwm--connection`, `exwm--frame`, `exwm--id`, `exwm--id-buffer-alist`, `exwm--id->buffer`, `xcb:-+request-unchecked`, `xcb:-+reply`, `xcb:aux:sync`, `xcb:flush`, and EIEIO `make-instance` / `slot-value` (guarded by EXWM detection and `fboundp`/`boundp`).
- **Covered by (existing tests):** `exwm-full`, `exwm-switch`, `exwm-wsdel`, `exwm-crash`.
- **Where to look for new or better ways after upgrades:** EXWM `exwm-manage.el`, `exwm-workspace.el`, `exwm-core.el`, and GNU ELPA `xelb` release notes.

<a id="cap-embed-fullscreen"></a>
### Enter and exit HTML5 fullscreen cleanly across all windowing modes (`cap-embed-fullscreen`)

- **Why ecef needs it:** Videos and presentations call `Element.requestFullscreen()`. `ecef` hides Emacs chrome (menu bar, tool bar, tab bar, fringes, scroll bars, internal border), fills the monitor, and restores the prior frame state when `<escape>` exits fullscreen.
- **How ecef does it today:**
  - **Emacs core:** Frame parameters `fullscreen`, `tab-bar-lines`, `menu-bar-lines`, `tool-bar-lines`, `vertical-scroll-bars`, `horizontal-scroll-bars`, `internal-border-width`, `left-fringe`, `right-fringe`; `window-buffer-change-functions`.
  - **EWM:** `ewm-entry-id` window parameter, `ewm-layout--ensure-entry-id`, `ewm-set-fullscreen-module` (feature-detected).
  - **EXWM:** `exwm-layout-set-fullscreen`, `exwm-layout-unset-fullscreen`, `exwm-layout--fullscreen-p`, `exwm-layout-fullscreen-release-keyboard`.
  - **CEF:** `CefDisplayHandler::OnFullscreenModeChange`.
- **Covered by (existing tests):** `fullscreen-xfwm4`, `fullscreen-exwm`, `ewm-features-pwayl`.
- **Where to look for new or better ways after upgrades:** Emacs `src/frame.c`, EWM `lisp/ewm-layout.el` (for a public fullscreen API), and EXWM `exwm-layout.el`.

<a id="cap-embed-hidpi-scale"></a>
### Detect and propagate integer and fractional HiDPI scale factors (`cap-embed-hidpi-scale`)

- **Why ecef needs it:** On HiDPI displays (2x or fractional Wayland scale), Chromium rendering and popup/IME coordinates stay aligned with Emacs's physical pixel dimensions without double-scaling (4x).
- **How ecef does it today:**
  - **Emacs core:** `frame-scale-factor` (feature-detected via `fboundp`, falls back to `1.0`).
  - **X11:** `XSETTINGS` (`Gdk/WindowScalingFactor`, `Gdk/UnscaledDPI`) in `host/x11_embed.cpp`.
  - **CEF Views / Wayland:** `CefDisplay::GetDeviceScaleFactor`.
- **Covered by (existing tests):** `scale`, `xsettings-scale`, `exwm-hidpi`, `ewm-hidpi-pwayl`, `ewm-hidpi`, `ime-spot`.
- **Where to look for new or better ways after upgrades:** Emacs `frame-scale-factor` in `src/frame.c` and CEF `include/views/cef_display.h`.

---

## 2. Focus and Input

<a id="cap-input-keyboard-routing"></a>
### Route keyboard input between Emacs normal mode, browser insert mode, and escape/prefix keys (`cap-input-keyboard-routing`)

- **Why ecef needs it:** Emacs owns the keyboard in normal mode; insert mode forwards keys to Chromium while `C-x`, `M-x`, `C-g`, and `<escape>` escape cleanly without X11 key-grab focus churn.
- **How ecef does it today:**
  - **Emacs core:** `pre-command-hook`, `key-parse` (feature-detected, falls back to `kbd`), `ecef-module-x-keymap`.
  - **X11:** `xcb_poll_for_event` / `xcb_poll_for_queued_event` interposition in `host/xcb_filter.cpp`.
  - **EWM:** `ewm--module-mode`, `ewm--handle-intercepted-command`, `ewm--intercept-spec`, `ewm--send-intercept-keys`, `ewm-intercept-keys-module`, `ewm-keyboard-capture-begin-module`, `ewm-keyboard-capture-end-module`, `ewm-input--keyboard-capture-token`, `ewm-input--set-keyboard-capture`, `ewm-input--sync-keyboard-capture` (all private symbols feature-detected via `fboundp`/`boundp`).
  - **EXWM:** `exwm-input-input-mode-change-hook`, `exwm-input-grab-keyboard`, `exwm-input-release-keyboard`, `exwm-input-prefix-keys`, `exwm--input-mode`, `exwm-input--on-ButtonPress`.
  - **CEF:** `CefKeyboardHandler::OnPreKeyEvent`, `CefFindHandler`, `CefKeyEvent`.
- **Covered by (existing tests):** `keys`, `escape-modal`, `keyboard-coverage`, `ewm-real-pwayl`, `ewm-perm-edge-pwayl`, `keys@exwm`.
- **Where to look for new or better ways after upgrades:** EWM `lisp/ewm-input.el` and `compositor/src/` (for public key-intercept / capture APIs that could replace private advice), EXWM `exwm-input.el`, and Chromium `ui/events/platform/x11/`.

<a id="cap-input-focus-tracking"></a>
### Track Emacs frame/window focus and preserve page focus during minibuffer prompts (`cap-input-focus-tracking`)

- **Why ecef needs it:** Permission prompts, link hints, and `C-x C-f` open the Emacs minibuffer. Pages with blur-sensitive dropdowns or `navigator.clipboard` need zero spurious `window.blur` events during prompts, while switching to another buffer blurs the page normally.
- **How ecef does it today:**
  - **Emacs core:** `post-command-hook`, `minibuffer-exit-hook`, advice on `bury-buffer` and `switch-to-buffer`.
  - **EWM:** `ewm-layout--on-post-command` (feature-detected layout refresh when hints finish), and `ecef--read-url` wraps URL-history candidates in `completion-table-dynamic` so `minibuffer-completion-table` stays non-nil even when `ecef-url-history` is empty (EWM's `ewm-layout--minibuffer-menu-p` only pins completion minibuffers, so a nil collection would leave the first URL prompt unpinned against late compositor focus events).
  - **EXWM / `xelb`:** Advice on `exwm--on-net-active-window` and `exwm-input--set-focus`, plus `exwm-input--set-active-window`, `exwm-input--skip-buffer-list-update`, `exwm-input--update-focus*`, `xcb:GetInputFocus`, `xcb:QueryTree`.
  - **CEF:** `CefFocusHandler` and `CefWindowDelegate::CanDeactivate` returning `false` while `hold_focus` is active.
- **Covered by (existing tests):** `focus`, `focus-race`, `focus-fuzz`, `click-blur`, `perm-edge`, `ewm-perm-edge-pwayl`, `ewm-features-pwayl`, `focus@exwm`.
- **Where to look for new or better ways after upgrades:** EWM `lisp/ewm-layout.el`, EXWM `exwm-input.el`, and CEF `include/views/cef_window_delegate.h`.

<a id="cap-input-clipboard-selection"></a>
### Copy, paste, and observe clipboard and selection across X11 and Wayland (`cap-input-clipboard-selection`)

- **Why ecef needs it:** `M-w`, `C-y`, caret yank, and page `navigator.clipboard` exchange plain text and rich formats (`text/html`, `image/png`) without overwriting Chromium's rich clipboard ownership.
- **How ecef does it today:**
  - **Emacs core:** `x-window-property` (feature-detected on X11).
  - **Wayland:** `zwlr_data_control_manager_v1` (`host/wayland_clipboard.cpp`, feature-detected via `wl_registry`).
  - **CEF:** `CefFrame::Copy`/`Paste` and in-process CDP `Input.insertText`.
- **Covered by (existing tests):** `features`, `caret`, `ewm-features-pwayl`, `office`.
- **Where to look for new or better ways after upgrades:** Wayland `ext-data-control-v1` (successor to `wlr-data-control-unstable-v1`) and Emacs `src/xselect.c`.

<a id="cap-input-pointer-lock-and-mouse"></a>
### Handle mouse clicks, Back/Forward buttons, and HTML5 Pointer Lock (`cap-input-pointer-lock-and-mouse`)

- **Why ecef needs it:** Mouse clicks enter insert mode on editable fields without cross-frame double-click coalescing, mouse buttons 8/9 navigate history, and `requestPointerLock()` locks the cursor natively and unlocks on `<escape>`/`C-g`/`M-x`.
- **How ecef does it today:**
  - **Emacs Lisp (`lisp/ecef.el`):** `ecef--handle-permission` and `ecef--with-ui-focus` enter insert mode (`ecef--set-buffer-focus`) before sending `ECEF_CMD_UI_REPLY` whenever a `pointer-lock` request is accepted (interactively or via cached allow), preventing a page-mode click race where `UI_REQUEST` beats `__ecef_focus_click` and locks the pointer while `View::focused_` is `false`.
  - **X11:** XInput2 event inspection in `host/xcb_filter.cpp`.
  - **CEF / Chromium:** `scripts/patches/chromium-x11-window-click-isolation.patch` and `scripts/patches/cef-native-browser-apis.patch`.
- **Covered by (existing tests):** `mouse`, `mouse-ext`, `click-blur`, `perm-edge`, `perm-edge-exwm@exwm`, `ewm-perm-edge-pwayl`, `ecef-test-pointer-lock-accept-enters-insert-mode`, `ceftests`.
- **Where to look for new or better ways after upgrades:** Chromium `ui/events/platform/x11/x11_event_source.cc` and `components/input/` (to check if upstream fixed cross-window click coalescing or exposed Pointer Lock in Alloy).

---

## 3. Input Methods (IME)

<a id="cap-ime-x11"></a>
### Support X11 input methods (`fcitx5`/`IBus`) with accurate candidate placement and restart resilience (`cap-ime-x11`)

- **Why ecef needs it:** CJK input (`fcitx5-chewing`, pinyin, Mozc, IBus) places the candidate popup at the page caret (at 1x and 2x HiDPI), clears preedit cleanly on buffer switch, and survives `fcitx5` restarts without freezing X11 Emacs.
- **How ecef does it today:**
  - **Emacs core:** Frame parameter `display` (`lisp/ecef.el`: `ecef--drain-xim-key-release`).
  - **Host X11 interposition:** Runtime `dlopen` of `libgtk-3.so.0` (or `libgtk-4.so.1`), `libgobject-2.0.so.0`, `libglib-2.0.so.0`, and `libpango-1.0.so.0` in `host/xcb_filter.cpp` to interpose `GtkIMContext` signals and cursor rectangles.
  - **CEF:** In-process CDP `Input.imeSetComposition` and `Input.insertText`.
  - **System:** `fcitx5` / `IBus` daemon (`XMODIFIERS`/`GTK_IM_MODULE` passed to `ecef-host` via `ecef-host-extra-env`).
- **Covered by (existing tests):** `ime`, `ime-spot`, `ime-hang`, `ime-restart`, `office-ime`, `ime@exwm`.
- **Where to look for new or better ways after upgrades:** Chromium `ui/gtk/input_method_context_impl_gtk.cc` and GTK3/GTK4 `GtkIMContext` changes. All `dlopen` handles degrade gracefully when absent; ASCII input works without an IM daemon.

<a id="cap-ime-wayland"></a>
### Support native Wayland input methods (`zwp_text_input_v3`) and EWM Quail composition guards (`cap-ime-wayland`)

- **Why ecef needs it:** Under EWM, external CJK IME speaks native Wayland `zwp_text_input_v3`, while Emacs Quail (`ewm-im-provider` / legacy `ewm-text-input-provider` `'emacs`) needs a composition guard around `ewm-layout--reading-key-p` so link hints and prefix keys do not drop focus mid-composition.
- **How ecef does it today:**
  - **EWM:** `ewm-im-provider` / `ewm-im--composing` (with fallback for legacy `ewm-text-input-provider` / `ewm-text-input--composing`), advice on `ewm-layout--reading-key-p` (feature-detected via `fboundp`), and Wayland `zwp_text_input_v3`.
  - **PGTK note:** `pgtk-use-im-context-on-new-connection` defaults to `t` on PGTK Emacs, keeping `GtkIMContextWayland` active on Emacs frames mid-prefix; setting it to `nil` (or using `pwayl`) keeps external IME scoped to Wayland surfaces.
- **Covered by (existing tests):** `ewm-ime-pwayl`, `ewm-ime`, `ewm-features-pwayl`.
- **Where to look for new or better ways after upgrades:** EWM `lisp/ewm-im.el` (formerly `lisp/ewm-text-input.el`) and `lisp/ewm-layout.el` (especially upstream fixes to `ewm-layout--reading-key-p` and `update_text_input_focus`), plus Chromium `ui/ozone/platform/wayland/host/zwp_text_input_wrapper_v3.cc`.

---

## 4. Media, Audio, Video, and VA-API

<a id="cap-media-audible-and-playback-state"></a>
### Track audible audio, muted video, and active WebRTC/capture state for hidden-tab protection (`cap-media-audible-and-playback-state`)

- **Why ecef needs it:** Hidden `ecef` buffers freeze after 5 minutes when idle to save memory and CPU, matching Chrome, while buffers playing audio, muted video, WebRTC calls, or active capture stay running and show a live audio indicator in the mode line.
- **How ecef does it today:**
  - **CEF / Chromium:** `scripts/patches/cef-audible-state.patch` (`WebContentsObserver::OnAudioStateChanged`) and `scripts/patches/cef-native-browser-apis.patch` (`PeerConnectionTrackerHostObserver` and active media tracking).
- **Covered by (existing tests):** `ecef-lisp-audio-tests`, `hidden-resources@xfwm4`, `hidden-resources@exwm`, `hidden-resources-ewm-pwayl`, `webrtc`, `ceftests`.
- **Where to look for new or better ways after upgrades:** Chromium `content/public/browser/web_contents_observer.h` (`OnAudioStateChanged`), `content/browser/renderer_host/media/peer_connection_tracker_host.h`, and CEF `include/cef_display_handler.h` (in case CEF exposes audible/media-active callbacks upstream).

<a id="cap-media-autoplay-policy"></a>
### Control per-view media autoplay policy (`allow`, `muted`, `deny`) (`cap-media-autoplay-policy`)

- **Why ecef needs it:** `ecef-autoplay` lets users choose whether background or newly opened pages may autoplay media.
- **How ecef does it today:**
  - **CEF / Chromium:** `scripts/patches/cef-autoplay-policy.patch` exposing `WebPreferences::autoplay_policy` per browser view.
- **Covered by (existing tests):** `video`, `ceftests`.
- **Where to look for new or better ways after upgrades:** Chromium `third_party/blink/public/common/web_preferences/web_preferences.h` and CEF `CefBrowserSettings` / `libcef/browser/browser_host_base.cc`.

<a id="cap-media-vaapi-hwdecode"></a>
### Decode video on the GPU via VA-API with DRI3 1.2 / `LINEAR` import and safe SW fallback (`cap-media-vaapi-hwdecode`)

- **Why ecef needs it:** Hardware VA-API video decode cuts 1080p60 CPU by ~4x and 4K60 CPU by ~9x with 60 Hz pacing parity. On Intel X11 (`iHD`), explicit DRM format modifiers need either DRI3 >= 1.2 `PixmapFromBuffers` or `DRM_FORMAT_MOD_LINEAR` VPP allocation to avoid corrupted frames.
- **How ecef does it today:**
  - **CEF / Chromium patches:** `scripts/patches/chromium-x11-dri3-modifiers.patch` (DRI3 >= 1.2 tiled zero-copy import) and `scripts/patches/chromium-vaapi-linear-x11-import.patch` (`LINEAR` VPP fallback + pre-frame-1 non-linear modifier SW safety net).
  - **Host diagnostics:** Runtime `dlopen` of `libva.so.2` and `libva-drm.so.2` (`host/diag.cpp`: `probeVaapi`), X11 DRI3 and Present extensions.
  - **System drivers:** Intel `iHD_drv_video.so` + `libigdgmm.so.12` (pinned in `tests/env/versions.mk` for the mock-i915 test harness), Mesa `radeonsi` VA-API on AMD.
- **Covered by (existing tests):** `vaapi-modifier`, `ihd-contract`, `video`, `video-pixels`, `video-pixels-matrix`, `hwdec-mse`, `ewm-media-pwayl`.
- **Where to look for new or better ways after upgrades:** Chromium `media/gpu/vaapi/vaapi_wrapper.cc`, `ui/ozone/platform/x11/native_pixmap_egl_x11_binding.cc` (upstream DRI3 1.2 support would allow dropping the X11 VA-API patches), and `tests/env/versions.mk` Intel `iHD` pin. Automatically degrades: DRI3 1.2 tiled -> `LINEAR` -> software decode (or explicit `ecef-hardware-video-decode` `nil`).

<a id="cap-media-widevine-drm"></a>
### Discover and register opt-in user-installed Widevine L3 CDM (`cap-media-widevine-drm`)

- **Why ecef needs it:** Users who opt in via `make fetch-widevine` or have Google Chrome installed can play Widevine L3 EME streams without `ecef` bundling proprietary binaries.
- **How ecef does it today:**
  - **Host / script:** `host/widevine.h` discovers `libwidevinecdm.so` under `${XDG_DATA_HOME:-~/.local/share}/ecef/WidevineCdm` or `/opt/google/chrome/WidevineCdm`; `scripts/fetch-widevine.sh` downloads it on request.
- **Covered by (existing tests):** `drm-widevine`, `fetch-widevine-test`, `ecef-lisp-widevine-tests`.
- **Where to look for new or better ways after upgrades:** CEF `CefRegisterWidevineCdm`, `scripts/cef-args.gn` (`enable_widevine=true`), and Google Chrome component manifest format in `scripts/fetch-widevine.sh`. Fully optional.

<a id="cap-media-stream-remux"></a>
### Remux downloaded local HLS streams into MP4 via optional system `ffmpeg` (`cap-media-stream-remux`)

- **Why ecef needs it:** `M-x ecef-media-download` fetches HLS playlists, keys, and segments inside Chromium's request context (so cookies never appear on any command line) and invokes system `ffmpeg` on local temporary files only to decrypt AES-128 and remux into `.mp4`.
- **How ecef does it today:**
  - **System CLI:** Optional `ffmpeg` launched asynchronously from `lisp/ecef-media.el` (`ecef-media-ffmpeg-program` via `make-process` with `-nostdin -protocol_whitelist file,crypto -allowed_extensions ALL -i local.m3u8 [-i audio.m3u8] -c copy` into a staging file in the destination directory).
- **Covered by (existing tests):** `ewm-media-download-pwayl`, `media-download`, `media-download@exwm`, `ecef-lisp-media-tests`.
- **Where to look for new or better ways after upgrades:** `ffmpeg` CLI flags (`-protocol_whitelist`, `-allowed_extensions`, `-c copy`, `-movflags`) and HLS demuxer release notes. Direct media downloads (MP4/WebM/MP3) use Chromium's download pipeline without `ffmpeg`, and HLS downloads report a clear message when `ffmpeg` is absent.

---

## 5. Screen Sharing and Desktop Portal

<a id="cap-screencast-x11"></a>
### Enumerate X11 monitors and windows for `getDisplayMedia` source selection (`cap-screencast-x11`)

- **Why ecef needs it:** X11 screen sharing prompts in the Emacs minibuffer with the list of physical monitors and top-level windows instead of silently sharing the entire virtual desktop or popping a native dialog.
- **How ecef does it today:**
  - **X11:** Runtime `dlopen` of `libXrandr.so.2` (`XRRGetMonitors` in `host/x11_embed.cpp`, falls back to full desktop) and `XQueryTree`.
  - **CEF:** `scripts/patches/cef-desktop-capture-source.patch` (`CefMediaAccessCallback::ContinueWithDesktopSource`).
- **Covered by (existing tests):** `screen-share-source@xfwm4`, `screen-share-source@exwm`, `ceftests`.
- **Where to look for new or better ways after upgrades:** Chromium `content/browser/media/capture/` and CEF `CefMediaAccessCallback` (upstream per-request desktop source selection would allow dropping the patch).

<a id="cap-screencast-wayland-portal"></a>
### Negotiate Wayland screen and window sharing via `xdg-desktop-portal`, PipeWire, and Mutter D-Bus (`cap-screencast-wayland-portal`)

- **Why ecef needs it:** Wayland forbids clients from grabbing arbitrary screen pixels. `getDisplayMedia()` uses a live `xdg-desktop-portal` ScreenCast backend backed by PipeWire and (under EWM or GNOME) the Mutter ScreenCast D-Bus protocol. `ecef-host` probes the portal over D-Bus before starting capture so missing backends fail closed with actionable diagnostics.
- **How ecef does it today:**
  - **Host D-Bus probe:** Runtime `dlopen` of `libgio-2.0.so.0` querying `org.freedesktop.DBus`, `org.freedesktop.DBus.Properties`, `org.freedesktop.portal.Desktop`, and `org.freedesktop.portal.ScreenCast` (`host/desktop_portal.h`).
  - **Emacs:** `featurep 'dbusbind` (`lisp/ecef-report.el` / `lisp/ecef.el`).
  - **EWM:** Cargo feature `screencast` (`cargo build --features screencast`), `org.gnome.Mutter.ScreenCast`, `org.gnome.Mutter.DisplayConfig`, `org.gnome.Mutter.ServiceChannel`, `org.freedesktop.DBus.Introspectable`.
  - **System:** `xdg-desktop-portal`, `xdg-desktop-portal-gnome`, `pipewire`, `wireplumber`, and GTK >= 4.19 (GTK 4.18 crashes under EWM's `zwp_linux_dmabuf_v1` v6 without `main_device`).
- **Covered by (existing tests):** `ecef-desktop-portal-test`, `wayland-portal-e2e`, `wayland-session`, `screencast`.
- **Where to look for new or better ways after upgrades:** `xdg-desktop-portal-gnome` release notes, EWM `compositor/src/screencast/`, and GTK4 `gdk/wayland/gdkdisplay-wayland.c` dmabuf version clamping. Optional for browsing; fails closed with a user-facing hint when unavailable.

---

## 6. Permissions, Dialogs, Popups, and Notifications

<a id="cap-perm-media-and-site-prompts"></a>
### Prompt in Emacs for camera, microphone, geolocation, clipboard, and screen-share permissions (`cap-perm-media-and-site-prompts`)

- **Why ecef needs it:** Site permission prompts run in the Emacs minibuffer (never blocking GTK dialogs) and persist/revoke per `(origin . permission)` via `M-x ecef-site-settings`.
- **How ecef does it today:**
  - **CEF:** `CefPermissionHandler` and `CefRequestContext` (`host/view.cpp`, `host/host.cpp`).
- **Covered by (existing tests):** `permissions`, `perm-edge`, `perm-edge-exwm@exwm`, `ewm-perm-edge-pwayl`, `ecef-lisp-permissions-tests`, `ecef-lisp-settings-tests`.
- **Where to look for new or better ways after upgrades:** CEF `include/cef_permission_handler.h` (`cef_permission_request_types_t` enum additions or renames).

<a id="cap-perm-dialogs-and-auth"></a>
### Route JS dialogs, HTTP auth, TLS cert overrides, file choosers, and context menus to Emacs (`cap-perm-dialogs-and-auth`)

- **Why ecef needs it:** Native browser modal dialogs break keyboard-first Emacs workflows and can wedge embedded windows. `ecef` routes `alert`/`confirm`/`prompt`/`beforeunload`, 401/407 auth, TLS errors, file pickers, and context menus to Emacs.
- **How ecef does it today:**
  - **Emacs core:** `x-popup-menu` (feature-detected for mouse-triggered menus on X11; falls back to `completing-read`).
  - **CEF:** `CefJSDialogHandler`, `CefDialogHandler`, `CefContextMenuHandler`, `CefRequestHandler`, `CefX509Certificate`.
- **Covered by (existing tests):** `dialogs`, `ui-prompts`, `popups`, `popup-ext`.
- **Where to look for new or better ways after upgrades:** CEF `include/cef_*handler.h` diffs.

<a id="cap-perm-notifications"></a>
### Forward Web Notifications from Chromium to Emacs and desktop notification daemons (`cap-perm-notifications`)

- **Why ecef needs it:** Web apps (chat, mail, calendar) use the Web Notifications API. `ecef` forwards them to `notifications-notify` when a desktop daemon owns `org.freedesktop.Notifications`, or to an Emacs message otherwise.
- **How ecef does it today:**
  - **Emacs core:** `dbus-get-name-owner` and `notifications-notify` (feature-detected via `dbusbind` / `fboundp`, falling back to `message`).
  - **CEF:** `scripts/patches/cef-native-browser-apis.patch` (`NotificationDisplayService::Observer` -> `ECEF_EVT_NOTIFICATION`).
- **Covered by (existing tests):** `permissions`, `ceftests`.
- **Where to look for new or better ways after upgrades:** Chromium `chrome/browser/notifications/notification_display_service.h`, CEF upstream notification handler proposals, and Emacs `lisp/net/notifications.el`.

<a id="cap-perm-external-schemes"></a>
### Hand off confirmed non-web URL schemes (`mailto:`, `tel:`) to desktop handlers (`cap-perm-external-schemes`)

- **Why ecef needs it:** Clicking non-web schemes prompts for confirmation in Emacs and launches `xdg-open` asynchronously so the browser does not silently spawn arbitrary OS handlers or block Emacs.
- **How ecef does it today:**
  - **Emacs core:** `start-process`, `browse-url-interactive-arg`, and `browse-url-xdg-open` (feature-detected via `fboundp`; falls back to `find-file` for downloaded files).
- **Covered by (existing tests):** `ui-prompts`, `downloads-ext`, `ecef-lisp-tests`.
- **Where to look for new or better ways after upgrades:** Emacs `lisp/net/browse-url.el`.

---

## 7. Downloads, Printing, and Network

<a id="cap-net-downloads-and-sniffing"></a>
### Intercept downloads, observe media responses, and fetch resources in the page request context (`cap-net-downloads-and-sniffing`)

- **Why ecef needs it:** Downloads stage atomically into `ecef-download-directory` with Emacs mode-line progress and per-MIME actions, and `M-x ecef-media-download` observes media responses and fetches HLS playlists/segments using the page's own cookies and proxy.
- **How ecef does it today:**
  - **Emacs core:** `mailcap-extension-to-mime`, plus optional `eww-download-directory` / `eww-search-prefix` (checked via `boundp`).
  - **CEF:** `CefDownloadHandler`, `CefResourceRequestHandler`, `CefURLRequest`, and `CefLoadHandler`.
- **Covered by (existing tests):** `downloads-ext`, `downloads-web`, `media-download`, `ewm-media-download-pwayl`, `ecef-lisp-downloads-tests`, `ecef-media-test`, `nav`.
- **Where to look for new or better ways after upgrades:** CEF `include/cef_download_handler.h`, `include/cef_resource_request_handler.h`, and `include/cef_urlrequest.h`.

<a id="cap-net-printing-and-pdf"></a>
### Intercept `window.print()` and export pages to PDF without blocking on GTK/CUPS dialogs (`cap-net-printing-and-pdf`)

- **Why ecef needs it:** `M-x ecef-print-to-pdf` and page `window.print()` export directly to a user-chosen PDF path in Emacs without invoking blocking native GTK/CUPS print dialogs.
- **How ecef does it today:**
  - **CEF:** `CefPrintHandler` and `CefBrowserHost::PrintToPDF`.
- **Covered by (existing tests):** `downloads-ext`.
- **Where to look for new or better ways after upgrades:** CEF `include/cef_print_handler.h` and `CefPdfPrintSettings`.

<a id="cap-net-isolated-js-world"></a>
### Execute link hints, caret mode, and scroll helpers in isolated world 1 under strict CSP (`cap-net-isolated-js-world`)

- **Why ecef needs it:** Pages with strict `Content-Security-Policy: default-src 'none'; sandbox` block inline page scripts. Running `hints.js`, caret navigation, and scroll helpers in Chromium's isolated V8 world 1 keeps keyboard UX working on every site without leaking globals into page JS.
- **How ecef does it today:**
  - **CEF:** `CefRenderProcessHandler` and `CefV8Context` (`host/helper_main.cpp`).
- **Covered by (existing tests):** `js-world`, `csp-sandbox`, `hints`, `caret`, `scroll-e2e`.
- **Where to look for new or better ways after upgrades:** CEF `include/cef_v8.h` and `include/cef_render_process_handler.h`.

---

## 8. Lifecycle, IPC, Sandbox, and Window-Manager Teardown

<a id="cap-life-emacs-module-api"></a>
### Run non-blocking IPC (`epoll`, `pidfd_open`, `timerfd`) via the Emacs C11 dynamic module ABI (`cap-life-emacs-module-api`)

- **Why ecef needs it:** Emacs evaluates Lisp on a single thread. `module/ecef-module.c` isolates all socket I/O, host-process supervision, and watchdog heartbeats onto a background `epoll` thread and notifies Emacs through an asynchronous pipe FD (`open_channel`), keeping Emacs non-blocking.
- **How ecef does it today:**
  - **Emacs C module ABI:** `plugin_is_GPL_compatible`, `emacs_module_init`, `struct emacs_env_28` (`open_channel`, `intern`, `make_global_ref`, `make_function`, `funcall`, `is_not_nil`, `extract_integer`, `make_integer`, `make_float`, `copy_string_contents`, `make_unibyte_string`, `non_local_exit_check`). Uses GNU Emacs built with `--with-modules` (tracked on `master` / `32.0.50`, minimum module ABI Emacs 28).
  - **Emacs Lisp runtime:** `module-load`, `make-pipe-process`, `accept-process-output`, `make-process`, `start-process`, `call-process`, `delete-process`, `run-with-timer`, `cancel-timer`, `kill-buffer-hook`, `kill-emacs-hook`, `Info-additional-directory-list`.
- **Covered by (existing tests):** `ecef-module-tests`, `ecef-module-coalesce-tests`, `ecef-lisp-tests`, `nonblocking`, `lifecycle`, `bug-report`.
- **Where to look for new or better ways after upgrades:** GNU Emacs `src/emacs-module.h.in` and `etc/NEWS` ("Dynamic Modules").

<a id="cap-life-cef-process-and-sandbox"></a>
### Launch, isolate, freeze/purge, and cleanly tear down `ecef-host`/`ecef-helper` with OS sandbox (`cap-life-cef-process-and-sandbox`)

- **Why ecef needs it:** `ecef` runs GPU-only rendering (`--disable-software-rasterizer`), Linux userns/seccomp OS sandboxing (`no_sandbox = false`), portable `x86_64` binaries (`glibc >= 2.38`, `$ORIGIN` `RUNPATH`), cookie flush on shutdown, and automatic host restart on crash.
- **How ecef does it today:**
  - **CEF:** `CefApp`, `CefClient`, `CefCommandLine`, `CefCookieManager`, `CefLifeSpanHandler`, `CefParser`, `CefPostTask`, `CefDictionaryValue`, `cef_version.h`, and `scripts/patches/cef-thinlto-optimize-max.patch`.
  - **System:** `glibc >= 2.38`, runtime `dlopen` GPU probes (`libEGL.so.1`, `libGL.so.1`, `libGLX.so.0`), Linux `epoll`/`pidfd_open`/`timerfd`/userns/seccomp.
- **Covered by (existing tests):** `sandbox`, `gpu-required`, `lifecycle`, `procs`, `dist-smoke`, `ecef-chromium-flags-test`, `ecef-diag-test`.
- **Where to look for new or better ways after upgrades:** CEF `include/cef_app.h` (`CefSettings`) and Chromium Linux sandbox flags.

<a id="cap-life-ewm-and-exwm-teardown"></a>
### Coordinate buffer pairing, title/app updates, and safe teardown under EWM and EXWM (`cap-life-ewm-and-exwm-teardown`)

- **Why ecef needs it:** Under EWM and EXWM, the window manager owns the buffer representing each browser window. `ecef` pairs new surfaces/windows on creation, keeps buffer names synchronized with page titles, and avoids spurious unmaps that would cause EXWM's `exwm-manage--unmanage-window` to kill a live hidden view.
- **How ecef does it today:**
  - **EWM:** `ewm-surface-mode-hook`, `ewm-update-app-hook`, `ewm-update-title-hook`.
  - **EXWM:** `exwm-workspace-rename-buffer`, plus EXWM's `exwm-manage--unmanage-window` and `exwm-manage--kill-buffer-query-function` lifecycle behavior.
- **Covered by (existing tests):** `ewm-real-pwayl`, `exwm-full`, `exwm-crash`, `exwm-wsdel`, `lifecycle@exwm`.
- **Where to look for new or better ways after upgrades:** EWM `lisp/ewm-surface.el` and EXWM `exwm-manage.el` / `exwm-workspace.el`.
