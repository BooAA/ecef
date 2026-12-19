# Pinned test environment for `make test-emacs` (tests/env/test-emacs.sh).
#
# Every Emacs / window-manager variant the release gate runs against is
# pinned here, so a developer's `make test-emacs` reproduces exactly the
# environment the gate was green on. Bump a pin only together with a green
# gate run on the new version, and update its WHY comment.
#
# Format: `NAME := value`, one per line, no line continuations. The file is
# included by the Makefile and parsed by tests/env/test-emacs.sh, so keep it
# to plain assignments (no make functions, no shell quoting).

# Bump when the build recipe in test-emacs.sh changes in a way that should
# invalidate existing builds (recorded in every BUILD-MANIFEST).
TEST_ENV_RECIPE := 1

# --- Upstream GNU Emacs (tier 1 no-toolkit X11, tier 3 PGTK) ---------------
# WHY: the gate's no-toolkit and PGTK Emacs are both built from this master
# commit (Emacs 32.0.50, 2026-11-30). Master, not a release, because ecef
# follows current Emacs (dynamic-module and frame APIs) and the PGTK EWM
# suites were validated on it. One commit for both keeps tier 1 and tier 3
# comparable.
EMACS_GIT := https://github.com/emacs-mirror/emacs.git
EMACS_COMMIT := 9bf212f7a51f1130c323a9b90a256e622d825027

# WHY: tier 1 is the no-toolkit X11 build (no GTK/Lucid widgets), the
# platform most users run ecef on. --with-modules is required by ecef;
# native compilation is off to keep builds fast and deterministic (it does
# not change ecef behaviour); the small Japanese dictionary is skipped to
# save build time.
NOTK_CONFIGURE := --with-x-toolkit=no --with-modules --without-native-compilation --with-small-ja-dic=no
# WHY: features the gate's tier 1 build has with every `make deps` package
# installed. A build lacking some (missing -dev package) still counts as
# matching, but `make test-emacs-check` warns, since e.g. a build without
# RSVG or XINPUT2 behaves differently from the gate's.
NOTK_FEATURES := ACL CAIRO DBUS FREETYPE GIF GLIB GMP GNUTLS GPM GSETTINGS HARFBUZZ JPEG LCMS2 LIBOTF LIBSYSTEMD LIBXML2 M17N_FLT MODULES NOTIFY INOTIFY OLDXMENU PDUMPER PNG RSVG SECCOMP SOUND SQLITE3 THREADS TIFF TREE_SITTER WEBP X11 XDBE XIM XINERAMA XINPUT2 XPM XRANDR ZLIB

# WHY: tier 3 is pure-GTK Emacs running under EWM (Wayland). Same commit as
# tier 1; only the window system differs.
PGTK_CONFIGURE := --with-pgtk --with-modules --without-native-compilation
PGTK_FEATURES := ACL CAIRO DBUS FREETYPE GIF GLIB GMP GNUTLS GPM GSETTINGS HARFBUZZ JPEG LCMS2 LIBOTF LIBSYSTEMD LIBXML2 MODULES NOTIFY INOTIFY PDUMPER PGTK PNG RSVG SECCOMP SOUND SQLITE3 THREADS TIFF TOOLKIT_SCROLL_BARS TREE_SITTER WEBP XIM GTK3 ZLIB

# --- pwayl Emacs (tier 2, native Wayland without GTK) ----------------------
# WHY: pwayl is the wayland-32 branch of ezemtsov/emacs (the EWM author's
# fork). 32f4c6e (2026-12-14, "Read the alt and hyper modifiers on Wayland")
# is the first commit with the upstream Alt/Hyper modifier fix, so no local
# pwayl patch is needed; it is what the gate validated.
PWAYL_GIT := https://codeberg.org/ezemtsov/emacs.git
PWAYL_BRANCH := wayland-32
PWAYL_COMMIT := 32f4c6e2488569e628453b4e63e34f1a286285b1
PWAYL_CONFIGURE := --with-pwayl --with-modules --without-native-compilation
PWAYL_FEATURES := ACL DBUS FREETYPE GIF GLIB GMP GNUTLS GPM HARFBUZZ JPEG LCMS2 LIBOTF LIBSYSTEMD LIBXML2 MODULES NOTIFY INOTIFY PDUMPER PNG PWAYL RSVG SECCOMP SOUND SQLITE3 THREADS TIFF TREE_SITTER WEBP XIM ZLIB
# WHY: the pwayl Skia glue is C++; configure needs CXX set explicitly.
PWAYL_CXX := g++
PWAYL_CXXFLAGS := -O2 -g

# --- Skia (pwayl's renderer) -----------------------------------------------
# WHY: pwayl draws only through Skia Ganesh on GL/EGL and does not pin a
# Skia version. We use Debian's libskia 146 (chrome/m146, commit 3476902)
# packages, unpacked into a private prefix (no root, works on any glibc
# distro of the same age). They are fetched from snapshot.debian.org so the
# exact files stay available after Debian moves on; the SHA-256 pins make
# the download tamper-evident.
SKIA_DEB_VERSION := 146.20260602~git.3476902+dfsg-4
SKIA_PC_VERSION := 146.20260602
SKIA_SNAPSHOT_URL := https://snapshot.debian.org/archive/debian/20260906T023042Z/pool/main/libs/libskia
SKIA_LIB_DEB := libskia146_146.20260602~git.3476902+dfsg-4_amd64.deb
SKIA_LIB_DEB_SHA256 := c2421559ed717abd75e64600b6b7d7ca33c0a90a3bb4bbeff65529289478b5e1
SKIA_DEV_DEB := libskia-dev_146.20260602~git.3476902+dfsg-4_amd64.deb
SKIA_DEV_DEB_SHA256 := 7ac85277c5089dbb8e715298f05a2edefa84fdea502222b10682aefe0531b1f9

# --- EWM (Wayland compositor for tiers 2 and 3) ----------------------------
# WHY: 0b8bb74 (2026-12-16, upstream master) includes the Alt/Hyper modifier
# fixes (b6225db, 49b3f03, cbd1403) so pwayl + EWM passes modifier bindings
# without local EWM Lisp patches. Bumping it means re-checking that
# tests/env/patches/ewm-*.patch still apply and build, then a green
# ewm-real / ewm-real-pwayl run.
EWM_GIT := https://github.com/ezemtsov/ewm.git
EWM_COMMIT := 0b8bb747d7ce37638c4ca14df6a6a35a32faa0f4
# WHY: the gate links the debug build of libewm_core.so (tests read
# compositor/target/debug/); debug keeps Rust assertions on, which catches
# protocol misuse by the browser early.
EWM_CARGO_PROFILE := debug
# WHY: EWM's PipeWire/org.gnome.Mutter.ScreenCast backend is behind the
# optional `screencast` Cargo feature; enable it so EWM Wayland screen
# sharing works in tests and matches upstream EWM's release builds.
EWM_CARGO_FEATURES := screencast
# WHY: EWM needs Rust >= 1.88; 1.100.1 is the toolchain the gate's EWM was
# built with. Installed privately (never touches ~/.rustup or ~/.cargo).
RUST_TOOLCHAIN := 1.100.1

# --- EXWM (tier 4 X11 window manager) --------------------------------------
# WHY: EXWM 0.35 + xelb 0.23 are the GNU ELPA releases the EXWM suites were
# validated on. Tarballs are verified twice: the GNU ELPA OpenPGP signature
# (keyring shipped in Emacs' etc/package-keyring.gpg) and the SHA-256 pins
# below. GNU ELPA removes old releases after a while; when that happens the
# download fails loudly and the pin must be bumped with a green EXWM run.
# elpa.gnu.org often stalls large downloads; the mirror is tried next. Any
# mirror is safe because the signature and SHA-256 are checked locally.
ELPA_URL := https://elpa.gnu.org/packages
ELPA_MIRROR_URL := https://mirrors.tuna.tsinghua.edu.cn/elpa/gnu
XELB_VERSION := 0.23
XELB_TAR_SHA256 := 6003886e908157c53a127ab6baa54975981afac4f4dc673522a243f10cd058bb
EXWM_VERSION := 0.35
EXWM_TAR_SHA256 := 2928ece288bee32582698c9cb5410b89fb90c0d35e548c05627e785df37d4e17

# --- Office-server Podman containers (nightly / pre-release E2E) ------------
# WHY: pinned by immutable @sha256 digest so `make test-office` runs against
# reproducible server builds without floating :latest tag drift. All working
# images boot cleanly rootless under Podman 5.x without --privileged or host
# networking, bound strictly to 127.0.0.1.
#
# Etherpad 3.3.27: lightweight real-time collaborative editor with in-process
# export to .txt, .html, .docx, and .pdf.
OFFICE_ETHERPAD_IMAGE := docker.io/etherpad/etherpad@sha256:3ea7fec4e0c5978d278dbdc3e4e6ce796d1fff04926af053cd26340d19eeba52

# Collabora Online CODE 26.04.6.2: boots rootless with internal mount/user
# namespaces + seccomp (`--o:ssl.enable=false --o:ssl.termination=true`) and
# pairs with a local 127.0.0.1 WOPI host forwarded via rootless pasta `-T`.
OFFICE_COLLABORA_IMAGE := docker.io/collabora/code@sha256:c9ef38c5661befded0433bfecb60adc6fb727ebc3a6922e386d1402edc9c6b93

# OnlyOffice DocumentServer: boots rootless with `JWT_ENABLED=false` and
# `ALLOW_PRIVATE_IP_ADDRESS=true`, paired with a local 127.0.0.1 DocEditor
# callback host forwarded via rootless pasta `-T`.
OFFICE_ONLYOFFICE_IMAGE := docker.io/onlyoffice/documentserver@sha256:bff1a9fd46f2b79ada776fd0447c3fccf66cbf44c1996ec9316efa8ac4ee3fd5

# Note: docker.io/cryptpad/cryptpad@sha256:090323e115a978f482cc8e4d37ee40bcb89b426fa14f8471ce536dfbb3210676
# was evaluated and is skipped cleanly in run-office-server.py because the
# image requires external config.js/infra.js (`CPAD_MAIN_DOMAIN`,
# `CPAD_SANDBOX_DOMAIN`, `httpAddress`) and resets HTTP connections without
# custom configuration.

# --- Intel iHD VA-API contract test (tests/vaapi/fetch-ihd-debs.sh) --------
# WHY: tests/vaapi/ihd_contract_test.py exercises real unmodified Intel
# iHD_drv_video.so + libigdgmm.so.12 inside a mock-i915 ioctl/mmap harness
# across MTL/ARL/ADL PCI IDs without requiring an Intel GPU or root access.
# The Debian packages (driver, GmmLib, and libva headers for headless build
# hosts) are pinned from snapshot.debian.org with SHA-256 verification.
IHD_SNAPSHOT_URL := https://snapshot.debian.org/archive/debian/20260714T202849Z/pool/main
IHD_CACHE_DIR := ihd-26.1.6
IHD_DRIVER_VERSION := 26.1.6+dfsg1-1
IHD_DRIVER_PATH := i/intel-media-driver
IHD_DRIVER_DEB := intel-media-va-driver_26.1.6+dfsg1-1_amd64.deb
IHD_DRIVER_SHA256 := 86916be926fb44c04bd1c901251eccbe38a7c67ab77fdf84fc5c3fec6d8d2edf
IHD_GMM_VERSION := 22.10.0+ds1-1
IHD_GMM_PATH := i/intel-gmmlib
IHD_GMM_DEB := libigdgmm12_22.10.0+ds1-1_amd64.deb
IHD_GMM_SHA256 := 422640b8ac53f3e15c0927a4a699a2f0fd6d074bf46e3a34aff96589d89bf098
IHD_LIBVA_DEV_VERSION := 2.24.1-2
IHD_LIBVA_DEV_PATH := libv/libva
IHD_LIBVA_DEV_DEB := libva-dev_2.24.1-2_amd64.deb
IHD_LIBVA_DEV_SHA256 := d42e5b0c45c2011bb64711ed53f9947abbe7d6862853db3c2dd0a52c986f530c
