# Compatibility Matrix

Platform, hardware, and Web API support for `ecef` (Linux `x86_64` with a hardware GPU across X11/Xwayland Emacs, EXWM, and EWM Wayland) compared against Google Chrome 159.

## 1. Platforms and windowing modes

| Platform / setup | Status | Embedding path | Notes |
|---|---|---|---|
| No-toolkit X11 Emacs on X11 (`xfwm4`, `i3`, `mutter`, `openbox`) | Supported | X11 child-window reparenting (`X11Embed` + `xcb_filter`) | Zero key grabs, anti-flicker sibling swap, HiDPI `XSETTINGS` scale. |
| No-toolkit X11 Emacs on Wayland (via rootless Xwayland) | Supported | X11 reparenting over rootless Xwayland | Verified with headless `gnome-shell` + Xwayland. |
| `pwayl` Emacs + EWM | Supported | Native Wayland top-level via CEF Views (`org.gnu.emacs.ecef`) | Native Wayland surfaces, `zwp_text_input_v3` IME, `CefWindowDelegate::CanDeactivate` (`blurs=0` on prompts). |
| PGTK Emacs + EWM | Supported | Native Wayland top-level via CEF Views (`org.gnu.emacs.ecef`) | Matches `pwayl` + EWM across all EWM test suites and recorded journeys. |
| Lucid / GTK X11 Emacs | Supported | X11 child-window reparenting | Covered in the `--wm` matrix. |
| EXWM | Supported | X11 top-level windows (`WM_CLASS` `"ecef"` / `"Ecef"`) | Dedicated EXWM suite coverage (`exwm-full`, `exwm-switch`, `exwm-crash`, `exwm-hidpi`, `exwm-wsdel`, `perm-edge-exwm`, 30m soak). |
| Standalone PGTK Emacs (without EWM) | Out of scope | — | Wayland has no client-side window reparenting; use EWM (`pwayl` or PGTK) or X11/Xwayland Emacs. |
| Software GL / headless no-GPU | Unsupported by design | — | GPU-only (`--disable-software-rasterizer`); refuses to start with a diagnostic error instead of falling back to CPU rendering. |

**Architecture and runtime requirements:** Linux `x86_64`, glibc `>= 2.38` (built inside a pinned Debian 13 rootfs), portable baseline ISA (no AVX-512), relocatable `$ORIGIN` `RUNPATH`, hardware OpenGL/DRM/Mesa GPU, and GNU Emacs built from the `master` branch (`32.0.50`, tested at commit `9bf212f7a51f`; older releases are not tested) with `--with-modules`.

## 2. Security and OS sandbox

| Mechanism | `ecef` | Google Chrome |
|---|---|---|
| Process isolation | Strict `--site-per-process` (separate renderer, GPU, network, audio/utility) | Strict `--site-per-process` |
| OS sandbox | Enabled by default (`no_sandbox = false`): Linux user + PID namespaces + `Seccomp: 2` | Identical |
| Ubuntu 24.04+ `userns` restriction | Falls back to SUID `chrome-sandbox` (`4755`); otherwise refuses to start unless `ecef-allow-no-sandbox` is explicitly set | Same |
| Very long `TMPDIR` | Aborts at startup when the Chromium `ProcessSingleton` socket path under `TMPDIR` exceeds the 108-byte `AF_UNIX` limit; use a short `TMPDIR` (for example `/tmp`) | Same |
| Emacs main-thread isolation | Pure C11 `ecef-module.so` + non-blocking `epoll` + `pidfd_open` + `timerfd` watchdog | N/A |

## 3. Media, video, and hardware acceleration

| Capability | `ecef` | Google Chrome |
|---|---|---|
| Proprietary codecs (H.264 / HEVC / AAC) | Yes (self-built CEF 160; drop-in compatible with stock CEF for free codecs) | Yes |
| Widevine DRM (EME / L3) | Opt-in, never bundled (`make fetch-widevine` or `make WIDEVINE=1` installs to `${XDG_DATA_HOME:-~/.local/share}/ecef/WidevineCdm`; auto-detects `/opt/google/chrome/WidevineCdm`). Linux L3 software decrypt only; no L1/4K HDR guarantee. | Yes (L3 on Linux; bundled) |
| VA-API hardware video decode | On by default (`ecef-hardware-video-decode` `'auto`, `AcceleratedVideoDecodeLinuxGL`; `nil` escape hatch for software decode) | Yes |
| 1080p60 / 4K60 playback | 4.3x CPU reduction at 1080p and 8.8x at 4K vs SW decode; 98.6% 60 Hz pacing parity with Chrome X11 | Yes |
| Audio output | PipeWire / PulseAudio (`AudioService`) | PipeWire / PulseAudio |
| Audible and active-media tracking | Browser-side `WebContentsObserver` (`cef-audible-state.patch`): live mode-line indicator + hidden-tab freeze exemption | Native |
| Hidden-buffer behavior | Unrendered + normal background throttling + 1–4 min `MemoryPurgeInBackground` + 5 min freeze for idle tabs; never pauses/freezes audible audio, muted playing video, WebRTC, or active capture | Reference |

## 4. Web platform and real-site compatibility

| Feature / Web API | `ecef` | Google Chrome | Notes |
|---|---|---|---|
| Modern web (JS, CSS, WASM, WebGL2, WebGPU) | Chromium 160 | Chromium 159 | Near-tip Chromium parity. |
| WebRTC (audio, video, DataChannel) | Yes | Yes | Browser-side `PeerConnectionTrackerHostObserver` exempts active calls from hidden freeze. |
| Camera and microphone (`getUserMedia`) | Yes | Yes | Per-origin Emacs minibuffer prompt; remember/revoke via `ecef-clear-permissions`. |
| Screen share (`getDisplayMedia`) | Yes (PipeWire / X11) | Yes | Minibuffer confirmation; `C-g` cancels cleanly. |
| Web Notifications | Yes | Yes | Browser-side `NotificationDisplayService::Observer` -> `ECEF_EVT_NOTIFICATION`. |
| Pointer Lock (`requestPointerLock`) | Yes (`isTrusted === true`) | Yes | Native Aura cursor lock; `<escape>`, `M-x`, `C-g` reliably unlock. |
| Async Clipboard (`navigator.clipboard`) | Yes (`blurs=0` on prompt) | Yes | Minibuffer prompt preserves page focus (`CanDeactivate` on EWM, `xcb_filter` on X11); switching Emacs buffers during a prompt blurs normally. |
| Strict CSP (`default-src 'none'; sandbox`) | Yes | Yes | Scroll, find-in-page, caret yank, `M-w`, and link hints run in isolated world 1. |
| Real-site downloads | Yes | Yes | `blob:`, `data:`, `<a download>`, hidden-iframe and self-closing-popup downloads, redirects, cookie-protected attachments, interstitial forms, delayed zips, atomic staging. |
| PDF handling | Yes (`ecef-pdf-viewer` `t` by default) | Built-in PDFium | Inline PDFs render in Chromium's built-in PDF viewer (lazy extension process); `Content-Disposition: attachment` downloads; set `ecef-pdf-viewer` to `nil` to download all PDFs to Emacs (`DocView`/`pdf-tools`). |
| HTTP Auth (401/407) and TLS cert override | Yes | Yes | Minibuffer prompts (`--disable-chrome-login-prompt`). |
| HTML5 Fullscreen | Yes | Yes | Reparent, EXWM, and EWM (`pwayl` and PGTK); `<escape>` exits cleanly. |
| Popups and JS dialogs (`alert`/`confirm`/`prompt`) | Yes | Yes | Minibuffer dialogs (`C-g` dismisses cleanly); popup disposition routing. |
| Per-view autoplay policy (`ecef-autoplay`) | Yes (`'allow`, `'muted`, `'deny`) | Site MEI | Browser-side `WebPreferences::autoplay_policy` (`cef-autoplay-policy.patch`). |

## 5. Input, focus, IME, and HiDPI

- **Emacs-first keyboard routing:** Normal mode keeps Emacs bindings; insert mode forwards keys to Chromium; `C-x`, `M-x`, and `C-g` escape cleanly; `<escape>` respects active page modals (`<dialog open>`, `aria-modal`, `:popover-open`).
- **Zero-churn minibuffer (`C-x C-f`):** No `XGrabKey` on X11; zero `NotifyGrab`/`NotifyUngrab` focus churn.
- **Link hints (`f`/`F`) and caret mode (`v`/`V`/`y`):** Isolated world 1; works under strict CSP; trusted user-gesture clicks.
- **IME (`fcitx5` / `IBus`):** X11 (`GTK_IM_MODULE` / `XMODIFIERS`) and Wayland (`zwp_text_input_v3`); candidate popup spot coordinates verified at 1x and 2x HiDPI; survives IM daemon restart; zero preedit leak on unfocus.
- **Multi-frame X11 click isolation:** Cross-frame clicks at matching window-local coordinates stay single clicks (`chromium-x11-window-click-isolation.patch`).
- **HiDPI (1x / 2x / dynamic scale):** `XSETTINGS` on X11/Xwayland and native Wayland fractional/integer scale on EWM.

**Known upstream EWM notes:**
- **EWM `'emacs` Quail (`chinese-zozy`):** Affected by an upstream EWM `ewm-layout--reading-key-p` bug (reproduces on both `ecef` and GTK4 surfaces). External `fcitx5` (`'external`) works cleanly, and `japanese` / `latin-1-prefix` work under `'emacs`.
- **PGTK Emacs + EWM with external IME (`fcitx5`/`IBus`):** PGTK Emacs defaults `pgtk-use-im-context-on-new-connection` to `t`, so `GtkIMContextWayland` stays active on Emacs frames even mid-prefix (`C-x`) when `ewm-im-provider` (formerly `ewm-text-input-provider`) is `'external` (even in plain `*scratch*`). Set `(setq pgtk-use-im-context-on-new-connection nil)` (or call `(pgtk-use-im-context nil)`) if you want external IME only inside Wayland surfaces like `ecef`, or use `pwayl` Emacs.
- **EWM screen sharing (`getDisplayMedia`):** EWM implements the GNOME Mutter `org.gnome.Mutter.ScreenCast` D-Bus/PipeWire protocol, so screen sharing under EWM requires all five of the following:
  1. **EWM built with `screencast`:** EWM's screencast feature is off by default; build `ewm-core` with `cargo build --features screencast` (requires PipeWire/SPA headers and `libclang`; `make test-emacs-ewm` enables it automatically).
  2. **`xdg-desktop-portal-gnome` (not `-wlr`):** Install `pipewire`, `wireplumber`, `xdg-desktop-portal`, and `xdg-desktop-portal-gnome`.
  3. **Proper session / portal launch** (pick one):
     - **(a) EWM session launcher:** Start EWM via its own `ewm-session` / `ewm.service` (which activates `graphical-session.target`, required by `xdg-desktop-portal-gnome.service`'s `Requisite=graphical-session.target`) and install EWM's `ewm-portals.conf` routing `default=gnome;gtk;`.
     - **(b) Self-contained launcher (`contrib/ewm-ecef-session`):** Start EWM as a display-manager session (e.g. GDM, see `contrib/ewm-ecef.desktop`) using `contrib/ewm-ecef-session`, which starts `xdg-desktop-portal-gnome` directly once EWM publishes `WAYLAND_DISPLAY`, sets `XDG_CURRENT_DESKTOP=ewm:GNOME` so the system GNOME portal config applies with no `~/.config/xdg-desktop-portal` files, and restarts `xdg-desktop-portal.service`.
  4. **No concurrent GNOME session for the same user:** A GNOME session on another VT holds `org.gnome.Mutter.ScreenCast` without `AllowReplacement`, and EWM cannot take it over (causing screen sharing to capture the inactive GNOME session or show no frames).
  5. **GTK 4.19 or newer (not Debian 13 stable):** EWM's Smithay advertises `zwp_linux_dmabuf_v1` version 6, which omits the `main_device` event. GTK 4.18 (Debian 13 ships 4.18.6) binds the advertised version without clamping and crashes in `gtk_init()` when `main_device` is missing. Every GTK 4 program crashes under EWM this way, including `xdg-desktop-portal-gnome`, so the ScreenCast backend never starts and Meet reports that screen sharing is blocked. GTK 4.19+ clamps the bind to version 5. Use Debian testing/sid (or another distribution with GTK ≥ 4.19). To check, run any GTK 4 app (e.g. `gtk4-demo`) inside EWM: an immediate crash means this issue. GTK 3 programs, including PGTK Emacs, are unaffected.
  - If `xdg-desktop-portal` started before EWM published its Wayland socket, restarting `xdg-desktop-portal.service` after EWM is up resolves the race. Note that EWM's headless test backend does not expose EWM's DRM screencast service; automated tests verify the full real `xdg-desktop-portal` + `xdg-desktop-portal-gnome` + PipeWire path in an isolated headless session while EWM's own DRM screencast is verified on real hardware.
- **Wayland-session screen sharing (GNOME / Xwayland):** Screen sharing requires a running `xdg-desktop-portal` ScreenCast backend (e.g. `xdg-desktop-portal-gnome`). If `xdg-desktop-portal` started before the Wayland compositor (so the ScreenCast backend failed to initialize), restart the user portal services with `systemctl --user restart xdg-desktop-portal-gnome xdg-desktop-portal`.
- **Emacs X11 `xselect.c` scripting note:** Programmatic `kill-new` / `gui-set-selection` calls (e.g. via `emacsclient --eval` without a preceding X11 input event on Emacs) can pass a stale `last_user_time` that X11 silently rejects while Emacs still records local ownership; interactive `M-w` is unaffected.

## 6. Post-v1.0 and explicit scope boundaries

**WebAuthn & Geolocation:**
- WebAuthn (`navigator.credentials`): CEF 160 Alloy browsers inherit Chromium's `ChromeWebAuthenticationDelegate`, `AuthenticatorRequestScheduler::CreateRequestDelegate`, and `AlloyWebContentsDialogHelper` (`WebContentsModalDialogManager`), so Chromium's built-in modal WebAuthn/CTAP2 dialog and browser-process `/dev/hidraw*` USB FIDO2 discovery work without extra flags or CEF permission callbacks (provided standard OS `udev` permissions on `/dev/hidraw*`). Physical hardware keys remain unverified in automated tests and there is no built-in passkey-manager UI.
- Geolocation is off by default (`ecef-enable-geolocation` is `nil`, denying geolocation requests without prompting); set `ecef-enable-geolocation` to `t` (and restart `ecef-host`) to enable geolocation permission prompts.

**Explicitly out of scope** (handled in Emacs if desired):
- Chrome browser extensions (`chrome.runtime` / WebExtensions)
- Built-in password manager and form autofill (`--password-store=basic`)
- Built-in Chromium spell checker
- Google Safe Browsing and Google Account Sync (`--disable-sync`, `--disable-component-update`)
- Global history, bookmarks, or browser URL bar
