# Building and Packaging

`ecef` ships one unified `Makefile` for both prebuilt release tarballs and from-source builds, pins an exact CEF/Chromium commit with eleven audited patches, and validates every build against `BUILD-MANIFEST`.

## How the unified `Makefile` works

The `Makefile` inspects `build/host/ecef-host`, `build/host/libcef.so`, `build/module/ecef-module.so`, and `BUILD-MANIFEST` at the root of the tree:

- **In an extracted prebuilt tarball** whose `BUILD-MANIFEST` matches the tree's pinned `CEF_COMMIT` (`scripts/build-cef.sh`) and `scripts/patches/*.patch` SHA-256, running `make` sees that everything is already built, prints the Emacs `load-path` snippet, and exits 0 without touching the network or running CMake.
- **After `make clean-prebuilt`**, or in a **fresh git clone**, `make` runs `scripts/build-cef.sh --check-deps` (never invoking `sudo` silently), ensures a matching self-built CEF exists under `../deps/cef/selfbuilt/` (running `make cef` if missing and `CEF_ROOT` is unset), and compiles `ecef-module.so`, `ecef-host`, and `ecef-helper` with CMake + Ninja.

## CEF pin and GN arguments

`ecef` pins an exact CEF branch and commit in `scripts/build-cef.sh` (currently CEF branch `8195`, commit `2ac1e63c992fa2987abb5eb247cd9a2c794cd526`, corresponding to CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19`).

The pinned GN configuration lives in `scripts/cef-args.gn`:

- `is_official_build=true`, `is_debug=false`, `is_component_build=false`, `symbol_level=1` — official PGO-enabled release build matching Chromium Linux releases.
- `proprietary_codecs=true`, `ffmpeg_branding="Chrome"` — enables H.264, HEVC, and AAC media playback.
- `use_vaapi=true` — enables VA-API hardware video decode.
- `enable_widevine=true` — compiles in Widevine EME CDM loading support (the proprietary `libwidevinecdm.so` binary is never bundled).
- `use_partition_alloc_as_malloc=false` — matches official Linux CEF builds (see [DECISIONS.md](DECISIONS.md), ADR-007).
- `use_qt5=false`, `use_qt6=false`, `use_sysroot=true`, `target_cpu="x64"` — zero Qt dependency and pinned Debian sysroot for binary portability.

`scripts/build-cef.sh` stamps each build stage inside `CEF_WORK` (default `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-build`), so an interrupted multi-hour Chromium compile resumes cleanly. Pass `make cef-args` for a dry run that stops right after `gn gen` and prints the resolved `args.gn` without compiling.

## `BUILD-MANIFEST` parity and reproducibility

Every self-built CEF distribution and every packaged release tarball carries a `BUILD-MANIFEST` recording:

- `ecef_git_tag` / `ecef_git_commit` (or `ecef_source_sha256`)
- `cef_branch`, `cef_commit`, `cef_version`, `chromium_version`, `chromium_commit`
- `patch_set_sha256_16` (first 16 hex chars of the SHA-256 of sorted per-patch SHA-256s in `scripts/patches/`) and individual patch hashes
- `gn_args`, `toolchain_clang`, `pgo_profile`, and `build_id`

At configure time, `CMakeLists.txt` checks `${CEF_ROOT}/../BUILD-MANIFEST` against the current tree's `scripts/patches/` hash, `proprietary_codecs=true`, and `ffmpeg_branding="Chrome"`. If you point `CEF_ROOT` at a stock upstream CEF binary distribution or a build with stale patches, CMake exits with a diagnostic error instead of silently producing a broken build. For experiments with stock prebuilt CEF (free codecs only, without the eleven patches), pass `-DECEF_ALLOW_STOCK_CEF=ON` explicitly to CMake.

To reproduce any tagged release from source:

```sh
git checkout v1.6.0
make deps    # Debian/Ubuntu build packages (uses sudo)
make         # fetches/patches/builds the exact pinned CEF, then builds ecef
```

Check what is currently installed at any time via `make version`, `ecef-host --version`, or `M-x ecef-version`.

## Optional runtime dependency: `ffmpeg`

`M-x ecef-media-download` uses the system `ffmpeg` (any recent release; set `ecef-media-ffmpeg-program` to override) only to decrypt AES-128 and remux already-downloaded local HLS segments into `.mp4`, invoked as `ffmpeg -nostdin -protocol_whitelist file,crypto -allowed_extensions ALL ... -c copy`. It is not needed to build or run `ecef`, and direct MP4/WebM/audio downloads work without it; when it is missing, HLS downloads stop with a message naming the program. `make check` does not require it, and `ffprobe` is used only by the test suite.

## `Makefile` targets and knobs

| Target | Purpose |
|---|---|
| `make` | Build `ecef` (or verify prebuilt tarball and print Emacs setup). |
| `make WIDEVINE=1` | Same as `make`, plus non-interactive `fetch-widevine.sh --yes` (accepts Google's Chrome Terms of Service). |
| `make help` | Print all targets and environment knobs. |
| `make check` | Run `scripts/check-runtime.sh`, verify `SHA256SUMS` if present, and run `ecef-host --version`. |
| `make version` | Print `ecef`, CEF, Chromium, `patch_set`, and `build_id`. |
| `make clean-prebuilt` | Remove `build/` and `BUILD-MANIFEST` so `make` rebuilds from source. |
| `make fetch-widevine` | Opt-in local download of Google's Widevine L3 CDM (`WIDEVINE_ARGS=--status\|--update\|--remove`). |
| `make deps` | Install Debian/Ubuntu build dependencies for `ecef` and the test environment (explicit `sudo`). |
| `make test-emacs` | Build pinned test Emacs/WM variants (`notk`, `pwayl`, `pgtk`, `ewm`, `exwm`); `make test-emacs-<v>` builds one; `make test-emacs-check` shows status. |
| `make cef` | Fetch, patch, and build only CEF into `../deps/cef/selfbuilt/`. |
| `make cef-args` | Dry run: checkout, hooks, patches, and `gn gen` only. |
| `make test` | Run CTest (Lisp ERT, C module, C++ host, and Python CLI/harness self-tests). |
| `make lint` | Byte-compile `lisp/` and `tests/` with `byte-compile-error-on-warn t` plus `checkdoc`. |
| `make info` | Build `doc/ecef.info` and `doc/ecef-dev.info` (plus `doc/dir`). |
| `make docs` | Render `docs/diagrams/*.dot` (SVG + PNG via Graphviz) and build Info manuals. |
| `make fuzz` | Build and run `tests/proto-fuzz` (libFuzzer + ASan + UBSan; `FUZZ_TIME=600`). |
| `make fuzz-replay` | Replay fuzz corpora + 5 s short fuzz across `proto`, `wayland-wire`, and `ipc`. |
| `make wpt-smoke` | Run 51 curated upstream WPT tests across 13 embedder categories. |
| `make ceftests` | Run 761 Alloy non-OSR `ceftests` covering our engine patches. |
| `make dist-smoke` | Build/extract a relocatable tarball, verify no-op `make`, `make check`, and GPU first paint. |
| `make gate` | Run `tests/release-gate.py` (`GATE_ARGS=...`, `ECEF_TEST_DISPLAYS=...`), allowing missing test variants to skip. |
| `make release-gate` | Full release gate that refuses to start unless every test variant matches `tests/env/versions.mk`. |
| `make bench` | Run `scripts/perf-run.sh` + `bench/bench.py` (`BENCH_ARGS=...`). |
| `make dist` | Package a relocatable prebuilt bundle + `.tar.gz` + `.sha256` and the native bundle (`DIST_OUT=...`, `DIST_VERSION=...`). |
| `make elpa` | Build the ELPA package tarball `ecef-<version>.tar` (`ELPA_OUT=...`). |
| `make clean` | Remove `build/` and compiled test outputs. |

Common environment knobs: `CEF_ROOT`, `CEF_WORK` (default `${XDG_CACHE_HOME:-~/.cache}/ecef/cef-build`), `BUILD_DIR` (default `build`), `CMAKE_BUILD_TYPE` (default `Release`), `EMACS`, `ECEF_EWM_EMACS_DIR` (default `${XDG_CACHE_HOME:-~/.cache}/ecef-test-emacs`), `ECEF_TEST_ELPA` (default `${XDG_CACHE_HOME:-~/.cache}/ecef-test-elpa`), `JOBS`, `FUZZ_TIME`, `GATE_ARGS`, `BENCH_ARGS`, `ECEF_TEST_DISPLAYS`, `DIST_OUT`, `DIST_VERSION`, `DIST_CHANNEL`, `ELPA_OUT`, `ECEF_DEB13_RUN` (optional wrapper command to run `make dist` builds inside a pinned Debian 13 rootfs), `WIDEVINE`, and `WIDEVINE_ARGS`.

## Release packaging (`make dist`)

`make dist` runs `scripts/pack-upload.sh` to assemble a relocatable prebuilt bundle:

- Links `ecef-host` and `ecef-helper` with `$ORIGIN` `RUNPATH` and verifies zero hardcoded build-host paths.
- Targets portable x86-64 baseline instructions (never `-march=native`, zero AVX-512 instructions) and **requires a Debian 13 (`trixie`) `bwrap` rootfs** for portable glibc (`>= 2.38`) builds: set `ECEF_DEB13_RUN=/path/to/deb13/run.sh` (or install the wrapper at `/opt/deb13/run.sh` or `~/.cache/ecef/deb13/run.sh`).
- Strips runtime binaries and `libcef.so` with `strip --strip-unneeded`, cutting bundle size by ~34% (~192 MiB).
- Refuses to package `libwidevinecdm.so` (`widevine_cdm_bundled: false` is enforced by the portability audit).
- Generates `BUILD-MANIFEST`, `PREBUILT.md`, `SHA256SUMS`, `.tar.gz`, and `.tar.gz.sha256`.
- Derives the binary-only native bundle `ecef-native-<version>-linux-x86_64.tar.gz` (+ `.sha256`) from the same bundle directory with `scripts/pack-native.sh`: the unchanged `build/` tree plus `build/BUILD-MANIFEST` (`bundle_name: ecef-native`) and `build/SHA256SUMS`, packed deterministically. Lisp-package installs (`package-vc`, `use-package :vc`, ELPA) download it on first use; the release recipe pins its checksum in `lisp/ecef-native.el` (see `docs/agents/release-process.md`).

`make elpa` builds an ELPA package tarball `ecef-<version>.tar` (Lisp files, `hints.js`, the Info manual, and `ecef-pkg.el` generated from `lisp/ecef.el`'s headers) into `ELPA_OUT` (default `../ecef-dist`).
