# Changelog

All notable changes to `ecef` are documented in this file.

**Engine upgrade policy:** Every CEF / Chromium version bump or patch-set update gets its own entry here recording the exact `CEF <x> / Chromium <y>, patch_set <z>` versions along with any security-relevant Chromium CVE/advisory notes.

---

## [1.7.0] - 2027-01-01

A cleanup release: no engine or protocol changes. User-visible changes are limited to the default bug-report directory and fixing a first-prompt focus race under EWM on a fresh profile; the rest tidies the build, test, and remote-build tooling.

### Engine
- Unchanged: CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`, `patch_set 3dfe8d553cf810a3` (no patch files modified).

### Changes
- `ecef-bug-report-directory` now defaults to `${XDG_STATE_HOME:-~/.local/state}/ecef/bug-reports/` (next to `ecef-host-log-file`) instead of `~/ecef-bug-reports/`, so reports no longer create a directory in the home folder. Set the option to keep the old location.
- The from-source CEF build directory (`CEF_WORK`, used by `make cef`, `make cef-args`, and `scripts/build-cef.sh`) now defaults to `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-build/` instead of `~/cef-build/`. An existing checkout is not moved; to keep using it, pass `CEF_WORK=~/cef-build` (moving a Chromium tree forces a full rebuild).
- `make remote-check` (`scripts/remote-shard.py`) now runs each remote task detached (in a `tmux` session, or via `setsid` without tmux) with its log and exit status in `<remote-dir>/jobs/`, and polls it, so a dropped ssh connection no longer kills a long build or fuzz task.
- `make remote-check` keeps its remote work directory in `~/.cache/ecef/remote-work` (was `~/ecef-remote-work`; set `ECEF_REMOTE_WORKDIR` to change it), deletes stale git-ignored files there, and refuses tasks that compile against CEF (`ctest`, sanitizer builds, `dist`) unless `--cef-root` names a CEF binary distribution on the build hosts, instead of starting a Chromium checkout.

### Bug Fixes
- Under EWM, opening the URL/search prompt (`ecef-open`) in a fresh profile with an empty `ecef-url-history` could lose keyboard focus back to the browser surface if a late compositor focus event arrived, sending typed keys to the page instead of the minibuffer. `ecef--read-url` now wraps candidates in `completion-table-dynamic` so `minibuffer-completion-table` is always non-nil and EWM pins the prompt.
- Test and benchmark scripts now default to the pinned test Emacs (`make test-emacs`) instead of the first `emacs` on `PATH`, so running one on its own (e.g. `make bench`, `make wpt-smoke`) no longer uses the developer's own Emacs.
- `make deps` now installs `libxcb-xinput-dev`, and the build's dependency check looks for `xcb/xinput.h`; before, a fresh host failed halfway through compiling `host/xcb_filter.cpp`.

---

## [1.6.0] - 2026-12-30

### Engine
- CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`, `patch_set 3dfe8d553cf810a3` (added `scripts/patches/chromium-skip-empty-video-frame-on-page-hide.patch`).

### Bug Fixes
- Eliminated the 1–2 frame blank video-rectangle flash when switching back to a tab playing HTML5 `<video>` (such as YouTube) after >500 ms hidden under EWM / Wayland. Previously, `WaylandWindowOcclusion` mapped `xdg_toplevel::State::Suspended` to `VideoFrameSubmitter::SetIsPageVisible(false)` while `ui::Compositor` stayed visible, so `VideoFrameSubmitter::SubmitEmptyFrame()` fired 500 ms after hiding and overwrote the video rectangle in the suspended `wl_buffer` with the page/container background (`5/20 -> 0/20` on a local barcoded `<video>` page, `10/21 -> 0/10` on YouTube; static pages stay `0/20`). Added `chromium-skip-empty-video-frame-on-page-hide.patch` gating `SubmitEmptyFrame()` for in-viewport occluded videos behind `SubmitEmptyVideoFrameWhenPageHidden` (disabled on Wayland in `host/chromium_flags.h`), while keeping offscreen-video eviction, `SetNeedsBeginFrame(false)`, and `WebMediaPlayerImpl` background throttling intact (ADR-004).
- Avoided a redundant CDP `Page.setWebLifecycleState("active")` call on Wayland `xdg_toplevel::suspended` resume in `View::resumeFromFreeze()`, which hit `DCHECK_NE(Visibility::VISIBLE, GetVisibility())` in `WebContentsImpl::SetPageFrozen()` under DCHECK CEF builds because un-suspending already transitions `WebContents` to `Visibility::VISIBLE` and unfreezes the page automatically.

---

## [1.5.0] - 2026-12-29

### Engine
- Unchanged: CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`, `patch_set 5c2fc8f0921381e8` (no patch files modified).

### Bug Fixes
- Eliminated the brief blank (`#f6f5f4`) flash when switching back to an `ecef` buffer (for example from `*scratch*` via `tab-bar-mode`) under EWM / Wayland. Previously, `View::setVisible(false)` hid the child `CefBrowserView` inside the still-mapped `CefWindow`, causing Chromium Views to commit an empty background buffer while hidden. `ecef-host` now enables Chromium's `WaylandWindowOcclusion` feature and probes `xdg_wm_base` version at startup: on `xdg_wm_base >= 6` compositors (which send `xdg_toplevel::State::Suspended`), `CefBrowserView` stays visible so the last rendered frame remains intact while hidden views still drop to `visibilityState = "hidden"`, `rAF = 0`, and idle throttling/freeze; on legacy Wayland compositors (`xdg_wm_base < 6`), `ecef-host` falls back to `CefBrowserView::SetVisible(bool)` (ADR-004).
- Added compatibility for EWM's `ewm-text-input-*` to `ewm-im-*` symbol rename (`ewm-im--composing`, `ewm-im-provider`, `ewm-im--client-active`) while preserving fallback support for older EWM builds, and updated pinned test `pwayl` Emacs and EWM versions to upstream HEAD.

---

## [1.4.0] - 2026-12-26

### Engine
- Unchanged: CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`, `patch_set 5c2fc8f0921381e8` (no patch files modified).

### Features
- **Install as an Emacs package:** `ecef` installs with `use-package :vc` or `package-vc-install` (`:lisp-dir "lisp"`; the default `:last-release` installs the latest release) or from an ELPA tarball (`make elpa`). The first `M-x ecef` asks before downloading the matching **native bundle** (`ecef-module.so`, `ecef-host`, `ecef-helper` and the CEF runtime, ~180 MB) in the background, verifies it against the SHA-256 recorded in the tagged Lisp and its own `SHA256SUMS`, installs it inside the package directory and opens the page. After a package update the next `M-x ecef` offers the matching bundle; `ecef` never runs a bundle built for another version. New commands `ecef-install-native`, `ecef-install-native-from-file` (offline machines) and `ecef-native-info`, and option `ecef-native-download-url` (mirrors). Source builds and full-tarball installs are detected and never prompted (ADR-024).
- The Lisp now checks the host's protocol version at startup and, on a mismatch (for example newer Lisp with an older native bundle), stops the host with a message naming the fix instead of driving it.
- **Local video player (`M-x ecef-play-video`):** plays local video and audio files with Chromium's codecs (including proprietary codecs and VA-API decode) in a full-window player page with native controls and keys (`SPC`, arrows, `f` fullscreen, `m`, `[` / `]`), reports unsupported files, and shows a small sibling `.vtt` or `.srt` (converted in Lisp) as subtitles. `ecef-dired-play-video` plays the Dired file at point (extensions in `ecef-dired-video-extensions`); ecef adds no hooks, key bindings or file associations, so users bind it themselves. No web permission is widened (ADR-025).
- **Native bundle release asset:** `make dist` also writes `ecef-native-vX.Y.Z-linux-x86_64.tar.gz` (+ `.sha256`) from the same build as the full tarball, which is still published.

### Maintenance & Workflow
- The release commit now bumps `lisp/ecef.el`'s `Version:` header together with the native bundle pin, after `make dist` from the version-bump commit; the CMake version fallback, the release gate's run label and `M-x ecef-bug-report` read `ecef-version` instead of that header (ADR-024).
- Added hermetic ERT tests for the installer (`lisp/test/test-ecef-native.el`: layout detection, prompt, checksum and truncation refusals, interrupted downloads, version mismatch, offline install, `url-retrieve` fallback, byte-compiling and loading with no native code) and a GPU end-to-end test (`tests/test_native_install.py`: a local repository replaying bump, pinned release and later commits; `package-vc-install :last-release` and `use-package :vc` must install pinned Lisp; download prompt, restart, ELPA tarball with offline install; all in private homes with a home-directory guard). `tests/test_dist_smoke.py --native-tarball` boots a relocated package layout from the native bundle and checks its binaries are byte-identical to the full tarball's; the release gate runs both when the native bundle sits beside `--dist-tarball`.

## [1.3.0] - 2026-12-24

### Engine
- Unchanged: CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`, `patch_set 5c2fc8f0921381e8` (no patch files modified).

### Features
- **Media sniffer & HLS downloader (`M-x ecef-media-download`):** Passively detects HLS (`.m3u8`) and direct video/audio resources loaded by the current page (`View::OnResourceResponse`, excluding `.ts`/`.m4s` segments and `blob:` URLs), probes HLS master playlists for variant resolution/bitrate and separate audio renditions, and downloads via CEF's own network stack (`CefURLRequest` in the page's request context so cookies never appear on child command lines) into `ecef-media-download-directory` (`~/Downloads`) without clobbering existing files. Optional system `ffmpeg` remuxes local HLS segments (including AES-128 and separate audio) with `-protocol_whitelist file,crypto -allowed_extensions ALL -c copy`; direct files reuse CEF `StartDownload` without `ffmpeg`. Refuses DRM-protected (`SAMPLE-AES*`, Widevine/FairPlay `KEYFORMAT`, `skd://`) and live streams (no `#EXT-X-ENDLIST`) with clear messages (ADR-021).
- **Downloads manager (`*ecef-downloads*`, `M-x ecef-downloads`):** Unified buffer for direct and HLS downloads showing progress (segments done/total, bytes, speed), with `k` to cancel (stopping requests/remux and cleaning temporary files), `RET` to open the downloaded file, and `d` to open its directory in Dired.

### Bug Fixes
- Prevented a late EWM `map-surface` event from clobbering the selected window when a newly paired `ecef` surface buffer is already displayed in a split or another visible window, by registering a feature-detected `ewm-place-surface-functions` handler (`ecef--ewm-keep-existing-window`).
- Entered insert mode (`ecef--set-buffer-focus`) before replying `accept` to `pointer-lock` permission requests (interactive and cached) in `lisp/ecef.el`, fixing a race where `UI_REQUEST` from a page-mode click could beat `__ecef_focus_click` so pointer lock activated while `ecef--insert` was `nil`, causing `<escape>` to leak `ESC` to Emacs instead of unlocking cleanly inside insert mode.

### Documentation
- Documented that EWM screen sharing needs GTK >= 4.19: Debian 13's GTK 4.18 binds EWM's advertised `zwp_linux_dmabuf_v1` v6 unclamped and crashes in `gtk_init()`, so `xdg-desktop-portal-gnome` never starts under EWM (`README.md`, `docs/compatibility.md`).

### Maintenance & Workflow
- Added a staged, monthly-capable CEF/Chromium upgrade handbook and compatibility checks (`S0`–`S8`, user-initiated only; ADR-022):
  - Rewrote `docs/agents/cef-upgrade.md` as a staged handbook of copy-pasteable recipes and judgement notes with exit criteria, suggested external upgrade notes format, agent roles, 2-day timebox, escalation and security-release policies, and lessons encoded from the CEF 158 -> 160 upgrade; documented existing test coverage and prose drop conditions for every patch in `docs/patches.md`; updated `docs/agents/maintenance.md` (CEF update cadence) and `AGENTS.md`.
  - Added hermetic UA / Client-Hints version-consistency check (`tests/ua_client_hints_test.py`) and optional web-platform feature matrix tool (`tests/web-feature-matrix/`).
- Added `tests/version-consistency-test.py` (CEF pin, engine patch count, and release-version consistency across `Makefile`, `README.md`, `docs/`, and `CHANGELOG.md`), made `scripts/pack-upload.sh` compute the bundled patch count, made the release gate's quiet A/B fail when the two builds sit on different filesystem types (and extract the previous release onto the candidate's filesystem by construction), and added a fail-fast `AF_UNIX` socket-path length guard on the exact Emacs daemon socket in `tests/ewm-real.sh` and `tests/ewm-ime.sh`.
- Added [docs/integration-points.md](docs/integration-points.md), a capability-by-capability description of how `ecef` integrates with GNU Emacs, `pwayl`/PGTK, EWM, EXWM/`xelb`, CEF/Chromium (including every engine patch) and system packages: what each mechanism is for, which existing tests cover it, and where to look for better upstream ways after an upgrade.
- Added the dependency-upgrade handbook in [docs/agents/dependency-upgrade.md](docs/agents/dependency-upgrade.md) with a copy-pasteable isolated batch-Emacs symbol probe (ADR-023).
- Gave `tests/run-suite.py` and test-impact selection one shared, deterministic suite scheduling order (`tests/suite_order.py`).
- Hardened `tests/release-gate.py`'s artifact pruner to never delete the `--prev`/resolved baseline directory or any directory prefixed with a release git tag (e.g. `v1.2.0-c961fd6-soak`), logging both kept and pruned directories.
- Preserved diagnostic logs and diff artifacts of failed functional suites under `artifacts/failed-suites/` in `tests/release-gate.py` before temporary scratch directories are removed, so gate failures always retain post-mortem evidence.
- Fixed a race in `tests/goldens.el` where the HiDPI page's device-pixel-ratio badge could be captured before the requested scale applied, and refreshed five golden images that still showed pre-rename header and mode-line text (text-only differences; SSIM threshold unchanged).
- Isolated reference Google Chrome runs in `bench/bench-chrome.py` (shared by `bench/bench-std.py`) and `bench/bench.py` with private `HOME`/`XDG_*_HOME` directories and `GTK_IM_MODULE=gtk-im-context-simple` (clearing inherited `IBUS_ADDRESS`, `XMODIFIERS`, and `QT_IM_MODULE`), preventing stale host IBus bus files from dropping synthetic key events during keyboard-latency benchmarks (with offline CTest coverage in `tests/bench_chrome_isolation_test.py`).
- Fixed a test-harness measurement race in `tests/hidden-resources.el` and `tests/hidden-resources-ewm.{el,sh}` where Emacs's `url-retrieve-synchronously` raced HTTP/1.0 EOF (missing `Content-Length`) under parallel load, returned `nil`, and silently coerced the `/counts` sample to `0` (producing spurious negative network rates): added `Content-Length` to the test servers and replaced `url-retrieve-synchronously` with a dedicated `make-network-process` socket read that signals loudly on failure.

---

## [1.2.0] - 2026-12-20

### Engine
- Added `scripts/patches/chromium-x11-dri3-modifiers.patch` (Patch #10, `patch_set 5c2fc8f0921381e8`, same pinned CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19`) implementing DRI3 >= 1.2 `PixmapFromBuffers` with explicit DRM format modifiers in `NativePixmapEGLX11Binding` and `GetSupportedModifiers` probing in `OzonePlatformX11`, keeping Patch #9's `LINEAR` path and pre-frame-1 software-decode safety net as automatic fallbacks (ADR-020). Verified on an Intel Meteor Lake laptop (`iHD` driver, X11 Emacs): DRI3 1.2 tiled import (`0x100000000000009`) active with clean hardware video decode.

### Bug Fixes
- Refreshed `ECEF_CMD_DIAG` synchronously in `M-x ecef-info` so the live VA-API decode path (`hw + <modifier> (DRI3 1.2)`, `hw + LINEAR`, `hw + implicit`, or `sw-fallback`) is always displayed even before a manual diagnostic query.
- Added a mid-preedit `C-x b` regression test under `fcitx5-chewing` in `tests/ewm-ime.el` (gated on `pwayl`; allowlisted upstream-EWM skip on PGTK where upstream EWM's `update_text_input_focus` activates `GtkIMContextWayland` during keyboard capture).
- Integrated Wayland/EWM DevTools (`M-x ecef-devtools`) as a managed `*ecef-devtools*` Emacs buffer via `createPopupView` and a Chrome-style `WaylandWindowDelegate` while preserving `CEF_RUNTIME_STYLE_CHROME`.
- Added optional `"hold_focus"` to `ECEF_CMD_SET_FOCUS` and a hint-focus hold in `lisp/ecef-hints.el` (plus EWM layout refresh on finish and a Quail composition guard on `ewm-layout--reading-key-p`) so link hints on EWM do not fire `window.blur` and dismiss blur-sensitive dropdown menus before the hint click lands (verified on real hardware under EWM with Google Meet link hints).
- Deduplicated VA-API runtime log parsing onto `collectVaapiDiagnostics`'s worker thread (`host/diag.cpp`), removing synchronous `TID_UI` log scanning in `host/host.cpp` and the duplicate Lisp log parser in `lisp/ecef.el`.
- Enabled caret and visual selection mode (`ecef-caret`) inside visible readonly `<textarea>` elements using `selectionStart`/`selectionEnd` and `.value` navigation while preserving normal DOM text preference on pages with overlaid textareas.
- Improved Wayland `org.freedesktop.portal.ScreenCast` unavailability diagnostics (`host/desktop_portal.h`): logged the exact failing probe stage and `GError` message, showed a one-time user-facing Emacs message and `*ecef-console*` error with actionable GNOME or EWM hints (while preserving fail-closed semantics), added passive portal backend/unit-state diagnostics and Wayland/D-Bus session environment status to `M-x ecef-bug-report`, shipped `contrib/ewm-ecef-session` + `contrib/ewm-ecef.desktop` (EWM + `pwayl` screen sharing verified via `contrib/ewm-ecef-session` as a GDM session), and added an isolated real-portal Wayland screen-share E2E test (`tests/wayland_portal_e2e.py`).
- Added optional `"permission"` key to `ECEF_CMD_CLEAR_PERMISSIONS` so `ecef-site-settings-revoke` revokes only the selected `(origin . permission)` in CEF without wiping other permissions granted to the same origin.
- Saved and zeroed `tab-bar-lines` in `ecef--handle-fullscreen` (restoring it on exit) and added a 5-second idle fullscreen hold regression test (verified on real hardware: YouTube fullscreen controls auto-hide cleanly).

### Maintenance & Workflow
- Added test-impact selection (`tests/test_impact.py`, `--changed-base`), parallel phase execution (`--parallel-phases`, running quiet `performance` exclusively first and then `soak` in parallel with `functional`/`journeys`), remote-sharded fuzzing (`--remote-hosts`), per-phase wall-time budget tracking (`fast <= 45 min`, `nightly/release <= 2 h`), and the one-command `make rc` (`scripts/rc.sh`) RC pipeline.
- Added `scripts/remote-shard.py` (`make remote-check`) to automatically shard CPU-only tasks (`lint`, `ctest`, sanitizer builds, per-target fuzzers, `ihd-contract`, `ceftests-build`, `dist`) across configured remote build hosts (`ECEF_REMOTE_HOSTS`) with persistent cached incremental build directories and graceful local fallback.
- Deduplicated overlapping test suites (removed `gpu-x-test`, `release-gate-test`, `vaapi-modifier` from Tier 1 and `goldens@xfwm4`, `hwdec-mse@xfwm4` from Tier 2 without coverage loss; added `ime` to `JOURNEYS_COVERED_SUITES` and `--skip-covered-by` to `tests/release-gate.py`; wired `lisp/test/test-ecef-polish.el` into CTest) and replaced blanket `SERIAL_SUITES` serialization in `tests/run-suite.py` with resource-specific locks (`/dev/video10`, live-network cap, headless EWM concurrency, and quiet-perf exclusivity only).
- Evicted `cachedDescendants_` entries alongside `hiddenStateCache_` in `X11Embed::clearWindowHiddenStateCache` so torn-down browser XIDs do not linger in the descendant cache.
- Replaced ordinary least squares with a robust Theil-Sen median-slope tail estimator in `tests/release-gate.py` (`plateau_growth`) and `tests/soak.el` (`ecef-soak--plateau-growth`), preventing transient final-sample V8/GC spikes from causing false soak failures without loosening the 5% growth limit.
- Allocated an exclusive private X display for `ceftests` and other focus-sensitive single-display suites in `tests/release-gate.py` (clearing inherited `ECEF_TEST_DISPLAY` so `scripts/run-ceftests.sh` never reuses a shared display).
- Standardized the quiet-measurement lock path on `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` across `scripts/perf-run.sh`, documentation, and regression checks.
- Documented infrequent, user-initiated CEF updates (stating the security trade-off of skipping intermediate point releases plainly), symmetric A/B filesystem/path parity, reviews-first flow, post-gate change classification, and fast/nightly gate targets in `docs/agents/maintenance.md` and `docs/agents/release-process.md`.

---

## [1.1.0] - 2026-12-19

### Engine
- **CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`** (branch `8195`, commit `2ac1e63c992fa2987abb5eb247cd9a2c794cd526`), `patch_set 908181726b996f81`.
- Nine minimal patches in `scripts/patches/`: added `cef-desktop-capture-source.patch` (`CefMediaAccessCallback::ContinueWithDesktopSource()` for per-request monitor/window selection and `MediaStreamDevice::display_media_info` in `getDisplayMedia()`) and `chromium-vaapi-linear-x11-import.patch` (`ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` omitting `kVideoProcessWrite` on `PIXEL_FORMAT_ARGB` VPP surfaces, requesting `DRM_FORMAT_MOD_LINEAR` for `VA_RT_FORMAT_RGB32`, and latching software decode before frame 1 if a driver exports an explicit non-linear modifier).

### Highlights
- **CEF 160 upgrade & performance:** Upgraded from CEF 158 to CEF 160 (`160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`), trimming 5-view stripped memory footprint by **-3.4 MB PSS** (`410.30 -> 406.90 MB`, `-0.83%`, `p = 0.0041`; host PSS `-4.0 MB`) with standard benchmarks at **Speedometer 3.1 `21.22`**, **MotionMark `3860.6`**, and **JetStream 3.0 `649.0`** and idle/scroll/video CPU unchanged (see `docs/performance.md`).
- **Screen and window sharing:** Per-request monitor (XRandR) and window (`XID`) source selection on X11 plus Screen/Window selection for the Wayland `xdg-desktop-portal`, rejecting `getDisplayMedia()` early with `NotAllowedError` when the ScreenCast portal is absent.
- **PDF export and `window.print()`:** Added `M-x ecef-print-to-pdf` (`ECEF_CMD_PRINT_TO_PDF` / `ECEF_EVT_PRINT_RESULT`), `ecef-print-background`, and `CefPrintHandler` interception of `window.print()` into an Emacs destination prompt without blocking on GTK/CUPS dialogs.
- **Developer tools and console:** Added `M-x ecef-devtools` (`ECEF_CMD_DEVTOOLS`, `*ecef-devtools*` top-level DevTools buffers on X11 and Chrome-style DevTools popups on Wayland/EWM), an Inspect context-menu item, opt-in `ecef-remote-debugging-port`, and `M-x ecef-console` / `*ecef-console*` (`ECEF_EVT_CONSOLE`, `ecef-console-log`).
- **Site permissions & settings UI:** Persisted remembered site permissions across restarts (`ecef-permission-file`, atomic `0600` writes) and added `M-x ecef-site-settings` (`ecef-site-settings-mode`) to inspect and revoke entries.
- **Cookie persistence:** Flushed the cookie store on shutdown and view close so rapid restarts do not drop buffered SQLite cookies, and added opt-in `ecef-persist-session-cookies`.
- **External URL schemes and navigation:** Intercepted non-web URL schemes with an Emacs confirmation prompt before launching `xdg-open` asynchronously, added mouse Back/Forward (`Button8`/`Button9`) support on X11 and Wayland, and expanded localhost and RFC 1918 LAN URLs to `http://` instead of `https://`.
- **Clipboard, dialogs, certificates, and search:** Switched paste to native Chromium `Paste()`, used in-process CDP `Input.insertText` for race-free plain-text yank, removed automatic insert-mode clipboard sync so Chromium-owned rich clipboard formats (`text/html`, `image/png`) are never overwritten, fixed context-menu Copy racing, made `window.alert()` block in the minibuffer until dismissed, improved TLS certificate error prompts with readable SSL error details and accurate main-frame URL tracking, and fixed incremental `ecef-isearch` jumping across matches per keystroke.
- **X11/HiDPI, teardown, downloads, and prompt safety:** Fixed 4× HiDPI double-scaling when `XSETTINGS` omits `Gdk/UnscaledDPI` (preserving clean 2× scaling), parked reparented X11 containers before `ECEF_CMD_DESTROY_VIEW` so `kill-buffer` immediately followed by `delete-frame` cannot wedge the GPU process, suppressed native Chromium dialogs (`beforeunload`, JS dialogs, file choosers, context menus) during view teardown, auto-closed blank new buffers when an initial navigation turns into a download, and deferred blocking UI prompts outside `accept-process-output` or an active minibuffer.
- **VA-API X11 `LINEAR` VPP allocation & hardware diagnostics:** Restored linear VPP `RGB32` surface allocation under X11/Xwayland DRI3 import (`chromium-vaapi-linear-x11-import.patch`), added a pre-first-frame non-linear modifier software-fallback safety net, surfaced the active decode path (`hw + LINEAR`, `hw + implicit`, or `sw-fallback`) and VPP DRM modifier via `ECEF_EVT_DIAG` and `M-x ecef-info`, and added the portable `tools/ecef-va-probe` diagnostic tool (`make va-probe`).
- **Release gate & hardware contract coverage:** Added the isolated headless Wayland + Xwayland session suite (`tests/wayland-xwayland-session.sh`), the pinned mock-i915 Intel `iHD` VA-API contract test (`tests/vaapi/ihd_contract_test.py`) across MTL/ARL/ADL PCI IDs, and loud skip enforcement (`SKIP_ALLOWLIST` and per-skip gate reporting in `tests/release-gate.py`).
- **Environment & configuration options:** Added `ecef-host-extra-env` for passing host-only environment variables (such as X11 IM settings), opt-in `ecef-enable-geolocation` (off by default), and fullscreen border/key custom sync improvements.
- **Responsiveness & idle-wakeup optimizations:** Skipped redundant idle watchdog `PING` ticks on recent socket traffic, lazily formatted `*ecef-event-log*`, coalesced EWM mode-line redisplay, skipped empty-preedit `Input.imeSetComposition` CDP calls on X11 blur, cached X11 focus child and `_NET_WM_STATE_HIDDEN` state, and avoided JSON serialization on fire-and-forget scroll JS.

---

## [1.0.0] — 2026-12-18

### Engine
- **CEF `158.0.7+g8900448+chromium-158.0.8127.108` / Chromium `158.0.8127.108`**, `patch_set 6b7e76adae4c194c`
- Built with `proprietary_codecs=true`, `ffmpeg_branding="Chrome"`, ThinLTO max optimization (`-Wl,--lto-O2`), VA-API hardware video decode (`AcceleratedVideoDecodeLinuxGL`), and Chromium's OS sandbox enabled by default (`Seccomp: 2` + user/PID namespaces on renderers and sandboxed utilities).
- Seven minimal patches in `scripts/patches/`: `cef-audible-state.patch`, `cef-autoplay-policy.patch`, `cef-native-browser-apis.patch`, `cef-x11-window-destroy-order.patch`, `cef-thinlto-optimize-max.patch`, `chromium-angle-glx-window-check.patch`, `chromium-x11-window-click-isolation.patch`.

### Highlights
- Out-of-process CEF 158 browser host (`ecef-host` + `ecef-helper`) paired with pure C11 dynamic module (`ecef-module.so`) and `ecef-page-mode` Lisp UI.
- Full support across all four platform targets: X11 embedded (no-toolkit/Lucid/GTK, including Xwayland), EWM + `pwayl`, EWM + PGTK, and EXWM.
- Chrome-matching hidden-tab policy (stop painting + background throttling, playing media/WebRTC/capture exempt, 5-minute freeze for silent idle views).
- Default `SpareRendererForSitePerProcess` enabled (`66.0 -> 45.0 ms` warm first paint for `+5.5 MB` PSS) and upstream `MemoryPurgeInBackground` (1–4 min).
- Opt-in Widevine L3 DRM support (`make fetch-widevine` / `make WIDEVINE=1` and per-user auto-detection; never bundled).
- Unified `Makefile` for both developer from-source builds (`BUILD-MANIFEST` parity verification) and relocatable prebuilt release tarballs (`make dist`).
