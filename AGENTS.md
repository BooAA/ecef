# AGENTS.md — ecef

Entry point for coding agents. Read this file first, then load only the procedure doc needed for your task.

- Architecture & reference manual: [docs/DESIGN.md](docs/DESIGN.md)
- Integration guide: [docs/integration-points.md](docs/integration-points.md)
- Decision records (accepted + rejected): [docs/DECISIONS.md](docs/DECISIONS.md)
- Procedures:
  - [docs/agents/maintenance.md](docs/agents/maintenance.md) — maintenance quality bar, dual-review gate, regression policy, and bug-triage flow
  - [docs/agents/optimization-loop.md](docs/agents/optimization-loop.md) — measurement protocol, A/B loop, stopping rules, active optimization inventory
  - [docs/agents/testing-harness.md](docs/agents/testing-harness.md) — test tiers, GPU displays, sanitizers, dogfood harness, video-first visual debugging
  - [docs/agents/release-process.md](docs/agents/release-process.md) — release gate (`functional`, `journeys`, `performance`, `soak`), packaging (`make dist`), portability audit, release-notes template
  - [docs/agents/cef-upgrade.md](docs/agents/cef-upgrade.md) — staged CEF/Chromium upgrade handbook (`S0`–`S8`), copy-pasteable recipes, web-compat checks, and 6-point patch evidence standard
  - [docs/agents/dependency-upgrade.md](docs/agents/dependency-upgrade.md) — bumping Emacs/`pwayl`/EWM/EXWM/system pins using `docs/integration-points.md`

---

## 1. Priorities & Invariants

1. **Emacs never blocks:** Pure-C11 dynamic module (`module/ecef-module.so`) with `epoll` + `pidfd_open` + `timerfd` watchdog; zero C++/GLib/CEF inside Emacs.
2. **Minimal, Elisp-driven UI:** No URL bar, bookmarks, global history, extensions, password manager, spell check, Safe Browsing, or sync.
3. **GPU-only + VA-API on by default:** `--disable-software-rasterizer` always; `AcceleratedVideoDecodeLinuxGL` on by default (`ecef-hardware-video-decode` `'auto`), `nil` software-decode escape hatch only.
4. **Chrome-matching hidden buffers:** Unmap/occlude + upstream `MemoryPurgeInBackground` (1–4 min) + 5-min CDP freeze; NEVER pause/freeze playing audio, muted playing video, WebRTC, or active capture (`View::canFreeze()`).
5. **Supported platforms (all gated):**
   - X11/Xwayland Emacs (`reparent` mode: no-toolkit, Lucid, and GTK X11 builds on native X11 and rootless Xwayland)
   - EXWM (`toplevel` X11 mode, `WM_CLASS` `"ecef"`/`"Ecef"`)
   - EWM with `pwayl` Emacs (Wayland top-level via CEF Views, `org.gnu.emacs.ecef`)
   - EWM with PGTK Emacs (Wayland top-level via CEF Views, `org.gnu.emacs.ecef`)
6. **OS sandbox on by default:** `no_sandbox = false` (`Seccomp: 2` + user/PID namespaces, SUID `chrome-sandbox` fallback, refuse unsandboxed unless explicitly opted out).
7. **Relocatable & portable binaries:** `$ORIGIN` `RUNPATH`, `/proc/self/exe` resource lookup, no hardcoded build-host paths, portable `x86_64` baseline (no `-march=native`, no AVX-512).
8. **Code clarity:** Every non-obvious design choice, optimization, workaround, or engine patch MUST carry a concise `WHY` comment at the code site and an entry in [docs/DECISIONS.md](docs/DECISIONS.md).

---

## 2. Hard Rules (NEVER DO)

- **NEVER** touch displays `:0`, `:20`, `$DISPLAY`, `/usr/local/bin/emacs`, or `~/.emacs.d`.
- **NEVER** run `pkill -f` or `killall`. Kill only exact PIDs you started and tear down spawned Xwayland/compositors.
- **NEVER** run `ffmpeg` without `-nostdin` (or `</dev/null`).
- **NEVER** commit, tag, push, or publish a release without explicit user instruction.
- **NEVER** bundle `libwidevinecdm.so` or leak confidential/host-specific paths or details into the repo or tarballs.
- **NEVER** compile portable binaries with `-march=native` or emit AVX-512 instructions.
- **NEVER** add software-GL / CPU rendering fallbacks, suppress races in our own code in `tests/tsan.supp`, loosen gate/test thresholds without data, or quarantine/retry-to-green hermetic tests.
- **NEVER** start local builds or GPU tests while `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` is held.
- **NEVER** file upstream CEF/Chromium bug reports until our fix is proven and the user approves.
- **NEVER** ask the user for manual QA; use automated tests or `M-x ecef-bug-report`.

---

## 3. Repo Map

```
Makefile                  Unified build/test/gate/bench/dist entry point
CMakeLists.txt            Top-level CMake + BUILD-MANIFEST parity check
protocol/ecef_proto.h     Shared C11/C++20 16-byte LE wire framing + constants
protocol/PROTOCOL.md      Wire protocol specification
module/ecef-module.c      Pure C11 Emacs dynamic module (epoll/pidfd/timerfd)
host/                     C++20 ecef-host + ecef-helper (CEF 160 Alloy/Views)
  chromium_flags.h        Default Chromium switches (unit-tested)
  xcb_filter.cpp          XCB + GtkIMContext interposition (X11)
  x11_embed.{h,cpp}       X11 container/parking/reparent/XSETTINGS
  host.{h,cpp}            Host controller, profile, reclaim, lifecycle
  view.{h,cpp}            Per-view CefClient, visibility, freeze, IPC
  ipc.{h,cpp}             Dedicated epoll IPC thread + coalescing
  keys.{h,cpp}            Key interception & Escape precedence
  widevine.h              Opt-in Widevine CDM path discovery
  media_sniffer.{h,cpp}   Per-view HLS/direct media response sniffer
  hls_parser.{h,cpp}      HLS playlist parser, DRM/live refusal, local rewrite
  media_downloader.{h,cpp} Browser-stack (CefURLRequest) HLS segment downloader
lisp/                     Emacs Lisp UI (ecef.el, ecef-hints.el, ecef-caret.el,
                          ecef-scroll.el, ecef-report.el, ecef-selftest.el,
                          ecef-media.el, hints.js)
scripts/                  build-cef.sh, cef-args.gn, apply-cef-patches.sh,
                          pack-upload.sh, perf-run.sh, check-runtime.sh,
                          fetch-widevine.sh, patches/*.patch
tests/                    GPU X11/Wayland E2E suites, run-suite.py, release-gate.py,
                          gpu_x.py, ewm-real.sh, proto-fuzz.c, baselines.json, tsan.supp
bench/                    bench.py, bench-chrome.py, bench-std.py, bench-power.py
docs/                     Human reference manual + docs/agents/ procedures
```

---

## 4. Build & Test Commands (with Typical Durations)

Configurable env vars: `CEF_ROOT`, `CEF_WORK` (`~/.cache/ecef/cef-build`), `BUILD_DIR` (`build`), `EMACS`, `ECEF_TEST_DISPLAYS` (`:190-:199`), `ECEF_PERF_LOCK` (`/tmp/ecef-perf.lock`), `ECEF_TEST_ELPA` (`~/.cache/ecef-test-elpa`), `ECEF_EWM_EMACS_DIR` (`~/.cache/ecef-test-emacs`).

| Command | Purpose | Typical duration |
|---|---|---|
| `make` | Incremental build of `ecef-module.so`, `ecef-host`, `ecef-helper` (or no-op in matching tarball) | 2–15 s (incremental) |
| `make cef-args` | Checkout + patches + `gn gen` dry run | 1–5 min |
| `make cef` | Full from-source CEF 160 release build | ~3 h (96-core) |
| `make lint` | Byte-compile `lisp/` & `tests/` (`error-on-warn`) + `checkdoc` | ~3 s |
| `make info` | Build `doc/ecef.info` + `doc/ecef-dev.info` + `doc/dir` | ~3 s |
| `make docs` | Render `docs/diagrams/*.dot` (SVG + PNG) + build Info manuals | ~4 s |
| `make test-emacs` | Build pinned test Emacs/WM variants (`notk`, `pwayl`, `pgtk`, `ewm`, `exwm`) | ~12 min (first), <1 s (cached) |
| `make test-emacs-check` | Verify installed test Emacs/WM variants against `tests/env/versions.mk` | <1 s |
| `make test` | CTest (Lisp ERT, C module, C++ host, Python CLI/harness self-tests) | ~10 s |
| `make fuzz-replay` | Corpus replay + 5 s short fuzz (`proto`, `wayland-wire`, `ipc`) | ~20 s |
| `make fuzz FUZZ_TIME=60` | libFuzzer + ASan + UBSan on `protocol/ecef_proto.h` | 60 s (gate: 600 s) |
| `make wpt-smoke` | 51 curated upstream WPT tests across 13 embedder categories | ~30 s |
| `make ceftests` | 761 Alloy non-OSR `ceftests` covering our engine patches | ~2–4 min |
| `make dist-smoke` | Relocatable tarball extract -> no-op `make` -> `make check` -> GPU first paint | ~1–2 min |
| `python3 tests/run-suite.py --tier 1` | Hermetic GPU E2E suites incl. `wpt-smoke` (4 parallel displays, 0 retries) | ~4–6 min |
| `./tests/ewm-real.sh` | EWM Wayland E2E (`pwayl` or PGTK) | ~1–2 min |
| `make gate GATE_ARGS="--profile smoke"` | Smoke release gate (`functional`, `journeys`, `performance`, `soak`) | ~5–8 min |
| `make gate GATE_ARGS="--profile fast --changed-base main"` | Impact-selected fast gate (`<= 45 min` target) | ~5–30 min |
| `make remote-check` | Shard CPU tasks across `ECEF_REMOTE_HOSTS` with cached builds | ~1–3 min |
| `make gate` | Full release gate (skips missing Emacs/WM variants with banner) | <= 2 h (parallel) |
| `make release-gate` | Full release gate (requires all `make test-emacs` variants) | <= 2 h (parallel) |
| `make rc` | One-command RC pipeline (freeze -> tarball -> gate -> evidence report) | <= 2 h |
| `make bench BENCH_ARGS="--engines ecef --check"` | Quiet-locked `bench.py` | ~3–5 min |
| `make dist` | Relocatable prebuilt bundle + `.tar.gz` + `.sha256` + portability audit, plus the native bundle `ecef-native-*.tar.gz` | ~1–2 min |
| `make elpa` | ELPA package tarball (Lisp + Info; no native code) | ~5 s |

---

## 5. Mandatory Rules Summary

- **Root cause only:** Fix underlying bugs; add a regression test for every bug fix; zero retries on hermetic suites.
- **Engine patches (6-point evidence standard):** Before patching CEF/Chromium or mitigating a suspected leak, complete all 6 steps in [docs/agents/cef-upgrade.md](docs/agents/cef-upgrade.md#4-engine-patch-6-point-evidence-standard).
- **Visual/timing UX bugs (video-first rule):** Record `ffmpeg -nostdin` screen video at >= display refresh rate side-by-side with Chrome using frame-numbered content before theorizing; see [docs/agents/testing-harness.md](docs/agents/testing-harness.md#visual-and-timing-issues-video-first-rule).
- **Measurements:** Always hold `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` (`scripts/perf-run.sh`), require `cpu_busy < 15%` (`/proc/stat` over 10 s), judge efficiency by CPU% and GPU% (never watts), gate memory on PSS, and use interleaved A/B pairs.
- **Clean git history:** One logical change per commit; fold follow-ups into unpushed commits via `--fixup`/`--autosquash` or `--amend`; never rewrite pushed commits. See [docs/agents/release-process.md](docs/agents/release-process.md#3-git-history-convention).

---

## 6. Handoff Checklist (Cold Start)

1. Read `AGENTS.md` and `git status` / `git log -n 10 --oneline`.
2. Read `CHANGELOG.md` and `docs/DECISIONS.md` to avoid re-trying rejected approaches.
3. Run `make version` and `make check` to confirm the active CEF pin, `patch_set`, and runtime libs.
4. Check whether `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` is currently held (`flock -n "${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}" true`) before launching any local compile or GPU test.
5. Run `make lint && make test` as a baseline sanity check before editing.
6. Read the relevant procedure doc in `docs/agents/` before running optimization loops, release gates, or CEF upgrades.
