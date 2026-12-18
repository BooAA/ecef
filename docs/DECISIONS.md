# Architecture Decision Records

In plain words: this file explains *why* `ecef` is built the way it is — including ideas we tried, measured, and rejected — so future contributors do not repeat dead ends. See [glossary.md](glossary.md) for any unfamiliar terms.

---

## ADR-001: Draw into a native window instead of copying pixels off-screen (OSR)

CEF supports both windowed rendering (direct Chromium Aura/Ozone to X11/Wayland) and off-screen rendering (`windowless_rendering_enabled = true`, `OnPaint` callbacks).

**Decision:** Use windowed rendering with the Alloy runtime style (`CEF_RUNTIME_STYLE_ALLOY`, no Chrome toolbar or tab strip) across X11 embedded, EXWM top-level, and EWM Wayland (`CefBrowserView` + `CefWindow`).

**Rejected alternatives:**
- *Off-screen rendering (OSR):* Forces either CPU pixel readback or a custom host GL/DMA-BUF compositor, complicates zero-copy VA-API video decode, and requires manually re-implementing cursor shapes, IME candidate rectangles, touch/wheel physics, and fractional scaling.
- *Chrome runtime style:* Injects Chrome browser toolbars and tab strips that conflict with Emacs's buffer-per-page model.

**Evidence:** Zero-copy VA-API (`tests/video-pixels.el`, `tests/hwdec-mse.el`), native Wayland fractional scale (`tests/ewm-hidpi.el`), native IME (`tests/ime*.el`, `tests/ewm-ime.el`), and 60 Hz Chrome-parity scroll cadence (`bench/bench.py`).

---

## ADR-002: Filter Chromium's XCB events instead of grabbing keys or using a focus proxy

In X11 embedded mode, Chromium creates `browserXid_` on its own private XCB connection and selects XInput2 `XI_KeyPress`/`XI_KeyRelease`. Because X11/XI2 event masks are per-client, `ecef-host`'s separate Xlib connection cannot clear Chromium's key mask while Emacs holds focus in normal mode. Hovering over an unfocused view would otherwise swallow Emacs keystrokes.

**Decision:** Interpose `xcb_poll_for_event` and `xcb_poll_for_queued_event` in `host/xcb_filter.cpp` on Chromium's XCB connection (skipping `X11Embed`'s own connection to prevent self-deadlock) to forward unfocused key presses to Emacs via `XSendEvent`, suppress spurious ancestor `FocusOut`, and drop WM grab/ungrab boundary `Enter`/`Leave` noise.

**Rejected alternatives:**
- *Container-scoped `XGrabKey`:* Raced with WM shortcuts, broke global WM bindings while hovering over a view, and generated `NotifyGrab`/`NotifyUngrab` focus churn on the Emacs frame (`C-x C-f` minibuffer churn dropped from 21 to 0 once removed).
- *X11 focus proxy window:* Broke click-to-focus window managers and disrupted XIM/GTK IME candidate positioning and focus tracking.

**Evidence:** `tests/keys.el`, `tests/focus.el`, `tests/focus-race.el`, `tests/focus-fuzz.el`, `tests/click-blur.el`, and `tests/ime*.el` across `--wm none|xfwm4|mutter-like|exwm`.

---

## ADR-003: Fix cross-frame double-click merging in Chromium instead of rewriting X11 events

Clicking at matching window-local `(x, y)` coordinates across two distinct X11 Emacs frames within 500 ms caused Chromium's process-global `ui::MouseEvent::last_click_event_` to promote a single click in the second frame (or back in the first) into a double or triple click, selecting all text in an input field.

**Decision:** Reset `last_click_event_` in `ui::CreateMouseEvent` (`ui/events/x/x11_event_translation.cc`) whenever `kMousePressed` targets a different `x11::Window` (`scripts/patches/chromium-x11-window-click-isolation.patch`).

**Rejected alternatives:**
- *Shifting X11 event timestamps backward in `xcb_filter.cpp`:* Violated Blink's `SoftNavigationHeuristics` / `PerformanceEventTiming` invariant (`TimeOrigin() > ReferenceMonotonicTime()`), causing renderer `SIGTRAP` crashes on SPAs such as YouTube.
- *Mutating X11 modifier masks (`Mod3`):* Corrupted keyboard layouts that map `Mod3` to `Hyper` or `ISO_Level5_Shift` (such as Neo2).
- *Perturbing `(event_x, event_y)`:* Shifted the actual click target.

**Evidence:** `tests/mouse-ext.el`, `tests/focus.el`, `tests/youtube-ui.el`, `tests/yt-nav.el`.

---

## ADR-004: Hide native windows and freeze after 5 minutes instead of calling OSR `WasHidden`

Hidden Emacs browser buffers must stop painting and throttle background timers like Chrome, never pause playing media (audible audio, muted video, WebRTC, or active capture), and freeze silent idle buffers after ~5 minutes.

**Decision:** Never call `CefBrowserHost::WasHidden()`. On X11, unmap `containerXid_` and set `_NET_WM_STATE_HIDDEN` on `browserXid_` (also tracking the outer Emacs frame's hidden/iconic state). On Wayland, call `CefBrowserView::SetVisible(bool)`. Schedule CDP `Page.setWebLifecycleState("frozen")` after 5 minutes (`freezeDelayMs_ = 300000`), gated by `View::canFreeze()`'s 10-condition guard.

**Rejected alternatives:**
- *`CefBrowserHost::WasHidden(true)`:* OSR-only in CEF; triggers DCHECKs and broken state transitions on windowed Alloy views.
- *Immediate freeze on hide:* Broke background audio/video playback, WebRTC calls, and short buffer-switch responsiveness.

**Evidence:** `tests/hidden-resources.el` (`xfwm4`, `exwm`, EWM `pwayl` and PGTK), `tests/framehidden.el`, `tests/lifecycle.el`, `tests/webrtc.el`.

---

## ADR-005: Keep Chromium's spare renderer enabled for faster new pages

An early configuration passed `--disable-features=SpareRendererForSitePerProcess` on the assumption that an idle spare renderer cost ~60 MB of RAM.

**Decision:** Keep Chromium's default `SpareRendererForSitePerProcess` enabled in `host/chromium_flags.h`.

**Rejected alternative:** Disabling the spare renderer saved only 5.45 MB PSS at 5 views (6.87 MB at 1 view) because ~94% of the spare renderer's ~77 MB RSS is copy-on-write shared (`libcef.so`, `v8_context_snapshot.bin`, `icudtl.dat`), while penalizing warm first paint by +21 ms (+47%).

**Evidence:** Quiet interleaved 5-pair A/B (`cpu_busy = 6.13%`): warm `first_paint_ms` improved from 66.02 ms to 45.01 ms (-31.8%, 5/5 pairs with zero overlap) for +5.45 MB PSS at 5 views and 0.00% idle CPU. Per-PID `smaps_rollup` confirmed the spare (4.87 MB private dirty) is consumed cleanly on new-view open.

---

## ADR-006: Keep Chromium's 1–4 minute background cache purge instead of a 10–15 s override

An early experiment passed `MemoryPurgeInBackground:memory_purge_background_min_delay/10s/memory_purge_background_max_delay/15s` to purge hidden renderer caches aggressively.

**Decision:** Keep Chromium's upstream 1–4 minute `MemoryPurgeInBackground` default in `host/chromium_flags.h`.

**Rejected alternative:** The 10–15 s override evicted V8, Oilpan, and Skia caches during ordinary short Emacs buffer switches, causing unnecessary re-rasterization and JS recompilation without improving steady-state memory on long-lived background tabs (which are already purged at 1–4 min and frozen at 5 min).

**Evidence:** `host/chromium_flags.h`, `tests/hidden-resources.el`, 60-minute soak stability.

---

## ADR-007: Keep glibc `malloc` (reject `mallopt` and PartitionAlloc-Everywhere)

Official Linux CEF builds set `use_partition_alloc_as_malloc=false` (so `libcef.so` uses glibc `ptmalloc2` for general C/C++ heap allocations while Blink/Oilpan and V8 still use PartitionAlloc and V8 heaps internally). We tested whether `mallopt`/`MALLOC_ARENA_MAX` or enabling PartitionAlloc-Everywhere (`use_partition_alloc_as_malloc=true`) improved PSS or throughput.

**Decision:** Keep standard official CEF (`use_partition_alloc_as_malloc=false`, glibc `ptmalloc2`) plus the lightweight 500 ms debounced `malloc_trim(0)` on view close (`Host::scheduleReclaimResources()`).

**Rejected alternatives:**
- *`mallopt(M_ARENA_MAX)` / `MALLOC_ARENA_MAX`:* Quiet A/B showed only -0.36 to -0.84 MiB PSS delta (within noise); `mallopt` is not inherited across `execve`, and `MALLOC_ARENA_MAX` risks allocator contention without meaningful savings.
- *PartitionAlloc-Everywhere (`use_partition_alloc_as_malloc=true`):* Tested across two full quiet interleaved A/B rounds:
  1. Plain PA-E dropped CEF's version script and exported 2,887 symbols (73 clashes including 26 statically linked `ffi_*` symbols plus `close`/`localtime`/`getaddrinfo`).
  2. Adding a restricted 293-symbol version script plus `-Wl,-Bsymbolic-functions` (verified 0 self-referential allocator `R_X86_64_JUMP_SLOT`s by disassembly) eliminated the scroll-CPU PLT regression (`7.42%` vs `7.42%`), but a 7-pair interleaved quiet A/B still regressed every throughput and latency metric: MotionMark -5.9% (0/7 wins), JetStream -4.4% (0/7 wins), Speedometer 3.1 -3.4% (1/7 wins), cold startup +5.3% (644.8 -> 679.2 ms), warm first paint +20.2% (44.65 -> 53.67 ms), and 720p video CPU +8.8% (11.34% -> 12.34%).
  3. Disassembly of `PartitionRoot::Alloc` and `FreeInUnknownRoot` revealed the root cause: on Linux `x86_64`, `PA_CONFIG_THREAD_LOCAL_TLS() == 0`, so every `malloc`/`free` calls `pthread_getspecific@plt` plus stack canary, freelist XOR checks, and browser-main `SchedulerLoopQuarantine` zapping, whereas glibc's `__libc_malloc` uses a single `%fs:` initial-exec TLS tcache lookup.
  4. Once `fontconfig` `cache-12` persisted across launches (ADR-009), glibc's browser-only PSS dropped from 380.8 to 351.1 MB (1 view) and 416.7 to 389.7 MB (5 views), leaving PA-E with only a -2.1 MB (-0.5%) memory edge — nowhere near justifying the regressions, extra `BUILD.gn`/version-script patch, and dual CEF builds (non-PA is still required for ASan/TSan).

**Evidence:** 7-pair `bench/bench-std.py`, 5-pair `bench/bench.py`, and `readelf -rW` / `objdump -d` audit.

---

## ADR-008: Keep Chromium's native smooth scrolling enabled

We evaluated whether disabling Chromium's smooth scrolling would reduce scroll input latency or CPU usage.

**Decision:** Keep Chromium's native smooth scrolling enabled.

**Rejected alternative:** `--disable-smooth-scrolling` noticeably degraded interactive scroll feel with stepped jumps, while native smooth scrolling already achieved 0% dropped frames and ~2.13 ms scroll-to-present p95 on direct Aura/Ozone/Viz compositing.

**Evidence:** `tests/scroll-e2e.el`, `bench/bench.py` (`scroll_raf_p95_ms`, `scroll_pdf_pct`).

---

## ADR-009: Preserve Chromium's `fontconfig` cache across launches instead of patching fonts

Early benchmark runs reported ~1.63–1.76 s cold startup for `ecef`.

**Decision:** Leave Chromium's bundled `fontconfig` untouched (no engine hack), document the one-time first-launch cache build in `README.md`, and preserve `$XDG_CACHE_HOME/fontconfig` across benchmark runs while keeping `cef-profile` completely fresh per run.

**Rejected alternatives:**
- *Eagerly spawning `ecef-host` at `(require 'ecef)`:* Would overlap at most ~55 ms of Emacs init while permanently allocating ~351 MB PSS in Emacs sessions that never open a web page.
- *Replacing Chromium's bundled `third_party/fontconfig`:* High maintenance risk and diverges from upstream Chromium/Chrome.

**Evidence:** Chromium `--trace-startup` and `strace` proved 1,096 ms of `CefInitialize()` was rebuilding `*-le64.cache-12` across ~5,000 `/usr/share/fonts/` files when `XDG_CACHE_HOME` was wiped every run (system `/var/cache/fontconfig` only carries `cache-7`/`cache-9`). With persisted `cache-12` (launches 2+, fresh empty `cef-profile`), `CefInitialize()` drops from 1,209 ms to 180 ms and cold startup drops to 574–645 ms.

---

## ADR-010: Ship one unified `Makefile` for both release tarballs and source builds

Building Chromium/CEF from source requires 100+ GB of disk and several hours, which is impractical for end users, while developers need full reproducibility and parity verification against the tree's own CEF pin and patches.

**Decision:**
- Ship one unified `Makefile` in both the source repository and prebuilt release tarballs.
- In an extracted prebuilt tarball whose binaries and `BUILD-MANIFEST` match the tree's `CEF_COMMIT` and `scripts/patches/` SHA-256, `make` prints "already built" plus the Emacs `load-path` snippet and exits 0.
- After `make clean-prebuilt`, or in a fresh clone, `make` checks build deps (never invoking `sudo` silently), ensures a matching self-built CEF in `../deps/cef/selfbuilt/`, and builds `ecef`.
- `CMakeLists.txt` enforces `${CEF_ROOT}/../BUILD-MANIFEST` against `scripts/patches/`, `proprietary_codecs=true`, and `ffmpeg_branding="Chrome"`, failing loudly on stock or mismatched CEF unless `-DECEF_ALLOW_STOCK_CEF=ON` is explicitly passed.

**Rejected alternatives:**
- *A second stripped-down "user Makefile" generated only for tarballs:* Splits build logic and prevents rebuilding a release tarball from source after `make clean-prebuilt`.
- *A separate prebuilt-SDK release asset:* Creates version-skew traps whenever `main` advances its CEF pin or patches ahead of the last tagged release.
- *Silently falling back to stock prebuilt CEF:* Silently drops proprietary codecs and all six required patches.

**Evidence:** `CMakeLists.txt`, `Makefile`, `scripts/build-cef.sh`, and `scripts/pack-upload.sh` relocation and portability audit.

---

## ADR-011: Cancel IME preedit before blur and filter delayed `GtkIMContext` commits

Under `fcitx5` and `IBus` on X11, switching away from an `ecef` buffer while an IME preedit string was active leaked committed CJK characters into the page: Blink's `FocusController` auto-committed preedit on immediate blur, and `fcitx5`'s asynchronous D-Bus `notify-focus-out` delivered a delayed `GtkIMContext` `"commit"` after `SetFocus(false)`.

**Decision:** On `setFocus(false)`, cancel preedit via CDP `Input.imeSetComposition("")` and defer `finishPendingBlur` by 40 ms; in `host/xcb_filter.cpp`, interpose `g_signal_connect_data` for `GtkIMContext` `"commit"` callbacks to (1) drop delayed commits on `TID_UI` when `!Host::shouldAllowImeCommit()`, and (2) track each view's live `GtkIMContext` instances so `View::finishPendingBlur` / `View::setFocus(true)` explicitly call `gtk_im_context_focus_out` / `gtk_im_context_focus_in` on X11 (preventing stale client-side `has_focus_` from suppressing D-Bus `FocusIn` on `ecef-insert-mode` refocus after `C-g`).

**Rejected alternatives:**
- *Immediate synchronous `SetFocus(false)` + unmap:* Detached `InputMethodAuraLinux` before preedit cancellation took effect.
- *Disabling the GTK IM module:* Broke `fcitx5`/`IBus` CJK input completely.

**Evidence:** `tests/ime.el`, `tests/ime-spot.el`, `tests/ime-hang.el`, `tests/ime-restart.el`.

---

## ADR-012: Keep the Emacs module pure C11 and isolate Chromium children in `ecef-helper`

Loading C++, GLib, or CEF into Emacs risks allocator, symbol, and signal conflicts and ties Emacs responsiveness to browser faults.

**Decision:** Keep `module/ecef-module.so` pure C11 (`epoll` + `eventfd` + `pidfd_open` + `timerfd`), run CEF's browser process in `ecef-host`, and run Chromium subprocesses (`gpu-process`, `utility`, `renderer`, `zygote`) via a dedicated `ecef-helper` binary.

**Rejected alternatives:**
- *In-process CEF inside Emacs:* Blocks Emacs UI, leaks C++/GLib/libcef symbols into Emacs, and crashes Emacs on browser faults.
- *Re-execing `ecef-host` as its own subprocess:* Forces every renderer/GPU/utility child to link host-only X11/IPC code and complicates CLI/FD hygiene and process classification.

**Evidence:** `tests/nonblocking.el`, `tests/lifecycle.el`, `tests/procs.el`, `tests/sandbox.el`, `tests/proto-fuzz.c`.

---

## ADR-013: Carry only seven minimal CEF/Chromium patches with strict drop conditions

`ecef` applies engine patches only when no Chromium flag, config option, or host-side workaround can solve the problem without observable side effects or regressions. The seven maintained patches (`cef-audible-state.patch`, `cef-autoplay-policy.patch`, `cef-native-browser-apis.patch`, `cef-x11-window-destroy-order.patch`, `chromium-angle-glx-window-check.patch`, `chromium-x11-window-click-isolation.patch`, and `cef-thinlto-optimize-max.patch`) are documented in full with root causes, rejected alternatives, Chrome comparisons, and drop conditions in [patches.md](patches.md).

---

## ADR-014: Enable ThinLTO max optimization on `libcef.so` (defer initial-exec TLS to v1.1)

Official Chromium builds apply `//build/config/compiler:thinlto_optimize_max` (`-Wl,--lto-O2`) to Chrome's four main browser targets, whereas `cef/BUILD.gn` omitted it because upstream CEF builds with `use_thin_lto=false` (0 of 3,749 upstream CEF commits mention `thinlto`).

**Decision:** Add a 2-line `cef/BUILD.gn` patch (`scripts/patches/cef-thinlto-optimize-max.patch`) applying `thinlto_optimize_max` to `libcef.so`. Defer a second experiment combining `-Wl,--lto-O2` with `-ftls-model=initial-exec` and inline Blink/V8 TLS to v1.1 to keep the v1.0.0 patch set minimal and low-risk.

**Evidence:** Quiet interleaved 7+5 round A/B/C comparison:
- Speedometer 3.1: `16.84 -> 20.18` (+19.8%, 7/7 wins)
- MotionMark 1.3.2: `2,710.9 -> 3,573.0` (+31.8%, 7/7 wins — beats Chrome 159 `3,491`)
- JetStream 3.0: `606.95 -> 622.48` (+2.6%, 5/7 wins — matches Chrome 159 `625`)
- Warm first paint: `43.57 -> 36.44 ms` (-16.4% — beats Chrome 159 `37.4 ms`)
- Scroll / animation / 720p video CPU: -13.9% / -16.1% / -10.1%
- 1-view / 5-view PSS: -9.7 / -9.2 MB
