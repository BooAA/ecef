# Release Process

End-to-end checklist for qualifying, packaging, and publishing an `ecef` release.

**Hard rule:** Commit, tag, push (`git`), and publish GitHub releases (`gh release create`) ONLY when the user explicitly instructs you to.

---

## 1. Release Gate (`make gate`)

Run the four-phase gate (`tests/release-gate.py`) against the candidate tree:

```sh
# Fast pre-check (~5-8 min)
make gate GATE_ARGS="--profile smoke"

# Full release qualification (~2-3 h; requires quiet machine for P3)
ECEF_TEST_DISPLAYS=":190 :191 :192 :193" make gate
```

Outputs:
- Summary, HTML report, soak curves, and perf JSON: `~/.cache/ecef/release-gate/<ver>/`
- Logs, screenshots, and CUJ videos: `$XDG_CACHE_HOME/ecef/release-gate/<ver>/`

**Phase pass bar (all four must be green):**
- **P1 Safety:** `make lint` clean, CTest 100%, Tier-1 100% (including `wpt-smoke`, 0 retries), `fuzz-replay`, `ceftests` (761 Alloy non-OSR tests), `dist-smoke`, ASan+UBSan E2E 100%, TSan E2E 100% (0 races), `proto-fuzz` 600 s (0 crashes), Tier-2 100% (including `pwayl` and PGTK EWM), `--wm` matrix 100%. Automatic Crashpad/coredump/log crash detection and pre-kill hang backtraces in `tests/run-test.sh`.
- **P2 Recorded CUJs:** All 17 recorded 30 fps CUJs pass frame/SSIM visual scoring.
- **P3 Performance:** Quiet-locked interleaved benchmarks (`bench.py`, `bench-chrome.py`, `bench-std.py`, `bench-power.py`) pass Mann-Whitney U (`p < 0.05` & >5% regression fails) and PSS memory budgets against previous release or `tests/baselines.json`.
- **P4 Soak & Fuzz:** 60 min X11 soak, 2000-step `focus-fuzz` across WMs, 600 s PGTK + `pwayl` EWM soaks; steady-state RSS/PSS/FD/memfd/X-resource growth <= 5%.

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
3. Portability audit (`scripts/pack-upload.sh` enforces automatically):
   - `$ORIGIN` `RUNPATH` on `ecef-host` and `ecef-helper`; zero build-host paths.
   - Zero AVX-512 instructions (`objdump` check); glibc compatible with pinned Debian 13 baseline.
   - `widevine_cdm_bundled: false` (zero `libwidevinecdm.so` anywhere in tarball).
   - Zero confidential strings or internal paths in bundled docs/manifests.
4. Discard the temporary staging directory after publishing.

---

## 3. Pre-Tag Hygiene

1. Bump version in `Makefile` (`ECEF_VERSION`), `CMakeLists.txt`, `lisp/ecef.el`, and `host/`.
2. Update `CHANGELOG.md` with exact `CEF <x> / Chromium <y>, patch_set <z>` and security notes.
3. Capture and optimize 2–3 screenshots in `docs/screenshots/` (split beside code, link hints, optionally EWM/video, neutral public page, `<= 300 KB` each) and link them in `README.md`. **Fail the release check if `README.md` still has a screenshot TODO or references any missing image file.**
4. Verify `make lint && make test` and a clean confidentiality grep across tracked files.
5. Wait for explicit user approval before `git commit`, `git tag`, `git push`, and `gh release create`.

---

## 4. Release Notes Template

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

## Prebuilt Tarball

```sh
sha256sum -c ecef-vX.Y.Z-linux-x86_64.tar.gz.sha256
tar -xf ecef-vX.Y.Z-linux-x86_64.tar.gz
cd ecef-vX.Y.Z-linux-x86_64
make check
```

See `PREBUILT.md` inside the tarball (or `README.md`) for Emacs `load-path` setup.

## Verification

- Release gate summary (`make gate`): Tier-1, Tier-2, `--wm` matrix, EWM (`pwayl` + PGTK), sanitizers (ASan+UBSan, TSan), fuzzing, CUJs, quiet P3 benchmarks, soak, and portability/relocation audit.
```
