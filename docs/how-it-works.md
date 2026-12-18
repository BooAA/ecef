# How `ecef` Works

This chapter explains the design of `ecef` from first principles for Emacs users and programmers. If you encounter an unfamiliar Emacs, display, or Chromium term, see the [glossary](glossary.md). Each section ends with a pointer to the deeper reference chapter.

## 1. The constraints that shape the design

Three practical constraints dictate almost everything in `ecef`:

1. **Emacs evaluates Lisp on one thread.** Any synchronous network call, page layout, or video decode running inside Emacs would freeze the editor.
2. **Chromium is large, multi-process, and written in C++.** Linking Chromium or its dependencies into Emacs would risk allocator, signal, and crash conflicts.
3. **Emacs dynamic modules run inside the Emacs process.** Anything loaded with `module-load` shares Emacs's address space.

From those three facts, the architecture follows directly: keep Chromium in a separate process, make the in-process Emacs module tiny and non-blocking C, and let Chromium paint directly into a native OS window that `ecef` keeps aligned with your Emacs window, instead of copying rendered bitmaps into an Emacs buffer.

## 2. The moving parts

![ecef process architecture: Emacs Lisp, dynamic module, ecef-host, and sandboxed ecef-helper processes](diagrams/architecture.svg)

- **Emacs Lisp (`lisp/ecef*.el`)** manages buffers, keybindings, minibuffer prompts, window layout, link hints, and caret mode. It never talks to Chromium directly.
- **The dynamic module (`ecef-module.so`)** is a small pure-C library loaded into Emacs. A background thread moves messages over a Unix socket to `ecef-host`, delivers incoming events back to Emacs through a non-blocking Emacs pipe process, and monitors `ecef-host` for crashes or hangs so Emacs's main loop never blocks.
- **`ecef-host`** runs the Chromium Embedded Framework ([CEF General Usage](https://bitbucket.org/chromiumembedded/cef/wiki/GeneralUsage)) browser process. It creates native windows, routes keyboard focus, and translates between `ecef`'s socket protocol and CEF.
- **`ecef-helper`** runs Chromium's isolated child processes ([Chromium Multi-process Architecture](https://www.chromium.org/developers/design-documents/multi-process-architecture/)): one sandboxed renderer per web origin, a GPU process for compositing and hardware video decode, and utility processes for networking and storage.

Details: [architecture.md](architecture.md).

## 3. How a web page appears inside an Emacs window

When embedding Chromium, you have two choices: *off-screen rendering* (Chromium paints into memory buffers and hands you pixels to draw yourself) or *windowed rendering* (Chromium draws directly to a native X11 or Wayland window). `ecef` uses windowed rendering in CEF's *Alloy* style, which omits Chrome's toolbar and tab strip. Because Chromium owns a real native surface, hardware video decode, native cursors, input-method candidate windows, and HiDPI scaling work natively without copying pixels through Emacs.

How that native window attaches to Emacs depends on your display server:

![ecef placement modes: X11 reparenting, EXWM top-level, and EWM Wayland top-level](diagrams/placement-modes.svg)

- **X11 and Xwayland (reparent mode):** `ecef-host` creates a lightweight X11 child window inside your Emacs frame and keeps its position and size synchronized with the Emacs window displaying the buffer.
- **EXWM:** Because Emacs is already the X11 window manager, `ecef-host` creates a normal top-level X11 window and EXWM manages it directly as a buffer.
- **EWM on Wayland (`pwayl` or PGTK Emacs):** Wayland does not allow one client to reparent another client's window. Under EWM, `ecef-host` creates a frameless Wayland top-level surface (`xdg_toplevel`) tagged with a pairing token so EWM binds it to the corresponding Emacs buffer. This is also why standalone PGTK Emacs without EWM cannot embed `ecef`.

Details: [embedding-and-rendering.md](embedding-and-rendering.md).

## 4. Walkthrough: opening a page

![Opening a web page in ecef from M-x ecef to rendered frame and title update](diagrams/open-page.svg)

1. You run `M-x ecef` and enter a URL or search query. Lisp creates a buffer in `ecef-mode` and sends a `CREATE_VIEW` command through the module.
2. On the first page of a session, the module spawns `ecef-host` (~0.6 s on a warm font cache; ~1.6 s on the very first launch ever while Chromium builds its `fontconfig` cache).
3. Lisp computes the buffer window's pixel rectangle inside the Emacs frame and sends its placement. When you later split windows (`C-x 2`, `C-x 3`) or resize the frame, Emacs's `window-state-change-functions` hook schedules a coalesced resize update so the native window tracks the Emacs window without lag.
4. As the page loads, `ecef-host` sends coalesced (merged to skip stale intermediate values) title, URL, and load-progress events back through the Emacs pipe process so Lisp updates the buffer name and mode line.

Details: [architecture.md](architecture.md) and [embedding-and-rendering.md](embedding-and-rendering.md).

## 5. Walkthrough: pressing a key

Because both Emacs and the web page want keyboard input, `ecef` splits input into two modes: **normal mode** (Emacs owns the keyboard) and **insert mode** (the web page owns the keyboard, shown as `[INS]` in the mode line).

![Keypress routing and Escape precedence in ecef](diagrams/key-routing.svg)

Commands like link hints (`f`) and caret mode (`v`) do not inject code into the page's own JavaScript scope. They run in Chromium's *isolated world*, where they can read the DOM even on strict Content Security Policy sites while remaining invisible to page scripts.

Details: [input-and-focus.md](input-and-focus.md).

## 6. Walkthrough: video playback and background buffers

When a page plays video, Chromium's GPU process decodes H.264, HEVC, or VP9 frames through VA-API directly on the graphics card and composites them straight to the native window. Video frames never pass through Emacs.

When you switch to another Emacs buffer (`C-x b`), `ecef` hides the native window (unmapping it on X11 or marking it invisible on Wayland). Chromium notices that the window is hidden, stops painting, and throttles background timers just like a background tab in Google Chrome. If the buffer stays hidden and idle for 5 minutes, `ecef` freezes it to save CPU and memory. However, if the buffer is playing audio, playing muted video, running a WebRTC call or screen capture, downloading a file, showing a dialog, or holding granted notifications, `ecef` exempts it from freezing so background music and calls continue uninterrupted.

Details: [lifecycle-and-resources.md](lifecycle-and-resources.md).

## 7. Failures, security, and engine pinning

- **Crashes and hangs:** A crashing web page only kills its own sandboxed renderer process; Emacs and your other browser buffers stay alive. If `ecef-host` itself crashes or stops answering heartbeats, `ecef-module.so` detects it and performs a rate-limited restart. System suspend/resume is detected by comparing wall-time elapsed during sleep (`CLOCK_BOOTTIME`) against active runtime (`CLOCK_MONOTONIC`) so waking your laptop does not trigger a false hang. Before Emacs deletes an X11 frame, `ecef` evacuates browser windows onto an off-screen *parking window* so X11 does not destroy Chromium's window along with the frame.
- **Security:** Chromium's [Linux OS sandbox](https://chromium.googlesource.com/chromium/src/+/main/docs/linux/sandboxing.md) (`Seccomp: 2` plus user and PID namespaces) and strict site isolation stay enabled by default. If a system blocks unprivileged user namespaces (as Ubuntu 24.04+ does by default) and no SUID `chrome-sandbox` helper is installed, `ecef-host` refuses to start with a diagnostic rather than silently running unsandboxed.
- **Pinned engine and minimal patches:** `ecef` pins an exact CEF/Chromium commit and applies seven small patches (each documented with its root cause and upstream drop condition). Every build records its exact inputs in `BUILD-MANIFEST`, and CMake refuses mismatched or stock builds unless explicitly overridden.

## Where to go next

Continue with the reference chapters in [DESIGN.md](DESIGN.md) — starting with [architecture.md](architecture.md), [embedding-and-rendering.md](embedding-and-rendering.md), [input-and-focus.md](input-and-focus.md), and [lifecycle-and-resources.md](lifecycle-and-resources.md).
