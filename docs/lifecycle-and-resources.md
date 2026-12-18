# Lifecycle and Resources

In plain words: hidden `ecef` buffers behave like background tabs in Google Chrome — silent idle buffers stop painting, throttle timers, and freeze after 5 minutes, while any buffer playing audio, playing muted video, running a WebRTC call or screen capture, downloading a file, showing a dialog, or holding granted notifications is never frozen. See [glossary.md](glossary.md) for PSS/RSS and CDP terms.

## Hidden buffers and visibility

`ecef` deliberately never calls `CefBrowserHost::WasHidden()`. In CEF, `WasHidden()` is an off-screen rendering (OSR) API; calling it on a windowed Alloy browser triggers DCHECKs and corrupts occlusion state.

Instead, visibility is driven through the native windowing layer:

- On **X11**, hiding a buffer unmaps `containerXid_` and updates `_NET_WM_STATE_HIDDEN` on `browserXid_`. `X11Embed` also watches the outer Emacs frame's `_NET_WM_STATE_HIDDEN` and `WM_STATE` (`IconicState`) so minimizing or iconifying the Emacs frame hides the embedded views inside it too. Chromium observes the hidden state natively, transitions `document.visibilityState` to `"hidden"`, stops painting, and applies standard background timer and `requestAnimationFrame` throttling.
- On **Wayland (EWM)**, `CefBrowserView::SetVisible(false)` and `SetVisible(true)` drive native occlusion and visibility directly.

While a view is hidden or frozen, top-level window title updates are deferred (`flushPendingWindowTitle()` runs on show/resume) and the periodic renderer liveness heartbeat is disarmed so background tabs do not generate idle IPC traffic.

## The 5-minute freeze policy

When a view becomes hidden, `View::scheduleFreezeIfHidden()` starts a 5-minute timer (`freezeDelayMs_ = 300000`). If the view is still hidden and eligible when the timer expires, `ecef-host` transitions the page to Chromium's frozen lifecycle state via CDP `Page.setWebLifecycleState("frozen")`. Switching back to the buffer cancels the timer or immediately resumes the page.

Before scheduling or executing a freeze, `View::canFreeze()` (`host/view.cpp`) checks ten conditions. If any of them is true, the view is never frozen:

1. `isLoading_` — navigation or subresource loading is still in progress.
2. `hasPendingUiRequests()` — a JS dialog, permission prompt, auth dialog, or file picker is open.
3. `hasActiveDownloads()` — the view has an in-progress download.
4. `fullscreen_` — the view is in HTML5 fullscreen.
5. `pointerLocked_` — pointer lock is active.
6. `audible_` — browser-side audio is active (via `cef-audible-state.patch`, including Chromium's 2-second `kRecentlyAudibleTimeout`).
7. `hasPlayingMedia_` — a video or audio element is playing, even if muted (via `OnMediaPlayingChanged`).
8. `hasMediaCapture_` — camera, microphone, or screen capture is active.
9. `hasActiveRtc_` — an active WebRTC `RTCPeerConnection` or DataChannel exists (via `cef-native-browser-apis.patch`).
10. `notifGranted_` — the view has granted Web Notifications.

This matches Chrome's background policy: silent, idle tabs freeze after 5 minutes; music, muted videos, Meet calls, and active downloads are never interrupted.

## Memory management and the spare renderer

`ecef` keeps Chromium's upstream memory tuning intact so short Emacs buffer switches do not thrash renderer caches:

- **Background cache purge:** `MemoryPurgeInBackground` stays at Chromium's upstream 1–4 minute default. An earlier experiment lowered it to 10–15 seconds, which caused V8 and Skia cache thrashing during ordinary Emacs buffer switches without improving steady-state memory on long-lived background tabs (see [DECISIONS.md](DECISIONS.md), ADR-006).
- **Spare renderer:** `SpareRendererForSitePerProcess` stays enabled by default. Keeping a spare renderer ready makes newly opened pages appear about a third faster for almost no extra proportional memory and zero idle CPU (see [performance.md](performance.md) and ADR-005 for the exact measurements).
- **Allocator and heap return:** `libcef.so` uses standard glibc `ptmalloc2` (`use_partition_alloc_as_malloc=false`), matching official Linux CEF builds. Blink/Oilpan and V8 still use PartitionAlloc and V8 heaps internally. After views close, `Host::scheduleReclaimResources()` runs a 500 ms debounced `malloc_trim(0)` to return freed glibc heap pages to the OS. PartitionAlloc-Everywhere and `mallopt(M_ARENA_MAX)` were both benchmarked in quiet interleaved A/B runs and rejected (ADR-007).
- **Slimmer default processes:** `--disable-component-extensions-with-background-pages` avoids spawning an idle extension renderer at startup while keeping Chromium's built-in PDF viewer lazy on demand. `--password-store=basic` avoids blocking startup on GNOME Keyring or KWallet prompts in minimal window managers.

## First-launch fontconfig cache

`libcef.so` bundles Chromium's `fontconfig` (`cache-12`). On the very first launch with an empty `~/.cache/fontconfig`, Chromium scans `/usr/share/fonts/` and builds `*-le64.cache-12`, which adds roughly 1 second to `CefInitialize()` (the same one-time cost Google Chrome pays). Every subsequent launch reuses the persisted `cache-12` files and cold-starts in ~574–645 ms (ADR-009).

## Watchdog and crash recovery

`ecef-module.so` watches `ecef-host` with `pidfd_open` and a `timerfd` heartbeat (`PING` / `PONG` sent on the high-priority IPC lane). If `ecef-host` crashes or stops answering heartbeats, the module emits `HOST_DIED` to Lisp and performs rate-limited restarts so a browser fault never freezes or kills Emacs. To avoid false hang detections after laptop suspend/resume, the watchdog compares `CLOCK_BOOTTIME` against `CLOCK_MONOTONIC` and resets its deadline across sleep intervals.
