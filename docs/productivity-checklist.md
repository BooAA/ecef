# Authenticated Productivity Checklist & Feature Inventory

`ecef` gates office and productivity workflows hermetically on local fixtures in `tests/office.el` and `tests/office-ime.el`. To verify authenticated third-party suites (Google Workspace) with your own profile without storing credentials or running live accounts in CI, use the interactive checklist in `scripts/productivity-checklist.el`.

## Running the Interactive Checklist

Load the script inside your running Emacs session or launch it directly:

```sh
emacs -L lisp -l scripts/productivity-checklist.el -f ecef-productivity-checklist
```

Or inside Emacs:

```elisp
(load-file "scripts/productivity-checklist.el")
M-x ecef-productivity-checklist
```

### Keybindings (`ecef-productivity-checklist-mode`)

| Key | Action |
|---|---|
| `o` | Open the item's base URL in `ecef` using your existing profile |
| `p` | Mark the current item **PASS** |
| `f` | Mark the current item **FAIL** |
| `s` | Mark the current item **SKIP** |
| `n` | Attach or edit a short note for the current item |
| `r` | Export `productivity-checklist.md` into `M-x ecef-bug-report` (`keep-query` forced `nil`) |
| `q` | Quit checklist buffer |

Privacy guarantee: the checklist never reads, prompts for, or stores passwords, cookies, or URL query strings. `r` calls `ecef-bug-report` with `keep-query = nil` so query parameters and fragments are stripped before archiving.

## Smoke Steps (Authenticated Profile)

1. **Google Calendar** (`https://calendar.google.com`): Create an event, drag it to another time slot, resize its duration, delete it, and reload to confirm persistence.
2. **Google Docs** (`https://docs.google.com`): Type Zhuyin via `fcitx5-chewing` (`你好世界`), confirm the candidate popup tracks the canvas caret, test `Ctrl+B/I/U/Z/Y`, copy/paste styled HTML and a PNG image, and run File -> Print -> Save PDF.
3. **Google Sheets** (`https://sheets.google.com`): Enter numbers and `=SUM(A1:A3)`, navigate with `Tab`/`Enter`, copy/paste a cell range, and run File -> Download -> `.xlsx`.
4. **Google Slides** (`https://slides.google.com`): Enter Slideshow fullscreen, advance slides with arrow keys, exit with `Esc`, and confirm Emacs keyboard focus returns cleanly.
5. **Google Drive** (`https://drive.google.com`): Upload a local file via the file chooser and via drag-and-drop, download it back, and verify it opens cleanly.
6. **Google Meet** (`https://meet.google.com`): Join a test meeting, check camera and mic audio levels, share a single window, switch Emacs buffers while sharing to confirm capture stays live, then leave the call.

---

## Per-App Feature Inventory

Every productivity domain below records its hermetic test coverage, informational live-canary status, or explicit rationale if excluded from automated gating.

### Containerized Self-Hosted Office Suites (Evaluated & Skipped)

| Candidate | Decision | Rationale |
|---|---|---|
| Collabora Online (CODE) | **Skip** | Requires rootless container runtime (`podman`/`docker`, unavailable on build hosts), WOPI storage server, multi-GB image, 15–30 s startup, and tile-streaming noise. |
| OnlyOffice DocumentServer | **Skip** | Multi-GB container bundling PostgreSQL, RabbitMQ, and nginx; unsuitable for fast deterministic gating. |
| CryptPad | **Skip** | Requires Node backend, encrypted blob store, and account/session bootstrap without exercising extra browser APIs beyond static/JS fixtures. |
| Etherpad | **Skip** | `contenteditable` iframe editor; Quill 2.x + custom canvas editor already cover both DOM `contenteditable` and canvas-backed editing in < 50 ms. |

### Docs (Word Processor — `contenteditable` & Canvas Editor)

| Feature | Coverage | Suite & Check ID | Verified End-to-End Outcome |
|---|---|---|---|
| Plain ASCII typing | **Gated** | `office`: `docs-quill-type`, `docs-canvas-type` | Exact text read back from Quill Delta & canvas doc model |
| `fcitx5-chewing` IME in `contenteditable` | **Gated** | `office-ime`: `ime-docs-quill-chewing` | Committed CJK (`你好`) in Quill Delta + composition events |
| `fcitx5-chewing` IME in canvas editor + spot tracking | **Gated** | `office-ime`: `ime-docs-canvas-chewing`, `ime-docs-canvas-spot-1x/2x` | Committed CJK in canvas model + candidate popup tracks caret at 1x & 2x HiDPI |
| Editor shortcuts (`Ctrl+B/I/U/Z/Y`, `Ctrl+X`) | **Gated** | `office`: `docs-shortcuts-format`, `docs-shortcuts-undo-redo`, `docs-shortcuts-cx-policy` | Quill Delta attributes & undo/redo verified; `C-x` default forward vs custom cut verified |
| Rich HTML & PNG clipboard roundtrip + Emacs yank | **Gated** | `office`: `clip-rich-html-roundtrip`, `clip-png-image-roundtrip`, `clip-emacs-yank-canvas` | HTML bold/italic preserved across `[INS]` re-entry; 32×32 PNG RGB pixels intact; `ecef-yank` inserts kill-ring text into canvas editor |
| Custom right-click context menu | **Gated** | `office`: `docs-custom-context-menu` | JS `contextmenu` opens custom menu and applies bold formatting |
| Print / Export to PDF (`window.print()` & `ecef-print-to-pdf`) | **Gated** | `office`: `docs-cmd-print-pdf`, `docs-window-print-pdf` | Output `.pdf` starts with `%PDF-` and `pdftotext` extracts document heading |
| Large 100-page document (scroll, typing, PSS) | **Gated** | `office`: `docs-large-100p-scroll`, `docs-large-100p-type`, `docs-large-100p-pss` | Scroll rAF p95 <= 20 ms, typing p95 <= 16 ms, post-close PSS within +15 MB |
| Live published Doc view | **Informational** | `office-live`: `live-gdocs-view` | Non-gating canary (upstream DOM/network variability) |
| Multi-user CRDT/OT & spellcheck extensions | **Out of Scope** | — | Server backend / out-of-scope extension features |

### Sheets (Spreadsheet)

| Feature | Coverage | Suite & Check ID | Verified End-to-End Outcome |
|---|---|---|---|
| Cell editing & formula calculation (`=SUM`) | **Gated** | `office`: `sheets-formula-eval` | Typing `10`, `20`, `=SUM(A1:B1)` evaluates to `30` |
| Keyboard cell navigation (`Tab`, `Shift+Tab`, `Down`) | **Gated** | `office`: `sheets-kbd-nav` | Active coordinates move `A1 -> B1 -> A1 -> A2` |
| `fcitx5-chewing` IME in cell editor | **Gated** | `office-ime`: `ime-sheets-cell-chewing` | Committed CJK text saved into cell `B2` |
| Copy/paste HTML table range | **Gated** | `office`: `sheets-range-copy-paste` | Copied 2×2 range pasted into target range with matching cell values |
| Export `.xlsx` workbook | **Gated** | `office`: `sheets-export-xlsx` | Downloaded `.xlsx` has `PK\x03\x04` header; `xl/worksheets/sheet1.xml` contains `SUM(A1:B1)` & `30` |
| Large 10,000-cell grid (scroll, recalc, PSS) | **Gated** | `office`: `sheets-10k-scroll`, `sheets-10k-edit`, `sheets-10k-pss` | Scroll rAF p95 <= 20 ms, formula recalc <= 25 ms, post-close PSS within +15 MB |
| Live published Sheet view | **Informational** | `office-live`: `live-gsheets-view` | Non-gating canary |

### Slides (Presentations)

| Feature | Coverage | Suite & Check ID | Verified End-to-End Outcome |
|---|---|---|---|
| Enter & exit fullscreen (`requestFullscreen` + `Esc`) | **Gated** | `office`: `slides-fullscreen-enter`, `slides-fullscreen-esc` | Real X11 geometry equals display size in fullscreen and restores on `Esc` |
| Fullscreen arrow navigation (`Right`/`Left`) | **Gated** | `office`: `slides-fullscreen-nav` | Slide model advances `1 -> 2 -> 1` |
| Export slide as PNG | **Gated** | `office`: `slides-export-png` | Downloaded PNG verified with PIL (320×180, non-blank artwork) |
| Print multi-page slide deck to PDF | **Gated** | `office`: `slides-print-pdf` | `pdfinfo` confirms >= 3 pages and `pdftotext` extracts all 3 slide titles |
| Live published Slides view | **Informational** | `office-live`: `live-gslides-present` | Non-gating canary |

### Calendar

| Feature | Coverage | Suite & Check ID | Verified End-to-End Outcome |
|---|---|---|---|
| Month / Week view switching | **Gated** | `office`: `cal-view-switch` | FullCalendar switches `dayGridMonth` <-> `timeGridWeek` |
| Create event via slot click + modal | **Gated** | `office`: `cal-create-event` | `"Design Review"` present in `calendar.getEvents()` with ISO timestamps |
| Pointer drag reschedule & edge resize | **Gated** | `office`: `cal-drag-reschedule`, `cal-resize-event` | Real pointer drag shifts `start` and extends `end` in `calendar.getEvents()` |
| Event reminder Web Notification | **Gated** | `office`: `cal-web-notification` | `ECEF_EVT_NOTIFICATION` delivers exact title and body to Emacs |
| Live public Calendar embed | **Informational** | `office-live`: `live-gcal-embed` | Non-gating canary |

### Drive (File Management, OAuth & Cross-Origin Embeds)

| Feature | Coverage | Suite & Check ID | Verified End-to-End Outcome |
|---|---|---|---|
| File upload via chooser & `DataTransfer` drag-drop | **Gated** | `office`: `drive-upload-chooser`, `drive-upload-dnd` | Server receives upload and returns matching SHA-256 |
| Download PDF, `.xlsx`, `.docx`, `.png` | **Gated** | `office`: `drive-download-formats` | SHA-256 matches server fixture + magic bytes & content parsed |
| OAuth popup (`window.open` + `postMessage` + `close`) | **Gated** | `office`: `drive-oauth-popup` | Opener `#auth-status` updated to `tok-123` and popup view closed |
| Cross-origin HTTPS `SameSite=None; Secure; Partitioned` iframe cookies | **Gated** | `office`: `drive-xorigin-cookie-iframe` | Cookie persisted across iframe reload between `127.0.0.1` and `localhost` |
| Live public Drive view | **Informational** | `office-live`: `live-gdrive-download` | Non-gating canary |

### Meetings (Video Conferencing)

| Feature | Coverage | Suite & Check ID | Verified End-to-End Outcome |
|---|---|---|---|
| Screen & window share (source isolation + hidden persistence) | **Gated** | `tests/screen-share-source.el` | Chosen window pixels captured exclusively; stays live when hidden |
| Camera & mic capture + WebRTC loopback | **Gated** | `tests/camera.el`, `tests/webrtc.el` | Live video frame variance, DataChannel roundtrip, FFT audio tone verified |
| Live Meet landing pre-join | **Informational** | `office-live`: `live-gmeet-prejoin` | Non-gating canary |
