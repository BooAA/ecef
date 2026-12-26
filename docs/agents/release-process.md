# Release Process

End-to-end checklist for qualifying, packaging, and publishing an `ecef` release.

**Hard rule:** Commit, tag, push (`git`), and publish GitHub releases (`gh release create`) ONLY when the user explicitly instructs you to (or pre-authorizes releasing once all checks pass). See [docs/agents/maintenance.md](maintenance.md) for the standing maintenance-mode quality bar.

---

## 1. Release Gate (`make gate`)

Run the four-phase gate (`tests/release-gate.py`) against the candidate tree:

```sh
# Fast pre-check (~5-8 min)
make gate GATE_ARGS="--profile smoke"

# Full release qualification (~2-3 h; requires quiet machine for performance phase)
ECEF_TEST_DISPLAYS=":190 :191 :192 :193" make gate
# Or select phases explicitly:
# make gate GATE_ARGS="--phases functional,journeys,performance,soak"
```

Outputs:
- Summary, HTML report, soak curves, and perf JSON: `~/.cache/ecef/release-gate/<ver>/`
- Logs, screenshots, and user-journey videos: `$XDG_CACHE_HOME/ecef/release-gate/<ver>/`

**Phase pass bar (all four must be green):**
- **`functional`:** `make lint` clean (including `doc-sync-test` and `doc-dev-test.py`), CTest 100%, core hermetic suites 100% (including `wpt-smoke` and `vaapi-modifier`, 0 retries), `fuzz-replay`, `ceftests` (761 Alloy non-OSR tests), `dist-smoke` (verifying both `doc/ecef.info` and `doc/ecef-dev.info`), ASan+UBSan E2E 100%, TSan E2E 100% (0 races), `proto-fuzz` 600 s (0 crashes), extended suites 100% (including `pwayl` and PGTK EWM, EXWM, and `tests/vaapi/ihd_contract_test.py`), `--wm` matrix 100%, and the real Wayland+Xwayland session suite (`tests/wayland-xwayland-session.sh` in the `release` profile). Automatic Crashpad/coredump/log crash detection and pre-kill hang backtraces in `tests/run-test.sh`.
- **`journeys`:** All 17 recorded 30 fps user journeys pass frame/SSIM visual scoring.
- **`performance`:** Quiet-locked interleaved benchmarks (`bench.py`, `bench-chrome.py`, `bench-std.py`, `bench-power.py`) compared against the previous tagged release (and `tests/baselines.json`); Mann-Whitney U (`p < 0.05` & >5% regression fails) and total/per-view PSS memory budgets pass with no unexplained regressions. Both builds in any A/B comparison must run from the same filesystem type and extraction path layout (for example, both extracted into `/tmp` `tmpfs` or both on local disk, never mixing an in-tree disk build with a `/tmp`-extracted tarball), and the exact binary/extraction paths of both builds must be recorded in the report.
- **`soak`:** 60 min X11 soak, 2000-step `focus-fuzz` across WMs, 600 s PGTK + `pwayl` EWM soaks; steady-state RSS/PSS/FD/memfd/X-resource growth <= 5% vs previous-release baseline.

**No silent coverage loss & hardware-path assertions:**
- **Loud skips:** Any `SKIP` in a required suite fails the release gate unless explicitly listed in `SKIP_ALLOWLIST` in `tests/release-gate.py` with a written reason. The gate summary (`summary.json`), HTML report, and console output list every skip.
- **Hardware-path assertions:** Hardware-accelerated tests must assert the actual runtime path and modifier taken (e.g. `tests/vaapi/vaapi_modifier_test.py` asserting `hw + LINEAR`, `hw + implicit`, or `sw-fallback`, exported DRM modifier, and forced non-linear modifier safety net via `ECEF_EVT_DIAG` and `M-x ecef-info`).

**Required CEF / Chromium engine-upgrade checks (before declaring any RC):**
Whenever a release bumps the pinned CEF or Chromium version, all checks in [docs/agents/cef-upgrade.md](cef-upgrade.md) are mandatory before declaring an RC, including:
1. **VA-API path and modifier report:** Run `tests/vaapi/vaapi_modifier_test.py` and record the active decode path (`hw + LINEAR`, `hw + implicit`, or `sw-fallback`), exported VPP DRM format modifier, and forced non-linear modifier safety-net result (`ECEF_EVT_DIAG` + `M-x ecef-info`).
2. **Pinned Intel `iHD` contract check:** Run `tests/vaapi/ihd_contract_test.py` against pinned `iHD_drv_video.so` + `libigdgmm.so.12` (and use `tools/ecef-va-probe` when inspecting GPU hardware directly).
3. **Real-hardware Intel field test:** Verify hardware VA-API video playback (X11/Xwayland) on real Intel GPU hardware (`iHD_drv_video.so`) before declaring an RC, because AMD `radeonsi` carries tiling metadata out-of-band in kernel BO metadata and can mask modifier-less DRI3 import regressions.

---

## 2. Packaging & Verification (`make dist`)

Build the relocatable prebuilt tarball in a temporary staging directory (never leave `dist/` or `releases/` inside the git tree):

```sh
make dist DIST_VERSION=vX.Y.Z DIST_CHANNEL=release DIST_OUT=/tmp/ecef-stage/ecef-vX.Y.Z-linux-x86_64
```

Verify the generated tarball before publishing:
1. `sha256sum -c ecef-vX.Y.Z-linux-x86_64.tar.gz.sha256` passes.
2. Extract into a fresh temporary directory at a different path (tests relocation):
   - `make` prints "already built" + Emacs `load-path` snippet and exits 0.
   - `make check` passes (`scripts/check-runtime.sh`, `SHA256SUMS`, `ecef-host --version`).
   - `make version` matches the release tag, CEF pin, and `patch_set_sha256_16`.
   - Both `doc/ecef.info` and `doc/ecef-dev.info` (plus `doc/dir`) are present and readable (verified by `make dist` and `make dist-smoke`).
3. Portability audit (`scripts/pack-upload.sh` enforces automatically):
   - `$ORIGIN` `RUNPATH` on `ecef-host` and `ecef-helper`; zero build-host paths.
   - Zero AVX-512 instructions (`objdump` check); glibc compatible with pinned Debian 13 baseline.
   - `widevine_cdm_bundled: false` (zero `libwidevinecdm.so` anywhere in tarball).
   - Zero confidential strings or internal paths in bundled docs/manifests.
4. Discard the temporary staging directory after publishing.

`make dist` also writes the binary-only native bundle `ecef-native-vX.Y.Z-linux-x86_64.tar.gz` (+ `.sha256`) next to the full tarball (`scripts/pack-native.sh`, same `build/` tree, byte-identical binaries) and prints its `sha256`, `size` and `unpacked-size`. Lisp-package installs download it on first use (ADR-024).

### 2a. Native Bundle Pin and Release Order (recipe)

The release commit carries the bundle's checksum, and the bundle's manifest records the commit it was built from, so the pin is its own commit after the build. That commit also bumps `lisp/ecef.el`'s `;; Version:` header: `package-vc`'s `:last-release` (the default of `use-package :vc`) installs the commit that last changed that header, so it must be the pinned one.

```sh
# 1. HEAD = "release: bump version to X.Y.Z": everything bumped EXCEPT the
#    `;; Version:` header of lisp/ecef.el (still the previous release).
#    All changes landed, gate green, clean tree.
git status --short                                       # must be empty
make dist DIST_VERSION=vX.Y.Z DIST_CHANNEL=release DIST_OUT=/tmp/ecef-stage/ecef-vX.Y.Z-linux-x86_64
(cd /tmp/ecef-stage && sha256sum -c ecef-vX.Y.Z-linux-x86_64.tar.gz.sha256 ecef-native-vX.Y.Z-linux-x86_64.tar.gz.sha256)
grep -x "ecef_git_commit: $(git rev-parse HEAD)" /tmp/ecef-stage/ecef-vX.Y.Z-linux-x86_64/BUILD-MANIFEST
grep -x 'ecef_git_dirty: false' /tmp/ecef-stage/ecef-vX.Y.Z-linux-x86_64/BUILD-MANIFEST

# 2. Release commit: set ";; Version: X.Y.Z" in lisp/ecef.el and fill
#    `ecef-native-pin' in lisp/ecef-native.el with the values pack-native.sh
#    printed (:version "X.Y.Z" :sha256 "<hex>" :size <bytes> :unpacked-size <bytes>).
git diff --stat                                          # lisp/ecef.el 1 line, lisp/ecef-native.el 4 lines
python3 tests/version-consistency-test.py                # header = pin version = ecef-version
make lint
git commit -am "release: pin native bundle for X.Y.Z"

# 3. Verify the release commit against the real assets before tagging
#    (test_native_install.py also checks the committed pin matches the bundle
#    and that :last-release / use-package :vc resolve to the pinned commit).
python3 tests/test_dist_smoke.py --tarball /tmp/ecef-stage/ecef-vX.Y.Z-linux-x86_64.tar.gz \
  --native-tarball /tmp/ecef-stage/ecef-native-vX.Y.Z-linux-x86_64.tar.gz --display :19N
python3 tests/test_native_install.py \
  --native-tarball /tmp/ecef-stage/ecef-native-vX.Y.Z-linux-x86_64.tar.gz --display :19N

# 4. Tag the release commit (annotated) and publish all four files (section 5).
git tag -a vX.Y.Z -m "ecef X.Y.Z"
```

Notes:
- Never rebuild after pinning: a second `make dist` writes a different manifest (build date), hence a different checksum. If anything changes after the pin, drop the release commit, rebuild from the new bump commit, and pin again.
- The full tarball comes from the bump commit: its Lisp has no pin (tarball users are never prompted) and its `Version:` header still names the previous release; everything that reports a version uses `ecef-version`.
- Keep `main` pin-consistent between releases: package installs may run the newest Lisp on `main` with the last release's native bundle. A commit that changes the wire protocol must bump `ECEF_PROTO_VERSION` and `ecef--protocol-version` together (`tests/version-consistency-test.py` checks they match), so such installs get a clear "needs a matching native bundle" message instead of misbehaving.
- Push the bump and release commits together (never the bump commit alone): the newest commit on `main` must carry a valid pin, because some Emacs builds cannot resolve `:last-release` for a main file in `lisp/` and install the newest commit instead.
- After publishing: download the assets from the release page, `sha256sum -c` both, and install from GitHub in a private `HOME` (`use-package :vc` without `:rev`, then `M-x ecef` with the default download URL) until a page opens.

---

## 3. Git History Convention

- Before every commit, decide whether the change is an independent logical change (new commit) or a correction/follow-up to an earlier unpushed commit (fold it in with `git commit --fixup=<sha>` + `git rebase -i --autosquash`, or `git commit --amend` if it is `HEAD`).
- Keep history clean and readable: one logical change per commit, no `"fix typo"` / `"oops"` / `"address review"` noise, and no add/revert/re-add churn.
- Commit messages must describe only the change itself: what it changes, fixes, or optimizes, the technical reason why, measured effect for perf changes, and a short `Tested:` line. No process narrative (no review rounds, schedules, iterations, or internal run names).
- Never rewrite pushed commits.
- Do a final history review before pushing: every commit builds, carries a clear message explaining why, and represents one logical change.

---

## 4. Pre-Release Cleanup Pass (Required Before Final Validation)

After feature freeze and BEFORE running the final release validation gate, run a dedicated cleanup pass (each cleanup is its own gated commit):

1. **Dead code:** remove unused functions, `defcustom`s, `defvar`s, commands, protocol messages, CLI flags/env vars, and unused test helpers/fixtures (using byte-compiler unused warnings, `clang -Wunused`, grep cross-references, and protocol cross-checks).
2. **Cycle mess:** deduplicate repeated logic, remove leftover debug logging, add `WHY` + removal conditions to any temporary workarounds, resolve or prune stale TODOs, simplify overly complex paths, and normalize naming.
3. **Docs/code consistency:** verify `README.md`, `docs/`, and Info manuals match actual commands/options/behaviour (`make lint` / `doc-sync-test`), update `CHANGELOG.md`, and record architecture decisions in `docs/DECISIONS.md`.
4. **Tests:** confirm zero unallowlisted skips (`SKIP_ALLOWLIST` only, with written reasons), zero quarantined hermetic tests, zero flaky tests, hardware-path assertions active, and end-to-end outcome assertions for every feature.
5. **Regression baseline comparison:** run the full comparison against the previous tagged release (functional gate, quiet interleaved A/B performance, memory PSS, and soak) to ensure no unexplained regression ships.
6. **Git history & scope check:** confirm linear history, one logical change per commit, fixups squashed, clean messages with no process narrative, patch releases (`v1.1.x`) carrying fixes only, and `scripts/check-public.sh` passing cleanly.

---

## 5. Dual Independent Reviews & RC Flow

Follow this release flow before pushing or tagging:

1. **Per-change cadence & fast vs. nightly gate:**
   - **Fast gate (`<= 45 min`, per change):** `make lint`, `ctest`, hermetic core suites, remote build host ASan/UBSan/TSan + `ihd-contract`, video/IME/focus core suites, and `tests/wayland-xwayland-session.sh`. Code-quality and release reviews run per change (small batches) rather than accumulating at release time.
   - **Full gate (`<= 2 h` wall target, nightly on `main` whenever new commits land):** quiet `performance` phase runs first exclusively under `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` (`scripts/perf-run.sh`); then `functional`, `journeys`, and `soak` run in parallel across private displays `:190–:199` (concurrent xfwm4/EXWM/EWM `pgtk`/`pwayl` soaks) while remote build hosts run sanitizers, fuzzing, `ceftests`, and `make dist`. An RC is a commit that has already passed the nightly full gate plus real-hardware field testing.
2. **Reviews first (before any on-demand full gate):** When an explicit pre-release full gate is needed, run both independent reviews on that `HEAD` first so design and doc findings are fixed before the multi-hour gate run:
   - **Code-quality and design review:** design integrity, layering, dead code, concurrency/locking, error handling, `WHY` clarity, and patch minimality.
   - **Release review:** `scripts/check-public.sh` confidentiality audit, scope compliance, test honesty (no unallowlisted skips), docs/`CHANGELOG.md` sync, and artifact checks.
3. **Freeze & full qualification:** Freeze `main` and run `make rc` (`scripts/rc.sh`, which checks a clean working tree, builds and checksums the tarball via `make dist`, runs ONE full four-phase `release-gate.py --parallel-phases --dist-tarball ...` with `--retries 0` and zero unallowlisted skips, and writes `RC-EVIDENCE.md`), plus `make test-office` and real-hardware Intel field tests (`X11` and `pwayl`+EWM).
4. **Post-gate change classification (only real blockers reopen code):**
   - **Docs / wording / release-notes only:** `make lint` + doc tests; no re-gate.
   - **Test-only change:** re-run the affected suite(s).
   - **Small Lisp or host fix (not touching threading, lifecycle, or engine):** re-run affected suites + the `functional` phase.
   - **Engine, threading, or lifecycle change:** re-run the full four-phase gate.
   Post-gate review checks only gate evidence, tarball artifact, and confidentiality without reopening settled design.
5. **Release:** Only after both reviews report **GO** and the user explicitly instructs (or pre-authorizes) release, tag, push, and publish via `gh release create`.

---

## 6. Pre-Tag Hygiene

1. Bump version in `Makefile` (`ECEF_VERSION`), `CMakeLists.txt`, `lisp/ecef.el` (`ecef-version` only), `host/`, and the version examples in `README.md` and `docs/building.md`; after `make dist`, the release commit bumps `lisp/ecef.el`'s `Version:` header and pins the native bundle (section 2a).
2. Update `CHANGELOG.md` with exact `CEF <x> / Chromium <y>, patch_set <z>` and security notes.
3. Capture and optimize 2–3 screenshots in `docs/screenshots/` (split beside code, link hints, optionally EWM/video, neutral public page, `<= 300 KB` each) and link them in `README.md`. **Fail the release check if `README.md` still has a screenshot TODO or references any missing image file.**
4. Verify `make lint && make test` and a clean `scripts/check-public.sh --tree` / `--range` across tracked files and commit messages.
5. Wait for explicit user approval (and dual **GO** reviews) before `git commit`, `git tag`, `git push`, and `gh release create`.

---

## 7. Release Notes Template

Use this template when drafting GitHub release notes:

```markdown
# Release vX.Y.Z

**Engine:** `CEF <cef-version> / Chromium <chromium-version>, patch_set <patch-set-sha256-16>`

> Verify your installed runtime at any time via `BUILD-MANIFEST` (bundled in the tarball) or `M-x ecef-version` inside Emacs.

## Highlights

- Summary of user-visible changes, performance improvements, and bug fixes.

## Engine & Security Notes

- CEF / Chromium version bump details (or "Unchanged from previous release").
- Security-relevant Chromium fixes included in this milestone (link upstream Chrome Releases notes when applicable).
- Changes to `scripts/patches/` (if `patch_set` changed).

## Install

As an Emacs package (the first `M-x ecef` downloads the native bundle below):

```elisp
(use-package ecef
  :vc (:url "https://github.com/BooAA/ecef" :lisp-dir "lisp"))
```

Assets: `ecef-vX.Y.Z-linux-x86_64.tar.gz` (all-in-one) and `ecef-native-vX.Y.Z-linux-x86_64.tar.gz` (native bundle for package installs; offline: `M-x ecef-install-native-from-file`), each with a `.sha256`.

## Prebuilt Tarball

```sh
sha256sum -c ecef-vX.Y.Z-linux-x86_64.tar.gz.sha256
tar -xf ecef-vX.Y.Z-linux-x86_64.tar.gz
cd ecef-vX.Y.Z-linux-x86_64
make check
```

See `PREBUILT.md` inside the tarball (or `README.md`) for Emacs `load-path` setup.

## Verification

- Release gate summary (`make gate`): `functional` (core + extended suites, `--wm` matrix, EWM `pwayl` + PGTK, EXWM, sanitizers, fuzzing), `journeys`, quiet `performance` benchmarks, `soak`, and portability/relocation audit.
```
