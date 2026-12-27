# Testing Harness & Debugging Procedures

Operational guide for running unit tests, GPU E2E suites, sanitizers, dogfooding, and visual-issue captures.

---

## 1. Display & Isolation Rules

- Allowed private GPU X displays: `:61-:63`, `:120-:145`, `:150-:174`, `:183-:199` (default pool `:190-:199`).
- Protected displays (`:0`, `:20`, `$DISPLAY`): ALWAYS refused by `tests/gpu_x.py` and `tests/run-test.sh`.
- **Allowlist environment isolation (`tests/test_isolation.py`):** All test entrypoints (`run-test.sh`, `ewm-*.sh`, `hidden-resources-ewm.sh`, `run-suite.py`, `cuj/runner.py`, `cuj/ewm_cuj.py`, `gpu_x.py`, `wayland_portal_e2e.py`, `wayland-xwayland-session.sh`, `screencast/session.sh`, `test_dist_smoke.py`, `test_native_install.py`, `bench/bench*.py`) build child environments from an explicit allowlist (`build_clean_env` / `clean-exec` / `scrub-shell`), so ambient desktop, display, toolkit, input-method, D-Bus, and audio variables (`GDK_BACKEND`, `XDG_SESSION_TYPE`, `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS`, `QT_QPA_PLATFORM`, `PULSE_*`, `PIPEWIRE_*`, `DISPLAY`, `WAYLAND_DISPLAY`, `GTK_IM_MODULE`, `XMODIFIERS`, etc.) are never inherited.
- **Private PipeWire + WirePlumber + pipewire-pulse audio rig (`tests/test_isolation.py`):** Test runs spawn an isolated `pipewire` + `wireplumber` + `pipewire-pulse` stack inside a private temp dir (with isolated `HOME`/`XDG_*`/`XDG_RUNTIME_DIR`, `GSETTINGS_BACKEND=memory`, and private D-Bus daemons), configured with a default null sink (`ecef_null_sink`) and virtual mic source (`ecef_null_source`). Audio playback and capture work deterministically and silently without touching the user's real desktop audio or `$HOME`. Nested invocations reuse an active `ECEF_PRIVATE_AUDIO_DIR` via `--reuse` (while user-journey runs create their own per-run rig to avoid sink collisions). Teardown kills only exact spawned process groups and removes the temp dir.
- **Isolation guard test (`tests/test_harness_isolation.py`, registered in `CMakeLists.txt` as `ecef-harness-isolation-test`):** Run by `make test`; verifies allowlist scrubbing, zero hardcoded `/run/user/` audio paths, live 440 Hz tone capture on the private null sink monitor with zero leaked sink-inputs on any ambient audio server, real `$HOME` hygiene, and clean PID/temp-dir teardown.
- `run-test.sh` isolates `HOME`, `user-emacs-directory`, and `XDG_*` inside `$ECEF_TEST_OUT_DIR` (`/tmp/ecef-test-<pid>`). Clean up `/tmp/ecef-test-*` after ad-hoc runs.
- Test environment (all GUI setups): `make test-emacs` once per checkout, then `make test-emacs-check` before any GPU run. See §2 below.

---

## 2. Pinned Test Environment (`make test-emacs`)

Pins: `tests/env/versions.mk` (one WHY comment per pin). Builder/checker: `tests/env/test-emacs.sh`. Patches applied to EWM: `tests/env/patches/ewm-*.patch` (WHY header in each).

| Target | Builds | Output |
|---|---|---|
| `make test-emacs` | all five below | |
| `make test-emacs-notk` | no-toolkit X11 Emacs | `$ECEF_EWM_EMACS_DIR/notk/bin/emacs` |
| `make test-emacs-pwayl` | `pwayl` Emacs + private Skia | `$ECEF_EWM_EMACS_DIR/pwayl/bin/emacs` |
| `make test-emacs-pgtk` | PGTK Emacs | `$ECEF_EWM_EMACS_DIR/pgtk/bin/emacs` |
| `make test-emacs-ewm` | EWM Lisp + `libewm_core.so` (debug) | `$ECEF_TEST_ELPA/ewm/src` |
| `make test-emacs-exwm` | EXWM + xelb (signed ELPA tarballs) | `$ECEF_TEST_ELPA/{exwm,xelb}-*` |
| `make test-emacs-check` | status only; exit 0 | |

Dirs: `ECEF_EWM_EMACS_DIR` (default `${XDG_CACHE_HOME:-~/.cache}/ecef-test-emacs`), `ECEF_TEST_ELPA` (default `${XDG_CACHE_HOME:-~/.cache}/ecef-test-elpa`). `JOBS=N` caps build parallelism. `TEST_EMACS_FORCE=1` rebuilds.

Rules:
1. Never point a test at an unpinned Emacs/EWM/EXWM when reporting results; `make test-emacs-check` must show all `OK`.
2. Idempotent: matching builds are skipped (or adopted, if built by hand with identical pins) and get a `BUILD-MANIFEST`. Logs: `$ECEF_EWM_EMACS_DIR/logs/<variant>.log`.
3. Missing variant: `make test` / `make gate` print a banner, and that setup's suites `SKIP`. A missing `notk` Emacs falls back to `emacs` on `PATH` (the banner says so). `make release-gate` and `release-gate.py --profile full` refuse to start unless all variants are `OK`.
4. Build deps: `make deps` (sudo, user-invoked only). Heavy builds go to a build host; never build into the dirs a running gate is using (use a throwaway `ECEF_EWM_EMACS_DIR`/`ECEF_TEST_ELPA`).
5. Bumping a pin: edit `versions.mk` + its WHY comment, run `make test-emacs`, then a green run of the affected suites (`ewm-real`, `ewm-real-pwayl` for EWM/pwayl/PGTK; EXWM suites for EXWM). For EWM, also re-check `git apply --check` of every `tests/env/patches/ewm-*.patch`.
6. Typical times (96-core build host, `JOBS=32`): see the table in `AGENTS.md` §4.

---

## 3. Test Commands & Pass Bar

```sh
make lint                                                  # 0 warnings, checkdoc clean
make test                                                  # 100% CTest pass
make fuzz-replay                                           # corpus replay + 5s fuzz (proto/wayland-wire/ipc)
make fuzz FUZZ_TIME=600                                    # 0 crashes/leaks/UB
make wpt-smoke                                             # 51 curated WPT tests (13 embedder categories)
make ceftests                                              # 761 Alloy non-OSR ceftests
make dist-smoke                                            # tarball extract -> no-op make -> make check -> GPU first paint
python3 tests/test_dist_smoke.py --tarball T --native-tarball N --display :19N  # + native bundle package layout, byte-identical binaries
python3 tests/test_native_install.py --native-tarball N --display :19N         # package-vc / ELPA / use-package :vc + bundle install, private homes
python3 tests/run-suite.py --tier 1                        # 50 core hermetic suites (incl. wpt-smoke), 0 retries
python3 tests/run-suite.py --tier 2                        # 84 extended suites (EXWM, EWM, matrices, QA; parallel with resource locks)
python3 tests/run-suite.py --wm all keys focus             # none, xfwm4, mutter-like, exwm
ECEF_TEST_DISPLAY=:190 ./tests/run-test.sh <suite>         # single suite
./tests/ewm-real.sh                                        # EWM PGTK (auto-discovers ECEF_EWM_EMACS_DIR)
ECEF_EWM_EMACS="${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/pwayl/bin/emacs" ./tests/ewm-real.sh
```

**Pass bar:**
- Hermetic suites: **0 retries, 0 failures, cannot be quarantined.** Root-cause every flake.
- Live-network suites (`cuj`, `gpu`, `youtube-ui`, `youtube-human`, `yt-nav`, `qa`): max 2 retries (`FLAKY` logged in `tests/flake-history.jsonl`); quarantine in `tests/quarantine.txt` requires a written reason.
- Sanitizers (`ASan+UBSan`, `TSan`): 0 errors, 0 races in our code. `tests/tsan.supp` is strictly for documented uninstrumented third-party libraries.
- Never loosen test assertions or gate thresholds without data and an ADR.
- **End-to-end outcome verification:** Every test must assert the observable end-to-end outcome, not merely that a page opened or an API resolved:
  - typing: exact text read back from the document model; IME: committed characters;
  - clipboard: exact payload received on the other side (with HTML formatting preserved where expected);
  - shortcuts: formatting or undo/redo state actually changed;
  - upload: server received the file with a matching hash;
  - export/download: file exists, has the expected type, opens/parses, and matches expected content;
  - print: PDF exists and contains the expected text;
  - presentation fullscreen: actual fullscreen window geometry and clean exit;
  - popup/OAuth: `postMessage` delivered and opener state updated;
  - notifications: displayed/delivered;
  - screen/window share: received pixels match the chosen source;
  - camera/mic: frames or tones received;
  - calendar: event appears at the expected time after create/drag/resize.
- **Per-app feature inventory:** For multi-feature application suites, maintain a feature inventory marking each main feature covered or not covered (with a reason) so coverage gaps remain visible.
- **Parallel GPU scheduling:** `tests/run-suite.py` runs GPU/WM/EWM suites in parallel by default across private displays `:190–:199` (up to 8 X11 displays + 2 concurrent headless EWM workers without consuming X displays), serializing only `/dev/video10` camera users, capping live-network concurrency at 2, and keeping only quiet perf suites (`perf`, `perf@exwm`) exclusive. Pass `--serial` for serial debugging.

### Feature & User-Journey Coverage Map

| Feature / Subsystem | Authoritative Tests | Platforms |
|---|---|---|
| Lisp UI, keymaps, settings, docs, hygiene | `make lint`, `ctest` (`ecef-lisp*`, `doc-sync`, `doc-dev`), `daily-driver-lisp` | Batch + X11 |
| C11 module, IPC framing, coalescing, watchdog | `ctest` (`ecef-module*`, host unit tests), `fuzz-replay`, `fuzz`, `nonblocking`, `lifecycle` | C11 / C++20 + X11 |
| Window lifecycle, crash/hang recovery, multi-view | `lifecycle`, `exwm-crash`, `exwm-switch`, `host-tests`, `ewm-real{,-pwayl}` | `xfwm4`, EXWM, EWM |
| X11 embedding, splits, reparent, WM focus policies | `embed`, `click-blur`, `focus`, `focus-race`, `escape-modal`, `wm-matrix` (`mutter-like`), `exwm-full`, `exwm-wsdel`, `fullscreen-{xfwm4,exwm}` | `xfwm4`, `mutter-like`, EXWM |
| Keyboard, mouse, hints, caret, scroll | `keys`, `mouse`, `mouse-ext`, `hints`, `keyboard-coverage`, `caret`, `hover`, `scroll-e2e`, `features` (+ `@exwm`) | `xfwm4`, `mutter-like`, EXWM |
| IME (XIM fcitx5-chewing & Wayland `text-input-v3`) | `ime`, `ime-spot`, `ime-hang`, `ime-restart` (+ `@exwm`), `office-ime`, `ewm-ime{,-pwayl}`, `wayland-session` | `xfwm4`, EXWM, EWM, Wayland+Xw |
| Permissions, dialogs, popups, sandbox, CSP, prompts | `sandbox`, `csp-sandbox`, `permissions`, `perm-edge`, `perm-edge-exwm@exwm`, `ewm-perm-edge{,-pwayl}`, `dialogs`, `popups`, `popup-ext`, `lost-release`, `ui-prompts`, `search-submit` | All 4 Emacs envs + `mutter-like` |
| Downloads, PDF, JS worlds, plugins, bug-report, nav | `nav`, `js-world`, `downloads-ext`, `downloads-web`, `plugins`, `bug-report`, `daily-driver`, `wpt-smoke`, `ewm-features{,-pwayl}` | `xfwm4`, EXWM, EWM |
| HiDPI scaling & visual goldens | `scale@{xfwm4,exwm}`, `xsettings-scale`, `exwm-hidpi`, `ewm-hidpi{,-pwayl}`, `goldens`, `flicker` | `xfwm4`, EXWM, EWM |
| Video decode (VA-API/SW), MSE, pixels & pacing | `vaapi-modifier`, `ihd-contract`, `video`, `video-pixels`, `video-pixels-matrix`, `hwdec-mse` (+ `@exwm`), `ewm-media{,-pwayl}`, `wayland-session`, `gpu-required` | X11, EXWM, EWM, Wayland+Xw |
| Camera, WebRTC, audio, screencast | `camera`, `webrtc`, `screen-share-source@{xfwm4,exwm}`, `screencast`, `wayland-session`, `cuj@ewm-{pgtk,pwayl}` | X11, EXWM, EWM, Wayland+Xw |
| Resource bounds, hidden-tab freeze, stability | `hidden-resources@{xfwm4,exwm}`, `hidden-resources-ewm{,-pwayl}`, `procs`, `stress`, `perf`, `soak`, `focus-fuzz` | All 4 Emacs envs |
| Productivity, community, upstream patches, tarball | `office`, `office-ime`, `make test-office`, `community`, `ceftests`, `dist-smoke`, `journeys` | All 4 Emacs envs |

---

## 4. Dogfood Harness Usage

Before a release candidate freeze, run multi-persona interactive dogfooding against the release build in `build/` (never copying gigabytes of CEF deps):

- **Prerequisite:** Verify `ECEF_PERF_LOCK` is free (`flock -n "${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}" true`).
- **Platform coverage:** No-toolkit X11 (multi-window media, downloads/PDFs, WebRTC/Meet, general browsing, CJK IME), `pwayl` + EWM, PGTK + EWM, and EXWM (HiDPI 2x).
- **Operational constraints:**
  - Isolate `HOME` and `XDG_*` per persona (avoids `~/.pki/nssdb` PKCS#11 stalls).
  - On X11 Emacs IME personas, pass `XMODIFIERS`/`GTK_IM_MODULE` only to `ecef-host` (never to X11 Emacs) to avoid libX11 XIM freezes on `fcitx5` restart.
  - Serialize personas using `/dev/video10` (camera) so only one runs at a time.
  - Wire PipeWire + `xdg-desktop-portal` env for EWM screen-share personas.
- **Triage:** Fix all P0 and actionable P1 issues with hermetic regression tests before freezing.

---

## 5. Visual and Timing Issues (Video-First Rule)

For ANY visual or timing UX bug (flicker, jank, stutter, frame pacing, tearing, white flash, cursor glitch, input lag):

1. **Record before theorizing:** Capture screen video at or above display refresh rate using `ffmpeg -nostdin` (`</dev/null`) side-by-side with Google Chrome on the exact same frame-numbered content (see `tests/video-pacing-probe.html` and `tests/video_pacing_test.py`).
2. **Analyze frame-by-frame:** Extract timestamps/frame numbers into a CSV and inspect the exact anomalous frames rather than guessing from logs.
3. **Keep artifacts:** Preserve the video and CSV evidence with the investigation.
4. **Add a regression test:** Encode the exact failure signature into a hermetic test (or `video_pacing_test.py` / `flicker.el` / `goldens.el`) before closing.
