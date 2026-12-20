# ecef end-to-end, unit, and release-gate tests

Automated GUI and unit tests for `ecef` (`ecef-module.so` + `ecef-host` +
`lisp/ecef*.el`). GUI tests run Emacs (`$ECEF_TEST_EMACS`, `$EMACS`,
`../build-notk/src/emacs`, or `emacs` on `PATH`) on private GPU X displays,
and drive the browser via real X11 input (`xdotool`) or real Wayland/EWM
headless input (`ewm-real.sh`).

`ecef` is GPU-only (no software rendering fallback), so X11 test displays must
provide DRI3 and GLX on a hardware render node (`/dev/dri/renderD*`); Xvfb
does not. When no X server is running on a test display, `run-test.sh` and
`run-suite.py` start a private GPU X server via `tests/gpu_x.py` (headless
`gnome-shell` + rootful `Xwayland`) and always tear it down on exit.

## Required system packages

- Build & runtime: `cmake`, `ninja-build`, `gcc`/`g++` (or `clang` for
  libFuzzer), `pkg-config`, `patch`, `libxcb1-dev`, `python3`,
  `python3-numpy`, `python3-pil`, `python3-gi`.
- Display & X11 input/inspection: `gnome-shell`, `xwayland`, `xfwm4`,
  `dbus-x11`, `xdpyinfo`, `xprop`, `xwininfo`, `xrdb`, `xrestop`, `xdotool`,
  `imagemagick` (`import`), `xterm` (for EXWM mixed-client tests), `openssl`,
  `psmisc` (`fuser`).
- Media & recording: `ffmpeg` (with `libvpx`/`libx264`/`x11grab`), `vainfo`
  (VA-API checks), `pulseaudio-utils` (`pactl`/`parec`), `pipewire` /
  `wireplumber` (`screencast`/`webrtc`), `v4l2loopback` (`/dev/video10` for
  `camera`).
- IME suites (`ime*`): `fcitx5`, `fcitx5-chewing` (optional, skips cleanly
  if unavailable).
- Crash backtraces & sanitizers: `gdb`, `libasan` / `libubsan` / `libtsan`
  (from GCC/Clang).
- EWM Wayland suites (`ewm-real`, `ewm-real-pwayl`): Rust toolchain +
  Wayland/Smithay build deps and self-built PGTK/pwayl Emacs binaries.

## Displays policy

- **Allowed ranges**: `gpu_x.py` and `run-test.sh` restrict private X
  displays to `:61-:63`, `:120-:145`, `:150-:174`, and `:183-:199`
  (`run-suite.py` probes free displays in `:190-:199` by default;
  `run-test.sh` defaults to `:190`).
- **Protected displays**: `:0`, `:20`, and the caller's `$DISPLAY` are
  always refused so tests never hijack or inject input into an interactive
  desktop session.
- **Overriding**: set `ECEF_TEST_DISPLAY=:190` for `run-test.sh`, or
  `ECEF_TEST_DISPLAYS=":190 :191 :192 :193"` for `run-suite.py` and
  `release-gate.py`.

## Quick commands

```sh
make test                      # CTest unit + Lisp ERT + install tests
make lint                      # byte-compile lisp/ & tests/ (error-on-warn) + checkdoc lisp/
make fuzz                      # build and run tests/proto-fuzz (FUZZ_TIME=600)
python3 tests/run-suite.py --tier 1          # Hermetic functional suites
python3 tests/run-suite.py --tier 2          # Platform, stress, WM/EXWM/EWM, media, goldens, live-net QA, CUJs
python3 tests/run-suite.py --tier all        # All functional & platform suites
python3 tests/run-suite.py --wm all keys     # WM matrix: none, xfwm4, mutter-like, exwm
python3 tests/gpu-x-test.py                  # hermetic unit tests for gpu_x.py
python3 tests/release-gate-test.py           # hermetic unit tests for release-gate.py
make gate                                    # Full release gate (functional, journeys, performance, soak) -> ~/.cache/ecef/release-gate/<ver>/
make gate GATE_ARGS="--profile smoke"        # fast end-to-end verification
```

Run a single suite with `tests/run-test.sh NAME`:

- **Core / Navigation / JS**: `lifecycle`, `embed`, `nav`, `js-world`,
  `search-submit`, `plugins`, `framehidden`, `bug-report`.
- **Input / Focus / Popups**: `keys`, `mouse`, `mouse-ext`, `hints`,
  `keyboard-coverage`, `caret`, `hover`, `dialogs`, `popups`, `popup-ext`,
  `lost-release`, `ui-prompts`, `escape-modal`, `click-blur`, `focus`,
  `focus-race`, `focus-fuzz`, `scroll-e2e`, `csp-sandbox`.
- **Permissions / Media / GPU / Visual**: `permissions`, `perm-edge`,
  `camera`, `webrtc`, `video`, `video-pixels`, `hwdec-mse`, `flicker`,
  `nonblocking`, `perf`, `stress`, `procs`, `features`, `downloads-ext`,
  `scale`, `xsettings-scale`, `gpu-required`, `hidden-resources`, `goldens`,
  `vaapi-modifier`, `screencast`.
- **IME**: `ime`, `ime-hang`, `ime-spot`, `ime-restart` (via `tests/ime-run.sh`).
- **Live-network QA**: `gpu`, `youtube-ui`, `youtube-human`, `yt-nav`,
  `qa` (`tests/qa-run.sh`, parts `sites`, `multi`, `perf`, `heap`, `idle`).

## Suites, suite groups, and the `--wm` matrix (`run-suite.py`)

`tests/run-suite.py` schedules suites in parallel across up to 4 displays
(`ECEF_TEST_JOBS`, default 4) using LPT ordering, then runs `SERIAL_SUITES`
sequentially.

- **Hermetic functional suites (`--tier 1`, 50 suites, 0 retries)**:
  `lifecycle`, `embed`, `keys`, `mouse`, `hints`, `nav`, `js-world`,
  `permissions`, `dialogs`, `popups`, `camera`, `webrtc`, `video`,
  `video-pixels`, `flicker`, `nonblocking`, `features`, `scroll-e2e`,
  `escape-modal`, `click-blur`, `focus-race`, `focus-fuzz`, `mouse-ext`,
  `popup-ext`, `csp-sandbox`, `perm-edge`, `scale`, `bug-report`,
  `framehidden`, `gpu-required`, `lost-release`, `search-submit`,
  `xsettings-scale`, `ui-prompts`, `downloads-ext`, `plugins`,
  `gpu-x-test`, `release-gate-test`, `caret`, `focus`, `hover`,
  `keyboard-coverage`, `hwdec-mse`, `ime-spot`, `ime-hang`.
- **Extended platform, stress, media, and live-network suites (`--tier 2`, 84 suites)**:
  `stress`, `procs`, `perf`, `perf@exwm`, `host-tests`, `fullscreen-xfwm4`,
  `fullscreen-exwm`, `exwm-switch`, `exwm-full`, `exwm-hidpi`, `exwm-wsdel`,
  `exwm-crash`, `perm-edge-exwm@exwm`, `ui-prompts@exwm`,
  `downloads-ext@exwm`, `search-submit@exwm`, `lost-release@exwm`,
  `bug-report@exwm`, `hints@exwm`, `caret@exwm`, `keys@exwm`, `focus@exwm`,
  `dialogs@exwm`, `popups@exwm`, `popup-ext@exwm`, `plugins@exwm`,
  `mouse-ext@exwm`, `escape-modal@exwm`, `hover@exwm`,
  `keyboard-coverage@exwm`, `features@exwm`, `nav@exwm`, `js-world@exwm`,
  `nonblocking@exwm`, `lifecycle@exwm`, `permissions@exwm`, `scale@exwm`,
  `focus-fuzz@exwm`, `focus-fuzz@ime`, `ewm-real`, `ewm-real-pwayl`,
  `ewm-perm-edge`, `ewm-perm-edge-pwayl`, `ewm-features`,
  `ewm-features-pwayl`, `ewm-media`, `ewm-media-pwayl`, `ewm-soak`,
  `ewm-soak-pwayl`, `ewm-ime`, `ewm-ime-pwayl`, `ewm-focus-fuzz`,
  `ewm-focus-fuzz-pwayl`, `ewm-hidpi`, `ewm-hidpi-pwayl`,
  `hidden-resources@xfwm4`, `hidden-resources@exwm`, `hidden-resources-ewm`,
  `hidden-resources-ewm-pwayl`, `ime`, `ime-restart`, `ime@exwm`,
  `ime-spot@exwm`, `ime-hang@exwm`, `ime-restart@exwm`, `video-pixels-matrix`,
  `vaapi-modifier`, `hwdec-mse@xfwm4`, `hwdec-mse@exwm`, `goldens`,
  `goldens@xfwm4`, `screencast`, `gpu`, `youtube-ui`, `youtube-human`,
  `yt-nav`, `qa`, `cuj`, `cuj@hidpi`, `cuj@exwm`, `cuj@ewm-pgtk`,
  `cuj@ewm-pwayl`.
- **`--wm` matrix (`WM_SENSITIVE_SUITES`)**:
  - `--wm default` (default): runs `WM_SENSITIVE_SUITES` under `xfwm4`
    click-to-focus (`suite@xfwm4`).
  - `--wm none|xfwm4|mutter-like|exwm`: forces a specific X11 WM policy.
  - `--wm all`: expands every `WM_SENSITIVE_SUITES` entry across all four
    modes (`none`, `xfwm4`, `mutter-like`, `exwm`).

## Hermetic ELPA & EXWM (`ECEF_TEST_ELPA`)

`run-test.sh` loads `tests/test-init.el` (`emacs -Q -l tests/test-init.el`),
which isolates `package-user-dir` to `ECEF_TEST_ELPA` (default:
`$XDG_CACHE_HOME/ecef-test-elpa`, or `~/.cache/ecef-test-elpa`)
and never reads or modifies `~/.emacs.d`. Prefetch
`xelb` (>= 0.18) and `exwm` (>= 0.28) once with:

```sh
emacs -Q --batch -l tests/test-init.el -f ecef-test-install-deps
```

When `ECEF_TEST_WM=exwm` or `ECEF_TEST_EXWM=1`, `ecef-test-lib.el` loads
`xelb`/`exwm` from `ECEF_TEST_EXWM_DIR` or `ECEF_TEST_ELPA` and starts EXWM
inside the test Emacs process (`exwm-switch`, `exwm-full`, `exwm-hidpi`,
`exwm-wsdel`, `exwm-crash`, `perf@exwm`, `focus-fuzz@exwm`, `fullscreen-exwm`,
and `@exwm` suite ports).

## EWM Wayland testing (PGTK + `pwayl`)

`tests/ewm-real.sh` tests `ecef` in Wayland top-level mode (`ewm-surface-mode`
+ `ecef-page-mode`) inside real headless EWM (`EWM_BACKEND=headless`,
cached under `ECEF_EWM_CACHE`, default `~/.cache/ecef-test-elpa/ewm`):

- **PGTK Emacs** (`ewm-real`): auto-discovered from `ECEF_EWM_EMACS`,
  `ECEF_TEST_EMACS_PGTK`, or `${ECEF_EWM_EMACS_DIR:-~/.cache/ecef-test-emacs}/pgtk/bin/emacs`.
- **`pwayl` native Wayland Emacs** (`ewm-real-pwayl`): auto-discovered from
  `ECEF_TEST_EMACS_PWAYL` or `${ECEF_EWM_EMACS_DIR:-~/.cache/ecef-test-emacs}/pwayl/bin/emacs`
  (reported as `SKIP` when no `pwayl` Emacs binary is present).
- Setting `ECEF_EWM_SOAK_SECS=N` (or running `ewm-soak` / `ewm-soak-pwayl` via
  `run-suite.py`) runs `tests/ewm-soak.el` (`ecef-ewm-soak-run`: multi-view
  navigation/video/splits/hints/churn + `soak-samples.jsonl` resource-growth
  verification).

## Outputs and crash diagnostics (`run-test.sh`)

All outputs go to `$ECEF_TEST_OUT_DIR` (default `/tmp/ecef-test-<pid>`),
keeping `user-emacs-directory` and all `XDG_*` dirs (`XDG_DATA_HOME`,
`XDG_CACHE_HOME`, `XDG_CONFIG_HOME`, `XDG_STATE_HOME`) isolated inside `$OUT`:

- `NAME.result`: `PASS` / `FAIL` / `SKIP` lines
- `NAME.stderr`: Emacs stderr + `ecef-test-log`
- `NAME*.png`: screenshots on timeout or `ecef-test-screenshot`
- `NAME.san.<pid>`: ASan/UBSan/TSan reports when `ECEF_TEST_SAN` is set
- `NAME-backtrace-<pid>.txt`: automatic `gdb` backtraces (`bt` +
  `thread apply all bt`) from `coredumpctl` or local `core*` dumps on crash

## Flake handling, retries, and quarantine (`run-suite.py`)

- **Hermetic suites always get 0 retries** and cannot be quarantined.
- **Live-network suites** (`cuj`, `gpu`, `youtube-ui`, `youtube-human`,
  `yt-nav`, `qa`) support `--retries=N` (default `2`); passing on a retry
  is reported as `FLAKY` and logged in `tests/flake-history.jsonl`.
  `qa-perf-video-dropped-frames` is informational (still logged, non-gating)
  because standalone Chrome 159 drops 3.65% median (4.32% max) on live YouTube
  over headless `GpuX+xfwm4`; the hermetic local 1080p60 (`0.0%` dropped vs
  Chrome `4.39%`) and `video-pixels` checks remain authoritative and gating.
- **Quarantine (`tests/quarantine.txt`)**: `<suite>:<check-name>  # <reason>`.
  Only live-network suites are accepted; every entry requires a written reason.

## Release gate (`tests/release-gate.py`) and profiles

`make gate` (or `python3 tests/release-gate.py`) runs four phases
(`functional`, `journeys`, `performance`, `soak`)
and writes `summary.json`, `report.html`, `soak-resources.{csv,svg}`, and
`perf/` to `~/.cache/ecef/release-gate/<ver>/` (`--releases-dir`), with bulky logs,
videos, and artifacts in `$XDG_CACHE_HOME/ecef/release-gate/<ver>/`:

- **Profiles (`--profile`)**:
  - `release` (default, alias `full`): full release qualification — all four Emacs environments (`notk`, `pwayl`+EWM, `pgtk`+EWM, EXWM), full ASan+UBSan & TSan E2E (CTest + hermetic functional suites), `600 s` `proto-fuzz` + `fuzz-replay`, `ceftests`, `dist-smoke`, deduplicated extended platform/safety suites + `mutter-like` `--wm` matrix (skipping `journeys`/`soak`-covered duplicates), 17 recorded `journeys` CUJs at 30 fps, full interleaved `performance` benchmarks (5–7 pairs), `60 min` X11 + `45 min` EXWM + `2×10 min` EWM soaks + 2000-step `focus-fuzz`.
  - `nightly`: same deduplicated suite set, 17 CUJs, full 5–7x `performance` benchmarks, and `60/45/10 min` soaks, plus `20 min × 3` fuzz targets (`proto`, `wayland-wire`, `ipc`).
  - `fast`: deduplicated suite set, `60 s × 3` fuzz targets, 17 CUJs, full 5–7x `performance` benchmarks, and shortened `15 min` X11 + `10 min` EXWM + `2×5 min` EWM soaks.
  - `smoke`: fast end-to-end verification (`lifecycle`, `embed`, `keys` for hermetic functional suites and sanitizer E2E, 5 s `proto-fuzz`, `stress` + `ewm-real` + `ewm-real-pwayl` for platform smoke, 5 recorded `journeys` CUJs at 15 fps, 1–2-run `performance` benchmarks, 0.5 min soak + 30-step `focus-fuzz` + 20 s PGTK/pwayl EWM soak).
- **Sanitizers & `tests/tsan.supp`**:
  `release-gate.py` builds isolated ASan+UBSan (`-fsanitize=address,undefined`)
  and TSan (`-fsanitize=thread`) builds of `ecef-module.so` + `ecef-host`,
  runs CTest, and runs `run-suite.py` E2E (`ECEF_TEST_PRELOAD`,
  `ECEF_TEST_SAN`, `ECEF_TEST_MODULE`, `ECEF_TEST_HOST`). `ecef-test-lib.el`
  clears `LD_PRELOAD` after Emacs starts so helper subprocesses do not
  inherit sanitizer preloads. `tests/tsan.supp` may only suppress
  uninstrumented third-party libraries (each with a documented reason); races
  in `ecef-module.c` or `host/*.cpp` must be fixed, never suppressed.
- **Performance & `PSS` memory gating (`bench/` + `tests/baselines.json`)**:
  The `performance` phase runs `bench/bench.py`, `bench/bench-chrome.py` (`reparent` + `exwm` + Chrome),
  `bench/bench-std.py` (Speedometer 3.1 / MotionMark 1.3.2 / JetStream 3.0),
  and `bench/bench-power.py` (GPU+VA-API vs SW video decode, measuring
  **CPU% and GPU%** efficiency — not power in watts/RAPL). Multi-process CEF
  maps `libcef.so` (~464 MB) into `ecef-host` and every `ecef-helper`
  (zygote/gpu-process/utility/renderer), so `RSS` double-counts identical
  read-only `Shared_Clean` pages across processes. Accordingly,
  `tests/baselines.json` and `release-gate.py` gate on quiet-machine total
  `PSS` (`pss_total_mb`) and per-view renderer `PSS` (`pss_web_per_view_mb`,
  filtered to `ecef-helper --type=renderer`), while keeping `pss_priv_mb`
  (`Pss_Anon + Pss_Shmem`), `pss_host_mb` (`ecef-host` alongside out-of-process
  `ecef-helper` GPU and utility helpers), `rss_host_mb`, and
  `rss_web_per_view_mb` reported as informational (`INFO-WORSE`).
