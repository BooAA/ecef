# Input, Focus, and IME

In plain words: both Emacs and the embedded Chromium view want keyboard input, so `ecef` uses two modes — normal mode (Emacs owns the keyboard) and insert mode (the web page owns the keyboard) — backed by an XCB event filter on X11 and compositor bindings on Wayland so unfocused views never steal Emacs keys and `C-g`, `M-x`, and `C-x` always escape back to Emacs. See [glossary.md](glossary.md) for XCB/IME/XIM terms.

```
Key event
  ├── Normal mode ──► Emacs handles key (unfocused X11 keys forwarded via xcb_filter)
  └── Insert mode ──► 1. Active IME composition? ──► IME
                      2. Pointer lock / fullscreen + Escape? ──► exit lock/fullscreen
                      3. Open page modal / dialog + Escape?  ──► dismiss modal
                      4. Unfocus (C-g, Escape) or forward (M-x, C-x)? ──► Emacs
                      5. Otherwise ──► Chromium web page
```

## Normal mode and insert mode

Every `ecef` buffer operates in one of two states:

- **Normal mode (default):** Emacs owns keyboard focus. Single-key bindings (`j`/`k`, `f`, `v`, `o`, `C-s`) run Emacs commands. Clicking inside the page notifies Emacs via `ECEF_EVT_FOCUS_CHANGED {"focused": true, "clicked": true}`, which switches the buffer to insert mode (`[INS]` in the mode line). Synthetic clicks dispatched by link hints suppress click-to-focus for 250 ms (`suppressClickFocusUntilUs_`) so following a normal link does not leave you stuck in insert mode, whereas clicking a text input still enters insert mode.
- **Insert mode:** Emacs sends `ECEF_CMD_SET_FOCUS {"focused": true}`. On X11, `ecef-host` calls `XSetInputFocus` on `browserXid_` and `CefBrowserHost::SetFocus(true)`; on Wayland, EWM directs keyboard focus to the view's `xdg_toplevel` surface. Keystrokes go straight to Chromium until an unfocus or forward key returns control to Emacs.

## XCB event interposition on X11 (`host/xcb_filter.cpp`)

In X11 embedded mode, Chromium creates `browserXid_` on its own private XCB connection and selects XInput2 `XI_KeyPress` and `XI_KeyRelease`. Because X11 and XI2 event masks are per-client, `ecef-host`'s separate Xlib control connection cannot clear Chromium's key mask while the buffer is in normal mode. Without intervention, hovering the pointer over an unfocused web view would cause Chromium to swallow Emacs keystrokes.

Earlier approaches — container-scoped `XGrabKey` and an X11 focus proxy window — both failed in practice (see [DECISIONS.md](DECISIONS.md), ADR-002). `XGrabKey` raced with window-manager shortcuts and produced `NotifyGrab`/`NotifyUngrab` focus churn whenever Emacs opened the minibuffer (`C-x C-f`), while a focus proxy broke click-to-focus WMs and IME candidate placement.

Instead, `host/xcb_filter.cpp` interposes `xcb_poll_for_event` and `xcb_poll_for_queued_event` on Chromium's XCB connection (explicitly skipping `X11Embed`'s own connection to prevent self-deadlock). It performs three narrowly scoped jobs:

1. **Unfocused key forwarding:** When `!focused_`, `XCB_KEY_PRESS` and `XI_KeyPress` arriving on `browserXid_` are consumed before Aura sees them and forwarded to the Emacs frame (`parentXid_`) via `XSendEvent`, with zero `XGrabKey` calls.
2. **Spurious `FocusOut` suppression:** Drops core `XCB_FOCUS_OUT` and `XI_FocusOut` on a focused reparented view while the pointer stays inside `containerXid_`, preventing click-to-focus WMs from collapsing open DOM dropdowns and menus.
3. **Grab/ungrab boundary noise filtering:** Drops `NotifyGrab` and `NotifyUngrab` `EnterNotify`/`LeaveNotify` events on `browserXid_` so click-to-focus `AllowEvents(ReplayPointer)` does not synthesize a stray `mousemove` ahead of `mousedown`.

`xcb_filter.cpp` never mutates event timestamps, coordinates, or modifier masks. Earlier attempts to shift timestamps backward to prevent cross-frame double-click merging violated Blink's `PerformanceEventTiming` / `SoftNavigationHeuristics` monotonic clock invariant and crashed renderers on SPAs; that bug is fixed cleanly at the source in `scripts/patches/chromium-x11-window-click-isolation.patch` (see [patches.md](patches.md)).

## Key interception and Escape precedence

Emacs configures two key lists via `ECEF_CMD_SET_KEYS`: `unfocus` keys (default `C-g`, `<escape>`) and `forward` keys (default `M-x`, `C-x`). In `CefKeyboardHandler::OnPreKeyEvent` on `TID_UI`, intercepted keys follow a strict precedence order before reaching Emacs:

1. **Active IME composition:** If an input method preedit is in progress, the key belongs to the IME first so `<escape>` or `C-g` cancels composition instead of unfocusing the view.
2. **Pointer lock and HTML5 fullscreen:** `<escape>` exits active pointer lock (`UnlockPointer()`) or fullscreen before unfocusing.
3. **Web modals, dialogs, and popovers:** For `<escape>`, `ecef` checks whether the page has an open `<dialog>`, `[aria-modal="true"]`, or `:popover-open` element so `<escape>` dismisses the page overlay first before leaving insert mode.
4. **Return to Emacs:** Matching `unfocus` or `forward` keys emit an essential `ECEF_EVT_KEY` frame, return focus to Emacs, and return `true` to consume the event.

Under EWM on Wayland, per-surface intercept bindings are registered directly with EWM's compositor so `C-x`, `M-x`, and `C-g` route back to Emacs even if a page is busy.

## IME and XIM hygiene

Input methods present two subtle failure modes in embedded browsers, and `ecef` addresses both:

- **Preedit leak on blur (X11 fcitx5/IBus):** Switching away from an `ecef` buffer while a CJK preedit string is active used to leak committed characters into the page for two reasons: Blink's `FocusController` auto-commits active preedit on immediate blur, and fcitx5's asynchronous D-Bus `notify-focus-out` can deliver a `GtkIMContext` `"commit"` callback after `SetFocus(false)`. On `setFocus(false)`, `View` now cancels preedit via CDP `Input.imeSetComposition("")` and defers `finishPendingBlur` by 40 ms. In addition, `host/xcb_filter.cpp` interposes `g_signal_connect_data` for `GtkIMContext` `"commit"` signals and drops delayed commits on `TID_UI` whenever `!Host::shouldAllowImeCommit()`.
- **Emacs XIM teardown races:** When deleting an X11 Emacs frame, `ecef--drain-xim-key-release` checks `ecef-module-x-keymap` so Emacs does not hit XIM `XDestroyIC` / `XIM_SYNC_REPLY` stalls if a key release is still in flight.
- **Wayland IME:** Under EWM (`pwayl` and PGTK), `--enable-wayland-ime` uses native `zwp_text_input_v3` directly with the compositor, with candidate popup spot coordinates verified at both 1x and 2x scale.
