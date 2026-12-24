# Maintenance Runbook

Standing quality bar, review gates, regression policy, and bug-triage workflow for `ecef` maintenance.

---

## 1. Per-Change Requirements

Every change merged into `main` or shipped in a release must satisfy all five requirements:

1. **Root cause stated:** Identify and explain the underlying mechanism before writing code. Never mask bugs behind retries, sleeps, or defensive band-aids.
2. **Regression test:** Include an automated test that fails before the fix and passes after (or record a written technical reason in the commit message if an automated test cannot cover the condition).
3. **One logical commit:** Keep history linear and self-contained. Fold corrections into unpushed commits with `git commit --fixup` / `git rebase -i --autosquash` (or `git commit --amend` for `HEAD`).
4. **Docs and changelog updated together:** Update `CHANGELOG.md` and any affected documentation (`README.md`, `docs/`, `doc/ecef.texi`, `docs/DECISIONS.md`) in the same change.
5. **Public hygiene and baseline checks clean:** `bash scripts/check-public.sh --tree` (plus `--staged`), `make lint`, and `make test` must pass with zero warnings or confidentiality hits.

---

## 2. Two Independent Reviews Before Any Release

No change lands on a release until two independent reviews both report **GO**. Reviews run **before** any long release gate (in small per-change batches during normal development, or on the candidate `HEAD` before an on-demand full gate) so design and documentation findings are fixed before spending hours on full qualification. See [docs/agents/release-process.md](release-process.md#5-dual-independent-reviews--rc-flow) for the fast/nightly gate cadence and post-gate change classification.

1. **Code-quality and design review:**
   - Architecture and layering integrity, patch minimality, and absence of dead code or ad-hoc workarounds.
   - Concurrency and locking correctness (module `epoll`/`pidfd`/`timerfd`, host IPC thread, CEF UI/IO thread invariants).
   - Error handling, bounds checking, resource cleanup, and inline `WHY` comments on non-obvious logic.
2. **Release review:**
   - Public hygiene and confidentiality (`scripts/check-public.sh` across tracked files, commit messages, and diff ranges).
   - Scope compliance (fixes/security updates only on patch releases; no unrequested features).
   - Test honesty (end-to-end outcome assertions, zero unallowlisted skips, hardware-path assertions).
   - Documentation, `CHANGELOG.md`, `doc/ecef.info` / `doc/ecef-dev.info`, and packaged tarball portability (`make dist`, `make dist-smoke`).

---

## 3. No Silent Coverage Loss & Hardware-Path Assertions

- **Loud skips:** Any `SKIP` in a required gate suite fails `tests/release-gate.py` unless the suite or check is explicitly registered in `SKIP_ALLOWLIST` with a written reason. The gate console output, `summary.json`, and HTML report list every skip (both allowlisted and unallowlisted).
- **Hardware-path assertions:** Tests for GPU/hardware-accelerated features must verify the actual runtime path and format modifier taken, not merely that rendering or playback succeeded:
  - `tests/vaapi/vaapi_modifier_test.py` checks `ECEF_EVT_DIAG` and `M-x ecef-info` for the active decode path (`hw + LINEAR`, `hw + implicit`, or `sw-fallback`), the exported VPP DRM format modifier, and the forced non-linear modifier safety net (`ECEF_VAAPI_TEST_FAKE_MODIFIER`).

---

## 4. Regression Baselines

Every release candidate is compared against the previous tagged release across all four gate phases:

- **Functional:** Full core and extended suites, WM matrix, EWM (`pwayl` and PGTK), EXWM, Wayland+Xwayland session, sanitizers (`ASan+UBSan`, `TSan`), `ceftests`, fuzzing, and `dist-smoke`.
- **User journeys:** All 17 recorded 30 fps visual journeys.
- **Quiet performance A/B:** Interleaved runs (`bench/bench.py`, `bench/bench-chrome.py`, `bench/bench-std.py`, `bench/bench-power.py`) under `${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}` with `cpu_busy < 15%`. Both builds under comparison must run from the same filesystem type and extraction path layout (for example, both extracted into `/tmp` or both on local disk) and record both exact paths in the A/B report.
- **Memory & soak:** Total PSS, per-view renderer PSS, and 60-minute / EWM soak growth (`<= 5%` RSS/PSS/FD/memfd/X-resource growth).

No unexplained regression ships.

---

## 5. Real-Environment & Vendor-Contract Coverage

- **Real Wayland + Xwayland session:** `tests/wayland-xwayland-session.sh` runs inside an isolated headless Wayland compositor (`gnome-shell`, `mutter`, or `weston`) with `WAYLAND_DISPLAY` and `XDG_SESSION_TYPE=wayland` exported alongside rootful Xwayland on a private display (`video-pixels`, `hwdec-mse`, `screen-share-source`, `cuj5`, `ime`).
- **Pinned mock-i915 Intel `iHD` contract test:** Hardware paths that lack local GPU hardware must have deterministic contract coverage. `tests/vaapi/ihd_contract_test.py` compiles and runs `tests/vaapi/ihd_contract_test.cpp` against unmodified pinned `iHD_drv_video.so` and `libigdgmm.so.12` (versions pinned in `tests/env/versions.mk`, fetched via `tests/vaapi/fetch-ihd-debs.sh`) inside a mock-i915 harness covering Meteor Lake, Arrow Lake, and Alder Lake PCI IDs.
- **Portable hardware probe:** `tools/ecef-va-probe` (built via `make va-probe`) probes DRM render-node VA-API VPP `RGB32` surface allocation and exported DRM modifiers directly on target machines.

---

## 6. Design Governance

- **ADR-first:** Record any non-trivial design change, protocol extension, or trade-off in [docs/DECISIONS.md](../DECISIONS.md) (with rejected alternatives and evidence) before implementing it.
- **No ad-hoc sprawl:** Reject special-case hacks, duplicate mechanisms, and environment-variable sprawl.
- **Preserve layering:** Maintain clean separation across Emacs Lisp (`lisp/`), the pure-C11 dynamic module (`module/ecef-module.c`), the C++20 out-of-process host (`host/`), and CEF/Chromium, communicating strictly via the 16-byte LE framed protocol in `protocol/ecef_proto.h` and `protocol/PROTOCOL.md`.

---

## 7. Git History & Scope Rules

- **History:** Linear commit history on `main`, one logical change per commit, concise `subsystem: summary` messages stating what/why/tested, zero fixup or review-round noise, never rewrite pushed history, and create tags only for reviewed releases.
- **Patch releases (`v1.1.x`):** Carry fixes only (bug fixes, security/CEF updates, test and documentation fixes).
- **Scope discipline:** Maintenance scope covers bug fixes, security and CEF updates, tests, and documentation. New user-facing features are implemented only on explicit user request; gaps found during audits are proposed first rather than silently added.

---

## 8. CEF Update Cadence

- **Monthly-capable, user-initiated upgrades:** `ecef` maintains a staged CEF/Chromium upgrade handbook (`S0`–`S8`) capable of tracking monthly Chrome stable releases up to a Release Candidate. Upgrades run **only when the user asks**; agents never initiate an unrequested engine bump or publish without explicit approval.
- **Security-release policy:** Routine Chromium point releases within a branch are folded into the next monthly upgrade. Critical in-the-wild Chromium CVEs follow an expedited `S1`–`S8` path with the same quality gates.
- **Security trade-off:** Between deliberate upgrades, upstream Chromium fixes landed after the pinned revision remain unapplied until the next upgrade. Users browsing untrusted sites should inspect `M-x ecef-version` or `BUILD-MANIFEST` for the active Chromium version.
- When an upgrade is initiated, follow the staged `S0`–`S8` runbook, 6-point patch evidence standard, web-compat/canary checks, and hardware checklist in [docs/agents/cef-upgrade.md](cef-upgrade.md).

---

## 9. Bug-Triage Flow

1. **Collect report:** Inspect user-submitted diagnostics from `M-x ecef-bug-report` (which captures host/module versions, runtime environment, and `M-x ecef-info` VA-API/renderer diagnostics).
2. **Reproduce:** Build a minimal local or WM reproduction (using `tests/wayland-xwayland-session.sh` for Wayland+Xwayland session issues, or `tools/ecef-va-probe` for DRM/VA-API surface layout issues on target GPUs).
3. **Root cause:** Isolate the exact mechanism. For visual/timing bugs, follow the video-first rule in [docs/agents/testing-harness.md](testing-harness.md). For engine-level issues, satisfy the 6-point evidence standard in [docs/agents/cef-upgrade.md](cef-upgrade.md) before adding or modifying `scripts/patches/`.
4. **Failing regression test:** Write a hermetic test (or hardware contract test) that fails on the unpatched tree.
5. **Minimal fix:** Implement the smallest clean fix preserving layering, with `WHY` comments, `docs/DECISIONS.md` (if non-trivial), and `CHANGELOG.md` updated in the same change.
6. **Two independent reviews + gate:** Obtain **GO** from both the code-quality/design review and the release review, and pass the release gate (`make gate`).
7. **Patch release (`v1.1.x`):** Tag and publish only after explicit user approval (or pre-authorized release instruction).
