;;; ecef.el --- CEF (Chromium) browser embedded in Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ecef contributors
;; Version: 1.6.0
;; Package-Requires: ((emacs "32.0.50"))
;; Keywords: hypermedia, web
;; URL: https://github.com/BooAA/ecef

;; This file is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation; either version 3, or (at your
;; option) any later version.
;;
;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; For a full copy of the GNU General Public License
;; see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; ecef embeds CEF (Chromium) web views in Emacs frames via the `ecef-module'
;; dynamic module and the `ecef-host' helper process.  All module calls
;; are non-blocking; events arrive over an Emacs pipe process as
;; NUL-delimited 4-field records.
;;
;; Usage:
;;   (add-to-list 'load-path "/path/to/ecef/lisp")
;;   (require 'ecef)
;;   M-x ecef RET https://example.com RET

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'url-parse)
(require 'url-util)

(declare-function ecef-module-start "ecef-module" (host-path &optional args pipe-process))
(declare-function ecef-module-send "ecef-module" (view-id type json-string &optional serial flags))
(declare-function ecef-module-stop "ecef-module" (&optional wait))
(declare-function ecef-module-set-pipe "ecef-module" (pipe-process))
(declare-function ecef-module-pipe-fd "ecef-module" ())
(declare-function ecef-module-configure "ecef-module" (plist))
(declare-function ecef-module-stats "ecef-module" ())
(declare-function ecef-module-x-keymap "ecef-module" (&optional display))
(autoload 'ecef-hints "ecef-hints"
          "Show link hints in VIEW-ID; typing a label activates its element." t)
(autoload 'ecef-hints-new-buffer "ecef-hints"
          "Show link hints in VIEW-ID; typing a label opens it in a new buffer." t)
(autoload 'ecef-hints-copy-link "ecef-hints"
          "Show link hints in VIEW-ID; typing a label copies its URL." t)
(autoload 'ecef-hints-hover "ecef-hints"
          "Show link hints in VIEW-ID; typing a label hovers its element." t)
(declare-function ecef-hints-cancel-for-buffer "ecef-hints" (buffer))
(autoload 'ecef-play-video "ecef-player"
          "Play the local video or audio FILE in a new `ecef' buffer." t)
(autoload 'ecef-dired-play-video "ecef-player"
          "Play the file at point in Dired with `ecef-play-video'." t)
(autoload 'ecef-caret-mode "ecef-caret"
          "Enter qutebrowser-style caret and visual mode in VIEW-ID." t)
(declare-function ecef-caret-cancel-for-buffer "ecef-caret" (buffer))
(autoload 'ecef-bug-report "ecef-report"
          "Write a self-contained `ecef' bug report and return its archive path." t)
(autoload 'ecef-video-selftest "ecef-selftest"
          "Run an interactive video pixel-correctness self-test in `ecef'." t)

;; Optional EXWM / EWM integration declarations
(declare-function exwm--id->buffer "ext:exwm-core" (id))
(declare-function exwm-input-release-keyboard "ext:exwm-input" (&optional id))
(declare-function exwm-input-grab-keyboard "ext:exwm-input" (&optional id))
(declare-function exwm-layout--fullscreen-p "ext:exwm-layout" ())
(declare-function exwm-layout-set-fullscreen "ext:exwm-layout" (&optional id))
(declare-function exwm-layout-unset-fullscreen "ext:exwm-layout" (&optional id))
(declare-function exwm-input--update-focus-defer "ext:exwm-input" ())
(declare-function exwm-input--update-focus "ext:exwm-input" (window))
(declare-function exwm-input--set-active-window "ext:exwm-input" (id))
(declare-function exwm-workspace-rename-buffer "ext:exwm-workspace" (newname))
(declare-function xcb:aux:sync "ext:xcb" (obj))
(declare-function xcb:-+request-unchecked "ext:xcb" (obj request))
(declare-function xcb:-+reply "ext:xcb" (obj sequence &optional multiple))
(declare-function xcb:flush "ext:xcb" (obj))
(declare-function make-instance "eieio" (class &rest slots))
(declare-function slot-value "eieio" (object slot))
(declare-function x-window-property "xfns.c" (prop &optional frame type source delete-p vector-ret-p))
(defvar exwm--connection)
(defvar exwm--id)
(defvar exwm--id-buffer-alist)
(defvar exwm--input-mode)
(defvar exwm-class-name)
(defvar exwm-input--skip-buffer-list-update)
(defvar exwm-input--update-focus-timer)
(defvar exwm-input--update-focus-window)
(defvar exwm-input-input-mode-change-hook)
(defvar exwm-input-prefix-keys)
(defvar exwm-layout-fullscreen-release-keyboard)
(defvar exwm-manage-finish-hook)
(defvar exwm-workspace-switch-hook)

(declare-function ewm--intercept-spec "ext:ewm-input" (event &rest props))
(declare-function ewm--send-intercept-keys "ext:ewm-input" ())
(declare-function ewm-intercept-keys-module "ext:ewm-core" (keys))
(declare-function ewm-keyboard-capture-begin-module "ext:ewm-core" (reason))
(declare-function ewm-keyboard-capture-end-module "ext:ewm-core" (token))
(declare-function ewm-input--set-keyboard-capture "ext:ewm-input" (enabled))
(declare-function ewm-input--sync-keyboard-capture "ext:ewm-input" ())
(declare-function ewm-layout--on-post-command "ext:ewm-layout" ())
(declare-function ewm-set-fullscreen-module "ext:ewm-core" (entry-id on))
(defvar ewm-mode)
(defvar ewm--module-mode)
(defvar ewm-surface-id)
(defvar ewm-surface-app)
(defvar ewm-surface-title)
(defvar ewm-surface-mode-hook)
(defvar ewm-place-surface-functions)
(defvar ewm-update-app-hook)
(defvar ewm-update-title-hook)
(defvar eww-download-directory)
(defvar eww-search-prefix)
(declare-function dbus-get-name-owner "dbus" (bus service))
(declare-function notifications-notify "notifications" (&rest params))
(declare-function browse-url-interactive-arg "browse-url" (prompt))
(declare-function ecef--handle-media-list "ecef-media" (serial data))
(declare-function ecef--media-start-ffmpeg-merge "ecef-media" (entry data))
(declare-function ecef--media-remove-temp-dir "ecef-media" (temp-dir))
(declare-function ecef--media-remove-staged-file "ecef-media" (path))
(declare-function ecef--media-handle-host-down "ecef-media" (err))
(declare-function ecef--downloads-refresh "ecef-media" ())
(declare-function browse-url-xdg-open "browse-url" (url &optional ignored))
(defvar ecef-remote-debugging-port)
(defvar ecef-persist-session-cookies)
(declare-function mailcap-extension-to-mime "mailcap" (extn))
(declare-function ecef-native-ensure "ecef-native" (continuation))

;;;; Constants (matching protocol/ecef_proto.h)

(defconst ecef-version "1.7.0"
  "Version string of `ecef'.")

(when (< emacs-major-version 32)
  (display-warning
   'ecef
   (format "ecef targets GNU Emacs master (32.0.50); running on Emacs %s is untested"
           emacs-version)
   :warning))

(defconst ecef--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory containing `ecef.el' and its companion files.")

(defvar Info-additional-directory-list)
(with-eval-after-load 'info
  (let ((doc-dir (expand-file-name "../doc" ecef--dir)))
    (when (file-directory-p doc-dir)
      (add-to-list 'Info-additional-directory-list doc-dir))))

(defconst ecef-wayland-app-id "org.gnu.emacs.ecef"
  "Wayland xdg_toplevel app_id exposed by `ecef-host'.")

(defconst ecef--protocol-version 1
  "Wire protocol version this Lisp speaks (`ECEF_PROTO_VERSION').
WHY checked: a Lisp package from a newer commit can meet an older
native bundle (package installs fetch the bundle pinned for the
release); refuse to drive a host that speaks another protocol.")

(defconst ecef--flag-none          0)
(defconst ecef--flag-high-priority 1)
(defconst ecef--flag-essential     2)
(defconst ecef--flag-coalescable   4)

;; Control messages (1..99)
(defconst ecef--msg-hello-reply     2)

;; Module -> Host commands (100..499)
(defconst ecef--cmd-create-view     100)
(defconst ecef--cmd-destroy-view    101)
(defconst ecef--cmd-reparent        102)
(defconst ecef--cmd-resize          103)
(defconst ecef--cmd-set-visible     104)
(defconst ecef--cmd-set-focus       105)
(defconst ecef--cmd-load-url        110)
(defconst ecef--cmd-navigate        111)
(defconst ecef--cmd-set-zoom        112)
(defconst ecef--cmd-find-text       113)
(defconst ecef--cmd-exec-js         120)
(defconst ecef--cmd-user-script     121)
(defconst ecef--cmd-set-keys        130)
(defconst ecef--cmd-ui-reply        131)
(defconst ecef--cmd-download-action 132)
(defconst ecef--cmd-clipboard       133)
(defconst ecef--cmd-pointer-move    134)
(defconst ecef--cmd-set-user-agent  135)
(defconst ecef--cmd-click           136)
(defconst ecef--cmd-clear-permissions 137)
(defconst ecef--cmd-set-audio-muted 138)
(defconst ecef--cmd-set-settings      139)
(defconst ecef--cmd-diag              140)
(defconst ecef--cmd-wheel             141)
(defconst ecef--cmd-print-to-pdf      142)
(defconst ecef--cmd-devtools          143)
(defconst ecef--cmd-media-list        144)
(defconst ecef--cmd-media-download    145)

;; Host -> Module events (500..899)
(defconst ecef--evt-title           500)
(defconst ecef--evt-url             501)
(defconst ecef--evt-load-progress   502)
(defconst ecef--evt-load-state      503)
(defconst ecef--evt-link-hovered    504)
(defconst ecef--evt-find-result     505)
(defconst ecef--evt-xwindow         506)
(defconst ecef--evt-focus-changed   507)
(defconst ecef--evt-key             508)
(defconst ecef--evt-js-result       509)
(defconst ecef--evt-script-msg      510) ;; Reserved for wire parity with PROTOCOL.md.
(defconst ecef--evt-ui-request      511)
(defconst ecef--evt-new-view        512)
(defconst ecef--evt-download        513)
(defconst ecef--evt-fullscreen      514)
(defconst ecef--evt-render-crash    515)
(defconst ecef--evt-gpu-failed      516)
(defconst ecef--evt-notification    517)
(defconst ecef--evt-audio-state     518)
(defconst ecef--evt-close-requested 519)
(defconst ecef--evt-diag            520)
(defconst ecef--evt-print-result    521)
(defconst ecef--evt-console           522)
(defconst ecef--evt-media-list        523)

;; Module-synthesized lifecycle events (900..999)
(defconst ecef--evt-host-ready      900)
(defconst ecef--evt-host-died       901)
(defconst ecef--evt-host-restarted  902)
(defconst ecef--evt-host-failed     903)
(defconst ecef--evt-host-stopped    904)

(defconst ecef--internal-world 1
  "Isolated JS world ID used for ecef internal scripts and commands.")

;;;; Customization

(defgroup ecef nil
  "CEF (Chromium) browser embedded in Emacs."
  :group 'applications)

(defvar ecef--installed-libexec-rel nil
  "Relative path from `ecef--dir' to installed libexec root, if installed.")

(defvar ecef--installed-libexec-dir nil
  "Absolute path to installed libexec root, if installed.")

(load (expand-file-name "ecef-install-config" ecef--dir) t t)

(defun ecef--find-binary (candidates)
  "Return the first existing file in CANDIDATES, or the first candidate."
  (let ((cands (delq nil candidates)))
    (or (seq-find #'file-exists-p cands) (car cands))))

(defcustom ecef-module-file
  (ecef--find-binary
   (list (when ecef--installed-libexec-rel
           (expand-file-name
            (concat ecef--installed-libexec-rel "/build/module/ecef-module.so")
            ecef--dir))
         (when ecef--installed-libexec-dir
           (expand-file-name "build/module/ecef-module.so"
                             ecef--installed-libexec-dir))
         (expand-file-name "../build/module/ecef-module.so" ecef--dir)
         (expand-file-name "../module/build/ecef-module.so" ecef--dir)
         ;; ELPA package: native bundle unpacked next to the Lisp files.
         (expand-file-name "build/module/ecef-module.so" ecef--dir)))
  "Path to the compiled `ecef-module.so' dynamic module."
  :type 'file
  :group 'ecef)

(defcustom ecef-host-program
  (ecef--find-binary
   (list (when ecef--installed-libexec-rel
           (expand-file-name
            (concat ecef--installed-libexec-rel "/build/host/ecef-host")
            ecef--dir))
         (when ecef--installed-libexec-dir
           (expand-file-name "build/host/ecef-host"
                             ecef--installed-libexec-dir))
         (expand-file-name "../build/host/ecef-host" ecef--dir)
         (expand-file-name "../host/build/ecef-host" ecef--dir)
         ;; ELPA package: native bundle unpacked next to the Lisp files.
         (expand-file-name "build/host/ecef-host" ecef--dir)))
  "Path to the `ecef-host' browser host executable."
  :type 'file
  :group 'ecef)

(defcustom ecef-host-args nil
  "Extra command-line arguments passed to `ecef-host'."
  :type '(repeat string)
  :group 'ecef)

(defcustom ecef-host-extra-env nil
  "Extra environment variables passed when starting `ecef-host'.
Each element is a \"KEY=VALUE\" string (for example
\"XMODIFIERS=@im=fcitx\" or \"GTK_IM_MODULE=fcitx\").  Entries are
merged without modifying Emacs's own `process-environment', letting X11
Emacs isolate IM variables from libX11.  Takes effect when `ecef-host'
\(re)starts, e.g. after \\[ecef-stop]."
  :type '(repeat string)
  :group 'ecef)

(defcustom ecef-enable-geolocation nil
  "When non-nil, allow web pages to prompt for geolocation permission.
When nil (the default), geolocation permission requests are denied
automatically without prompting.  Takes effect when `ecef-host'
\(re)starts, e.g. after \\[ecef-stop]."
  :type 'boolean
  :group 'ecef)

(defcustom ecef-hardware-video-decode 'auto
  "Whether `ecef-host' uses VA-API hardware video decoding.
`auto' (the default) and t enable it (Chromium's
AcceleratedVideoDecodeLinuxGL); Chromium itself still decides per
driver and codec and falls back to software decoding where hardware
decoding is unavailable (e.g. it always skips NVIDIA's proprietary
driver).  CEF creates the decoder's output surfaces
LINEAR so that they display correctly on every GPU under X11.  nil
always decodes in software.  Takes effect when `ecef-host' (re)starts,
e.g. after \\[ecef-stop]."
  :type '(choice (const :tag "Hardware decoding where Chromium supports it" auto)
                 (const :tag "Hardware decoding" t)
                 (const :tag "Software decoding" nil))
  :group 'ecef)

(defcustom ecef-pdf-viewer t
  "Whether `ecef-host' renders inline PDFs with Chromium's built-in PDF viewer.
When non-nil (the default, matching Chrome), `application/pdf' responses
without `Content-Disposition: attachment' render inline via Chromium's
PDFium viewer (whose extension renderer loads lazily on demand and is
reclaimed when all PDF buffers close), while `attachment' PDFs still
download normally.  When nil, all PDFs download instead so Emacs (e.g.
DocView or `pdf-tools' via `ecef-download-action-alist') can handle them.
Takes effect when `ecef-host' (re)starts, e.g. after \\[ecef-stop]."
  :type '(choice (const :tag "Built-in Chromium PDF viewer (inline)" t)
                 (const :tag "Download PDFs externally (DocView / pdf-tools)" nil))
  :group 'ecef)

(defcustom ecef-print-background t
  "Non-nil to include CSS background colors and images when printing to PDF."
  :type 'boolean
  :group 'ecef)

(defcustom ecef-host-log-file
  (expand-file-name "ecef/host.log"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "File receiving `ecef-host' diagnostics (its stderr), or nil for none.
The host keeps it below 1 MB (one rotated copy, FILE.1);
`ecef-bug-report' includes its last lines."
  :type '(choice (file :tag "Log file") (const :tag "No log" nil))
  :group 'ecef)

(defcustom ecef-allow-no-sandbox nil
  "When non-nil, allow `ecef-host' to start without the Chromium sandbox.
WARNING: disabling the sandbox removes OS-level isolation for web renderers
and is strongly discouraged.  Leave nil unless running on a kernel where
unprivileged user namespaces are blocked and no SUID chrome-sandbox helper
is installed."
  :type 'boolean
  :group 'ecef)

(defcustom ecef-widevine-cdm-path 'auto
  "Path to the Widevine CDM directory for EME/DRM playback (L3 on Linux).
When `auto' (the default), `ecef' respects the `ECEF_WIDEVINE_CDM_PATH'
environment variable if set, and otherwise searches in order:
1. Per-user `${XDG_DATA_HOME:-~/.local/share}/ecef/WidevineCdm'
   (installed by `make fetch-widevine').
2. Bundle-local `WidevineCdm/' directory (next to `ecef-host' or at the
   package root).
3. `/opt/google/chrome/WidevineCdm'.
When a directory path string, pass that directory to `ecef-host' via
`--widevine-cdm-path'.  When nil, disable Widevine CDM registration.
Takes effect when `ecef-host' (re)starts, e.g. after \\[ecef-stop]."
  :type '(choice (const :tag "Auto-detect (user XDG, bundle-local, then Chrome)" auto)
                 (directory :tag "WidevineCdm directory")
                 (const :tag "Disable Widevine" nil))
  :group 'ecef)

(defun ecef--user-widevine-cdm-dir ()
  "Return the per-user XDG WidevineCdm install directory."
  (let* ((xdg (getenv "XDG_DATA_HOME"))
         (base (if (and xdg (not (string-empty-p xdg)))
                   xdg
                 (expand-file-name "~/.local/share"))))
    (expand-file-name "ecef/WidevineCdm" base)))

(defun ecef--valid-widevine-cdm-dir-p (dir)
  "Return non-nil if DIR has a Linux Widevine CDM manifest and library."
  (and (stringp dir)
       (file-directory-p dir)
       (file-regular-p (expand-file-name "manifest.json" dir))
       (or (file-regular-p
            (expand-file-name "_platform_specific/linux_x64/libwidevinecdm.so" dir))
           (file-regular-p
            (expand-file-name "_platform_specific/linux_arm64/libwidevinecdm.so" dir)))))

(defun ecef--resolve-widevine-cdm-path ()
  "Resolve `ecef-widevine-cdm-path' to a directory path, \"none\", or nil."
  (cond
   ((null ecef-widevine-cdm-path) "none")
   ((stringp ecef-widevine-cdm-path)
    (expand-file-name ecef-widevine-cdm-path))
   ((eq ecef-widevine-cdm-path 'auto)
    (let ((env (getenv "ECEF_WIDEVINE_CDM_PATH")))
      (if (and env (not (string-empty-p env)) (not (equal env "auto")))
          nil
        (let* ((host-dir (and (stringp ecef-host-program)
                              (file-name-directory (expand-file-name ecef-host-program))))
               (candidates
                (delq nil
                      (list (ecef--user-widevine-cdm-dir)
                            (and host-dir (expand-file-name "WidevineCdm" host-dir))
                            (and ecef--dir (expand-file-name "../WidevineCdm" ecef--dir))
                            "/opt/google/chrome/WidevineCdm"))))
          (seq-find #'ecef--valid-widevine-cdm-dir-p candidates)))))
   (t nil)))

(defun ecef--split-env-entry (entry)
  "Split \"KEY=VALUE\" ENTRY into (KEY . VALUE), or nil if invalid."
  (when (stringp entry)
    (let ((eq-pos (string-search "=" entry)))
      (when (and eq-pos (> eq-pos 0)
                 (not (string-search "\0" entry)))
        (cons (substring entry 0 eq-pos)
              (substring entry (1+ eq-pos)))))))

(defun ecef--host-start-args ()
  "Return the argument list for starting `ecef-host'."
  (when ecef-allow-no-sandbox
    (display-warning 'ecef
                     "Starting ecef-host WITHOUT Chromium sandbox (`ecef-allow-no-sandbox' is non-nil)"
                     :warning))
  (let ((wv (ecef--resolve-widevine-cdm-path)))
    (append (and (ecef--ewm-p) (not (member "--wayland" ecef-host-args))
                 (list "--wayland"))
            (and ecef-hardware-video-decode
                 (list "--hw-video-decode"))
            (and (not ecef-pdf-viewer)
                 (list "--no-pdf-viewer"))
            (and ecef-enable-geolocation
                 (list "--enable-geolocation"))
            (and ecef-persist-session-cookies
                 (list "--persist-session-cookies"))
            (and (integerp ecef-remote-debugging-port)
                 (> ecef-remote-debugging-port 0)
                 (<= ecef-remote-debugging-port 65535)
                 (list (format "--remote-debugging-port=%d" ecef-remote-debugging-port)))
            (and ecef-allow-no-sandbox
                 (list "--allow-no-sandbox"))
            (and wv
                 (list (concat "--widevine-cdm-path=" wv)))
            (and ecef-host-log-file
                 (list (concat "--log-file="
                               (expand-file-name ecef-host-log-file))))
            ;; WHY: `ecef-module-start' spawns `ecef-host' using C `environ',
            ;; so also pass extra env entries via `--env=' for `ecef-host'
            ;; to apply before reading IM/session vars.
            (delq nil
                  (mapcar (lambda (entry)
                            (when (ecef--split-env-entry entry)
                              (concat "--env=" entry)))
                          ecef-host-extra-env))
            ecef-host-args)))

(defcustom ecef-embed-mode 'auto
  "How `ecef' embeds browser views in Emacs.
`auto' uses Wayland top-level surfaces under EWM, X11 top-level
windows under EXWM, and reparented child windows otherwise."
  :type '(choice (const :tag "Auto-detect" auto)
                 (const :tag "Reparent into Emacs frame" reparent)
                 (const :tag "Top-level WM-managed window" toplevel)
                 (const :tag "EWM Wayland surface" ewm))
  :group 'ecef)

(defcustom ecef-search-url "https://duckduckgo.com/?q=%s"
  "Search URL template containing \"%s\" for the encoded query.
When nil, fall back to `eww-search-prefix' (or DuckDuckGo if unset)."
  :type '(choice (const :tag "Use `eww-search-prefix'" nil) string)
  :group 'ecef)

(defcustom ecef-search-engines
  '(("g" . "https://www.google.com/search?q=%s")
    ("ddg" . "https://duckduckgo.com/?q=%s")
    ("w" . "https://en.wikipedia.org/w/index.php?search=%s")
    ("gh" . "https://github.com/search?q=%s"))
  "Alist mapping search-engine keywords to URL format strings.
Each entry is (KEYWORD . URL-FORMAT) where URL-FORMAT contains
\"%s\" for the URL-encoded query.  Typing \"KEYWORD QUERY\" in
`ecef', `ecef-open', or `ecef-open-new-buffer' expands to that
search engine."
  :type '(alist :key-type string :value-type string)
  :group 'ecef)

(defcustom ecef-browse-url-force-new nil
  "When non-nil, `ecef-browse-url' always opens a new buffer by default.
This reverses the meaning of its NEW-SESSION argument."
  :type 'boolean
  :group 'ecef)

(defcustom ecef-download-directory nil
  "Directory where downloads are saved by default.
When nil, fall back to `eww-download-directory' or \"~/Downloads/\"."
  :type '(choice (const :tag "Default" nil) directory function)
  :group 'ecef)

(defcustom ecef-download-action-alist nil
  "Alist mapping filename or URL regexps to download action functions.
Each entry is (REGEXP . FUNCTION).  When a download is requested,
the first entry whose REGEXP matches the suggested filename or
the download URL is selected; when no entry matches,
`ecef-download-default' is used.

FUNCTION is called with four arguments (URL FILENAME VIEW-ID DL-ID).
Built-in helpers are `ecef-download-default', `ecef-download-save',
and `ecef-download-open'."
  :type '(alist :key-type regexp :value-type function)
  :group 'ecef)

(defcustom ecef-scroll-step 60
  "Number of CSS pixels scrolled by `ecef-scroll-down' and `ecef-scroll-up'."
  :type 'integer
  :group 'ecef)

(defcustom ecef-zoom-step 0.1
  "Zoom factor increment used by `ecef-zoom-in' and `ecef-zoom-out'."
  :type 'number
  :group 'ecef)

(defcustom ecef-unfocus-keys '("C-g" "<escape>")
  "Keys in `kbd' syntax that leave insert mode and return focus to Emacs.
Plain `<escape>' is forwarded to the page when fullscreen or when the
page has an open modal dialog, menu, combobox, or popover; `C-g'
always returns focus immediately."
  :type '(repeat string)
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'ecef--send-keys)
           (ecef--send-keys)))
  :group 'ecef)

(defcustom ecef-forward-keys '("M-x" "C-x")
  "Keys in `kbd' syntax that leave insert mode and are replayed in Emacs."
  :type '(repeat string)
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'ecef--send-keys)
           (ecef--send-keys)))
  :group 'ecef)

(defcustom ecef-insert-mode-lighter "[INS]"
  "Mode-line indicator shown while insert mode is active.
Set to nil or an empty string to hide the indicator."
  :type '(choice (const :tag "None" nil) string)
  :group 'ecef)

(defcustom ecef-desktop-notifications t
  "Non-nil to forward web notifications to `notifications-notify' via D-Bus.
Web notifications are always shown in the echo area."
  :type 'boolean
  :group 'ecef)

(defcustom ecef-user-agent nil
  "Default User-Agent override for `ecef', or nil for Chromium's default."
  :type '(choice (const :tag "Default" nil) string)
  :group 'ecef)

(defcustom ecef-user-agent-alist nil
  "Alist mapping URL regexps to per-site User-Agent strings."
  :type '(alist :key-type regexp :value-type string)
  :group 'ecef)

(defcustom ecef-autoplay 'allow
  "Autoplay policy for new `ecef' views.
`allow' lets media play without a user gesture; `muted' allows
autoplay while muting new views initially; `deny' requires a user
gesture before media playback."
  :type '(choice (const :tag "Allow autoplay" allow)
                 (const :tag "Allow muted autoplay" muted)
                 (const :tag "Require user gesture" deny))
  :group 'ecef)

(defcustom ecef-permission-file
  (locate-user-emacs-file "ecef-permissions.eld")
  "File where remembered site permissions are persisted, or nil.
When non-nil, `ecef' lazily loads saved permissions on startup and
atomically writes updates with mode 0600.  Set to nil to keep site
permissions in memory for the current session only."
  :type '(choice (file :tag "Permissions file")
                 (const :tag "Disable disk persistence" nil))
  :group 'ecef)

(defcustom ecef-scale-factor nil
  "HiDPI scale factor sent to `ecef-host', or nil to detect from the frame."
  :type '(choice (const :tag "Detect from frame" nil) number)
  :group 'ecef)

(defcustom ecef-popup-menus t
  "Whether `<select>' lists and context menus use pop-up menus.
When t, use `x-popup-menu' on toolkit X11 Emacs; on no-toolkit X11
Emacs (oldXMenu), PGTK, or EWM, use the minibuffer.  Set to `always'
to also opt in to pop-up menus on no-toolkit X11 Emacs and on native
Wayland (`pwayl') Emacs under EWM.  PGTK always uses the minibuffer
because `x-popup-menu' from a timer has no GTK trigger event on Wayland."
  :type '(choice (const :tag "Toolkit X11 only" t)
                 (const :tag "Also on no-toolkit X11 and EWM with pwayl" always)
                 (const :tag "Always use the minibuffer" nil))
  :group 'ecef)

(defcustom ecef-popup-display-action
  '((display-buffer-pop-up-window display-buffer-use-some-window)
    (inhibit-same-window . t))
  "Display action passed to `display-buffer' for popup dialog views.
Used for `ECEF_EVT_NEW_VIEW' events with disposition \"new_dialog\" or
empty/`about:blank' popup dialogs (such as Document Picture-in-Picture).
When nil, `display-buffer' uses `display-buffer-alist' and defaults."
  :type '(choice (const :tag "Default (`display-buffer-alist')" nil)
                 sexp)
  :group 'ecef)

(defcustom ecef-remote-debugging-port nil
  "TCP port for Chromium DevTools remote debugging, or nil to disable.
When set to an integer in 1..65535, `ecef-host' starts Chromium with
`--remote-debugging-port=PORT' listening on localhost.  Takes effect on
the next `ecef-host' start (for example after \\[ecef-stop])."
  :type '(choice (const :tag "Disabled" nil)
                 (integer :tag "Port"))
  :group 'ecef)

(defcustom ecef-console-log nil
  "Non-nil to forward page console messages to `*ecef-console*'.
Customizing this variable updates all live `ecef' views."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'ecef--sync-console-log)
           (ecef--sync-console-log)))
  :group 'ecef)

(defcustom ecef-console-max-lines 5000
  "Maximum number of lines retained in `*ecef-console*'."
  :type 'natnum
  :group 'ecef)

(defcustom ecef-persist-session-cookies nil
  "Non-nil to persist session cookies across `ecef-host' restarts.
When nil (the default), only cookies with an explicit `Expires' or
`Max-Age' are persisted to disk, matching Chrome.  Takes effect on the
next `ecef-host' start (for example after \\[ecef-stop])."
  :type 'boolean
  :group 'ecef)

;;;; Internal State

(defvar ecef--pipe-process nil
  "Pipe process receiving events from `ecef-module'.")

(defvar ecef--pipe-buf ""
  "Incomplete trailing bytes buffered by `ecef--filter'.")

(defvar ecef--saved-read-process-output-max nil
  "Previous value of `read-process-output-max' saved by `ecef--ensure'.")

(defvar ecef--host-ready nil
  "Non-nil once `HOST_READY' or `HOST_RESTARTED' has been received.")

(defvar ecef--site-user-agents (make-hash-table :test 'equal)
  "Map of lowercased host to active per-site User-Agent string.")

(defvar ecef--hello-info nil
  "Plist from the most recent `HELLO_REPLY' or `HOST_READY' event.")

(defvar ecef--gpu-unavailable-reason nil
  "Non-nil when GPU acceleration is unavailable, caching the refusal reason.")

(defvar ecef--gpu-failed-reason nil
  "Last runtime GPU failure reason seen from `GPU_FAILED'.")

(defvar ecef-new-hook nil
  "Hook run in a new `ecef' buffer once its view has been created.")

(defvar ecef-load-finished-hook nil
  "Hook run in an `ecef' buffer when its page has finished loading.")

(defvar ecef-title-changed-functions nil
  "Abnormal hook run in an `ecef' buffer when the page title changes.
Each function is called with the new title string.")

(defvar ecef-uri-changed-functions nil
  "Abnormal hook run in an `ecef' buffer when the page URL changes.
Each function is called with the new URL string.")

(defvar ecef-progress-changed-functions nil
  "Abnormal hook run in an `ecef' buffer when load progress changes.
Each function is called with the progress integer (0 to 100).")

(defvar ecef--buffers nil
  "Live `ecef' buffers, most recently created first.")

(defvar ecef--views (make-hash-table :test 'eql)
  "Map from integer view ID to live `ecef' buffer.")

(defvar ecef--next-id 1
  "Next Lisp-allocated view ID (1..0x7FFFFFFF).")

(defvar ecef--next-serial 1
  "Next serial number for request/reply IPC commands.")

(defvar ecef--pending-evac-serials nil
  "List of reparent acknowledgement serials awaited during frame evacuation.")

(defvar ecef--pending-destroy-evacs nil
  "Alist of (FRAME . SERIAL) for killed views awaiting X11 park acks.")

(defvar ecef--js-callbacks (make-hash-table :test 'eql)
  "Map from `EXEC_JS' serial to (BUFFER . CALLBACK).")

(defvar ecef--print-callbacks (make-hash-table :test 'eql)
  "Map from `PRINT_TO_PDF' serial to (BUFFER . CALLBACK).")

(defvar ecef-print-finished-hook nil
  "Hook run after `PrintToPDF' completes with arguments (PATH OK).")

(defvar ecef--focused-buffer nil
  "The `ecef' buffer currently holding insert-mode focus, or nil.")

(defvar ecef--place-timer nil
  "Pending zero-delay timer for `ecef--place-all', or nil.")

(defvar ecef--ui-queue nil
  "FIFO queue of pending `UI_REQUEST' or download prompts.")

(defvar ecef--ui-asking nil
  "Non-nil while a `UI_REQUEST' minibuffer prompt is active.")

(defvar ecef--ui-drain-timer nil
  "Pending timer for `ecef--ui-drain', or nil.")

(defvar ecef--ui-refocus nil
  "Buffer whose insert-mode focus should be restored once `ecef--ui-queue' drains.")

(defvar ecef-permission-memory nil
  "Alist mapping (ORIGIN . PERMISSION) to `allow' or `deny'.")

(defvar ecef--permissions-loaded nil
  "Non-nil once `ecef-permission-memory' has been loaded from disk.")

(defvar ecef-url-history nil
  "Minibuffer history for `ecef' URL prompts.")

(defvar ecef-search-history nil
  "Minibuffer history for `ecef-isearch'.")

(defvar ecef-search-last-query nil
  "Last non-empty query searched by `ecef-isearch'.")

(defvar ecef--isearch-id nil
  "View ID currently being searched by `ecef-isearch', or nil.")

(defvar ecef--isearch-buffer nil
  "Buffer currently being searched by `ecef-isearch', or nil.")

(defvar ecef--isearch-query nil
  "Current minibuffer query string in `ecef-isearch'.")

(defvar ecef--isearch-overlay nil
  "Minibuffer overlay displaying match counts during `ecef-isearch'.")

(defvar ecef--downloads nil
  "Alist of (ID . PLIST) for downloads tracked by `ecef'.")

(defvar ecef--downloads-gen 0
  "Monotonic counter incremented whenever `ecef--downloads' mutates.")

(defconst ecef--downloads-max-completed 64
  "Maximum number of terminal entries retained in `ecef--downloads'.")

(defvar ecef--event-log nil
  "Newest-first list of recent IPC event entries for `ecef-bug-report'.")

(defvar ecef--event-log-len 0
  "Tracked length of `ecef--event-log' to avoid O(N) `length' on every message.")

(defconst ecef--event-log-max 200
  "Maximum number of entries retained in `ecef--event-log'.")

(defvar ecef--pending-views (make-hash-table :test 'equal)
  "Map from pairing key (XID or Wayland token) to staging buffer.")

(defvar ecef--pending-wm-buffers (make-hash-table :test 'equal)
  "Map from pairing key (XID or Wayland token) to WM buffer.")

(defvar ecef--toplevel-advice-installed nil
  "Non-nil once buffer-switch advice for top-level fullscreen is installed.")

;; Buffer-local state
(defvar-local ecef--id nil
  "Integer view ID for this `ecef' buffer.")

(defvar-local ecef--toplevel nil
  "Non-nil if this buffer's view is a WM-managed top-level window.")

(defvar-local ecef--pair-key nil
  "Pairing key (X11 window ID or Wayland token) of this top-level view.")

(defvar-local ecef--closing nil
  "Non-nil while this buffer's view is intentionally being closed.")

(defvar-local ecef--pending-close nil
  "Non-nil when a self-close request is waiting for active downloads.")

(defvar-local ecef--recovering nil
  "Non-nil while a top-level view is re-pairing after a host restart.")

(defvar-local ecef--opener nil
  "Opener `ecef' buffer that spawned this popup view, or nil.")

(defvar-local ecef--url ""
  "Current URL of this buffer's view.")

(defvar-local ecef--cert-overridden nil
  "Non-nil when the user accepted a TLS certificate error on the current page.")

(defvar-local ecef--title ""
  "Current page title of this buffer's view.")

(defvar-local ecef--progress 100
  "Current load progress (0..100) of this buffer's view.")

(defvar-local ecef--zoom 1.0
  "Current zoom factor of this buffer's view.")

(defvar-local ecef--insert nil
  "Non-nil while this buffer's view has insert-mode keyboard focus.")

(defvar-local ecef--focus-serial 0
  "Monotonic serial for `ECEF_CMD_SET_FOCUS' to drop stale `FOCUS_CHANGED'.")

(defvar-local ecef--caret-lighter nil
  "Mode-line indicator shown while `ecef-caret-mode' is active.")

(defvar-local ecef--mode-line-cache nil
  "Cached mode-line vector for `ecef--mode-line' to skip redisplay work.")

(defvar-local ecef--frame nil
  "Emacs frame this buffer's view is currently parented into, or nil.")

(defvar-local ecef--geometry nil
  "Last sent window pixel edges (LEFT TOP RIGHT BOTTOM), or nil.")

(defvar-local ecef--shown nil
  "Non-nil while this buffer's view is visible.")

(defvar-local ecef--window nil
  "Emacs window currently displaying this buffer's view, or nil.")

(defvar-local ecef--disposition nil
  "Initial `NEW_VIEW' disposition for a newly created buffer, or nil.
Cleared to nil once `ecef--toplevel-apply-disposition' applies initial
popup or tab placement on the paired top-level buffer.")

(defvar-local ecef--pending-blank-popup nil
  "Opener buffer deferred for an empty-URL EXWM popup check, or nil.")

(defvar-local ecef--xid nil
  "X11 window ID reported by `XWINDOW', stored for pairing and debugging.")

(defvar-local ecef--hovered-url ""
  "URL currently hovered in this buffer's view.")

(defvar-local ecef--audible nil
  "Non-nil while this buffer's view is recently audible.")

(defvar-local ecef--muted nil
  "Non-nil while this buffer's view is audio-muted.")

(defvar-local ecef--crashed-once nil
  "Non-nil if this view has already been auto-reloaded after a crash.")

(defvar-local ecef--find-query nil
  "Active find-in-page query for this buffer, or nil.")

(defvar-local ecef--find-case nil
  "Non-nil if the active find-in-page query is case-sensitive.")

(defvar-local ecef--fullscreen-state nil
  "Saved state while this buffer's view is fullscreen, or nil.
In reparent mode, a list (FRAME CONFIG PARAMS ML-LOCAL ML-VAL);
in top-level mode, the symbol `toplevel'.")

(defvar-local ecef--ewm-insert nil
  "Non-nil while this EWM surface buffer is in insert mode.")

(defvar-local ecef--user-scripts nil
  "List of user JavaScript strings installed in this buffer's view.")

(defvar-local ecef--user-styles nil
  "List of user CSS strings installed in this buffer's view.")

(defvar-local ecef--history-back nil
  "List of (URL . TITLE) entries visited before the current page.")

(defvar-local ecef--history-forward nil
  "List of (URL . TITLE) entries navigated back from.")

(defvar-local ecef--javascript-enabled t
  "Non-nil when JavaScript execution is enabled in this buffer's view.")

;;;; Embed Mode Detection and Helpers

(defun ecef--ewm-p ()
  "Return non-nil if new views should use EWM Wayland top-level mode."
  (pcase ecef-embed-mode
    ('ewm t)
    ((or 'reparent 'toplevel) nil)
    (_ (or (and (bound-and-true-p ewm-mode) t)
           (eq (window-system) 'pwayl)
           (and (getenv "WAYLAND_DISPLAY")
                (not (getenv "DISPLAY"))
                (not (bound-and-true-p exwm--connection)))))))

(defun ecef--toplevel-p ()
  "Return non-nil if new views should be top-level WM-managed windows."
  (pcase ecef-embed-mode
    ((or 'toplevel 'ewm) t)
    ('reparent nil)
    (_ (or (ecef--ewm-p)
           (and (bound-and-true-p exwm--connection) t)))))

(defun ecef--file-to-string (filename)
  "Return the contents of FILENAME as a string."
  (with-temp-buffer
    (insert-file-contents filename)
    (buffer-string)))

(defun ecef--json-bool (val)
  "Convert VAL to a `json-serialize' boolean (t or :false)."
  (if val t :false))

(defun ecef--log-event (dir type view-id serial &optional detail)
  "Record a compact IPC event tuple in `ecef--event-log'.
DIR is \"rx\" or \"tx\"; TYPE, VIEW-ID, SERIAL and optional DETAIL
describe the event.  Formatted lazily by `ecef--format-event-log-entry'."
  (when (null ecef--event-log)
    (setq ecef--event-log-len 0))
  ;; WHY: Defer format-time-string and string formatting off the hot IPC
  ;; tx/rx path; only ecef-bug-report renders the buffered tuples to text.
  (let ((entry (vector (float-time) dir type view-id serial detail)))
    (push entry ecef--event-log)
    (setq ecef--event-log-len (1+ ecef--event-log-len))
    (when (>= ecef--event-log-len (* 2 ecef--event-log-max))
      (let ((tail (nthcdr (1- ecef--event-log-max) ecef--event-log)))
        (when tail (setcdr tail nil)))
      (setq ecef--event-log-len ecef--event-log-max))))

(defun ecef--format-event-log-entry (entry)
  "Format an IPC event ENTRY from `ecef--event-log' as a log line string."
  (if (stringp entry)
      entry
    (let ((ts (aref entry 0))
          (dir (aref entry 1))
          (type (aref entry 2))
          (view-id (aref entry 3))
          (serial (aref entry 4))
          (detail (aref entry 5)))
      (format "%s %s type=%d view=%d serial=%d%s"
              (format-time-string "%H:%M:%S.%3N" ts)
              dir type view-id serial
              (if (and (stringp detail) (not (string-empty-p detail)))
                  (concat " " (if (> (length detail) 160)
                                  (substring detail 0 160)
                                detail))
                "")))))

(defun ecef--send (view-id type &optional plist serial flags)
  "Send command TYPE for VIEW-ID with JSON-encoded PLIST.
Optional SERIAL and FLAGS are passed through to `ecef-module-send'."
  (let ((json (cond
               ((null plist) "{}")
               ((stringp plist) plist)
               (t (json-serialize plist)))))
    (ecef--log-event "tx" type (or view-id 0) (or serial 0))
    (ecef-module-send (or view-id 0) type json (or serial 0) (or flags 0))))

(defun ecef--frame-scale (&optional frame)
  "Return the HiDPI scale factor for FRAME, or 0.0 for automatic DPR."
  (cond
   ((and (numberp ecef-scale-factor) (> ecef-scale-factor 0))
    (float ecef-scale-factor))
   ((ecef--ewm-p)
    ;; On Wayland (EWM), Chromium receives the exact compositor scale via
    ;; `wp_fractional_scale_v1', whereas GTK3 rounds `frame-scale-factor' up
    ;; to an integer (e.g. 2.0 at 1.5x).
    0.0)
   (t
    (let ((s (and (fboundp 'frame-scale-factor)
                  (ignore-errors (frame-scale-factor frame)))))
      (if (and (numberp s) (> s 1.0)) (float s) 0.0)))))

(defun ecef--send-profile-user-agent ()
  "Apply `ecef-user-agent' to the host profile if configured."
  (when (and (stringp ecef-user-agent) (fboundp 'ecef-module-send))
    (ecef--send 0 ecef--cmd-set-user-agent
               (list :user_agent ecef-user-agent :scope "profile")
               0 ecef--flag-essential)))

(defun ecef--url-host (url)
  "Return the lowercased host component of URL, or nil if absent."
  (when (and (stringp url) (not (string-empty-p url)))
    (let ((host (url-host (url-generic-parse-url url))))
      (when (and (stringp host) (not (string-empty-p host)))
        (downcase host)))))

(defun ecef--user-agent-for-url (url)
  "Return the per-site User-Agent matching URL in `ecef-user-agent-alist', or nil."
  (and (stringp url)
       (cdr (seq-find (lambda (cell) (string-match-p (car cell) url))
                      ecef-user-agent-alist))))

(defun ecef--sync-site-user-agents ()
  "Re-send all active per-site User-Agent rules to the host."
  (when (fboundp 'ecef-module-send)
    (maphash (lambda (host ua)
               (when (and (stringp host) (not (string-empty-p host))
                          (stringp ua) (not (string-empty-p ua)))
                 (ecef--send 0 ecef--cmd-set-user-agent
                            (list :host host :user_agent ua)
                            0 ecef--flag-essential)))
             ecef--site-user-agents)))

(defun ecef--apply-site-user-agent (_view-id url)
  "Apply or clear a per-site User-Agent for URL's host, if configured."
  (when (and (stringp url) (fboundp 'ecef-module-send))
    (let ((host (ecef--url-host url)))
      (when host
        (let ((ua (and ecef-user-agent-alist (ecef--user-agent-for-url url))))
          (cond
           ((and (stringp ua) (not (string-empty-p ua)))
            (puthash host ua ecef--site-user-agents)
            (ecef--send 0 ecef--cmd-set-user-agent
                       (list :host host :user_agent ua)
                       0 ecef--flag-essential))
           ((gethash host ecef--site-user-agents)
            (remhash host ecef--site-user-agents)
            (ecef--send 0 ecef--cmd-set-user-agent
                       (list :host host :user_agent "")
                       0 ecef--flag-essential))))))))

(defun ecef--autoplay-settings ()
  "Return an IPC settings plist for `ecef-autoplay'."
  (pcase ecef-autoplay
    ('deny  (list :playback_requires_gesture t :audio_muted (ecef--json-bool nil)))
    ('muted (list :playback_requires_gesture (ecef--json-bool nil) :audio_muted t))
    (_      (list :playback_requires_gesture (ecef--json-bool nil) :audio_muted (ecef--json-bool nil)))))

(defun ecef--sync-console-log ()
  "Push `ecef-console-log' to all live `ecef' views."
  (when (and ecef--host-ready (fboundp 'ecef-module-send))
    (let ((val (ecef--json-bool ecef-console-log)))
      (maphash (lambda (vid _buf)
                 (ecef--send vid ecef--cmd-set-settings
                            (list :console_log val)
                            0 ecef--flag-essential))
               ecef--views))))
(defun ecef-enable-javascript (&optional enable view-id)
  "Enable or disable JavaScript in VIEW-ID (default: current buffer's view).
When called from Lisp, enable JavaScript if ENABLE is non-nil (or
toggle when ENABLE is `toggle'), else disable it.  Interactively,
toggle JavaScript in the current view; with a positive prefix
argument enable it, and with a non-positive prefix argument
disable it."
  (interactive
   (list (if current-prefix-arg
             (> (prefix-numeric-value current-prefix-arg) 0)
           'toggle)))
  (let* ((id (or view-id ecef--id))
         (buf (or (and id (gethash id ecef--views))
                  (and (null view-id) (current-buffer)))))
    (unless id
      (user-error "Not in an ecef buffer"))
    (let* ((cur (if (buffer-live-p buf)
                    (buffer-local-value 'ecef--javascript-enabled buf)
                  t))
           (next (if (eq enable 'toggle) (not cur) (and enable t))))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq ecef--javascript-enabled next)))
      (ecef--send id ecef--cmd-set-settings
                 (list :javascript (ecef--json-bool next))
                 0 ecef--flag-essential)
      (when (called-interactively-p 'any)
        (message "ecef: JavaScript %s" (if next "enabled" "disabled")))
      next)))

;;;###autoload
(defun ecef-set-user-agent (user-agent &optional scope)
  "Set USER-AGENT for SCOPE (`profile' or `view', default `view').
An empty string restores the default User-Agent."
  (interactive
   (list (read-string "User-Agent (empty for default): " (or ecef-user-agent ""))
         (if (or current-prefix-arg (null ecef--id)) 'profile 'view)))
  (let* ((sc (if (eq scope 'profile) "profile" "view"))
         (vid (if (eq scope 'profile) 0 (or ecef--id 0))))
    (when (eq scope 'profile)
      (setq ecef-user-agent (unless (string-empty-p user-agent) user-agent)))
    (ecef--send vid ecef--cmd-set-user-agent
               (list :user_agent user-agent :scope sc)
               0 ecef--flag-essential)))

(defun ecef--send-keys ()
  "Send `ecef-unfocus-keys' and `ecef-forward-keys' to the host."
  (when (fboundp 'ecef-module-send)
    (let ((unfocus (vconcat (mapcar (lambda (k) (list :key k)) ecef-unfocus-keys)))
          (forward (vconcat (mapcar (lambda (k) (list :key k)) ecef-forward-keys))))
      (ecef--send 0 ecef--cmd-set-keys
                 (list :unfocus unfocus :forward forward)
                 0 ecef--flag-essential)))
  (when (fboundp 'ecef--ewm-rebuild-insert-map)
    (ecef--ewm-rebuild-insert-map)
    (ecef--ewm-sync-intercept-keys)))

(defun ecef--hexify-query (query)
  "Encode whitespace-separated words in QUERY with `+'."
  (mapconcat #'url-hexify-string (split-string query) "+"))

(defun ecef--format-search-url (query)
  "Format QUERY as a search URL using `ecef-search-url' or `eww-search-prefix'."
  (let* ((q (ecef--hexify-query query))
         (tmpl (or ecef-search-url
                   (bound-and-true-p eww-search-prefix)
                   "https://duckduckgo.com/?q=%s")))
    (if (string-search "%s" tmpl)
        (replace-regexp-in-string "%s" q tmpl t t)
      (concat tmpl q))))

(defun ecef--ipv4-octets (host)
  "Return a list of four octets if HOST is a dotted IPv4 address, else nil."
  (when (and (stringp host)
             (string-match
              "\\`\\([0-9]+\\)\\.\\([0-9]+\\)\\.\\([0-9]+\\)\\.\\([0-9]+\\)\\'"
              host))
    (let ((octs (list (string-to-number (match-string 1 host))
                      (string-to-number (match-string 2 host))
                      (string-to-number (match-string 3 host))
                      (string-to-number (match-string 4 host)))))
      (when (cl-every (lambda (n) (and (>= n 0) (<= n 255))) octs)
        octs))))

(defun ecef--local-host-p (host)
  "Return non-nil if HOST is a loopback, `.local', or RFC1918 LAN host."
  (when (and (stringp host) (not (string-empty-p host)))
    (let ((h (downcase host)))
      (or (string= h "localhost")
          (string-suffix-p ".localhost" h)
          (string-suffix-p ".local" h)
          (string= h "::1")
          (string= h "[::1]")
          (when-let* ((octs (ecef--ipv4-octets h)))
            (let ((a (nth 0 octs))
                  (b (nth 1 octs)))
              (or (= a 127)
                  (= a 10)
                  (and (= a 192) (= b 168))
                  (and (= a 172) (>= b 16) (<= b 31)))))))))

(defun ecef--expand-url (input)
  "Expand user INPUT into a URL.
Strings with an explicit scheme are returned unchanged.  Strings
starting with \"KEYWORD QUERY\" matching `ecef-search-engines' expand
to that search engine.  Strings without whitespace that look like a
host or host:port get \"http://\" prepended for local/LAN hosts
\(`ecef--local-host-p') and \"https://\" otherwise.  Everything else is
turned into a search using `ecef-search-url', falling back to
`eww-search-prefix' when `ecef-search-url' is nil."
  (let ((s (string-trim input))
        (case-fold-search t))
    (cond
     ((string-empty-p s) "about:blank")
     ((string-match-p "\\`[A-Za-z][A-Za-z0-9+.-]*:\\(//\\|[^0-9]\\)" s) s)
     ((and (string-match "\\`\\([^ \t\n]+\\)[ \t\n]+\\(.+\\)\\'" s)
           (assoc (match-string 1 s) ecef-search-engines))
      (let ((fmt (cdr (assoc (match-string 1 s) ecef-search-engines)))
            (q (match-string 2 s)))
        (replace-regexp-in-string "%s" (ecef--hexify-query q) fmt t t)))
     ((and (not (string-match-p "[ \t\n]" s))
           (or (string-match-p "\\`localhost\\(:[0-9]+\\)?\\(/.*\\)?\\'" s)
               (string-match-p "\\`[0-9]+\\(\\.[0-9]+\\)\\{3\\}\\(:[0-9]+\\)?\\(/.*\\)?\\'" s)
               (string-match-p "\\`\\[[^]]+\\]\\(:[0-9]+\\)?\\(/.*\\)?\\'" s)
               (string-match-p "\\`[^./][^/]*\\.[^./][^/]*\\(/.*\\)?\\'" s)))
      (let ((host (and (string-match "\\`\\(\\[[^]]+\\]\\|[^:/]+\\)" s)
                       (match-string 1 s))))
        (concat (if (ecef--local-host-p host) "http://" "https://") s)))
     (t
      (ecef--format-search-url s)))))

;;;; Startup, Shutdown, and Pipe Filter

(defun ecef--close-all-views ()
  "Close all live `ecef' buffers without prompting."
  (dolist (buf (copy-sequence ecef--buffers))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (ecef-close)))))

(defun ecef--abort-gpu-unavailable (reason &optional stop-host)
  "Record why the host is unusable (REASON), close all views, maybe STOP-HOST.
Used for missing GPU acceleration and for a protocol mismatch."
  (ecef--close-all-views)
  (when stop-host
    (ecef-stop))
  (setq ecef--gpu-unavailable-reason reason)
  (message "ecef: %s" reason))

(defun ecef--ensure ()
  "Ensure `ecef-module' is loaded, the IPC pipe is open, and host is started."
  (when ecef--gpu-unavailable-reason
    (user-error "ecef: %s" ecef--gpu-unavailable-reason))
  (ecef--ensure-permissions-loaded)
  (unless (featurep 'ecef-module)
    (module-load ecef-module-file))
  (unless (and (processp ecef--pipe-process) (process-live-p ecef--pipe-process))
    (setq ecef--pipe-buf "")
    (when (< read-process-output-max 65536)
      (setq ecef--saved-read-process-output-max read-process-output-max
            read-process-output-max 65536))
    (setq ecef--pipe-process
          (make-pipe-process :name "ecef-ipc"
                             :buffer nil
                             :coding 'utf-8-unix
                             :noquery t
                             :filter #'ecef--filter))
    (ecef-module-set-pipe ecef--pipe-process))
  (let ((state (plist-get (ecef-module-stats) :state)))
    (when (memq state '(idle failed))
      (setq ecef--host-ready nil
            ecef--gpu-failed-reason nil)
      (let ((args (ecef--host-start-args)))
        (unless (ecef-module-start ecef-host-program args)
          (error "Failed to start ecef host: %s" ecef-host-program)))
      (ecef--send-keys))))

;;;###autoload
(defun ecef-stop (&optional wait)
  "Stop the ecef host process and close the IPC pipe.
With non-nil WAIT, wait briefly for the host to exit cleanly."
  (interactive)
  (setq ecef--gpu-unavailable-reason nil
        ecef--gpu-failed-reason nil)
  (when (fboundp 'ecef-module-stop)
    (ecef-module-stop wait))
  (when (and (processp ecef--pipe-process) (process-live-p ecef--pipe-process))
    (delete-process ecef--pipe-process))
  (setq ecef--pipe-process nil
        ecef--pipe-buf "")
  (ecef--handle-host-down "host stopped")
  (when ecef--saved-read-process-output-max
    (setq read-process-output-max ecef--saved-read-process-output-max
          ecef--saved-read-process-output-max nil)))

(defun ecef--parse-pipe-records (chunk)
  "Append CHUNK to `ecef--pipe-buf' and return complete 4-field records.
Each record is a list (TYPE VIEW-ID SERIAL PAYLOAD-STRING)."
  ;; Buffer partial chunks in a reverse list until a NUL byte arrives so
  ;; multi-MB payloads spanning many 64 KiB pipe reads reassemble in O(N).
  (if (not (string-search "\0" chunk))
      (progn
        (unless (string-empty-p chunk)
          (setq ecef--pipe-buf
                (cond
                 ((consp ecef--pipe-buf) (cons chunk ecef--pipe-buf))
                 ((and (stringp ecef--pipe-buf)
                       (not (string-empty-p ecef--pipe-buf)))
                  (list chunk ecef--pipe-buf))
                 (t (list chunk)))))
        nil)
    (let* ((buf (cond
                 ((consp ecef--pipe-buf)
                  (apply #'concat (nreverse (cons chunk ecef--pipe-buf))))
                 ((and (stringp ecef--pipe-buf)
                       (not (string-empty-p ecef--pipe-buf)))
                  (concat ecef--pipe-buf chunk))
                 (t chunk)))
           (len (length buf))
           (pos 0)
           (records nil)
           (more t))
      (while more
        (let* ((z1 (string-search "\0" buf pos))
               (z2 (and z1 (string-search "\0" buf (1+ z1))))
               (z3 (and z2 (string-search "\0" buf (1+ z2))))
               (z4 (and z3 (string-search "\0" buf (1+ z3)))))
          (if z4
              (progn
                (push (list (string-to-number (substring buf pos z1))
                            (string-to-number (substring buf (1+ z1) z2))
                            (string-to-number (substring buf (1+ z2) z3))
                            (substring buf (1+ z3) z4))
                      records)
                (setq pos (1+ z4)))
            (setq more nil))))
      (setq ecef--pipe-buf
            (cond
             ((= pos len) "")
             ((> pos 0) (list (substring buf pos)))
             (t (list buf))))
      (nreverse records))))

(defun ecef--filter (_proc chunk)
  "Process filter for the ecef IPC pipe.
Splits CHUNK into NUL-delimited 4-field records and dispatches them.
Never prompts interactively inside the filter."
  (dolist (rec (ecef--parse-pipe-records chunk))
    (pcase-let ((`(,type ,view ,serial ,payload) rec))
      (let ((data (and (> (length payload) 0)
                       (ignore-errors
                         (json-parse-string payload
                                            :object-type 'plist
                                            :array-type 'list
                                            :null-object nil
                                            :false-object nil)))))
        ;; Record event without leaking key specs into bug-report logs.
        (ecef--log-event "rx" type view serial
                        (unless (= type ecef--evt-key) payload))
        (with-demoted-errors "ecef filter: %S"
          (ecef--dispatch type view serial data))))))

;;;; JavaScript Evaluation

(defun ecef--eval-js (view-id code &optional callback world)
  "Evaluate JavaScript CODE in VIEW-ID and optionally call CALLBACK.
WORLD defaults to `ecef--internal-world' (1).  When CALLBACK is non-nil,
it is called with (VALUE ERROR) in the view's buffer when `JS_RESULT'
arrives, or immediately with an error if VIEW-ID is invalid."
  (if (not (and (integerp view-id) (> view-id 0)))
      (progn
        (when callback
          (funcall callback nil "invalid view id"))
        0)
    (let ((serial 0)
          (buf (gethash view-id ecef--views)))
      (when callback
        (setq serial ecef--next-serial
              ecef--next-serial (1+ ecef--next-serial))
        (puthash serial (cons buf callback) ecef--js-callbacks))
      (ecef--send view-id ecef--cmd-exec-js
                 (list :code code :world (or world ecef--internal-world))
                 serial)
      serial)))

(defvar ecef--diag-callbacks (make-hash-table :test 'eql)
  "Map from DIAG request serial to callback.")

(defvar ecef--last-diag nil
  "Most recent `ECEF_EVT_DIAG' plist received from the running host.")

(defun ecef--request-diag (callback &optional view-id screenshot-path)
  "Ask the host for bug-report diagnostics; call CALLBACK with a plist.
CALLBACK receives the decoded `ECEF_EVT_DIAG' payload (GL, DRM, VA-API,
X11 and Chromium facts) and is not called if the host never answers.
Optional VIEW-ID and SCREENSHOT-PATH request a view window grab PNG."
  (let ((serial ecef--next-serial)
        (payload (if (and (integerp view-id) (> view-id 0)
                          (stringp screenshot-path)
                          (not (string-empty-p screenshot-path)))
                     (list :request t :screenshot_path screenshot-path)
                   (list :request t))))
    (setq ecef--next-serial (1+ ecef--next-serial))
    (puthash serial callback ecef--diag-callbacks)
    (ecef--send (or (and (integerp view-id) view-id) 0)
               ecef--cmd-diag payload serial)
    serial))

(defun ecef--add-user-script (view-id source &optional world point subframes)
  "Install user script SOURCE in VIEW-ID.
WORLD defaults to `ecef--internal-world', POINT to \"document_ready\",
and SUBFRAMES to nil."
  (ecef--send view-id ecef--cmd-user-script
             (list :op "add"
                   :source source
                   :world (or world ecef--internal-world)
                   :point (or point "document_ready")
                   :subframes (ecef--json-bool subframes))
             0 ecef--flag-essential))

(defun ecef--style-to-js (css)
  "Wrap user stylesheet CSS in a world-1 DOM `<style>' injector script."
  (format "(function(){var s=document.createElement('style');s.setAttribute('data-ecef-user-style','1');s.textContent=%s;(document.head||document.documentElement).appendChild(s);})();"
          (json-serialize css)))

(defun ecef--sync-user-scripts (view-id)
  "Re-apply user scripts and styles for VIEW-ID."
  (ecef--send view-id ecef--cmd-user-script (list :op "clear") 0 ecef--flag-essential)
  (let ((buf (gethash view-id ecef--views)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (dolist (js (reverse ecef--user-scripts))
          (ecef--add-user-script view-id js 0 "document_ready" nil))
        (dolist (css (reverse ecef--user-styles))
          (ecef--add-user-script view-id (ecef--style-to-js css)
                                ecef--internal-world "document_ready" nil))))))

(defun ecef-add-script (script &optional view-id)
  "Add user JavaScript SCRIPT to VIEW-ID (default: current buffer's view)."
  (let* ((id (or view-id ecef--id))
         (buf (and id (gethash id ecef--views))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (unless (member script ecef--user-scripts)
          (push script ecef--user-scripts))))
    (ecef--add-user-script id script 0 "document_ready" nil)))

(defun ecef-remove-script (script &optional view-id)
  "Remove user JavaScript SCRIPT from VIEW-ID (default: current buffer's view)."
  (let* ((id (or view-id ecef--id))
         (buf (and id (gethash id ecef--views))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq ecef--user-scripts (delete script ecef--user-scripts))))
    (ecef--sync-user-scripts id)))

(defun ecef-add-style (css &optional view-id)
  "Add user CSS stylesheet to VIEW-ID (default: current buffer's view)."
  (let* ((id (or view-id ecef--id))
         (buf (and id (gethash id ecef--views))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (unless (member css ecef--user-styles)
          (push css ecef--user-styles))))
    (ecef--add-user-script id (ecef--style-to-js css)
                          ecef--internal-world "document_ready" nil)))

(defun ecef-remove-style (css &optional view-id)
  "Remove user CSS stylesheet from VIEW-ID (default: current buffer's view)."
  (let* ((id (or view-id ecef--id))
         (buf (and id (gethash id ecef--views))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq ecef--user-styles (delete css ecef--user-styles))))
    (ecef--sync-user-scripts id)))

(defun ecef-set-scripts (scripts &optional view-id)
  "Replace the user JavaScript SCRIPTS of VIEW-ID.
SCRIPTS is a list of JavaScript source strings.  VIEW-ID defaults
to the current buffer's view."
  (let* ((id (or view-id ecef--id))
         (buf (and id (gethash id ecef--views))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq ecef--user-scripts (reverse scripts))))
    (ecef--sync-user-scripts id)))

(defun ecef-set-styles (styles &optional view-id)
  "Replace the user CSS STYLES of VIEW-ID.
STYLES is a list of CSS stylesheet strings.  VIEW-ID defaults to
the current buffer's view."
  (let* ((id (or view-id ecef--id))
         (buf (and id (gethash id ecef--views))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq ecef--user-styles (reverse styles))))
    (ecef--sync-user-scripts id)))

;;;; Mode Line and Placeholder

(defun ecef--url-summary (url)
  "Return a short display string for URL."
  (if (or (null url) (string-empty-p url))
      ""
    (let ((s (replace-regexp-in-string "\\`https?://\\(www\\.\\)?" "" url)))
      (if (> (length s) 40)
          (concat (substring s 0 37) "...")
        s))))

(defun ecef--active-download-indicator ()
  "Return a short mode-line indicator for active downloads, or nil."
  (let ((active (seq-filter (lambda (cell)
                              (memq (plist-get (cdr cell) :state)
                                    '(downloading merging)))
                            ecef--downloads)))
    (when active
      (let* ((d (cdar active))
             (rec (or (plist-get d :received) 0))
             (tot (or (plist-get d :total) 0))
             (sd (or (plist-get d :segments-done) 0))
             (st (or (plist-get d :segments-total) 0)))
        (cond
         ((> tot 0)
          (format "[dl %d%%]" (min 100 (/ (* 100 rec) tot))))
         ((> st 0)
          (format "[dl %d%%]" (min 100 (/ (* 100 sd) st))))
         (t
          (format "[dl %d]" (length active))))))))

(defun ecef--localhost-p (host)
  "Return non-nil if lowercased HOST refers to a local loopback address."
  (and (stringp host)
       (or (string= host "localhost")
           (string-suffix-p ".localhost" host)
           (string= host "::1")
           (string= host "[::1]")
           (string-match-p "\\`127\\.[0-9]+\\.[0-9]+\\.[0-9]+\\'" host))))

(defun ecef--insecure-url-p (url)
  "Return non-nil if URL is a non-localhost `http://' URL."
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((parsed (url-generic-parse-url url))
           (scheme (url-type parsed))
           (host (url-host parsed)))
      (and (stringp scheme)
           (string= (downcase scheme) "http")
           (stringp host)
           (not (string-empty-p host))
           (not (ecef--localhost-p (downcase host)))))))

(defun ecef--mode-line ()
  "Compute the mode-line string for the current `ecef' buffer."
  (let ((c ecef--mode-line-cache))
    (if (and (vectorp c)
             (eq (aref c 0) ecef--url)
             (eql (aref c 1) ecef--progress)
             (eq (aref c 2) ecef--insert)
             (eq (aref c 3) ecef--caret-lighter)
             (eq (aref c 4) ecef--muted)
             (eq (aref c 5) ecef--audible)
             (eq (aref c 6) ecef--cert-overridden)
             (eq (aref c 7) ecef-insert-mode-lighter)
             (eq (aref c 8) ecef--downloads)
             (eql (aref c 9) ecef--downloads-gen))
        (aref c 10)
      (let ((parts nil))
        (when (and (integerp ecef--progress)
                   (> ecef--progress 0)
                   (< ecef--progress 100))
          (push (format "[%d%%]" ecef--progress) parts))
        (when-let* ((dl (ecef--active-download-indicator)))
          (push dl parts))
        (when (and ecef--insert (stringp ecef-insert-mode-lighter))
          (let ((ins (string-trim ecef-insert-mode-lighter)))
            (unless (string-empty-p ins)
              (push ins parts))))
        (when (and (stringp ecef--caret-lighter)
                   (not (string-empty-p ecef--caret-lighter)))
          (push (string-trim ecef--caret-lighter) parts))
        (cond
         (ecef--muted (push "[MUTE]" parts))
         (ecef--audible (push "[AUD]" parts)))
        (when (or ecef--cert-overridden (ecef--insecure-url-p ecef--url))
          (push "[insecure]" parts))
        (let ((url-part (ecef--url-summary ecef--url)))
          (unless (string-empty-p url-part)
            (push url-part parts)))
        (let ((str (if parts
                       (replace-regexp-in-string
                        "%" "%%" (concat " " (string-join (nreverse parts) " ")) t t)
                     "")))
          (if (vectorp c)
              (progn
                (aset c 0 ecef--url)
                (aset c 1 ecef--progress)
                (aset c 2 ecef--insert)
                (aset c 3 ecef--caret-lighter)
                (aset c 4 ecef--muted)
                (aset c 5 ecef--audible)
                (aset c 6 ecef--cert-overridden)
                (aset c 7 ecef-insert-mode-lighter)
                (aset c 8 ecef--downloads)
                (aset c 9 ecef--downloads-gen)
                (aset c 10 str))
            (setq ecef--mode-line-cache
                  (vector ecef--url ecef--progress ecef--insert
                          ecef--caret-lighter ecef--muted ecef--audible
                          ecef--cert-overridden ecef-insert-mode-lighter
                          ecef--downloads ecef--downloads-gen str)))
          str)))))

(defun ecef--update-placeholder (&optional note)
  "Refresh the read-only placeholder text in the current `ecef-mode' buffer.
Optional NOTE appends a status line."
  (when (derived-mode-p 'ecef-mode)
    (let ((want (concat (if (string-empty-p ecef--title) "ecef" ecef--title) "\n"
                        (if (string-empty-p ecef--url) "" (concat ecef--url "\n"))
                        (if note (concat "\n" note "\n") ""))))
      (unless (string= (buffer-string) want)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert want)
          (goto-char (point-min)))))))

(defun ecef--rename-for-title (title)
  "Rename the current `ecef' buffer to reflect TITLE."
  (when (and (stringp title) (not (string-empty-p title))
             (not (equal ecef--disposition "devtools"))
             (not (string-prefix-p "*ecef-devtools*" (buffer-name)))
             (not (and ecef--toplevel (not (bound-and-true-p ecef-page-mode))))
             (not (string-prefix-p " *ecef-pending*" (buffer-name))))
    (let* ((short (if (> (length title) 50)
                      (concat (substring title 0 47) "...")
                    title))
           (name (format "*ecef: %s*" short)))
      (unless (or (equal (buffer-name) name)
                  (string-prefix-p (concat name "<") (buffer-name)))
        (if (and (derived-mode-p 'exwm-mode)
                 (fboundp 'exwm-workspace-rename-buffer))
            (exwm-workspace-rename-buffer name)
          (rename-buffer name t))
        (ecef--ewm-flush-mode-line (current-buffer))))))

;;;; Insert Mode and Focus

(defun ecef--set-insert (val)
  "Set insert-mode state of the current buffer to VAL."
  (let ((flag (and val t)))
    (unless (eq flag ecef--insert)
      (setq ecef--insert flag)
      (force-mode-line-update))
    (if flag
        (progn
          (when (and ecef--focused-buffer
                     (not (eq ecef--focused-buffer (current-buffer)))
                     (buffer-live-p ecef--focused-buffer)
                     (not (buffer-local-value 'ecef--toplevel ecef--focused-buffer)))
            (with-current-buffer ecef--focused-buffer
              (setq ecef--insert nil)
              (force-mode-line-update)))
          (setq ecef--focused-buffer (current-buffer)))
      (when (eq ecef--focused-buffer (current-buffer))
        (setq ecef--focused-buffer nil)))))

(defun ecef--set-buffer-focus (buf focused)
  "Set insert-mode focus of BUF to FOCUSED."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (if ecef--toplevel
          (let ((exwm-fn (if focused
                             #'exwm-input-release-keyboard
                           #'exwm-input-grab-keyboard)))
            (cond
             ((and (bound-and-true-p exwm--id) (fboundp exwm-fn))
              (funcall exwm-fn exwm--id)
              (when ecef--id
                (ecef--send ecef--id ecef--cmd-set-focus
                           (list :focused (ecef--json-bool focused))))
              (ecef--set-insert focused))
             ((derived-mode-p 'ewm-surface-mode)
              (let ((changed (not (eq (and focused t) (and ecef--insert t)))))
                (when ecef--id
                  (ecef--send ecef--id ecef--cmd-set-focus
                             (list :focused (ecef--json-bool focused))))
                (ecef--set-insert focused)
                (setq ecef--ewm-insert (and focused t))
                (when changed
                  (ecef--ewm-sync-intercept-keys))))
             (t
              (when ecef--id
                (ecef--send ecef--id ecef--cmd-set-focus
                           (list :focused (ecef--json-bool focused))))
              (ecef--set-insert focused))))
        (if focused
            (progn
              (when (and ecef--focused-buffer
                         (not (eq ecef--focused-buffer buf))
                         (buffer-live-p ecef--focused-buffer)
                         (not (buffer-local-value 'ecef--toplevel ecef--focused-buffer)))
                (with-current-buffer ecef--focused-buffer
                  (when ecef--id
                    (ecef--send ecef--id ecef--cmd-set-focus
                               (list :focused :false :return_focus :false)))
                  (ecef--set-insert nil)))
              (when ecef--id
                (setq ecef--focus-serial (1+ ecef--focus-serial))
                (ecef--send ecef--id ecef--cmd-set-focus (list :focused t)
                           ecef--focus-serial))
              (ecef--set-insert t))
          (let ((return-focus
                 (and (frame-live-p ecef--frame)
                      (eq (selected-frame) ecef--frame))))
            (when ecef--id
              (setq ecef--focus-serial (1+ ecef--focus-serial))
              (ecef--send ecef--id ecef--cmd-set-focus
                         (list :focused :false
                               :return_focus (ecef--json-bool return-focus))
                         ecef--focus-serial)))
          (ecef--set-insert nil))))))

(defun ecef--cancel-modal-for-buffer (&optional buf)
  "Cancel any active hints or caret session belonging to BUF."
  (let ((target (or buf (current-buffer))))
    (when (fboundp 'ecef-hints-cancel-for-buffer)
      (ecef-hints-cancel-for-buffer target))
    (when (fboundp 'ecef-caret-cancel-for-buffer)
      (ecef-caret-cancel-for-buffer target))))

(defun ecef-insert-mode ()
  "Enter insert mode, sending keyboard focus to the current view."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (ecef--cancel-modal-for-buffer (current-buffer))
  (ecef--set-buffer-focus (current-buffer) t))

(defun ecef-keyboard-quit ()
  "Leave insert mode and/or fullscreen if active, otherwise run `keyboard-quit'."
  (interactive)
  (cond
   ((or ecef--insert ecef--fullscreen-state)
    (when ecef--insert
      (ecef--set-buffer-focus (current-buffer) nil))
    (when ecef--fullscreen-state
      (ecef--exit-fullscreen)))
   (t
    (keyboard-quit))))

;;;; Fullscreen Handling

(defun ecef--toplevel-fullscreen-sync-hook ()
  "Hook `window-buffer-change-functions' only while a top-level view is fullscreen."
  (let ((any nil))
    (maphash (lambda (_id b)
               (when (and (buffer-live-p b)
                          (eq (buffer-local-value 'ecef--fullscreen-state b) 'toplevel))
                 (setq any t)))
             ecef--views)
    (if any
        (add-hook 'window-buffer-change-functions #'ecef--toplevel-fullscreen-check)
      (remove-hook 'window-buffer-change-functions #'ecef--toplevel-fullscreen-check))))

(defun ecef--toplevel-fullscreen-check (&rest _)
  "Exit HTML5 fullscreen for top-level views that are no longer visible."
  (maphash (lambda (_id buf)
             (when (and (buffer-live-p buf)
                        (eq (buffer-local-value 'ecef--fullscreen-state buf) 'toplevel)
                        (not (get-buffer-window buf 'visible)))
               (with-current-buffer buf
                 (ecef--exit-fullscreen t))))
           ecef--views))

(defun ecef--exwm-set-fullscreen ()
  "Enter EXWM fullscreen in the current buffer if not already active."
  (when (and (derived-mode-p 'exwm-mode)
             (bound-and-true-p exwm--id)
             (fboundp 'exwm-layout-set-fullscreen)
             (not (and (fboundp 'exwm-layout--fullscreen-p)
                       (exwm-layout--fullscreen-p))))
    (exwm-layout-set-fullscreen exwm--id)))

(defun ecef--exwm-unset-fullscreen ()
  "Exit EXWM fullscreen in the current buffer if active."
  (when (and (derived-mode-p 'exwm-mode)
             (bound-and-true-p exwm--id)
             (fboundp 'exwm-layout--fullscreen-p)
             (exwm-layout--fullscreen-p)
             (fboundp 'exwm-layout-unset-fullscreen))
    (exwm-layout-unset-fullscreen exwm--id)))

(defvar-local ecef--ewm-fullscreen-entry-id nil
  "EWM layout entry-id currently fullscreened for this buffer.")

(defun ecef--ewm-set-fullscreen (on)
  "Set EWM compositor fullscreen for the current surface buffer to ON."
  (when (and (derived-mode-p 'ewm-surface-mode)
             (fboundp 'ewm-set-fullscreen-module))
    (if on
        (let* ((win (get-buffer-window (current-buffer) 'visible))
               (entry-id (and (window-live-p win)
                              (or (window-parameter win 'ewm-entry-id)
                                  (and (fboundp 'ewm-layout--ensure-entry-id)
                                       (ewm-layout--ensure-entry-id win))))))
          (when (integerp entry-id)
            (setq ecef--ewm-fullscreen-entry-id entry-id)
            (ewm-set-fullscreen-module entry-id t)))
      (let ((entry-id (or ecef--ewm-fullscreen-entry-id
                          (when-let* ((win (get-buffer-window (current-buffer) 'visible)))
                            (window-parameter win 'ewm-entry-id)))))
        (setq ecef--ewm-fullscreen-entry-id nil)
        (when (integerp entry-id)
          (ewm-set-fullscreen-module entry-id nil))))))

(defun ecef--exit-fullscreen-for-switch ()
  "Exit HTML5/WM fullscreen, hints/caret, and EWM insert mode before switch."
  (when (and (bound-and-true-p ecef-page-mode) ecef--toplevel)
    (ecef--cancel-modal-for-buffer (current-buffer))
    (ecef--exit-fullscreen t)
    (ecef--exwm-unset-fullscreen)
    (when (and (derived-mode-p 'ewm-surface-mode) ecef--ewm-insert)
      (ecef--set-buffer-focus (current-buffer) nil))))

(defun ecef--before-switch-buffer (&optional buffer-or-name &rest _)
  "Exit top-level fullscreen before switching away from an `ecef' buffer.
BUFFER-OR-NAME is the target buffer passed to `switch-to-buffer'."
  (let* ((target (and buffer-or-name (get-buffer buffer-or-name)))
         (win (selected-window))
         (win-buf (and (window-live-p win) (window-buffer win))))
    (dolist (buf (if (and win-buf (not (eq win-buf (current-buffer))))
                     (list (current-buffer) win-buf)
                   (list (current-buffer))))
      (when (and (buffer-live-p buf)
                 (not (and target (eq target buf))))
        (with-current-buffer buf
          (ecef--exit-fullscreen-for-switch))))))

(defun ecef--before-bury-buffer (&optional buffer-or-name)
  "Exit top-level fullscreen before burying an `ecef' buffer.
BUFFER-OR-NAME is the optional buffer passed to `bury-buffer'."
  (let ((buf (if buffer-or-name (get-buffer buffer-or-name) (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (ecef--exit-fullscreen-for-switch)))))

(defun ecef--toplevel-pre-command ()
  "Exit top-level fullscreen before interactive buffer-switch commands."
  (when (memq this-command '(switch-to-buffer bury-buffer))
    (ecef--exit-fullscreen-for-switch)))

(defun ecef--toplevel-ensure-advice ()
  "Install buffer-switch hooks and advice for top-level fullscreen once."
  (add-hook 'pre-command-hook #'ecef--toplevel-pre-command nil t)
  (unless ecef--toplevel-advice-installed
    (advice-add 'switch-to-buffer :before #'ecef--before-switch-buffer)
    (advice-add 'bury-buffer :before #'ecef--before-bury-buffer)
    (setq ecef--toplevel-advice-installed t)))

(defvar ecef--pending-frame-restores nil
  "Alist of (FRAME . (TW TH RETRIES DEADLINE TIMER)) for fullscreen restore.")

(defun ecef--cancel-frame-restore (frame)
  "Remove any pending fullscreen size restore entry for FRAME."
  (when-let* ((cell (assq frame ecef--pending-frame-restores)))
    (let ((tmr (nth 4 (cdr cell))))
      (when (timerp tmr) (cancel-timer tmr)))
    (setq ecef--pending-frame-restores
          (delq cell ecef--pending-frame-restores))))

(defun ecef--apply-frame-restore (frame &optional final)
  "Re-apply saved pre-fullscreen pixel size on FRAME if needed.
When FINAL is non-nil (called from the settle-window timer), remove the
pending entry after checking."
  (when-let* ((cell (assq frame ecef--pending-frame-restores)))
    (pcase-let ((`(,tw ,th ,retries ,deadline ,_tmr) (cdr cell)))
      (cond
       ((or (not (frame-live-p frame))
            (<= retries 0))
        (ecef--cancel-frame-restore frame))
       ((and (not final) (> (float-time) deadline))
        (ecef--cancel-frame-restore frame))
       ((frame-parameter frame 'fullscreen)
        ;; WM has not finished removing _NET_WM_STATE_FULLSCREEN yet; wait.
        (when final
          (ecef--cancel-frame-restore frame)))
       ((and (= (frame-text-width frame) tw)
             (= (frame-text-height frame) th))
        (when final
          (ecef--cancel-frame-restore frame))
        (ecef--schedule-place))
       (t
        (setcar (nthcdr 2 (cdr cell)) (1- retries))
        (let ((frame-resize-pixelwise t))
          (ignore-errors (set-frame-size frame tw th t)))
        (when final
          (ecef--cancel-frame-restore frame))
        (ecef--schedule-place))))))

(defun ecef--on-frame-size-change (frame)
  "Handle ConfigureNotify-driven size change on FRAME."
  (when (frame-live-p frame)
    (ecef--apply-frame-restore frame)
    (ecef--schedule-place)))

(defun ecef--restore-fullscreen (&optional keep-windows)
  "Restore frame parameters, mode line, and window config saved for fullscreen.
When KEEP-WINDOWS is non-nil, keep the current window configuration."
  (when ecef--fullscreen-state
    (let ((state ecef--fullscreen-state))
      (setq ecef--fullscreen-state nil)
      (if (consp state)
          (pcase-let ((`(,frame ,config ,params ,ml-local ,ml-val ,text-size) state))
            (if ml-local
                (setq-local mode-line-format ml-val)
              (kill-local-variable 'mode-line-format))
            (when (frame-live-p frame)
              (ecef--cancel-frame-restore frame)
              (let ((frame-resize-pixelwise t))
                (ignore-errors (modify-frame-parameters frame params))
                (when (and (consp text-size) (display-graphic-p frame)
                           (integerp (car text-size)) (> (car text-size) 0)
                           (integerp (cdr text-size)) (> (cdr text-size) 0))
                  (let ((tw (car text-size))
                        (th (cdr text-size)))
                    (ignore-errors (set-frame-size frame tw th t))
                    ;; Install watcher AFTER our synchronous set-frame-size so
                    ;; late WM ConfigureNotify events (e.g. xfwm4 height_inc
                    ;; snapping after _NET_WM_STATE_FULLSCREEN removal) are
                    ;; corrected back to the exact saved pixel size.
                    (let* ((deadline (+ (float-time) 1.0))
                           (tmr (run-at-time 1.0 nil #'ecef--apply-frame-restore frame t)))
                      (push (cons frame (list tw th 4 deadline tmr))
                            ecef--pending-frame-restores))))))
            (unless keep-windows
              (ignore-errors (set-window-configuration config)))
            (force-mode-line-update)
            (ecef--schedule-place))
        (ecef--exwm-unset-fullscreen)
        (ecef--ewm-set-fullscreen nil)
        (when (derived-mode-p 'ewm-surface-mode)
          (ecef--ewm-sync-intercept-keys))
        (ecef--toplevel-fullscreen-sync-hook)))))

(defun ecef--exit-fullscreen (&optional keep-windows)
  "Exit HTML5 fullscreen and restore Emacs/WM state if active.
KEEP-WINDOWS is passed to `ecef--restore-fullscreen'."
  (when ecef--fullscreen-state
    (when ecef--id
      (ignore-errors
        (ecef--eval-js
         ecef--id
         "if (document.fullscreenElement) document.exitFullscreen().catch(function(){});")))
    (ecef--restore-fullscreen keep-windows)))

(defun ecef-exit-fullscreen ()
  "Exit HTML5 fullscreen if active in the current buffer."
  (interactive)
  (ecef--exit-fullscreen))

(defun ecef--handle-fullscreen (enter)
  "Enter (non-nil ENTER) or leave fullscreen for the current view."
  (if enter
      (if ecef--toplevel
          (unless ecef--fullscreen-state
            (setq ecef--fullscreen-state 'toplevel)
            (ecef--exwm-set-fullscreen)
            (ecef--ewm-set-fullscreen t)
            (when (derived-mode-p 'ewm-surface-mode)
              (ecef--ewm-sync-intercept-keys))
            (ecef--toplevel-fullscreen-sync-hook))
        (let ((win (get-buffer-window (current-buffer) 'visible)))
          (when (and (window-live-p win) (not ecef--fullscreen-state))
            (let* ((frame (window-frame win))
                   (pending (cdr (assq frame ecef--pending-frame-restores)))
                   (text-size (cond
                               (pending (cons (nth 0 pending) (nth 1 pending)))
                               ((display-graphic-p frame)
                                (cons (frame-text-width frame)
                                      (frame-text-height frame)))))
                   (params (mapcar (lambda (k) (cons k (frame-parameter frame k)))
                                   '(fullscreen width height left top
                                     menu-bar-lines tool-bar-lines tab-bar-lines
                                     left-fringe right-fringe
                                     internal-border-width
                                     vertical-scroll-bars horizontal-scroll-bars))))
              (setq ecef--fullscreen-state
                    (list frame (current-window-configuration frame) params
                          (local-variable-p 'mode-line-format) mode-line-format
                          text-size))
              (ecef--cancel-frame-restore frame)
              (ignore-errors (delete-other-windows win))
              (setq-local mode-line-format nil)
              ;; Zero `internal-border-width' as well as bars/fringes so
              ;; `frame-inner-width'/`frame-inner-height' cover the entire
              ;; display with no 1px Emacs frame border strip around the view.
              (ignore-errors
                (modify-frame-parameters
                 frame '((fullscreen . fullboth) (menu-bar-lines . 0)
                         (tool-bar-lines . 0) (tab-bar-lines . 0)
                         (left-fringe . 0) (right-fringe . 0)
                         (internal-border-width . 0)
                         (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil))))
              (force-mode-line-update)
              (ecef--schedule-place)))))
    (ecef--restore-fullscreen)))

;;;; View Placement, Frame Evacuation, and Lifecycle Hooks

(defun ecef--frame-xids (frame)
  "Return (WINDOW-XID . OUTER-XID) for X11 FRAME, or nil."
  (when (and (frame-live-p frame) (eq (window-system frame) 'x))
    (let ((win (frame-parameter frame 'window-id))
          (outer (frame-parameter frame 'outer-window-id)))
      (when (stringp win)
        (cons (string-to-number win)
              (string-to-number (if (stringp outer) outer win)))))))

(defun ecef--skip-buffer-p (_window buffer _bury-or-kill)
  "Return non-nil if BUFFER is a visible `ecef-mode' buffer."
  (and (buffer-live-p buffer)
       (eq (buffer-local-value 'major-mode buffer) 'ecef-mode)
       (get-buffer-window buffer 'visible)))

(defun ecef--evict-window (window keeper)
  "Switch WINDOW away from its `ecef-mode' buffer.
Prefer WINDOW's previous buffer, or KEEPER's previous buffer if
WINDOW was freshly split."
  (let* ((buf (window-buffer window))
         (switch-to-prev-buffer-skip #'ecef--skip-buffer-p)
         (usable (lambda (b)
                   (and (buffer-live-p b)
                        (not (eq b buf))
                        (not (string-prefix-p " " (buffer-name b)))
                        (not (minibufferp b))
                        (not (ecef--skip-buffer-p nil b nil))))))
    (unless (window-dedicated-p window)
      (let ((from-keeper (and (null (window-prev-buffers window))
                              (seq-find usable
                                        (mapcar #'car (window-prev-buffers keeper))))))
        (if from-keeper
            (set-window-buffer window from-keeper)
          (switch-to-prev-buffer window)))
      (when (eq (window-buffer window) buf)
        (let ((other (seq-find usable (buffer-list (window-frame window)))))
          (when other
            (set-window-buffer window other)))))))

(defun ecef--hide-view ()
  "Hide the current buffer's view if it is shown."
  (when ecef--insert
    (ecef--set-buffer-focus (current-buffer) nil))
  (ecef--exit-fullscreen t)
  (when ecef--shown
    (setq ecef--shown nil)
    (when ecef--id
      (ecef--send ecef--id ecef--cmd-set-visible (list :visible :false)))))

(defun ecef--place-view (&optional wins)
  "Show, reparent, resize, or hide the current buffer's view.
Optional WINS is a precomputed visible window list for the current buffer."
  (when (and ecef--id (not ecef--toplevel))
    (let ((wins (or wins (get-buffer-window-list (current-buffer) 'nomini 'visible)))
          (sel (selected-window))
          (win nil)
          (multi nil))
      (dolist (w wins)
        (when (eq (window-system (window-frame w)) 'x)
          (when win (setq multi t))
          (when (or (null win)
                    (eq w sel)
                    (and (eq w ecef--window) (not (eq win sel))))
            (setq win w))))
      (if (null win)
          (progn
            (setq ecef--window nil)
            (ecef--hide-view))
        (when multi
          (dolist (w wins)
            (when (and (not (eq w win))
                       (eq (window-system (window-frame w)) 'x))
              (ecef--evict-window w win))))
        (setq ecef--window win)
        (let* ((frame (window-frame win))
               (xids (ecef--frame-xids frame)))
          (when xids
            (unless (eq frame ecef--frame)
              (ecef--send ecef--id ecef--cmd-reparent
                         (list :parent (car xids) :outer (cdr xids))
                         0 ecef--flag-essential)
              (setq ecef--frame frame
                    ecef--geometry nil))
            (let* ((full-reparent
                    (and (consp ecef--fullscreen-state)
                         (eq (car ecef--fullscreen-state) frame)
                         (not (minibuffer-window-active-p
                               (minibuffer-window frame)))))
                   (edges (if full-reparent
                              (list 0 0 (frame-inner-width frame)
                                    (frame-inner-height frame))
                            (window-inside-pixel-edges win)))
                   (scale (ecef--frame-scale frame)))
              (unless (equal edges ecef--geometry)
                (setq ecef--geometry edges)
                (ecef--send ecef--id ecef--cmd-resize
                           (list :x (nth 0 edges)
                                 :y (nth 1 edges)
                                 :w (max 1 (- (nth 2 edges) (nth 0 edges)))
                                 :h (max 1 (- (nth 3 edges) (nth 1 edges)))
                                 :scale scale))))
            (unless ecef--shown
              (setq ecef--shown t)
              (ecef--send ecef--id ecef--cmd-set-visible (list :visible t)))))))))

(defun ecef--ewm-sync-visibility ()
  "Sync `ECEF_CMD_SET_VISIBLE' for EWM Wayland `ecef-page-mode' buffers.
Show newly visible surfaces before hiding obscured ones."
  (when (ecef--ewm-p)
    (let (hide-bufs disp-bufs)
      (maphash (lambda (_id buf)
                 (when (buffer-live-p buf)
                   (with-current-buffer buf
                     (when (and ecef--id ecef--toplevel
                                (derived-mode-p 'ewm-surface-mode))
                       (if (get-buffer-window buf 'visible)
                           (progn
                             (when ecef--disposition
                               (push buf disp-bufs))
                             (unless ecef--shown
                               (setq ecef--shown t)
                               (ecef--send ecef--id ecef--cmd-set-visible
                                           (list :visible t))))
                         (when ecef--shown
                           (push buf hide-bufs)))))))
               ecef--views)
      (dolist (buf (nreverse disp-bufs))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and ecef--disposition (get-buffer-window buf 'visible))
              (ecef--toplevel-apply-disposition #'ecef--ewm-sync-visibility)))))
      (dolist (buf (nreverse hide-bufs))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and ecef--id ecef--toplevel
                       (derived-mode-p 'ewm-surface-mode)
                       (not (get-buffer-window buf 'visible)))
              (ecef--hide-view))))))))

(defun ecef--exwm-sync-visibility ()
  "Sync `ecef--shown' with visible Emacs windows for paired EXWM views."
  (when (bound-and-true-p exwm--connection)
    (maphash (lambda (_id buf)
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (when (and ecef--id ecef--toplevel
                              (derived-mode-p 'exwm-mode)
                              (bound-and-true-p ecef-page-mode))
                     (setq ecef--shown
                           (and (get-buffer-window buf 'visible) t))))))
             ecef--views)))

(defun ecef--place-all ()
  "Update placement and visibility state for all live `ecef' views.
Show and position visible views before hiding obscured ones so tab
switches do not expose an unmapped frame flash."
  (when (timerp ecef--place-timer)
    (cancel-timer ecef--place-timer))
  (setq ecef--place-timer nil)
  (ecef--ewm-sync-visibility)
  (ecef--exwm-sync-visibility)
  (let (hide-bufs)
    (maphash (lambda (_id buf)
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (when (and ecef--id (not ecef--toplevel))
                     (let ((wins (get-buffer-window-list buf 'nomini 'visible)))
                       (if (cl-some (lambda (w)
                                      (eq (window-system (window-frame w)) 'x))
                                    wins)
                           (with-demoted-errors "ecef place: %S"
                             (ecef--place-view wins))
                         (push buf hide-bufs)))))))
             ecef--views)
    (dolist (buf (nreverse hide-bufs))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (and ecef--id (not ecef--toplevel))
            (with-demoted-errors "ecef place: %S"
              (ecef--place-view))))))))

(defun ecef--schedule-place ()
  "Schedule a single zero-delay placement pass."
  (unless (timerp ecef--place-timer)
    (setq ecef--place-timer (run-at-time 0 nil #'ecef--place-all))))

(defun ecef--window-state-change (&rest _)
  "Unfocus if focus left the focused view, and schedule view placement."
  (cond
   ((and ecef--focused-buffer (not (buffer-live-p ecef--focused-buffer)))
    (setq ecef--focused-buffer nil))
   ((and ecef--focused-buffer
         (not (eq (window-buffer (selected-window)) ecef--focused-buffer))
         (not (buffer-local-value 'ecef--toplevel ecef--focused-buffer)))
    (ecef--set-buffer-focus ecef--focused-buffer nil)))
  (dolist (b ecef--buffers)
    (when (and (buffer-live-p b)
               (buffer-local-value 'ecef--ewm-insert b)
               (not (eq (window-buffer (selected-window)) b)))
      (ecef--set-buffer-focus b nil)))
  (ecef--schedule-place))

(defun ecef--focus-change ()
  "Unfocus the active reparented `ecef' view if focus left its frame or window."
  (cond
   ((and ecef--focused-buffer (not (buffer-live-p ecef--focused-buffer)))
    (setq ecef--focused-buffer nil))
   ((and ecef--focused-buffer
         (not (buffer-local-value 'ecef--toplevel ecef--focused-buffer)))
    (let ((frame (buffer-local-value 'ecef--frame ecef--focused-buffer))
          (win (buffer-local-value 'ecef--window ecef--focused-buffer)))
      (when (or (not (frame-live-p frame))
                (not (eq frame (selected-frame)))
                (not (eq (window-buffer (selected-window)) ecef--focused-buffer))
                (and (window-live-p win) (not (eq win (selected-window)))))
        (ecef--set-buffer-focus ecef--focused-buffer nil))))))

(defun ecef--drain-xim-key-release (frame)
  "Let an in-flight key release finish XIM sync before FRAME is destroyed.
When `delete-frame' runs from the keyboard (e.g. `C-x 5 0') under an XIM
server such as fcitx5, waiting for view evacuation can push `XDestroyIC'
into the key-release window and wedge Emacs's XIM connection if
`XIM_DESTROY_IC' races `XIM_SYNC_REPLY'.  Wait briefly for the held key to
be released and drain one event-loop turn first.
See docs/DECISIONS.md; can be dropped if Emacs fixes the XIM `XDestroyIC' /
`XIM_SYNC_REPLY' race upstream."
  (when (and (eq (window-system frame) 'x)
             (getenv "XMODIFIERS")
             (not (string-empty-p (getenv "XMODIFIERS")))
             (or (characterp last-input-event) (symbolp last-input-event))
             (fboundp 'ecef-module-x-keymap))
    (let* ((disp (frame-parameter frame 'display))
           (k0 (ecef-module-x-keymap disp))
           (deadline (+ (float-time) 0.15)))
      (while (and k0 (equal (ecef-module-x-keymap disp) k0)
                  (< (float-time) deadline))
        (accept-process-output nil 0.005))
      (accept-process-output nil 0.005))))

(defun ecef--delete-frame (frame)
  "Evacuate all views parented to FRAME before FRAME is destroyed."
  (let ((serials nil))
    (maphash (lambda (_id buf)
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (when (and ecef--id (not ecef--toplevel) (eq ecef--frame frame))
                     (with-demoted-errors "ecef delete-frame: %S"
                       (ecef--hide-view)
                       (let ((serial ecef--next-serial))
                         (setq ecef--next-serial (1+ ecef--next-serial))
                         (push serial serials)
                         (ecef--send ecef--id ecef--cmd-reparent
                                    (list :parent 0 :outer 0)
                                    serial ecef--flag-essential))
                       (setq ecef--frame nil
                             ecef--geometry nil))))))
             ecef--views)
    (when ecef--pending-destroy-evacs
      (let ((keep nil))
        (dolist (entry ecef--pending-destroy-evacs)
          (let ((f (car entry))
                (s (cdr entry)))
            (cond
             ((eq f frame)
              (push s serials))
             ((frame-live-p f)
              (push entry keep)))))
        (setq ecef--pending-destroy-evacs (nreverse keep))))
    ;; Wait briefly for the host to hide and reparent the view(s) to root on
    ;; the X server before Emacs destroys FRAME's X11 window.
    (when (and serials ecef--host-ready (process-live-p ecef--pipe-process))
      (let ((ecef--pending-evac-serials serials)
            (deadline (+ (float-time) 0.25)))
        (while (and ecef--pending-evac-serials
                    ecef--host-ready
                    (process-live-p ecef--pipe-process)
                    (< (float-time) deadline))
          (accept-process-output ecef--pipe-process 0.02 nil t)))
      (ecef--drain-xim-key-release frame))
    (when (and (zerop (hash-table-count ecef--views))
               (null ecef--pending-destroy-evacs))
      (remove-hook 'delete-frame-functions #'ecef--delete-frame))))

(defun ecef--install-hooks ()
  "Install global window and frame hooks."
  (add-hook 'window-state-change-functions #'ecef--window-state-change)
  (add-hook 'window-size-change-functions #'ecef--on-frame-size-change)
  (add-hook 'delete-frame-functions #'ecef--delete-frame)
  (add-function :after after-focus-change-function #'ecef--focus-change))

(defun ecef--remove-hooks ()
  "Remove global window and frame hooks."
  (remove-hook 'window-state-change-functions #'ecef--window-state-change)
  (remove-hook 'window-size-change-functions #'ecef--on-frame-size-change)
  (when (null ecef--pending-destroy-evacs)
    (remove-hook 'delete-frame-functions #'ecef--delete-frame))
  (remove-function after-focus-change-function #'ecef--focus-change)
  (dolist (cell (copy-sequence ecef--pending-frame-restores))
    (ecef--cancel-frame-restore (car cell)))
  (when (timerp ecef--place-timer)
    (cancel-timer ecef--place-timer)
    (setq ecef--place-timer nil)))

(defun ecef--detach-to-staging ()
  "Move the current buffer's top-level view into a staging buffer for re-pairing."
  (let ((old (current-buffer))
        (key ecef--pair-key)
        (staging (generate-new-buffer " *ecef-pending*")))
    (ecef--transfer-view-state old staging)
    (with-current-buffer staging
      (setq ecef--recovering t
            ecef--pair-key key))
    (setq ecef--id nil
          ecef--insert nil)
    (when (eq ecef--focused-buffer old)
      (setq ecef--focused-buffer nil))
    (when (and key (eq (gethash key ecef--pending-views) old))
      (puthash key staging ecef--pending-views))))

(defun ecef--kill-buffer ()
  "Destroy the current buffer's view when killed, or detach on host crash."
  (ecef--cancel-modal-for-buffer (current-buffer))
  (ecef--restore-fullscreen t)
  (ecef--pair-drop ecef--pending-wm-buffers ecef--pair-key (current-buffer))
  (if (and ecef--toplevel ecef--id (not ecef--closing)
           (not (string-prefix-p " *ecef-pending*" (buffer-name))))
      (ecef--detach-to-staging)
    (ecef--pair-drop ecef--pending-views ecef--pair-key (current-buffer))
    (when (or ecef--insert (eq ecef--focused-buffer (current-buffer)))
      (ignore-errors
        (ecef--set-buffer-focus (current-buffer) nil)))
    (when ecef--id
      (let ((id ecef--id))
        (setq ecef--id nil)
        (remhash id ecef--views)
        (when (eq ecef--isearch-id id)
          (setq ecef--isearch-id nil))
        (when (and ecef--shown (not ecef--toplevel))
          (setq ecef--shown nil)
          (ignore-errors
            (ecef--send id ecef--cmd-set-visible (list :visible :false))))
        (when (and (not ecef--toplevel) ecef--frame (frame-live-p ecef--frame)
                   ecef--host-ready)
          (let ((serial ecef--next-serial))
            (setq ecef--next-serial (1+ ecef--next-serial))
            (push (cons ecef--frame serial) ecef--pending-destroy-evacs)
            (unless (ignore-errors
                      (ecef--send id ecef--cmd-reparent
                                  (list :parent 0 :outer 0)
                                  serial ecef--flag-essential))
              (setq ecef--pending-destroy-evacs
                    (cl-delete serial ecef--pending-destroy-evacs :key #'cdr)))))
        (ignore-errors
          (ecef--send id ecef--cmd-destroy-view nil 0 ecef--flag-essential)))))
  (setq ecef--buffers (delq (current-buffer) ecef--buffers))
  (when (eq ecef--focused-buffer (current-buffer))
    (setq ecef--focused-buffer nil))
  (ecef--fail-js-callbacks "view closed" (current-buffer))
  (ecef--fail-print-callbacks (current-buffer))
  (when (derived-mode-p 'ewm-surface-mode)
    (setq ecef--ewm-insert nil)
    (ecef--ewm-sync-intercept-keys))
  (when (= (hash-table-count ecef--views) 0)
    (ecef--remove-hooks)))

;;;; Downloads

(defun ecef--download-directory ()
  "Return the directory where downloads are saved by default."
  (let ((dir (or ecef-download-directory (bound-and-true-p eww-download-directory))))
    (file-name-as-directory
     (expand-file-name
      (or (cond ((functionp dir) (ignore-errors (funcall dir)))
                ((stringp dir) dir))
          "~/Downloads/")))))

(defun ecef--download-action (view-id dl-id action &optional path)
  "Send `DOWNLOAD_ACTION' for VIEW-ID and DL-ID with ACTION and optional PATH."
  (let ((plist (list :id dl-id :action action)))
    (when (and (stringp path) (not (string-empty-p path)))
      (setq plist (plist-put plist :path path)))
    (ecef--send view-id ecef--cmd-download-action plist 0 ecef--flag-essential)))

(defun ecef-download-cancel (id)
  "Cancel the active download with numeric ID."
  (interactive
   (let* ((active (seq-filter (lambda (cell)
                                (memq (plist-get (cdr cell) :state)
                                      '(prompt downloading merging)))
                              ecef--downloads))
          (choices (mapcar (lambda (cell)
                             (cons (format "%d: %s" (car cell)
                                           (plist-get (cdr cell) :filename))
                                   (car cell)))
                           active)))
     (unless choices
       (user-error "No active downloads"))
     (list (cdr (assoc (completing-read "Cancel download: " choices nil t)
                       choices)))))
  (when-let* ((d (alist-get id ecef--downloads))
              ((memq (plist-get d :state) '(prompt downloading merging))))
    (plist-put d :state 'cancelled)
    (when-let* ((proc (plist-get d :ffmpeg-proc)))
      (when (process-live-p proc)
        (delete-process proc))
      (plist-put d :ffmpeg-proc nil))
    (when-let* ((tdir (plist-get d :temp-dir)))
      (ecef--media-remove-temp-dir tdir)
      (plist-put d :temp-dir nil))
    (when-let* ((staged (plist-get d :staged-path)))
      (ecef--media-remove-staged-file staged)
      (plist-put d :staged-path nil))
    (ecef--prune-downloads)
    (ecef--download-action (plist-get d :view) id "cancel")
    (force-mode-line-update t)))

(defun ecef--download-path-in-use-p (path)
  "Return non-nil if an active download is already targeting PATH."
  (seq-some (lambda (cell)
              (let ((d (cdr cell)))
                (and (memq (plist-get d :state) '(prompt downloading merging))
                     (equal (plist-get d :path) path))))
            ecef--downloads))

(defun ecef--download-unique-path (filename &optional directory)
  "Return a non-clobbering path for FILENAME inside DIRECTORY.
DIRECTORY defaults to `ecef--download-directory'."
  (let* ((dir (file-name-as-directory
               (expand-file-name (or directory (ecef--download-directory)))))
         (raw (file-name-nondirectory (or filename "")))
         (name (if (string-empty-p raw) "download" raw))
         (ext (file-name-extension name t))
         (base (if ext (file-name-sans-extension name) name))
         (cand (expand-file-name name dir))
         (n 1))
    (while (or (file-exists-p cand)
               (file-symlink-p cand)
               (ecef--download-path-in-use-p cand))
      (setq cand (expand-file-name (format "%s-%d%s" base n (or ext "")) dir)
            n (1+ n)))
    cand))

(defun ecef--download-select-action (url filename)
  "Return the download action function matching URL or FILENAME.
Searches `ecef-download-action-alist' in order and falls back to
`ecef-download-default'."
  (or (catch 'found
        (dolist (entry ecef-download-action-alist)
          (let ((re (car entry))
                (fn (cdr entry)))
            (when (and (stringp re)
                       (functionp fn)
                       (or (string-match-p re filename)
                           (string-match-p re url)))
              (throw 'found fn)))))
      #'ecef-download-default))

(defun ecef-download-default (url filename view-id dl-id)
  "Interactively prompt for a destination path for download DL-ID.
URL, FILENAME, and VIEW-ID identify the requested download."
  (ignore url)
  (let ((rec (alist-get dl-id ecef--downloads))
        (buf (or (gethash view-id ecef--views) (current-buffer))))
    (ecef--ui-enqueue
     (lambda ()
       (ecef--with-ui-focus
        buf
        (lambda ()
          (let* ((f (read-file-name
                     (format "Save %s as: " filename)
                     (ecef--download-directory)
                     nil nil filename))
                 (exp (expand-file-name f)))
            (if (or (directory-name-p f)
                    (file-directory-p exp))
                (expand-file-name filename exp)
              exp)))
        (lambda (dest)
          (if (and (stringp dest) (not (string-empty-p dest)))
              (progn
                (when rec
                  (plist-put rec :path dest)
                  (plist-put rec :state 'downloading)
                  (ecef--downloads-touch))
                (ecef--download-action view-id dl-id "accept" dest)
                (force-mode-line-update t))
            (when rec
              (plist-put rec :state 'cancelled)
              (ecef--prune-downloads))
            (ecef--download-action view-id dl-id "cancel"))))
       (when (buffer-live-p buf)
         (with-current-buffer buf (force-mode-line-update)))))))

(defun ecef-download-save (url filename view-id dl-id)
  "Auto-save download DL-ID into `ecef-download-directory' without prompting.
URL, FILENAME, and VIEW-ID identify the requested download.
Appends a numeric suffix when the destination already exists or is
targeted by another active download.  Returns the chosen path."
  (ignore url)
  (let* ((dest (ecef--download-unique-path filename))
         (dir (file-name-directory dest))
         (rec (alist-get dl-id ecef--downloads)))
    (unless (file-directory-p dir)
      (make-directory dir t))
    (when rec
      (plist-put rec :path dest)
      (plist-put rec :state 'downloading)
      (ecef--downloads-touch))
    (ecef--download-action view-id dl-id "accept" dest)
    (force-mode-line-update t)
    dest))

(defun ecef--download-open-file (path)
  "Open completed download PATH in Emacs or via an external handler."
  (when (and (stringp path) (not (string-empty-p path)))
    (let* ((ext (file-name-extension path))
           (mime (and ext (progn (require 'mailcap)
                                 (mailcap-extension-to-mime ext)))))
      (cond
       ((or (null mime)
            (string-prefix-p "text/" mime)
            (string-prefix-p "image/" mime)
            (member mime '("application/pdf"
                           "application/json"
                           "application/xml"
                           "application/javascript"
                           "application/x-elisp")))
        (find-file path))
       ((or (fboundp 'browse-url-xdg-open)
            (and (require 'browse-url nil t)
                 (fboundp 'browse-url-xdg-open)))
        (browse-url-xdg-open path))
       (t
        (find-file path))))))

(defun ecef-download-open (url filename view-id dl-id)
  "Auto-save download DL-ID and open it when completed.
URL, FILENAME, and VIEW-ID identify the requested download.
Returns the chosen destination path."
  (let ((dest (ecef-download-save url filename view-id dl-id))
        (rec (alist-get dl-id ecef--downloads)))
    (when rec
      (plist-put rec :on-complete #'ecef--download-open-file))
    dest))

(defun ecef--view-has-active-downloads-p (view-id)
  "Return non-nil if VIEW-ID has any active download in `ecef--downloads'."
  (and view-id
       (seq-some (lambda (cell)
                   (let ((d (cdr cell)))
                     (and (eql (plist-get d :view) view-id)
                          (memq (plist-get d :state) '(prompt downloading merging)))))
                 ecef--downloads)))

(defun ecef--maybe-finish-pending-close (view-id)
  "Finish a deferred popup close for VIEW-ID once its downloads settle."
  (let ((vbuf (gethash view-id ecef--views)))
    (when (and (buffer-live-p vbuf)
               (buffer-local-value 'ecef--pending-close vbuf)
               (not (ecef--view-has-active-downloads-p view-id)))
      (run-at-time 0 nil #'ecef--handle-close-requested vbuf))))

(defun ecef--downloads-touch ()
  "Bump `ecef--downloads-gen' so cached mode-line strings and UI refresh."
  (setq ecef--downloads-gen (1+ ecef--downloads-gen))
  (when (fboundp 'ecef--downloads-refresh)
    (ecef--downloads-refresh)))

(defun ecef--prune-downloads ()
  "Keep active downloads and at most `ecef--downloads-max-completed' terminal ones."
  (let ((term-count 0)
        (kept nil))
    (dolist (cell ecef--downloads)
      (if (memq (plist-get (cdr cell) :state) '(prompt downloading merging))
          (push cell kept)
        (when (< term-count ecef--downloads-max-completed)
          (setq term-count (1+ term-count))
          (push cell kept))))
    (setq ecef--downloads (nreverse kept)))
  (ecef--downloads-touch))

(defun ecef--handle-download (view-id data)
  "Handle `ECEF_EVT_DOWNLOAD' DATA for VIEW-ID."
  (let* ((dl-id (plist-get data :id))
         (state (or (plist-get data :state) ""))
         (entry (alist-get dl-id ecef--downloads)))
    (pcase state
      ("requested"
       (let* ((raw (or (plist-get data :filename)
                       (and (stringp (plist-get data :path))
                            (file-name-nondirectory (plist-get data :path)))
                       "download"))
              (name (if (string-empty-p raw) "download" raw))
              (url (or (plist-get data :url) ""))
              (page-url (plist-get data :page_url))
              (total (or (plist-get data :total) 0))
              (rec (list :id dl-id :view view-id :url url :filename name
                         :state 'prompt :received 0 :total total))
              (action (ecef--download-select-action url name))
              (vbuf (gethash view-id ecef--views)))
         (when (buffer-live-p vbuf)
           (with-current-buffer vbuf
             (cond
              ((and (stringp page-url)
                    (not (string-empty-p page-url))
                    (not (equal page-url "about:blank")))
               (when (equal ecef--url url)
                 (setq ecef--url page-url)
                 (force-mode-line-update)))
              ((and (not (equal ecef--url "about:blank"))
                    (string-empty-p ecef--title)
                    (not ecef--history-back)
                    (not ecef--history-forward))
               ;; WHY: Initial navigation of a fresh buffer became a download
               ;; without committing any document (e.g. `F' on an attachment
               ;; link); auto-close the blank buffer once the download settles,
               ;; matching Chrome's behavior for download-only tabs.
               (setq ecef--pending-close t)))))
         (push (cons dl-id rec) ecef--downloads)
         (ecef--downloads-touch)
         (condition-case err
             (funcall action url name view-id dl-id)
           (error
            (when (eq (plist-get rec :state) 'prompt)
              (plist-put rec :state 'cancelled)
              (ecef--prune-downloads)
              (ecef--download-action view-id dl-id "cancel")
              (ecef--maybe-finish-pending-close view-id))
            (message "ecef: download action error: %s"
                     (error-message-string err))))))
      ("progress"
       (unless entry
         (let* ((path (plist-get data :path))
                (raw (or (plist-get data :filename)
                         (and (stringp path) (file-name-nondirectory path))
                         "download"))
                (name (if (string-empty-p raw) "download" raw)))
           (setq entry (list :id dl-id :view view-id
                             :url (or (plist-get data :url) "")
                             :filename name
                             :path path
                             :kind (plist-get data :kind)
                             :state 'downloading
                             :received 0
                             :total (or (plist-get data :total) 0)))
           (push (cons dl-id entry) ecef--downloads)))
       (when entry
         (plist-put entry :state 'downloading)
         (when-let* ((k (plist-get data :kind)))
           (plist-put entry :kind k))
         (when-let* ((p (plist-get data :path)))
           (unless (string-empty-p p) (plist-put entry :path p)))
         (when-let* ((td (plist-get data :temp_dir)))
           (unless (string-empty-p td) (plist-put entry :temp-dir td)))
         (when-let* ((sd (plist-get data :segments_done)))
           (plist-put entry :segments-done sd))
         (when-let* ((st (plist-get data :segments_total)))
           (plist-put entry :segments-total st))
         (when-let* ((sp (plist-get data :speed)))
           (plist-put entry :speed sp))
         (plist-put entry :received (or (plist-get data :received) 0))
         (plist-put entry :total (or (plist-get data :total) 0))
         (ecef--downloads-touch)
         (force-mode-line-update t)))
      ("fetched"
       (unless entry
         (let* ((path (plist-get data :path))
                (name (or (plist-get data :filename)
                          (and (stringp path) (file-name-nondirectory path))
                          "download")))
           (setq entry (list :id dl-id :view view-id
                             :url (or (plist-get data :url) "")
                             :filename name :path path
                             :kind (plist-get data :kind)
                             :state 'downloading))
           (push (cons dl-id entry) ecef--downloads)))
       (when entry
         (when-let* ((sd (plist-get data :segments_done)))
           (plist-put entry :segments-done sd))
         (when-let* ((st (plist-get data :segments_total)))
           (plist-put entry :segments-total st))
         (when-let* ((rec (plist-get data :received)))
           (plist-put entry :received rec))
         (ecef--media-start-ffmpeg-merge entry data)))
      ("completed"
       (let ((path (or (plist-get data :path) (and entry (plist-get entry :path))))
             (on-complete (and entry (plist-get entry :on-complete))))
         (when entry
           (plist-put entry :state 'completed)
           (plist-put entry :on-complete nil)
           (when path (plist-put entry :path path)))
         (ecef--prune-downloads)
         (force-mode-line-update t)
         (message "ecef: downloaded %s" (or path (format "#%s" dl-id)))
         (when (and (functionp on-complete)
                    (stringp path)
                    (not (string-empty-p path)))
           (ecef--ui-enqueue
            (lambda ()
              (funcall on-complete path))))
         (ecef--maybe-finish-pending-close view-id)))
      ((or "cancelled" "interrupted" "failed")
       (unless entry
         (when (equal state "failed")
           (let* ((path (plist-get data :path))
                  (name (or (plist-get data :filename)
                            (and (stringp path) (file-name-nondirectory path))
                            "download")))
             (setq entry (list :id dl-id :view view-id
                               :url (or (plist-get data :url) "")
                               :filename name :path path
                               :kind (plist-get data :kind)
                               :state 'failed))
             (push (cons dl-id entry) ecef--downloads))))
       (let ((err-msg (plist-get data :error)))
         (when entry
           (plist-put entry :state (intern state))
           (plist-put entry :on-complete nil)
           (when (and (stringp err-msg) (not (string-empty-p err-msg)))
             (plist-put entry :error err-msg)))
         (ecef--prune-downloads)
         (force-mode-line-update t)
         (if (and (stringp err-msg) (not (string-empty-p err-msg)))
             (message "ecef: download %s (%s): %s"
                      state (or (and entry (plist-get entry :filename)) dl-id) err-msg)
           (message "ecef: download %s (%s)"
                    state (or (and entry (plist-get entry :filename)) dl-id)))
         (ecef--maybe-finish-pending-close view-id))))))

;;;; UI Request Handling (Permissions, JS Dialogs, File Chooser, Auth, Cert, Screen Share, Context Menu)

(defvar ecef--ui-dismissed nil
  "Non-nil when the active UI prompt was dismissed via quit or error.")

(defun ecef--ui-reply (view-id serial accepted &optional value)
  "Send `UI_REPLY' for VIEW-ID and SERIAL with ACCEPTED and optional VALUE."
  (let ((plist (list :accepted (ecef--json-bool accepted))))
    (when (not (null value))
      (setq plist (plist-put plist :value value)))
    (when (and (not accepted) ecef--ui-dismissed)
      (setq plist (plist-put plist :reset t)))
    (ecef--send view-id ecef--cmd-ui-reply plist serial ecef--flag-essential)))

(defun ecef--ui-schedule-drain (delay)
  "Schedule `ecef--ui-drain' after DELAY seconds unless already scheduled.
WHY: Multiple prompts arriving while a minibuffer or `accept-process-output'
is active share a single timer instead of spawning N parallel polling timers."
  (unless (timerp ecef--ui-drain-timer)
    (setq ecef--ui-drain-timer
          (run-at-time delay nil #'ecef--ui-drain))))

(defun ecef--ui-enqueue (thunk)
  "Enqueue THUNK to run sequentially outside the process filter."
  (setq ecef--ui-queue (nconc ecef--ui-queue (list thunk)))
  (unless ecef--ui-asking
    (ecef--ui-schedule-drain 0)))

(defun ecef--ui-ask (view-id serial buf fn)
  "Queue UI prompt FN for VIEW-ID and SERIAL in BUF.
FN is called outside the process filter with BUF current and must
return a cons (ACCEPTED . VALUE).  On quit, error, or dead buffer,
a denial reply is always sent."
  (if (not (buffer-live-p buf))
      (ecef--ui-reply view-id serial nil)
    (ecef--ui-enqueue
     (lambda () (ecef--ui-run-one view-id serial buf fn)))))

(defun ecef--in-accept-process-output-p ()
  "Return non-nil if `accept-process-output' is active on the call stack.
WHY: Ordinary timers fire inside any package's `accept-process-output' loop
\(e.g. eglot, magit, `server-process-filter'), which would park that filter
until the user answers a browser modal prompt.  Deferring UI prompts while
`accept-process-output' is active keeps other packages responsive."
  (let ((found nil))
    (mapbacktrace
     (lambda (_evald fn _args _flags)
       (when (eq fn 'accept-process-output)
         (setq found t))))
    found))

(defun ecef--ui-drain ()
  "Run the next queued UI prompt.
Only blocking minibuffer prompts (permissions, JS dialogs, file/print/download
prompts, auth, certs, context menus, desktop-media, external-scheme confirm)
are queued in `ecef--ui-queue'; IPC events such as `JS_RESULT', `TITLE',
`URL', `LOAD_STATE', and `FIND_RESULT' are dispatched directly by
`ecef--pipe-filter' and are never delayed here."
  (when (timerp ecef--ui-drain-timer)
    (cancel-timer ecef--ui-drain-timer))
  (setq ecef--ui-drain-timer nil)
  (when (and (not ecef--ui-asking) ecef--ui-queue)
    (if (or (ecef--in-accept-process-output-p)
            (active-minibuffer-window))
        (ecef--ui-schedule-drain 0.05)
      (let ((thunk (pop ecef--ui-queue))
            (ecef--ui-asking t))
        (unwind-protect
            (funcall thunk)
          (when ecef--ui-queue
            (ecef--ui-schedule-drain 0)))))))

(defun ecef--with-ui-focus (buf prompt-fn reply-fn)
  "Run PROMPT-FN with focus returned from BUF, then restore focus and reply.
Insert mode is restored in BUF before REPLY-FN runs unless PROMPT-FN
signalled `quit' or more UI prompts are queued, so web APIs gated on
document focus (e.g. clipboard, pointer lock) see focus immediately."
  (let ((was-insert (or (and (buffer-live-p buf)
                             (buffer-local-value 'ecef--insert buf))
                        (eq ecef--ui-refocus buf)))
        (ewm-token nil)
        (quitted nil)
        (aborted nil)
        (res nil)
        (replied nil))
    (when (eq ecef--ui-refocus buf)
      (setq ecef--ui-refocus nil))
    (when (and was-insert (buffer-live-p buf)
               (buffer-local-value 'ecef--insert buf))
      (ecef--set-buffer-focus buf nil))
    (unwind-protect
        (let ((use-dialog-box nil))
          (when (and (ecef--ewm-p)
                     (fboundp 'ewm-keyboard-capture-begin-module))
            (setq ewm-token (ewm-keyboard-capture-begin-module "ecef-ui")))
          (setq res (condition-case nil
                        (funcall prompt-fn)
                      (quit
                       (setq quitted t
                             aborted t)
                       nil)
                      (error
                       (setq aborted t)
                       nil))))
      (when (and ewm-token (fboundp 'ewm-keyboard-capture-end-module))
        (ewm-keyboard-capture-end-module ewm-token))
      (when (ecef--ewm-p)
        ;; Timer-driven minibuffers bypass command-loop post-command-hook, so
        ;; sync EWM modal layout and command-loop capture explicitly on exit.
        (when (fboundp 'ewm-layout--on-post-command)
          (ewm-layout--on-post-command))
        (when (fboundp 'ewm-input--sync-keyboard-capture)
          (ewm-input--sync-keyboard-capture)))
      ;; WHY: Re-check `ecef--ui-refocus' after `prompt-fn' returns so prompts
      ;; that require insert focus upon acceptance (e.g. pointer-lock requested
      ;; from page mode when UI_REQUEST beats __ecef_focus_click) enter insert
      ;; mode before `reply-fn' sends `ECEF_CMD_UI_REPLY'.
      (let ((want-refocus (or was-insert (eq ecef--ui-refocus buf))))
        (when (eq ecef--ui-refocus buf)
          (setq ecef--ui-refocus nil))
        (when (and want-refocus (not quitted) (buffer-live-p buf)
                   (eq (window-buffer (selected-window)) buf))
          (if ecef--ui-queue
              (setq ecef--ui-refocus buf)
            (ecef--set-buffer-focus buf t))))
      (unless replied
        (setq replied t)
        (let ((ecef--ui-dismissed aborted))
          (ignore-errors (funcall reply-fn res)))))))

(defun ecef--ui-run-one (view-id serial buf fn)
  "Execute one UI prompt FN for VIEW-ID and SERIAL in BUF.
Guarantees `ecef--ui-reply' is always sent even on quit or error."
  (if (not (buffer-live-p buf))
      (ecef--ui-reply view-id serial nil)
    (ecef--with-ui-focus
     buf
     (lambda () (with-current-buffer buf (funcall fn)))
     (lambda (res) (ecef--ui-reply view-id serial (car res) (cdr res))))))

(defun ecef--ensure-permissions-loaded ()
  "Lazily load `ecef-permission-memory' from `ecef-permission-file' once."
  (when (and (not ecef--permissions-loaded)
             (stringp ecef-permission-file)
             (not (string-empty-p ecef-permission-file)))
    (setq ecef--permissions-loaded t)
    (when (file-readable-p ecef-permission-file)
      (condition-case err
          (let ((data (with-temp-buffer
                        (insert-file-contents ecef-permission-file)
                        (goto-char (point-min))
                        (read (current-buffer)))))
            (when (listp data)
              (let ((valid (seq-filter
                            (lambda (entry)
                              (and (consp entry)
                                   (consp (car entry))
                                   (stringp (caar entry))
                                   (stringp (cdar entry))
                                   (memq (cdr entry) '(allow deny))))
                            data)))
                (if (null ecef-permission-memory)
                    (setq ecef-permission-memory valid)
                  (dolist (entry valid)
                    (unless (assoc (car entry) ecef-permission-memory)
                      (push entry ecef-permission-memory)))))))
        (error
         (display-warning
          'ecef
          (format "Failed to read permissions from %s: %s"
                  ecef-permission-file (error-message-string err))
          :warning))))))

(defun ecef--permissions-save ()
  "Atomically persist `ecef-permission-memory' to `ecef-permission-file'."
  (when (and (stringp ecef-permission-file)
             (not (string-empty-p ecef-permission-file)))
    (condition-case err
        (let* ((target (expand-file-name ecef-permission-file))
               (dir (file-name-directory target)))
          (unless (file-directory-p dir)
            (make-directory dir t))
          (let ((tmp (make-temp-file (expand-file-name ".ecef-permissions-" dir))))
            (unwind-protect
                (let ((coding-system-for-write 'utf-8-unix)
                      (print-length nil)
                      (print-level nil))
                  (set-file-modes tmp #o600)
                  (with-temp-buffer
                    (insert ";; ecef saved site permissions -*- lisp-data -*-\n")
                    (prin1 ecef-permission-memory (current-buffer))
                    (insert "\n")
                    (write-region (point-min) (point-max) tmp nil 'silent))
                  (set-file-modes tmp #o600)
                  (rename-file tmp target t))
              (when (file-exists-p tmp)
                (ignore-errors (delete-file tmp))))))
      (error
       (display-warning
        'ecef
        (format "Failed to save permissions to %s: %s"
                ecef-permission-file (error-message-string err))
        :warning)))))

(defun ecef--permission-lookup (origin perm)
  "Return cached decision (`allow' or `deny') for ORIGIN and PERM, or nil.
Granting \"camera+mic\" also satisfies \"camera\" and \"mic\" for ORIGIN,
and granting both \"camera\" and \"mic\" satisfies \"camera+mic\"."
  (ecef--ensure-permissions-loaded)
  (let ((exact (assoc (cons origin perm) ecef-permission-memory)))
    (cond
     (exact (cdr exact))
     ((member perm '("camera" "mic"))
      (when (eq (cdr (assoc (cons origin "camera+mic") ecef-permission-memory))
                'allow)
        'allow))
     ((equal perm "camera+mic")
      (when (and (eq (cdr (assoc (cons origin "camera") ecef-permission-memory))
                     'allow)
                 (eq (cdr (assoc (cons origin "mic") ecef-permission-memory))
                     'allow))
        'allow)))))

(defun ecef--permission-remember (origin perm decision)
  "Store DECISION (`allow' or `deny') for ORIGIN and PERM.
Updates `ecef-permission-memory', clears redundant single-device
entries when \"camera+mic\" is granted, and persists to disk."
  (ecef--ensure-permissions-loaded)
  (when (and (eq decision 'allow) (equal perm "camera+mic"))
    (setq ecef-permission-memory
          (seq-remove (lambda (entry)
                        (and (consp (car entry))
                             (equal (caar entry) origin)
                             (member (cdar entry) '("camera" "mic"))))
                      ecef-permission-memory)))
  (let* ((key (cons origin perm))
         (cell (assoc key ecef-permission-memory)))
    (if cell
        (setcdr cell decision)
      (push (cons key decision) ecef-permission-memory)))
  (ecef--permissions-save))

(defun ecef--permission-prompt (buf origin perm)
  "Format the permission prompt string for BUF, ORIGIN, and PERM.
When BUF is not the buffer in the selected window, include BUF's name."
  (if (and (buffer-live-p buf)
           (not (eq buf (window-buffer (selected-window)))))
      (format "[Background tab %s] %s wants to use your %s. Allow? "
              (buffer-name buf) origin perm)
    (format "%s wants to use your %s. Allow? " origin perm)))

;;;###autoload
(defun ecef-clear-permissions (&optional origin)
  "Revoke cached permissions in `ecef-permission-memory'.
When ORIGIN is nil or empty, clear all cached permissions.  When
ORIGIN is a non-empty string, remove entries for ORIGIN (or whose
origin starts with ORIGIN if no exact match exists).  Interactively,
prompt for an origin with completion (empty input clears all), or
with prefix argument clear all cached permissions without prompting.
Return the number of revoked entries."
  (interactive
   (progn
     (ecef--ensure-permissions-loaded)
     (list
      (when (and ecef-permission-memory (not current-prefix-arg))
        (let* ((origins (delete-dups
                         (delq nil
                               (mapcar (lambda (entry)
                                         (and (consp (car entry)) (caar entry)))
                                       ecef-permission-memory))))
               (choice (completing-read
                        "Revoke permissions for origin (empty for all): "
                        origins nil nil)))
          (unless (string-empty-p choice) choice))))))
  (ecef--ensure-permissions-loaded)
  (let ((before (length ecef-permission-memory)))
    (cond
     ((or (null origin) (string-empty-p origin))
      (setq ecef-permission-memory nil))
     (t
      (let* ((has-exact
              (seq-some (lambda (entry)
                          (and (consp (car entry))
                               (equal (caar entry) origin)))
                        ecef-permission-memory))
             (pred (if has-exact
                       (lambda (orig) (equal orig origin))
                     (lambda (orig)
                       (and (stringp orig) (string-prefix-p origin orig))))))
        (setq ecef-permission-memory
              (seq-remove (lambda (entry)
                            (and (consp (car entry))
                                 (funcall pred (caar entry))))
                          ecef-permission-memory)))))
    (when (and (process-live-p ecef--pipe-process) (fboundp 'ecef-module-send))
      (ecef--send 0 ecef--cmd-clear-permissions
                 (if (and (stringp origin) (not (string-empty-p origin)))
                     (list :origin origin)
                   (make-hash-table))
                 0 ecef--flag-essential))
    (let ((removed (- before (length ecef-permission-memory))))
      (when (or (> removed 0)
                (and (or (null origin) (string-empty-p origin))
                     (stringp ecef-permission-file)
                     (file-exists-p ecef-permission-file)))
        (ecef--permissions-save))
      (cond
       ((zerop removed)
        (message "No cached ecef permissions%s"
                 (if (and (stringp origin) (not (string-empty-p origin)))
                     (format " for %s" origin)
                   "")))
       ((and (stringp origin) (not (string-empty-p origin)))
        (message "Cleared %d cached ecef permission%s for %s"
                 removed (if (= removed 1) "" "s") origin))
       (t
        (message "Cleared %d cached ecef permission%s"
                 removed (if (= removed 1) "" "s"))))
      removed)))

(defun ecef--site-settings-entries ()
  "Return `tabulated-list-entries' for `ecef-permission-memory'."
  (ecef--ensure-permissions-loaded)
  (let (rows)
    (dolist (entry ecef-permission-memory)
      (when (and (consp entry) (consp (car entry))
                 (stringp (caar entry)) (stringp (cdar entry)))
        (let ((origin (caar entry))
              (perm (cdar entry))
              (dec (format "%s" (cdr entry))))
          (push (list (cons origin perm) (vector origin perm dec)) rows))))
    (nreverse rows)))

(defvar ecef-site-settings-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "d") #'ecef-site-settings-revoke)
    (define-key map (kbd "D") #'ecef-site-settings-clear)
    (define-key map (kbd "g") #'ecef-site-settings-refresh)
    map)
  "Keymap for `ecef-site-settings-mode'.")

(define-derived-mode ecef-site-settings-mode tabulated-list-mode "ecef-sites"
  "Major mode for inspecting and revoking remembered `ecef' site permissions."
  (setq tabulated-list-format [("Origin" 40 t)
                               ("Permission" 16 t)
                               ("Decision" 10 t)]
        tabulated-list-padding 2
        tabulated-list-sort-key (cons "Origin" nil)
        tabulated-list-entries #'ecef--site-settings-entries)
  (tabulated-list-init-header))

(defun ecef-site-settings-refresh ()
  "Refresh the `*ecef-site-settings*' permission list."
  (interactive)
  (let ((buf (get-buffer "*ecef-site-settings*")))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'ecef-site-settings-mode)
          (ecef--ensure-permissions-loaded)
          (tabulated-list-print t))))))

(defun ecef-site-settings-revoke ()
  "Revoke the remembered site permission at point."
  (interactive)
  (unless (derived-mode-p 'ecef-site-settings-mode)
    (user-error "Not in an `ecef-site-settings' buffer"))
  (let ((id (tabulated-list-get-id)))
    (unless (and (consp id) (stringp (car id)) (stringp (cdr id)))
      (user-error "No permission entry at point"))
    (let ((origin (car id))
          (perm (cdr id)))
      (setq ecef-permission-memory
            (seq-remove (lambda (entry)
                          (and (consp (car entry))
                               (equal (car entry) id)))
                        ecef-permission-memory))
      (ecef--permissions-save)
      (when (and (process-live-p ecef--pipe-process) (fboundp 'ecef-module-send))
        (ecef--send 0 ecef--cmd-clear-permissions
                   (list :origin origin :permission perm)
                   0 ecef--flag-essential))
      (ecef-site-settings-refresh)
      (message "Revoked %s permission for %s" perm origin))))

(defun ecef-site-settings-clear ()
  "Clear all remembered `ecef' site permissions from the inspector."
  (interactive)
  (unless (derived-mode-p 'ecef-site-settings-mode)
    (user-error "Not in an `ecef-site-settings' buffer"))
  (ecef-clear-permissions)
  (ecef-site-settings-refresh))

;;;###autoload
(defun ecef-site-settings ()
  "Display remembered `ecef' site permissions in `*ecef-site-settings*'."
  (interactive)
  (ecef--ensure-permissions-loaded)
  (let ((buf (get-buffer-create "*ecef-site-settings*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'ecef-site-settings-mode)
        (ecef-site-settings-mode))
      (tabulated-list-print t))
    (pop-to-buffer buf)
    buf))

(defun ecef--handle-permission (view-id serial buf data)
  "Handle a permission `UI_REQUEST' DATA for VIEW-ID and SERIAL in BUF."
  (let* ((origin (or (plist-get data :origin) "unknown origin"))
         (perm (or (plist-get data :permission) "device"))
         (cached (ecef--permission-lookup origin perm)))
    (cond
     ((and (equal perm "geolocation") (not ecef-enable-geolocation))
      (ecef--ui-reply view-id serial nil))
     (cached
      ;; WHY: Cached pointer-lock allow from page mode can also beat
      ;; `__ecef_focus_click' over IPC; enter insert mode before replying so
      ;; Chromium never locks the pointer while `View::focused_' is false.
      (when (and (eq cached 'allow)
                 (equal perm "pointer-lock")
                 (buffer-live-p buf)
                 (eq (window-buffer (selected-window)) buf)
                 (not (buffer-local-value 'ecef--insert buf)))
        (ecef--set-buffer-focus buf t))
      (ecef--ui-reply view-id serial (eq cached 'allow)))
     (t
      (ecef--ui-ask
       view-id serial buf
       (lambda ()
         (let* ((again (ecef--permission-lookup origin perm))
                (ok (if again
                        (eq again 'allow)
                      (let ((ans (y-or-n-p (ecef--permission-prompt buf origin perm))))
                        (ecef--permission-remember origin perm (if ans 'allow 'deny))
                        ans))))
           ;; WHY: Clicking a page button from page mode sends `pointerdown'
           ;; (`__ecef_focus_click') and `click' (`requestPointerLock') over
           ;; separate IPC channels; under load `UI_REQUEST' can beat
           ;; `FOCUS_CHANGED' so `was-insert' is nil.  Granting pointer-lock
           ;; requires insert focus so Escape unlocks without leaking ESC to Emacs.
           (when (and ok (equal perm "pointer-lock"))
             (setq ecef--ui-refocus buf))
           (cons ok nil))))))))

(defun ecef--handle-js-dialog (view-id serial buf data)
  "Handle a `js_dialog' `UI_REQUEST' DATA for VIEW-ID and SERIAL in BUF."
  (let ((dtype (or (plist-get data :dialog_type)
                   (plist-get data :type)
                   "alert"))
        (msg (or (plist-get data :message) ""))
        (default (or (plist-get data :default_text)
                     (plist-get data :default)
                     "")))
    (ecef--ui-ask
     view-id serial buf
     (lambda ()
       (pcase dtype
         ("alert"
          (read-from-minibuffer (format "Page says: %s [RET to dismiss] " msg))
          (cons t nil))
         ("confirm"
          (let ((q (string-trim-right msg)))
            (cons (y-or-n-p (concat "Page asks: " q
                                    (unless (string-suffix-p "?" q) "?") " "))
                  nil)))
         ((or "beforeunload" "before_unload")
          (cons (yes-or-no-p "Leave this page? ") nil))
         ("prompt"
          (cons t (read-string (format "Page asks: %s " msg) default)))
         (_ (cons nil nil)))))))

(defun ecef--handle-file-dialog (view-id serial buf data)
  "Handle a `file_dialog' `UI_REQUEST' DATA for VIEW-ID and SERIAL in BUF."
  (let* ((mode (or (plist-get data :mode) "open"))
         (default (or (plist-get data :default_file)
                      (plist-get data :default_path)
                      ""))
         (prompt (pcase mode
                   ("save" "Save file: ")
                   ("open_multiple" "Choose file (multi): ")
                   (_ "Choose file: "))))
    (ecef--ui-ask
     view-id serial buf
     (lambda ()
       (let* ((mustmatch (not (equal mode "save")))
              (has-default (and (stringp default) (not (string-empty-p default))))
              (dir (when (and has-default (file-name-absolute-p default))
                     (file-name-directory default)))
              (init (when has-default
                      (if dir (file-name-nondirectory default) default)))
              (file (expand-file-name
                     (read-file-name prompt dir nil mustmatch
                                     (unless (or (null init) (string-empty-p init))
                                       init)))))
         (if (equal mode "open_multiple")
             (cons t (vector file))
           (cons t file)))))))

(defun ecef--handle-auth (view-id serial buf data)
  "Handle an HTTP `auth' `UI_REQUEST' DATA for VIEW-ID and SERIAL in BUF."
  (let ((host (or (plist-get data :host) (plist-get data :url) "server"))
        (realm (or (plist-get data :realm) "")))
    (ecef--ui-ask
     view-id serial buf
     (lambda ()
       (let* ((label (if (string-empty-p realm) host (format "%s (%s)" host realm)))
              (user (read-string (format "Username for %s: " label)))
              (pass (read-passwd (format "Password for %s@%s: " user host))))
         (cons t (list :user user :password pass)))))))

(defun ecef--cert-prompt (buf url desc &optional data)
  "Format the TLS certificate prompt string for BUF, URL, and DESC.
When DATA is non-nil, include error name, subject CN, issuer, expiry
date, and self-signed status.  When BUF is not the buffer in the
selected window, include BUF's name."
  (let* ((err-name (or (plist-get data :error_name) desc "certificate error"))
         (cn (plist-get data :subject_cn))
         (issuer (plist-get data :issuer))
         (valid-to (plist-get data :valid_to))
         (self-signed (plist-get data :self_signed))
         (details nil))
    (when (and (stringp cn) (not (string-empty-p cn)))
      (push (format "CN=%s" cn) details))
    (when (and (stringp issuer) (not (string-empty-p issuer)))
      (push (format "Issuer=%s" issuer) details))
    (when (and (stringp valid-to) (not (string-empty-p valid-to)))
      (push (format "Expires=%s" valid-to) details))
    (when self-signed
      (push "self-signed" details))
    (let* ((detail-str (if details
                           (format "%s; %s" err-name
                                   (mapconcat #'identity (nreverse details) ", "))
                         err-name))
           (prefix (if (and (buffer-live-p buf)
                            (not (eq buf (window-buffer (selected-window)))))
                       (format "[Background tab %s] " (buffer-name buf))
                     "")))
      (format "%sTLS certificate error on %s (%s).  Proceed anyway (this session only)? "
              prefix url detail-str))))

(defun ecef--handle-cert (view-id serial buf data)
  "Handle a certificate error `cert' `UI_REQUEST' DATA for VIEW-ID and SERIAL.
Subresource errors (`:is_main_frame' false) are rejected silently without
prompting; main-frame errors prompt in BUF."
  (let ((main-frame-cell (plist-member data :is_main_frame)))
    (if (and main-frame-cell
             (or (null (cadr main-frame-cell))
                 (eq (cadr main-frame-cell) :false)))
        (ecef--ui-reply view-id serial nil)
      (let* ((raw-url (plist-get data :url))
             (url (or raw-url "unknown URL"))
             (desc (or (plist-get data :description)
                       (plist-get data :error)
                       "certificate error")))
        (ecef--ui-ask
         view-id serial buf
         (lambda ()
           (let ((ok (yes-or-no-p (ecef--cert-prompt buf url desc data))))
             (when ok
               (setq ecef--cert-overridden (or (and (stringp raw-url) raw-url) t))
               (force-mode-line-update))
             (cons ok nil))))))))

(defun ecef--desktop-media-label (prefix raw-name fallback-idx seen)
  "Build a unique desktop-media label for PREFIX and RAW-NAME.
FALLBACK-IDX is used when RAW-NAME is empty or whitespace.  SEEN is a
hash table tracking labels already used in the current picker."
  (let* ((trimmed (if (stringp raw-name) (string-trim raw-name) ""))
         (base (format "%s: %s"
                       prefix
                       (if (string-empty-p trimmed)
                           (format "%s %d" prefix fallback-idx)
                         trimmed)))
         (label base)
         (n 1))
    (while (gethash label seen)
      (setq n (1+ n)
            label (format "%s (%d)" base n)))
    (puthash label t seen)
    label))

(defun ecef--handle-desktop-media (view-id serial buf data)
  "Handle a `desktop_media' screen-share picker `UI_REQUEST' DATA.
Prompts in BUF and replies for VIEW-ID and SERIAL."
  (let ((screens (plist-get data :screens))
        (windows (plist-get data :windows))
        (wayland-portal (plist-get data :wayland_portal))
        (seen (make-hash-table :test 'equal))
        (choices nil)
        (idx 0))
    (if (and wayland-portal (null screens) (null windows))
        ;; WHY: Under Wayland PipeWire/xdg-desktop-portal, the system portal
        ;; enumerates actual monitors and windows, so offer a 2-choice
        ;; Screen vs Window mode selector instead of a fabricated Screen 1.
        (setq choices
              '(("Screen (system portal)" . (:type "screen" :index 0 :media_id "screen:-1:0"))
                ("Window (system portal)" . (:type "window" :index 0 :media_id "window:0:0"))))
      (dolist (s screens)
        (let* ((i (or (and (consp s) (plist-get s :index)) idx))
               (raw (cond ((consp s) (plist-get s :name))
                          ((stringp s) s)))
               (label (ecef--desktop-media-label "Screen" raw i seen)))
          (push (cons label (list :type "screen" :index i)) choices)
          (setq idx (1+ idx))))
      (setq idx 0)
      (dolist (w windows)
        (let* ((i (or (and (consp w) (plist-get w :index)) idx))
               (raw (cond ((consp w) (plist-get w :name))
                          ((stringp w) w)))
               (label (ecef--desktop-media-label "Window" raw i seen)))
          (push (cons label (list :type "window" :index i)) choices)
          (setq idx (1+ idx))))
      (setq choices (nreverse choices)))
    (if (null choices)
        (ecef--ui-reply view-id serial nil)
      (ecef--ui-ask
       view-id serial buf
       (lambda ()
         ;; WHY: Pass the first choice as DEF so pressing RET accepts it
         ;; instead of returning "" and cancelling screen sharing.
         (let* ((default (caar choices))
                (sel (completing-read
                      (format-prompt "Share screen or window" default)
                      choices nil t nil nil default))
                (val (cdr (assoc sel choices))))
           (if val
               (cons t val)
             (cons nil nil))))))))

(defun ecef--no-toolkit-x-p ()
  "Return non-nil on X11 Emacs built without a toolkit (oldXMenu)."
  (and (eq (window-system) 'x) (not (featurep 'x-toolkit))))

(defun ecef--use-popup-p ()
  "Return non-nil if page menus should be shown via `x-popup-menu'.
Always nil on PGTK (calling `x-popup-menu' from a timer has no GTK
trigger event on Wayland).  On no-toolkit X11 Emacs and on `pwayl'
Emacs under EWM, pop-up menus require `ecef-popup-menus' set to `always'."
  (and ecef-popup-menus (display-popup-menus-p)
       (not (eq (window-system) 'pgtk))
       (or (not (ecef--no-toolkit-x-p))
           (eq ecef-popup-menus 'always))
       (or (not (ecef--ewm-p))
           (and (eq ecef-popup-menus 'always)
                (eq (window-system) 'pwayl)))))

(defun ecef--choices-popup-ok-p (choices &optional keyboard)
  "Return non-nil if CHOICES can be shown in `x-popup-menu'.
Falls back to the minibuffer when opened via KEYBOARD or when any
choice contains non-ASCII text under no-toolkit oldXMenu."
  (and choices
       (not keyboard)
       (not (and (ecef--no-toolkit-x-p)
                 (seq-some (lambda (c)
                             (and (stringp (car c))
                                  (string-match-p "[^[:ascii:]]" (car c))))
                           choices)))))

(defun ecef--popup-position (&optional view-x view-y)
  "Return an `x-popup-menu' position for the current buffer's window.
When VIEW-X and VIEW-Y are numbers (logical CSS pixels relative to the
page), convert them to frame pixels and prefer them under EWM (where
Emacs does not track the pointer over client Wayland surfaces)."
  (let* ((win (get-buffer-window (current-buffer) 'visible))
         (frame (if win (window-frame win) (selected-frame)))
         (we (and win (window-inside-pixel-edges win)))
         (fsf (and (fboundp 'frame-scale-factor)
                   (let ((s (ignore-errors (frame-scale-factor frame))))
                     (and (numberp s) (> s 0) s))))
         (mon-sf (let ((s (ignore-errors
                            (alist-get 'scale-factor (frame-monitor-attributes frame)))))
                   (and (numberp s) (> s 0) s)))
         (es (ecef--frame-scale frame))
         (scale (float (max (or fsf 1.0)
                            (if (> es 0) es 1.0)
                            (or mon-sf 1.0))))
         (vx (and we (numberp view-x)
                  (min (max (nth 0 we) (+ (nth 0 we) (round (* view-x scale))))
                       (max (nth 0 we) (1- (nth 2 we))))))
         (vy (and we (numberp view-y)
                  (min (max (nth 1 we) (+ (nth 1 we) (round (* view-y scale))))
                       (max (nth 1 we) (1- (nth 3 we)))))))
    (if (and (ecef--ewm-p) vx vy)
        (list (list vx vy) frame)
      (let* ((abs (ignore-errors (mouse-absolute-pixel-position)))
             (fe (ignore-errors (frame-edges frame 'native-edges)))
             (x (and abs (car abs) fe (- (car abs) (nth 0 fe))))
             (y (and abs (cdr abs) fe (- (cdr abs) (nth 1 fe)))))
        (cond
         ((and we x y (<= (nth 0 we) x) (< x (nth 2 we))
               (<= (nth 1 we) y) (< y (nth 3 we)))
          (list (list x y) frame))
         ((and vx vy)
          (list (list vx vy) frame))
         (t
          (list (list (if we (+ (nth 0 we) 20) 20)
                      (if we (+ (nth 1 we) 20) 20))
                frame)))))))

(defun ecef--ui-choose (prompt choices &optional default keyboard view-x view-y)
  "Ask with PROMPT for one of CHOICES, ((LABEL . VALUE) ...).
DEFAULT is the optional default LABEL.  Return the chosen (LABEL . VALUE)
cons cell, or nil if cancelled.  Uses `x-popup-menu' at (VIEW-X, VIEW-Y)
when `ecef--use-popup-p' and `ecef--choices-popup-ok-p' (for KEYBOARD) allow."
  (if (and (ecef--choices-popup-ok-p choices keyboard) (ecef--use-popup-p))
      (let* ((ewm-token (and (ecef--ewm-p)
                             (fboundp 'ewm-keyboard-capture-begin-module)
                             (ewm-keyboard-capture-begin-module "ecef-popup")))
             (indexed (let ((i 0))
                        (mapcar (lambda (c)
                                  (prog1
                                      (cons (if (equal (car c) default)
                                                (concat "* " (car c))
                                              (car c))
                                            i)
                                    (setq i (1+ i))))
                                choices)))
             (sel (unwind-protect
                      (x-popup-menu
                       (ecef--popup-position view-x view-y)
                       (list prompt (cons "" indexed)))
                    (when (and ewm-token (fboundp 'ewm-keyboard-capture-end-module))
                      (ewm-keyboard-capture-end-module ewm-token)))))
        (and (integerp sel) (nth sel choices)))
    (let ((sel (completing-read (format-prompt prompt default)
                                choices nil t nil nil default)))
      (assoc sel choices))))

(defvar ecef-context-menu-extra-items nil
  "Extra items appended to the page context menu, as (TITLE . ACTION).
ACTION is a command or zero-argument function invoked in the `ecef'
buffer when chosen.  Items whose TITLE is already present in the
context menu are not repeated.")

(defun ecef--handle-context-menu (view-id serial buf data)
  "Handle a `context_menu' `UI_REQUEST' DATA for VIEW-ID and SERIAL in BUF."
  (let ((link-url (plist-get data :linkUrl))
        (selected (plist-get data :selectedText))
        (vx (plist-get data :x))
        (vy (plist-get data :y))
        (choices nil))
    (when (and (stringp link-url) (not (string-empty-p link-url)))
      (push (cons "Copy link"
                  (lambda ()
                    (kill-new link-url)
                    (ecef--send view-id ecef--cmd-clipboard
                                (list :text link-url :paste (ecef--json-bool nil)))))
            choices)
      (push (cons "Open link in new buffer"
                  (lambda () (ecef-new link-url)))
            choices))
    (when (and (stringp selected) (not (string-empty-p selected)))
      (push '("Copy selection" . "copy") choices))
    (push '("Reload" . "reload") choices)
    (push '("Back" . "back") choices)
    (push '("Forward" . "forward") choices)
    (push (cons "Copy page URL" (lambda () (ecef-copy-url))) choices)
    (push (cons "Copy page title" (lambda () (ecef-copy-title))) choices)
    (push (cons "Inspect / DevTools" (lambda () (ecef-devtools))) choices)
    (dolist (extra ecef-context-menu-extra-items)
      (when (and (consp extra)
                 (stringp (car extra))
                 (not (assoc (car extra) choices)))
        (push extra choices)))
    (setq choices (nreverse choices))
    (ecef--ui-ask
     view-id serial buf
     (lambda ()
       (let* ((cell (ecef--ui-choose "Context menu" choices nil nil vx vy))
              (act (cdr cell)))
         (cond
          ((stringp act) (cons t act))
          ((functionp act)
           (run-at-time 0 nil
                        (lambda ()
                          (when (buffer-live-p buf)
                            (with-current-buffer buf
                              (if (commandp act)
                                  (call-interactively act)
                                (funcall act))))))
           (cons nil nil))
          (t (cons nil nil))))))))

(defun ecef--handle-select (view-id serial buf data)
  "Handle a `select' or `datetime' picker `UI_REQUEST' DATA.
Prompts in BUF and replies for VIEW-ID and SERIAL.  Supports option
lists (`:items' / `:options') via `ecef--ui-choose' and fallback input
pickers (e.g. date/time/color) via `read-string'."
  (let ((items (or (plist-get data :items) (plist-get data :options)))
        (default-val (or (plist-get data :default) (plist-get data :value) ""))
        (input-type (or (plist-get data :input_type) "select"))
        (from-key (plist-get data :keyboard))
        (vx (plist-get data :x))
        (vy (plist-get data :y)))
    (if items
        (let ((i -1)
              (choices nil)
              (default-label nil))
          (dolist (it items)
            (setq i (1+ i))
            (let* ((disabled (if (plist-member it :disabled)
                                 (plist-get it :disabled)
                               (and (plist-member it :enabled)
                                    (not (plist-get it :enabled)))))
                   (label (string-trim (format "%s" (or (plist-get it :label)
                                                        (plist-get it :text)
                                                        ""))))
                   (val (cond
                         ((plist-member it :index) (plist-get it :index))
                         ((plist-member it :value) (plist-get it :value))
                         (t i))))
              (unless disabled
                (when (assoc label choices)
                  (setq label (format "%s <%d>" label i)))
                (push (cons label val) choices)
                (when (plist-get it :selected)
                  (setq default-label label)))))
          (setq choices (nreverse choices))
          (if (null choices)
              (ecef--ui-reply view-id serial nil)
            (ecef--ui-ask
             view-id serial buf
             (lambda ()
               (let ((cell (ecef--ui-choose "Select" choices default-label
                                           from-key vx vy)))
                 (if cell
                     (cons t (cdr cell))
                   (cons nil nil)))))))
      (ecef--ui-ask
       view-id serial buf
       (lambda ()
         (cons t (read-string (format "Enter %s: " input-type)
                              (format "%s" default-val))))))))

(defun ecef--handle-notification (data)
  "Display a web notification DATA in the echo area and optionally via D-Bus."
  (let ((origin (or (plist-get data :origin) "ecef"))
        (title (or (plist-get data :title) ""))
        (body (or (plist-get data :body) "")))
    (message "%s: %s%s" origin title
             (if (string-empty-p body) "" (concat " - " body)))
    (when (and ecef-desktop-notifications
               (featurep 'dbusbind)
               (require 'dbus nil t)
               (ignore-errors
                 (dbus-get-name-owner :session "org.freedesktop.Notifications"))
               (require 'notifications nil t))
      (let ((inhibit-message t)
            (message-log-max nil))
        (ignore-errors (notifications-notify :title title :body body))))))

(defun ecef--default-pdf-name (&optional title)
  "Return a sanitized default PDF filename for TITLE or the current page."
  (let* ((raw (or title (bound-and-true-p ecef--title) ""))
         (clean (replace-regexp-in-string "[/\\:\000-\037]+" "_" (string-trim raw)))
         (clean (replace-regexp-in-string "\\`[.\t ]+" "" clean)))
    (when (string-empty-p clean)
      (setq clean "page"))
    (if (let ((case-fold-search t))
          (string-match-p "\\.pdf\\'" clean))
        clean
      (concat clean ".pdf"))))

(defun ecef--handle-print (view-id serial buf data)
  "Handle a `print' `UI_REQUEST' DATA for VIEW-ID and SERIAL in BUF."
  (let* ((suggested (or (let ((s (plist-get data :suggested_filename)))
                          (and (stringp s) (not (string-empty-p s)) s))
                        (ecef--default-pdf-name (plist-get data :title))))
         (dir (ecef--download-directory)))
    (ecef--ui-ask
     view-id serial buf
     (lambda ()
       (let ((file (read-file-name "Save printed PDF to: " dir nil nil suggested)))
         (if (and (stringp file) (not (string-empty-p file)))
             (let ((expanded (expand-file-name file)))
               (when-let* ((parent (file-name-directory expanded)))
                 (ignore-errors (make-directory parent t)))
               (cons t (list :path expanded
                             :print_background (ecef--json-bool ecef-print-background)
                             :prefer_css_page_size t)))
           (cons nil nil)))))))
(defun ecef--open-external-scheme (url &optional scheme)
  "Prompt to open external URL with `xdg-open' asynchronously.
SCHEME is shown in the confirmation prompt."
  (when (and (stringp url) (not (string-empty-p url)))
    (let ((sch (downcase (or scheme
                             (and (string-match "\\`\\([[:alpha:]][[:alnum:]+.-]*\\):" url)
                                  (match-string 1 url))
                             "external"))))
      (when (y-or-n-p (format "Open %s link with system handler (%s)? "
                              sch url))
        (start-process "ecef-xdg-open" nil "xdg-open" url)))))

(defun ecef--handle-external-scheme (_view-id _serial buf data)
  "Handle an `external_scheme' `UI_REQUEST' DATA for BUF."
  (let ((url (plist-get data :url))
        (scheme (plist-get data :scheme)))
    (when (and (stringp url) (not (string-empty-p url)))
      (ecef--ui-enqueue
       (lambda ()
         (ecef--with-ui-focus
          buf
          (lambda () (ecef--open-external-scheme url scheme))
          #'ignore))))))

(defvar ecef--portal-unavailable-notified nil
  "Non-nil once a missing ScreenCast portal notice has been shown this session.")

(defun ecef--handle-desktop-media-unavailable (data)
  "Show a one-time user-facing message when ScreenCast portal is missing.
DATA is the event plist with `:message' and optional `:detail'."
  (let ((msg (plist-get data :message)))
    (when (and (stringp msg) (not (string-empty-p msg))
               (not ecef--portal-unavailable-notified))
      (setq ecef--portal-unavailable-notified t)
      (message "%s" msg))))

(defun ecef--handle-ui-request (view-id serial data)
  "Dispatch `UI_REQUEST' DATA for VIEW-ID and SERIAL."
  (let ((buf (gethash view-id ecef--views))
        (kind (plist-get data :kind)))
    (if (not (buffer-live-p buf))
        (ecef--ui-reply view-id serial nil)
      (pcase kind
        ("permission" (ecef--handle-permission view-id serial buf data))
        ("js_dialog" (ecef--handle-js-dialog view-id serial buf data))
        ("file_dialog" (ecef--handle-file-dialog view-id serial buf data))
        ("auth" (ecef--handle-auth view-id serial buf data))
        ("cert" (ecef--handle-cert view-id serial buf data))
        ("desktop_media" (ecef--handle-desktop-media view-id serial buf data))
        ("desktop_media_unavailable" (ecef--handle-desktop-media-unavailable data))
        ("print" (ecef--handle-print view-id serial buf data))
        ("external_scheme" (ecef--handle-external-scheme view-id serial buf data))
        ((or "select" "datetime") (ecef--handle-select view-id serial buf data))
        ("context_menu" (ecef--handle-context-menu view-id serial buf data))
        (_ (ecef--ui-reply view-id serial nil))))))

;;;; Find in Page (`ecef-isearch')

(defvar ecef-isearch-minibuffer-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map minibuffer-local-map)
    (define-key map (kbd "C-s") #'ecef-isearch-repeat-forward)
    (define-key map (kbd "C-r") #'ecef-isearch-repeat-backward)
    map)
  "Minibuffer keymap used during `ecef-isearch'.")

(defun ecef--find-show (text)
  "Display find-in-page status TEXT in the minibuffer overlay or echo area."
  (if (and (overlayp ecef--isearch-overlay)
           (buffer-live-p (overlay-buffer ecef--isearch-overlay))
           (eq ecef--isearch-buffer (current-buffer)))
      (with-current-buffer (overlay-buffer ecef--isearch-overlay)
        (move-overlay ecef--isearch-overlay (point-max) (point-max))
        (overlay-put ecef--isearch-overlay 'after-string
                     (propertize text 'face 'shadow)))
    (let ((message-log-max nil))
      (message "Find %s%s" (or ecef--find-query "") text))))

(defun ecef--find-send (view-id query &optional backward)
  "Send `FIND_TEXT' to VIEW-ID for QUERY with optional BACKWARD direction."
  (let ((case-sens (let ((case-fold-search nil))
                     (and (stringp query) (string-match-p "[[:upper:]]" query) t))))
    (setq ecef--find-query (unless (string-empty-p (or query "")) query)
          ecef--find-case case-sens)
    (ecef--send view-id ecef--cmd-find-text
               (list :query (or query "")
                     :backward (ecef--json-bool backward)
                     :case_sensitive (ecef--json-bool case-sens)))))

(defun ecef--handle-find-result (data)
  "Display `FIND_RESULT' match count from DATA."
  (let ((matches (or (plist-get data :matches) 0))
        (active (or (plist-get data :active) 0)))
    (when (or ecef--find-query ecef--isearch-id)
      (ecef--find-show
       (cond
        ((zerop matches) " [no match]")
        (t (format " [%d/%d]" active matches)))))))

(defun ecef--isearch-cleanup ()
  "Remove `ecef-isearch' minibuffer hooks and overlay."
  (remove-hook 'post-command-hook #'ecef--isearch-update t)
  (remove-hook 'minibuffer-exit-hook #'ecef--isearch-cleanup t)
  (when (overlayp ecef--isearch-overlay)
    (delete-overlay ecef--isearch-overlay))
  (setq ecef--isearch-overlay nil))

(defun ecef--isearch-update ()
  "Update `FIND_TEXT' when the `ecef-isearch' minibuffer is edited."
  (let ((buf ecef--isearch-buffer)
        (str (minibuffer-contents-no-properties)))
    (when (and ecef--isearch-id (buffer-live-p buf)
               (not (equal str ecef--isearch-query)))
      (setq ecef--isearch-query str)
      (with-current-buffer buf
        (if (string-empty-p str)
            (progn
              (ecef--find-send ecef--isearch-id "")
              (ecef--find-show ""))
          (ecef--find-send ecef--isearch-id str nil))))))

(defun ecef--isearch-repeat (backward)
  "Repeat `ecef-isearch' forward (BACKWARD nil) or backward."
  (if (string-empty-p (minibuffer-contents-no-properties))
      (let ((q (or ecef-search-last-query (car ecef-search-history))))
        (when q (insert q)))
    (let ((buf ecef--isearch-buffer))
      (when (and ecef--isearch-id (buffer-live-p buf))
        (ecef--isearch-update)
        (with-current-buffer buf
          (ecef--find-send ecef--isearch-id ecef--isearch-query backward))))))

(defun ecef-isearch-repeat-forward ()
  "Go to the next match in `ecef-isearch'."
  (interactive)
  (ecef--isearch-repeat nil))

(defun ecef-isearch-repeat-backward ()
  "Go to the previous match in `ecef-isearch'."
  (interactive)
  (ecef--isearch-repeat t))

(defun ecef-isearch (&optional backward)
  "Incrementally search the current `ecef' page.
When BACKWARD is non-nil, start searching backward."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((buf (current-buffer))
        (id ecef--id)
        (query nil))
    (when ecef--insert
      (ecef--set-buffer-focus buf nil))
    (setq ecef--isearch-id id
          ecef--isearch-buffer buf
          ecef--isearch-query "")
    (unwind-protect
        (condition-case nil
            (setq query
                  (minibuffer-with-setup-hook
                      (lambda ()
                        (setq ecef--isearch-overlay
                              (make-overlay (point-max) (point-max) nil t t))
                        (add-hook 'post-command-hook #'ecef--isearch-update nil t)
                        (add-hook 'minibuffer-exit-hook #'ecef--isearch-cleanup nil t)
                        (when backward
                          (let ((q (or ecef-search-last-query
                                       (car ecef-search-history))))
                            (when q (insert q)))))
                    (read-from-minibuffer "Find: " nil ecef-isearch-minibuffer-map
                                          nil 'ecef-search-history)))
          (quit nil))
      (setq ecef--isearch-id nil
            ecef--isearch-buffer nil
            ecef--isearch-query nil)
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (cond
           ((or (null query) (string-empty-p query))
            (ecef--find-send id ""))
           (t
            (setq ecef-search-last-query query)
            (unless (equal query ecef--find-query)
              (ecef--find-send id query backward)))))))
    query))

(defun ecef-isearch-backward ()
  "Incrementally search backward in the current `ecef' page."
  (interactive)
  (ecef-isearch t))

(defun ecef-search-next ()
  "Go to the next match of the current or last search."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((q (or ecef--find-query ecef-search-last-query)))
    (unless q
      (user-error "No previous search"))
    (ecef--find-send ecef--id q nil)))

(defun ecef-search-previous ()
  "Go to the previous match of the current or last search."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((q (or ecef--find-query ecef-search-last-query)))
    (unless q
      (user-error "No previous search"))
    (ecef--find-send ecef--id q t)))

;;;; Event Dispatch

(defun ecef--fail-js-callbacks (err &optional target-buf)
  "Fail and clear pending JS callbacks with ERR.
When TARGET-BUF is non-nil, fail only callbacks belonging to TARGET-BUF."
  (when (> (hash-table-count ecef--js-callbacks) 0)
    (let ((pending nil)
          (serials nil))
      (maphash (lambda (serial entry)
                 (when (or (null target-buf) (eq (car entry) target-buf))
                   (push serial serials)
                   (push entry pending)))
               ecef--js-callbacks)
      (if (null target-buf)
          (clrhash ecef--js-callbacks)
        (dolist (serial serials)
          (remhash serial ecef--js-callbacks)))
      (dolist (entry (nreverse pending))
        (let ((buf (car entry))
              (cb (cdr entry)))
          ;; Use `condition-case' rather than `with-demoted-errors' so a
          ;; failing callback cannot abort cleanup of remaining callbacks even
          ;; when `debug-on-error' is non-nil (e.g. ERT in Emacs 28/29).
          (condition-case cb-err
              (if (buffer-live-p buf)
                  (with-current-buffer buf
                    (funcall cb nil err))
                (funcall cb nil err))
            (error (message "ecef js callback: %S" cb-err))))))))

(defun ecef--fail-print-callbacks (&optional target-buf)
  "Fail and remove pending `PRINT_TO_PDF' callbacks for TARGET-BUF (or all if nil)."
  (when (> (hash-table-count ecef--print-callbacks) 0)
    (let (serials pending)
      (maphash (lambda (serial entry)
                 (when (or (null target-buf) (eq (car entry) target-buf))
                   (push serial serials)
                   (push entry pending)))
               ecef--print-callbacks)
      (if (null target-buf)
          (clrhash ecef--print-callbacks)
        (dolist (serial serials)
          (remhash serial ecef--print-callbacks)))
      (dolist (entry (nreverse pending))
        (let ((buf (car entry))
              (cb (cdr entry)))
          (condition-case cb-err
              (if (buffer-live-p buf)
                  (with-current-buffer buf
                    (funcall cb "" nil))
                (funcall cb "" nil))
            (error (message "ecef print callback: %S" cb-err))))))))

(defun ecef--handle-host-down (err)
  "Reset host/view state and fail pending JS callbacks with ERR."
  (when (timerp ecef--ui-drain-timer)
    (cancel-timer ecef--ui-drain-timer))
  (setq ecef--host-ready nil
        ecef--pending-evac-serials nil
        ecef--pending-destroy-evacs nil
        ecef--ui-drain-timer nil
        ecef--ui-queue nil)
  (when (zerop (hash-table-count ecef--views))
    (remove-hook 'delete-frame-functions #'ecef--delete-frame))
  (maphash (lambda (_id buf)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (when (and ecef--toplevel (bound-and-true-p ecef-page-mode))
             (setq ecef--recovering t))
           (setq ecef--xid nil
                       ecef--frame nil
                       ecef--geometry nil
                       ecef--shown nil
                       ecef--audible nil)
                 (ecef--set-insert nil)
                 (ecef--restore-fullscreen))))
           ecef--views)
  (setq ecef--focused-buffer nil
        ecef--last-diag nil)
  (clrhash ecef--diag-callbacks)
  (ecef--fail-js-callbacks err)
  (ecef--fail-print-callbacks)
  (when (fboundp 'ecef--media-handle-host-down)
    (ecef--media-handle-host-down err)))

(defun ecef--recreate-views ()
  "Recreate all live views on a freshly restarted host."
  (maphash
   (lambda (id buf)
     (when (buffer-live-p buf)
       (with-current-buffer buf
         (let* ((win (or (and (window-live-p ecef--window)
                              (eq (window-buffer ecef--window) buf)
                              ecef--window)
                         (get-buffer-window buf 'visible)))
                (frame (and win (window-frame win))))
           (when (and ecef--toplevel (bound-and-true-p ecef-page-mode))
             (setq ecef--recovering t))
           (setq ecef--xid nil
                 ecef--frame nil
                 ecef--geometry nil
                 ecef--shown nil
                 ecef--insert nil
                 ecef--audible nil
                 ecef--crashed-once nil
                 ecef--cert-overridden nil)
           (ecef--apply-site-user-agent id ecef--url)
           (ecef--send id ecef--cmd-create-view
                      (append (list :url (if (string-empty-p ecef--url) "about:blank" ecef--url)
                                    :toplevel (ecef--json-bool ecef--toplevel)
                                    :scale (ecef--frame-scale frame)
                                    :javascript (ecef--json-bool ecef--javascript-enabled)
                                    :console_log (ecef--json-bool ecef-console-log))
                              (ecef--autoplay-settings))
                      0 ecef--flag-essential)
           (when (and (numberp ecef--zoom) (/= (float ecef--zoom) 1.0))
             (ecef--send id ecef--cmd-set-zoom
                        (list :zoom (float ecef--zoom))
                        0 ecef--flag-essential))
           (when ecef--muted
             (ecef--send id ecef--cmd-set-audio-muted
                        (list :muted t)
                        0 ecef--flag-essential))
           (ecef--sync-user-scripts id)
           (force-mode-line-update)))))
   ecef--views)
  (ecef--schedule-place))

(defun ecef--sanitize-load-error (err url)
  "Return a clean load-error string from ERR and URL.
Strips HTML tags and uninterpolated `$1'-style placeholders."
  (let ((clean (and (stringp err)
                    (string-trim
                     (replace-regexp-in-string
                      "[ \t\n\r]+" " "
                      (replace-regexp-in-string
                       "\\$[0-9]+" ""
                       (replace-regexp-in-string "<[^>]+>" "" err t t)
                       t t)
                      t t)))))
    (cond
     ((and clean (not (string-empty-p clean))) clean)
     ((and (stringp url) (not (string-empty-p url))) url)
     (t "unknown error"))))

(defun ecef--dispatch (type view-id serial data)
  "Dispatch a decoded IPC event (TYPE VIEW-ID SERIAL DATA)."
  (cond
   ;; Handshake reply
   ((= type ecef--msg-hello-reply)
    (setq ecef--hello-info data)
    (let ((err (plist-get data :error))
          (proto (plist-get data :version)))
      (cond
       ((and (integerp proto) (/= proto ecef--protocol-version))
        (ecef--abort-gpu-unavailable
         (format "native code %s speaks protocol %d, but this ecef Lisp (%s) needs %d; install the matching native bundle (M-x ecef-install-native, or the latest release) or rebuild with `make', then restart Emacs"
                 (or (plist-get data :ecef_version) "?") proto ecef-version
                 ecef--protocol-version)
         t))
       ((and (not (plist-get data :ok))
             (stringp err)
             (string-match-p "GPU acceleration unavailable" err))
        (ecef--abort-gpu-unavailable err t)))))

   ;; Module-synthesized lifecycle events (900..904)
   ((= type ecef--evt-host-ready)
    (setq ecef--host-ready t)
    (when (and data (or (null ecef--hello-info) (plist-get data :backend)))
      (setq ecef--hello-info data))
    (ecef--send-keys)
    (ecef--send-profile-user-agent)
    (ecef--sync-site-user-agents))
   ((= type ecef--evt-host-died)
    (let ((reason (or (plist-get data :reason) "unknown")))
      (ecef--handle-host-down (format "host died (%s)" reason))
      (message "ecef: host died (%s)%s"
               reason
               (if (plist-get data :restarting) ", restarting..." ""))))
   ((= type ecef--evt-host-restarted)
    (setq ecef--host-ready t)
    (ecef--send-keys)
    (ecef--send-profile-user-agent)
    (ecef--sync-site-user-agents)
    (ecef--recreate-views)
    (message "ecef: host restarted (pid %s)" (or (plist-get data :pid) "?")))
   ((= type ecef--evt-host-failed)
    (let ((reason (or (plist-get data :reason) "unknown")))
      (ecef--handle-host-down (format "host failed (%s)" reason))
      (if ecef--gpu-failed-reason
          (ecef--abort-gpu-unavailable
           (format "GPU acceleration unavailable: %s (%s)"
                   ecef--gpu-failed-reason reason)
           nil)
        (message "ecef: host failed (%s)" reason))))
   ((= type ecef--evt-host-stopped)
    (ecef--handle-host-down "host stopped"))

   ;; DIAG reply (correlated by serial)
   ((= type ecef--evt-diag)
    (setq ecef--last-diag data)
    (let ((cb (gethash serial ecef--diag-callbacks)))
      (when cb
        (remhash serial ecef--diag-callbacks)
        (funcall cb data))))

   ;; PRINT_RESULT (correlated by serial)
   ((= type ecef--evt-print-result)
    (let* ((path (or (plist-get data :path) ""))
           (ok (and (plist-get data :ok)
                    (not (eq (plist-get data :ok) :false))))
           (entry (gethash serial ecef--print-callbacks))
           (buf (or (car-safe entry) (gethash view-id ecef--views)))
           (cb (cdr-safe entry)))
      (when entry
        (remhash serial ecef--print-callbacks))
      (if ok
          (message "Saved PDF: %s" path)
        (message "ecef: PDF print failed%s"
                 (if (string-empty-p path) "" (format " (%s)" path))))
      (when (functionp cb)
        (if (buffer-live-p buf)
            (with-current-buffer buf (funcall cb path ok))
          (funcall cb path ok)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (run-hook-with-args 'ecef-print-finished-hook path ok)))))

   ;; JS_RESULT (correlated by serial)
   ((= type ecef--evt-js-result)
    (let ((entry (gethash serial ecef--js-callbacks)))
      (when entry
        (remhash serial ecef--js-callbacks)
        (let ((buf (car entry))
              (cb (cdr entry))
              (val (plist-get data :value))
              (err (plist-get data :error)))
          (if (buffer-live-p buf)
              (with-current-buffer buf
                (funcall cb val err))
            (funcall cb val err))))))

   ;; NEW_VIEW (host-allocated view id >= #x80000000)
   ((= type ecef--evt-new-view)
    (let* ((url (or (plist-get data :url) ""))
           (disposition (or (plist-get data :disposition) "new_tab"))
           (opener-id (plist-get data :opener))
           (opener-buf (and opener-id (gethash opener-id ecef--views)))
           (toplevel (if (buffer-live-p opener-buf)
                         (buffer-local-value 'ecef--toplevel opener-buf)
                       (ecef--toplevel-p)))
           (buf (ecef--create-buffer view-id url toplevel)))
      (with-current-buffer buf
        (setq ecef--disposition disposition)
        (when (buffer-live-p opener-buf)
          (setq ecef--opener opener-buf)))
      (ecef--send view-id ecef--cmd-set-settings
                 (append (ecef--autoplay-settings)
                         (list :console_log (ecef--json-bool ecef-console-log)))
                 0 ecef--flag-essential)
      (when (and (equal disposition "devtools") (not toplevel))
        (with-current-buffer buf
          (rename-buffer "*ecef-devtools*" t)))
      (unless toplevel
        (cond
         ((equal disposition "new_background_tab")
          (message "ecef: opened in background: %s"
                   (if (string-empty-p url)
                       (buffer-name buf)
                     (ecef--url-summary url))))
         ((or (equal disposition "new_dialog")
              (equal disposition "devtools")
              (string-empty-p url)
              (equal url "about:blank"))
          (display-buffer buf ecef-popup-display-action)
          (ecef--schedule-place))
         (t
          (switch-to-buffer buf)
          (ecef--schedule-place))))))

   ;; UI_REQUEST
   ((= type ecef--evt-ui-request)
    (ecef--handle-ui-request view-id serial data))

   ;; DOWNLOAD
   ((= type ecef--evt-download)
    (ecef--handle-download view-id data))

   ;; MEDIA_LIST
   ((= type ecef--evt-media-list)
    (ecef--handle-media-list serial data))

   ;; NOTIFICATION
   ((= type ecef--evt-notification)
    (ecef--handle-notification data))

   ;; GPU_FAILED
   ((= type ecef--evt-gpu-failed)
    (let ((reason (or (plist-get data :reason) "unknown")))
      (setq ecef--gpu-failed-reason reason)
      (message "ecef: GPU failed: %s" reason)))

   ;; Per-view events
   (t
    (when (and (= type ecef--evt-xwindow) (> serial 0))
      (when ecef--pending-evac-serials
        (setq ecef--pending-evac-serials
              (delq serial ecef--pending-evac-serials)))
      (when ecef--pending-destroy-evacs
        (setq ecef--pending-destroy-evacs
              (cl-delete serial ecef--pending-destroy-evacs :key #'cdr))
        (when (and (zerop (hash-table-count ecef--views))
                   (null ecef--pending-destroy-evacs))
          (remove-hook 'delete-frame-functions #'ecef--delete-frame))))
    (let ((buf (gethash view-id ecef--views)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (cond
           ((= type ecef--evt-title)
            (let ((title (or (plist-get data :title) "")))
              (unless (equal title ecef--title)
                (setq ecef--title title)
                (unless (and ecef--toplevel (not (bound-and-true-p ecef-page-mode)))
                  (ecef--rename-for-title title))
                (ecef--update-placeholder)
                (force-mode-line-update)
                (run-hook-with-args 'ecef-title-changed-functions title))))
           ((= type ecef--evt-url)
            (let ((new-url (or (plist-get data :url) "")))
              ;; Ignore transient empty URL events emitted while a newly opened
              ;; child view initializes; otherwise it wipes the URL from
              ;; `NEW_VIEW' and pushes a bogus entry to history-back.
              (unless (or (equal new-url ecef--url)
                          (and (string-empty-p new-url)
                               (stringp ecef--url)
                               (not (string-empty-p ecef--url))))
                (when (and (not (string-empty-p ecef--url))
                           (not (equal ecef--url new-url)))
                  (unless (equal (caar ecef--history-back) ecef--url)
                    (push (cons ecef--url ecef--title) ecef--history-back)))
                (when (and ecef--cert-overridden
                           (if (stringp ecef--cert-overridden)
                               (not (equal new-url ecef--cert-overridden))
                             (not (equal ecef--url new-url))))
                  (setq ecef--cert-overridden nil))
                (setq ecef--url new-url)
                (when (and ecef--pending-blank-popup
                           (stringp new-url)
                           (not (string-empty-p new-url))
                           (not (equal new-url "about:blank")))
                  (setq ecef--pending-blank-popup nil))
                (ecef--update-placeholder)
                (force-mode-line-update)
                (run-hook-with-args 'ecef-uri-changed-functions new-url))))
           ((= type ecef--evt-load-progress)
            (let ((prog (or (plist-get data :progress) 0))
                  (prev ecef--progress))
              (unless (eql prog prev)
                (setq ecef--progress prog)
                (when (or (and (integerp prev) (> prev 0) (< prev 100))
                          (and (> prog 0) (< prog 100)))
                  (force-mode-line-update))
                (run-hook-with-args 'ecef-progress-changed-functions prog))))
           ((= type ecef--evt-load-state)
            (let ((state (plist-get data :state)))
              (cond
               ((equal state "started")
                (when (and ecef--cert-overridden
                           (or (not (stringp ecef--cert-overridden))
                               (and (stringp (plist-get data :url))
                                    (not (equal (plist-get data :url) ecef--cert-overridden)))))
                  (setq ecef--cert-overridden nil)
                  (force-mode-line-update)))
               ((equal state "succeeded")
                (when (and (stringp ecef--cert-overridden)
                           (stringp (plist-get data :url))
                           (not (equal (plist-get data :url) ecef--cert-overridden)))
                  (setq ecef--cert-overridden nil))
                (setq ecef--crashed-once nil
                      ecef--progress 100)
                (force-mode-line-update)
                (run-hooks 'ecef-load-finished-hook))
               ((equal state "failed")
                (when (and (stringp ecef--cert-overridden)
                           (stringp (plist-get data :url))
                           (not (equal (plist-get data :url) ecef--cert-overridden)))
                  (setq ecef--cert-overridden nil))
                (setq ecef--progress 100)
                (force-mode-line-update)
                (message "ecef: load failed: %s"
                         (ecef--sanitize-load-error
                          (plist-get data :error)
                          (plist-get data :url)))))))
           ((= type ecef--evt-link-hovered)
            (setq ecef--hovered-url (or (plist-get data :url) "")))
           ((= type ecef--evt-find-result)
            (ecef--handle-find-result data))
           ((= type ecef--evt-audio-state)
            (let ((audible (and (plist-get data :audible) t))
                  (muted (and (plist-get data :muted) t)))
              (unless (and (eq audible ecef--audible)
                           (eq muted ecef--muted))
                (setq ecef--audible audible
                      ecef--muted muted)
                (force-mode-line-update))))
           ((= type ecef--evt-xwindow)
            (let ((xid (plist-get data :xid))
                  (tok (plist-get data :token)))
              (when (and (integerp xid) (> xid 0))
                (setq ecef--xid xid))
              (cond
               ((and ecef--toplevel (stringp tok) (not (string-empty-p tok)))
                (ecef--pair-from-view tok))
               ((and ecef--toplevel (integerp xid) (> xid 0))
                (ecef--pair-from-view
                 xid (and (boundp 'exwm--id-buffer-alist)
                          (cdr (assq xid exwm--id-buffer-alist))))))))
           ((= type ecef--evt-focus-changed)
            (cond
             ((plist-get data :focused)
              (if (plist-get data :clicked)
                  (if (minibuffer-window-active-p (selected-window))
                      (unless ecef--toplevel
                        (ecef--send view-id ecef--cmd-set-focus
                                    (list :focused :false :return_focus t)))
                    (when-let* ((win (get-buffer-window buf 'visible)))
                      (unless (eq win (selected-window))
                        (select-window win))
                      (when (eq (window-buffer (selected-window)) buf)
                        (ecef--set-buffer-focus buf t))))
                (ecef--set-insert t)))
             ((plist-get data :clicked)
              (unless (minibuffer-window-active-p (selected-window))
                (when-let* ((win (get-buffer-window buf 'visible)))
                  (unless (eq win (selected-window))
                    (select-window win)))))
             (t
              ;; Drop stale FocusOut emitted before a newer `SET_FOCUS' request.
              (unless (< (or serial 0) ecef--focus-serial)
                (when (and ecef--toplevel
                           (derived-mode-p 'exwm-mode)
                           (bound-and-true-p exwm--id)
                           (eq (bound-and-true-p exwm--input-mode) 'char-mode)
                           (fboundp 'exwm-input-grab-keyboard))
                  (exwm-input-grab-keyboard exwm--id))
                (ecef--set-insert nil)))))
           ((= type ecef--evt-key)
            (ecef--set-buffer-focus buf nil)
            (let ((spec (plist-get data :spec)))
              (cond
               ((and (stringp spec) (not (string-empty-p spec)))
                (setq unread-command-events
                      (append (listify-key-sequence (kbd spec))
                              unread-command-events)))
               ((and (not (plist-get data :forwarded)) ecef--fullscreen-state)
                (ecef--exit-fullscreen)))))
           ((= type ecef--evt-close-requested)
            (run-at-time 0 nil #'ecef--handle-close-requested buf))
           ((= type ecef--evt-console)
            (ecef--handle-console buf data))
           ((= type ecef--evt-fullscreen)
            (ecef--handle-fullscreen (plist-get data :enter)))
           ((= type ecef--evt-render-crash)
            (let ((status (or (plist-get data :status) "crashed")))
              (when (or ecef--insert (eq ecef--focused-buffer buf))
                (ecef--set-buffer-focus buf nil))
              (ecef--restore-fullscreen)
              (ecef--fail-js-callbacks (format "renderer %s" status) buf)
              (if (not ecef--crashed-once)
                  (progn
                    (setq ecef--crashed-once t)
                    (ecef--send view-id ecef--cmd-navigate (list :action "reload")
                               0 ecef--flag-essential)
                    (message "ecef: renderer %s, reloading..." status))
                (ecef--update-placeholder "Renderer crashed (press r to reload).")
                (message "ecef: renderer %s repeatedly" status)))))))))))

(defvar-local ecef--console-line-count 0
  "Number of lines currently in `*ecef-console*' for O(1) trimming.")

(defun ecef--count-newlines (str)
  "Return the number of newline characters in STR."
  (let ((i 0) (n 0))
    (while (setq i (string-search "\n" str i))
      (setq n (1+ n)
            i (1+ i)))
    n))

(defun ecef--handle-console (buf data)
  "Append a formatted console message DATA from BUF to `*ecef-console*'."
  (let* ((lvl (upcase (or (plist-get data :level) "info")))
         (msg (or (plist-get data :message) ""))
         (src (or (plist-get data :source) ""))
         (line (or (plist-get data :line) 0))
         (bname (if (buffer-live-p buf) (buffer-name buf) "<ecef>"))
         (src-label (if (string-empty-p src) "<page>" src))
         (entry (format "[%s] [%s] %s %s:%d: %s\n"
                        (format-time-string "%H:%M:%S")
                        lvl bname src-label line msg))
         (cbuf (get-buffer-create "*ecef-console*")))
    (with-current-buffer cbuf
      (unless (derived-mode-p 'special-mode)
        (special-mode))
      (let ((inhibit-read-only t)
            (at-end (= (point) (point-max))))
        (when (= (point-min) (point-max))
          (setq ecef--console-line-count 0))
        (save-excursion
          (goto-char (point-max))
          (insert entry)
          (setq ecef--console-line-count
                (+ ecef--console-line-count (ecef--count-newlines entry)))
          (when (and (integerp ecef-console-max-lines) (> ecef-console-max-lines 0))
            (let ((excess (- ecef--console-line-count ecef-console-max-lines)))
              (when (> excess 0)
                (goto-char (point-min))
                (forward-line excess)
                (delete-region (point-min) (point))
                (setq ecef--console-line-count
                      (max 0 (- ecef--console-line-count excess)))))))
        (when at-end
          (goto-char (point-max)))))))

;;;###autoload
(defun ecef-devtools (&optional action)
  "Toggle Chromium Developer Tools for the current `ecef' view.
Optional ACTION may be \"open\", \"close\", or \"toggle\" (default)."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (ecef--send ecef--id ecef--cmd-devtools
             (list :action (or action "toggle"))
             0 ecef--flag-essential))

;;;###autoload
(defun ecef-console (&optional arg)
  "Display `*ecef-console*' and enable browser console forwarding.
With negative prefix argument ARG, disable console forwarding instead."
  (interactive "P")
  (let ((enable (if arg (>= (prefix-numeric-value arg) 0) t)))
    (setq ecef-console-log enable)
    (ecef--sync-console-log)
    (let ((buf (get-buffer-create "*ecef-console*")))
      (with-current-buffer buf
        (unless (derived-mode-p 'special-mode)
          (special-mode)))
      (when enable
        (display-buffer buf))
      buf)))

;;;; Navigation, Zoom, and Page Commands

;; Scrolling and yank commands are implemented in `ecef-scroll.el' (required at end).
(declare-function ecef-scroll-down "ecef-scroll" (&optional n))
(declare-function ecef-scroll-up "ecef-scroll" (&optional n))
(declare-function ecef-scroll-line-down "ecef-scroll" (&optional n))
(declare-function ecef-scroll-line-up "ecef-scroll" (&optional n))
(declare-function ecef-scroll-left "ecef-scroll" (&optional n))
(declare-function ecef-scroll-right "ecef-scroll" (&optional n))
(declare-function ecef-scroll-half-page-down "ecef-scroll" (&optional n))
(declare-function ecef-scroll-half-page-up "ecef-scroll" (&optional n))
(declare-function ecef-scroll-page-down "ecef-scroll" (&optional n))
(declare-function ecef-scroll-page-up "ecef-scroll" (&optional n))
(declare-function ecef-scroll-top "ecef-scroll" (&optional view-id))
(declare-function ecef-scroll-bottom "ecef-scroll" (&optional view-id))
(declare-function ecef-scroll-cycle-target "ecef-scroll" (&optional n))
(declare-function ecef-yank "ecef-scroll" (&optional view-id))

(defconst ecef--focus-input-js
  "(function (n) {
  var sel = 'input:not([type=hidden]):not([type=button]):not([type=submit]):not([type=reset]):not([type=image]):not([type=checkbox]):not([type=radio]):not([type=file]):not([type=range]):not([type=color]),textarea,[contenteditable]:not([contenteditable=false]),[role=textbox],[role=searchbox]';
  var vis = [];
  function collect(root) {
    if (!root) return;
    var w = document.createTreeWalker(root, 1), e;
    while ((e = w.nextNode())) {
      if (e.matches && e.matches(sel) && !e.disabled && !e.readOnly) {
        var cs = getComputedStyle(e), r = e.getBoundingClientRect();
        if (cs.visibility !== 'hidden' && cs.display !== 'none' &&
            r.width >= 2 && r.height >= 2 &&
            r.bottom > 0 && r.top < innerHeight &&
            r.right > 0 && r.left < innerWidth) {
          vis.push(e);
        }
      }
      if (e.shadowRoot) collect(e.shadowRoot);
    }
  }
  collect(document.documentElement || document);
  if (!vis.length) return false;
  var idx = Math.max(0, Math.min(vis.length - 1, (n || 1) - 1));
  var t = vis[idx];
  t.focus();
  if (typeof t.value === 'string') {
    try { var l = t.value.length; t.setSelectionRange(l, l); } catch (x) {}
  }
  return true;
})(%d);"
  "JavaScript snippet focusing the Nth visible text input (with Shadow DOM).")

(defun ecef-focus-input (&optional n)
  "Focus the Nth visible text input of the page and enter insert mode."
  (interactive "p")
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((buf (current-buffer)))
    (ecef--eval-js
     ecef--id (format ecef--focus-input-js (or n 1))
     (lambda (found _err)
       (if found
           (when (and (buffer-live-p buf)
                      (eq (window-buffer (selected-window)) buf))
             (with-current-buffer buf
               (ecef-insert-mode)))
         (message "No text input on this page"))))))

(defun ecef--set-zoom (factor)
  "Set the current view's zoom to FACTOR (clamped to [0.25, 5.0])."
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (setq ecef--zoom z)
    (ecef--send ecef--id ecef--cmd-set-zoom (list :zoom z))
    (message "Zoom: %d%%" (round (* 100 z)))))

(defun ecef-zoom-in ()
  "Increase zoom level of the current view."
  (interactive)
  (ecef--set-zoom (+ (or ecef--zoom 1.0) ecef-zoom-step)))

(defun ecef-zoom-out ()
  "Decrease zoom level of the current view."
  (interactive)
  (ecef--set-zoom (- (or ecef--zoom 1.0) ecef-zoom-step)))

(defun ecef-zoom-reset ()
  "Reset zoom level of the current view to 100%."
  (interactive)
  (ecef--set-zoom 1.0))

(defun ecef-toggle-mute ()
  "Toggle audio mute for the current `ecef' view."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((muted (not ecef--muted)))
    (setq ecef--muted muted)
    (ecef--send ecef--id ecef--cmd-set-audio-muted
               (list :muted (ecef--json-bool muted)))
    (force-mode-line-update)
    (message "Audio %s" (if muted "muted" "unmuted"))))

(defun ecef-back ()
  "Go back in the current view's history."
  (interactive)
  (when ecef--id
    (when (not (string-empty-p ecef--url))
      (push (cons ecef--url ecef--title) ecef--history-forward))
    (ecef--send ecef--id ecef--cmd-navigate (list :action "back"))))

(defun ecef-forward ()
  "Go forward in the current view's history."
  (interactive)
  (when ecef--id
    (ecef--send ecef--id ecef--cmd-navigate (list :action "forward"))))

(defun ecef--history-choose (prompt entries)
  "Prompt with PROMPT to pick a URL from history ENTRIES ((URL . TITLE) ...)."
  (unless entries
    (user-error "No history entries"))
  (let* ((choices (mapcar (lambda (e)
                            (let ((u (car e)) (ti (cdr e)))
                              (cons (if (and (stringp ti) (not (string-empty-p ti)))
                                        (format "%s  <%s>" ti u)
                                      u)
                                    u)))
                          entries))
         (sel (completing-read prompt choices nil t)))
    (cdr (assoc sel choices))))

(defun ecef-history-back ()
  "Complete over earlier pages visited in this view and navigate to one."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((url (ecef--history-choose "History back: " ecef--history-back)))
    (when (and url (not (string-empty-p url)))
      (when (not (string-empty-p ecef--url))
        (push (cons ecef--url ecef--title) ecef--history-forward))
      (setq ecef--url url)
      (ecef--send ecef--id ecef--cmd-load-url (list :url url)))))

(defun ecef-history-forward ()
  "Complete over forward history entries in this view and navigate to one."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let ((url (ecef--history-choose "History forward: " ecef--history-forward)))
    (when (and url (not (string-empty-p url)))
      (setq ecef--url url)
      (ecef--send ecef--id ecef--cmd-load-url (list :url url)))))

(defun ecef--host-fd-stats (pid)
  "Return plist (:fds N :shm4k M) for host PID via /proc, or nil."
  (when (and (integerp pid) (> pid 0))
    (let ((dir (format "/proc/%d/fd" pid)))
      (when (file-directory-p dir)
        (ignore-errors
          (let ((total 0)
                (shm4k 0))
            (dolist (entry (directory-files dir t "\\`[0-9]+\\'"))
              (setq total (1+ total))
              (let ((target (file-symlink-p entry)))
                (when (and target (string-match-p "/dev/shm" target))
                  (let ((attrs (file-attributes entry)))
                    (when (eql (file-attribute-size attrs) 4096)
                      (setq shm4k (1+ shm4k)))))))
            (list :fds total :shm4k shm4k)))))))

(defun ecef--host-version-string ()
  "Query `ecef-host-program' with `--version', returning trimmed output or nil."
  (when (and (stringp ecef-host-program)
             (file-executable-p ecef-host-program))
    (with-temp-buffer
      (when (eq 0 (ignore-errors
                    (call-process ecef-host-program nil t nil "--version")))
        (let ((out (string-trim (buffer-string))))
          (unless (string-empty-p out) out))))))

(defun ecef--format-version ()
  "Return the formatted `ecef' and CEF/Chromium version string."
  (let* ((hi ecef--hello-info)
         (ver (or (plist-get hi :ecef_version) ecef-version))
         (cef (plist-get hi :cef))
         (cr (plist-get hi :chromium))
         (patch-set (or (plist-get hi :patch_set) "unknown"))
         (build-id (or (plist-get hi :cef_build_id) "unknown")))
    (cond
     (cef
      (format "ecef %s (CEF %s, Chromium %s, patch_set=%s, build_id=%s)"
              ver cef (or cr "?") patch-set build-id))
     ((ecef--host-version-string))
     (t
      (format "ecef %s (host not started)" ver)))))

;;;###autoload
(defun ecef-version (&optional insert)
  "Display and return the `ecef' and CEF/Chromium version string.
With prefix argument INSERT, insert the version string at point."
  (interactive "P")
  (let ((str (ecef--format-version)))
    (when insert (insert str))
    (when (called-interactively-p 'interactive)
      (message "%s" str))
    str))

(defun ecef--format-hw-video-decode-status (hi diag)
  "Format the human-readable hardware video decode status from HI and DIAG."
  (let* ((vaapi-req (and hi (plist-get hi :vaapi_requested)
                         (not (eq (plist-get hi :vaapi_requested) :false))))
         (va (and (listp diag) (plist-get diag :vaapi)))
         (disabled (and (listp va) (plist-get va :hw_decode_disabled_reason)))
         (disabled (and (stringp disabled) (not (string-empty-p disabled)) disabled))
         (path (and (listp va) (plist-get va :decode_path)))
         (path (and (stringp path) (not (string-empty-p path)) path))
         (mod (and (listp va) (plist-get va :vpp_modifier)))
         (mod (and (stringp mod) (not (string-empty-p mod)) mod)))
    (cond
     (disabled
      (format "Hardware video decode: disabled (%s; %s)"
              (or path "sw-fallback") disabled))
     ((not vaapi-req)
      "Hardware video decode: disabled (sw-fallback)")
     ((equal path "hw + LINEAR")
      (if mod
          (format "Hardware video decode: enabled (LINEAR VPP, hw + LINEAR, modifier %s)" mod)
        "Hardware video decode: enabled (LINEAR VPP, hw + LINEAR)"))
     (path
      (if mod
          (format "Hardware video decode: enabled (%s, modifier %s)" path mod)
        (format "Hardware video decode: enabled (%s)" path)))
     (t
      "Hardware video decode: enabled"))))

(defun ecef--refresh-diag-sync (&optional timeout)
  "Request a fresh `ECEF_EVT_DIAG' from the live host, waiting up to TIMEOUT s."
  (when (and ecef--host-ready
             (process-live-p ecef--pipe-process)
             (fboundp 'ecef-module-send))
    (let ((done nil)
          (deadline (+ (float-time) (or timeout 0.5))))
      (ignore-errors
        (ecef--request-diag (lambda (_d) (setq done t)))
        (while (and (not done) (< (float-time) deadline))
          (accept-process-output ecef--pipe-process 0.05))))))

(defun ecef-info ()
  "Display GPU pipeline, host, module statistics, and current view info."
  (interactive)
  (ecef--refresh-diag-sync 0.5)
  (let* ((st (and (fboundp 'ecef-module-stats) (ignore-errors (ecef-module-stats))))
         (hi ecef--hello-info)
         (diag ecef--last-diag)
         (backend (or (plist-get hi :backend) "unknown"))
         (platform (or (plist-get hi :platform) "unknown"))
         (hw (if (plist-get hi :hw_accel) "yes" "no"))
         (vaapi (if (plist-get hi :vaapi_requested) "yes" "no"))
         (pipewire (if (plist-get hi :pipewire) "yes" "no"))
         (hwdec-str (ecef--format-hw-video-decode-status hi diag))
         (state (or (plist-get st :state) 'unloaded))
         (pid (or (plist-get st :host-pid) 0))
         (restarts (or (plist-get st :restarts) 0))
         (sent (or (plist-get st :sent) 0))
         (recv (or (plist-get st :received) 0))
         (dropped (+ (or (plist-get st :dropped-out) 0)
                     (or (plist-get st :dropped-pipe) 0)))
         (coal (or (plist-get st :coalesced-pipe) 0))
         (nf-soft (plist-get hi :nofile_soft))
         (nf-hard (plist-get hi :nofile_hard))
         (fds (ecef--host-fd-stats pid))
         (fd-str (concat
                  (if (and nf-soft nf-hard)
                      (format " nofile=%s/%s" nf-soft nf-hard)
                    "")
                  (if fds
                      (format " fds=%d shm4k=%d"
                              (plist-get fds :fds)
                              (plist-get fds :shm4k))
                    "")))
         (msg (format
               "ecef: backend=%s platform=%s hw_accel=%s hw_video_decode=%s(%s) pipewire=%s state=%s pid=%d restarts=%d views=%d tx=%d rx=%d dropped=%d coalesced=%d%s | %s%s"
               backend platform hw ecef-hardware-video-decode vaapi pipewire state pid restarts
               (hash-table-count ecef--views)
               sent recv dropped coal fd-str hwdec-str
               (if ecef--id
                   (format " | view=%d zoom=%d%% xid=%s url=%s"
                           ecef--id (round (* 100 (or ecef--zoom 1.0)))
                           (or ecef--xid "-") (ecef--url-summary ecef--url))
                 ""))))
    (message "%s" msg)
    msg))

(defun ecef-print-to-pdf (&optional file callback)
  "Print the current `ecef' view to a PDF FILE.
When FILE is nil or empty, prompt for an output path defaulting to
`ecef-download-directory'.  Optional CALLBACK is called with (PATH OK)
when printing finishes."
  (interactive
   (let ((dir (ecef--download-directory))
         (init (ecef--default-pdf-name)))
     (list (read-file-name "Print to PDF: " dir nil nil init))))
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let* ((chosen (if (and (stringp file) (not (string-empty-p file)))
                     file
                   (read-file-name "Print to PDF: "
                                   (ecef--download-directory)
                                   nil nil
                                   (ecef--default-pdf-name))))
         (expanded (expand-file-name chosen))
         (serial ecef--next-serial)
         (buf (current-buffer)))
    (when-let* ((parent (file-name-directory expanded)))
      (ignore-errors (make-directory parent t)))
    (setq ecef--next-serial (1+ ecef--next-serial))
    (when callback
      (puthash serial (cons buf callback) ecef--print-callbacks))
    (ecef--send ecef--id ecef--cmd-print-to-pdf
               (list :path expanded
                     :print_background (ecef--json-bool ecef-print-background)
                     :prefer_css_page_size t)
               serial ecef--flag-essential)
    serial))

(defun ecef-reload ()
  "Reload the current view."
  (interactive)
  (when ecef--id
    (ecef--send ecef--id ecef--cmd-navigate (list :action "reload"))))

(defun ecef-copy-url ()
  "Copy the current view's URL to the kill ring."
  (interactive)
  (if (string-empty-p ecef--url)
      (message "No URL")
    (kill-new ecef--url)
    (message "Copied %s" ecef--url)))

(defun ecef-copy-title ()
  "Copy the current view's page title to the kill ring."
  (interactive)
  (if (string-empty-p ecef--title)
      (message "No title")
    (kill-new ecef--title)
    (message "Copied %s" ecef--title)))

(defun ecef-copy-selection ()
  "Copy the current page text selection to the kill ring.
Falls back to `activeElement.value' (`selectionStart'..`selectionEnd')
when focus is inside an `<input>' or `<textarea>', where
`window.getSelection()' is empty."
  (interactive)
  (when ecef--id
    (ecef--eval-js
     ecef--id
     (concat "(function(){"
             "var s=window.getSelection?window.getSelection().toString():'';"
             "if(s)return s;"
             "var a=document.activeElement;"
             "if(a&&(a.tagName==='TEXTAREA'||(a.tagName==='INPUT'&&typeof a.selectionStart==='number'))"
             "&&a.selectionEnd>a.selectionStart)"
             "return a.value.slice(a.selectionStart,a.selectionEnd);"
             "return '';})()")
     (lambda (text _err)
       (if (and (stringp text) (not (string-empty-p text)))
           (progn
             (kill-new text)
             (message "Copied selection (%d chars)" (length text)))
         (message "Nothing selected"))))))

(defvar ecef--url-minibuffer-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map minibuffer-local-completion-map)
    (define-key map (kbd "SPC") #'self-insert-command)
    (define-key map (kbd "?") #'self-insert-command)
    map)
  "Minibuffer keymap for `ecef--read-url' that inserts SPC and `?' literally.")

(defun ecef--read-url (prompt &optional initial)
  "Read a URL or search query from the minibuffer with PROMPT and INITIAL."
  ;; WHY: EWM pins only completion minibuffers (`minibuffer-completion-table'
  ;; non-nil).  With an empty `ecef-url-history' a plain list collection is
  ;; nil, leaving the first URL prompt unpinned so a late compositor focus
  ;; event can re-select the page window and send typed keys to the page.
  ;; Wrapping the candidates in `completion-table-dynamic' keeps the table
  ;; non-nil with identical completion behavior with or without history.
  ;; Drop when upstream EWM ignores stale focus events while a minibuffer is
  ;; active.
  (let* ((minibuffer-local-completion-map ecef--url-minibuffer-map)
         (completion-ignore-case t)
         (candidates (delete-dups (copy-sequence ecef-url-history)))
         (table (completion-table-dynamic (lambda (_) candidates))))
    (completing-read prompt table nil nil initial 'ecef-url-history)))

;;;###autoload
(defun ecef-open (url)
  "Open URL (or search query) in the current `ecef' view."
  (interactive (list (ecef--read-url "URL or search: ")))
  (let ((expanded (ecef--expand-url url)))
    (if ecef--id
        (progn
          (when (and ecef--cert-overridden
                     (not (and (stringp ecef--cert-overridden)
                               (equal expanded ecef--cert-overridden))))
            (setq ecef--cert-overridden nil)
            (force-mode-line-update))
          (setq ecef--url expanded)
          (ecef--apply-site-user-agent ecef--id expanded)
          (ecef--send ecef--id ecef--cmd-load-url (list :url expanded)))
      (ecef-new expanded))))

;;;###autoload
(defun ecef-open-new-buffer (url)
  "Open URL (or search query) in a new `ecef' buffer."
  (interactive (list (ecef--read-url "Open in new buffer: ")))
  (ecef-new (ecef--expand-url url)))

(defun ecef-edit-url (url)
  "Load URL, read with the current page's URL as initial input."
  (interactive (list (ecef--read-url "Edit URL: " (and ecef--id ecef--url))))
  (ecef-open url))

;;;###autoload
(defun ecef-open-clipboard (&optional new-buffer)
  "Open the URL (or search for the text) in the clipboard or kill ring.
With prefix argument NEW-BUFFER, open it in a new `ecef' buffer."
  (interactive "P")
  (let ((text (string-trim (or (ignore-errors (current-kill 0 t)) ""))))
    (when (string-empty-p text)
      (user-error "Nothing to open"))
    (if (or new-buffer (not ecef--id))
        (ecef-new (ecef--expand-url text))
      (ecef-open text))))

;;;###autoload
(defun ecef-open-clipboard-new-buffer ()
  "Open the URL in the clipboard or kill ring in a new `ecef' buffer."
  (interactive)
  (ecef-open-clipboard t))

(defun ecef--url-with-path (u path)
  "Return URL string for parsed URL U with PATH and no fragment."
  (url-recreate-url
   (url-parse-make-urlobj
    (url-type u) (url-user u) (url-password u) (url-host u) (url-portspec u)
    path nil (url-attributes u) (url-fullness u))))

(defun ecef-url-up (&optional n)
  "Go N levels up in the URL path of the current page."
  (interactive "p")
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let* ((u (url-generic-parse-url (or ecef--url "")))
         (path (or (car (url-path-and-query u)) "")))
    (dotimes (_ (or n 1))
      (setq path (replace-regexp-in-string "[^/]*/?\\'" "" path)))
    (let ((target (ecef--url-with-path u (if (string-empty-p path) "/" path))))
      (setq ecef--url target)
      (ecef--apply-site-user-agent ecef--id target)
      (ecef--send ecef--id ecef--cmd-load-url (list :url target)))))

(defun ecef-url-root ()
  "Go to the root of the current page's site."
  (interactive)
  (unless ecef--id
    (user-error "No ecef view in this buffer"))
  (let* ((u (url-generic-parse-url (or ecef--url "")))
         (target (ecef--url-with-path u "/")))
    (setq ecef--url target)
    (ecef--apply-site-user-agent ecef--id target)
    (ecef--send ecef--id ecef--cmd-load-url (list :url target))))

(defun ecef--buffer-list ()
  "Return the live `ecef' buffers, oldest first."
  (seq-filter (lambda (b)
                (and (buffer-live-p b)
                     (not (string-prefix-p " *ecef-pending*" (buffer-name b)))
                     (or (not (buffer-local-value 'ecef--toplevel b))
                         (buffer-local-value 'ecef-page-mode b))))
              (reverse ecef--buffers)))

(defun ecef-next-buffer (&optional n)
  "Switch to the Nth next `ecef' buffer (cyclically, oldest first)."
  (interactive "p")
  (let* ((l (ecef--buffer-list))
         (i (or (seq-position l (current-buffer)) 0)))
    (if (cdr l)
        (let ((target (nth (mod (+ i (or n 1)) (length l)) l)))
          (switch-to-buffer target)
          (ecef--ewm-flush-mode-line target))
      (message "No other ecef buffer"))))

(defun ecef-previous-buffer (&optional n)
  "Switch to the Nth previous `ecef' buffer (cyclically, oldest first)."
  (interactive "p")
  (ecef-next-buffer (- (or n 1))))

(defun ecef--handle-close-requested (buf)
  "Close BUF in response to `ECEF_EVT_CLOSE_REQUESTED' and restore its opener.
If BUF's view still has active downloads, hide BUF and restore its
opener immediately, deferring `ecef-close' until the downloads finish."
  (when (buffer-live-p buf)
    (let* ((vid (buffer-local-value 'ecef--id buf))
           (opener (buffer-local-value 'ecef--opener buf))
           (win (get-buffer-window buf 'visible))
           (opener-win (and (buffer-live-p opener)
                            (get-buffer-window opener 'visible)))
           (defer (ecef--view-has-active-downloads-p vid)))
      (if defer
          (with-current-buffer buf
            (setq ecef--pending-close t))
        (with-current-buffer buf
          (ecef-close)))
      (let ((in-minibuf (active-minibuffer-window)))
        (when (buffer-live-p opener)
          (cond
           ((and (window-live-p opener-win) (window-live-p win)
                 (not (eq win opener-win))
                 (> (count-windows (window-frame win)) 1))
            (ignore-errors (delete-window win))
            (when (and (not in-minibuf) (window-live-p opener-win))
              (select-window opener-win)))
           ((and (window-live-p win) (not (window-live-p opener-win)))
            (set-window-buffer win opener)
            (unless in-minibuf
              (select-window win)))
           ((and (not in-minibuf) (not (window-live-p opener-win)))
            (switch-to-buffer opener)))))
      (when (and defer (buffer-live-p buf))
        (bury-buffer buf))
      (ecef--schedule-place))))

(defun ecef-close ()
  "Kill the current `ecef' buffer without asking."
  (interactive)
  (setq ecef--closing t)
  (if (and (derived-mode-p 'exwm-mode)
           (bound-and-true-p exwm--id))
      ;; Preserve `exwm-manage--kill-buffer-query-function' so EXWM
      ;; unmanages the X11 window before deleting the buffer (avoiding
      ;; `Selecting deleted buffer' errors in `exwm-layout--refresh').
      (let ((kill-buffer-query-functions
             (delq 'process-kill-buffer-query-function
                   (copy-sequence kill-buffer-query-functions))))
        (kill-buffer (current-buffer)))
    (let ((proc (get-buffer-process (current-buffer)))
          (kill-buffer-query-functions nil))
      (when proc
        (set-process-query-on-exit-flag proc nil))
      (kill-buffer (current-buffer)))))

;;;; Keymaps and Modes

(defvar ecef-page-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (entry '((ecef-insert-mode "i")
                     (describe-mode "?")
                     (ecef-scroll-down "j" "C-n" "<down>" [remap next-line])
                     (ecef-scroll-up "k" "C-p" "<up>" [remap previous-line])
                     (ecef-scroll-left "h" "C-b" "<left>" [remap backward-char] [remap left-char])
                     (ecef-scroll-right "l" "C-f" "<right>" [remap forward-char] [remap right-char])
                     (ecef-scroll-half-page-down "d")
                     (ecef-scroll-half-page-up "u")
                     (ecef-scroll-page-down "SPC" "C-v" "<next>" [remap scroll-up-command] [remap scroll-up])
                     (ecef-scroll-page-up "S-SPC" "DEL" "<backspace>" "M-v" "<prior>" [remap scroll-down-command] [remap scroll-down])
                     (ecef-scroll-top "g g" "<" "M-<" "<home>" "C-<home>" [remap beginning-of-buffer])
                     (ecef-scroll-bottom "G" ">" "M->" "<end>" "C-<end>" [remap end-of-buffer])
                     (ecef-isearch "C-s" "/" [remap isearch-forward])
                     (ecef-isearch-backward "C-r" [remap isearch-backward])
                     (ecef-search-next "n")
                     (ecef-search-previous "N")
                     (ecef-keyboard-quit "C-g")
                     (ecef-hints "f")
                     (ecef-hints-new-buffer "F")
                     (ecef-hints-copy-link "y f")
                     (ecef-hints-hover "g h")
                     (ecef-caret-mode "v")
                     (ecef-scroll-cycle-target "g s")
                     (ecef-focus-input "g i")
                     (ecef-open "o")
                     (ecef-open-new-buffer "O")
                     (ecef-edit-url "g e")
                     (ecef-open-clipboard "p")
                     (ecef-open-clipboard-new-buffer "P")
                     (ecef-url-up "g u")
                     (ecef-url-root "g U")
                     (ecef-back "H" "b" "C-c C-b" "M-<left>" [mouse-8])
                     (ecef-forward "L" "C-c C-f" "M-<right>" [mouse-9])
                     (ecef-reload "r" "g r")
                     (ecef-copy-url "y y" "C-l")
                     (ecef-copy-selection "M-w" [remap kill-ring-save])
                     (ecef-yank "C-y" [remap yank])
                     (ecef-previous-buffer "J" "g T")
                     (ecef-next-buffer "K" "g t")
                     (ecef-close "x")
                     (ecef-zoom-in "+" "z i")
                     (ecef-zoom-out "-" "z o")
                     (ecef-zoom-reset "=" "z 0")))
      (dolist (k (cdr entry))
        (define-key map (if (stringp k) (kbd k) k) (car entry))))
    (dotimes (d 10)
      (define-key map (vector (+ ?0 d)) #'digit-argument))
    (define-key map [escape]
                `(menu-item "" ecef-exit-fullscreen
                            :filter ,(lambda (cmd)
                                       (and ecef--fullscreen-state cmd))))
    map)
  "Keymap shared by `ecef-mode' and top-level `ecef-page-mode' buffers.")

(defvar ecef-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map ecef-page-mode-map)
    map)
  "Keymap for `ecef-mode'.")

(define-minor-mode ecef-page-mode
  "Minor mode providing `ecef' page commands in top-level WM buffers."
  :lighter ""
  :keymap ecef-page-mode-map
  (when ecef-page-mode
    (setq-local mode-line-misc-info
                (append (remove '(:eval (ecef--mode-line)) mode-line-misc-info)
                        '((:eval (ecef--mode-line)))))
    (cond
     ((derived-mode-p 'exwm-mode)
      (ecef--exwm-setup-page-buffer))
     ((derived-mode-p 'ewm-surface-mode)
      (ecef--ewm-setup-page-buffer)))))

(define-derived-mode ecef-mode special-mode "ecef"
  "Major mode for viewing web pages in `ecef'."
  (setq-local truncate-lines t)
  (setq-local mode-line-misc-info
              (append mode-line-misc-info '((:eval (ecef--mode-line)))))
  (add-hook 'kill-buffer-hook #'ecef--kill-buffer nil t))

;;;; EXWM and EWM Top-Level Mode Integration

(defconst ecef--transferred-vars
  '(ecef--id ecef--url ecef--title ecef--progress ecef--zoom ecef--xid
            ecef--cert-overridden ecef--audible ecef--muted ecef--opener
            ecef--disposition ecef--pending-close ecef--history-back
            ecef--history-forward ecef--user-scripts ecef--user-styles
            ecef--javascript-enabled ecef--find-query ecef--find-case)
  "Buffer-local variables transferred when pairing a top-level view.")

(defun ecef--pair-drop (table key buf)
  "Remove KEY from TABLE if it currently maps to BUF."
  (when (and key (eq (gethash key table) buf))
    (remhash key table)))

(defun ecef--transfer-view-state (src dst)
  "Move top-level view state and `ecef--views' mapping from SRC to DST."
  (with-current-buffer dst
    (setq ecef--toplevel t)
    (dolist (var ecef--transferred-vars)
      (set var (buffer-local-value var src))))
  (when-let* ((id (buffer-local-value 'ecef--id dst)))
    (puthash id dst ecef--views))
  (let ((cell (memq src ecef--buffers)))
    (if cell (setcar cell dst) (push dst ecef--buffers)))
  (with-current-buffer src
    (setq ecef--id nil)))

(defun ecef--pair-toplevel-buffer (staging target-buf &optional key)
  "Pair STAGING buffer's view with WM buffer TARGET-BUF for KEY."
  (unless (eq staging target-buf)
    (let ((recovering (or (buffer-local-value 'ecef--recovering staging)
                          (memq (buffer-local-value 'major-mode staging)
                                '(exwm-mode ewm-surface-mode)))))
      (ecef--transfer-view-state staging target-buf)
      (with-current-buffer target-buf
        (setq ecef--pair-key key
              ecef--recovering nil)
        (ecef-page-mode 1)
        (add-hook 'kill-buffer-hook #'ecef--kill-buffer nil t))
      (when (buffer-live-p staging)
        (with-current-buffer staging
          (setq ecef--id nil
                ecef--closing t)
          (let ((kill-buffer-query-functions nil))
            (kill-buffer staging))))
      (when (buffer-live-p target-buf)
        (with-current-buffer target-buf
          (when (and (stringp ecef--title) (not (string-empty-p ecef--title)))
            (ecef--rename-for-title ecef--title))
          (ecef--ewm-flush-mode-line target-buf)
          (when ecef--pending-close
            (bury-buffer target-buf)
            (let ((tid ecef--id))
              (run-at-time 0 nil #'ecef--maybe-finish-pending-close tid)))
          (unless recovering
            (run-hooks 'ecef-new-hook)))))))

(defun ecef--pair-from-view (key &optional fallback-wm-buf)
  "Register top-level view KEY in current buffer, pairing with WM if ready.
FALLBACK-WM-BUF is checked if KEY is not yet in `ecef--pending-wm-buffers'."
  (when (and ecef--toplevel key
             (or (not (bound-and-true-p ecef-page-mode))
                 ecef--recovering
                 (not (equal key ecef--pair-key))))
    (setq ecef--pair-key key)
    (let* ((cand (or (gethash key ecef--pending-wm-buffers) fallback-wm-buf))
           (wm-buf (and (buffer-live-p cand)
                        (not (eq cand (current-buffer)))
                        (not (buffer-local-value 'ecef--id cand))
                        cand)))
      (if wm-buf
          (progn
            (remhash key ecef--pending-wm-buffers)
            (ecef--pair-toplevel-buffer (current-buffer) wm-buf key))
        (puthash key (current-buffer) ecef--pending-views)))))

(defun ecef--pair-from-wm (key &optional fallback-staging)
  "Pair the current WM buffer with a pending view for KEY, or wait.
If KEY is nil, pair with FALLBACK-STAGING when it is a live buffer."
  (let ((staging (if key (gethash key ecef--pending-views) fallback-staging)))
    (cond
     ((buffer-live-p staging)
      (when-let* ((k (or key (buffer-local-value 'ecef--pair-key staging))))
        (remhash k ecef--pending-views))
      (ecef--pair-toplevel-buffer staging (current-buffer) key))
     (key
      (setq ecef--pair-key key)
      (puthash key (current-buffer) ecef--pending-wm-buffers)))))

;; EXWM integration

(defun ecef--keymap-prefix-events (map)
  "Return a list of top-level key events bound in keymap MAP.
Bindings in the ESC sub-keymap are returned as meta events.
Literal `escape' is omitted so EXWM `line-mode' does not feed it
through `local-function-key-map' as a stuck `ESC' prefix (`[27]');
`ecef-host' handles `Escape' directly in fullscreen and modals."
  (let (keys)
    (map-keymap
     (lambda (ev def)
       (unless (memq ev '(remap escape))
         (push ev keys))
       (when (and (eq ev ?\e) (keymapp def))
         (map-keymap (lambda (sub _)
                       (push (event-convert-list (list 'meta sub)) keys))
                     def)))
     map)
    keys))

(defvar ecef--exwm-advice-installed nil
  "Non-nil once EXWM advice is installed.")

(defun ecef--exwm-around-button-press (orig-fn data synthetic)
  "Keep an active `ecef' UI minibuffer selected across EXWM clicks.
Calls ORIG-FN with DATA and SYNTHETIC."
  (let ((mb (and ecef--ui-asking (active-minibuffer-window))))
    (let ((exwm-input--skip-buffer-list-update
           (or (bound-and-true-p exwm-input--skip-buffer-list-update)
               (and mb t))))
      (if (and mb (eq (selected-window) mb))
          (save-selected-window
            (funcall orig-fn data synthetic))
        (funcall orig-fn data synthetic)))
    (when (and mb (window-live-p mb) (minibuffer-window-active-p mb))
      (unless (eq (selected-window) mb)
        (let ((exwm-input--skip-buffer-list-update t))
          (select-window mb t)))
      ;; Cancel any deferred focus update armed by EXWM during `orig-fn' so it
      ;; cannot move X11 focus back onto `exwm--id' while the prompt is open.
      (when (boundp 'exwm-input--update-focus-timer)
        (when (timerp exwm-input--update-focus-timer)
          (cancel-timer exwm-input--update-focus-timer))
        (setq exwm-input--update-focus-timer nil))
      (when (boundp 'exwm-input--update-focus-window)
        (setq exwm-input--update-focus-window mb))
      (when (fboundp 'exwm-input--update-focus)
        (exwm-input--update-focus mb)))))

(defun ecef--exwm-around-net-active-window (orig-fn id data)
  "Ignore `_NET_ACTIVE_WINDOW' for `ecef' views while a UI minibuffer is active.
Delegates to ORIG-FN with ID and DATA when no UI prompt is active."
  (let* ((mb (and ecef--ui-asking (active-minibuffer-window)))
         (buf (and mb (fboundp 'exwm--id->buffer) (exwm--id->buffer id))))
    (if (and mb (buffer-live-p buf)
             (buffer-local-value 'ecef-page-mode buf))
        (when (fboundp 'exwm-input--update-focus)
          (exwm-input--update-focus mb))
      (funcall orig-fn id data))))

(defun ecef--exwm-focus-descendant-p (win ancestor)
  "Return non-nil if X11 window WIN equals ANCESTOR or is a close descendant."
  (and (bound-and-true-p exwm--connection)
       (integerp win) (> win 1)
       (integerp ancestor) (> ancestor 1)
       (fboundp 'xcb:-+request-unchecked)
       (fboundp 'xcb:-+reply)
       (let ((cur win)
             (depth 0)
             (found nil))
         (while (and (not found) (integerp cur) (> cur 1) (< depth 5))
           (if (= cur ancestor)
               (setq found t)
             (let ((tree (car (xcb:-+reply
                               exwm--connection
                               (xcb:-+request-unchecked
                                exwm--connection
                                (make-instance 'xcb:QueryTree :window cur))
                               nil))))
               (setq cur (and tree (funcall (symbol-function 'slot-value)
                                            tree 'parent))
                     depth (1+ depth)))))
         found)))

(defun ecef--exwm-around-set-focus (orig-fn id)
  "Avoid stealing X11 focus back from Chromium child windows in insert mode.
Delegates to ORIG-FN with ID unless focus stays with the child window."
  (let* ((buf (and (fboundp 'exwm--id->buffer) (exwm--id->buffer id)))
         (cur (and (buffer-live-p buf)
                   (buffer-local-value 'ecef-page-mode buf)
                   (buffer-local-value 'ecef--insert buf)
                   (bound-and-true-p exwm--connection)
                   (fboundp 'xcb:-+request-unchecked)
                   (fboundp 'xcb:-+reply)
                   (let ((r (car (xcb:-+reply
                                  exwm--connection
                                  (xcb:-+request-unchecked
                                   exwm--connection
                                   (make-instance 'xcb:GetInputFocus))
                                  nil))))
                     (and r (funcall (symbol-function 'slot-value)
                                     r 'focus))))))
    (if (and cur (ecef--exwm-focus-descendant-p cur id))
        (when (fboundp 'exwm-input--set-active-window)
          (exwm-input--set-active-window id)
          (when (fboundp 'xcb:flush)
            (xcb:flush exwm--connection)))
      (funcall orig-fn id))))

(defun ecef--exwm-ensure-advice ()
  "Install EXWM advice once."
  (unless ecef--exwm-advice-installed
    (when (fboundp 'exwm-input--on-ButtonPress)
      (advice-add 'exwm-input--on-ButtonPress :around
                  #'ecef--exwm-around-button-press))
    (when (fboundp 'exwm--on-net-active-window)
      (advice-add 'exwm--on-net-active-window :around
                  #'ecef--exwm-around-net-active-window))
    (when (fboundp 'exwm-input--set-focus)
      (advice-add 'exwm-input--set-focus :around
                  #'ecef--exwm-around-set-focus))
    (setq ecef--exwm-advice-installed t)))

(defun ecef--exwm-input-mode-change ()
  "Sync `ecef--insert' with EXWM's `exwm--input-mode'."
  (ecef--set-insert (eq (bound-and-true-p exwm--input-mode) 'char-mode)))

(defun ecef--toplevel-display-dialog (buf opener sync-fn)
  "Display top-level popup BUF with `ecef-popup-display-action', keeping OPENER.
Calls SYNC-FN afterward to synchronize window visibility."
  (when (and (buffer-live-p buf) (buffer-live-p opener))
    (when (not (get-buffer-window opener 'visible))
      (dolist (win (get-buffer-window-list buf 'nomini 'visible))
        (set-window-buffer win opener)))
    (unless (get-buffer-window buf 'visible)
      (display-buffer buf ecef-popup-display-action))
    (funcall sync-fn)))

(defun ecef--toplevel-apply-disposition (sync-fn)
  "Honor `ecef--disposition' (`new_background_tab' / `new_dialog') in top-level WM.
Calls SYNC-FN when dialog placement adjusts visibility."
  (let ((disp ecef--disposition)
        (opener ecef--opener)
        (buf (current-buffer)))
    ;; Consume one-shot initial placement metadata after pairing so later
    ;; visibility syncs do not re-apply popup/background routing.
    (setq ecef--disposition nil)
    (when (and disp (not ecef--pending-close) (buffer-live-p opener))
      (cond
       ((equal disp "new_background_tab")
        (dolist (win (get-buffer-window-list buf 'nomini 'visible))
          (set-window-buffer win opener))
        (setq ecef--shown nil)
        (message "ecef: opened in background: %s"
                 (if (or (not (stringp ecef--url)) (string-empty-p ecef--url))
                     (buffer-name buf)
                   (ecef--url-summary ecef--url))))
       ((equal disp "new_dialog")
        (ecef--toplevel-display-dialog buf opener sync-fn))
       ((equal disp "devtools")
        (if (and (derived-mode-p 'exwm-mode)
                 (fboundp 'exwm-workspace-rename-buffer))
            (exwm-workspace-rename-buffer "*ecef-devtools*")
          (rename-buffer "*ecef-devtools*" t))
        (ecef--toplevel-display-dialog buf opener sync-fn))
       ((or (not (stringp ecef--url))
            (string-empty-p ecef--url)
            (equal ecef--url "about:blank"))
        ;; `ECEF_EVT_URL' can arrive just after WM setup for `window.open(url)';
        ;; wait briefly before treating it as blank/PiP.
        (setq ecef--pending-blank-popup opener)
        (run-at-time
         0.1 nil
         (lambda ()
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (when-let* ((op ecef--pending-blank-popup))
                 (setq ecef--pending-blank-popup nil)
                 (when (or (not (stringp ecef--url))
                           (string-empty-p ecef--url)
                           (equal ecef--url "about:blank"))
                   (ecef--toplevel-display-dialog buf op sync-fn))))))))))))

(defun ecef--exwm-setup-page-buffer ()
  "Configure an `exwm-mode' buffer for `ecef-page-mode'."
  (ecef--toplevel-ensure-advice)
  (ecef--exwm-ensure-advice)
  (ecef--install-hooks)
  (setq-local exwm-layout-fullscreen-release-keyboard nil)
  (let ((map (make-sparse-keymap)))
    (suppress-keymap map t)
    (when-let* ((cur (current-local-map)))
      (set-keymap-parent map cur))
    (use-local-map map))
  (setq-local exwm-input-prefix-keys
              (delete-dups
               (append (ecef--keymap-prefix-events ecef-page-mode-map)
                       (number-sequence ?! ?~)
                       (copy-sequence (bound-and-true-p exwm-input-prefix-keys)))))
  (add-hook 'exwm-input-input-mode-change-hook
            #'ecef--exwm-input-mode-change nil t)
  (ecef--exwm-input-mode-change)
  (ecef--toplevel-apply-disposition #'ecef--exwm-sync-visibility)
  (ecef--exwm-sync-visibility))

(defun ecef--exwm-manage-finish ()
  "Pair a newly managed EXWM `ecef' window with its view."
  (when (and (bound-and-true-p exwm--id)
             (member (bound-and-true-p exwm-class-name) '("Ecef" "ecef-host")))
    (ecef--pair-from-wm exwm--id)))

(defun ecef--exwm-workspace-switch ()
  "Keep X focus on the top-level `ecef' window of the new EXWM workspace."
  (ecef--exwm-sync-visibility)
  (let ((buf (window-buffer (selected-window))))
    (when (and (buffer-live-p buf)
               (buffer-local-value 'ecef-page-mode buf)
               (buffer-local-value 'ecef--toplevel buf)
               (fboundp 'exwm-input--update-focus-defer))
      (ignore-errors (x-window-property "_NET_ACTIVE_WINDOW" nil nil 0))
      (when (and (bound-and-true-p exwm--connection) (fboundp 'xcb:aux:sync))
        (xcb:aux:sync exwm--connection))
      (ignore-errors (x-window-property "_NET_ACTIVE_WINDOW" nil nil 0))
      (exwm-input--update-focus-defer))))

;; EWM integration

(defvar ecef--ewm-insert-map (make-sparse-keymap)
  "Keymap active in EWM insert mode for unfocus and forward keys.")

(defvar ecef--ewm-advice-installed nil
  "Non-nil once EWM intercept-key advice is installed.")

(defun ecef--ewm-exit-insert ()
  "Leave insert mode in the current EWM surface buffer."
  (interactive)
  (ecef--set-buffer-focus (current-buffer) nil)
  (ecef--exit-fullscreen))

(defun ecef--ewm-forward-key ()
  "Exit EWM insert mode and re-deliver the invoking `ecef-forward-keys' key."
  (interactive)
  (let ((keys (this-command-keys-vector)))
    (when (> (length keys) 0)
      (setq unread-command-events
            (nconc (mapcar (lambda (ev) (cons t ev)) (append keys nil))
                   unread-command-events)))
    (ecef--set-buffer-focus (current-buffer) nil)))

(defun ecef--ewm-keep-redirect-capture ()
  "Keep EWM capture while re-delivering an intercepted or forwarded key."
  (and unread-command-events
       (or (eq this-command 'ecef--ewm-forward-key)
           (and (bound-and-true-p ewm-input--keyboard-capture-token)
                (eq (car-safe (car unread-command-events)) t)))
       t))

(defun ecef--ewm-rebuild-insert-map ()
  "Populate `ecef--ewm-insert-map' from unfocus and forward keys."
  (let ((map (make-sparse-keymap)))
    (dolist (spec ecef-forward-keys)
      (define-key map (kbd spec) #'ecef--ewm-forward-key))
    (dolist (spec ecef-unfocus-keys)
      (define-key map (kbd spec) #'ecef--ewm-exit-insert))
    (setcdr ecef--ewm-insert-map (cdr map))))

(ecef--ewm-rebuild-insert-map)
(add-to-list 'minor-mode-map-alist (cons 'ecef--ewm-insert ecef--ewm-insert-map))

(defun ecef--ewm-map-entries (map)
  "Return (EVENT . DISPATCH) pairs for top-level bindings in MAP.
Prefix keymaps and `digit-argument' use `prefix-command' so the first
key is delivered reliably over the EWM IPC pipe (never dropped by
`pwayl' on `wl_keyboard::enter'), and `ecef--ewm-after-intercepted-command'
captures the Wayland keyboard for the following key."
  (let (entries)
    (map-keymap
     (lambda (ev def)
       (cond
        ((eq ev 'remap))
        ((and (eq ev meta-prefix-char) (keymapp def))
         (map-keymap
          (lambda (sub subdef)
            (when (and subdef (not (eq sub 'remap)))
              (push (cons (event-convert-list (list 'meta sub))
                          (if (keymapp subdef) 'prefix-command 'command))
                    entries)))
          def))
        ((keymapp def)
         (push (cons ev 'prefix-command) entries))
        (def
         (push (cons ev (if (eq def 'digit-argument) 'prefix-command 'command))
               entries))))
     map)
    (nreverse entries)))

(defun ecef--ewm-after-intercepted-command (event)
  "Capture EWM keyboard after an intercepted prefix EVENT in `ecef-page-mode'."
  (let ((buf (let ((win (selected-window)))
               (if (window-live-p win) (window-buffer win) (current-buffer)))))
    (when (and (buffer-live-p buf)
               (with-current-buffer buf
                 (and (derived-mode-p 'ewm-surface-mode)
                      (bound-and-true-p ecef-page-mode)))
               (fboundp 'ewm-input--set-keyboard-capture))
      (when-let* ((key (alist-get 'key event))
                  ((stringp key))
                  ;; `key-parse' is Emacs 29+; fall back to `kbd' so the
                  ;; package still byte-compiles warning-free on Emacs 28.
                  (seq (ignore-errors (if (fboundp 'key-parse)
                                          (key-parse key)
                                        (kbd key))))
                  ((> (length seq) 0))
                  (binding (with-current-buffer buf
                             (let ((ecef--insert nil)
                                   (ecef--ewm-insert nil))
                               (key-binding seq t)))))
        (when (or (keymapp binding)
                  (memq binding '(digit-argument
                                  universal-argument
                                  execute-extended-command)))
          (ewm-input--set-keyboard-capture t))))))

(defun ecef--ewm-active-transient-maps ()
  "Return active transient keymaps (hints or caret) for the current buffer."
  (let (maps)
    (dolist (st (list (bound-and-true-p ecef-hints--state)
                      (bound-and-true-p ecef-caret--state)))
      (when (and (consp st)
                 (eq (plist-get st :buffer) (current-buffer))
                 (keymapp (plist-get st :map)))
        (push (plist-get st :map) maps)))
    (nreverse maps)))

(defun ecef--ewm-buffer-specs ()
  "Return EWM intercept key specs for the current `ewm-surface-mode' buffer."
  (let ((sid (bound-and-true-p ewm-surface-id))
        specs)
    (when (and (integerp sid) (fboundp 'ewm--intercept-spec))
      (if ecef--insert
          ;; Omit plain Escape from EWM interception while in insert mode:
          ;; `ecef-host' handles it so ARIA modals/menus, fullscreen, pointer
          ;; lock, and IME preedit take precedence before unfocusing.
          (pcase-dolist (`(,keys . ,disp)
                         `((,ecef-unfocus-keys . command)
                           (,ecef-forward-keys . command)))
            (dolist (k keys)
              (let ((seq (kbd k)))
                (when (= (length seq) 1)
                  (let ((ev (aref seq 0)))
                    (unless (and (eq keys ecef-unfocus-keys) (memq ev '(escape ?\e)))
                      (when-let* ((spec (ewm--intercept-spec
                                         ev
                                         :dispatch disp
                                         :fullscreen t
                                         :surface sid)))
                        (push spec specs))))))))
        (let ((seen (make-hash-table :test 'equal)))
          (dolist (map (append (ecef--ewm-active-transient-maps)
                               (list ecef-page-mode-map)))
            (dolist (entry (ecef--ewm-map-entries map))
              (let* ((ev (car entry))
                     (raw-disp (cdr entry))
                     (disp (if (eq raw-disp 'prefix-command) 'command raw-disp)))
                (unless (gethash ev seen)
                  (puthash ev t seen)
                  (when-let* ((spec (ewm--intercept-spec
                                     ev
                                     :dispatch disp
                                     :fullscreen (and (or (eq ev ?\C-g)
                                                          (and ecef--fullscreen-state
                                                               (memq ev '(escape ?\e))))
                                                      t)
                                     :repeat (eq raw-disp 'command)
                                     :surface sid)))
                    (push spec specs))))))
          (dolist (k ecef-forward-keys)
            (let ((seq (kbd k)))
              (when (= (length seq) 1)
                (let ((ev (aref seq 0)))
                  (unless (gethash ev seen)
                    (puthash ev t seen)
                    (when-let* ((spec (ewm--intercept-spec
                                       ev
                                       :dispatch 'command
                                       :fullscreen t
                                       :surface sid)))
                      (push spec specs))))))))))
    (nreverse specs)))

(defun ecef--ewm-all-surface-specs ()
  "Return EWM intercept key specs for all live EWM `ecef' surface buffers."
  (let (specs)
    (maphash (lambda (_id buf)
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (when (and (derived-mode-p 'ewm-surface-mode)
                              (bound-and-true-p ecef-page-mode))
                     (setq specs (nconc specs (ecef--ewm-buffer-specs)))))))
             ecef--views)
    specs))

(defun ecef--ewm-filter-intercept-keys (args)
  "Prepend per-surface `ecef' intercept specs before global `ewm-mode-map' ARGS.
Per-surface `ecef-forward-keys' use IPC `command' dispatch so prefix keys
are never dropped on `wl_keyboard::enter' or external IM grabs."
  (let ((extra (ecef--ewm-all-surface-specs)))
    (if extra
        (list (vconcat extra (car args)))
      args)))

(defvar ecef--ewm-redisplay-frames nil
  "EWM frames awaiting a coalesced `redisplay'.")

(defvar ecef--ewm-redisplay-timer nil
  "Pending 0-delay timer for coalesced EWM mode-line `redisplay'.")

(defun ecef--ewm-run-redisplay ()
  "Flush pending coalesced `redisplay' calls for EWM frames."
  (setq ecef--ewm-redisplay-timer nil)
  (let ((frames (nreverse ecef--ewm-redisplay-frames)))
    (setq ecef--ewm-redisplay-frames nil)
    (unless inhibit-redisplay
      (dolist (frame frames)
        (when (memq (frame-live-p frame) '(pgtk pwayl))
          (with-selected-frame frame
            (redisplay)))))))

(defun ecef--ewm-flush-mode-line (&optional buf)
  "Force mode-line update and schedule a coalesced redisplay for EWM BUF.
EWM frames are PGTK or native Wayland (`pwayl')."
  (let ((b (or buf (current-buffer))))
    (when (buffer-live-p b)
      (with-current-buffer b
        (force-mode-line-update))
      (when (and (ecef--ewm-p) (not inhibit-redisplay))
        (when-let* ((win (get-buffer-window b 'visible))
                    (frame (window-frame win)))
          (when (memq (frame-live-p frame) '(pgtk pwayl))
            ;; WHY: Coalesce redisplay on a 0-delay timer so rapid title
            ;; updates inside the IPC filter trigger one redisplay per turn
            ;; instead of stalling Emacs synchronously per OnTitleChange.
            (unless (memq frame ecef--ewm-redisplay-frames)
              (push frame ecef--ewm-redisplay-frames))
            (unless (timerp ecef--ewm-redisplay-timer)
              (setq ecef--ewm-redisplay-timer
                    (run-at-time 0 nil #'ecef--ewm-run-redisplay)))))))))

(defun ecef--ewm-after-place (buffer &rest _)
  "Sync visibility and flush mode-line redisplay after EWM places BUFFER."
  (when (and (buffer-live-p buffer)
             (or (buffer-local-value 'ecef--id buffer)
                 (equal (buffer-local-value 'ewm-surface-app buffer)
                        ecef-wayland-app-id)))
    (ecef--ewm-sync-visibility)
    (ecef--ewm-flush-mode-line buffer)))

(defun ecef--ewm-not-composing (&rest _)
  "Return non-nil when EWM is not actively composing a Quail input sequence.
Used as `:before-while' advice on `ewm-layout--reading-key-p' so multi-key
Emacs Quail input methods (which bind `overriding-terminal-local-map') do
not trigger surface deactivation and abort `text-input-v3' composition."
  (not (or (bound-and-true-p ewm-im--composing)
           (bound-and-true-p ewm-text-input--composing))))

(defun ecef--ewm-keep-existing-window (buffer)
  "Return non-nil when `ecef' BUFFER is already displayed in a visible window.
WHY: EWM pairs a surface buffer on `create-surface', before Chromium commits
its first Wayland frame (`map-surface').  If the user or a split already
placed BUFFER in a visible window before `map-surface' arrives, letting
`ewm--place-surface-buffer' run `pop-to-buffer-same-window' clobbers the
currently selected window with a duplicate copy of BUFFER."
  (when (and (buffer-live-p buffer)
             (buffer-local-value 'ecef--id buffer)
             (get-buffer-window buffer 'visible))
    (when (fboundp 'ewm-layout--refresh)
      (ewm-layout--refresh))
    t))

(defun ecef--ewm-ensure-advice ()
  "Install EWM advice for intercept keys and mode-line flushing once."
  (unless ecef--ewm-advice-installed
    (when (fboundp 'ewm-intercept-keys-module)
      (advice-add 'ewm-intercept-keys-module :filter-args
                  #'ecef--ewm-filter-intercept-keys))
    (when (fboundp 'ewm--place-surface-buffer)
      (advice-add 'ewm--place-surface-buffer :after
                  #'ecef--ewm-after-place))
    (when (boundp 'ewm-place-surface-functions)
      (add-hook 'ewm-place-surface-functions #'ecef--ewm-keep-existing-window))
    (when (fboundp 'ewm-input--sync-keyboard-capture)
      (advice-add 'ewm-input--sync-keyboard-capture :before-until
                  #'ecef--ewm-keep-redirect-capture))
    (when (fboundp 'ewm--handle-intercepted-command)
      (advice-add 'ewm--handle-intercepted-command :after
                  #'ecef--ewm-after-intercepted-command))
    (when (fboundp 'ewm-layout--reading-key-p)
      (advice-add 'ewm-layout--reading-key-p :before-while
                  #'ecef--ewm-not-composing))
    (setq ecef--ewm-advice-installed t)))

(defun ecef--ewm-sync-intercept-keys ()
  "Push updated `ecef' per-surface intercept keys to EWM if active."
  (when (and (bound-and-true-p ewm--module-mode)
             (fboundp 'ewm--send-intercept-keys))
    (ecef--ewm-ensure-advice)
    (ewm--send-intercept-keys)
    (when (fboundp 'ewm-input--sync-keyboard-capture)
      (ewm-input--sync-keyboard-capture))))

(defun ecef--ewm-setup-page-buffer ()
  "Configure an `ewm-surface-mode' buffer for `ecef-page-mode'."
  (ecef--toplevel-ensure-advice)
  (ecef--install-hooks)
  (setq ecef--shown t
        ecef--ewm-insert nil)
  (ecef--set-insert nil)
  (when (get-buffer-window (current-buffer) 'visible)
    (ecef--toplevel-apply-disposition #'ecef--ewm-sync-visibility))
  (ecef--ewm-sync-intercept-keys)
  (ecef--schedule-place))

(defun ecef--ewm-oldest-pending ()
  "Return the oldest unpaired top-level staging buffer, or nil."
  (let (cand)
    (maphash (lambda (_id b)
               (when (and (buffer-live-p b)
                          (string-prefix-p " *ecef-pending*" (buffer-name b))
                          (buffer-local-value 'ecef--toplevel b)
                          (buffer-local-value 'ecef--id b))
                 (setq cand b)))
             ecef--views)
    cand))

(defun ecef--ewm-surface-pair ()
  "Pair a newly managed EWM `ecef' surface buffer with its view."
  (let* ((title (bound-and-true-p ewm-surface-title))
         (non-empty (and (stringp title) (not (string-empty-p title))))
         (has-tok (and non-empty (string-match-p "\\`ecef-[0-9]+\\'" title))))
    (cond
     ((and ecef--id (bound-and-true-p ecef-page-mode))
      (when (and non-empty (not has-tok))
        (ecef--rename-for-title title)))
     ((and (not ecef--id) has-tok)
      (ecef--pair-from-wm title))
     ((and (not ecef--id) (not ecef--pair-key) non-empty
           (equal (bound-and-true-p ewm-surface-app) ecef-wayland-app-id))
      (ecef--pair-from-wm nil (ecef--ewm-oldest-pending))))))

(add-hook 'exwm-manage-finish-hook #'ecef--exwm-manage-finish)
(add-hook 'exwm-workspace-switch-hook #'ecef--exwm-workspace-switch)
(add-hook 'ewm-surface-mode-hook #'ecef--ewm-surface-pair)
(add-hook 'ewm-update-app-hook #'ecef--ewm-surface-pair)
(add-hook 'ewm-update-title-hook #'ecef--ewm-surface-pair)

;;;; Buffer and View Creation

(defun ecef--create-buffer (view-id url &optional toplevel)
  "Create and register an `ecef' buffer for VIEW-ID with initial URL.
When TOPLEVEL is non-nil, create a hidden staging buffer until paired."
  (let* ((name (if toplevel
                   " *ecef-pending*"
                 (format "*ecef: %s*"
                         (if (string-empty-p url) "new" (ecef--url-summary url)))))
         (buf (generate-new-buffer name)))
    (with-current-buffer buf
      (if toplevel
          (add-hook 'kill-buffer-hook #'ecef--kill-buffer nil t)
        (ecef-mode))
      (setq ecef--id view-id
            ecef--toplevel (and toplevel t)
            ecef--url url
            ecef--progress 0)
      (unless toplevel
        (ecef--update-placeholder)))
    (puthash view-id buf ecef--views)
    (push buf ecef--buffers)
    (unless toplevel
      (ecef--install-hooks))
    buf))

;;;###autoload
(defun ecef-new (&optional url)
  "Create a new `ecef' buffer and view loading URL.
Return the buffer, or nil when the native bundle must be installed
first; the buffer is then created once the install finishes."
  (when (ecef-native-ensure (lambda () (ecef-new url)))
    (ecef--ensure)
    (ecef--new-1 url)))

(defun ecef--new-1 (url)
  "Create a new `ecef' buffer and view loading URL; host is running."
  (let* ((target (or url "about:blank"))
         (toplevel (ecef--toplevel-p))
         (id ecef--next-id)
         (_ (setq ecef--next-id (1+ ecef--next-id)))
         (buf (ecef--create-buffer id target toplevel))
         (placement nil))
    (unless toplevel
      (switch-to-buffer buf)
      (let* ((win (selected-window))
             (frame (and (window-live-p win) (window-frame win)))
             (xids (and frame (ecef--frame-xids frame))))
        (when xids
          (let* ((edges (window-inside-pixel-edges win))
                 (x (nth 0 edges))
                 (y (nth 1 edges))
                 (w (max 1 (- (nth 2 edges) x)))
                 (h (max 1 (- (nth 3 edges) y))))
            (setq placement (list :parent (car xids)
                                  :outer (cdr xids)
                                  :x x :y y :w w :h h
                                  :visible t))
            (with-current-buffer buf
              (setq ecef--window win
                    ecef--frame frame
                    ecef--geometry edges
                    ecef--shown t))))))
    (ecef--apply-site-user-agent id target)
    (ecef--send id ecef--cmd-create-view
               (append (list :url target
                             :toplevel (ecef--json-bool toplevel)
                             :scale (ecef--frame-scale)
                             :javascript t
                             :console_log (ecef--json-bool ecef-console-log))
                       placement
                       (ecef--autoplay-settings))
               0 ecef--flag-essential)
    (unless toplevel
      (ecef--schedule-place)
      (with-current-buffer buf
        (run-hooks 'ecef-new-hook)))
    buf))

;;;###autoload
(defun ecef-browse-url (url &optional new-session)
  "Open URL in `ecef'; suitable for `browse-url-browser-function'.
Configure Emacs to open links in `ecef' with:
  (setq browse-url-browser-function #\\='ecef-browse-url)
Reuses an existing `ecef' buffer unless NEW-SESSION (or
`ecef-browse-url-force-new') is non-nil; when both are non-nil,
reuses an existing buffer."
  (interactive (browse-url-interactive-arg "URL: "))
  (let* ((expanded (ecef--expand-url url))
         (want-new (not (eq (not new-session) (not ecef-browse-url-force-new))))
         (buf (and (not want-new)
                   (seq-find (lambda (b)
                               (and (buffer-live-p b)
                                    (buffer-local-value 'ecef--id b)
                                    (or (not (buffer-local-value 'ecef--toplevel b))
                                        (not (bound-and-true-p exwm--connection))
                                        (eq (buffer-local-value 'exwm--frame b)
                                            (selected-frame)))))
                             (cons (current-buffer) (buffer-list))))))
    (if buf
        (progn
          (with-current-buffer buf
            (setq ecef--url expanded)
            (ecef--apply-site-user-agent ecef--id expanded)
            (ecef--send ecef--id ecef--cmd-load-url (list :url expanded)))
          (switch-to-buffer buf)
          buf)
      (ecef-new expanded))))

;;;###autoload
(defun ecef (url &optional arg)
  "Open URL (or search for it) in an `ecef' browser buffer.
When called inside an `ecef' buffer without prefix argument ARG,
navigate that buffer; with prefix argument ARG (\\[universal-argument]),
always open a new buffer."
  (interactive (list (ecef--read-url "ecef URL or search: ") current-prefix-arg))
  (let ((expanded (ecef--expand-url url)))
    (if (and (not arg) ecef--id)
        (progn
          (setq ecef--url expanded)
          (ecef--apply-site-user-agent ecef--id expanded)
          (ecef--send ecef--id ecef--cmd-load-url (list :url expanded))
          (current-buffer))
      (ecef-new expanded))))

(require 'ecef-scroll)
(require 'ecef-media)
(require 'ecef-native)

(provide 'ecef)
;;; ecef.el ends here
