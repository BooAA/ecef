# ecef — Chromium inside Emacs

`ecef` displays web pages as ordinary Emacs buffers. You switch to them with `C-x b` (`switch-to-buffer`), split them beside your code with `C-x 2` or `C-x 3`, follow links from the keyboard, and control them from Emacs Lisp.

Because Emacs evaluates Lisp on a single thread, `ecef` runs Chromium in a separate process and asks it to draw directly into a native window kept aligned over the Emacs window showing the buffer. Emacs only sends short commands and receives events, so a slow or crashing page does not freeze the editor. If the browser process exits unexpectedly, `ecef` restarts it.

![ecef displaying the GNU Emacs website beside an Emacs Lisp buffer in plain Emacs](docs/screenshots/ecef-split.png)

**Requirements at a glance:** Linux `x86_64` with a hardware GPU (no software fallback, so headless VMs and remote X forwarding without a GPU are not supported); `glibc` 2.38 or newer for the prebuilt tarball; **GNU Emacs built from the `master` branch** (`32.0.50`, tested at commit `9bf212f7a51f`) with dynamic modules (`--with-modules`). Linux only (no macOS or Windows).

---

## Emacs & Display Requirements

`ecef` tracks GNU Emacs `master` (`32.0.50`, tested at `9bf212f7a51f` — older Emacs releases are not tested). Before installing, check two things inside Emacs:

1. **Dynamic module support:** Evaluate `M-: module-file-suffix RET`. It must return a non-nil string (such as `".so"`).
2. **Display setup:** Evaluate `M-: window-system RET` and check which case matches yours:
   - **X11 Emacs (`window-system` is `x`)** — works with no-toolkit, Lucid, and GTK X11 builds on native X11 window managers and on Wayland desktops via Xwayland.
   - **EXWM** — works. `ecef` creates standard top-level X11 windows that EXWM manages as buffers.
   - **Native Wayland Emacs (`pwayl` or PGTK, `window-system` is `pgtk` or `pwayl`)** — works when running inside [EWM](docs/glossary.md#emacs-terms) (Emacs Wayland Manager). Standalone PGTK Emacs outside EWM is not supported because Wayland forbids one client from reparenting another client's window; on GNOME, KDE, or Sway Wayland without EWM, use an X11 Emacs build over Xwayland instead.
3. **Wayland screen sharing:** Screen sharing in Wayland sessions needs `xdg-desktop-portal` with a ScreenCast backend (e.g. `xdg-desktop-portal-gnome`); if sharing is refused on GNOME, run `systemctl --user restart xdg-desktop-portal-gnome xdg-desktop-portal`. Under EWM, `xdg-desktop-portal-gnome` is required alongside either EWM's session launcher (`ewm-session` + `ewm-portals.conf`) or `contrib/ewm-ecef-session` (with no concurrent GNOME login for the same user), and GTK ≥ 4.19 (Debian 13's GTK 4.18 crashes GTK 4 programs, including the portal, under EWM); see [docs/compatibility.md](docs/compatibility.md).

See [docs/compatibility.md](docs/compatibility.md) for the full platform and Web API table, and [docs/glossary.md](docs/glossary.md) for any unfamiliar terms.

---

## Installation

### As an Emacs package (recommended)

Install the Lisp package, for example with `use-package` (Emacs installs the latest release):

```elisp
(use-package ecef
  :vc (:url "https://github.com/BooAA/ecef" :lisp-dir "lisp")
  :commands (ecef ecef-browse-url)
  :custom
  (browse-url-browser-function #'ecef-browse-url))
```

or with `C-u M-x package-vc-install RET https://github.com/BooAA/ecef RET` (the prefix argument selects the latest release). To pin a specific release, add `:rev "v1.7.0"`. Each release records the checksum of its native code; development revisions between releases have no native bundle to download.

Then type `M-x ecef`. The first time, Emacs asks whether to download the **native bundle** for this version (the browser engine and its helpers, about 180 MB) and shows its size. The download runs in the background; when it finishes, `ecef` verifies it, installs it inside the package directory and opens your page. After a package update, the next `M-x ecef` offers the bundle for the new version the same way. Offline machines can install a copied `ecef-native-v1.7.0-linux-x86_64.tar.gz` with `M-x ecef-install-native-from-file`; `M-x ecef-native-info` shows what is installed and where. `package-vc` installs include `scripts/check-runtime.sh`: run it in the package directory to list any missing system libraries. The prebuilt binaries are built against Debian 13 (`glibc` 2.38), which runs on Debian 13+, Ubuntu 24.04+, and current Fedora/Arch releases; older distributions such as Debian 12 or Ubuntu 22.04 must build from source.

### All-in-one release tarball

Download the Linux `x86_64` release archive from the project's Releases page. It contains the Lisp package, the native bundle and the source tree, and is built against Debian 13 (`glibc` 2.38), which runs on Debian 13+, Ubuntu 24.04+, and current Fedora/Arch releases; older distributions such as Debian 12 or Ubuntu 22.04 have an older `glibc` and must build from source.

```sh
tar -xf ecef-v1.7.0-linux-x86_64.tar.gz
cd ecef-v1.7.0-linux-x86_64
make check
```

`make check` verifies that required system libraries are installed, checks `SHA256SUMS`, and prints the installed engine version. On Debian/Ubuntu it prints an `apt install` command if any library is missing; on other distributions, install the matching X11, NSS, Mesa/DRM, and ALSA/PipeWire packages from your package manager.

Add `lisp/` to your Emacs init file:

```elisp
(add-to-list 'load-path "/path/to/ecef-v1.7.0-linux-x86_64/lisp")
(require 'ecef)
(setq browse-url-browser-function #'ecef-browse-url)
```

Or with `use-package`:

```elisp
(use-package ecef
  :load-path "/path/to/ecef-v1.7.0-linux-x86_64/lisp"
  :commands (ecef ecef-browse-url)
  :custom
  (browse-url-browser-function #'ecef-browse-url))
```

The tarball ships the same `Makefile` as the source repository. Running `make` inside an extracted tarball verifies that the prebuilt binaries match `BUILD-MANIFEST` and prints the `load-path` snippet without compiling.

**Updating and uninstalling:** To update, extract the new tarball and point `load-path` at it (your cookies and logins live in `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-profile`, override with `ECEF_PROFILE_DIR`, separate from the install directory). To uninstall, remove the `ecef` directory, remove the lines from your init file, and optionally delete `~/.cache/ecef` and `~/.local/share/ecef`.

<details>
<summary>Building from source (most users do not need this)</summary>

Building from source compiles Chromium/CEF from scratch unless you already have a matching self-built CEF tree on disk.

Requirements: 100+ GB free disk space (`CEF_WORK`, default `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-build`), 32 GB RAM recommended (64 GB for full parallel linking), and roughly 3 hours on a 96-core machine (longer on fewer cores). Stages are stamped so interrupted builds resume cleanly.

```sh
make deps   # Debian/Ubuntu only; runs sudo apt-get for build packages
make        # fetches, patches, and builds the pinned CEF if needed, then builds ecef
```

Plain `make` never invokes `sudo`. To reuse an existing matching CEF build, pass `make CEF_ROOT=/path/to/cef_binary_*_linux64`. To rebuild an extracted prebuilt tarball from source, run `make clean-prebuilt && make`. See [docs/building.md](docs/building.md) for all targets, GN flags, and reproducibility details.

</details>

---

## Your first five minutes

1. **Open a page:** Type `M-x ecef RET`, enter a URL or search term (for example `gnu emacs`), and press `RET`. Emacs opens a new `ecef-mode` buffer and displays the rendered page inside the window. The very first launch on a fresh machine takes about a second extra while Chromium builds its font cache; subsequent launches start in under a second.
2. **Scroll and move around:** The buffer starts in *normal mode*, where Emacs owns the keyboard. Use `j` / `k` (or `C-n` / `C-p`, arrow keys) to scroll by line, `SPC` / `S-SPC` (or `C-v` / `M-v`) to scroll by page, and `g g` / `G` to jump to the top or bottom.
3. **Follow a link with the keyboard:** Type `f` (`ecef-hints`). Short letter labels appear over every clickable element on the page. Type a label to click that link, or `C-g` to cancel. Type `F` (`ecef-hints-new-buffer`) to open the link in a new buffer.

   ![Link hints active over the GNU Emacs website with minibuffer prompt](docs/screenshots/ecef-hints.png)
4. **Type into a web form:** Type `i` (`ecef-insert-mode`) or click an input box on the page. The mode line displays `[INS]`, meaning keystrokes now go to the web page. Type your text, then press `C-g` or `<escape>` to return to normal mode. `M-x` and `C-x` always reach Emacs even while in insert mode.
5. **Copy text without the mouse:** Type `v` (`ecef-caret-mode`) to place a keyboard caret in the page. Move with `h`/`j`/`k`/`l` or `w`/`b`, press `v` to begin selecting, and press `y` (`ecef-caret-yank`) to copy the selection into the Emacs kill ring.
6. **Switch buffers and split windows:** Use `C-x 3` to view code beside the web page, `C-x b` to switch away, and `x` (`ecef-close`) when you are done with the buffer (closing an `ecef` buffer discards unsaved page state without a prompt).

---

## Keybindings

In Emacs notation, `C-` means Control, `M-` means Alt/Meta, and `S-` means Shift. Press `?` (`describe-mode`) inside any `ecef` buffer to see all active bindings.

| Keys | Command | Effect |
|---|---|---|
| `?` | `describe-mode` | Show all keybindings and mode help |
| `i` | `ecef-insert-mode` | Enter insert mode (`C-g` or `<escape>` exits) |
| `g i` | `ecef-focus-input` | Focus the first text input on the page |
| `j` / `k` / `h` / `l` | `ecef-scroll-down` / `-up` / `-left` / `-right` | Scroll (also `C-n`/`C-p`/`C-b`/`C-f` and arrows) |
| `d` / `u` | `ecef-scroll-half-page-down` / `-up` | Scroll half a page |
| `SPC` / `S-SPC` | `ecef-scroll-page-down` / `-up` | Scroll a full page (also `C-v` / `M-v`) |
| `g g` / `G` | `ecef-scroll-top` / `-bottom` | Jump to top or bottom (also `M-<` / `M->`) |
| `g s` | `ecef-scroll-cycle-target` | Cycle the active scrollable pane |
| `f` / `F` | `ecef-hints` / `ecef-hints-new-buffer` | Follow a link via keyboard hints (here / new buffer) |
| `y f` / `g h` | `ecef-hints-copy-link` / `ecef-hints-hover` | Copy link URL / hover element via hints |
| `v` | `ecef-caret-mode` | Enter caret mode (`v`/`V` select, `y` copies to kill ring) |
| `C-s` / `C-r` / `/` | `ecef-isearch` / `ecef-isearch-backward` | Search in page (`n` / `N` for next / previous match) |
| `o` / `O` / `g e` | `ecef-open` / `ecef-open-new-buffer` / `ecef-edit-url` | Open URL or search (here / new buffer / edit current) |
| `p` / `P` | `ecef-open-clipboard` / `ecef-open-clipboard-new-buffer` | Open URL from clipboard |
| `H` / `L` | `ecef-back` / `ecef-forward` | History back / forward (also `M-<left>` / `M-<right>`) |
| `r` | `ecef-reload` | Reload the current page |
| `y y` / `M-w` / `C-y` | `ecef-copy-url` / `ecef-copy-selection` / `ecef-yank` | Copy URL / copy selection / paste |
| `+` / `-` / `=` | `ecef-zoom-in` / `ecef-zoom-out` / `ecef-zoom-reset` | Zoom in, out, or reset |
| `J` / `K` / `x` | `ecef-previous-buffer` / `ecef-next-buffer` / `ecef-close` | Cycle `ecef` buffers / close current buffer (discards unsaved state without a prompt) |

All normal-mode bindings live in `ecef-page-mode-map` (and caret-mode bindings in `ecef-caret-mode-map`), so you can rebind them with `define-key` or `keymap-set` like any other Emacs mode. Standard Emacs navigation keys (`C-n`/`C-p`, `C-v`/`M-v`, `M-<`/`M->`, `C-s`, `M-w`, `C-y`) and mouse Back/Forward buttons (`[mouse-8]`/`[mouse-9]`) work alongside the single-letter defaults (`j`/`k`, `f`, `v`, `y`).

---

## Everyday features

- **Downloads and printing:** Files save to `ecef-download-directory` (default `nil`, which uses your XDG download directory or `~/Downloads`), with progress shown in the mode line and in `*ecef-downloads*` (`M-x ecef-downloads`: `k` cancel, `RET` open file, `d` open folder), and per-MIME-type handlers can be bound via `ecef-download-action-alist`. Export any page to PDF with `M-x ecef-print-to-pdf`, or trigger `window.print()` on a page to prompt for a PDF destination in Emacs without blocking on system print dialogs.
- **Media sniffer & HLS downloader:** `M-x ecef-media-download` lists media loaded by the current page (HLS `.m3u8` with variant resolution/bitrate, MP4, WebM, audio) and downloads in the background to `ecef-media-download-directory` (`~/Downloads`) using the browser's own network stack so cookies never touch child command lines; optional system `ffmpeg` remuxes local HLS segments (including AES-128 and separate audio renditions) to `.mp4`. Only download content you have rights to; DRM-protected and live streams are not supported.
- **PDFs:** Inline PDFs open in Chromium's built-in PDF viewer by default (`ecef-pdf-viewer` is `t`), while attachment PDFs download normally. Set `(setq ecef-pdf-viewer nil)` if you prefer downloading all PDFs to view in `DocView` or `pdf-tools`.
- **Local video player:** `M-x ecef-play-video` plays a video or audio file from disk (MP4, WebM, MP3, Ogg, … with hardware decode) in a full-window player with keyboard controls (`SPC` play/pause, arrows seek and volume, `f` fullscreen, `m` mute, `[` / `]` speed) and shows a matching `.vtt`/`.srt` subtitle file. ecef adds no Dired bindings; bind `ecef-dired-play-video` yourself, e.g. `(with-eval-after-load 'dired (keymap-set dired-mode-map "V" #'ecef-dired-play-video))`.
- **Media, permissions, and background buffers:** Hardware video decoding is on by default. Camera, microphone, notification, and screen-sharing requests prompt in the minibuffer (screen sharing lets you pick a specific monitor or window on X11, or Screen vs. Window via the Wayland desktop portal; geolocation prompts are off by default unless `ecef-enable-geolocation` is `t`). Decisions persist across restarts when `ecef-permission-file` is set, and `M-x ecef-site-settings` lets you inspect or revoke them. Hidden buffers stop painting and freeze after 5 minutes when idle, but buffers playing audio, playing muted video, or running active calls/downloads are never paused or frozen.
- **External links and cookies:** Clicking a non-web URL scheme (`mailto:`, `tel:`, etc.) prompts for confirmation in Emacs before handing it to `xdg-open` asynchronously. Cookies flush to disk on shutdown (with opt-in `ecef-persist-session-cookies`).
- **Developer tools and console:** Run `M-x ecef-devtools` (or choose Inspect from the context menu) to open Chromium DevTools, `M-x ecef-console` (or `ecef-console-log`) to stream page console messages into `*ecef-console*`, or set `ecef-remote-debugging-port` for localhost CDP debugging.
- **Input methods (IME):** `fcitx5` and `IBus` work on X11, and native Wayland IME (`zwp_text_input_v3`) works under EWM. Switching buffers while a preedit string is open cancels the preedit cleanly. Use `ecef-host-extra-env` to pass IM variables (such as `"XMODIFIERS=@im=fcitx"`) to `ecef-host` without modifying Emacs's own `process-environment`.
- **Scripting from Emacs Lisp:** Route specific URL patterns to `ecef` using `browse-url-handlers`:
  ```elisp
  (setq browse-url-handlers
        '(("^https://docs\\.gnu\\.org/" . ecef-browse-url)
          ("." . browse-url-default-browser)))
  ```

---

## Configuration

Browse all options interactively with `M-x customize-group RET ecef RET`. The variables you are most likely to change:

| Option | Default | What it does |
|---|---|---|
| `ecef-search-url` | `"https://duckduckgo.com/?q=%s"` | Search URL template used when input to `ecef` or `ecef-open` is not a URL. |
| `ecef-search-engines` | `'(("g" . ...) ...)` | Alist of short keyword prefixes (for example, `g emacs` searches Google). |
| `ecef-download-directory` | `nil` | Directory for downloaded files; `nil` uses your XDG download directory or `~/Downloads`. |
| `ecef-media-download-directory` | `"~/Downloads"` | Directory where `M-x ecef-media-download` saves downloaded media files. |
| `ecef-media-ffmpeg-program` | `"ffmpeg"` | `ffmpeg` executable used to remux downloaded HLS segments into `.mp4` (optional; not needed for direct files). |
| `ecef-media-concurrency` | `6` | Parallel segment requests for HLS downloads. |
| `ecef-pdf-viewer` | `t` | Non-nil opens inline PDFs in Chromium; `nil` downloads all PDFs to Emacs (`DocView` / `pdf-tools`). |
| `ecef-print-background` | `t` | Include CSS background colors and images when exporting PDFs (`ecef-print-to-pdf` / `window.print()`). |
| `ecef-hardware-video-decode` | `'auto` | Uses your GPU to decode video and save CPU; set to `nil` to force software decoding if your driver misbehaves. |
| `ecef-autoplay` | `'allow` | Per-view media autoplay policy: `'allow`, `'muted`, or `'deny`. |
| `ecef-permission-file` | `ecef-permissions.eld` | File under `user-emacs-directory` for persisting site permission decisions (`0600`), or `nil` for session-only. |
| `ecef-enable-geolocation` | `nil` | Non-nil allows pages to prompt for geolocation permission (requires host restart). |
| `ecef-persist-session-cookies` | `nil` | Non-nil persists session cookies across `ecef-host` restarts (requires host restart). |
| `ecef-remote-debugging-port` | `nil` | TCP port on localhost for Chromium DevTools remote debugging (requires host restart). |
| `ecef-console-log` | `nil` | Non-nil forwards page console messages to the `*ecef-console*` buffer. |
| `ecef-host-extra-env` | `nil` | List of `"KEY=VALUE"` strings passed only to `ecef-host` (e.g. X11 IM variables). |
| `ecef-unfocus-keys` | `'("C-g" "<escape>")` | Keys that leave insert mode and return keyboard focus to Emacs. |
| `ecef-forward-keys` | `'("M-x" "C-x")` | Keys that always forward to Emacs, even while in insert mode. |
| `ecef-embed-mode` | `'auto` | Selects X11 child-window embedding, EXWM, or EWM Wayland automatically. |

---

## Widevine DRM (optional)

`ecef` does not bundle Google's proprietary Widevine Content Decryption Module (CDM). If you need DRM playback, run `make fetch-widevine` inside the `ecef` directory (or `make WIDEVINE=1` when building from source) to download it directly from Google's official Chrome repository into `${XDG_DATA_HOME:-~/.local/share}/ecef/WidevineCdm` without root privileges. If Google Chrome is already installed at `/opt/google/chrome/WidevineCdm`, `ecef` detects it automatically.

<details>
<summary>Widevine management, Linux L3 expectations, and legal notice</summary>

- Manage the local installation with `./scripts/fetch-widevine.sh --status`, `--update`, or `--remove`.
- To disable Widevine without deleting files, set `(setq ecef-widevine-cdm-path nil)` and run `M-x ecef-stop`.
- **Linux L3 limitation:** Desktop Linux only supports Widevine L3 (software decryption) with no hardware L1/TEE path and no persistent offline licenses. Some commercial streaming tiers that require L1/HDCP may cap resolution or decline playback.
- **Legal notice:** `libwidevinecdm.so` is proprietary software owned by Google LLC and governed by Google's Chrome Terms of Service (`https://www.google.com/chrome/terms/`), not `ecef`'s GPLv3+ license. Plain `make` never downloads proprietary software; `make WIDEVINE=1` accepts Google's Terms of Service non-interactively.

</details>

---

## Troubleshooting and bug reports

`ecef` runs Chromium's Linux OS sandbox (`Seccomp` syscall filtering plus isolated user and PID namespaces) and strict site isolation by default, and refuses to start unsandboxed unless you explicitly opt out.

- **Ubuntu 24.04+ sandbox startup error:** Ubuntu 24.04 restricts unprivileged user namespaces via AppArmor by default, which causes `ecef-host` to refuse starting unsandboxed. Create `/etc/apparmor.d/ecef` permitting `userns` for `ecef-host` and `ecef-helper` (adjust the path to your install directory) and reload AppArmor:
  ```sh
  sudo tee /etc/apparmor.d/ecef <<'EOF'
  abi <abi/4.0>,
  include <tunables/global>
  profile ecef /path/to/ecef/build/host/{ecef-host,ecef-helper} flags=(unconfined) {
    userns,
  }
  EOF
  sudo systemctl reload apparmor
  ```
  Alternatively, install `build/host/chrome-sandbox` as `root:root` mode `4755` (not needed when unprivileged user namespaces are enabled). As a last resort in restricted environments, `(setq ecef-allow-no-sandbox t)` disables the sandbox with a loud warning.
- **No hardware GPU / VM / SSH X forwarding:** `ecef` disables software rendering by design and requires a working `/dev/dri/renderD*` hardware GPU node.
- **Emacs not built with modules:** If `M-: module-file-suffix RET` returns `nil`, rebuild or install an Emacs package compiled with `--with-modules`.
- **First launch takes ~1 s longer:** On an empty `~/.cache/fontconfig`, Chromium's bundled `fontconfig` indexes system fonts once; subsequent launches reuse the cache.
- **Version and library check:** Run `make check` or `M-x ecef-version`.
- **Filing a bug report:** Run `M-x ecef-bug-report`. It writes a self-contained report under `~/.local/state/ecef/bug-reports/` (`ecef-bug-report-directory`) with versions, GPU/VA-API/Widevine status, active views, and recent host log lines (stripping URL query strings by default).

---

## How it works

`ecef` keeps Emacs responsive by running Chromium out-of-process (`ecef-host` and sandboxed `ecef-helper` children) and communicating over a Unix socket through a tiny pure-C Emacs dynamic module. Chromium draws directly into a native X11 or Wayland window aligned with your Emacs window, giving hardware video decode, native IME, and 60 Hz frame pacing without copying pixels through Emacs.

To read the full story with diagrams and walkthroughs, start with [docs/how-it-works.md](docs/how-it-works.md) or browse the reference manual in [docs/DESIGN.md](docs/DESIGN.md). Inside Emacs, add the `doc/` directory to `Info-directory-list` (or `INFOPATH`) to read both Info manuals: `C-h i m ecef` for the user manual and `C-h i m ecef-dev` for the developer reference.

---

## License and credits

`ecef` is free software licensed under the GNU General Public License v3 or later (GPLv3+). It builds on the [Chromium Embedded Framework (CEF)](https://bitbucket.org/chromiumembedded/cef) (pinned to CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`) and [Chromium](https://www.chromium.org/). Optional Widevine CDM binaries fetched via `make fetch-widevine` are proprietary software of Google LLC and are never bundled with `ecef`.
