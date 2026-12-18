# Architecture

In plain words: Emacs evaluates Lisp on a single thread and cannot host a large C++ browser engine safely in-process, so `ecef` puts Chromium in a separate process (`ecef-host` plus sandboxed `ecef-helper` children) and connects to it through a small pure-C dynamic module over a non-blocking Unix socket. For a gentle walkthrough before reading the implementation details below, see [how-it-works.md](how-it-works.md) and the [glossary](glossary.md).

```
+-------------------------------------------------------------+
| Emacs process                                               |
|  lisp/ecef*.el          major mode, keymaps, hints, caret   |
|  module/ecef-module.so  C11 dynamic module (epoll/watchdog) |
+-----------------------------+-------------------------------+
                              | AF_UNIX SOCK_STREAM (fd 3)
                              | 16-byte LE header + UTF-8 JSON
                              v
+-------------------------------------------------------------+
| ecef-host (C++20, CEF 158 browser process)                  |
|  UI thread (TID_UI)     CefRunMessageLoop, views, X11/Views |
|  IPC thread             epoll(ipc_fd, wake_evfd)            |
+-------+---------------------+-------------------+-----------+
        |                     |                   |
        v                     v                   v
  ecef-helper           ecef-helper         ecef-helper
  --type=gpu-process    --type=utility      --type=renderer
  Viz / ANGLE / VA-API  Network / Storage   Blink / V8
```

## Process split

### The Emacs dynamic module (`module/ecef-module.c`)

`ecef-module.so` is pure C11. It does not link against C++, GLib, GTK, Xlib, or CEF (it optionally opens X11 only for the small `ecef-module-x-keymap` helper used during XIM teardown). Keeping it pure C11 avoids allocator clashes, C++ exception/ABI mismatches, and signal-handler interference inside Emacs.

When Lisp starts the host, the module creates an `AF_UNIX` `SOCK_STREAM` socketpair (`SO_SNDBUF` and `SO_RCVBUF` requested at 4 MiB), duplicates the child end onto fd 3, and spawns `ecef-host` with `posix_spawn`. A single background worker thread runs an `epoll` loop watching four descriptors: the socketpair, an `eventfd` for outbound commands from Lisp, a `pidfd_open` descriptor for the host child, and a `timerfd` for periodic heartbeats.

Lisp calls into the module never block on I/O. `ecef-module-send` appends a frame to an in-memory queue under a short mutex (`g_q_lock`) and writes to `eventfd` only when the queue transitions from empty to non-empty. On the worker side, `eventfd` is drained before locking and swapping the queue so wakeups cannot be lost. Inbound events from `ecef-host` are written to an Emacs pipe process as NUL-delimited four-field records (`TYPE`, `VIEW`, `SERIAL`, `PAYLOAD`), which Emacs dispatches asynchronously in its own event loop.

### The browser host (`host/`)

`ecef-host` is a C++20 binary linked against `libcef` and `libcef_dll_wrapper`, with zero Qt dependency. It runs CEF's message loop on the main thread (`TID_UI`), which owns the `Host` controller, per-view `View` objects, `CefClient` handlers, and either X11 container windows or Wayland CEF Views top-level windows.

Socket I/O runs on a dedicated `epoll` thread (`host/ipc.cpp`). Incoming frames are decoded via `ecef_chan_next()` and posted to `TID_UI` in bounded batches of up to 256 frames per wakeup. JSON parsing and serialization (`CefParseJSON` / `CefWriteJSON`) stay on `TID_UI` outside the outbound queue lock so the IPC thread never stalls on serialization.

### The subprocess helper (`host/helper_main.cpp`)

Following Chromium's [multi-process architecture](https://www.chromium.org/developers/design-documents/multi-process-architecture/) and [CEF's separate sub-process layout](https://bitbucket.org/chromiumembedded/cef/wiki/GeneralUsage), `CefSettings::browser_subprocess_path` points to a dedicated `ecef-helper` binary instead of re-execing `ecef-host` for GPU (`--type=gpu-process`), utility (`--type=utility`), zygote (`--type=zygote`), and renderer (`--type=renderer`) children.

A separate helper binary keeps renderer and GPU children clean: they never parse host CLI flags, never open an X11 control connection, never link host-only windowing code, and never inherit the `FD_CLOEXEC` IPC socket. In the renderer process, `ecef-helper` provides a small `CefRenderProcessHandler` for fast world-0 JavaScript evaluation and authenticated DOM bridge messages.

### Relocatable runtime

`ecef-host` and `ecef-helper` link with `$ORIGIN` `RUNPATH` and locate `ecef-helper`, `resources/`, and `locales/` relative to `/proc/self/exe`. No build-host path is compiled into the binaries, so an installed tree or extracted release tarball can be moved anywhere on disk.

## IPC wire protocol and backpressure

The wire format lives in `protocol/ecef_proto.h` (documented in detail in [protocol/PROTOCOL.md](../protocol/PROTOCOL.md)) and is shared verbatim between C11 and C++20. Every frame starts with a 16-byte little-endian header (`payload_len`, `type`, `flags`, `view_id`, `serial`) followed by up to 16 MiB of UTF-8 JSON. Message type numbers are partitioned into control/heartbeat (`1..99`), module-to-host commands (`100..499`), host-to-module events (`500..899`), and module-synthesized lifecycle events (`900..999`, such as `HOST_READY` and `HOST_DIED`).

Three flags keep the channel responsive under bursty page output:

- `ECEF_FLAG_HIGH_PRIORITY` puts `PING` and `PONG` heartbeats ahead of bulk traffic so a busy page cannot trip the hung-host watchdog.
- `ECEF_FLAG_ESSENTIAL` reserves 256 KiB above the 4 MiB normal outbound soft cap so keystrokes, focus transitions, and lifecycle commands are never dropped even if a page floods the pipe.
- `ECEF_FLAG_COALESCABLE` lets newer updates for the same `(view_id, type)` supersede older queued ones — used for title, URL, load progress, and hover text. On the host side, `Ipc::sendCoalescedDict` defers `CefWriteJSON` until flush, so overwritten updates pay zero serialization cost. Any non-high-priority send flushes pending coalesced entries first so causal ordering is preserved.

After a large payload (for example a multi-megabyte JavaScript result), `ecef_buf_maybe_shrink` drops idle IPC buffers back to 256 KiB so transient spikes do not permanently pin RSS in Emacs or `ecef-host`.

## JavaScript worlds and the DOM bridge

`ecef` needs to run two kinds of JavaScript: scripts that belong to the page itself, and internal helper scripts (hints, scrolling, caret mode) that must remain invisible to the page and keep working even under strict Content Security Policy rules. Chromium supports this via two distinct worlds:

- **World 0 (page world)** is used for `ECEF_CMD_EXEC_JS` with `world == 0`. `ecef-host` sends a `CefProcessMessage("ecef_exec_js")` directly to `ecef-helper`'s renderer process, which evaluates in the frame's `CefV8Context` and replies with serialized JSON. This avoids DevTools protocol overhead while respecting `javascript=false` and page CSP sandboxing.
- **World 1 (isolated world)** is used by `ecef-hints`, `ecef-scroll`, and `ecef-caret`. It runs through CDP `Page.createIsolatedWorld` and `Runtime.evaluate`, keeping internal scripts isolated from page CSP (`default-src 'none'; sandbox`) and invisible to page scripts. Built-in scripts are injected lazily on first use.

Renderer-to-browser messages emitted by internal scripts (such as `__ecef_focus_click` and `__ecef_picker`) include a per-view random `bridgeToken_` so untrusted page JavaScript cannot forge focus changes or picker dialogs.

## Sandboxing and process hygiene

`ecef-host` leaves Chromium's [Linux OS sandbox](https://chromium.googlesource.com/chromium/src/+/main/docs/linux/sandboxing.md) enabled (`settings.no_sandbox = false`). At startup it probes unprivileged Linux user namespaces with `fork()` and `unshare(CLONE_NEWUSER)`. If unprivileged user namespaces are available, renderers and sandboxed utilities run in isolated user and PID namespaces with `Seccomp: 2` (`SECCOMP_MODE_FILTER`), matching Linux Google Chrome without needing a setuid binary.

On systems that restrict unprivileged user namespaces (such as Ubuntu 24.04+ with `kernel.apparmor_restrict_unprivileged_userns=1`), `ecef-host` falls back to a root-owned SUID `chrome-sandbox` (`4755`) if present. If neither is available, it refuses to start with a diagnostic instead of silently dropping the sandbox. An explicit opt-out (`(setq ecef-allow-no-sandbox t)` / `--allow-no-sandbox`) exists for restricted environments and prints a loud warning.

At startup, `ecef-host` raises `RLIMIT_NOFILE` to `rlim_max` and sets `prctl(PR_SET_PDEATHSIG, SIGTERM)` alongside `--ppid` monitoring so no orphan Chromium tree survives if Emacs exits abruptly. Strict `--site-per-process` is always enabled.
