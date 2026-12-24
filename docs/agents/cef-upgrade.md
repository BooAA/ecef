# CEF Upgrade Handbook & Engine Patch Procedure

Staged handbook (`S0`–`S8`) of copy-pasteable recipes, judgement notes, and exit criteria for monthly-capable CEF/Chromium upgrades, plus the mandatory 6-point evidence standard for engine patches. See [docs/integration-points.md](../integration-points.md) for the capability-oriented CEF/Chromium integration reference and [docs/agents/dependency-upgrade.md](dependency-upgrade.md) for Emacs, `pwayl`, EWM, EXWM, and system dependency upgrades.

**Cadence rule:** The upgrade flow is designed to run up to a Release Candidate (`S0`–`S8`) on a monthly Chrome stable cadence, **only when the user asks for an upgrade**. Agents never initiate an unrequested engine bump, and never tag, push, or publish without explicit user approval.

---

## 1. Stages & Exit Criteria (`S0`–`S8`)

| Stage | Goal | Primary Tools / Recipes | Exit Criteria |
|---|---|---|---|
| **S0 Detect** | Compare current pin against Chrome Stable, Spotify CEF `stable`/`beta`, and Bitbucket branches | `curl` / `python3` one-liners against Chrome VersionHistory + Spotify CEF index + Bitbucket API | Target `CEF_BRANCH`, `CEF_COMMIT`, and Chromium version chosen and recorded in external upgrade notes; branch `upgrade/cef-<ver>` created only when user initiates an upgrade. |
| **S1 Patch rebase** | Check drop conditions in `docs/patches.md` and rebase patches cleanly | `make cef-args`, `patch --dry-run` (in a temp copy for warm trees), `scripts/apply-cef-patches.sh` | Every patch applies cleanly (0 fuzz, 0 conflict) or is dropped with upstream evidence; `translator.sh` + `version_manager.py -c --force-update` exit 0; `docs/patches.md` updated; `scripts/check-public.sh --dir scripts/patches/` clean. |
| **S2 API / GN delta** | Turn header & GN flag changes into a checklist before compiling | `diff -ru` on CEF `include/` + `grep` of `host/` & `scripts/patches/`; `gn args --list --short` diff + `diff -u` of `cef/tools/gn_args.py` + `make cef-args` | 0 unresolved `host/` or patch API breaks; 0 unknown/deprecated GN args; mandatory flags from `cef/tools/gn_args.py` reconciled with `scripts/cef-args.gn`; `build-cef.sh --stop-after-gn` exits 0 with 0 warnings. |
| **S3 Build** | Build Release CEF, DCHECK CEF, and `ecef` + sanitizers in Debian 13 rootfs | `make cef` (remote build hosts, warm trees + incremental ninja) + `make` | `BUILD-MANIFEST` passes: `proprietary_codecs=true`, `ffmpeg_branding="Chrome"`, `patch_set_sha256_16` matches `scripts/patches/`, portable x86-64 ISA (0 AVX-512, no `-march=native`), `host_path_strings_in_libcef: 0`. |
| **S4 Fast gate** | Fail fast (~30 min) across core suites and hardware contracts | `make lint && make test`, `make ceftests`, `tests/vaapi/ihd_contract_test.py`, `tests/vaapi/vaapi_modifier_test.py`, core hermetic suites + smoke journeys | 100% green, 0 retries on hermetic suites, 0 crashes/hangs. Stop early on any failure. |
| **S5 Web-compat** | Catch UA/Client-Hints, live-site, and optional web-platform regressions | `tests/ua_client_hints_test.py`, interleaved `qa` (`ECEF_TEST_QA_PART=sites`) + `community-live` (old vs new), optional `tests/web-feature-matrix/run-feature-matrix.py` | UA/Client-Hints matches pinned Chromium version. Live-site old-vs-new diff: **BLOCKING** — every reproducing difference fixed or explained in upgrade notes with a written reason. |
| **S6 Full gate** | Full four-phase qualification (`functional`, `journeys`, `performance`, `soak`) | `make rc` (wraps `scripts/rc.sh` / `tests/release-gate.py --parallel-phases`) | 0 failures, 0 unallowlisted skips (`SKIP_ALLOWLIST`), symmetric-filesystem quiet A/B pass vs previous release, soak <= 5% growth. |
| **S7 Reviews** | Three independent reviews (reviews-first before final freeze) | Patch reviewer + Code reviewer + Release reviewer + `scripts/check-public.sh --range main..HEAD --tree` | All 3 reviewers report **GO**; confidentiality scan clean; `tests/version-consistency-test.py` passes; docs/manifests/patch counts synchronized. |
| **S8 RC handoff** | Deliver staged RC bundle + summary + 10-min hardware checklist | Staged tarball + `.sha256` + `RC-EVIDENCE.md` | **User approves** -> tag, push, and publish release. |

---

## 2. Suggested Upgrade Notes Format (External Only)

Keep upgrade tracking notes outside the repository (for example `/tmp/ecef-upgrade-cef-<ver>/notes.md`). Never commit scratch upgrade notes into git.

```markdown
# CEF Upgrade Notes — <target Chromium version> (branch <branch>)
- Target: CEF branch `<branch>`, commit `<sha>`, Chromium `<x.y.z.w>` (channel: stable|beta)
- Current pin: `scripts/build-cef.sh` (`<old_branch>` @ `<old_sha>`)
- Stages:
  - S0 Detect: done (<date>) — <reason for chosen branch>
  - S1 Patch rebase: done — <N clean, M upstreamed/dropped>
  - S2 API / GN delta: done — <host breaks, gn_args.py additions>
  - S3 Build: done — <BUILD-MANIFEST build_id, patch_set>
  - S4 Fast gate: done — <lint/ctest/ceftests/iHD/VA-API/core results>
  - S5 Web-compat: done — <UA/CH, qa sites + community-live old-vs-new, optional feature-matrix>
  - S6 Full gate: done — <make rc RC-EVIDENCE.md path, symmetric A/B paths>
  - S7 Reviews: done — patch=GO, code=GO, release=GO
  - S8 RC handoff: awaiting user approval
```

---

## 3. Detailed Stage Recipes & Judgement Notes

### S0 — Detect

Check the current pin in `scripts/build-cef.sh` against Chrome Linux Stable, Spotify's CEF builds index (`stable` and `beta`), and Bitbucket's CEF branches:

```sh
# 1. Current pin
grep -E '^CEF_(BRANCH|COMMIT)=' scripts/build-cef.sh

# 2. Current Chrome Linux Stable (VersionHistory API)
curl -fsSL 'https://versionhistory.googleapis.com/v1/chrome/platforms/linux/channels/stable/versions?orderBy=version%20desc&pageSize=1'

# 3. Newest Spotify CEF linux64 stable and beta builds
curl -fsSL 'https://cef-builds.spotifycdn.com/index.json' | python3 -c '
import json, sys
vers = json.load(sys.stdin)["linux64"]["versions"]
for ch in ("stable", "beta"):
    c = [v for v in vers if v.get("channel") == ch]
    print(ch, c[0]["cef_version"] if c else "none")
'

# 4. Check whether a CEF release branch exists on Bitbucket for Chrome Stable branch <B>
curl -fsSL 'https://bitbucket.org/!api/2.0/repositories/chromiumembedded/cef/refs/branches?q=name~"<B>"'
```

**Judgement notes:**
- **Target branch selection rule:** Prefer the newest CEF `stable` release matching Chrome Linux Stable. If Spotify's prebuilt `stable` channel lags Chrome Stable (as in the 158 -> 160 upgrade, where branch `8195` was published on CEF's `beta` channel while `stable` remained on `8127`), select the newest CEF release branch from `beta` / Bitbucket that builds cleanly and passes S1–S8.
- **Pin on a CEF beta branch:** When the active pin is on a CEF `beta` branch whose Chromium milestone is ahead of Chrome Linux Stable (for example, Chromium `160.0.8195.19` on CEF beta branch `8195` while Chrome Linux Stable is `159` and prebuilt CEF stable is `158`):
  - Upstream security and stabilization fixes continue landing on that release branch until it is promoted to stable.
  - Once that Chromium milestone reaches Chrome Stable and CEF promotes the same branch to `stable`, treat the bump to the stable commit on the **same branch** as an expedited point update through S1–S8 (patches normally rebase with minimal or zero conflict on the same branch).
  - **Never** advance from a pinned beta branch to a newer beta milestone (for example, `160` -> `161`) unless the user explicitly asks.
- When the user asks to start an upgrade, create branch `upgrade/cef-<ver>` (`git checkout -b upgrade/cef-<ver>`).

### S1 — Patch Rebase

1. **Check upstream drop conditions from [docs/patches.md](../patches.md)** against a clean, unpatched upstream checkout (`$CEF_SRC` and `$CHROMIUM_SRC`):
   - Inspect each patch's **Drop condition** in [docs/patches.md](../patches.md) (check the named header/file for the upstream symbol or fix).
   - **Judgement note:** Run drop checks only against an **unpatched** upstream checkout (never against a warm tree that still has Patch #9/#10 applied, where Patch #10's `PixmapFromBuffers(` would falsely look like an upstream fix for Patch #9). If a drop condition matches, verify the upstream fix actually passes the patch's **Covered by (existing tests)** list in [docs/patches.md](../patches.md) before dropping the patch.

2. **Dry-run patch application** without mutating any shared warm tree:
   - On a fresh upgrade checkout, update `CEF_BRANCH`/`CEF_COMMIT` in `scripts/build-cef.sh` and run `make cef-args CEF_WORK=/path/to/cef-work` (which runs `automate-git.py --no-build --no-distrib`, `gclient_hook.py`, `scripts/apply-cef-patches.sh`, and `gn gen`).
   - To test patches non-destructively against an existing tree first, copy only the touched files into a temp dir or run `patch -d "$TARGET" -p1 --forward --dry-run < scripts/patches/<p>.patch` (remember Patches #1/#2/#3 layer on `cef`, and Patches #9/#10 layer on `media/gpu/vaapi/vaapi_video_decoder.cc` plus CEF-patched `ui/ozone/platform/x11/ozone_platform_x11.cc` — `scripts/apply-cef-patches.sh` handles reverse-unapply and single-pass resets automatically).

3. **Resolve conflicts & regenerate headers:**
   - Assign one patch-rebase engineer per conflicting patch. Cross-reference the affected capability in [docs/integration-points.md](../integration-points.md) to confirm the invariant and covering tests. Regenerate every modified patch at 0 fuzz / 0 offset.
   - Whenever any `cef-*.patch` touches `include/`, `scripts/apply-cef-patches.sh` runs CEF's `tools/translator.sh` and `python3 version_manager.py -c --force-update` so C API wrappers and all API hashes match.
   - Refresh `# Target repository:` comments in rebased patch headers, update [docs/patches.md](../patches.md) (including **Covered by (existing tests)** and **Drop condition**), and verify:
     ```sh
     bash scripts/check-public.sh --dir scripts/patches/
     python3 tests/version-consistency-test.py
     ```

### S2 — API & GN Delta

1. **Diff CEF C++ headers (`include/`) and intersect with `host/` and `scripts/patches/`:**
   ```sh
   diff -ru --exclude=capi --exclude='cef_version*.h' --exclude=cef_api_hash.h \
     "$OLD_CEF_ROOT/include" "$NEW_CEF_ROOT/include" > /tmp/ecef-upgrade/include.diff || true

   # Inspect removed/renamed lines and check whether host/ or scripts/patches/ reference them:
   grep -E '^-[^-]' /tmp/ecef-upgrade/include.diff | head -n 80
   # For any changed symbol <SYM>, check usage in host/ and patches:
   git grep -n "<SYM>" host/ scripts/patches/ || true
   ```
   **Lesson from 158 -> 160:** Public `include/` diffing caught 6 `#if CEF_API_ADDED(16000)` enum renames (0 `host/` compile breaks), while internal C++ visibility changes (`views::DesktopWindowTreeHostLinux::CloseNow()` becoming `protected` in `window_x11.cc`) only showed up when compiling `libcef.so` in S3. Check symbols called by `scripts/patches/*.patch` in the new internal headers too.

2. **Diff GN args (`gn args --list`) AND upstream `cef/tools/gn_args.py` against `scripts/cef-args.gn`:**
   ```sh
   # Compare upstream CEF's mandatory GN args between old and new CEF trees
   diff -u "$OLD_CEF_SRC/tools/gn_args.py" "$NEW_CEF_SRC/tools/gn_args.py" | grep -E '^[+-].*(args\[|use_|enable_)'

   # Check every flag in scripts/cef-args.gn against the new tree's gn args --list
   for k in $(awk -F= '/^[a-zA-Z0-9_]+=/{print $1}' scripts/cef-args.gn); do
     gn args "$NEW_OUT" --list="$k" --short >/dev/null 2>&1 || echo "UNKNOWN GN ARG: $k"
   done

   # Final S2 gate: dry-run gn gen (0 warnings/errors)
   make cef-args CEF_WORK=/path/to/cef-work
   ```
   **Lesson from 158 -> 160:** Diffing `cef/tools/gn_args.py` immediately surfaces new mandatory Chromium assertions like `use_alloc_token=false` (required by `//base/allocator/allocator.gni` whenever `use_partition_alloc_as_malloc=false`) before `gn gen` fails.

3. **Behavioral regressions (not API-detectable):** Upstream changes that keep the same C++ signature while changing runtime behavior cannot be caught from headers alone. In 158 -> 160, three hit `ecef`:
   - `FindTabHelper::StartFinding` `scroll_to_match` breaking incremental `ecef-isearch` -> gated in S4 by `csp-sandbox` (`html-isearch-anchor`, `html-isearch-next`).
   - `OSCrypt` / `SecretPortalKeyProvider` stalling `ceftests` on D-Bus -> gated in S4 by `make ceftests` (`--password-store=basic` asserted in `tests/ceftests-test.py`; compare any new `ceftests` hang against `host/chromium_flags.h`).
   - `VaapiVideoDecoder::AllocateCustomFrame(PIXEL_FORMAT_ARGB)` adding `kVideoProcessWrite` and causing Intel `iHD` Tile4 stripes -> gated in S4 by `tests/vaapi/ihd_contract_test.py` and `tests/vaapi/vaapi_modifier_test.py`.

### S3 — Build

- Build inside the pinned Debian 13 `bwrap` rootfs (verify `ECEF_DEB13_RUN` preflight first) on remote build hosts using warm trees (`git fetch` + incremental `autoninja`):
  - **Release** CEF distribution (`make cef CEF_WORK=...`, main build)
  - **DCHECK** CEF distribution (`scripts/build-cef.sh --dcheck`, for functional debugging only — never for performance benchmarks)
  - **`ecef` + sanitizers** (`ASan+UBSan`, `TSan`) against the new CEF headers/libs
- Verify `BUILD-MANIFEST`:
  - `cef_version`, `chromium_version`, `patch_set_sha256_16` match `scripts/patches/`
  - `proprietary_codecs=true`, `ffmpeg_branding="Chrome"`
  - `isa_compiler_flags` portable x86-64 baseline (0 AVX-512 instructions, no `-march=native`)
  - `host_path_strings_in_libcef: 0`
- Rebuild `ecef` (`make clean && make && make version`) and confirm `CMakeLists.txt` accepts `BUILD-MANIFEST` without `-DECEF_ALLOW_STOCK_CEF=ON`.

### S4 — Fast Gate (~30 min)

Run existing fast checks across supported platforms (`EWM + pwayl`, X11/Xwayland reparent, EXWM, and `EWM + PGTK`):

Use short output paths (e.g. `ECEF_TEST_OUT_DIR=/tmp/ecef-upg`); `tests/ewm-real.sh` and `tests/ewm-ime.sh` enforce a fail-fast check on the exact Emacs daemon socket path so it stays under Linux's 108-byte `AF_UNIX` `sun_path` limit.

1. `make lint && make test` (includes `ecef-version-consistency-test`, `ecef-ua-client-hints-test`, `doc-sync`, `doc-dev`)
2. `make ceftests` (runs with `--password-store=basic`)
3. Hardware VA-API contract & modifier checks:
   - `python3 tests/vaapi/ihd_contract_test.py` (pinned Intel `iHD` across MTL/ARL/ADL + Wayland mode)
   - `python3 tests/vaapi/vaapi_modifier_test.py` (DRI3 1.2 default, DRI3 1.0 LINEAR fallback, and forced Tile4 `sw-fallback`)
4. Impact/fast suites: `ewm-real-pwayl`, `ewm-media-pwayl`, `ewm-ime-pwayl`, `ewm-perm-edge-pwayl`, core X11 hermetic suites (including `csp-sandbox`, `video-pixels`, `hwdec-mse`, `screen-share-source`, `sandbox`), and smoke journeys (`make gate GATE_ARGS="--profile smoke"`).

Stop immediately on any failure and root-cause before spending hours on S5/S6.

### S5 — Web-Compat

Run compatibility checks against the new build on private GPU X displays (`:190`–`:199`):

1. **UA & Client Hints version consistency (hermetic, gated):**
   ```sh
   python3 tests/ua_client_hints_test.py --display :195 --build-dir build
   ```
   Verifies default `User-Agent`, `navigator.userAgent`, `Sec-CH-UA`, `Sec-CH-UA-Full-Version-List`, and `navigator.userAgentData` (`brands`, `fullVersionList`) match the pinned Chromium version in `scripts/build-cef.sh`.
2. **Live-site old-vs-new comparison (BLOCKING, reusing `qa` sites + `community-live`):**
   Run the existing `qa` sites suite (`ECEF_TEST_QA_PART=sites`, ~20 live public sites with interactions) and `community-live` interleaved against the **OLD** and **NEW** builds in the same session on the same private display/WM so any transient site outage affects both builds equally:
   ```sh
   for side in old new; do
     BUILD_DIR="/path/to/${side}-ecef/build"
     ECEF_TEST_DISPLAY=:196 ECEF_TEST_QA_PART=sites \
       ECEF_TEST_OUT_DIR="/tmp/ecef-upg-qa-${side}" \
       ECEF_HOST_BIN="${BUILD_DIR}/host/ecef-host" \
       ./tests/run-test.sh qa
     ECEF_TEST_DISPLAY=:196 \
       ECEF_TEST_OUT_DIR="/tmp/ecef-upg-comm-${side}" \
       ECEF_HOST_BIN="${BUILD_DIR}/host/ecef-host" \
       ./tests/run-test.sh community-live
   done
   diff -u /tmp/ecef-upg-qa-old/results/sites.result /tmp/ecef-upg-qa-new/results/sites.result || true
   diff -u /tmp/ecef-upg-comm-old/community-live.result /tmp/ecef-upg-comm-new/community-live.result || true
   ```
   - Inspect per-site result lines and captured screenshots for every difference between `old` and `new`.
   - **Live-network retry policy:** Consistent with [docs/agents/testing-harness.md](testing-harness.md), live-network suites may use up to **2 retries** on transient network failures, logged as `FLAKY` in `tests/flake-history.jsonl` (never silently). If a site fails on **both** builds (`NO-COVERAGE`), explain the outage in upgrade notes or replace the broken URL.
   - **BLOCKING:** Every reproducing difference between `old` and `new` blocks the upgrade until either the regression is fixed or the expected site change is recorded with a written reason in the upgrade notes.
3. **Web-platform feature matrix (optional handbook tool):**
   ```sh
   # Compare old vs new builds (or diff against tests/web-feature-matrix/baseline.json):
   python3 tests/web-feature-matrix/run-feature-matrix.py --display :194 --build-dir /path/to/prev-ecef/build --out /tmp/ecef-upg-fm-old
   python3 tests/web-feature-matrix/run-feature-matrix.py --display :194 --build-dir build --out /tmp/ecef-upg-fm-new
   diff -u /tmp/ecef-upg-fm-old/observed.json /tmp/ecef-upg-fm-new/observed.json || true
   ```
   Probes 171 web-platform APIs and CSS features (logging host PID, elapsed time, and WebGL GPU renderer). Not part of CTest or the regular release gate; run during S5 to catch silent API or CSS feature drops across Chromium milestones.

### S6 — Full Gate

```sh
make rc
```

- Runs `scripts/rc.sh` -> `make dist` -> `sha256sum` -> `tests/release-gate.py --parallel-phases` across all four phases (`functional`, `journeys`, `performance`, `soak`) and all supported platforms (EWM + `pwayl`, X11/Xwayland reparent, EXWM, and EWM + PGTK), plus sanitizers, `proto-fuzz` 600 s, `ceftests`, `dist-smoke`, and real Wayland+Xwayland session tests.
- **Symmetric A/B parity (machine-checked hard gate):** `tests/release-gate.py` extracts the previous release onto the same filesystem type as the candidate by construction (`pick_prev_build_root`) and verifies both paths via `evaluate_ab_fs_symmetry`, recording both resolved paths and filesystem types in `summary.json` and **failing** the performance phase on any non-smoke profile if they differ (preventing `ext4`-vs-`tmpfs` PSS skew).
- Exit criteria: 0 failures, 0 unallowlisted skips (`SKIP_ALLOWLIST`), quiet A/B pass with symmetric filesystems, soak growth <= 5%.

### S7 — Reviews (Three Independent Reviewers — Manual Gate)

Run reviews **before** final freeze whenever possible; apply post-gate change classification from [docs/agents/release-process.md](release-process.md#5-dual-independent-reviews--rc-flow) if a small doc/test fix is needed. Automated pre-checks (`make lint`, `tests/version-consistency-test.py`, `scripts/check-public.sh --range main..HEAD --tree`) run first; reviewer sign-off is a manual gate.

1. **Patch reviewer (manual):** Verifies the 6-point evidence standard, drop conditions, minimal diff scope, and [docs/patches.md](../patches.md) synchronization (including **Covered by (existing tests)**).
2. **Code reviewer (manual):** Verifies `host/` / Lisp changes, layering, concurrency/locking, `WHY` comments, and `docs/DECISIONS.md` ADRs for non-trivial changes.
3. **Release reviewer (automated scans + manual sign-off):** Verifies `scripts/check-public.sh --range main..HEAD --tree` (zero confidential strings, host aliases, or internal paths), `evaluate_ab_fs_symmetry` parity, zero unallowlisted skips, `tests/version-consistency-test.py` (dynamic patch count in `scripts/pack-upload.sh` and synced CEF/Chromium versions across `Makefile`, `README.md`, `CHANGELOG.md`, `docs/building.md`, `docs/patches.md`, `docs/compatibility.md`), and tarball portability (`make dist`, `make dist-smoke`).

All three reviewers must report **GO**.

### S8 — RC Handoff & 10-Minute Hardware Checklist

Deliver to the user:
- Staged relocatable tarball + `.sha256` + `RC-EVIDENCE.md`
- One-page upgrade summary (CEF/Chromium versions, security/CVE notes, patches rebased/dropped, S5 web-compat summary, S6 A/B numbers)
- **10-minute hardware checklist** across supported environments:
  - **EWM + `pwayl`:** launch, first paint, `fcitx5` IME commit, Google Meet screen/window share via portal, VA-API video playback (`M-x ecef-info` confirms `hw + <modifier>`, never `sw-fallback`).
  - **X11/Xwayland reparent on Intel GPU (`iHD_drv_video.so`):** YouTube and Bilibili video playback (`M-x ecef-info` confirms `hw + <modifier> (DRI3 1.2)` or `hw + LINEAR`, zero stripes, never silent `sw-fallback`), Meet window share, `fcitx5` IME.
  - **EXWM & EWM + PGTK:** basic navigation, fullscreen controls auto-hide, IME.

Wait for explicit user approval before tagging, pushing, or publishing the GitHub release.

---

## 4. Engine-Patch 6-Point Evidence Standard

Apply a CEF/Chromium patch ONLY when no Chromium flag, CEF setting, or host-side fix exists. Before adding any new patch or leak mitigation (including soak failures), satisfy all 6 points and record points 1–5 in the new patch's file header:

1. **Study upstream code:** Verify whether the behavior is intended (caches, pools, lazy release) or a genuine bug.
2. **Compare against Google Chrome:** Run the exact same workload on Google Chrome and record the comparison.
3. **Prove unbounded growth (for leaks):** Demonstrate the resource grows without bound and is never reclaimed on idle.
4. **Search upstream first:** Check upstream CEF/Chromium issues and commits; prefer cherry-picking an existing upstream fix.
5. **Quantify realistic user impact:** State who hits it and how often in real Emacs sessions.
6. **Document & test:** Record items 1–5 in `scripts/patches/<name>.patch` (for new patches; never edit existing patch files without intending to change `patch_set_sha256_16`), document **Covered by (existing tests)** and the **Drop condition** in [docs/patches.md](../patches.md), add or update the covering test, update `CHANGELOG.md`, and inform the user.

---

## 5. Agent Workflow, Timebox, Escalations & Security Policy

### Roles
- **Upgrade lead (single committer):** Owns upgrade notes, branch history, S0/S2/S8 coordination, and final commit series.
- **Patch-rebase engineers (one per conflicting patch):** Resolve S1 conflicts in parallel using [docs/integration-points.md](../integration-points.md) and the 6-point evidence standard.
- **Build runner:** Runs S3 Debian 13 rootfs CEF Release/DCHECK builds and `ecef` sanitizer builds on remote build hosts.
- **Compat tester:** Runs S4 fast gate and S5 web-compat checks on local GPU displays.
- **Three independent reviewers:** Patch reviewer, code reviewer, and release reviewer (S7).

### Timebox
- If any blocker has no root cause within **~2 days**, **skip that Chromium milestone**, keep the current pinned release intact, and report the blocker and evidence to the user.
- **Never ship a partial upgrade** (never ship with broken patches, unallowlisted skips, or unexplained live-site/A/B regressions).

### Mandatory Escalation Rules (Ask the User)
Stop and ask the user immediately when an upgrade encounters:
1. A patch that requires a **new design** (not a mechanical rebase).
2. An **unexplained persistent regression** (functional, live-site, VA-API, or performance/memory).
3. Any change affecting **DRM/Widevine**, the **OS sandbox**, or **security policy**.
4. A **dropped user-visible feature**.

### Security-Release Policy
- Routine Chromium point releases within a branch are **folded into the next monthly upgrade**.
- **Exception — critical in-the-wild CVE:** Trigger an expedited upgrade running the same **S1–S8** stages and identical pass bars (no skipped gates).
