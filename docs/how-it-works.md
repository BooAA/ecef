# How `ecef` Works

This chapter explains the design of `ecef` from first principles for Emacs users and programmers. If you encounter an unfamiliar Emacs, display, or Chromium term, see the [glossary](glossary.md). Each section ends with a pointer to the deeper reference chapter.

## 1. The constraints that shape the design

Three practical constraints dictate almost everything in `ecef`:

1. **Emacs evaluates Lisp on one thread.** Any synchronous network call, page layout, or video decode running inside Emacs would freeze the editor.
2. **Chromium is large, multi-process, and written in C++.** Linking Chromium or its dependencies into Emacs would risk allocator, signal, and crash conflicts.
3. **Emacs dynamic modules run inside the Emacs process.** Anything loaded with `module-load` shares Emacs's address space.

From those three facts, the architecture follows directly: keep Chromium in a separate process, make the in-process Emacs module tiny and non-blocking C, and let Chromium paint directly into a native OS window that `ecef` keeps aligned with your Emacs window, instead of copying rendered bitmaps into an Emacs buffer.

## 2. The moving parts

```mermaid
flowchart LR
  Lisp["Emacs Lisp\n(ecef.el: buffers, keymaps,\nhints, caret)"]
  Mod["Dynamic Module\n(ecef-module.so: pure C,\nqueues IPC, watches host)"]
  Host["ecef-host\n(CEF browser process:\nwindows, focus, IPC)"]
  GPU["ecef-helper\n(GPU / VA-API)"]
  Net["ecef-helper\n(Network / Storage)"]
  Ren["ecef-helper\n(Renderer per site,\nsandboxed)"]

  Lisp <-->|"non-blocking pipe"| Mod
  Mod <-->|"Unix socket\n(JSON frames)"| Host
  Host <--> GPU
  Host <--> Net
  Host <--> Ren
```

- **Emacs Lisp (`lisp/ecef*.el`)** manages buffers, keybindings, minibuffer prompts, window layout, link hints, and caret mode. It never talks to Chromium directly.
- **The dynamic module (`ecef-module.so`)** is a small pure-C library loaded into Emacs. A background thread moves messages over a Unix socket and monitors `ecef-host` for crashes or hangs so Emacs's main loop never blocks.
- **`ecef-host`** runs the Chromium Embedded Framework ([CEF General Usage](https://bitbucket.org/chromiumembedded/cef/wiki/GeneralUsage)) browser process. It creates native windows, routes keyboard focus, and translates between `ecef`'s socket protocol and CEF.
- **`ecef-helper`** runs Chromium's isolated child processes ([Chromium Multi-process Architecture](https://www.chromium.org/developers/design-documents/multi-process-architecture/)): one sandboxed renderer per web origin, a GPU process for compositing and hardware video decode, and utility processes for networking and storage.

Details: [architecture.md](architecture.md).

## 3. How a web page appears inside an Emacs window

When embedding Chromium, you have two choices: *off-screen rendering* (Chromium paints into memory buffers and hands you pixels to draw yourself) or *windowed rendering* (Chromium draws directly to a native X11 or Wayland window). `ecef` uses windowed rendering in CEF's *Alloy* style, which omits Chrome's toolbar and tab strip. Because Chromium owns a real native surface, hardware video decode, native cursors, input-method candidate windows, and HiDPI scaling work natively without copying pixels through Emacs.

How that native window attaches to Emacs depends on your display server:

```
X11 / Xwayland (reparent)      EXWM (X11 top-level)        EWM (Wayland top-level)
+------------------------+     +----------------------+    +----------------------+
| Emacs frame (X11)      |     | EXWM manages both    |    | EWM compositor       |
|  +--------+ +--------+ |     | as X11 windows:      |    | pairs xdg_toplevel   |
|  | code   | | ecef   | |     |  [code]  [ecef win]  |    | token "ecef-<id>"    |
|  | buffer | | child  | |     |  WM_CLASS: "ecef"    |    | with Emacs buffer    |
|  +--------+ +--------+ |     +----------------------+    +----------------------+
+------------------------+
```

- **X11 and Xwayland (reparent mode):** `ecef-host` creates a lightweight X11 child window inside your Emacs frame and keeps its position and size synchronized with the Emacs window displaying the buffer.
- **EXWM:** Because Emacs is already the X11 window manager, `ecef-host` creates a normal top-level X11 window and EXWM manages it directly as a buffer.
- **EWM on Wayland (`pwayl` or PGTK Emacs):** Wayland does not allow one client to reparent another client's window. Under EWM, `ecef-host` creates a frameless Wayland top-level surface (`xdg_toplevel`) tagged with a pairing token so EWM binds it to the corresponding Emacs buffer. This is also why standalone PGTK Emacs without EWM cannot embed `ecef`.

Details: [embedding-and-rendering.md](embedding-and-rendering.md).

## 4. Walkthrough: opening a page

```mermaid
sequenceDiagram
  participant User
  participant Lisp as Emacs Lisp
  participant Mod as ecef-module.so
  participant Host as ecef-host
  participant Ren as ecef-helper (renderer)

  User->>Lisp: M-x ecef RET https://example.com RET
  Lisp->>Mod: start host (if not running) + CREATE_VIEW
  Mod->>Host: JSON frame over Unix socket
  Host->>Host: create container window at buffer edges
  Host->>Ren: load URL in sandboxed renderer
  Ren-->>Host: paint frame + page title / URL
  Host-->>Mod: title / URL / load-state events
  Mod-->>Lisp: pipe event -> rename buffer, update mode line
```

1. You run `M-x ecef` and enter a URL or search query. Lisp creates a buffer in `ecef-mode` and sends a `CREATE_VIEW` command through the module.
2. On the first page of a session, the module spawns `ecef-host` (~0.6 s on a warm font cache; ~1.6 s on the very first launch ever while Chromium builds its `fontconfig` cache).
3. Lisp computes the buffer window's pixel rectangle inside the Emacs frame and sends its placement. When you later split windows (`C-x 2`, `C-x 3`) or resize the frame, Emacs's `window-state-change-functions` hook schedules a coalesced resize update so the native window tracks the Emacs window without lag.
4. As the page loads, `ecef-host` sends coalesced title, URL, and load-progress events back through the pipe process so Lisp updates the buffer name and mode line.

Details: [architecture.md](architecture.md) and [embedding-and-rendering.md](embedding-and-rendering.md).

## 5. Walkthrough: pressing a key

Because both Emacs and the web page want keyboard input, `ecef` splits input into two modes: **normal mode** (Emacs owns the keyboard) and **insert mode** (the web page owns the keyboard, shown as `[INS]` in the mode line).

```
Key pressed
   │
   ├── Normal mode ──► Emacs handles key (j/k scroll, f hints, o open, C-x b...)
   │                   (On X11, if the pointer hovers over the unfocused browser,
   │                    xcb_filter forwards keys back to the Emacs frame.)
   │
   └── Insert mode ──► ecef-host checks intercept rules first:
                         1. Active IME composition?  ──► IME handles it
                         2. Pointer lock / fullscreen + Escape? ──► exit lock/FS
                         3. Open page modal/dialog + Escape?    ──► dismiss modal
                         4. Unfocus key (C-g, Escape) or
                            Forward key (M-x, C-x)?  ──► return focus to Emacs
                         5. Anything else            ──► Chromium web page
```

Commands like link hints (`f`) and caret mode (`v`) do not inject code into the page's own JavaScript scope. They run in Chromium's *isolated world*, where they can read the DOM even on strict Content Security Policy sites while remaining invisible to page scripts.

Details: [input-and-focus.md](input-and-focus.md).

## 6. Walkthrough: video playback and background buffers

When a page plays video, Chromium's GPU process decodes H.264, HEVC, or VP9 frames through VA-API directly on the graphics card and composites them straight to the native window. Video frames never pass through Emacs.

When you switch to another Emacs buffer (`C-x b`), `ecef` hides the native window (unmapping it on X11 or marking it invisible on Wayland). Chromium notices that the window is hidden, stops painting, and throttles background timers just like a background tab in Google Chrome. If the buffer stays hidden and idle for 5 minutes, `ecef` freezes it to save CPU and memory. However, if the buffer is playing audio, playing muted video, running a WebRTC call or screen capture, downloading a file, showing a dialog, or holding granted notifications, `ecef` exempts it from freezing so background music and calls continue uninterrupted.

Details: [lifecycle-and-resources.md](lifecycle-and-resources.md).

## 7. Failures, security, and engine pinning

- **Crashes and hangs:** A crashing web page only kills its own sandboxed renderer process; Emacs and your other browser buffers stay alive. If `ecef-host` itself crashes or stops answering heartbeats, `ecef-module.so` detects it and performs a rate-limited restart. System suspend/resume is detected via `CLOCK_BOOTTIME` so waking your laptop does not trigger a false hang. Before Emacs deletes an X11 frame, `ecef` evacuates browser windows onto an off-screen *parking window* so X11 does not destroy Chromium's window along with the frame.
- **Security:** Chromium's [Linux OS sandbox](https://chromium.googlesource.com/chromium/src/+/main/docs/linux/sandboxing.md) (`Seccomp: 2` plus user and PID namespaces) and strict site isolation stay enabled by default. If a system blocks unprivileged user namespaces (as Ubuntu 24.04+ does by default) and no SUID `chrome-sandbox` helper is installed, `ecef-host` refuses to start with a diagnostic rather than silently running unsandboxed.
- **Pinned engine and minimal patches:** `ecef` pins an exact CEF/Chromium commit and applies seven small patches (each documented with its root cause and upstream drop condition). Every build records its exact inputs in `BUILD-MANIFEST`, and CMake refuses mismatched or stock builds unless explicitly overridden.

## Where to go next

Continue with the reference chapters in [DESIGN.md](DESIGN.md) — starting with [architecture.md](architecture.md), [embedding-and-rendering.md](embedding-and-rendering.md), [input-and-focus.md](input-and-focus.md), and [lifecycle-and-resources.md](lifecycle-and-resources.md).
