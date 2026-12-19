# CEF Upgrade & Engine Patch Procedure

Procedure for bumping the pinned CEF/Chromium revision and the mandatory 6-point evidence standard for any engine patch.

---

## 1. Engine-Patch 6-Point Evidence Standard

Apply a CEF/Chromium patch ONLY when no Chromium flag, CEF setting, or host-side fix exists. Before adding any new patch or leak mitigation (including soak failures), satisfy all 6 points and record points 1–5 in the patch file header:

1. **Study upstream code:** Verify whether the behavior is intended (caches, pools, lazy release) or a genuine bug.
2. **Compare against Google Chrome:** Run the exact same workload on Google Chrome and record the comparison.
3. **Prove unbounded growth (for leaks):** Demonstrate the resource grows without bound and is never reclaimed on idle.
4. **Search upstream first:** Check upstream CEF/Chromium issues and commits; prefer cherry-picking an existing upstream fix.
5. **Quantify realistic user impact:** State who hits it and how often in real Emacs sessions.
6. **Document & test:** Record items 1–5 plus the drop condition in `scripts/patches/<name>.patch`, add a regression test, update `docs/patches.md` and `CHANGELOG.md`, and inform the user.

---

## 2. CEF / Chromium Upgrade Steps

1. **Audit existing patches (`scripts/patches/*.patch`):**
   - Check each patch's drop condition against the target CEF/Chromium revision. Drop any patch that landed upstream.
   - Rebase remaining patches cleanly against the target CEF/Chromium tree.
   - Whenever any CEF C++ API header changes (`cef-audible-state.patch`, `cef-autoplay-policy.patch`, `cef-native-browser-apis.patch`), run CEF's `tools/translator.sh` so C API and `libcef_dll` wrappers regenerate cleanly.
2. **Update pin & GN args:**
   - Update `CEF_BRANCH` and `CEF_COMMIT` in `scripts/build-cef.sh`.
   - Review `scripts/cef-args.gn` for deprecated or renamed GN flags.
3. **Dry-run GN generation:**
   ```sh
   make cef-args CEF_WORK=/path/to/cef-work
   ```
   Confirm all patches apply cleanly, `patch_set_sha256_16` computes as expected, and `gn gen` succeeds with zero unknown-arg warnings.
4. **Build CEF inside pinned Debian 13 rootfs:**
   ```sh
   make cef CEF_WORK=/path/to/cef-work
   ```
   Verify the generated `BUILD-MANIFEST` (`cef_version`, `chromium_version`, `patch_set_sha256_16`, `proprietary_codecs=true`, `ffmpeg_branding="Chrome"`, portable ISA with 0 AVX-512 instructions).
   Optionally build a `--dcheck` variant (`scripts/build-cef.sh --dcheck`) for functional debugging (never for performance benchmarks).
5. **Rebuild `ecef` and verify host/module:**
   ```sh
   make clean && make
   make version
   make lint && make test
   ```
   Confirm `CMakeLists.txt` prints the new `build_id` and accepts `BUILD-MANIFEST` without `-DECEF_ALLOW_STOCK_CEF=ON`.
6. **Qualify with full gate (`functional,journeys,performance,soak`):**
   - Run `make gate` (`functional` + sanitizers + EWM `pwayl`/PGTK + EXWM + Wayland/Xwayland session + `journeys` + quiet `performance` interleaved against previous CEF + `soak`).
   - Verify VA-API hardware decode (`video-pixels`, `hwdec-mse`, `vaapi-modifier`), pinned Intel `iHD` contract (`tests/vaapi/ihd_contract_test.py`), and sandbox (`sandbox`).
7. **Update documentation:**
   - Record `CEF <x> / Chromium <y>, patch_set <z>` and Chromium security/CVE notes in `CHANGELOG.md`.
   - Update engine version references in `README.md`, `docs/building.md`, `docs/patches.md`, and `docs/compatibility.md`.
   - Record any dropped or newly added patches in `docs/patches.md` and `docs/DECISIONS.md`.

---

## 3. Mandatory Engine Upgrade Checklist (Before Declaring an RC)

Every CEF or Chromium bump must complete all six checks before declaring a release candidate:

1. **Full release gate green:** `make gate` passes all four phases (`functional`, `journeys`, `performance`, `soak`) with zero unallowlisted skips (`SKIP_ALLOWLIST` in `tests/release-gate.py`).
2. **VA-API path and modifier report:** Run `tests/vaapi/vaapi_modifier_test.py` and record the active decode path (`hw + LINEAR`, `hw + implicit`, or `sw-fallback`), exported VPP DRM format modifier, and forced non-linear modifier safety-net check (`ECEF_EVT_DIAG` and `M-x ecef-info`).
3. **Pinned Intel `iHD` contract test:** Run `tests/vaapi/ihd_contract_test.py` against pinned unmodified `iHD_drv_video.so` + `libigdgmm.so.12` (`tests/env/versions.mk`) to confirm `VA_RT_FORMAT_RGB32` surface modifiers across Intel GPU PCI IDs.
4. **Real-hardware Intel field test:** Verify hardware VA-API video playback under X11/Xwayland on real Intel GPU hardware (`iHD_drv_video.so`), using `tools/ecef-va-probe` (`make va-probe`) if inspecting driver surface allocation directly.
5. **Quiet A/B vs previous release:** Run interleaved `bench.py`, `bench-std.py`, `bench-chrome.py`, and `bench-power.py` under `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` against the previous release build; confirm no unexplained latency, CPU%, GPU%, or total/per-view PSS memory regression.
6. **Rebase review of every patch in `scripts/patches/`:** Audit every patch's drop condition against the new CEF/Chromium baseline, verify minimal diff scope and updated 6-point evidence headers, synchronize `docs/patches.md`, and pass `make ceftests`.
