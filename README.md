# ecef — Chromium inside Emacs

`ecef` displays web pages as ordinary Emacs buffers. You switch to them with `C-x b` (`switch-to-buffer`), split them beside your code with `C-x 2` or `C-x 3`, follow links from the keyboard, and control them from Emacs Lisp.

Because Emacs evaluates Lisp on a single thread, `ecef` runs Chromium in a separate process and asks it to draw directly into a native window kept aligned over the Emacs window showing the buffer. Emacs only sends short commands and receives events, so a slow or crashing page does not freeze the editor. If the browser process exits unexpectedly, `ecef` restarts it.

**Requirements at a glance:** Linux `x86_64` with a hardware GPU (no software fallback, so headless VMs and remote X forwarding without a GPU are not supported); `glibc` 2.38 or newer for the prebuilt tarball; **GNU Emacs built from the `master` branch** (`32.0.50`, tested at commit `9bf212f7a51f`) with dynamic modules (`--with-modules`). Linux only (no macOS or Windows).

---

## Emacs & Display Requirements

`ecef` tracks GNU Emacs `master` (`32.0.50`, tested at `9bf212f7a51f` — older Emacs releases are not tested). Before installing, check two things inside Emacs:

1. **Dynamic module support:** Evaluate `M-: module-file-suffix RET`. It must return a non-nil string (such as `".so"`).
2. **Display setup:** Evaluate `M-: window-system RET` and check which case matches yours:
   - **X11 Emacs (`window-system` is `x`)** — works with no-toolkit, Lucid, and GTK X11 builds on native X11 window managers and on Wayland desktops via Xwayland.
   - **EXWM** — works. `ecef` creates standard top-level X11 windows that EXWM manages as buffers.
   - **Native Wayland Emacs (`pwayl` or PGTK, `window-system` is `pgtk` or `pwayl`)** — works when running inside [EWM](docs/glossary.md#emacs-terms) (Emacs Wayland Manager). Standalone PGTK Emacs outside EWM is not supported because Wayland forbids one client from reparenting another client's window.

See [docs/compatibility.md](docs/compatibility.md) for the full platform and Web API table, and [docs/glossary.md](docs/glossary.md) for any unfamiliar terms.

---

## Installation

### Prebuilt release tarball (recommended)

Download the Linux `x86_64` release archive from the project's Releases page. The prebuilt tarball is built against Debian 13 (`glibc` 2.38), which runs on Debian 13+, Ubuntu 24.04+, and current Fedora/Arch releases; older distributions such as Debian 12 or Ubuntu 22.04 have an older `glibc` and must build from source.

```sh
tar -xf ecef-v1.0.0-linux-x86_64.tar.gz
cd ecef-v1.0.0-linux-x86_64
make check
```

`make check` verifies that required system libraries are installed, checks `SHA256SUMS`, and prints the installed engine version. On Debian/Ubuntu it prints an `apt install` command if any library is missing; on other distributions, install the matching X11, NSS, Mesa/DRM, and ALSA/PipeWire packages from your package manager.

Add `lisp/` to your Emacs init file:

```elisp
(add-to-list 'load-path "/path/to/ecef-v1.0.0-linux-x86_64/lisp")
(require 'ecef)
(setq browse-url-browser-function #'ecef-browse-url)
```

Or with `use-package`:

```elisp
(use-package ecef
  :load-path "/path/to/ecef-v1.0.0-linux-x86_64/lisp"
  :commands (ecef ecef-browse-url)
  :custom
  (browse-url-browser-function #'ecef-browse-url))
```

The tarball ships the same `Makefile` as the source repository. Running `make` inside an extracted tarball verifies that the prebuilt binaries match `BUILD-MANIFEST` and prints the `load-path` snippet without compiling.

**Updating and uninstalling:** To update, extract the new tarball and point `load-path` at it (your cookies and logins live in `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-profile`, separate from the install directory). To uninstall, remove the `ecef` directory, remove the lines from your init file, and optionally delete `~/.cache/ecef` and `~/.local/share/ecef`.

<details>
<summary>Building from source (most users do not need this)</summary>

Building from source compiles Chromium/CEF from scratch unless you already have a matching self-built CEF tree on disk.

Requirements: 100+ GB free disk space (`CEF_WORK`, default `~/cef-build`), 32 GB RAM recommended (64 GB for full parallel linking), and roughly 3 hours on a 96-core machine (longer on fewer cores). Stages are stamped so interrupted builds resume cleanly.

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
4. **Type into a web form:** Type `i` (`ecef-insert-mode`) or click an input box on the page. The mode line displays `[INS]`, meaning keystrokes now go to the web page. Type your text, then press `C-g` or `<escape>` to return to normal mode. `M-x` and `C-x` always reach Emacs even while in insert mode.
5. **Copy text without the mouse:** Type `v` (`ecef-caret-mode`) to place a keyboard caret in the page. Move with `h`/`j`/`k`/`l` or `w`/`b`, press `v` to begin selecting, and press `y` (`ecef-caret-yank`) to copy the selection into the Emacs kill ring.
6. **Switch buffers and split windows:** Use `C-x 3` to view code beside the web page, `C-x b` to switch away, and `x` (`ecef-close`) when you are done with the buffer.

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
| `J` / `K` / `x` | `ecef-previous-buffer` / `ecef-next-buffer` / `ecef-close` | Cycle `ecef` buffers / close current buffer |

All normal-mode bindings live in `ecef-page-mode-map`, so you can rebind them with `define-key` or `keymap-set` like any other Emacs mode.

---

## Everyday features

- **Downloads:** Files save to `ecef-download-directory` (default `nil`, which uses your XDG download directory or `~/Downloads`), with progress shown in the mode line. You can bind per-MIME-type handlers via `ecef-download-action-alist`.
- **PDFs:** Inline PDFs open in Chromium's built-in PDF viewer by default (`ecef-pdf-viewer` is `t`), while attachment PDFs download normally. Set `(setq ecef-pdf-viewer nil)` if you prefer downloading all PDFs to view in `DocView` or `pdf-tools`.
- **Media, permissions, and background buffers:** Hardware video decoding is on by default. Camera, microphone, notification, and screen-sharing requests prompt in the minibuffer. Hidden buffers stop painting and freeze after 5 minutes when idle, but buffers playing audio, playing muted video, or running active calls/downloads are never paused or frozen.
- **Input methods (IME):** `fcitx5` and `IBus` work on X11, and native Wayland IME (`zwp_text_input_v3`) works under EWM. Switching buffers while a preedit string is open cancels the preedit cleanly.

---

## Configuration

Browse all options interactively with `M-x customize-group RET ecef RET`. The variables users change most often:

- `ecef-search-url` (default `"https://duckduckgo.com/?q=%s"`): Search URL template used when input to `ecef` or `ecef-open` is not a URL.
- `ecef-search-engines`: Alist of short keyword prefixes (for example `("g" . "https://www.google.com/search?q=%s")` lets you type `g emacs`).
- `ecef-download-directory` (default `nil`): Directory for downloaded files; `nil` uses XDG/~/Downloads.
- `ecef-pdf-viewer` (default `t`): Non-nil displays inline PDFs in Chromium; `nil` downloads all PDFs to Emacs.
- `ecef-hardware-video-decode` (default `'auto`): Uses your GPU to decode video and save CPU; set to `nil` to force software decoding if your driver misbehaves.
- `ecef-autoplay` (default `'allow`): Per-view media autoplay policy (`'allow`, `'muted`, or `'deny`).
- `ecef-unfocus-keys` (default `'("C-g" "<escape>")`) and `ecef-forward-keys` (default `'("M-x" "C-x")`): Keys that exit insert mode or always forward to Emacs.
- `ecef-embed-mode` (default `'auto`): Selects X11 child-window embedding, EXWM, or EWM Wayland automatically.

---

## Frequently asked questions

**Why browse inside Emacs instead of using a standalone browser?**
If you already live in Emacs, keeping documentation, code review, and web apps as ordinary buffers lets you split them next to source files, switch with `C-x b` and your usual completion framework, copy text to the kill ring with keyboard caret mode, and automate pages from Emacs Lisp without leaving your window layout.

**How does `ecef` differ from a normal browser?**
There is no URL bar, tab strip, bookmark manager, global history UI, browser extension store, password manager, or Google Account sync. Those features either belong in Emacs or are intentionally omitted so the engine stays small and predictable.

**Where are my cookies and logins stored?**
Persistent browser state (cookies, logins, local storage, cache) is stored in `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-profile` (override with the `ECEF_PROFILE_DIR` environment variable). Your logins survive Emacs restarts and `ecef` upgrades.

**Is `ecef` as safe as Google Chrome?**
Yes. `ecef` runs Chromium's Linux OS sandbox (`Seccomp` syscall filtering plus isolated user and PID namespaces) and strict site isolation (separate renderer processes per web origin) by default. If your system blocks the sandbox, `ecef` refuses to start unless you explicitly opt out.

**What does `ecef` cost in memory and CPU?**
Memory is comparable to — and at five tabs slightly lower than — Google Chrome (roughly 350–480 MiB total proportional memory across 1–5 tabs, and ~14 MiB per extra tab). Five idle tabs use under 0.2% CPU, and Emacs's own main loop stalls less than 0.05 ms. See [docs/performance.md](docs/performance.md) for full measurements.

**Why `ecef` instead of EWW, `xwidget-webkit`, or EAF?**
EWW is great for plain text and static HTML, but cannot run modern JavaScript applications. `xwidget-webkit` runs WebKit inside the Emacs GTK process (which ties Emacs to GTK and WebKit's Linux compatibility). EAF depends on Python and Qt/PyQt. `ecef` uses a tiny pure-C dynamic module and an out-of-process Chromium engine with zero Qt or Python runtime dependency.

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
  Alternatively, install `chrome-sandbox` as `root:root` mode `4755`. As a last resort in restricted environments, `(setq ecef-allow-no-sandbox t)` disables the sandbox with a loud warning.
- **No hardware GPU / VM / SSH X forwarding:** `ecef` disables software rendering by design and requires a working `/dev/dri/renderD*` hardware GPU node.
- **Emacs not built with modules:** If `M-: module-file-suffix RET` returns `nil`, rebuild or install an Emacs package compiled with `--with-modules`.
- **First launch takes ~1 s longer:** On an empty `~/.cache/fontconfig`, Chromium's bundled `fontconfig` indexes system fonts once; subsequent launches reuse the cache.
- **Version and library check:** Run `make check` or `M-x ecef-version`.
- **Filing a bug report:** Run `M-x ecef-bug-report`. It writes a self-contained report under `~/ecef-bug-reports/` with versions, GPU/VA-API/Widevine status, active views, and recent host log lines (stripping URL query strings by default).

---

## How it works

`ecef` keeps Emacs responsive by running Chromium out-of-process (`ecef-host` and sandboxed `ecef-helper` children) and communicating over a Unix socket through a tiny pure-C Emacs dynamic module. Chromium draws directly into a native X11 or Wayland window aligned with your Emacs window, giving hardware video decode, native IME, and 60 Hz frame pacing without copying pixels through Emacs.

To read the full story with diagrams and walkthroughs, start with [docs/how-it-works.md](docs/how-it-works.md) or browse the reference manual in [docs/DESIGN.md](docs/DESIGN.md). Inside Emacs, both Info manuals are available: `C-h i m ecef` (or `M-x info-display-manual RET ecef RET`) for the user manual, and `C-h i m ecef-dev` for the internals and developer reference.

---

## License and credits

`ecef` is free software licensed under the GNU General Public License v3 or later (GPLv3+). It builds on the [Chromium Embedded Framework (CEF)](https://bitbucket.org/chromiumembedded/cef) (pinned to CEF `158.0.7+g8900448+chromium-158.0.8127.108` / Chromium `158.0.8127.108`) and [Chromium](https://www.chromium.org/). Optional Widevine CDM binaries fetched via `make fetch-widevine` are proprietary software of Google LLC and are never bundled with `ecef`.
