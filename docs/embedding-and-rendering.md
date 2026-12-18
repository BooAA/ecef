# Embedding and Rendering

In plain words: instead of copying rendered web pixels into Emacs buffers, `ecef` lets Chromium draw directly into a native X11 or Wayland window and keeps that window positioned over the Emacs window showing the buffer. That choice gives us hardware video decode, native IME candidate placement, and 60 Hz frame pacing directly from Chromium's compositor. See [glossary.md](glossary.md) for display terms.

`ecef` uses CEF's windowed rendering (`windowless_rendering_enabled = false`) with the Alloy runtime style (`CEF_RUNTIME_STYLE_ALLOY`). Alloy omits Chrome's toolbar, tab strip, and browser frame while keeping Chromium's native Aura/Ozone/[cc & Viz compositor](https://chromium.googlesource.com/chromium/src/+/main/docs/how_cc_works.md) pipeline intact (see also [How Chromium Displays Web Pages](https://www.chromium.org/developers/design-documents/displaying-a-web-page-in-chrome/)).

Off-screen rendering (OSR) was rejected early (see [DECISIONS.md](DECISIONS.md), ADR-001): OSR either reads pixels back to the CPU or forces the host to maintain its own GL/DMA-BUF compositor, complicates zero-copy VA-API video decode, and requires manually re-implementing cursor shapes, IME candidate rectangles, wheel physics, and fractional scaling.

## Platform modes

`ecef-embed-mode` defaults to `'auto`, which inspects the Emacs display environment and chooses one of three windowing paths:

```
X11 / Xwayland (reparent)      EXWM (X11 top-level)        EWM (Wayland top-level)
+------------------------+     +----------------------+    +----------------------+
| Emacs frame (X11)      |     | Root window (EXWM)   |    | EWM compositor       |
|  +--------+ +--------+ |     |  +--------+ +------+ |    |  +--------+ +------+ |
|  | Emacs  | | cont.  | |     |  | Emacs  | | ecef | |    |  | Emacs  | | xdg  | |
|  | window | | + CEF  | |     |  | buffer | | win  | |    |  | buffer | | surf | |
|  +--------+ +--------+ |     |  +--------+ +------+ |    |  +--------+ +------+ |
+------------------------+     +----------------------+    +----------------------+
```

### X11 embedded mode (`toplevel = false`)

This is the default for no-toolkit, Lucid, and GTK X11 Emacs, both on native X11 window managers (`xfwm4`, `i3`, `mutter`, `openbox`) and on Wayland desktops via rootless Xwayland.

`ecef-host` opens a dedicated X11 control connection (`host/x11_embed.cpp`) and creates an unmapped 1x1 **parking window** (`parkingWin_`). Each browser view owns a lightweight X11 **container window** (`containerXid_`), and CEF attaches its own `browserXid_` inside that container via `CefWindowInfo::SetAsChild(containerXid_, ...)`. When `CREATE_VIEW` already knows the target Emacs frame and pixel geometry, the container is placed there directly instead of starting at a default 800x600 and immediately resizing.

Emacs drives layout from `window-state-change-functions`: a coalesced zero-delay timer walks live browser buffers, computes `(window-inside-pixel-edges win)` relative to the frame, and sends `REPARENT`, `RESIZE`, and `SET_VISIBLE` commands only when values change.

Three details make X11 reparenting reliable across window managers:

- **Frame evacuation:** Before Emacs deletes a frame, Lisp sends `REPARENT` with `parent = 0`. The host reparents `containerXid_` back onto `parkingWin_`, unmaps it, and calls `XSync` before Emacs destroys the frame window. Without this, X11's cascade destruction would kill `browserXid_` out from under Chromium.
- **Anti-flicker sibling swap:** When switching to a freshly created view, mapping waits up to 120 ms for `OnLoadEnd`. When switching back to an already-loaded view, mapping waits for a CDP double `requestAnimationFrame` round-trip so the old buffer is not hidden until the incoming view has painted a fresh frame.
- **Deferred container teardown:** When a view closes, `OnBeforeClose` defers `XDestroyWindow(containerXid_)` (`destroyContainerWhenEmpty`) until Chromium finishes destroying `browserXid_` and its GLX surface, avoiding races with ANGLE's `WindowSurfaceGLX`.

### EXWM top-level mode (`toplevel = true` on X11)

Under EXWM, Emacs itself is the X11 window manager, so reparenting into an Emacs frame would fight EXWM's own window management. Instead, `containerXid_` is created as a normal top-level child of the root window with `WM_CLASS` `("ecef", "Ecef")` and `WM_DELETE_WINDOW` wired to `ECEF_EVT_CLOSE_REQUESTED`.

`ecef-host` emits `ECEF_EVT_XWINDOW {"xid": containerXid_}` so Lisp can pair the EXWM buffer with the browser view. Window title updates (`_NET_WM_NAME` / `WM_NAME`) are throttled to 50 ms and deferred completely while a view is hidden or frozen so background tabs generate zero X11 property traffic.

### EWM Wayland top-level mode (`--wayland`)

Wayland has no client-side window reparenting protocol. When running inside EWM with either `pwayl` Emacs or PGTK Emacs, `ecef` starts `ecef-host --wayland`, which passes `--ozone-platform=wayland`, `--class=org.gnu.emacs.ecef`, and `--enable-wayland-ime` to Chromium.

Instead of X11 containers, each view is created through CEF Views (`CefBrowserView::CreateBrowserView` inside a frameless `CefWindow::CreateTopLevelWindow` with `CEF_RUNTIME_STYLE_ALLOY`). Before showing the window, the host sets an initial pairing title `"ecef-<id>"` and sends `ECEF_EVT_XWINDOW {"xid": 0, "token": "ecef-<id>"}` so EWM binds the `xdg_toplevel` surface to the Emacs buffer.

On Wayland, `CDPScreenshotNewSurface` is enabled in `host/chromium_flags.h` so `Page.captureScreenshot` uses Viz `CopyFromSurface` directly instead of blocking on `wp_presentation` feedback. `CefWindowDelegate::CanDeactivate` (added by `cef-native-browser-apis.patch`) prevents minibuffer permission prompts from causing EWM's keyboard redirect to fire a spurious `window.blur` on the page.

## GPU-only rendering and VA-API video decode

`ecef` disables software rasterization fallback (`--disable-software-rasterizer`). If a machine lacks a working hardware OpenGL/DRM render node, `ecef` fails loudly with a diagnostic instead of silently falling back to SwiftShader and burning CPU. Chromium's upstream GPU blocklist is left intact.

VA-API hardware video decode is enabled by default (`ecef-hardware-video-decode` is `'auto`), which passes `--hw-video-decode` (`ECEF_HW_VIDEO_DECODE=1`) and adds `AcceleratedVideoDecodeLinuxGL` to `--enable-features`. Setting `ecef-hardware-video-decode` to `nil` provides an explicit software-decode escape hatch by passing `--disable-accelerated-video-decode` and adding `AcceleratedVideoDecodeLinuxGL` to `--disable-features` (needed on Chromium 140+ where VA-API is otherwise on by default).

On X11 with default ANGLE/GLX, VA-API decodes via a single GPU VPP `NV12 -> AR24` path (`video-pixels` verifies zero color/stride corruption). On Wayland, Ozone natively uses zero-copy DMA-BUF `NV12` surfaces (`AcceleratedVideoDecodeLinuxZeroCopyGL`). Because `ecef` renders directly through Chromium's Viz compositor without an extra toolkit scene-graph pass, GPU utilization stays low across 1080p and 4K scrolling and video workloads (see [performance.md](performance.md)).

## HiDPI scaling

- **X11 / Xwayland:** `X11Embed` watches `XSETTINGS` (`Xft/DPI` and `Gdk/WindowScalingFactor`). Emacs and `ecef-host` exchange physical pixel coordinates for X11 window geometry, and Chromium converts between physical pixels and CSS DIPs internally.
- **Wayland (EWM):** Chromium's Ozone/Wayland backend consumes `wp_fractional_scale_v1` directly on each `xdg_toplevel`, and Emacs/EWM exchange logical DIP coordinates.
- **Rootless Xwayland 4K@60 at 2x scale:** Under GNOME Wayland, rootless Xwayland does not expose CRTC vblank phase (`glXGetSyncValuesOML` returns `msc == 0`). This affects `ecef` under X11 Emacs and `google-chrome --ozone-platform=x11` identically; EWM (with `pwayl` or PGTK Emacs) and `xwayland-native-scaling` use native Wayland presentation.
