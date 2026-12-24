# Dependency Upgrade Handbook (Emacs, `pwayl`, EWM, EXWM, System)

Recipe handbook for bumping pinned versions of GNU Emacs, `pwayl` (and Skia), EWM, EXWM/`xelb`, or system packages (VA-API drivers, portal/GTK stack). For CEF/Chromium upgrades, see [docs/agents/cef-upgrade.md](cef-upgrade.md).

---

## 1. Upgrade Flow

1. **Bump the pin in `tests/env/versions.mk`:**
   - Update the target commit, version, SHA-256, and `WHY` comment (Emacs commit, `pwayl` branch/commit, Skia Debian pin, EWM commit/patches/features, EXWM/`xelb` release, or Intel `iHD` driver pin).
   - For EWM bumps, check that every patch in `tests/env/patches/ewm-*.patch` applies cleanly (`git apply --check`) and drop any patch that landed upstream.
2. **Build the updated test variant (on a build host if heavy):**
   ```sh
   make test-emacs-<variant>   # pwayl, ewm, notk, exwm, or pgtk
   make test-emacs-check
   ```
   Never build into a directory a running gate is using; use a throwaway `ECEF_EWM_EMACS_DIR` / `ECEF_TEST_ELPA` for staging if needed.
3. **Probe the new build before running GUI suites (recipe below):**
   - Look up the relevant capabilities in [docs/integration-points.md](../integration-points.md) and paste their symbols into the isolated batch Emacs snippet below to see quickly if anything was renamed, removed, or changed arity.
   - Also check whether the upstream release introduced a cleaner public API that lets us drop a private (`--`) workaround or advice.
4. **Adapt `ecef` and update `docs/integration-points.md`:**
   - Prefer feature detection (`fboundp`/`boundp`/`featurep`) when supporting both old and new versions cleanly, or switch to a better upstream API when one is available.
   - Update the affected capability description in [docs/integration-points.md](../integration-points.md) to reflect how `ecef` integrates now.
5. **Run affected suites:**
   - **EWM or `pwayl` / Skia:** `ewm-real-pwayl`, `ewm-features-pwayl`, `ewm-ime-pwayl`, `ewm-perm-edge-pwayl`, `ewm-media-pwayl`, `ewm-media-download-pwayl`, `ewm-hidpi-pwayl`, `hidden-resources-ewm-pwayl`, and the corresponding PGTK EWM suites (`ewm-real`, `ewm-features`, `ewm-ime`, ...).
   - **GNU Emacs core:** `make lint && make test`, the X11 Tier-1 set (`python3 tests/run-suite.py --tier 1`), EWM suites, and EXWM suites.
   - **EXWM / `xelb`:** `exwm-full`, `exwm-switch`, `exwm-crash`, `exwm-hidpi`, `exwm-wsdel`, `fullscreen-exwm`, `perm-edge-exwm@exwm`, and `*@exwm` suites.
   - **Intel `iHD` / VA-API:** `tests/vaapi/ihd_contract_test.py` and `tests/vaapi/vaapi_modifier_test.py`.
6. **Qualify with the release gate and update docs:**
   - Run `make lint && make test` and `make gate` (or `make release-gate` before a release).
   - Update pinned versions in `README.md`, `docs/compatibility.md`, `docs/integration-points.md`, and `CHANGELOG.md`.
   - Verify `bash scripts/check-public.sh --tree` and `--range main..HEAD` are clean.

---

## 2. Batch Probe Recipe (Emacs, EWM, EXWM/`xelb`)

Run against a candidate build in an isolated `HOME`/`XDG_*` temp dir before launching GUI tests. Paste the symbols from the capability you are checking in [docs/integration-points.md](../integration-points.md) into the `syms` list below (leave `EWM_DIR` or `EXWM_DIR` empty to skip that WM):

```sh
EMACS="${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/pwayl/bin/emacs"
EWM_DIR="${ECEF_TEST_ELPA:-$HOME/.cache/ecef-test-elpa}/ewm/src"
EXWM_DIR="$(ls -1d "${ECEF_TEST_ELPA:-$HOME/.cache/ecef-test-elpa}"/exwm-*/ 2>/dev/null | tail -n 1)"
XELB_DIR="$(ls -1d "${ECEF_TEST_ELPA:-$HOME/.cache/ecef-test-elpa}"/xelb-*/ 2>/dev/null | tail -n 1)"
TMP="$(mktemp -d /tmp/ecef-dep-probe-XXXXXX)"; trap 'rm -rf "$TMP"' EXIT

env HOME="$TMP" XDG_CONFIG_HOME="$TMP/cfg" XDG_CACHE_HOME="$TMP/cache" \
    XDG_DATA_HOME="$TMP/data" XDG_STATE_HOME="$TMP/state" GSETTINGS_BACKEND=memory \
    "$EMACS" -Q --batch --eval "
(progn
  (when (and (not (string-empty-p \"$EWM_DIR\")) (file-directory-p \"$EWM_DIR\"))
    (add-to-list 'load-path (expand-file-name \"lisp\" \"$EWM_DIR\"))
    (let ((so (expand-file-name \"compositor/target/debug/libewm_core.so\" \"$EWM_DIR\")))
      (when (file-exists-p so) (module-load so)))
    (require 'ewm))
  (when (and (not (string-empty-p \"$XELB_DIR\")) (file-directory-p \"$XELB_DIR\"))
    (add-to-list 'load-path \"$XELB_DIR\"))
  (when (and (not (string-empty-p \"$EXWM_DIR\")) (file-directory-p \"$EXWM_DIR\"))
    (add-to-list 'load-path \"$EXWM_DIR\")
    (require 'exwm))
  (princ (format \"Emacs %s (modules=%S)\n\" emacs-version module-file-suffix))
  ;; Paste symbols from the capability you are checking in docs/integration-points.md:
  (dolist (s '(ewm-mode ewm-surface-mode ewm--place-surface-buffer
               ewm-layout--on-post-command ewm-layout--reading-key-p
               ewm-intercept-keys-module ewm-set-fullscreen-module))
    (princ (format \"  %-38s fbound=%-3s arity=%-12S bound=%s\n\"
                   s (if (fboundp s) \"yes\" \"no\")
                   (if (fboundp s) (func-arity s) nil)
                   (if (boundp s) \"yes\" \"no\")))))"
```

### Judgement notes

- **X11-only Emacs symbols:** On `pwayl` or PGTK Emacs (built without `X11`), `x-popup-menu` and `x-window-property` are not bound; check them against the `notk` X11 Emacs build.
- **Private EWM/EXWM symbols (`--`):** Symbols like `ewm-layout--reading-key-p`, `ewm--place-surface-buffer`, or `exwm-input--on-ButtonPress` are feature-detected via `fboundp` at runtime so `ecef` does not crash, **but** a missing symbol or changed arity still signals a behavioral regression (e.g. hints dropping focus or Quail composition breaking). Check the upstream git log for the replacement or a newer public API.

---

## 3. Escalation Rule

Agents run steps 1–6 autonomously. Escalate to the user **only** when:
- An upstream dependency removes a needed capability with **no replacement** (meaning a user-visible feature or platform would degrade or be dropped).
- An upgrade requires a change to sandbox policy, Widevine/DRM handling, or a new CEF/Chromium engine patch.
