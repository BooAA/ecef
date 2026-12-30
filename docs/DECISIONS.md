# Architecture Decision Records

Recorded design decisions in `ecef` — including alternatives that were benchmarked and rejected — with root causes, measurements, and test references.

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

**Decision:** Never call `CefBrowserHost::WasHidden()`. On X11, unmap `containerXid_` and set `_NET_WM_STATE_HIDDEN` on `browserXid_` (also tracking the outer Emacs frame's hidden/iconic state). On Wayland (which `ecef` uses only under EWM; other Wayland sessions run Xwayland reparent mode), enable Chromium's `WaylandWindowOcclusion` feature and probe the compositor's advertised `xdg_wm_base` version in `WaylandClipboard::init()`: on `xdg_wm_base >= 6` compositors (EWM unconditionally sends `xdg_toplevel::State::Suspended` when a surface leaves the layout), keep `CefBrowserView` visible so Chromium maps `Suspended` to `PlatformWindowOcclusionState::kOccluded` (updating `document.visibilityState`, stopping `rAF`, and allowing `MemoryPurgeInBackground`, with Chromium's frame-callback occlusion fallback and `scheduleFreezeIfHidden()` as secondary backstops) while leaving the last rendered `wl_buffer` intact so switching back from another tab never flashes the empty `#f6f5f4` `CefWindow` background; on legacy Wayland compositors (`xdg_wm_base < 6`), fall back to `CefBrowserView::SetVisible(bool)` so hidden views still throttle. On Wayland, also disable `SubmitEmptyVideoFrameWhenPageHidden` (`scripts/patches/chromium-skip-empty-video-frame-on-page-hide.patch`) so `VideoFrameSubmitter::SubmitEmptyFrame()` does not overwrite an occluded in-viewport `<video>` rectangle in the suspended `wl_buffer` 500 ms after hiding (which would otherwise flash the container background for 1–2 frames on switch-back; offscreen scrolled videos still evict, and `SetNeedsBeginFrame(false)` plus `WebMediaPlayerImpl` background pause/10 s track-disable still throttle hidden CPU). Schedule CDP `Page.setWebLifecycleState("frozen")` after 5 minutes (`freezeDelayMs_ = 300000`), gated by `View::canFreeze()`'s 10-condition guard.

**Rejected alternatives:**
- *`CefBrowserHost::WasHidden(true)`:* OSR-only in CEF; triggers DCHECKs and broken state transitions on windowed Alloy views.
- *Unconditional `CefBrowserView::SetVisible(false)` on Wayland:* Hiding the child `CefBrowserView` inside a still-mapped `CefWindow` caused Views to repaint the empty `#f6f5f4` window background over the `wl_surface` buffer while hidden, producing a 2–3 frame (~40–50 ms) white flash on every `tab-bar-mode` switch back.
- *Local `PlatformWindowState::kMinimized` / `ui::Compositor::SetVisible(false)` on Wayland suspend:* CEF exposes no host-side API to set local minimized state without sending `xdg_toplevel::set_minimized`, `DesktopWindowTreeHostPlatform::OnWindowStateChanged` skips that path whenever native occlusion tracking is active (`WaylandWindowOcclusion`), and toggling `compositor()->SetVisible(true)` synchronously on restore still races ahead of the renderer's async `VideoFrameSubmitter::SubmitSingleFrame()` IPC after `SubmitEmptyFrame()` has already emptied Viz's video surface at +500 ms.
- *Immediate freeze on hide:* Broke background audio/video playback, WebRTC calls, and short buffer-switch responsiveness.

**Evidence:** `tests/hidden-resources.el` (`xfwm4`, `exwm`, EWM `pwayl` and PGTK), `tests/ewm-real.el` (`ewm-tab-bar-switch-no-flash`, `ewm-tab-bar-video-switch-no-flash`), `host/test/test_wayland_wire.cpp`, `host/test/test_chromium_flags.cpp`, `tests/framehidden.el`, `tests/lifecycle.el`, `tests/webrtc.el`.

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
  5. Re-tested PA-E + `-Wl,-Bsymbolic-functions` *after* adopting `--lto-O2` (ADR-014) in a 7-pair interleaved quiet A/B: still regressed across all three throughput suites and 1-view idle PSS — Speedometer 3.1 -2.17% (`20.31 -> 19.87`, 0/7 wins), MotionMark -7.58% (`3551 -> 3281`, 1/7 wins), JetStream -3.55% (`624.1 -> 601.9`, 1/7 wins), and 1-view idle browser PSS +4.15 MiB (0/7 wins). Disassembly confirmed `__libc_malloc` still dispatches indirectly through `allocator_shim::internal::g_chain_head` and `PA_CONFIG(THREAD_LOCAL_TLS)` remains off in `-fPIC` shared libraries.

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
- `CMakeLists.txt` enforces `${CEF_ROOT}/../BUILD-MANIFEST` against `scripts/patches/`, `proprietary_codecs=true`, and `ffmpeg_branding="Chrome"`, exiting with a diagnostic error on stock or mismatched CEF unless `-DECEF_ALLOW_STOCK_CEF=ON` is explicitly passed.

**Rejected alternatives:**
- *A second stripped-down "user Makefile" generated only for tarballs:* Splits build logic and prevents rebuilding a release tarball from source after `make clean-prebuilt`.
- *A separate prebuilt-SDK release asset:* Creates version-skew traps whenever `main` advances its CEF pin or patches ahead of the last tagged release.
- *Silently falling back to stock prebuilt CEF:* Silently drops proprietary codecs and all nine required patches.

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

## ADR-013: Carry only nine minimal CEF/Chromium patches with strict drop conditions

`ecef` applies engine patches only when no Chromium flag, config option, or host-side workaround can solve the problem without observable side effects or regressions. The nine maintained patches (`cef-audible-state.patch`, `cef-autoplay-policy.patch`, `cef-native-browser-apis.patch`, `cef-x11-window-destroy-order.patch`, `chromium-angle-glx-window-check.patch`, `chromium-x11-window-click-isolation.patch`, `cef-thinlto-optimize-max.patch`, `cef-desktop-capture-source.patch`, and `chromium-vaapi-linear-x11-import.patch`) are documented in full with root causes, rejected alternatives, Chrome comparisons, and drop conditions in [patches.md](patches.md).

---

## ADR-014: Enable ThinLTO max optimization on `libcef.so` (initial-exec TLS resolved in ADR-015)

Official Chromium builds apply `//build/config/compiler:thinlto_optimize_max` (`-Wl,--lto-O2`) to Chrome's four main browser targets, whereas `cef/BUILD.gn` omitted it because upstream CEF builds with `use_thin_lto=false` (0 of 3,749 upstream CEF commits mention `thinlto`).

**Decision:** Add a 2-line `cef/BUILD.gn` patch (`scripts/patches/cef-thinlto-optimize-max.patch`) applying `thinlto_optimize_max` to `libcef.so`. Defer a second experiment combining `-Wl,--lto-O2` with `-ftls-model=initial-exec` and inline Blink/V8 TLS to v1.1 (subsequently evaluated and rejected in [ADR-015](#adr-015-do-not-adopt-cef-native-pgo-or-initial-exec-tls-patches)).

**Evidence:** Quiet interleaved 7+5 round A/B/C comparison:
- Speedometer 3.1: `16.84 -> 20.18` (+19.8%, 7/7 wins)
- MotionMark 1.3.2: `2,710.9 -> 3,573.0` (+31.8%, 7/7 wins — beats Chrome 159 `3,491`)
- JetStream 3.0: `606.95 -> 622.48` (+2.6%, 5/7 wins — matches Chrome 159 `625`)
- Warm first paint: `43.57 -> 36.44 ms` (-16.4% — beats Chrome 159 `37.4 ms`)
- Scroll / animation / 720p video CPU: -13.9% / -16.1% / -10.1%
- 1-view / 5-view PSS: -9.7 / -9.2 MB

---

## ADR-015: Do not adopt CEF-native PGO or initial-exec TLS patches

Profiling `ecef` against standalone Chrome on Speedometer 3.1 revealed why a residual throughput gap remained even after `--lto-O2` (ADR-014): `ecef` experienced +95.2% `iTLB-load-misses`, +75.0% `L1-icache-load-misses`, and a 4.25x wider hot-code `p10–p90` span (`212.2 MB` vs Chrome's `49.9 MB`, with 13.5% of cycles stranded in cold `.text`). Re-compiling hot Blink translation units with `-Wprofile-instr-out-of-date` showed that LLVM discarded upstream `chrome-linux-*.profdata` profiles on hundreds of hot Blink functions (`style_resolver.cc`: 27, `paint_property_tree_builder.cc`: 29, `element.cc`: 191) due to CFG hash mismatches between Chrome's executable build flags (`use_partition_alloc_as_malloc=true`, `blink_heap_inside_shared_library=false`, `is_cfi=true`) and shared `libcef.so`.

**Decision:** Do not maintain a custom CEF-native PGO training pipeline (`chrome_pgo_phase=1 -> train -> phase=2`), and deprioritize the `-ftls-model=initial-exec` + inline Blink/V8 TLS experiment ("maybe later", not pursued now).

**Rationale:**
- *CEF-native PGO:* Training on synthetic benchmarks + scripted page loads is too workload-specific, adds a multi-stage build/train dependency to every CEF upgrade, and risks overfitting code layout to benchmark workloads rather than general browsing.
- *Initial-exec TLS + inline Blink/V8 TLS:* Requires invasive patches across Chromium's `build/config/compiler/BUILD.gn`, Blink's `ThreadStateStorage`, and V8's `thread-local-storage.h` for a small, benchmark-driven gain (~1.5% Speedometer / ~3% MotionMark), while carrying `DT_NEEDED` static-TLS constraints.

**Evidence:** `perf stat` / `perf record` renderer profiles on Speedometer 3.1, Clang `-Wprofile-instr-out-of-date` diagnostics on `style_resolver.cc` / `element.cc` / `paint_property_tree_builder.cc`, and 7-pair A/B measurements.

---

## ADR-016: Do not blanket-enable `fieldtrial_testing_config.json` features

Official CEF builds set `disable_fieldtrial_testing_config=true`. We tested whether enabling 11 performance-related Finch features from Chromium's `fieldtrial_testing_config.json` (`Canvas2dDeferredFlush`, `DecodeScriptsInBlink`, `LazyParseInlineStyleSheets`, `ColorIdCssStyleSheetOptimization`, `ProcessHtmlDataImmediately`, `IncreasedCmdBufferParseSlice`, `V8Flag_turbolev`, `V8Flag_sparkplug_plus`, `V8Flag_homomorphic_ic`, `V8SideStepTransitions`, `V8PreconfigureOldGen`) closed the gap against Chrome.

**Decision:** Keep default Chromium/CEF feature flags; do not adopt the Finch feature bundle.

**Evidence:** 2-stage quiet interleaved A/B on `ecef` v1.0.0:
- Stage 1 (all 11 features, 3 pairs): Speedometer 3.1 -0.48% (1/3 wins), MotionMark +3.90% median / -4.97% paired mean.
- Stage 2 (Canvas/GPU subset `Canvas2dDeferredFlush,IncreasedCmdBufferParseSlice`, 7 pairs): MotionMark -1.63% (2/7 wins), JetStream +0.45% (3/7 wins), Speedometer 3.1 +1.89% median (`t=+1.73`, only `Charts-chartjs` moved; DOM/Style/Paint flat).

---

## ADR-017: Keep stock X11 VSync / BeginFrame pacing (no `--disable-gpu-vsync` or ANGLE override)

Earlier live YouTube tests under composited `xfwm4` reported 57.0–57.9 Hz rAF vs Chrome's 59.5 Hz alongside `GetVSyncParametersIfAvailable() failed` lines in `ecef-host.log`.

**Decision:** Do not add `--disable-gpu-vsync`, `--use-angle=gl-egl` (which breaks X11 VA-API), or any engine VSync patch. Keep live-network YouTube drop checks informational and gate video pacing on hermetic local 1080p60 playback (`tests/video_pacing_test.py`).

**Evidence:** 120 fps barcode-decoded `x11grab` video A/B and clean 1080p60 H.264 playback on composited and uncomposited `xfwm4` and bare Xorg:
- Composited `xfwm4`: `ecef` 59.93 Hz rAF / 59.794 Hz on-screen (`adv_p99 = 16.715 ms`, 0 skipped) vs Chrome 159 60.06 Hz / 59.944 Hz (`adv_p99 = 16.688 ms`, 0 skipped).
- Uncomposited `xfwm4`: `ecef` 60.00 Hz / 60.002 Hz (`adv_p99 = 16.805 ms`, 0 skipped) vs Chrome 159 60.00 Hz / 60.002 Hz (`adv_p99 = 24.924 ms`, 0 skipped).
- Local 1080p60 H.264 `<video>` (VA-API, software decode, and 4 hidden background views): `ecef` 59.96–60.05 Hz rAF, 0.00%–0.21% dropped, matching Chrome 159 (60.00–60.06 Hz, 0.00% dropped).
- `GetVSyncParametersIfAvailable() failed` is a harmless 1–3x startup transient from `glXGetSyncValuesOML` (`msc==0`) during initial unmapped surface creation; steady-state pacing is unaffected. The live YouTube 57.x Hz dips came from main-thread Polymer/software-decode CPU slips (~10% frames at 20–23 ms, 0 >34 ms), not a VSync clock bug.

---

## ADR-018: Scope boundaries for bookmarks/desktop-save, theme color-scheme sync, and pinned test Rust

To keep `ecef` focused on being a minimal, reproducible Chromium embedding layer for Emacs, three candidate integrations are intentionally kept out of core scope:

**Decision:**
- Do not wire `bookmark.el` or `desktop-save-mode` handlers into `ecef-mode` / `ecef-page-mode`.
- Do not override CSS `prefers-color-scheme` from Emacs frame themes via CDP `Emulation.setEmulatedMedia`.
- Do not add a system-Rust escape hatch to `tests/env/test-emacs.sh`; always build EWM with the pinned private rustup toolchain (`RUST_TOOLCHAIN` in `tests/env/versions.mk`).

**Rationale:**
- *Bookmarks & `desktop-save-mode`:* `ecef` keeps browser-chrome and session management minimal and Elisp-controlled; users who want persistent URL bookmarks or session restoration can compose lightweight handlers around `ecef-url` and `ecef-browse-url` without coupling `ecef-mode` to global bookmark or desktop-restore state.
- *Theme-driven `prefers-color-scheme` sync:* Driving Chromium's DevTools media-emulation override from Emacs `enable-theme-functions` / `background-mode` couples web page rendering to Emacs frame aesthetics (which often differ from a user's preferred web appearance and vary across frames), whereas Chromium already honors the desktop environment's native portal/GTK color-scheme preference.
- *Pinned Rust in `tests/env/test-emacs.sh`:* Bypassing the private pinned rustup toolchain introduces distro-dependent `rustc` drift and non-reproducible EWM compositor builds; keeping a single pinned toolchain preserves hermetic test-environment reproducibility.

---

## ADR-019: Request LINEAR VA-API VPP ARGB surfaces and enforce an X11 modifier safety net

Upgrading from Chromium 158 to Chromium 160 introduced full-frame video stripes during hardware VA-API playback on Intel Meteor Lake (`iHD_drv_video.so`) under X11/Xwayland, while AMD (`radeonsi`) still rendered valid pixels because AMD carries tiling metadata out-of-band in kernel BO metadata.

**Root cause:** Chromium 160 added `ClearVASurfaceWithVpp(*surface)` to zero-initialize newly allocated VA surfaces and added `VaapiWrapper::SurfaceUsageHint::kVideoProcessWrite` to `VaapiVideoDecoder::AllocateCustomFrame()` for `PIXEL_FORMAT_ARGB`. On X11 ANGLE/GLX (`NativePixmapSupportType::kX11Pixmap`), `VaapiImageProcessor` converts NV12 to ARGB and `NativePixmapEGLX11Binding` imports the buffer via modifier-less DRI3 1.0 `PixmapFromBuffer()`. With `kVideoProcessWrite`, Intel `iHD` allocates RGB32 surfaces as Tile4 (`I915_FORMAT_MOD_4_TILED`, `0x0100000000000009`), which X11/Xwayland then samples as linear.

**Decision:** Carry `scripts/patches/chromium-vaapi-linear-x11-import.patch` plus host/Lisp diagnostic plumbing:
1. When `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` (X11 mode), restore Chromium 158's `{SurfaceUsageHint::kGeneric}` (omitting `kVideoProcessWrite`) for `PIXEL_FORMAT_ARGB` in `AllocateCustomFrame()` while keeping `ClearVASurfaceWithVpp(*surface)` intact, because Intel `iHD` ignores `VASurfaceAttribDRMFormatModifiers` in `vaCreateSurfaces` (`intel/media-driver#1993`) and only forces `TILING_NONE` (LINEAR) for RGB32 when `VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE` is absent (`media_libva_util.cpp`).
2. As defense in depth for drivers that honor `VASurfaceAttribDRMFormatModifiers`, also request `DRM_FORMAT_MOD_LINEAR` for `VA_RT_FORMAT_RGB32` (leaving NV12/P010 decoder reference surfaces in native tiled layout), falling back cleanly to driver defaults if rejected.
3. In X11 mode (`!wayland`), `ecef-host` sets `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` before `CefInitialize()`. If any driver still exports an explicit non-linear modifier, the safety net logs unconditionally to stderr, latches software fallback before the first frame (never displaying stripes), and surfaces the active decode path (`hw + LINEAR`, `hw + implicit`, or `sw-fallback`), VPP modifier, and disabled reason in `ECEF_EVT_DIAG` and `M-x ecef-info`.
4. Gate both the live `LINEAR` surface allocation and the forced Tile4 (`ECEF_VAAPI_TEST_FAKE_MODIFIER=0x0100000000000009`) safety net in `tests/vaapi/vaapi_modifier_test.py` on every GPU.

**Alternatives rejected:**
- *Zero-patch Chromium flags:* `--use-angle=gl-egl` fails EGL config selection on X11; `--use-angle=vulkan` fails `OzoneImageBacking::ProduceSkiaGanesh` on every video frame; `--enable-features=Vulkan,DefaultANGLEVulkan,VulkanFromANGLE` silently disables VA-API; `--disable-accelerated-video-decode` violates default-on hardware video decode.
- *`VASurfaceAttribDRMFormatModifiers` alone without omitting `kVideoProcessWrite`:* Tested on Intel Meteor Lake (`iHD`); `iHD` ignores `VASurfaceAttribDRMFormatModifiers` (`intel/media-driver#1993`) and still allocated Tile4 (`0x0100000000000009`), causing the safety net to fall back to software decode instead of hardware decode.
- *Upgrade `NativePixmapEGLX11Binding` to DRI3 1.2 `PixmapFromBuffers` (deferred in v1.1, adopted in ADR-020 below):* Deferred for v1.1 stabilization; implemented in v1.2 with ADR-019's `LINEAR` path + safety net retained as the automatic fallback.

---

## ADR-020: DRI3 >= 1.2 `PixmapFromBuffers` with explicit DRM modifiers for tiled zero-copy VA-API on X11/Xwayland

ADR-019 restored clean Intel VA-API video on X11/Xwayland by forcing `LINEAR` VPP `RGB32` surfaces so DRI3 1.0 `PixmapFromBuffer` could import them without a format modifier. While correct, linear VPP surfaces forfeit GPU tiling bandwidth savings on Intel `iHD` (`I915_FORMAT_MOD_4_TILED` on Meteor Lake/Arrow Lake, `I915_FORMAT_MOD_Y_TILED` on Alder Lake) and depend on `iHD` honoring the `{kGeneric}` usage-hint heuristic.

**Upstream mechanism verified in Chromium 160 (`160.0.8195.19`):**
- `ui/ozone/platform/x11/native_pixmap_egl_x11_binding.cc` (`gl::XPixmapFromNativePixmap`) currently calls DRI3 1.0 `PixmapFromBuffer` (1 plane, 16-bit stride, offset 0, no modifier), even though `ui/gfx/x/generated_protos/dri3.{h,cc}` already generates DRI3 1.2 `Dri3::PixmapFromBuffers` (`stride0..3`, `offset0..3`, `depth`, `bpp`, `modifier`, `std::vector<RefCountedFD>`).
- On Xorg (>= 1.20) and Xwayland (>= 21.1), `proc_dri3_pixmap_from_buffers` imports the DMA-BUF with the explicit modifier via Glamor/GBM, and Mesa GLX DRI3 (`dri3_get_pixmap_buffer` -> `xcb_dri3_buffers_from_pixmap`) preserves the modifier, strides, offsets, and plane FDs when creating the `__DRIimage` for `glXBindTexImageEXT` (`iris` / `radeonsi`).

**Decision:** Extend `scripts/patches/chromium-vaapi-linear-x11-import.patch` (or add a companion patch in `scripts/patches/`) to implement a 3-level X11 VA-API import ladder while keeping ADR-019's `LINEAR` path and pre-first-frame safety net intact as fallback:
1. **DRI3 >= 1.2 capability probe (GPU main thread):** Query `connection->dri3().QueryVersion(1, 2).Sync()` once in `OzonePlatformX11` and expose `bool supports_x11_dri3_modifiers` on `ui::OzonePlatform::PlatformRuntimeProperties` (with `ECEF_VAAPI_TEST_FORCE_DRI3_10=1` test override).
2. **Primary path (DRI3 >= 1.2, default on modern Xorg/Xwayland):** When `supports_x11_dri3_modifiers` is true and `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` is not explicitly forced, `VaapiVideoDecoder::AllocateCustomFrame()` keeps upstream `{kGeneric, kVideoProcessWrite}` (native tiled zero-copy, e.g. Intel Tile4/Y-tiled). `gl::XPixmapFromNativePixmap` calls `Dri3::PixmapFromBuffers` with explicit `modifier`, `strides[0..3]`, `offsets[0..3]`, and plane FDs when `modifier != DRM_FORMAT_MOD_INVALID` (keeping `DRM_FORMAT_MOD_INVALID` + 1 plane + offset 0 on existing DRI3 1.0 `PixmapFromBuffer` so AMD/implicit-tiling drivers are unchanged).
3. **Never silently strip a non-linear modifier:** If `PixmapFromBuffers(...).Sync()` fails for an explicit non-linear modifier, return `x11::Pixmap::None` and log unconditionally to stderr — never downgrade to modifier-less `PixmapFromBuffer` (which would display stripes).
4. **Linear fallback (DRI3 < 1.2 or explicit `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` / `ECEF_VAAPI_TEST_FORCE_DRI3_10=1`):** Fall back to ADR-019's `{kGeneric}` + `DRM_FORMAT_MOD_LINEAR` + DRI3 1.0 `PixmapFromBuffer`.
5. **Software safety net:** ADR-019's pre-frame-1 `sw-fallback` safety net remains active under implicit-layout-only mode and whenever a non-linear modifier cannot be imported safely.
6. **Observability & gating:** `host/vaapi_runtime_state.cpp` parses `DRI3 1.2 PixmapFromBuffers import active (modifier 0x...)` into `ECEF_EVT_DIAG` and `M-x ecef-info`. Gated by `tests/vaapi/ihd_contract_test.py` (covering both `{GENERIC}` LINEAR and `{GENERIC|VPP_WRITE}` Tile4/Y-tiled), `tests/vaapi/vaapi_modifier_test.py` (default DRI3 1.2, forced DRI3 1.0 LINEAR fallback, and forced Tile4 SW fallback), and real-hardware Intel laptop verification.

**Alternatives rejected:**
- *Removing ADR-019's LINEAR fallback:* Breaks older X servers (DRI3 < 1.2) and removes the `ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1` user escape hatch.
- *Silent downgrade from failed `PixmapFromBuffers` to `PixmapFromBuffer`:* Strips the tiling modifier and reproduces the v1.1 striped-video regression.
- *Querying `x11::Connection` from `VaapiVideoDecoder`'s decoder thread:* Thread-unsafe; publishing the cached boolean via `OzonePlatform::PlatformRuntimeProperties` avoids cross-thread X11 access.

---

## ADR-021: Browser-stack HLS media downloader with local-only `ffmpeg` remux via Emacs `make-process`

Users often want to save videos or audio streams loaded by a page (including HLS `.m3u8` playlists with separate audio renditions or AES-128 encryption) into `~/Downloads` without reaching for external browser extensions or copying cookies manually.

**Decision:**
1. **Passive sniffing in `ecef-host`:** Override `CefResourceRequestHandler::OnResourceResponse` on `View` (`TID_IO`) to record HTTP(S) HLS playlists and direct `video/*` / `audio/*` responses (excluding `.ts`/`.m4s` segments and `blob:`/MSE URLs) into a mutex-protected, de-duplicated, capped per-view list (`host/media_sniffer.{h,cpp}`), cleared on main-frame navigation.
2. **Browser-stack fetching (`CefURLRequest`), never passing cookies to `ffmpeg`:** `host/media_downloader.{h,cpp}` (owned by `Host`, holding `CefRefPtr<CefRequestContext>` so closing a view does not break active jobs) fetches HLS manifests, AES-128 keys, init maps, and segments via `CefURLRequest` with `UR_FLAG_ALLOW_STORED_CREDENTIALS | UR_FLAG_NO_RETRY_ON_5XX`, referrer, and User-Agent, in parallel (default 6) with bounded retries (up to 3) on transient errors. All files stream to a private `0700` temporary directory under `$TMPDIR/ecef-media-XXXXXX` (default `/tmp`), and `host/hls_parser.{h,cpp}` strictly validates attributes (including `IV` hex format and line endings) and rewrites the playlist to flat generated local filenames (`v_seg_000000.ts`, `v_key_000.key`), preventing path traversal and directive injection by construction.
3. **Local-only `ffmpeg` remux launched from Emacs Lisp (`make-process`):** Once all segments are fetched, `ecef-host` emits `ECEF_EVT_DOWNLOAD` (`state: "fetched"`), and `lisp/ecef-media.el` spawns system `ffmpeg` asynchronously via `make-process` with `-nostdin -protocol_whitelist file,crypto -allowed_extensions ALL -i local.m3u8 [-i audio.m3u8 -map 0:v -map 1:a] -c copy -movflags +faststart <dest-dir>/.<name>.<id>.<pid>.<n>.ecef-part.mp4` and performs a same-directory atomic `rename-file` to a symlink-safe non-clobbering path in `ecef-media-download-directory` on exit 0, then deletes the temp directory. Direct media files (MP4/WebM/MP3) use CEF's existing `StartDownload` pipeline without `ffmpeg`.
4. **Unified download tracking (`*ecef-downloads*`):** Reuse `ECEF_EVT_DOWNLOAD` (513), `ECEF_CMD_DOWNLOAD_ACTION` (132), and `ecef--downloads` for both direct and HLS downloads so mode-line progress, cancellation (`k`), file open (`RET`), and directory open (`d`) share one mechanism.
5. **Scope & legal/technical boundary:** Only download content you have rights to. DRM-protected streams (`METHOD=SAMPLE-AES*`, Widevine/FairPlay/PlayReady `KEYFORMAT`, `skd://`), live streams (missing `#EXT-X-ENDLIST`), and byte-range HLS playlists (`#EXT-X-BYTERANGE` / `#EXT-X-MAP BYTERANGE`) are explicitly refused with clear messages.

**Alternatives rejected:**
- *Passing cookies/headers directly to `ffmpeg -headers "Cookie: ..."`:* Exposes session cookies on `ffmpeg`'s process command line (readable by any local user via `/proc/*/cmdline` or `ps`) and misses browser proxy/auth/TLS state.
- *Spawning `ffmpeg` from `ecef-host` via `fork()`/`exec()`:* Calling `fork()` inside a multithreaded CEF/Chromium process complicates thread/sanitizer safety (especially under TSan), duplicates PATH/error-reporting logic, and forces downloading segments before discovering `ffmpeg` is absent. Launching `ffmpeg` via Emacs `make-process` keeps Emacs non-blocking, allows an upfront `executable-find` check, and integrates cleanly with process cancellation.
- *Omitting `-protocol_whitelist file,crypto`:* Without an explicit whitelist, any missed remote URI in a playlist could cause `ffmpeg` to open network connections outside the browser's network stack; `-protocol_whitelist file,crypto` enforces local-only access as defense in depth.

---

## ADR-022: Staged CEF upgrade handbook over hardcoded scripts, prose patch coverage, and minimal non-overlapping checks

Upgrading from CEF 158 to CEF 160 surfaced several concrete failure modes (`use_alloc_token=false`, `DesktopWindowTreeHostLinux::CloseNow()` visibility, `FindTabHelper` incremental search jumps, `ceftests` Secret-portal stalls, Intel `iHD` Tile4 striping, and asymmetric `ext4`-vs-`tmpfs` A/B PSS). To make future upgrades repeatable and monthly-capable (run only when the user asks), `ecef` standardizes a staged `S0`–`S8` flow while keeping only durable, non-overlapping automation.

**Decisions:**
1. **Handbook of copy-pasteable recipes (`docs/agents/cef-upgrade.md`) instead of dedicated upgrade-orchestration scripts:** Version lookup (Chrome VersionHistory + Spotify CEF index + Bitbucket branches), patch rebase dry runs (`make cef-args` / `patch --dry-run`), `include/` header diffing (`diff -ru` + `grep`), `gn args --list` diffing, and RC orchestration (`make rc`) run at most once a month and depend on external JSON APIs, C++ header syntax, and upstream repo layouts that shift across milestones. Recording short, transparent shell recipes and judgement notes in the handbook avoids maintaining thousands of lines of brittle parser/wrapper code while keeping every lesson from the 158 -> 160 upgrade actionable.
2. **Document patch test coverage and drop conditions in `docs/patches.md` (keeping `scripts/patches/*.patch` untouched):** `patch_set_sha256_16` hashes the full bytes of `scripts/patches/*.patch` in four places (`scripts/apply-cef-patches.sh`, `scripts/build-cef.sh`, `CMakeLists.txt`, `Makefile`). Recording **Covered by (existing tests)** and prose drop conditions (with exact file/symbol notes) in `docs/patches.md` preserves `patch_set_sha256_16` without maintaining a separate machine-parsed sidecar map or validator.
3. **Keep only minimal, non-overlapping checks (reuse existing tests everywhere else):**
   - `tests/ua_client_hints_test.py`: shrunk strictly to version-consistency assertions (default `User-Agent`, `navigator.userAgent`, `Sec-CH-UA`, `Sec-CH-UA-Full-Version-List`, and `navigator.userAgentData` match the pinned Chromium version in `scripts/build-cef.sh`), which `tests/js-world.el` does not cover (it only tests custom per-site UA overrides).
   - `tests/web-feature-matrix/`: kept strictly as an **optional** S5 handbook tool (not in CTest, `run-suite.py`, or the release gate) to compare 171 web-platform APIs and CSS features across Chromium milestones without adding regular gate overhead.
   - `tests/version-consistency-test.py`: checks CEF branch/commit/Chromium pin consistency and dynamic patch count across `Makefile`, `README.md`, `docs/`, `CHANGELOG.md`, and `scripts/pack-upload.sh` (not covered by `tests/doc-sync-test.el` or `tests/doc-dev-test.py`).
   - `tests/release-gate.py` (`pick_prev_build_root`, `evaluate_ab_fs_symmetry`, `prune_artifacts`) and `tests/ewm-real.sh`/`tests/ewm-ime.sh` (exact `EMACS_SOCK` `AF_UNIX` `sun_path` guard): extend existing gate harnesses and `tests/release-gate-test.py` directly.
4. **Reuse `qa` (`ECEF_TEST_QA_PART=sites`) and `community-live` for blocking old-vs-new live-site comparison in S5:** Running the existing live-site suites interleaved against `old` and `new` builds on the same display/WM provides same-session outage resilience without maintaining a duplicate live-site runner. Every reproducing difference blocks the upgrade unless fixed or explained in upgrade notes (with live-network retries capped at 2 and logged as `FLAKY` in `tests/flake-history.jsonl`).

**Alternatives rejected:**
- *Dedicated upgrade CLI scripts (`check.py`, `rebase-patches.sh`, `api-diff.py`, `upgrade-rc.sh`) and Make targets:* High maintenance surface for rarely run glue that parses changing upstream JSON APIs, C++ preprocessor guards, and Bitbucket/GN output formats; short recipes in `docs/agents/cef-upgrade.md` plus existing `make cef-args`, `scripts/apply-cef-patches.sh`, and `make rc` achieve the same rigor with far less fragility.
- *Dedicated standalone `tests/live-canary/` runner and `scripts/patches/TESTS.map` validator:* Duplicated existing gating `qa` sites / `community-live` suites and `docs/patches.md`.
- *Hashing only diff bodies for `patch_set_sha256_16`:* Would change the hash algorithm across `CMakeLists.txt`, `Makefile`, `build-cef.sh`, and `apply-cef-patches.sh`, breaking compatibility with existing `BUILD-MANIFEST` files and prebuilt tarballs.

---

## ADR-023: Descriptive integration guide (`docs/integration-points.md`) and dependency-upgrade handbook

Upgrading GNU Emacs `master`, `pwayl`/Skia, EWM, EXWM/`xelb`, CEF/Chromium, or system libraries (VA-API `iHD`, `xdg-desktop-portal-gnome`, GTK4) previously required detective work to recall why `ecef` used a particular hook, private symbol, or engine patch and where to look upstream when it changed.

**Decision:**
1. **Descriptive integration guide (`docs/integration-points.md`):** Document how `ecef` integrates today organized around 29 stable capability IDs (`cap-embed-*`, `cap-input-*`, `cap-ime-*`, `cap-media-*`, `cap-screencast-*`, `cap-perm-*`, `cap-net-*`, `cap-life-*`). Each entry explains why `ecef` needs the capability, how it works today across Emacs, `pwayl`/PGTK, EWM, EXWM/`xelb`, CEF/Chromium, and system packages, which existing tests verify it, and where to look upstream for newer or better ways after an upgrade.
2. **Dependency-upgrade handbook (`docs/agents/dependency-upgrade.md`):** Provide a lightweight recipe handbook (including a copy-pasteable isolated `emacs -Q --batch` probe snippet and judgement notes) for bumping pins in `tests/env/versions.mk`.
3. **Reuse existing tests:** Keep capability verification on existing functional/unit suites rather than adding enforced symbol-contract scanners or dedicated probe CLIs.

**Alternatives rejected:**
- *Enforced external-symbol contract scanner (`scripts/deps/scan.py` + `contracts.json`) and generated symbol index:* Future Emacs, EWM, EXWM, and CEF releases often introduce cleaner public APIs or better ways to achieve the same capability. Enforcing a rigid list of today's private symbols adds maintenance churn and biases upgrades toward preserving yesterday's workarounds instead of adopting better upstream mechanisms.
- *Dedicated `make deps-check` CLI script (`scripts/deps/deps_check.py`):* Pin bumps are infrequent and each upstream breakage varies; maintaining a hardcoded wrapper script and negative test fixtures adds fragile tooling for rare use, whereas a short copy-pasteable batch Elisp snippet is immediately adaptable.
- *Flat per-symbol tables without capabilities:* Tells you a symbol changed, not what user-facing behavior is affected or what better upstream replacement to look for.

---

## ADR-024: Lisp package plus an on-demand, checksum-pinned native bundle

Installing `ecef` meant unpacking a ~180 MB release tarball and pointing `load-path` at it. Emacs users expect to install packages with `package-vc-install`, `use-package :vc`, or an ELPA archive, and to update them the same way. None of those can carry `ecef-module.so`, `ecef-host` and the CEF runtime.

**Decision:**
1. **Two artifacts per release from one build:** `make dist` still writes the full tarball and now also derives `ecef-native-vX.Y.Z-linux-x86_64.tar.gz` from the same bundle directory (`scripts/pack-native.sh`): the unchanged `build/` tree (byte-identical binaries) plus `build/BUILD-MANIFEST` (`bundle_name: ecef-native`) and `build/SHA256SUMS`. Its only top-level entry is `build/`, so unpacking it into the package directory yields the paths the full tarball uses and the existing `ecef-module-file` / `ecef-host-program` lookup keeps working. The flat ELPA layout (Lisp at the package root) gets one extra candidate appended after the existing ones.
2. **Stored inside the package directory:** a package update or reinstall deletes the bundle and the next `M-x ecef` downloads the matching one. Versions never mix and there is nothing to clean up.
3. **Ask, then install and continue:** `ecef-new` calls `ecef-native-ensure` before starting the host. A missing bundle, or one whose `bundle_version` differs from `ecef-version`, gets a y/n prompt with the download and disk size; after `y` the install runs in subprocesses (`curl`, or `url-retrieve` when `curl` is absent; `sha256sum`; `tar`) and then creates the requested buffer. Once `ecef-module` is loaded the check is skipped.
4. **Integrity pinned in the tagged Lisp:** `ecef-native-pin` records the bundle's version, SHA-256, size and unpacked size. Downloads must match it; the bundle is unpacked into `.ecef-native-*` inside the package directory, checked against its own `SHA256SUMS` and version, and moved into place with `rename-file` (two renames when replacing an older bundle, so a crash leaves either version or none, never a mix). Failures and `kill-emacs-hook` delete the temporary directory. Revisions without a pin never download (`ecef-install-native-from-file` remains available; it checks `SHA256SUMS` and the version).
5. **Never second-guess other layouts:** binaries without `build/BUILD-MANIFEST` (source builds, full tarballs) are used as before with no prompt; a source tree without binaries says to run `make`; an installer never replaces a `build/` that is not a native bundle.
6. **Release order:** the version-bump commit bumps everything except `lisp/ecef.el`'s `;; Version:` header → `make dist` from it → one release commit sets the header **and** `ecef-native-pin` → tag that commit (recipe in `docs/agents/release-process.md`). `package-vc`'s `:last-release` (the default for `use-package :vc`) installs the commit that last changed the `Version:` header, so it, the tag and ELPA builds all resolve to pinned Lisp, and the plain `use-package :vc` form needs no `:rev`. The bundle's manifest names the bump commit; the tagged tree differs from it only by those lines. Because the header now lags `ecef-version` in the bump commit (and in the full tarball built from it), the CMake version fallback, the release gate's run label and `M-x ecef-bug-report` read `ecef-version` instead of the header; `tests/version-consistency-test.py` checks header = pin version = `ecef-version` whenever a pin is set. The bump and release commits are pushed together, so the newest commit on `main` is pinned as well; that matters because Emacs builds whose `vc-git-last-change` mishandles a main file in a subdirectory (`lisp/ecef.el`) find no release revision and install the newest commit instead.
7. **Protocol guard:** because package installs can combine the newest Lisp on `main` with the last release's bundle, the Lisp compares the host's `HELLO_REPLY` `version` with `ecef--protocol-version` (= `ECEF_PROTO_VERSION`) and, on a mismatch, stops the host and says to install the matching bundle or rebuild. Wire-incompatible changes bump both constants.

**Alternatives rejected:**
- *Bundle in `$XDG_DATA_HOME/ecef/<version>/` with side-by-side versions and a cleanup command:* survives package reinstalls, but adds a second location, a cleanup command and stale-version bookkeeping for a download that happens once per release.
- *Trusting the `.sha256` file next to the download:* a compromised mirror serves both files.
- *Downloading silently:* ~180 MB without consent is surprising.
- *`.tar.zst`:* ~25% smaller but needs `zstd` on every user machine.
- *Folding the pin into the version-bump commit:* impossible without rebuilding: the bundle's manifest records the commit it was built from, so its checksum depends on that commit.
- *Bumping the header in the bump commit and telling users to pass `:rev "vX.Y.Z"`:* the plain `use-package :vc` form most people copy would install the unpinned bump commit.

---

## ADR-025: Local video player as a bundled file:// page with no widened file access

`M-x ecef-play-video` needs a page that plays a local file with Chromium's media stack (proprietary codecs, VA-API) and offers keyboard controls and subtitles, without making local files readable by web pages.

**Decision:**
1. **Bundled page, file URLs only:** `lisp/ecef-player.html` is loaded as a `file://` URL with the video's percent-encoded `file://` URL in the fragment (`#src=`). Every path component is percent-encoded in Lisp (`url-hexify-string`), so spaces, non-ASCII names, `#`, `?` and `%` survive. A `file://` document may play `file://` media in a `<video>` element under Chromium's defaults (media loads are no-cors), so `allow-file-access-from-files` stays off and no command-line switch, scheme handler or permission changes for any page.
2. **Subtitles through Lisp:** `<track>` loads are CORS-checked and would fail from a `file://` origin. Lisp reads a sibling `FILE.vtt` or `FILE.srt` (at most 512 KiB; SRT converted by rewriting cue timestamps), and passes the WebVTT text to the page from the isolated JS world, which plays it from a `blob:` URL of the page's own origin. Larger or unrecognised files are skipped.
3. **Keys in the page:** the buffer enters insert mode once the page has loaded, so the page's capture-phase key handler sees real key events; fullscreen needs that user activation (`requestFullscreen` from injected JS would be refused) and then reuses ecef's existing fullscreen handling. `ecef-player-command` sends the other commands from Lisp through a DOM `CustomEvent`.
4. **Errors from the media element:** the page turns `MediaError` codes into a "Cannot play NAME: reason" title and overlay; Lisp echoes that title.
5. **Commands only:** `ecef-play-video` and `ecef-dired-play-video` are plain commands. Loading `ecef-player` adds nothing to `find-file-hook`, `auto-mode-alist`, `file-name-handler-alist` or `dired-mode-map` and advises nothing, so it cannot affect the performance or behaviour of ordinary file and Dired operations; users bind the commands themselves (a test checks this).

**Alternatives rejected:**
- *`--allow-file-access-from-files` or `file_access_from_file_urls`:* would let every `file://` page read every local file.
- *A custom scheme handler serving local files to the player:* new privileged surface in `ecef-host` for something Chromium already allows.
- *A local HTTP server:* a listening socket and lifecycle to manage for each playback.
- *Emacs-side key bindings in normal mode:* no user activation for fullscreen, and top-level (EXWM/EWM) buffers would need separate keymaps.
- *An opt-in Dired minor mode remapping RET by extension:* even opt-in, it puts ecef in a path users take for every file; a command the user binds is enough.
