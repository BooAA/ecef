# Testing

`ecef` combines headless unit, lint, and fuzz checks with real-GPU X11 and EWM Wayland end-to-end suites on isolated private displays that never touch your interactive desktop or `~/.emacs.d`.

Because `ecef` is GPU-only by design, GUI tests do not run under Xvfb. They run on private GPU-backed displays with real hardware DRI3/GLX render nodes (`/dev/dri/renderD*`) and real input injection (`xdotool` on X11, headless EWM input on Wayland).

## Test environment (`make test-emacs`)

The GUI suites run ecef inside five Emacs and window-manager setups. Their results depend on the exact Emacs commit, configure flags, and compositor revision, so every one of them is pinned in [`tests/env/versions.mk`](../tests/env/versions.mk), each pin with a comment explaining why that version was chosen. `make test-emacs` builds all of them at those pins, so your local runs use the same environment the release gate was green on.

| Variant | Setup | Source (pinned) | Installed to |
|---|---|---|---|
| `notk` | no-toolkit X11 | GNU Emacs master commit, `--with-x-toolkit=no --with-modules` | `$ECEF_EWM_EMACS_DIR/notk` |
| `pwayl` | `pwayl` + EWM | `wayland-32` branch of the pwayl Emacs fork, plus Debian's Skia 146 packages unpacked into a private prefix | `$ECEF_EWM_EMACS_DIR/pwayl`, `.../skia` |
| `pgtk` | PGTK + EWM | the same GNU Emacs commit as `notk`, `--with-pgtk` | `$ECEF_EWM_EMACS_DIR/pgtk` |
| `ewm` | EWM (`pwayl` and PGTK) | EWM commit + `tests/env/patches/ewm-*.patch`, built with a private Rust toolchain at a pinned version | `$ECEF_TEST_ELPA/ewm` |
| `exwm` | EXWM | EXWM and xelb releases from GNU ELPA, checked against their GNU ELPA signature and a SHA-256 pin | `$ECEF_TEST_ELPA/{exwm,xelb}-*` |

`ECEF_EWM_EMACS_DIR` defaults to `${XDG_CACHE_HOME:-~/.cache}/ecef-test-emacs` and `ECEF_TEST_ELPA` to `${XDG_CACHE_HOME:-~/.cache}/ecef-test-elpa`. Set them to build somewhere else; the tests read the same variables.

```sh
make deps                 # once: Debian/Ubuntu packages for ecef and the test environment (sudo)
make test-emacs           # build every variant (~12 min on 32+ cores, seconds afterwards)
make test-emacs-pwayl     # or just one: notk, pwayl, pgtk, ewm, exwm
make test-emacs-check     # show what is installed and whether it matches the pins
```

A few properties worth knowing:

- **Idempotent.** A variant is rebuilt only when it is missing or no longer matches its pins. The check looks at the artifact itself: an Emacs binary reports the commit it was built from and its configure flags, EWM is identified by commit plus a hash of the patch set, and EXWM by installed version plus its signature record. A build made by hand with the same pins is adopted rather than rebuilt. `TEST_EMACS_FORCE=1` forces a rebuild.
- **Recorded.** Every build or adoption writes a `BUILD-MANIFEST` next to the artifact (commit, configure options, features, toolchain, host OS, build time). Build logs go to `$ECEF_EWM_EMACS_DIR/logs/`.
- **Self-contained.** Nothing outside the two directories is touched: no `sudo`, no `~/.emacs.d`, `~/.rustup`, or `~/.cargo`. Only `make deps` installs system packages, and only when you run it. If the EWM C libraries are not installed system-wide, their `-dev` packages are unpacked into a private sysroot instead.
- **Pinned downloads.** Skia comes from `snapshot.debian.org` and EXWM/xelb from GNU ELPA (with a mirror fallback). All of them are verified with SHA-256, and the ELPA tarballs are additionally checked against their OpenPGP signature using the keyring shipped with Emacs. Because the pinned `libskia146` binary requires `GLIBC_2.43`, `make test-emacs-pwayl` needs Debian testing/unstable (glibc >= 2.43) unless you build Skia from source and set `SKIA_PREFIX`; see the next section.

The `notk` (no-toolkit X11) Emacs can also come from `ECEF_TEST_EMACS` or from a sibling `../build-notk` build. `make test-emacs-check` reports which binary is used and whether it matches the pins.

If a variant is missing, `make test` and `make gate` print a banner naming it and the command that builds it, and the suites for that setup report `SKIP` while everything else runs normally. If `notk` is missing, X11 suites still run, but against whatever `emacs` is on `PATH`, and the banner says so. `make release-gate` (and `tests/release-gate.py --profile full`) is stricter: it refuses to start unless all five variants match their pins, because a release must never pass with a platform setup silently skipped.

To bump a pin, edit `tests/env/versions.mk` and update the WHY comment. Then run `make test-emacs` and the affected suites (`ewm-real*` for EWM/pwayl/PGTK, the EXWM suites for EXWM) and keep the change only if they are green.

## Running and debugging a single test

To run one GUI suite on a private GPU display and keep its logs and screenshots:

```sh
ECEF_TEST_DISPLAY=:190 ECEF_TEST_OUT_DIR=/tmp/ecef-dbg ./tests/run-test.sh focus
```

Outputs in `$ECEF_TEST_OUT_DIR` (defaults to `/tmp/ecef-test-<pid>`):
- `<suite>.result` — `PASS` / `FAIL` / `SKIP` per check.
- `<suite>.stderr` — Emacs stderr and `ecef-test-log` output.
- `<suite>*.png` — screenshots captured on failure or timeout.
- `<suite>-backtrace-<pid>.txt` — automatic `gdb` / `eu-stack` backtraces on crash or hang.

## Building the pwayl test Emacs

By default, `make test-emacs` (and `make test-emacs-pwayl`) unpacks Debian's prebuilt `libskia146` and `libskia-dev` packages (`146.20260602~git.3476902+dfsg-4`, pinned in [`tests/env/versions.mk`](../tests/env/versions.mk)) into `$ECEF_EWM_EMACS_DIR/skia`. That `libskia.so` binary requires `GLIBC_2.43`, so the out-of-the-box `make test-emacs-pwayl` path currently requires **Debian testing/unstable** (or another distribution with **glibc >= 2.43**), along with `wayland-protocols >= 1.45`, `xkbcommon >= 1.10`, and `wayland-client >= 1.24`.

If you run `make test-emacs-pwayl` on an older system (such as Debian 13 stable, which ships glibc `2.41`) without setting `SKIA_PREFIX`, [`tests/env/test-emacs.sh`](../tests/env/test-emacs.sh) fails during preflight rather than downloading a `libskia.so` that cannot run. To build `pwayl` on such a system, compile Skia from source into a private prefix and pass `SKIA_PREFIX`.

### What `pwayl` needs from Skia

The pinned `pwayl` revision (`wayland-32` branch at `32f4c6e`) probes Skia in `configure.ac` and wraps it in `src/skia_support.cc`:

- **pkg-config module:** `skia` (compiled with `-DSK_GL=1 -DSK_GANESH=1`; `configure.ac` automatically tests whether linking an `SkWStream` subclass requires `-fno-rtti`, so upstream Skia's default `-fno-rtti` build works without patching).
- **Skia subsystems:** Ganesh GL (`gpu/ganesh/GrDirectContext.h`, `gpu/ganesh/gl/GrGLAssembleInterface.h`, assembled over `libepoxy`'s `epoxy_eglGetProcAddress`), FontConfig + FreeType font management (`SkFontMgr_New_FontConfig`, `SkFontScanner_Make_FreeType`), PNG encoding (`encode/SkPngEncoder.h`), and optional PDF (`docs/SkPDFDocument.h`) and SVG (`svg/SkSVGCanvas.h`) output.
- **Header layout:** Debian's `libskia-dev` installs Skia's `include/` tree under `include/skia/`, installs `modules/skcms/src/skcms_public.h` as `include/skia/skcms.h`, and rewrites internal `#include "include/..."` directives to `#include <skia/...>` so both `#include "core/SkCanvas.h"` (via `-I${includedir}/skia`) and `#include <skia/...>` (via `-I${includedir}`) resolve cleanly.

### Building Skia from source (`chrome/m146`)

1. Install the build tools and system libraries that Skia's `skia_use_system_*` options link against (included in `make deps` on Debian/Ubuntu, except `libicu-dev` if you enable system ICU):

```sh
sudo apt-get install -y \
  git python3 ninja-build g++ pkg-config \
  libfontconfig-dev libfreetype-dev libharfbuzz-dev libexpat1-dev \
  libpng-dev libjpeg-dev libwebp-dev zlib1g-dev libicu-dev libgl-dev libegl-dev
```

2. Check out the pinned Skia commit (`chrome/m146`, `34769028da93df54a2e33ebe8985413924053bc1`):

```sh
git init skia
git -C skia remote add origin https://skia.googlesource.com/skia.git
git -C skia fetch --depth 1 origin 34769028da93df54a2e33ebe8985413924053bc1
git -C skia -c advice.detachedHead=false checkout 34769028da93df54a2e33ebe8985413924053bc1
```

3. Sync third-party build dependencies and fetch `bin/gn` (or use `gn` from `depot_tools`). Setting `GIT_SYNC_DEPS_SKIP_EMSDK=1` skips downloading Node.js/Emscripten, which is only needed for WebAssembly targets and avoids `tar` ownership errors inside unprivileged containers:

```sh
cd skia
GIT_SYNC_DEPS_SKIP_EMSDK=1 python3 tools/git-sync-deps
```

4. Generate Ninja build files matching Debian's shared `libskia` configuration (`is_official_build=true` enables release optimization and `skia_use_system_freetype2=true` on Linux; `is_component_build=true` builds the shared `libskia.so`; Ganesh GL and FontConfig are enabled by default and Vulkan is disabled by default), then build `skia`:

```sh
bin/gn gen out/Release --args='
  is_official_build=true
  is_component_build=true
  skia_use_system_expat=true
  skia_use_system_harfbuzz=true
  skia_use_system_icu=true
  skia_use_system_libjpeg_turbo=true
  skia_use_system_libpng=true
  skia_use_system_libwebp=true
  skia_use_system_zlib=true
  skia_use_dng_sdk=false
  skia_use_wuffs=false
  skia_enable_spirv_validation=false
'
ninja -C out/Release skia
```

5. Install `libskia.so`, the rewritten headers, and `skia.pc` into a private prefix (for example `$HOME/.local/skia`):

```sh
SKIA_PREFIX="$HOME/.local/skia"
mkdir -p "$SKIA_PREFIX/lib/pkgconfig" "$SKIA_PREFIX/include/skia"
install -m 0755 out/Release/libskia.so "$SKIA_PREFIX/lib/libskia.so"
install -m 0644 modules/skcms/src/skcms_public.h "$SKIA_PREFIX/include/skia/skcms.h"

python3 - "$SKIA_PREFIX/include/skia" <<'PY'
import os, re, sys
src_root, dst_root = "include", sys.argv[1]
re_inc = re.compile(r'^([ \t]*)# *include *"include/([^"]*)"[ \t]*(//.*)?\r?\n?$')
re_cms = re.compile(r'^([ \t]*)# *include *"modules/skcms/skcms\.h"[ \t]*(//.*)?\r?\n?$')
for dirpath, _, names in os.walk(src_root):
    for name in names:
        if not name.endswith(".h"):
            continue
        src = os.path.join(dirpath, name)
        rel = os.path.relpath(src, src_root)
        if "/android/" in ("/" + rel):
            continue
        dst = os.path.join(dst_root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(src, "r", encoding="utf-8") as f, open(dst, "w", encoding="utf-8") as out:
            for line in f:
                if m := re_inc.fullmatch(line):
                    out.write(f"{m[1]}#include <skia/{m[2]}>\n")
                elif m := re_cms.fullmatch(line):
                    out.write(f"{m[1]}#include <skia/skcms.h>\n")
                else:
                    out.write(line)
PY

cat > "$SKIA_PREFIX/lib/pkgconfig/skia.pc" <<EOF
prefix=$SKIA_PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: skia
Description: 2D graphics library
Version: 146.20260602
Libs: -L\${libdir} -lskia
Cflags: -I\${includedir}/skia -I\${includedir}
EOF
```

Verify the prefix with `PKG_CONFIG_PATH="$SKIA_PREFIX/lib/pkgconfig" pkg-config --cflags --libs --modversion skia` (it should print `146.20260602`).

### Extra Wayland packages required on Debian 13 (stable)

Skia `chrome/m146` compiles cleanly on Debian 13 (`g++` 14.2, glibc `2.41`), and `libskia.so` only requires glibc symbols up to `GLIBC_2.38`. However, Debian 13's stock Wayland packages are older than `pwayl` (`32f4c6e`) requires:

| Package | Debian 13 | Required by `pwayl` |
|---|---|---|
| `wayland-protocols` | `1.44` | `>= 1.45` (`configure` check) |
| `libxkbcommon-dev` | `1.7.0` | `>= 1.10` (`configure` check) |
| `libwayland-dev` | `1.23.1` | `>= 1.24` (`src/pwaylterm.c` uses `WL_MAX_MESSAGE_SIZE`, although `configure.ac` only checks `>= 1.21`) |

On Debian 13, you must either backport those three packages or build them into a second private prefix (for example `$HOME/.local/pwayl-deps`, requires `meson`):

```sh
PWAYL_DEPS="$HOME/.local/pwayl-deps"

git clone --depth 1 --branch 1.24.0 https://gitlab.freedesktop.org/wayland/wayland.git
meson setup wayland/build wayland --prefix="$PWAYL_DEPS" -Ddocumentation=false -Dtests=false
meson compile -C wayland/build && meson install -C wayland/build

git clone --depth 1 --branch 1.45 https://gitlab.freedesktop.org/wayland/wayland-protocols.git
meson setup wayland-protocols/build wayland-protocols --prefix="$PWAYL_DEPS" -Dtests=false
meson install -C wayland-protocols/build

git clone --depth 1 --branch xkbcommon-1.10.0 https://github.com/xkbcommon/libxkbcommon.git
meson setup libxkbcommon/build libxkbcommon --prefix="$PWAYL_DEPS" \
  -Denable-docs=false -Denable-x11=false -Denable-wayland=false \
  -Denable-tools=false -Denable-bash-completion=false
meson compile -C libxkbcommon/build && meson install -C libxkbcommon/build
```

### Pointing `make test-emacs-pwayl` or `configure` at your prefix

Pass `SKIA_PREFIX` to `make test-emacs-pwayl` so [`tests/env/test-emacs.sh`](../tests/env/test-emacs.sh) skips the Debian `.deb` download and links against your self-built prefix:

```sh
SKIA_PREFIX="$HOME/.local/skia" make test-emacs-pwayl
```

If you also built the three newer Wayland dependencies into `$PWAYL_DEPS` on Debian 13, prepend them on the same invocation:

```sh
SKIA_PREFIX="$HOME/.local/skia" \
PATH="$PWAYL_DEPS/bin:$PATH" \
PKG_CONFIG_PATH="$PWAYL_DEPS/lib/x86_64-linux-gnu/pkgconfig:$PWAYL_DEPS/share/pkgconfig" \
LDFLAGS="-Wl,-rpath,$PWAYL_DEPS/lib/x86_64-linux-gnu" \
make test-emacs-pwayl
```

If you are configuring `pwayl` manually outside `make test-emacs-pwayl`, point `PKG_CONFIG_PATH` at `$SKIA_PREFIX/lib/pkgconfig` and embed an `rpath` (or export `LD_LIBRARY_PATH="$SKIA_PREFIX/lib"` at runtime):

```sh
PKG_CONFIG_PATH="$SKIA_PREFIX/lib/pkgconfig" \
./configure --prefix="$HOME/.local/pwayl" \
  --with-pwayl --with-modules --without-native-compilation \
  LDFLAGS="-Wl,-rpath,$SKIA_PREFIX/lib" CXX=g++ CXXFLAGS="-O2 -g"
```

### Time and disk space

Measured inside a Debian 13 build environment on a 96-core host:

- **Skia checkout + `tools/git-sync-deps`:** ~1 min wall time (`~7 s` shallow Skia clone, `~55 s` `git-sync-deps`), ~7.5 GB on disk (`third_party/externals/` clones repositories for all platforms/backends; you can delete the Skia source tree after installing `$SKIA_PREFIX`).
- **Skia `gn gen` + `ninja -C out/Release skia`:** ~19 s on 96 cores (~2–5 min on an 8–16 core laptop); `out/Release` is ~36 MB (`libskia.so` is ~9.4 MB) and the installed `$SKIA_PREFIX` is ~14 MB.
- **Wayland deps (`wayland` 1.24.0, `wayland-protocols` 1.45, `libxkbcommon` 1.10.0):** < 30 s, ~4.1 MB installed.
- **`pwayl` Emacs (`configure && make && make install`):** ~2 min on 96 cores, ~617 MB build tree, ~155 MB installed.

### Troubleshooting

- **`pwayl: Debian's prebuilt libskia146 requires glibc >= 2.43`:** You ran `make test-emacs-pwayl` on an older distro without `SKIA_PREFIX`. Build Skia from source as above and pass `SKIA_PREFIX=...`.
- **`bin/activate-emsdk` fails with `tar: Cannot change ownership`:** Run `tools/git-sync-deps` with `GIT_SYNC_DEPS_SKIP_EMSDK=1`.
- **`configure` fails on `xkbcommon >= 1.10` or `wayland-protocols >= 1.45`, or `pwaylterm.c` fails with `'WL_MAX_MESSAGE_SIZE' undeclared`:** Your distro's Wayland packages are too old for `pwayl` (Debian 13 ships `1.7.0`, `1.44`, and `1.23.1`). Build the three newer packages into `$PWAYL_DEPS` and pass `PATH`, `PKG_CONFIG_PATH`, and `LDFLAGS` as shown above.
- **`configure` fails with `cannot link a class derived from an Skia class`:** Check that `skia.pc` `Cflags` includes both `-I${includedir}/skia` and `-I${includedir}` so `<skia/...>` headers resolve.
- **`error while loading shared libraries: libskia.so`:** Rebuild with `-Wl,-rpath,$SKIA_PREFIX/lib` in `LDFLAGS` or set `LD_LIBRARY_PATH="$SKIA_PREFIX/lib"`.

## Fast non-GPU checks

These run anywhere without a GPU display:

- `make lint` — byte-compiles `lisp/` and `tests/` with `byte-compile-error-on-warn t` and runs `checkdoc` on `lisp/`.
- `make test` — runs CTest: 14 Lisp ERT suites, C module unit and coalescing tests, C++ host unit tests (`ecef-chromium-flags-test`, `ecef-keys-test`, `ecef-wayland-wire-test`, `ecef-widevine-test`), and Python CLI/harness self-tests (`gpu-x-test`, `release-gate-test`, `fetch-widevine-test`, `ecef-crash-hang-test`, `ecef-wpt-smoke-test`, `ecef-ceftests-test`, `ecef-dist-smoke-test`, `ecef-fuzz-replay-test`).
- `make fuzz` — builds `tests/proto-fuzz` with Clang libFuzzer, ASan, and UBSan and fuzzes the wire protocol parser in `protocol/ecef_proto.h` (`FUZZ_TIME=600` by default). `make fuzz-replay` replays checked-in corpora and runs a 5 s short fuzz across `proto`, `wayland-wire`, and `ipc`.

## Private GPU displays (`tests/gpu_x.py`)

When running X11 GUI tests, `tests/run-test.sh` and `tests/run-suite.py` automatically start a private headless `gnome-shell` + rootful `Xwayland` server via `tests/gpu_x.py` (with a minimal private `dbus-daemon` to avoid host system-bus delays) and tear it down on exit.

Tests are restricted to dedicated display ranges (`:61-:63`, `:120-:145`, `:150-:174`, `:183-:199`; `:190-:199` by default). Protected interactive displays (`:0`, `:20`, and the caller's `$DISPLAY`) are always refused, and every test isolates `HOME`, `user-emacs-directory`, and all `XDG_*` directories inside its temporary output directory so `~/.emacs.d` is never read or modified.

## Core and extended E2E suites (`tests/run-suite.py`)

`tests/run-suite.py` schedules suites in parallel across up to four displays (`ECEF_TEST_JOBS`, default 4) using longest-processing-time-first ordering, followed by serial suites that need exclusive resources (such as camera `/dev/video10` or timing-sensitive checks).

- **Core hermetic suites (`--tier 1`, 48 suites, 0 retries):** Covers core lifecycle, X11 embedding, navigation, keyboard/mouse routing, link hints, caret mode, scrolling, focus/blur/modal escape, popups, dialogs, JS worlds, CSP sandboxing, permissions, WebRTC, camera, hardware video decode (`video-pixels`, `hwdec-mse`), flicker, non-blocking Emacs main loop, downloads, HiDPI `XSETTINGS`, bug reports, IME spot/hang checks, and `wpt-smoke`. All core suites talk only to local hermetic servers, get zero retries, and cannot be quarantined.
- **Extended suites (`--tier 2`, 84 suites):** Adds stress and process hygiene, `perf` / `perf@exwm`, EXWM coverage (`exwm-switch`, `exwm-full`, `exwm-hidpi`, `exwm-wsdel`, `exwm-crash`, plus `@exwm` ports), native Wayland EWM suites for both PGTK and `pwayl` Emacs (`ewm-real*`, `ewm-perm-edge*`, `ewm-features*`, `ewm-media*`, `ewm-ime*`, `ewm-hidpi*`, `ewm-focus-fuzz*`, `ewm-soak*`), `hidden-resources` across all four windowing targets, VA-API modifier and video-pixel matrices, visual goldens (SSIM >= 0.96), PipeWire screencast, and opt-in live-network QA (`youtube-ui`, `youtube-human`, `yt-nav`, `qa`, `cuj`).
- **Window-manager matrix (`--wm`):** `--wm default` runs WM-sensitive suites under `xfwm4`; `--wm all` expands them across `none`, `xfwm4`, `mutter-like`, and `exwm`.

Only live-network suites may retry (`--retries=2`, logged as `FLAKY`) or be listed in `tests/quarantine.txt` with a written reason. Hermetic flakes are always root-caused.

## Containerized office-server E2E (`make test-office`)

For nightly and pre-release validation against real collaborative office servers, [`tests/office-server/run-office-server.py`](../tests/office-server/run-office-server.py) starts pinned rootless Podman containers (immutable `@sha256` digests in [`tests/env/versions.mk`](../tests/env/versions.mk)) and drives [`tests/office-server.el`](../tests/office-server.el) on a private GPU display:

- **Isolation & hygiene:** Containers run rootless (`podman run --rm`) without `--privileged` or host networking, with all ports bound strictly to `127.0.0.1`. Signal/`atexit`/`finally` teardown verifies zero leftover `ecef-office-*` containers after every run. If `podman` is not installed (for example, on minimal build hosts), `make test-office` prints `SKIP` and exits `0`.
- **Covered servers:**
  - **Etherpad:** ASCII typing + `fcitx5-chewing` IME verified via server-side `/export/txt`, `Ctrl+B` bold formatting verified in `/export/html`, real browser download exports (`.txt`, `.html`, `.docx`, `.pdf`) parsed and verified, and live two-buffer collaborative editing across concurrent `ecef` views.
  - **Collabora Online CODE:** Paired with an in-process `127.0.0.1` WOPI host forwarded via rootless `pasta -T`; verifies typing, `Ctrl+B` formatting, `Ctrl+S` WOPI `PutFile` save, and `.odt` export `content.xml` verification.
  - **OnlyOffice DocumentServer:** Runs with `JWT_ENABLED=false` and `ALLOW_PRIVATE_IP_ADDRESS=true` on `127.0.0.1`, paired with an in-process `DocsAPI.DocEditor` callback host forwarded via rootless `pasta -T`; verifies `.docx` editing, `Ctrl+B` formatting, `Ctrl+S` forcesave callback, and OOXML `word/document.xml` export roundtrip.
  - **CryptPad:** Evaluated and skipped cleanly without external `config.js`/`infra.js` (`CPAD_MAIN_DOMAIN`, `CPAD_SANDBOX_DOMAIN`, `httpAddress`) because the default image resets HTTP connections on port 3000 without custom configuration.

```sh
make test-office                                   # run all working office containers
make test-office OFFICE_APPS=etherpad              # run only Etherpad
ECEF_TEST_DISPLAY=:191 make test-office            # select a specific private GPU display
```

## Sanitizers

`tests/release-gate.py` builds isolated ASan+UBSan (`-fsanitize=address,undefined`) and TSan (`-fsanitize=thread`) versions of `ecef-module.so` and `ecef-host`, runs CTest, and runs the full core hermetic E2E suite against them (`ECEF_TEST_PRELOAD`, `ECEF_TEST_SAN`). `ecef-test-lib.el` clears `LD_PRELOAD` after Emacs starts so Chromium helper subprocesses do not inherit sanitizer preloads. `tests/tsan.supp` is strictly limited to documented uninstrumented third-party libraries; races in our own C or C++ code are fixed, never suppressed.

## Release gate (`make gate` / `--phases functional,journeys,performance,soak`)

`make gate` (`tests/release-gate.py`) runs four phases (`--phases functional,journeys,performance,soak`) and writes `summary.json`, `report.html`, `soak-resources.{csv,svg}`, and `perf/` to `~/.cache/ecef/release-gate/<ver>/`:

1. **`functional`:** `make lint`, CTest, core hermetic suites (including `wpt-smoke`: 51 curated upstream Web Platform Tests across 13 embedder categories), `fuzz-replay`, `ceftests` (761 Alloy non-OSR upstream CEF tests covering our engine patches), `dist-smoke` (relocatable tarball extract -> no-op `make` -> `make check` -> GPU first paint), full ASan+UBSan and TSan E2E, 600 s `proto-fuzz`, extended suites (including PGTK and `pwayl` EWM and EXWM), and the `--wm` matrix. `tests/run-test.sh` also checks Crashpad/coredumps/logs automatically and captures pre-kill `gdb`/`eu-stack` backtraces on hangs.
2. **`journeys`:** 17 end-to-end user-journey recordings captured with `ffmpeg -nostdin` at 30 fps across X11 reparent, HiDPI 2x, EXWM, EWM PGTK/`pwayl`, flicker, IME, and live-site navigation, scored by frame/SSIM visual checks.
3. **`performance`:** Quiet-machine interleaved benchmarks (`bench/bench.py`, `bench/bench-chrome.py`, `bench/bench-std.py`, `bench/bench-power.py`) compared via Mann-Whitney U against the previous release or `tests/baselines.json`.
4. **`soak`:** 60-minute X11 soak, 2,000-step `focus-fuzz` across window managers, and 600-second PGTK and `pwayl` EWM soaks, sampling RSS/PSS/FD/memfd/X-resource/CPU curves and failing if any steady-state resource grows more than 5%.

Use `make gate GATE_ARGS="--profile smoke"` for a fast end-to-end check of all four phases. For detailed suite lists and environment variables, see [tests/README.md](../tests/README.md).
