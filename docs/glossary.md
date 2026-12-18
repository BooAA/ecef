# Glossary

Short definitions of Emacs, Linux display, and Chromium terms used across the `ecef` documentation.

## Emacs terms

- **Buffer:** An Emacs object holding a document or interactive view. Each web page you open in `ecef` corresponds to one buffer.
- **Window (Emacs):** A rectangular pane inside an Emacs frame that displays one buffer. Splitting a frame with `C-x 2` or `C-x 3` creates additional Emacs windows.
- **Frame:** An operating-system window owned by Emacs, containing one or more Emacs windows.
- **Minibuffer:** The prompt line at the bottom of an Emacs frame, used by commands such as `M-x`, `C-x b`, and `ecef` URL/permission prompts.
- **Kill ring:** Emacs's clipboard history. Copying text in `ecef` (`M-w`, `y y`, or `y` in caret mode) adds it to the kill ring.
- **`browse-url`:** Emacs's standard interface for opening URLs. Setting `browse-url-browser-function` to `#'ecef-browse-url` routes URL opens to `ecef`.
- **Dynamic module (`--with-modules`):** A compiled shared library (`.so`) loaded directly into the Emacs process via `module-load`. `ecef` keeps its dynamic module tiny and pure C so browser crashes cannot take down Emacs.
- **No-toolkit / Lucid / GTK / PGTK / `pwayl`:** Emacs GUI build variants. *No-toolkit*, *Lucid*, and *GTK* are X11 builds (which also work on Wayland via Xwayland). *PGTK* (Pure GTK) is Emacs's native Wayland build. *`pwayl`* is a native Wayland Emacs build without GTK.
- **EXWM:** Emacs X Window Manager — an Emacs package that makes Emacs itself your X11 window manager, displaying X11 applications as Emacs buffers.
- **EWM:** Emacs Wayland Manager — a Wayland compositor designed around Emacs, displaying Wayland surfaces as Emacs buffers (used with `pwayl` or PGTK Emacs).

## Display and input terms

- **X11 / Xwayland:** The traditional Linux windowing system (X11) and its compatibility server (Xwayland) that lets X11 applications run on a Wayland desktop.
- **Reparenting:** Making one X11 window a child of another X11 window so it moves, clips, and stacks inside the parent. `ecef` uses reparenting on X11 to place Chromium inside an Emacs frame. Wayland forbids cross-client reparenting by design, which is why native Wayland requires a compositor such as EWM.
- **Parking window:** An invisible 1x1 X11 window owned by `ecef-host`. Before Emacs deletes a frame, `ecef` moves the browser's container window onto the parking window so X11 does not destroy the browser alongside the frame.
- **`xdg_toplevel`:** A top-level application window on Wayland. In EWM mode, each `ecef` view is an `xdg_toplevel` paired with an Emacs buffer.
- **XCB:** The low-level C library Chromium uses to speak the X11 protocol. `ecef-host` filters events on Chromium's XCB connection to keep unfocused keys and click-to-focus window managers behaving cleanly.
- **XSETTINGS:** An X11 desktop protocol used to advertise global UI properties such as DPI and scale factor (`Xft/DPI`, `Gdk/WindowScalingFactor`).
- **IME / XIM:** Input Method Editor (such as `fcitx5` or `IBus`) for typing CJK and other composed scripts. XIM is the older X11 input-method protocol used by X11 Emacs; Wayland uses `zwp_text_input_v3`.

## Chromium and `ecef` terms

- **CEF (Chromium Embedded Framework):** A C/C++ library that packages Chromium's rendering engine for embedding in other applications.
- **Alloy runtime:** CEF's minimal runtime style, which omits Chrome's toolbar, tab strip, and browser chrome while keeping Chromium's full web engine.
- **Windowed rendering vs. OSR (Off-Screen Rendering):** In *windowed rendering* (what `ecef` uses), Chromium draws directly to a native X11 or Wayland window. In *OSR*, Chromium renders to pixel buffers in memory that the host must copy and composite itself.
- **Browser / Renderer / GPU / Utility processes:** Chromium's multi-process architecture. One browser process (`ecef-host`) coordinates windows and IPC; separate sandboxed helper processes (`ecef-helper`) handle each site's rendering, GPU compositing, and network/storage I/O.
- **Site isolation (`--site-per-process`):** Chromium's security model that places different web origins in separate OS renderer processes.
- **Blink / V8 / Viz / ANGLE:** Chromium's core subsystems — Blink lays out HTML/CSS, V8 runs JavaScript, Viz composites layers onto the GPU, and ANGLE translates OpenGL ES calls to the platform graphics driver.
- **CDP (Chrome DevTools Protocol):** Chromium's structured control protocol, used internally by `ecef` for isolated-world scripts, page freezing, and IME composition control.
- **Isolated world:** A separate JavaScript global scope that shares a page's DOM but cannot be seen or tampered with by page scripts, and is unaffected by a page's Content Security Policy (CSP). `ecef` runs link hints, scrolling helpers, and caret mode in an isolated world.
- **OS sandbox (`Seccomp: 2`, user namespaces):** Linux kernel isolation that restricts what renderer processes can access. `Seccomp` filters system calls; user namespaces isolate privileges without requiring root.
- **VA-API:** Video Acceleration API — the Linux interface that lets the GPU decode H.264, HEVC, and VP9 video in hardware instead of on the CPU.
- **IPC / Pipe process:** Inter-process communication. `ecef-module.so` talks to `ecef-host` over a Unix socketpair and feeds decoded events into Emacs through a non-blocking Emacs pipe process (`make-pipe-process`).
- **DRM (Direct Rendering Manager vs. Digital Rights Management):** On Linux graphics, *DRM* refers to the kernel GPU subsystem (`/dev/dri/renderD*`, `fdinfo` GPU busy metrics). In media playback, *DRM* refers to Digital Rights Management (such as Widevine).
- **Widevine L1 / L3, CDM, HDCP:** Google's media DRM system. The *CDM* (Content Decryption Module, `libwidevinecdm.so`) performs decryption. L1 uses hardware trusted execution and *HDCP* (High-bandwidth Digital Content Protection); desktop Linux only supports L3 (software decryption), so some streaming services cap resolution.
- **`fontconfig` (`cache-12`):** The font-discovery library bundled in Chromium. On a first launch with an empty `~/.cache/fontconfig`, Chromium indexes system fonts once into `cache-12` files (~1 s); later launches reuse them.
- **SSIM (Structural Similarity Index):** A perceptual image comparison metric from 0 to 1 used by `ecef`'s visual golden and recorded-journey tests (threshold >= 0.96).
- **PSS vs. RSS:** Ways of measuring process memory on Linux. *RSS* (Resident Set Size) counts every memory page mapped by a process, which double-counts shared libraries like `libcef.so` across Chromium's multiple processes. *PSS* (Proportional Set Size) divides shared pages proportionally across the processes that map them, giving an accurate total footprint.
- **`BUILD-MANIFEST`:** A metadata file shipped in every self-built CEF tree and release tarball recording the exact CEF/Chromium commit, patch-set SHA-256, and GN build flags so builds can be verified and reproduced.
- **ADR (Architecture Decision Record):** A short record in [DECISIONS.md](DECISIONS.md) documenting why a design choice was made and what alternatives were tested and rejected.
