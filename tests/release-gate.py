#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Release gate orchestrator for ecef (functional, journeys, performance, soak).

Orchestrates four release-qualification phases and writes lightweight outputs to
<releases-dir>/<ver>/ (summary.json, report.html, soak-resources.{csv,svg}, perf/;
default releases dir: $RELEASE_DIR or ~/.cache/ecef/release-gate, outside the tree) and
bulky evidence (artifacts/, videos/, logs/) to --artifacts-dir/<ver>/ (default
$XDG_CACHE_HOME/ecef/release-gate/<ver>):

  functional    lint, CTest unit tests, hermetic functional suites, ASan+UBSan
                and TSan builds of ecef-module + ecef-host, proto-fuzz,
                ceftests, dist-smoke, and extended platform/safety suites.
  journeys      ffmpeg x11grab recordings of user journeys with frame/SSIM
                visual scoring (FVC, SI, LVC) and diff clips on failure.
  performance   ecef/bench benchmarks under scripts/perf-run.sh.  Previous
                release is built from its git tag (git archive <prev>) or
                <releases-dir>/<prev>/ecef-<n>.tar.gz and benchmarked
                interleaved (prev, cur, prev, cur, ...); Mann-Whitney U
                comparison (5% + absolute noise floors), or stored-summary /
                baselines.json fallback.
  soak          soak.el + focus-fuzz.el + EWM soaks with periodic
                RSS/PSS/FD/memfd/X/CPU sampling -> CSV + SVG curves (fails if
                any steady-state resource grows > 5%).

Usage:
  make release-gate                                     # release profile
  make release-gate GATE_ARGS="--profile fast"          # fast dev gate
  make release-gate RELEASE_GATE_PROFILE=smoke          # smoke end-to-end
  python3 tests/release-gate.py --profile release --dry-run
"""

from __future__ import annotations

import argparse
import concurrent.futures
import csv
import datetime
import html
import importlib.util
import json
import math
import os
import platform
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

try:
    import numpy as np
    from PIL import Image
except ImportError:
    np = None  # type: ignore[assignment]
    Image = None  # type: ignore[assignment]

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gpu_x import (  # noqa: E402
    ALLOWED_DISPLAY_MAX,
    ALLOWED_DISPLAY_MIN,
    GpuX,
    start_x,
    validate_display,
)

SCRIPT_DIR = Path(__file__).resolve().parent
PROJ_DIR = SCRIPT_DIR.parent
CLK_TCK = os.sysconf(os.sysconf_names["SC_CLK_TCK"])

LIVE_NET_SUITES: set[str] = {"cuj"}
MAX_LIVE_RETRIES = 2
MAX_FLAKY_ALLOWED = 2
MWU_ALPHA = 0.05
MIN_REL_DELTA = 0.05
SOAK_MAX_GROWTH_PCT = 5.0
PERF_INTERLEAVED_RUNS = 5
PERF_FALLBACK_RUNS = 7

# Profile configurations (POST-V1-GATE-SAVINGS.md):
# - release (alias: full): full release qualification (all 4 Emacs environments:
#   notk/pwayl+EWM/pgtk+EWM/EXWM, 60/45/10m soaks, 600s proto-fuzz, WPT,
#   ceftests, crash/hang, tarball smoke, full 5-7x performance).
# - nightly: deduped suites + full 60/45/10m soaks + 20m x 3 fuzz targets + full performance.
# - fast: deduped suites + 15/10/5m soaks + 60s x 3 fuzz targets + full performance.
# - smoke: minimal 5-8 min end-to-end sanity check.
PROFILE_CONFIGS: dict[str, dict] = {
    "smoke": {
        "full_suites": False,
        "require_test_env": False,
        "fuzz_mode": "proto",
        "fuzz_secs": 5,
        "fuzz_replay_short": 2,
        "journeys_fps": 15,
        "soak_min": 0.5,
        "exwm_soak_min": 0.5,
        "soak_sample_sec": 8.0,
        "fuzz_steps": 30,
        "fuzz_modes": ("xfwm4", "ime"),
        "fuzz_timeout": "180",
        "ewm_soak_secs": 20,
        "ewm_sample_sec": 5.0,
        "ewm_focus_fuzz": False,
        "check_soak_growth": False,
        "wayland_session": False,
    },
    "fast": {
        "full_suites": True,
        "require_test_env": False,
        "fuzz_mode": "all",
        "fuzz_secs": 60,
        "fuzz_replay_short": 5,
        "journeys_fps": 30,
        "soak_min": 15.0,
        "exwm_soak_min": 10.0,
        "soak_sample_sec": 30.0,
        "fuzz_steps": 2000,
        "fuzz_modes": ("xfwm4", "ime", "exwm"),
        "fuzz_timeout": "900",
        "ewm_soak_secs": 300,
        "ewm_sample_sec": 15.0,
        "ewm_focus_fuzz": True,
        "check_soak_growth": True,
        "wayland_session": False,
    },
    "nightly": {
        "full_suites": True,
        "require_test_env": True,
        "fuzz_mode": "all",
        "fuzz_secs": 1200,
        "fuzz_replay_short": 5,
        "journeys_fps": 30,
        "soak_min": 60.0,
        "exwm_soak_min": 45.0,
        "soak_sample_sec": 30.0,
        "fuzz_steps": 2000,
        "fuzz_modes": ("xfwm4", "ime", "exwm"),
        "fuzz_timeout": "900",
        "ewm_soak_secs": 600,
        "ewm_sample_sec": 15.0,
        "ewm_focus_fuzz": True,
        "check_soak_growth": True,
        "wayland_session": False,
    },
    "release": {
        "full_suites": True,
        "require_test_env": True,
        "fuzz_mode": "proto",
        "fuzz_secs": 600,
        "fuzz_replay_short": 5,
        "journeys_fps": 30,
        "soak_min": 60.0,
        "exwm_soak_min": 45.0,
        "soak_sample_sec": 30.0,
        "fuzz_steps": 2000,
        "fuzz_modes": ("xfwm4", "ime", "exwm"),
        "fuzz_timeout": "900",
        "ewm_soak_secs": 600,
        "ewm_sample_sec": 15.0,
        "ewm_focus_fuzz": True,
        "check_soak_growth": True,
        "wayland_session": True,
    },
}
PROFILE_CONFIGS["full"] = PROFILE_CONFIGS["release"]

# Wall-time targets (seconds) per gate profile (tracked in summary.json wall_times).
PROFILE_WALL_BUDGET_S: dict[str, int] = {
    "smoke": 600,
    "fast": 2700,     # <= 45 min
    "nightly": 7200,  # <= 2 h
    "release": 7200,  # <= 2 h
    "full": 7200,     # <= 2 h
}


def summarize_wall_times(phases_out: dict[str, dict], total_s: float, profile: str) -> dict:
    """Return per-phase wall-time breakdown and budget status."""
    budget_s = PROFILE_WALL_BUDGET_S.get(profile, 7200)
    per_phase = {
        name: round(float(pdata.get("duration_s", 0.0)), 2)
        for name, pdata in phases_out.items()
    }
    return {
        "total_s": round(float(total_s), 2),
        "budget_s": budget_s,
        "within_budget": float(total_s) <= float(budget_s),
        "phases": per_phase,
    }


def _load_impact_plan(base_ref: str) -> dict | None:
    """Compute test-impact plan via tests/test_impact.py for --changed-base."""
    ti_py = SCRIPT_DIR / "test_impact.py"
    if not base_ref or not ti_py.is_file():
        return None
    spec = importlib.util.spec_from_file_location("ecef_test_impact_mod", str(ti_py))
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    files = mod.changed_files_since(base_ref, PROJ_DIR)
    return mod.compute_impact_plan(files)

WAYLAND_SESSION_SUITES: tuple[str, ...] = (
    "video-pixels",
    "hwdec-mse",
    "screen-share-source",
    "cuj5",
    "ime",
)

# Explicit allowlist of permitted skips (suite or check name -> written reason).
# Any SKIP in a required suite/check not listed here is counted as a FAIL.
SKIP_ALLOWLIST: dict[str, str] = {
    "cryptpad-rootless-config": (
        "CryptPad container requires custom config.js/infra.js "
        "(CPAD_MAIN_DOMAIN, CPAD_SANDBOX_DOMAIN, httpAddress) and ~30s npm build"
    ),
    "drm-widevine": (
        "Optional Widevine L3 EME suite; skipped when user-installed "
        "libwidevinecdm.so is absent (CDM is never bundled)"
    ),
    "video-pixels-av1-1080p": (
        "Optional AV1 clip/codec; skipped when libsvtav1 or VA-API AV1 decode is absent"
    ),
    "video-pixels-hevc-1080p": (
        "Optional HEVC clip/codec; skipped when libx265 or VA-API HEVC decode is absent"
    ),
    "meet_live": (
        "Live-network Google Meet CUJ skipped when unauthenticated Meet login wall is presented"
    ),
    "ecef-native-test-url-retrieve-fallback": (
        "TSan CTest pass only: libtsan is preloaded into the uninstrumented Emacs to check "
        "ecef-module.so, and Emacs itself segfaults inside the TSan runtime during url-retrieve's "
        "asynchronous connect (reproduced with a bare url-retrieve; no ecef code involved); the "
        "test runs in the regular and ASan CTest passes"
    ),
    "ihd-contract": (
        "Intel iHD_drv_video.so absent locally and tests/env/cache/ihd-26.1.6/ not fetched"
    ),
    "KeyboardInputTest.LinuxWaylandModifierState": (
        "Upstream ceftests Wayland-only test skipped under X11 (keyboard_input_unittest_linux.cc:202)"
    ),
    "OwnedWidgetShutdownTest.JSDialog": (
        "Upstream ceftests Chrome-style-only test skipped under Alloy runtime (owned_widget_shutdown_unittest.cc:412)"
    ),
    "OwnedWidgetShutdownTest.SavePassword": (
        "Upstream ceftests Chrome-style-only test skipped under Alloy runtime (owned_widget_shutdown_unittest.cc:429)"
    ),
    "OwnedWidgetShutdownTest.SyntheticOwnedWindow": (
        "Upstream ceftests Views Chrome-style-only test skipped under Alloy runtime (owned_widget_shutdown_unittest.cc:452)"
    ),
    "host-tests:28.": (
        "Legacy QT_SCALE_FACTOR check N/A on CEF (X11 HiDPI uses Xft.dpi/XSETTINGS, covered in test #29)"
    ),
    "video-pixels-matrix:[sw]": (
        "Optional HEVC software clip skipped when libx265 or HEVC decoder is absent"
    ),
    "ewm-fcitx5-mid-preedit-cxb": (
        "Upstream EWM update_text_input_focus activates GtkIMContextWayland on PGTK frames during keyboard capture (pwayl gated; see docs/compatibility.md)"
    ),
}

# Extended platform/safety suites already covered by journeys (recorded CUJs)
# or soak (full soaks/focus-fuzz) when those phases are part of the run.
JOURNEYS_COVERED_SUITES: tuple[str, ...] = (
    "ime",
    "qa",
    "yt-nav",
    "cuj",
    "cuj@hidpi",
    "cuj@exwm",
    "cuj@ewm-pgtk",
    "cuj@ewm-pwayl",
)
SOAK_COVERED_SUITES: tuple[str, ...] = (
    "ewm-soak",
    "ewm-soak-pwayl",
    "focus-fuzz@exwm",
    "focus-fuzz@ime",
)
WM_MATRIX_MUTTER_SUITES: tuple[str, ...] = (
    "mouse",
    "keys",
    "embed",
    "escape-modal",
    "click-blur",
    "hints",
    "dialogs",
    "popups",
)
WM_MATRIX_REDUNDANT_EXWM: tuple[str, ...] = (
    "keys@exwm",
    "escape-modal@exwm",
    "hints@exwm",
    "dialogs@exwm",
    "popups@exwm",
)


def profile_config(profile: str) -> dict:
    """Return normalized configuration dict for a gate profile."""
    if profile not in PROFILE_CONFIGS:
        raise ValueError(f"unknown release-gate profile: {profile!r}")
    return PROFILE_CONFIGS[profile]


def _load_extended_suites() -> list[str]:
    run_suite_py = SCRIPT_DIR / "run-suite.py"
    if not run_suite_py.is_file():
        return []
    spec = importlib.util.spec_from_file_location("ecef_run_suite_mod", str(run_suite_py))
    if spec is None or spec.loader is None:
        return []
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return list(getattr(mod, "TIER2", ()))


def select_extended_suites(all_extended: list[str], phases_req: set[str]) -> tuple[list[str], list[str]]:
    """Return (selected, excluded) extended suites deduplicated against active journeys/soak phases."""
    excluded_set: set[str] = set()
    if "journeys" in phases_req:
        excluded_set.update(JOURNEYS_COVERED_SUITES)
    if "soak" in phases_req:
        excluded_set.update(SOAK_COVERED_SUITES)
    selected = [s for s in all_extended if s not in excluded_set]
    excluded = [s for s in all_extended if s in excluded_set]
    return selected, excluded


def select_wm_matrix_suites(include_exwm_dups: bool = False) -> list[str]:
    """Return WM-matrix suites (mutter-like; @exwm suites already run in extended-suites)."""
    suites = [f"{s}@mutter-like" for s in WM_MATRIX_MUTTER_SUITES]
    if include_exwm_dups:
        suites.extend(WM_MATRIX_REDUNDANT_EXWM)
    return suites


# ---------------------------------------------------------------------------
# Self-contained stats, SSIM, and tree metadata helpers
# ---------------------------------------------------------------------------

def mann_whitney_u(a: list[float], b: list[float]) -> tuple[float, float]:
    """Two-sided Mann-Whitney U test (normal approximation with tie correction)."""
    n1, n2 = len(a), len(b)
    if n1 == 0 or n2 == 0:
        return 0.0, 1.0
    combined = [(v, 0) for v in a] + [(v, 1) for v in b]
    combined.sort(key=lambda x: x[0])
    ranks = [0.0] * (n1 + n2)
    tie_sum = 0.0
    i = 0
    while i < len(combined):
        j = i
        while j + 1 < len(combined) and combined[j + 1][0] == combined[i][0]:
            j += 1
        avg_rank = (i + j) / 2.0 + 1.0
        for k in range(i, j + 1):
            ranks[k] = avg_rank
        t = j - i + 1
        if t > 1:
            tie_sum += t ** 3 - t
        i = j + 1
    r1 = sum(ranks[k] for k in range(len(combined)) if combined[k][1] == 0)
    u1 = r1 - n1 * (n1 + 1) / 2.0
    u2 = n1 * n2 - u1
    u = min(u1, u2)
    mu = n1 * n2 / 2.0
    n = n1 + n2
    var = (n1 * n2 / 12.0) * ((n + 1) - (tie_sum / (n * (n - 1)) if n > 1 else 0.0))
    if var <= 0.0:
        return u, 1.0
    z = (abs(u - mu) - 0.5) / math.sqrt(var)
    p = math.erfc(max(0.0, z) / math.sqrt(2.0))
    return u, max(0.0, min(1.0, p))


def compute_ssim(img_a: np.ndarray, img_b: np.ndarray) -> float:
    """Compute global luminance SSIM between two RGB numpy arrays."""
    a = img_a.astype(np.float64)
    b = img_b.astype(np.float64)
    if a.shape != b.shape:
        h = min(a.shape[0], b.shape[0])
        w = min(a.shape[1], b.shape[1])
        a = a[:h, :w]
        b = b[:h, :w]
    if a.ndim == 3:
        a = 0.299 * a[:, :, 0] + 0.587 * a[:, :, 1] + 0.114 * a[:, :, 2]
        b = 0.299 * b[:, :, 0] + 0.587 * b[:, :, 1] + 0.114 * b[:, :, 2]
    mu_a = float(a.mean())
    mu_b = float(b.mean())
    var_a = float(((a - mu_a) ** 2).mean())
    var_b = float(((b - mu_b) ** 2).mean())
    cov = float(((a - mu_a) * (b - mu_b)).mean())
    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    num = (2.0 * mu_a * mu_b + c1) * (2.0 * cov + c2)
    den = (mu_a ** 2 + mu_b ** 2 + c1) * (var_a + var_b + c2)
    return float(num / den) if den > 0 else 1.0


def collect_tree_metadata(proj_dir: Path) -> dict:
    """Collect version (`ecef-version') from lisp/ecef.el and git commit metadata if available."""
    version = "0.0.0"
    ecef_el = proj_dir / "lisp" / "ecef.el"
    if ecef_el.is_file():
        # Not the `Version:' header: it changes only in the native-bundle pin commit.
        m = re.search(r'^\(defconst ecef-version "([^"]+)"', ecef_el.read_text(errors="replace"), re.M)
        if m:
            version = m.group(1)
    git_rev = None
    git_dirty = None
    if shutil.which("git"):
        r = subprocess.run(
            ["git", "-C", str(proj_dir), "rev-parse", "--short", "HEAD"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        if r.returncode == 0:
            git_rev = r.stdout.strip()
        r2 = subprocess.run(
            ["git", "-C", str(proj_dir), "status", "--porcelain"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        if r2.returncode == 0:
            git_dirty = bool(r2.stdout.strip())
    return {"version": version, "git_rev": git_rev, "git_dirty": git_dirty}


# ---------------------------------------------------------------------------
# Artifacts directory management
# ---------------------------------------------------------------------------

def default_artifacts_dir() -> Path:
    """Default bulky-artifacts root: $XDG_CACHE_HOME/ecef/release-gate."""
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    base = Path(xdg) if xdg else (Path.home() / ".cache")
    return base / "ecef" / "release-gate"


def resolve_artifacts_root(arg: str | None) -> Path:
    raw = (arg or "").strip()
    if raw:
        return Path(raw).expanduser().resolve()
    return default_artifacts_dir().expanduser().resolve()


def find_prev_artifact(subpath: str, prev_ver: str | None,
                       artifacts_root: Path | None,
                       prev_rel_dir: Path | None,
                       prev_summary: dict | None = None) -> Path | None:
    candidates: list[Path] = []
    if artifacts_root is not None and prev_ver:
        candidates.append(artifacts_root / prev_ver / subpath)
    if isinstance(prev_summary, dict) and prev_summary.get("artifacts_dir"):
        alt = Path(prev_summary["artifacts_dir"]) / subpath
        if alt not in candidates:
            candidates.append(alt)
    if prev_rel_dir is not None:
        legacy = prev_rel_dir / subpath
        if legacy not in candidates:
            candidates.append(legacy)
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def list_release_git_tags(git_dir: Path | None = None) -> list[str]:
    """Return release git tags (vX.Y.Z...) from git_dir (or GIT_DIR)."""
    gdir = git_dir or GIT_DIR
    if not gdir.is_dir():
        return []
    env = os.environ.copy()
    if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
        env.pop("LD_PRELOAD", None)
    try:
        res = subprocess.run(
            ["git", "-C", str(gdir), "tag", "-l", "v[0-9]*"],
            env=env, capture_output=True, text=True, check=False, timeout=10,
        )
    except OSError:
        return []
    if res.returncode != 0:
        return []
    return sorted({line.strip() for line in res.stdout.splitlines() if line.strip()})


def _matches_tag_prefix(name: str, tag: str) -> bool:
    if name == tag:
        return True
    if name.startswith(tag):
        nxt = name[len(tag):len(tag) + 1]
        return not nxt.isdigit()
    return False


def prune_artifacts(
    artifacts_root: Path,
    keep_names: set[str] | None = None,
    protected_prefixes: list[str] | set[str] | None = None,
    git_dir: Path | None = None,
) -> list[str]:
    """Prune stale gate artifact dirs while preserving baselines and git-tagged releases.

    Never deletes:
      - any dir listed in keep_names (current run, --prev, resolved baseline dir)
      - any dir whose name starts with a release git tag of this repo (e.g. v1.2.0,
        v1.2.0-c961fd6-soak)
    """
    if not artifacts_root.is_dir():
        return []
    keep = set(keep_names or ())
    tags = sorted(protected_prefixes) if protected_prefixes is not None else list_release_git_tags(git_dir)
    kept: list[str] = []
    pruned: list[str] = []
    for entry in sorted(artifacts_root.iterdir()):
        if entry.is_symlink() or not entry.is_dir():
            continue
        if entry.name in keep:
            kept.append(f"{entry.name} (explicit)")
            continue
        matched_tag = next((t for t in tags if _matches_tag_prefix(entry.name, t)), None)
        if matched_tag is not None:
            kept.append(f"{entry.name} (tag:{matched_tag})")
            continue
        try:
            shutil.rmtree(entry)
            pruned.append(entry.name)
        except OSError as exc:
            print(f"[release-gate] Warning: failed to prune {entry}: {exc}",
                  file=sys.stderr, flush=True)
    if kept:
        print(f"[release-gate] Kept {len(kept)} artifact dir(s) in {artifacts_root}: "
              f"{', '.join(kept)}", flush=True)
    if pruned:
        print(f"[release-gate] Pruned {len(pruned)} artifact dir(s) from {artifacts_root}: "
              f"{', '.join(pruned)}", flush=True)
    return pruned


# ---------------------------------------------------------------------------
# Display & process helpers (never touch :0 or :20, never use pkill -f)
# ---------------------------------------------------------------------------

def display_active(disp: str) -> bool:
    env = os.environ.copy()
    env["DISPLAY"] = disp
    r = subprocess.run(["xdpyinfo"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


def probe_free_displays(count: int) -> list[str]:
    cur = os.environ.get("DISPLAY", "")
    found: list[str] = []
    for n in range(ALLOWED_DISPLAY_MIN, ALLOWED_DISPLAY_MAX + 1):
        if len(found) >= count:
            break
        disp = f":{n}"
        if disp in (":0", ":20", cur):
            continue
        if os.path.exists(f"/tmp/.X{n}-lock") or os.path.exists(f"/tmp/.X11-unix/X{n}"):
            continue
        if not display_active(disp):
            found.append(disp)
    return found


def native_tarball_for(dist_tarball: str) -> tuple[str, str]:
    """Return (native bundle path, note) for the bundle `make dist` wrote beside DIST_TARBALL.

    The path is "" when there is none, or when its bundle_version does not
    match the tree's `ecef-version' (e.g. an RC-labelled `make rc' build):
    the Lisp would rightly refuse such a bundle.  NOTE says why."""
    base = os.path.basename(dist_tarball or "")
    if not base.startswith("ecef-") or not base.endswith(".tar.gz"):
        return "", ""
    cand = os.path.join(os.path.dirname(dist_tarball), "ecef-native-" + base[len("ecef-"):])
    if not os.path.isfile(cand):
        return "", f"no native bundle beside {base} ({os.path.basename(cand)} missing)"
    import tarfile
    bundle_ver = ""
    with tarfile.open(cand, "r:gz") as tf:
        for m in tf:
            if m.name == "build/BUILD-MANIFEST":
                for line in tf.extractfile(m).read().decode(errors="replace").splitlines():
                    if line.startswith("bundle_version: "):
                        bundle_ver = line.split()[1].lstrip("v").split("+")[0]
                break
    lisp_ver = collect_tree_metadata(PROJ_DIR)["version"]
    if bundle_ver != lisp_ver:
        return "", (f"native bundle version {bundle_ver or '?'} != ecef-version {lisp_ver}; "
                    "the full native E2E runs on the release-labelled bundle "
                    "(docs/agents/release-process.md section 2a)")
    return cand, ""


def _pick_exclusive_display(displays: list[str], reserved: set[str] | None = None) -> str:
    """Pick an exclusive X display for focus-sensitive single-display suites.

    WHY: ceftests and other focus-sensitive single-display suites fail when
    sharing an X server with concurrent windows. Prefer an unused display from
    the tail of `displays` (separate from primary worker displays), then probe
    for another free allowed display before falling back to `displays[-1]`.
    """
    skip = set(reserved or ())
    for d in reversed(displays):
        if d in skip:
            continue
        n = d.lstrip(":")
        if not (os.path.exists(f"/tmp/.X{n}-lock") or os.path.exists(f"/tmp/.X11-unix/X{n}")):
            return d
    for d in probe_free_displays(ALLOWED_DISPLAY_MAX - ALLOWED_DISPLAY_MIN + 1):
        if d not in skip:
            return d
    for d in reversed(displays):
        if d not in skip:
            return d
    return displays[-1] if displays else ":190"


class DisplayManager:
    """Tracks only the GPU X servers spawned by this script and cleans them up safely."""

    def __init__(self, displays: list[str]) -> None:
        self.displays = [validate_display(d) for d in displays]
        self._procs: dict[str, GpuX] = {}

    def pick_display(self) -> str:
        for d in self.displays:
            if d not in self._procs and not display_active(d) and not os.path.exists(f"/tmp/.X{d[1:]}-lock"):
                return d
        return self.displays[0]

    def start_x(self, disp: str, geom: str = "1280x1024x24") -> None:
        disp = validate_display(disp)
        if disp in self._procs:
            self.stop_x(disp)
        if display_active(disp):
            return
        last_err: Exception | None = None
        for _attempt in range(2):
            try:
                self._procs[disp] = start_x(disp, geom)
                return
            except RuntimeError as exc:
                last_err = exc
                time.sleep(1.0)
        assert last_err is not None
        raise last_err

    def stop_x(self, disp: str) -> None:
        proc = self._procs.pop(disp, None)
        if proc is None:
            return
        proc.stop()
        for _ in range(20):
            if not display_active(disp):
                break
            time.sleep(0.05)

    def stop_all(self) -> None:
        for disp in list(self._procs.keys()):
            self.stop_x(disp)


def stop_ffmpeg(proc: subprocess.Popen | None) -> None:
    if proc is None or proc.poll() is not None:
        return
    try:
        proc.send_signal(signal.SIGINT)
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=3)


def run_cmd_logged(cmd: list[str], log_path: Path, env: dict[str, str] | None = None,
                   cwd: Path | None = None, timeout: int | None = None,
                   append: bool = False, header: str = "") -> tuple[int, float]:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    t0 = time.monotonic()
    mode = "ab" if append else "wb"
    with open(log_path, mode) as lf:
        if header:
            lf.write(f"\n=== {header} ===\n".encode())
            lf.flush()
        try:
            r = subprocess.run(cmd, env=env, cwd=str(cwd or PROJ_DIR),
                               stdout=lf, stderr=subprocess.STDOUT, timeout=timeout)
            rc = r.returncode
        except subprocess.TimeoutExpired:
            lf.write(f"\n[release-gate] TIMEOUT after {timeout}s\n".encode())
            rc = 124
    return rc, round(time.monotonic() - t0, 2)


def harvest_artifacts(src_dir: Path, dst_dir: Path, rel_root: Path) -> dict[str, list[str]]:
    pngs: list[str] = []
    backtraces: list[str] = []
    if not src_dir.is_dir():
        return {"pngs": pngs, "backtraces": backtraces}
    for p in sorted(src_dir.rglob("*")):
        if not p.is_file():
            continue
        name = p.name
        if name.endswith(".png"):
            dst = dst_dir / "pngs" / name
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(p, dst)
            pngs.append(str(dst.relative_to(rel_root)))
        elif (
            ("backtrace" in name and name.endswith(".txt"))
            or ("-hang-" in name and name.endswith(".txt"))
            or ("-minidump-" in name and name.endswith(".txt"))
            or name.endswith(".dmp")
        ):
            dst = dst_dir / "backtraces" / name
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(p, dst)
            backtraces.append(str(dst.relative_to(rel_root)))
    return {"pngs": pngs, "backtraces": backtraces}


_FAILED_LOG_SKIP_DIRS = {
    "mesa_shader_cache",
    "GPUCache",
    "ShaderCache",
    "Code Cache",
    "DawnGraphiteCache",
    "DawnWebGPUCache",
    "GrShaderCache",
    "Service Worker",
    "IndexedDB",
    "Cache_Data",
    "Cache",
}
_FAILED_LOG_MAX_FILE_BYTES = 16 * 1024 * 1024


def preserve_failed_suite_logs(
    src_dir: Path, recs: list[dict], dst_dir: Path, rel_root: Path,
) -> list[str]:
    """Copy diagnostic logs/artifacts of FAILED suites out of scratch before cleanup.

    Preserves each failed suite's subdirectory under `dst_dir/<suite>/` while
    skipping symlinks, special files, huge Chromium cache directories, and
    files larger than 16 MiB so post-mortem evidence survives scratch deletion.
    """
    preserved: list[str] = []
    if not src_dir.is_dir():
        return preserved
    seen: set[str] = set()
    for rec in recs:
        if rec.get("status") != "FAIL" and not rec.get("fails"):
            continue
        suite = str(rec.get("suite") or "").strip()
        if not suite or suite in seen or "/" in suite or ".." in suite:
            continue
        seen.add(suite)
        suite_src = src_dir / suite
        if not suite_src.is_dir():
            continue
        suite_dst = dst_dir / suite
        copied_any = False
        for root, dirs, files in os.walk(suite_src, followlinks=False):
            dirs[:] = [d for d in sorted(dirs) if d not in _FAILED_LOG_SKIP_DIRS]
            root_p = Path(root)
            rel_sub = root_p.relative_to(suite_src)
            for fname in sorted(files):
                fp = root_p / fname
                try:
                    if fp.is_symlink() or not fp.is_file():
                        continue
                    if fp.stat().st_size > _FAILED_LOG_MAX_FILE_BYTES:
                        continue
                except OSError:
                    continue
                target = suite_dst / rel_sub / fname
                try:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(fp, target)
                    copied_any = True
                except OSError:
                    continue
        if copied_any:
            preserved.append(str(suite_dst.relative_to(rel_root)))
    return preserved


def parse_result_counts(out_dir: Path, result_name: str) -> tuple[int, int, list[str], list[str]]:
    # qa-run.sh stores per-part results under out_dir/results/*.result (while
    # leaving only the final part in qa.result); prefer results/*.result when present.
    parts = sorted((out_dir / "results").glob("*.result")) if (out_dir / "results").is_dir() else []
    if parts:
        lines: list[str] = []
        for p in parts:
            lines.extend(p.read_text(errors="replace").splitlines())
    else:
        res_file = out_dir / f"{result_name}.result"
        if not res_file.exists():
            return 0, 0, [], []
        lines = res_file.read_text(errors="replace").splitlines()
    passes = sum(1 for l in lines if l.startswith("PASS "))
    fails = [l for l in lines if l.startswith("FAIL ")]
    skips = [l for l in lines if l.startswith("SKIP ")]
    return passes, len(fails), fails, skips


# ---------------------------------------------------------------------------
# Loud Skips policy & audit helpers
# ---------------------------------------------------------------------------

def lookup_skip_allowlist(check: str, suite: str = "") -> str | None:
    """Return written allowlist reason if (suite, check) is permitted to skip, else None."""
    check = (check or "").strip()
    suite = (suite or "").strip()
    suite_base = suite.split("@", 1)[0] if suite else ""
    candidates: list[str] = []
    if check:
        candidates.append(check)
    if suite and check:
        candidates.append(f"{suite}:{check}")
    if suite_base and check and suite_base != suite:
        candidates.append(f"{suite_base}:{check}")
    if suite and (not check or check in (suite, suite_base)):
        candidates.append(suite)
    if suite_base and (not check or check in (suite, suite_base)):
        candidates.append(suite_base)
    for key in candidates:
        if key in SKIP_ALLOWLIST:
            return SKIP_ALLOWLIST[key]
    return None


def _parse_skip_line(line: str, default_suite: str = "") -> tuple[str, str, str] | None:
    """Parse a SKIP line from .result or runner log into (suite, check, reason)."""
    s = line.strip()
    if s.startswith("[SKIP] "):
        rest = s[7:].strip()
        parts = rest.split()
        # Format from cuj/runner.py: "[SKIP] ecef/xfwm4/scale1 meet_live (0.5s) SKIP ..."
        if len(parts) >= 2 and "/" in parts[0]:
            check = parts[1]
            reason = " ".join(parts[2:]).strip()
            return (default_suite or "cuj"), check, reason
        return (default_suite or "cuj"), (parts[0] if parts else "cuj"), rest
    if s.startswith("SKIP:"):
        reason = s[5:].strip()
        suite_name = default_suite or "unknown"
        return suite_name, suite_name, reason
    if s.startswith("SKIP "):
        rest = s[5:].strip()
        parts = rest.split(None, 1)
        check = parts[0] if parts else (default_suite or "unknown")
        reason = parts[1].strip() if len(parts) > 1 else ""
        suite_name = default_suite or check
        return suite_name, check, reason
    return None


def _collect_skips_from_dir(out_dir: Path, phase: str, default_suite: str = "") -> list[dict]:
    """Collect check-level SKIP entries from all .result files (and ceftests.xml) under out_dir."""
    raw: list[dict] = []
    if not out_dir or not out_dir.is_dir():
        return raw
    for res_file in sorted(out_dir.rglob("*.result")):
        try:
            rel_parts = res_file.relative_to(out_dir).parts
        except ValueError:
            rel_parts = ()
        if len(rel_parts) >= 2 and rel_parts[0] != "results":
            suite_hint = rel_parts[0]
        else:
            suite_hint = default_suite or res_file.stem
        for line in res_file.read_text(errors="replace").splitlines():
            parsed = _parse_skip_line(line, suite_hint)
            if parsed:
                suite, check, reason = parsed
                raw.append({"phase": phase, "suite": suite, "check": check, "reason": reason})

    cef_xml = out_dir / "ceftests.xml"
    if cef_xml.is_file():
        import xml.etree.ElementTree as ET
        try:
            root = ET.parse(cef_xml).getroot()
            for tc in root.iter("testcase"):
                sk = tc.find("skipped")
                if sk is not None:
                    cname = tc.attrib.get("classname", "")
                    tname = tc.attrib.get("name", "")
                    check = f"{cname}.{tname}".strip(".") or "ceftests-skipped"
                    msg = (sk.attrib.get("message") or sk.text or "gtest skipped").strip()
                    raw.append({"phase": phase, "suite": "ceftests", "check": check, "reason": msg})
        except ET.ParseError:
            pass
    return raw


_ERT_SKIP_RE = re.compile(r"^\s+skipped\s+\d+/\d+\s+(\S+)")


def _collect_ert_skips_from_log(log_path: Path, phase: str, suite: str) -> list[dict]:
    """Return ERT tests reported as skipped in a CTest log, so they face SKIP_ALLOWLIST."""
    out: list[dict] = []
    try:
        lines = log_path.read_text(errors="replace").splitlines()
    except OSError:
        return out
    for line in lines:
        m = _ERT_SKIP_RE.match(line)
        if m:
            out.append({"phase": phase, "suite": suite, "check": m.group(1),
                        "reason": "ERT skip-unless"})
    return out


def _collect_skips_from_flake_recs(recs: list[dict], phase: str) -> list[dict]:
    raw: list[dict] = []
    for rec in recs:
        suite = str(rec.get("suite") or "unknown")
        base_suite = suite.split("@", 1)[0]
        skip_lines = rec.get("skip_lines") or []
        parsed_any = False
        for sl in skip_lines:
            parsed = _parse_skip_line(str(sl), suite)
            if parsed:
                s_name, chk, rsn = parsed
                raw.append({"phase": phase, "suite": s_name, "check": chk, "reason": rsn})
                parsed_any = True
        if rec.get("status") == "SKIP" and not parsed_any:
            raw.append({
                "phase": phase,
                "suite": suite,
                "check": base_suite,
                "reason": str(rec.get("skip_reason") or "skipped"),
            })
    return raw


def classify_skips(raw_skips: list[dict]) -> list[dict]:
    """Deduplicate and classify raw skip records against SKIP_ALLOWLIST."""
    dedup: dict[tuple[str, str, str], dict] = {}
    for item in raw_skips:
        phase = str(item.get("phase") or "unknown")
        suite = str(item.get("suite") or "unknown")
        check = str(item.get("check") or suite)
        reason = str(item.get("reason") or "").strip()
        key = (phase, suite, check)
        if key not in dedup or (reason and not dedup[key]["reason"]):
            dedup[key] = {"phase": phase, "suite": suite, "check": check, "reason": reason}

    classified: list[dict] = []
    for (_phase, _suite, _check), entry in dedup.items():
        allow_reason = lookup_skip_allowlist(entry["check"], entry["suite"])
        classified.append({
            "phase": entry["phase"],
            "suite": entry["suite"],
            "check": entry["check"],
            "reason": entry["reason"],
            "allowlisted": allow_reason is not None,
            "allowlist_reason": allow_reason or "",
            "status": "ALLOWLISTED" if allow_reason is not None else "FAIL",
        })
    return classified


def summarize_skips(phases_out: dict[str, dict]) -> dict:
    """Aggregate classified skips across all phases and enforce SKIP_ALLOWLIST."""
    raw_all: list[dict] = []
    for pdata in phases_out.values():
        if isinstance(pdata, dict):
            raw_all.extend(pdata.get("skips") or [])
    entries = classify_skips(raw_all)
    allow_cnt = sum(1 for e in entries if e["allowlisted"])
    unallow_cnt = sum(1 for e in entries if not e["allowlisted"])
    return {
        "total_skips": len(entries),
        "allowlisted_count": allow_cnt,
        "unallowlisted_count": unallow_cnt,
        "passed": unallow_cnt == 0,
        "entries": entries,
    }


def format_skip_summary_lines(skip_policy: dict) -> list[str]:
    """Format console summary lines always listing skip count, entries, and reasons."""
    lines = [
        f"Skips: {skip_policy['total_skips']} total "
        f"({skip_policy['allowlisted_count']} allowlisted, "
        f"{skip_policy['unallowlisted_count']} unallowlisted)"
    ]
    for e in skip_policy.get("entries", []):
        tag = "ALLOWLISTED" if e["allowlisted"] else "UNALLOWLISTED -> FAIL"
        why = e["allowlist_reason"] if e["allowlisted"] else (e["reason"] or "no reason given")
        extra = f" (detail: {e['reason']})" if (e["allowlisted"] and e["reason"]) else ""
        lines.append(f"  [SKIP {tag}] {e['phase']}/{e['suite']}/{e['check']}: {why}{extra}")
    return lines


# ---------------------------------------------------------------------------
# Flake tracker
# ---------------------------------------------------------------------------

class FlakeTracker:
    def __init__(self, max_flaky: int = MAX_FLAKY_ALLOWED) -> None:
        self.max_flaky = max_flaky
        self.flaky_items: list[dict] = []

    def record(self, phase: str, name: str, attempts: int, live_net: bool, details: str = "") -> None:
        self.flaky_items.append({
            "phase": phase,
            "name": name,
            "attempts": attempts,
            "live_net": live_net,
            "details": details,
        })

    @property
    def passed(self) -> bool:
        return len(self.flaky_items) <= self.max_flaky

    def to_dict(self) -> dict:
        return {
            "flaky_count": len(self.flaky_items),
            "max_flaky": self.max_flaky,
            "passed": self.passed,
            "flaky_items": self.flaky_items,
        }


# ---------------------------------------------------------------------------
# Functional & safety
# ---------------------------------------------------------------------------

def _read_flake_jsonl(path: Path) -> list[dict]:
    if not path.exists():
        return []
    recs: list[dict] = []
    for line in path.read_text(errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            recs.append(json.loads(line))
        except json.JSONDecodeError:
            pass
    return recs


def _find_san_preload(san: str) -> str:
    cc = os.environ.get("CC", "gcc")
    if "address" in san:
        candidates = ("libasan.so", "libclang_rt.asan-x86_64.so")
    elif "thread" in san:
        candidates = ("libtsan.so", "libclang_rt.tsan-x86_64.so")
    else:
        return ""
    for lib in candidates:
        r = subprocess.run([cc, f"-print-file-name={lib}"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        out = r.stdout.strip()
        if r.returncode == 0 and out and out != lib and os.path.exists(out):
            return out
    return ""


def _san_options_env(san: str, base_env: dict[str, str]) -> dict[str, str]:
    """Return ASAN_OPTIONS / UBSAN_OPTIONS / TSAN_OPTIONS defaults for SAN."""
    env: dict[str, str] = {}
    if "address" in san:
        env["ASAN_OPTIONS"] = base_env.get(
            "ASAN_OPTIONS",
            "detect_leaks=0:verify_asan_link_order=0:new_delete_type_mismatch=0:halt_on_error=1:exitcode=77",
        )
    if "undefined" in san or "thread" in san:
        env["UBSAN_OPTIONS"] = base_env.get(
            "UBSAN_OPTIONS",
            "print_stacktrace=1:halt_on_error=1",
        )
    if "thread" in san:
        supp = SCRIPT_DIR / "tsan.supp"
        default_tsan = "halt_on_error=1:exitcode=77:second_deadlock_stack=1"
        if supp.is_file():
            default_tsan += f":suppressions='{supp}'"
        env["TSAN_OPTIONS"] = base_env.get("TSAN_OPTIONS", default_tsan)
    return env


def _run_san_build_and_test(san: str, tag: str, emacs: str, scratch_dir: Path,
                            log_path: Path, base_env: dict[str, str],
                            profile: str = "full",
                            san_out: Path | None = None,
                            flake_history: Path | None = None,
                            san_suites: list[str] | None = None) -> tuple[int, float]:
    """Build split-sanitized module (SAN) + host (UBSan-only) and run CTest + E2E."""
    t0 = time.monotonic()
    bdir = scratch_dir / f"build-{tag}"
    bdir_mod = bdir / "mod-san"
    shutil.rmtree(bdir, ignore_errors=True)
    # Build host/helper with UBSan only (ASan/TSan conflict with uninstrumented
    # 1.5 GiB libcef.so allocator/clone interceptors), while building
    # ecef-module + dummy-host with the full requested SAN (ASan+UBSan or TSan).
    # libcef.so is built without -fsanitize=vptr; C++ vptr checks across the
    # CEF boundary (e.g. CefCommandLine/CefBrowser) fail falsely without -fno-sanitize=vptr.
    host_flags = "-fsanitize=undefined -fno-omit-frame-pointer -g -O1"
    host_cxx_flags = host_flags + " -fno-sanitize=vptr"
    mod_flags = f"-fsanitize={san} -fno-omit-frame-pointer -g -O1"

    try:
        cfg_cmd = [
            "cmake", "-S", str(PROJ_DIR), "-B", str(bdir), "-G", "Ninja",
            f"-DCMAKE_C_FLAGS={host_flags}",
            f"-DCMAKE_CXX_FLAGS={host_cxx_flags}",
            "-DCMAKE_EXE_LINKER_FLAGS=-fsanitize=undefined",
            "-DCMAKE_SHARED_LINKER_FLAGS=-fsanitize=undefined",
            f"-DEMACS_EXECUTABLE={emacs}",
        ]
        rc_cfg, _ = run_cmd_logged(cfg_cmd, log_path, env=base_env, header=f"cmake configure host UBSan (SAN={san})")
        if rc_cfg != 0:
            return rc_cfg, round(time.monotonic() - t0, 2)

        rc_bld, _ = run_cmd_logged(
            ["cmake", "--build", str(bdir), "-j", "4"],
            log_path, env=base_env, append=True, header=f"cmake build host UBSan (SAN={san})",
        )
        if rc_bld != 0:
            return rc_bld, round(time.monotonic() - t0, 2)

        cfg_mod_cmd = [
            "cmake", "-S", str(PROJ_DIR / "module"), "-B", str(bdir_mod), "-G", "Ninja",
            f"-DCMAKE_C_FLAGS={mod_flags}",
            f"-DCMAKE_EXE_LINKER_FLAGS=-fsanitize={san}",
            f"-DCMAKE_SHARED_LINKER_FLAGS=-fsanitize={san}",
            f"-DEMACS_EXECUTABLE={emacs}",
        ]
        rc_mcfg, _ = run_cmd_logged(cfg_mod_cmd, log_path, env=base_env, append=True, header=f"cmake configure module SAN={san}")
        if rc_mcfg != 0:
            return rc_mcfg, round(time.monotonic() - t0, 2)

        rc_mbld, _ = run_cmd_logged(
            ["cmake", "--build", str(bdir_mod), "-j", "4"],
            log_path, env=base_env, append=True, header=f"cmake build module SAN={san}",
        )
        if rc_mbld != 0:
            return rc_mbld, round(time.monotonic() - t0, 2)

        for art in ("ecef-module.so", "dummy-host"):
            src_art = bdir_mod / art
            if src_art.is_file():
                shutil.copy2(src_art, bdir / "module" / art)

        san_opts = _san_options_env(san, base_env)
        preload = _find_san_preload(san)

        ctest_env = base_env.copy()
        ctest_env.update(san_opts)
        ctest_env["ECEF_TEST_SAN"] = san
        if preload:
            existing = ctest_env.get("LD_PRELOAD", "")
            ctest_env["LD_PRELOAD"] = f"{preload}:{existing}" if existing else preload

        rc_t, _ = run_cmd_logged(
            ["ctest", "--test-dir", str(bdir), "--output-on-failure",
             "--exclude-regex", "ecef-install-test"],
            log_path, env=ctest_env, append=True, header=f"ctest SAN={san}",
        )
        if rc_t != 0:
            return rc_t, round(time.monotonic() - t0, 2)

        run_suite_py = SCRIPT_DIR / "run-suite.py"
        if not run_suite_py.is_file():
            return 2, round(time.monotonic() - t0, 2)

        e2e_env = base_env.copy()
        e2e_env.pop("LD_PRELOAD", None)
        e2e_env.update(san_opts)
        e2e_env["ECEF_TEST_SAN"] = san
        if preload:
            e2e_env["ECEF_TEST_PRELOAD"] = preload
        e2e_env["ECEF_TEST_MODULE"] = str(bdir / "module" / "ecef-module.so")
        e2e_env["ECEF_TEST_HOST"] = str(bdir / "host" / "ecef-host")
        if san_out is not None:
            e2e_env["ECEF_TEST_OUT_DIR"] = str(san_out)

        fh_args = ["--flake-history", str(flake_history)] if flake_history is not None else []
        if profile == "smoke":
            e2e_cmd = [
                "python3", str(run_suite_py), "--retries", "0",
                "--emacs", emacs, *fh_args, "lifecycle", "embed", "keys",
            ]
        elif san_suites:
            e2e_cmd = [
                "python3", str(run_suite_py), "--retries", "0",
                "--emacs", emacs, *fh_args, *san_suites,
            ]
        else:
            e2e_cmd = [
                "python3", str(run_suite_py), "--tier", "1",
                "--retries", "0", "--emacs", emacs, *fh_args,
            ]
        rc_e2e, _ = run_cmd_logged(
            e2e_cmd, log_path, env=e2e_env, append=True,
            header=f"e2e run-suite SAN={san} ({profile})",
        )
        return rc_e2e, round(time.monotonic() - t0, 2)
    finally:
        shutil.rmtree(bdir, ignore_errors=True)


def _run_deferred_ceftests(func_out: dict, args: argparse.Namespace, scratch_dir: Path,
                           displays: list[str], art_dir: Path | None = None) -> None:
    """Run ceftests serialized after parallel soak/journeys finish and merge into func_out."""
    ceftests_sh = PROJ_DIR / "scripts" / "run-ceftests.sh"
    if not ceftests_sh.is_file():
        return
    cfg = profile_config(args.profile)
    art_dir = art_dir or Path(args.releases_dir).resolve()
    logs_dir = art_dir / "logs" / "functional"
    logs_dir.mkdir(parents=True, exist_ok=True)
    log_cef = logs_dir / "ceftests.log"
    cef_out = scratch_dir / "functional-ceftests"
    cef_disp = _pick_exclusive_display(displays)
    cef_env = os.environ.copy()
    cef_env["ECEF_TEST_DISPLAYS"] = " ".join(displays)
    cef_env["ECEF_TEST_EMACS"] = args.emacs
    cef_env["EMACS"] = args.emacs
    cef_env.pop("ECEF_TEST_DISPLAY", None)
    if cfg["full_suites"]:
        cef_cmd = ["bash", str(ceftests_sh), "--display", cef_disp, "--out", str(cef_out)]
        print(f"  [functional] ceftests (serialized Alloy non-OSR on exclusive {cef_disp})...", flush=True)
    else:
        cef_cmd = ["bash", str(ceftests_sh), "--dry-run", "--display", cef_disp, "--out", str(cef_out)]
        print("  [functional] ceftests (serialized smoke --dry-run)...", flush=True)
    rc_cef, dur_cef = run_cmd_logged(cef_cmd, log_cef, env=cef_env)
    raw_skips = _collect_skips_from_dir(cef_out, "functional", default_suite="ceftests")
    classified = classify_skips(raw_skips)
    item: dict = {
        "name": "ceftests", "status": "PASS" if rc_cef == 0 else "FAIL",
        "rc": rc_cef, "attempts": 1, "live_net": False, "duration_s": dur_cef,
        "display": cef_disp,
        "log": str(log_cef.relative_to(art_dir)),
    }
    if classified:
        item["skips"] = classified
        unallow = [s for s in classified if not s["allowlisted"]]
        if unallow:
            item["status"] = "FAIL"
            item["unallowlisted_skips"] = [f"{s['suite']}/{s['check']}" for s in unallow]
        func_out.setdefault("skips", []).extend(classified)
        func_out["unallowlisted_skips"] = [s for s in func_out["skips"] if not s.get("allowlisted")]
    func_out.setdefault("items", []).append(item)
    func_out["duration_s"] = round(float(func_out.get("duration_s", 0.0)) + dur_cef, 2)
    if item["status"] != "PASS":
        func_out["verdict"] = "FAIL"


def run_functional_safety(args: argparse.Namespace, rel_dir: Path, scratch_dir: Path,
                          displays: list[str], flakes: FlakeTracker,
                          art_dir: Path | None = None,
                          reserved_displays: set[str] | None = None,
                          defer_ceftests: bool = False) -> dict:
    print("\n=== Phase: Functional & safety ===", flush=True)
    t0 = time.monotonic()
    art_dir = art_dir or rel_dir
    logs_dir = art_dir / "logs" / "functional"
    logs_dir.mkdir(parents=True, exist_ok=True)
    items: list[dict] = []
    all_backtraces: list[str] = []
    phase_raw_skips: list[dict] = []

    def _finalize_item_skips(item: dict, raw_skips: list[dict]) -> dict:
        classified = classify_skips(raw_skips)
        if classified:
            item["skips"] = classified
            phase_raw_skips.extend(classified)
            unallow = [s for s in classified if not s["allowlisted"]]
            if unallow:
                item["status"] = "FAIL"
                item["unallowlisted_skips"] = [f"{s['suite']}/{s['check']}" for s in unallow]
        return item

    base_env = os.environ.copy()
    base_env["ECEF_TEST_DISPLAYS"] = " ".join(displays)
    base_env["ECEF_TEST_EMACS"] = args.emacs
    base_env["EMACS"] = args.emacs

    # 1. make lint (0 retries)
    log_lint = logs_dir / "lint.log"
    print("  [functional] lint...", flush=True)
    rc, dur = run_cmd_logged(["make", f"EMACS={args.emacs}", "lint"], log_lint, env=base_env)
    items.append({
        "name": "lint", "status": "PASS" if rc == 0 else "FAIL",
        "rc": rc, "attempts": 1, "live_net": False, "duration_s": dur,
        "log": str(log_lint.relative_to(art_dir)),
    })

    impact_plan: dict | None = None
    changed_base = (getattr(args, "changed_base", "") or "").strip()
    if changed_base and args.profile == "fast":
        impact_plan = _load_impact_plan(changed_base)
        if impact_plan and impact_plan.get("docs_only"):
            print(f"  [functional] impact-select ({changed_base}..HEAD): docs-only change; skipping runtime suites",
                  flush=True)
            phase_skips = classify_skips(phase_raw_skips)
            verdict = "PASS" if all(it["status"] == "PASS" for it in items) else "FAIL"
            return {
                "verdict": verdict,
                "duration_s": round(time.monotonic() - t0, 2),
                "items": items,
                "impact_plan": impact_plan,
                "skips": phase_skips,
                "backtraces": all_backtraces,
            }

    # 2. CTest unit tests (module + dummy-host)
    log_ctest = logs_dir / "ctest.log"
    print("  [functional] ctest...", flush=True)
    rc, dur = run_cmd_logged(["make", "test"], log_ctest, env=base_env)
    items.append({
        "name": "ctest", "status": "PASS" if rc == 0 else "FAIL",
        "rc": rc, "attempts": 1, "live_net": False, "duration_s": dur,
        "log": str(log_ctest.relative_to(art_dir)),
    })

    # 3. Hermetic functional test suites (0 retries)
    run_suite_py = SCRIPT_DIR / "run-suite.py"
    log_hermetic = logs_dir / "hermetic.log"
    if not run_suite_py.is_file():
        msg = f"missing required test runner: {run_suite_py}\n"
        log_hermetic.write_text(msg, encoding="utf-8")
        print(f"  [functional] hermetic-suites FAIL: {msg.strip()}", flush=True)
        items.append({
            "name": "hermetic-suites", "status": "FAIL",
            "rc": 2, "attempts": 1, "live_net": False, "duration_s": 0.0,
            "error": msg.strip(), "log": str(log_hermetic.relative_to(art_dir)),
        })
    else:
        herm_out = scratch_dir / "functional-hermetic"
        herm_fh = logs_dir / "hermetic-flake.jsonl"
        herm_env = base_env.copy()
        herm_env["ECEF_TEST_OUT_DIR"] = str(herm_out)
        if args.profile == "smoke":
            smoke_suites = ["lifecycle", "embed", "keys"]
            missing = [s for s in smoke_suites if not (SCRIPT_DIR / f"{s}.el").is_file()]
            if missing:
                msg = f"missing smoke hermetic suite(s): {', '.join(missing)}\n"
                log_hermetic.write_text(msg, encoding="utf-8")
                rc, dur = 2, 0.0
            else:
                herm_cmd = ["python3", str(run_suite_py), "--retries", "0",
                            "--emacs", args.emacs, "--flake-history", str(herm_fh),
                            *smoke_suites]
                print(f"  [functional] hermetic-suites ({args.profile}: {', '.join(smoke_suites)})...", flush=True)
                rc, dur = run_cmd_logged(herm_cmd, log_hermetic, env=herm_env)
        elif impact_plan and impact_plan.get("hermetic_suites"):
            imp_herm = impact_plan["hermetic_suites"]
            herm_cmd = ["python3", str(run_suite_py), "--retries", "0",
                        "--emacs", args.emacs, "--flake-history", str(herm_fh),
                        *imp_herm]
            print(f"  [functional] hermetic-suites (fast impact: {len(imp_herm)} suites)...", flush=True)
            rc, dur = run_cmd_logged(herm_cmd, log_hermetic, env=herm_env)
        else:
            herm_cmd = ["python3", str(run_suite_py), "--tier", "1",
                        "--retries", "0", "--emacs", args.emacs,
                        "--flake-history", str(herm_fh)]
            print(f"  [functional] hermetic-suites ({args.profile})...", flush=True)
            rc, dur = run_cmd_logged(herm_cmd, log_hermetic, env=herm_env)
        art = harvest_artifacts(herm_out, art_dir / "artifacts" / "functional-hermetic", art_dir)
        all_backtraces.extend(art["backtraces"])
        herm_recs = _read_flake_jsonl(herm_fh)
        herm_failed_logs = preserve_failed_suite_logs(
            herm_out, herm_recs, art_dir / "artifacts" / "failed-suites" / "functional-hermetic", art_dir,
        )
        herm_skips = _collect_skips_from_flake_recs(herm_recs, "functional") + _collect_skips_from_dir(herm_out, "functional")
        herm_item = {
            "name": "hermetic-suites", "status": "PASS" if rc == 0 else "FAIL",
            "rc": rc, "attempts": 1, "live_net": False, "duration_s": dur,
            "suites": herm_recs,
            "log": str(log_hermetic.relative_to(art_dir)),
            "backtraces": art["backtraces"],
        }
        if herm_failed_logs:
            herm_item["failed_logs"] = herm_failed_logs
        items.append(_finalize_item_skips(herm_item, herm_skips))

    # 4. Sanitizers (0 retries): ASan+UBSan, then TSan on module + host (CTest + hermetic E2E)
    run_san = True
    san_suite_override: list[str] | None = None
    if impact_plan is not None and not impact_plan.get("full_fallback"):
        san_suite_override = list(impact_plan.get("san_suites") or [])
        run_san = bool(san_suite_override)
    for san, item_name, log_name in (("address,undefined", "san-address-undefined", "san-asan-ubsan.log"),
                                     ("thread", "san-thread", "san-tsan.log")):
        if not run_san:
            continue
        tag = "tsan" if san == "thread" else "asan"
        log_san = logs_dir / log_name
        san_out = scratch_dir / f"functional-{tag}"
        san_fh = logs_dir / f"{tag}-flake.jsonl"
        print(f"  [functional] SAN={san} (module + host build, ctest & E2E {args.profile})...", flush=True)
        rc, dur = _run_san_build_and_test(
            san, tag, args.emacs, scratch_dir, log_san, base_env,
            profile=args.profile, san_out=san_out, flake_history=san_fh,
            san_suites=san_suite_override,
        )
        art_san = harvest_artifacts(san_out, art_dir / "artifacts" / f"functional-{tag}", art_dir)
        all_backtraces.extend(art_san["backtraces"])
        san_recs = _read_flake_jsonl(san_fh)
        san_failed_logs = preserve_failed_suite_logs(
            san_out, san_recs, art_dir / "artifacts" / "failed-suites" / f"functional-{tag}", art_dir,
        )
        san_skips = (_collect_skips_from_flake_recs(san_recs, "functional")
                     + _collect_skips_from_dir(san_out, "functional")
                     + _collect_ert_skips_from_log(log_san, "functional", f"ctest-{tag}"))
        san_item = {
            "name": item_name, "status": "PASS" if rc == 0 else "FAIL",
            "rc": rc, "attempts": 1, "live_net": False, "duration_s": dur,
            "suites": san_recs,
            "log": str(log_san.relative_to(art_dir)),
            "backtraces": art_san["backtraces"],
        }
        if san_failed_logs:
            san_item["failed_logs"] = san_failed_logs
        items.append(_finalize_item_skips(san_item, san_skips))

    cfg = profile_config(args.profile)
    phases_raw = getattr(args, "phases", "functional,journeys,performance,soak")
    phases_req = {p.strip().lower() for p in phases_raw.split(",") if p.strip()}
    skip_covered_raw = getattr(args, "skip_covered_by", "") or ""
    phases_dedup = phases_req | {p.strip().lower() for p in skip_covered_raw.split(",") if p.strip()}

    impact_active = bool(impact_plan is not None and not impact_plan.get("full_fallback"))
    impact_steps = (impact_plan.get("steps") or {}) if impact_active else {}
    res_disps = set(reserved_displays or ())

    # 5. Fuzzing (0 retries) + corpus replay & short fuzz across proto/wayland-wire/ipc
    fuzz_mode = cfg["fuzz_mode"]
    fuzz_secs = int(cfg["fuzz_secs"])
    run_fuzz_sh = SCRIPT_DIR / "run-fuzz.sh"
    remote_shard_py = PROJ_DIR / "scripts" / "remote-shard.py"
    remote_hosts = (getattr(args, "remote_hosts", "") or "").strip()
    log_fuzz = logs_dir / "fuzz.log"
    if not impact_active or impact_steps.get("fuzz", False):
        if fuzz_mode == "all" and remote_hosts and remote_shard_py.is_file():
            fuzz_item_name = f"fuzz-all-{fuzz_secs}s"
            fuzz_cmd = [
                "python3", str(remote_shard_py),
                "--hosts", remote_hosts,
                "--tasks", "fuzz-proto,fuzz-wayland,fuzz-ipc",
                "--fuzz-time", str(fuzz_secs),
                "--out-dir", str(scratch_dir / "remote-fuzz"),
            ]
            print(f"  [functional] fuzz (remote-sharded proto/wayland-wire/ipc, time={fuzz_secs}s each)...", flush=True)
        elif fuzz_mode == "all" and run_fuzz_sh.is_file():
            fuzz_item_name = f"fuzz-all-{fuzz_secs}s"
            fuzz_cmd = ["bash", str(run_fuzz_sh), "--time", str(fuzz_secs)]
            print(f"  [functional] fuzz (proto/wayland-wire/ipc, time={fuzz_secs}s each)...", flush=True)
        else:
            fuzz_item_name = f"fuzz-{fuzz_secs}s"
            fuzz_cmd = ["make", f"FUZZ_TIME={fuzz_secs}", "fuzz"]
            print(f"  [functional] fuzz (FUZZ_TIME={fuzz_secs}s)...", flush=True)
        rc, dur = run_cmd_logged(fuzz_cmd, log_fuzz, env=base_env)
        items.append({
            "name": fuzz_item_name, "status": "PASS" if rc == 0 else "FAIL",
            "rc": rc, "attempts": 1, "live_net": False, "duration_s": dur,
            "log": str(log_fuzz.relative_to(art_dir)),
        })

    if run_fuzz_sh.is_file() and (not impact_active or impact_steps.get("fuzz", False)):
        short_fuzz = int(cfg["fuzz_replay_short"])
        log_freplay = logs_dir / "fuzz-replay.log"
        print(f"  [functional] fuzz-replay (proto/wayland-wire/ipc, short={short_fuzz}s)...", flush=True)
        rc_fr, dur_fr = run_cmd_logged(
            ["bash", str(run_fuzz_sh), "--replay", "--short-time", str(short_fuzz)],
            log_freplay,
            env=base_env,
        )
        items.append({
            "name": "fuzz-replay", "status": "PASS" if rc_fr == 0 else "FAIL",
            "rc": rc_fr, "attempts": 1, "live_net": False, "duration_s": dur_fr,
            "log": str(log_freplay.relative_to(art_dir)),
        })

    # 5b. Selected ceftests (mapped to our patches & windowed non-OSR Alloy paths)
    # WHY: When --parallel-phases runs soak concurrently with functional,
    # ceftests' focus-sensitive windowed keyboard tests (e.g.
    # KeyboardInputTest.ShortcutSuppressesCharacterWindowed1x) can flake under
    # parallel GPU/CPU contention.  Caller sets defer_ceftests=True to run
    # ceftests serialized after soak finishes.
    ceftests_sh = PROJ_DIR / "scripts" / "run-ceftests.sh"
    if (not defer_ceftests) and ceftests_sh.is_file() and (not impact_active or impact_steps.get("ceftests", False)):
        log_cef = logs_dir / "ceftests.log"
        cef_out = scratch_dir / "functional-ceftests"
        cef_disp = _pick_exclusive_display(displays, reserved=res_disps)
        cef_env = base_env.copy()
        cef_env.pop("ECEF_TEST_DISPLAY", None)
        if cfg["full_suites"]:
            cef_cmd = ["bash", str(ceftests_sh), "--display", cef_disp, "--out", str(cef_out)]
            print(f"  [functional] ceftests (Alloy non-OSR on exclusive {cef_disp})...", flush=True)
        else:
            cef_cmd = ["bash", str(ceftests_sh), "--dry-run", "--display", cef_disp, "--out", str(cef_out)]
            print("  [functional] ceftests (smoke --dry-run)...", flush=True)
        rc_cef, dur_cef = run_cmd_logged(cef_cmd, log_cef, env=cef_env)
        cef_skips = _collect_skips_from_dir(cef_out, "functional", default_suite="ceftests")
        items.append(_finalize_item_skips({
            "name": "ceftests", "status": "PASS" if rc_cef == 0 else "FAIL",
            "rc": rc_cef, "attempts": 1, "live_net": False, "duration_s": dur_cef,
            "display": cef_disp,
            "log": str(log_cef.relative_to(art_dir)),
        }, cef_skips))

    # 5c. Tarball boot smoke (relocatable extract -> no-op make -> make check -> GPU first paint)
    dist_smoke_py = SCRIPT_DIR / "test_dist_smoke.py"
    if dist_smoke_py.is_file() and (not impact_active or impact_steps.get("dist_smoke", False)):
        log_ds = logs_dir / "dist-smoke.log"
        ds_disp = _pick_exclusive_display(displays, reserved=res_disps)
        native_tarball, native_note = native_tarball_for(getattr(args, "dist_tarball", ""))
        if native_note:
            print(f"  [functional] NOTE: {native_note}", flush=True)
        if getattr(args, "dist_tarball", ""):
            ds_cmd = [
                "python3", str(dist_smoke_py),
                "--tarball", args.dist_tarball,
                "--display", ds_disp,
                "--emacs", args.emacs,
            ]
            if native_tarball:
                ds_cmd += ["--native-tarball", native_tarball]
            print(f"  [functional] dist-smoke (prebuilt tarball boot on {ds_disp})...", flush=True)
        elif cfg["full_suites"]:
            ds_cmd = [
                "python3", str(dist_smoke_py),
                "--make-dist",
                "--display", ds_disp,
                "--emacs", args.emacs,
            ]
            print(f"  [functional] dist-smoke (make dist + relocatable boot on {ds_disp})...", flush=True)
        else:
            ds_cmd = ["python3", str(dist_smoke_py), "--self-test"]
            print("  [functional] dist-smoke (smoke --self-test)...", flush=True)
        rc_ds, dur_ds = run_cmd_logged(ds_cmd, log_ds, env=base_env)
        items.append({
            "name": "dist-smoke", "status": "PASS" if rc_ds == 0 else "FAIL",
            "rc": rc_ds, "attempts": 1, "live_net": False, "duration_s": dur_ds,
            "display": ds_disp,
            "log": str(log_ds.relative_to(art_dir)),
        })

        # 5d. Package install E2E: package-vc / ELPA / use-package :vc in
        # private homes, then the native bundle (download prompt + offline).
        native_py = SCRIPT_DIR / "test_native_install.py"
        if native_py.is_file():
            log_ni = logs_dir / "native-install.log"
            if native_tarball:
                ni_cmd = ["python3", str(native_py), "--native-tarball", native_tarball,
                          "--display", ds_disp, "--emacs", args.emacs]
                print(f"  [functional] native-install (package + native bundle on {ds_disp})...", flush=True)
            else:
                ni_cmd = ["python3", str(native_py), "--self-test"]
                print("  [functional] native-install (--self-test only)...", flush=True)
            rc_ni, dur_ni = run_cmd_logged(ni_cmd, log_ni, env=base_env)
            # `make dist' always writes the native bundle, so a --dist-tarball
            # without one is a stale or foreign artifact: fail loudly.
            missing = bool(getattr(args, "dist_tarball", "")) and native_note.startswith("no native")
            item = {
                "name": "native-install",
                "status": "PASS" if rc_ni == 0 and not missing else "FAIL",
                "rc": rc_ni, "attempts": 1, "live_net": False, "duration_s": dur_ni,
                "display": ds_disp,
                "log": str(log_ni.relative_to(art_dir)),
            }
            if native_note:
                item["note"] = native_note
            items.append(item)

    # 5d. Pinned mock-i915 Intel iHD VA-API tiling contract test
    ihd_py = SCRIPT_DIR / "vaapi" / "ihd_contract_test.py"
    if ihd_py.is_file() and (not impact_active or impact_steps.get("ihd_contract", False)):
        log_ihd = logs_dir / "ihd-contract.log"
        print("  [functional] ihd-contract (mock-i915 MTL/ARL/ADL)...", flush=True)
        rc_ihd, dur_ihd = run_cmd_logged(["python3", str(ihd_py)], log_ihd, env=base_env)
        ihd_skips = (
            [{
                "phase": "functional",
                "suite": "ihd-contract",
                "check": "ihd-contract",
                "reason": (log_ihd.read_text(errors="replace").strip().splitlines() or ["missing iHD"])[-1],
            }]
            if rc_ihd == 77 else []
        )
        phase_raw_skips.extend(ihd_skips)
        items.append(_finalize_item_skips({
            "name": "ihd-contract",
            "status": "PASS" if rc_ihd == 0 else ("SKIP" if rc_ihd == 77 else "FAIL"),
            "rc": rc_ihd, "attempts": 1, "live_net": False, "duration_s": dur_ihd,
            "log": str(log_ihd.relative_to(art_dir)),
        }, ihd_skips))

    # 5e. VA-API VPP modifier & forced-Tile4 sw-fallback test
    vaapi_mod_py = SCRIPT_DIR / "vaapi" / "vaapi_modifier_test.py"
    if vaapi_mod_py.is_file() and (not impact_active or impact_steps.get("vaapi_modifier", False)):
        log_vm = logs_dir / "vaapi-modifier.log"
        vm_disp = _pick_exclusive_display(displays, reserved=res_disps)
        print(f"  [functional] vaapi-modifier (LINEAR/implicit + forced Tile4 fallback on {vm_disp})...", flush=True)
        rc_vm, dur_vm = run_cmd_logged(
            ["python3", str(vaapi_mod_py), "--display", vm_disp], log_vm, env=base_env
        )
        items.append({
            "name": "vaapi-modifier",
            "status": "PASS" if rc_vm == 0 else "FAIL",
            "rc": rc_vm, "attempts": 1, "live_net": False, "duration_s": dur_vm,
            "display": vm_disp,
            "log": str(log_vm.relative_to(art_dir)),
        })

    # 6. Extended platform/safety suites (stress, EXWM, EWM PGTK/pwayl, media, live-net)
    log_ext = logs_dir / "extended-suites.log"
    excluded_ext: list[str] = []
    if not run_suite_py.is_file():
        msg = f"missing required test runner: {run_suite_py}\n"
        log_ext.write_text(msg, encoding="utf-8")
        items.append({
            "name": "extended-suites", "status": "FAIL",
            "rc": 2, "attempts": 1, "live_net": False, "duration_s": 0.0,
            "error": msg.strip(), "log": str(log_ext.relative_to(art_dir)),
        })
    else:
        ext_out = scratch_dir / "functional-extended"
        ext_fh = logs_dir / "extended-flake.jsonl"
        ext_env = base_env.copy()
        ext_env["ECEF_TEST_OUT_DIR"] = str(ext_out)
        for k, variant in (
            ("ECEF_TEST_EMACS_PWAYL", "pwayl"),
            ("ECEF_TEST_EMACS_PGTK", "pgtk"),
        ):
            val = os.environ.get(k, "").strip()
            if not val:
                base = os.environ.get("ECEF_EWM_EMACS_DIR") or os.path.expanduser("~/.cache/ecef-test-emacs")
                cand = os.path.join(base, variant, "bin", "emacs")
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    val = cand
            if val:
                ext_env[k] = val
        run_ext = True
        if impact_active:
            imp_ext = list(impact_plan.get("extended_suites") or [])
            if imp_ext:
                print(f"  [functional] extended-suites (fast impact: {len(imp_ext)} suites)...", flush=True)
                ext_cmd = [
                    "python3", str(run_suite_py),
                    "--retries", "0",
                    "--emacs", args.emacs,
                    "--flake-history", str(ext_fh),
                    *imp_ext,
                ]
            else:
                run_ext = False
        elif cfg["full_suites"]:
            all_ext = _load_extended_suites()
            selected_ext, excluded_ext = select_extended_suites(all_ext, phases_dedup)
            if selected_ext and excluded_ext:
                print(
                    f"  [functional] extended-suites ({len(selected_ext)} suites; excluded {len(excluded_ext)} covered by journeys/soak)...",
                    flush=True,
                )
                ext_cmd = [
                    "python3", str(run_suite_py),
                    "--retries", "0",
                    "--emacs", args.emacs,
                    "--flake-history", str(ext_fh),
                    *selected_ext,
                ]
            else:
                print("  [functional] extended-suites (--tier 2)...", flush=True)
                ext_cmd = [
                    "python3", str(run_suite_py),
                    "--tier", "2",
                    "--retries", "0",
                    "--emacs", args.emacs,
                    "--flake-history", str(ext_fh),
                ]
        else:
            print("  [functional] extended-suites (smoke: ewm-real-pwayl, stress, ewm-real)...", flush=True)
            ext_cmd = [
                "python3", str(run_suite_py),
                "--retries", "0",
                "--emacs", args.emacs,
                "--flake-history", str(ext_fh),
                "ewm-real-pwayl", "stress", "ewm-real",
            ]
        if run_ext:
            rc, dur = run_cmd_logged(ext_cmd, log_ext, env=ext_env)
            ext_recs = _read_flake_jsonl(ext_fh)
            for rec in ext_recs:
                if rec.get("status") == "FLAKY":
                    flakes.record("functional", rec.get("suite", "unknown"), rec.get("attempts", 2),
                                  bool(rec.get("live_net")), "; ".join(rec.get("retry_fail_lines", [])[:3]))
            art_ext = harvest_artifacts(ext_out, art_dir / "artifacts" / "functional-extended", art_dir)
            all_backtraces.extend(art_ext["backtraces"])
            ext_failed_logs = preserve_failed_suite_logs(
                ext_out, ext_recs, art_dir / "artifacts" / "failed-suites" / "functional-extended", art_dir,
            )
            ext_item = {
                "name": "extended-suites",
                "status": "PASS" if rc == 0 else "FAIL",
                "rc": rc, "attempts": 1, "live_net": any(r.get("live_net") for r in ext_recs),
                "duration_s": dur, "suites": ext_recs,
                "log": str(log_ext.relative_to(art_dir)),
                "backtraces": art_ext["backtraces"],
            }
            if ext_failed_logs:
                ext_item["failed_logs"] = ext_failed_logs
            if excluded_ext:
                ext_item["excluded_suites"] = excluded_ext
            ext_skips = _collect_skips_from_flake_recs(ext_recs, "functional") + _collect_skips_from_dir(ext_out, "functional")
            items.append(_finalize_item_skips(ext_item, ext_skips))

        # 7. Real-WM focus matrix (full suites): mutter-like on WM-sensitive suites
        #    (xfwm4 click-to-focus already ran in hermetic-suites; @exwm already ran in extended-suites).
        if (impact_steps.get("wm_matrix", False) if impact_active else cfg["full_suites"]):
            log_wm = logs_dir / "wm-matrix.log"
            wm_out = scratch_dir / "functional-wm-matrix"
            wm_fh = logs_dir / "wm-matrix-flake.jsonl"
            wm_env = base_env.copy()
            wm_env["ECEF_TEST_OUT_DIR"] = str(wm_out)
            wm_suites = select_wm_matrix_suites(include_exwm_dups=False)
            print(f"  [functional] wm-matrix ({len(wm_suites)} suite@wm pairs)...", flush=True)
            wm_cmd = [
                "python3", str(run_suite_py),
                "--retries", "0",
                "--emacs", args.emacs,
                "--flake-history", str(wm_fh),
                *wm_suites,
            ]
            rc_wm, dur_wm = run_cmd_logged(wm_cmd, log_wm, env=wm_env)
            art_wm = harvest_artifacts(wm_out, art_dir / "artifacts" / "functional-wm-matrix", art_dir)
            all_backtraces.extend(art_wm["backtraces"])
            wm_recs = _read_flake_jsonl(wm_fh)
            wm_failed_logs = preserve_failed_suite_logs(
                wm_out, wm_recs, art_dir / "artifacts" / "failed-suites" / "functional-wm-matrix", art_dir,
            )
            wm_skips = _collect_skips_from_flake_recs(wm_recs, "functional") + _collect_skips_from_dir(wm_out, "functional")
            wm_item = {
                "name": "wm-matrix",
                "status": "PASS" if rc_wm == 0 else "FAIL",
                "rc": rc_wm, "attempts": 1, "live_net": False,
                "duration_s": dur_wm, "suites": wm_recs,
                "log": str(log_wm.relative_to(art_dir)),
                "backtraces": art_wm["backtraces"],
            }
            if wm_failed_logs:
                wm_item["failed_logs"] = wm_failed_logs
            items.append(_finalize_item_skips(wm_item, wm_skips))

        # 8. Real Wayland-session tier (gnome-shell/mutter/weston + Xwayland with WAYLAND_DISPLAY set)
        wl_sh = SCRIPT_DIR / "wayland-xwayland-session.sh"
        run_wl = impact_steps.get("wayland_session", False) if impact_active else bool(cfg.get("wayland_session"))
        if run_wl and wl_sh.is_file():
            log_wl = logs_dir / "wayland-session.log"
            wl_out = scratch_dir / "functional-wayland-session"
            wl_fh = logs_dir / "wayland-session-flake.jsonl"
            wl_disp = _pick_exclusive_display(displays, reserved=res_disps)
            print(f"  [functional] wayland-session (WAYLAND_DISPLAY + Xwayland {wl_disp}: {', '.join(WAYLAND_SESSION_SUITES)})...", flush=True)
            wl_cmd = [
                "bash", str(wl_sh),
                "--display", wl_disp,
                "--emacs", args.emacs,
                "--out", str(wl_out),
                "--flake-history", str(wl_fh),
                *WAYLAND_SESSION_SUITES,
            ]
            rc_wl, dur_wl = run_cmd_logged(wl_cmd, log_wl, env=base_env)
            art_wl = harvest_artifacts(wl_out, art_dir / "artifacts" / "functional-wayland-session", art_dir)
            all_backtraces.extend(art_wl["backtraces"])
            wl_recs = _read_flake_jsonl(wl_fh)
            wl_skips = _collect_skips_from_flake_recs(wl_recs, "functional") + _collect_skips_from_dir(wl_out, "functional")
            items.append(_finalize_item_skips({
                "name": "wayland-session",
                "status": "PASS" if rc_wl == 0 else "FAIL",
                "rc": rc_wl, "attempts": 1, "live_net": False,
                "duration_s": dur_wl, "suites": wl_recs,
                "log": str(log_wl.relative_to(art_dir)),
                "backtraces": art_wl["backtraces"],
            }, wl_skips))

            wl_portal = SCRIPT_DIR / "wayland_portal_e2e.py"
            if wl_portal.is_file():
                log_wp = logs_dir / "wayland-portal-e2e.log"
                print(f"  [functional] wayland-portal-e2e (real portal + PipeWire on {wl_disp})...", flush=True)
                wp_cmd = [sys.executable, str(wl_portal), "--display", wl_disp]
                rc_wp, dur_wp = run_cmd_logged(wp_cmd, log_wp, env=base_env)
                items.append({
                    "name": "wayland-portal-e2e",
                    "status": "PASS" if rc_wp == 0 else "FAIL",
                    "rc": rc_wp, "attempts": 1, "live_net": False,
                    "duration_s": dur_wp, "suites": [],
                    "log": str(log_wp.relative_to(art_dir)),
                    "backtraces": [],
                })

    phase_skips = classify_skips(phase_raw_skips)
    verdict = "PASS" if (
        all(it["status"] in ("PASS", "FLAKY", "QUAR", "SKIP") for it in items)
        and all(s["allowlisted"] for s in phase_skips)
    ) else "FAIL"
    print(f"  [functional] Verdict: {verdict} ({time.monotonic() - t0:.1f}s)", flush=True)
    return {
        "verdict": verdict,
        "duration_s": round(time.monotonic() - t0, 2),
        "items": items,
        "skips": phase_skips,
        "backtraces": all_backtraces,
    }


# ---------------------------------------------------------------------------
# User journeys (ffmpeg x11grab + SSIM visual metrics + diff clips)
# ---------------------------------------------------------------------------

def _is_blank_frame(arr: np.ndarray) -> bool:
    return float(arr.mean()) < 2.0 and float(arr.std()) < 2.0


def score_recording(mp4_path: Path, sample_fps: float = 2.0) -> dict:
    if np is None or Image is None:
        raise RuntimeError("missing python3-numpy or python3-pil (run 'make deps')")
    if not mp4_path.is_file() or mp4_path.stat().st_size < 1024:
        return {"error": "missing-or-empty-video", "frame_count": 0}

    with tempfile.TemporaryDirectory(prefix="ecef-vscore-") as td:
        td_path = Path(td)
        cmd = [
            "ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-i", str(mp4_path),
            "-vf", f"fps={sample_fps},scale=320:-2",
            str(td_path / "f_%05d.png"),
        ]
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        if r.returncode != 0:
            return {"error": f"ffmpeg-extract-failed: {r.stderr.strip()[:120]}", "frame_count": 0}
        frames = sorted(td_path.glob("f_*.png"))
        if len(frames) < 2:
            return {
                "frame_count": len(frames),
                "duration_ms": round(len(frames) * 1000.0 / sample_fps, 1),
                "fvc_ms": 0.0, "lvc_ms": 0.0, "si_ms": 0.0,
                "mean_ssim": 1.0, "min_ssim": 1.0, "final_ssim": 1.0,
                "trimmed_trailing_frames": 0,
            }

        trimmed_trailing = 0
        last_active = len(frames) - 1
        while last_active > 0:
            tail_arr = np.asarray(Image.open(frames[last_active]).convert("RGB"))
            if _is_blank_frame(tail_arr):
                last_active -= 1
            else:
                break
        if 1 <= last_active < len(frames) - 1:
            trimmed_trailing = (len(frames) - 1) - last_active
            frames = frames[:last_active + 1]

        if len(frames) > 60:
            idxs = [int(round(i * (len(frames) - 1) / 59)) for i in range(60)]
            sampled = [(idx / sample_fps * 1000.0, frames[idx]) for idx in idxs]
        else:
            sampled = [(idx / sample_fps * 1000.0, p) for idx, p in enumerate(frames)]

        arrays = [np.asarray(Image.open(p).convert("RGB")) for _, p in sampled]
        final_arr = arrays[-1]
        ssims = [compute_ssim(a, final_arr) for a in arrays]
        s0 = ssims[0]
        denom = max(1e-6, 1.0 - s0)

        progress: list[float] = []
        for s in ssims:
            if s0 >= 0.995:
                progress.append(1.0)
            else:
                progress.append(max(0.0, min(1.0, (s - s0) / denom)))

        fvc_ms = sampled[-1][0]
        for (t_ms, _), p in zip(sampled, progress):
            if p >= 0.05:
                fvc_ms = t_ms
                break

        lvc_ms = sampled[-1][0]
        for (t_ms, _), p in zip(sampled, progress):
            if p >= 0.99:
                lvc_ms = t_ms
                break

        si_ms = 0.0
        for i in range(1, len(sampled)):
            dt = sampled[i][0] - sampled[i - 1][0]
            si_ms += (1.0 - progress[i - 1]) * dt

        final_ssim = compute_ssim(arrays[-2], arrays[-1])
        return {
            "frame_count": len(frames),
            "scored_frames": len(sampled),
            "trimmed_trailing_frames": trimmed_trailing,
            "duration_ms": round(sampled[-1][0], 1),
            "fvc_ms": round(fvc_ms, 1),
            "si_ms": round(si_ms, 1),
            "lvc_ms": round(lvc_ms, 1),
            "mean_ssim": round(sum(ssims) / len(ssims), 4),
            "min_ssim": round(min(ssims), 4),
            "final_ssim": round(final_ssim, 4),
        }


def make_diff_clip(mp4_path: Path, diff_path: Path, prev_mp4: Path | None = None) -> bool:
    diff_path.parent.mkdir(parents=True, exist_ok=True)
    if prev_mp4 and prev_mp4.is_file():
        cmd = [
            "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
            "-i", str(prev_mp4), "-i", str(mp4_path),
            "-filter_complex",
            "[0:v]scale=640:-2,split[a1][a2];"
            "[1:v]scale=640:-2,split[b1][b2];"
            "[a1][b1]blend=all_mode=difference,eq=contrast=4:brightness=0.1[d];"
            "[a2][b2][d]hstack=inputs=3[out]",
            "-map", "[out]", "-c:v", "libx264", "-preset", "ultrafast",
            "-pix_fmt", "yuv420p", "-shortest", str(diff_path),
        ]
    else:
        cmd = [
            "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
            "-i", str(mp4_path),
            "-vf", "tblend=all_mode=difference,eq=contrast=4:brightness=0.1",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-pix_fmt", "yuv420p", str(diff_path),
        ]
    r = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    return r.returncode == 0 and diff_path.is_file() and diff_path.stat().st_size > 0


def _cuj_specs(profile: str) -> list[dict]:
    if profile == "smoke":
        return [
            {"id": "cuj1-lifecycle-reparent", "name": "CUJ 1: Host lifecycle & page load (reparent)",
             "suite": "lifecycle", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
             "criteria": "Host startup, view embedding, visual score"},
            {"id": "cuj2-keys-reparent", "name": "CUJ 2: Keyboard browsing & insert mode (reparent)",
             "suite": "keys", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
             "criteria": "No key leaks, insert mode, C-g/M-x forwarding"},
            {"id": "cuj3-video-reparent", "name": "CUJ 3: Video playback (reparent)",
             "suite": "video", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
             "criteria": "Video decode & playback frames advance"},
            {"id": "cuj4-blackbox-reparent", "name": "CUJ 4: Black-box CUJ smoke (reparent)",
             "suite": "cuj", "mode": "reparent", "wm": "xfwm4", "geom": "1280x1024x24", "live_net": False,
             "cuj_args": ["--cuj", "open_and_nav", "mouse_menus_dropdowns", "hints", "video_pixels_local", "fullscreen_esc_cg"],
             "criteria": "Engine-agnostic black-box CUJ smoke"},
            {"id": "cuj5-blackbox-ewm-pgtk", "name": "CUJ 5: Black-box CUJ (EWM PGTK)",
             "suite": "cuj", "mode": "ewm-pgtk", "wm": "ewm-pgtk", "geom": "1280x1024x24", "live_net": False,
             "criteria": "Headless EWM PGTK CUJs"},
        ]
    return [
        {"id": "cuj1-lifecycle-reparent", "name": "CUJ 1: Host lifecycle & crash recovery",
         "suite": "lifecycle", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Host startup, watchdog recovery, clean teardown"},
        {"id": "cuj2-embed-reparent", "name": "CUJ 2: Window embedding, splits & geometry",
         "suite": "embed", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Reparenting, resize, visibility across splits"},
        {"id": "cuj3-keys-reparent", "name": "CUJ 3: Keyboard browsing & insert mode",
         "suite": "keys", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "No key leaks, page keys, insert mode, C-g/M-x"},
        {"id": "cuj4-hints-reparent", "name": "CUJ 4: Link hints & keyboard navigation",
         "suite": "hints", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Hint labels, activation, shadow DOM/inputs"},
        {"id": "cuj5-video-reparent", "name": "CUJ 5: Video playback & VA-API",
         "suite": "video", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Smooth video playback, frames advance"},
        {"id": "cuj6-camera-reparent", "name": "CUJ 6: Virtual webcam /dev/video10 capture",
         "suite": "camera", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "getUserMedia permission & live video track"},
        {"id": "cuj7-webrtc-reparent", "name": "CUJ 7: WebRTC loopback call",
         "suite": "webrtc", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "RTCPeerConnection audio/video ICE & frames"},
        {"id": "cuj8-dialogs-popups", "name": "CUJ 8: Dialogs, permissions & popups",
         "suite": "dialogs", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Async UI request/reply without blocking Emacs"},
        {"id": "cuj9-blackbox-reparent", "name": "CUJ 9: Full black-box CUJ (reparent)",
         "suite": "cuj", "mode": "reparent", "wm": "xfwm4", "geom": "1280x1024x24", "live_net": False,
         "criteria": "All hermetic black-box CUJs under xfwm4"},
        {"id": "cuj10-blackbox-hidpi2x", "name": "CUJ 10: Black-box CUJ HiDPI 2x (reparent)",
         "suite": "cuj", "mode": "reparent", "wm": "xfwm4", "scale": "2", "geom": "2560x1600x24", "live_net": False,
         "criteria": "HiDPI 2x black-box CUJs"},
        {"id": "cuj11-blackbox-exwm", "name": "CUJ 11: Black-box CUJ (EXWM)",
         "suite": "cuj", "mode": "exwm", "wm": "exwm", "geom": "1280x1024x24", "live_net": False,
         "criteria": "EXWM top-level black-box CUJs"},
        {"id": "cuj12-blackbox-ewm-pgtk", "name": "CUJ 12: Black-box CUJ (EWM PGTK)",
         "suite": "cuj", "mode": "ewm-pgtk", "wm": "ewm-pgtk", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Headless EWM PGTK black-box CUJs"},
        {"id": "cuj13-blackbox-ewm-pwayl", "name": "CUJ 13: Black-box CUJ (EWM pwayl)",
         "suite": "cuj", "mode": "ewm-pwayl", "wm": "ewm-pwayl", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Headless EWM pwayl black-box CUJs"},
        {"id": "cuj14-scroll-flicker", "name": "CUJ 14: Scroll & visual stability (reparent)",
         "suite": "flicker", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "0 flashes, smooth scrolling"},
        {"id": "cuj15-ime", "name": "CUJ 15: Input methods (fcitx5 XIM)",
         "suite": "ime", "mode": "reparent", "geom": "1280x1024x24", "live_net": False,
         "criteria": "Preedit, commit, focus-out cancel"},
        {"id": "cuj16-youtube-nav", "name": "CUJ 16: YouTube 1080p60 navigation & autoplay",
         "suite": "yt-nav", "mode": "reparent", "wm": "xfwm4", "geom": "1280x1024x24", "live_net": True,
         "criteria": "Autoplay works, playback advances, no .ytp-error"},
        {"id": "cuj17-qa-sites", "name": "CUJ 17: Real-site QA session",
         "suite": "qa", "mode": "reparent", "geom": "1280x1024x24", "live_net": True,
         "criteria": "0 browser failures"},
    ]


def _run_cuj_once(spec: dict, disp: str, out_dir: Path, mp4_path: Path, log_path: Path,
                  emacs: str, fps: int, dm: DisplayManager) -> tuple[int, float, int, int, list[str]]:
    suite = spec["suite"]
    if suite == "cuj":
        wm = spec.get("wm", "xfwm4")
        cuj_runner = SCRIPT_DIR / "cuj" / "runner.py"
        if wm in ("ewm-pgtk", "ewm-pwayl"):
            cmd = ["python3", str(cuj_runner), "--engine", "ecef", "--wm", wm] + spec.get("cuj_args", [])
            rc, dur = run_cmd_logged(cmd, log_path, env=os.environ.copy())
        else:
            geom = spec.get("geom", "1280x1024x24")
            w_h = "x".join(geom.split("x")[:2])
            dm.start_x(disp, geom)
            env = os.environ.copy()
            env.pop("DISPLAY", None)
            cmd = [
                "python3", str(cuj_runner), "--engine", "ecef",
                "--wm", wm, "--hidpi", str(spec.get("scale", "1")),
                "--display", disp, "--emacs", emacs,
            ] + spec.get("cuj_args", [])
            mp4_path.parent.mkdir(parents=True, exist_ok=True)
            ff_cmd = [
                "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
                "-f", "x11grab", "-video_size", w_h, "-framerate", str(fps),
                "-i", f"{disp}.0",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                str(mp4_path),
            ]
            ff_proc = subprocess.Popen(ff_cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                rc, dur = run_cmd_logged(cmd, log_path, env=env)
            finally:
                stop_ffmpeg(ff_proc)
                dm.stop_x(disp)
        text = log_path.read_text(errors="replace") if log_path.is_file() else ""
        passes = sum(1 for l in text.splitlines() if l.strip().startswith("[PASS]"))
        fail_lines = [l.strip() for l in text.splitlines() if l.strip().startswith("[FAIL]")]
        return rc, dur, passes, len(fail_lines), fail_lines

    suite_file = SCRIPT_DIR / f"{suite}.el"
    if not suite_file.is_file():
        msg = f"missing CUJ suite file: {suite_file}\n"
        log_path.write_text(msg, encoding="utf-8")
        return 2, 0.0, 0, 1, [f"FAIL missing-suite {suite}.el"]

    geom = spec.get("geom", "1280x1024x24")
    w_h = "x".join(geom.split("x")[:2])
    dm.start_x(disp, geom)

    env = os.environ.copy()
    env["ECEF_TEST_DISPLAY"] = disp
    env["ECEF_TEST_OUT_DIR"] = str(out_dir)
    env["ECEF_TEST_EMACS"] = emacs
    if spec["mode"] == "exwm":
        env["ECEF_TEST_EXWM"] = "1"
    elif spec.get("wm"):
        env["ECEF_TEST_WM"] = spec["wm"]
    if spec.get("scale"):
        xenv = env.copy()
        xenv["DISPLAY"] = disp
        subprocess.run(["xrdb", "-merge"], input=b"Xft.dpi: 192\n", env=xenv, check=False)

    if suite == "ime":
        cmd = [str(SCRIPT_DIR / "ime-run.sh"), "ime"]
        result_name = "ime"
    elif suite == "qa":
        cmd = ["bash", str(SCRIPT_DIR / "qa-run.sh")]
        env["QA_RESULTS"] = str(out_dir / "results")
        shutil.rmtree(out_dir / "results", ignore_errors=True)
        result_name = "qa"
    else:
        cmd = [str(SCRIPT_DIR / "run-test.sh"), suite]
        result_name = suite
        if suite == "yt-nav":
            env.setdefault("ECEF_TEST_TIMEOUT", "500")
    mp4_path.parent.mkdir(parents=True, exist_ok=True)
    ff_cmd = [
        "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
        "-f", "x11grab", "-video_size", w_h, "-framerate", str(fps),
        "-i", f"{disp}.0",
        "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        str(mp4_path),
    ]
    ff_proc = subprocess.Popen(ff_cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        rc, dur = run_cmd_logged(cmd, log_path, env=env)
    finally:
        stop_ffmpeg(ff_proc)
        dm.stop_x(disp)

    passes, nfail, fail_lines, _skips = parse_result_counts(out_dir, result_name)
    return rc, dur, passes, nfail, fail_lines


def run_journeys(args: argparse.Namespace, rel_dir: Path, scratch_dir: Path,
                 dm: DisplayManager, prev_rel_dir: Path | None, flakes: FlakeTracker,
                 art_dir: Path | None = None,
                 prev_ver: str | None = None,
                 artifacts_root: Path | None = None,
                 prev_summary: dict | None = None) -> dict:
    print("\n=== Phase: User journeys ===", flush=True)
    t0 = time.monotonic()
    fps = int(profile_config(args.profile)["journeys_fps"])
    cfg = profile_config(args.profile)
    disp = dm.pick_display()
    art_dir = art_dir or rel_dir
    videos_dir = art_dir / "videos"
    logs_dir = art_dir / "logs" / "journeys"
    videos_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    journey_specs = _cuj_specs(args.profile)
    journey_filter = [x.strip() for x in getattr(args, "journeys", "").split(",") if x.strip()]
    if journey_filter:
        journey_specs = [s for s in journey_specs if any(s["id"] == f or s["id"].startswith(f"{f}-") for f in journey_filter)]
    cuj_results: list[dict] = []
    phase_raw_skips: list[dict] = []
    for spec in journey_specs:
        cid = spec["id"]
        max_retries = MAX_LIVE_RETRIES if spec["live_net"] else 0
        mp4_path = videos_dir / f"{cid}.mp4"
        log_path = logs_dir / f"{cid}.log"
        out_dir = scratch_dir / "journeys" / cid
        out_dir.mkdir(parents=True, exist_ok=True)

        print(f"  [journeys] {cid} ({spec['mode']}, suite={spec['suite']})...", flush=True)
        total_dur = 0.0
        ok = False
        attempts = 0
        rc = 1
        passes = nfail = 0
        fail_lines: list[str] = []
        attempt_fails: list[dict] = []
        cuj_skips: list[dict] = []

        for attempt in range(1, max_retries + 2):
            attempts = attempt
            rc, dur, passes, nfail, fail_lines = _run_cuj_once(
                spec, disp, out_dir, mp4_path, log_path, args.emacs, fps, dm
            )
            total_dur += dur
            raw_skips = _collect_skips_from_dir(out_dir, "journeys", default_suite=spec["suite"])
            if spec["suite"] == "cuj" and log_path.is_file():
                for line in log_path.read_text(errors="replace").splitlines():
                    parsed = _parse_skip_line(line, spec["suite"])
                    if parsed:
                        s_name, chk, rsn = parsed
                        raw_skips.append({"phase": "journeys", "suite": s_name, "check": chk, "reason": rsn})
            cuj_skips = classify_skips(raw_skips)
            unallow = [s for s in cuj_skips if not s["allowlisted"]]
            if unallow:
                for u in unallow:
                    fail_lines.append(f"FAIL unallowlisted-skip {u['suite']}/{u['check']}: {u['reason']}")
                nfail = len(fail_lines)
            ok = (rc == 0 and nfail == 0 and passes > 0 and not unallow)
            if ok:
                break
            if attempt <= max_retries:
                if log_path.is_file():
                    shutil.copy2(log_path, log_path.with_name(f"{cid}.attempt{attempt}.log"))
                if (out_dir / "results").is_dir():
                    shutil.copytree(
                        out_dir / "results",
                        out_dir / f"results.attempt{attempt}",
                        dirs_exist_ok=True,
                    )
                attempt_fails.append({"attempt": attempt, "rc": rc, "fail_lines": fail_lines[:10]})
                print(f"    [RETRY {attempt}/{max_retries}] {cid} failed (rc={rc})", flush=True)

        phase_raw_skips.extend(cuj_skips)
        status = "PASS" if (ok and attempts == 1) else ("FLAKY" if ok else "FAIL")
        if status == "FLAKY":
            flakes.record("journeys", cid, attempts, spec["live_net"], "; ".join(fail_lines[:3]))

        visual = score_recording(mp4_path)
        diff_rel = None
        if status == "FAIL" and mp4_path.is_file():
            diff_path = videos_dir / f"{cid}-diff.mp4"
            prev_mp4 = find_prev_artifact(
                f"videos/{cid}.mp4", prev_ver, artifacts_root, prev_rel_dir, prev_summary
            )
            if make_diff_clip(mp4_path, diff_path, prev_mp4):
                diff_rel = str(diff_path.relative_to(art_dir))

        art = harvest_artifacts(out_dir, art_dir / "artifacts" / cid, art_dir)
        cuj_results.append({
            "id": cid,
            "name": spec["name"],
            "suite": spec["suite"],
            "mode": spec["mode"],
            "live_net": spec["live_net"],
            "criteria": spec["criteria"],
            "status": status,
            "rc": rc,
            "attempts": attempts,
            "passes": passes,
            "fails": nfail,
            "fail_lines": fail_lines[:10],
            "skips": cuj_skips,
            "retried_attempts": attempt_fails,
            "duration_s": round(total_dur, 2),
            "video": str(mp4_path.relative_to(art_dir)) if mp4_path.is_file() else None,
            "diff_video": diff_rel,
            "visual": visual,
            "log": str(log_path.relative_to(art_dir)),
            "pngs": art["pngs"],
            "backtraces": art["backtraces"],
        })
        print(f"    [{status}] {cid}: {passes} pass, {nfail} fail, "
              f"FVC={visual.get('fvc_ms', '?')}ms SI={visual.get('si_ms', '?')}ms "
              f"LVC={visual.get('lvc_ms', '?')}ms ({total_dur:.1f}s)", flush=True)

    phase_skips = classify_skips(phase_raw_skips)
    verdict = "PASS" if (
        all(c["status"] in ("PASS", "FLAKY") for c in cuj_results)
        and all(s["allowlisted"] for s in phase_skips)
    ) else "FAIL"
    print(f"  [journeys] Verdict: {verdict} ({time.monotonic() - t0:.1f}s)", flush=True)
    return {
        "verdict": verdict,
        "duration_s": round(time.monotonic() - t0, 2),
        "cujs": cuj_results,
        "skips": phase_skips,
    }


# ---------------------------------------------------------------------------
# Performance + Mann-Whitney U A/B comparison
# ---------------------------------------------------------------------------

def _load_bench_module():
    bench_py = PROJ_DIR / "bench" / "bench.py"
    if not bench_py.is_file():
        return None
    spec = importlib.util.spec_from_file_location("ecef_bench_mod", str(bench_py))
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_BENCH_MOD = _load_bench_module()

DEFAULT_METRIC_FLOORS: dict[str, tuple[str, float, bool]] = (
    dict(_BENCH_MOD.DEFAULT_METRIC_FLOORS) if _BENCH_MOD and hasattr(_BENCH_MOD, "DEFAULT_METRIC_FLOORS") else {
        "idle_cpu_pct": ("%", 0.2, False),
        "key_latency_p50_ms": ("ms", 0.5, False),
        "key_latency_p95_ms": ("ms", 1.0, False),
        "scroll_raf_p95_ms": ("ms", 1.0, False),
        "scroll_dropped_frames": ("frames", 2.0, False),
        "scroll_pdf_pct": ("%", 2.0, False),
        "scroll_input_present_p95_ms": ("ms", 2.0, False),
        "hover_pdf_pct": ("%", 2.0, False),
        "hover_input_present_p95_ms": ("ms", 2.0, False),
        "video_pdf_pct": ("%", 2.0, False),
        "video_input_present_p95_ms": ("ms", 2.0, False),
        "first_paint_ms": ("ms", 5.0, False),
        "rss_emacs_mb": ("MB", 3.0, False),
        "rss_host_mb": ("MB", 5.0, False),
        "rss_web_per_view_mb": ("MB", 5.0, False),
        "sw_4k_ms_per_frame": ("ms", 0.5, False),
        "max_stall_ms": ("ms", 2.0, False),
        "startup_ms": ("ms", 25.0, False),
        "page_load_ms": ("ms", 15.0, False),
        "key_present_p50_ms": ("ms", 1.0, False),
        "key_present_p95_ms": ("ms", 1.5, False),
        "scroll_present_p50_ms": ("ms", 1.0, False),
        "scroll_present_p95_ms": ("ms", 1.5, False),
        "scroll_raf_p50_ms": ("ms", 1.0, False),
        "scroll_long_frames": ("frames", 2.0, False),
        "scroll_cpu_pct": ("%", 2.0, False),
        "anim_cpu_pct": ("%", 2.0, False),
        "video_cpu_pct": ("%", 3.0, False),
        "pss_mb": ("MiB", 8.0, False),
        "pss_total_mb": ("MB", 8.0, False),
        "pss_priv_mb": ("MB", 8.0, False),
        "pss_host_mb": ("MB", 5.0, False),
        "pss_web_per_view_mb": ("MB", 5.0, False),
        "rss_mb": ("MiB", 8.0, False),
        "process_count": ("procs", 1.0, False),
    }
)

CHROME_METRIC_FLOORS: dict[str, tuple[str, float]] = {
    "key_perf_minus_ts_p95_ms": ("ms", 1.0),
    "scroll_raf_p95_ms": ("ms", 1.0),
    "idle_cpu_5tabs_pct": ("%", 0.2),
    "video_cpu_pct": ("%", 3.0),
    "first_paint_ms": ("ms", 5.0),
    "pss_per_extra_mb": ("MiB", 3.0),
}

STD_METRIC_FLOORS: dict[str, tuple[str, float]] = {
    "speedometer3": ("runs/min", 0.5),
    "motionmark": ("score", 25.0),
    "jetstream": ("score", 10.0),
}

POWER_METRIC_FLOORS: dict[str, tuple[str, float]] = {
    "browser_cpu_pct": ("%", 3.0),
    "host_cpu_pct": ("%", 1.5),
    "gpu_busy_pct": ("%", 3.0),
    "gpu_power_w": ("W", 1.0),
    "rapl_pkg_w": ("W", 1.0),
}
INFORMATIONAL_POWER_METRICS = {"gpu_power_w", "rapl_pkg_w"}
# RSS double-counts shared libcef.so / libLLVM.so across processes;
# pss_total_mb (quiet-machine total PSS) and pss_web_per_view_mb are primary gating metrics,
# while pss_priv_mb (Pss_Anon+Pss_Shmem), pss_host_mb (process-split dependent), and RSS stay informational.
INFORMATIONAL_BENCH_METRICS = {"rss_host_mb", "rss_web_per_view_mb", "pss_host_mb", "pss_priv_mb"}

GIT_DIR = PROJ_DIR


def prev_git_tag(tag: str | None, git_dir: Path | None = None) -> str | None:
    git_dir = GIT_DIR if git_dir is None else git_dir
    if not tag or not (git_dir / ".git").exists() or not shutil.which("git"):
        return None
    r = subprocess.run(["git", "-C", str(git_dir), "rev-parse", "-q", "--verify",
                        f"refs/tags/{tag}^{{commit}}"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return tag if r.returncode == 0 else None


def git_archive_prev(tag: str, out_dir: Path, git_dir: Path | None = None) -> Path | None:
    git_dir = GIT_DIR if git_dir is None else git_dir
    n = tag.removeprefix("v")
    out_dir.mkdir(parents=True, exist_ok=True)
    out = out_dir / f"ecef-{n}.tar.gz"
    r = subprocess.run(["git", "-C", str(git_dir), "archive", "--format=tar.gz",
                        f"--prefix=ecef-{n}/", "-o", str(out), tag],
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    return out if r.returncode == 0 and out.is_file() else None


def find_prev_tarball(prev_rel_dir: Path | None) -> Path | None:
    if prev_rel_dir is None:
        return None
    exact = prev_rel_dir / f"ecef-{prev_rel_dir.name.removeprefix('v')}.tar.gz"
    if exact.is_file():
        return exact
    for cand in sorted(prev_rel_dir.glob("ecef-*.tar.gz")):
        if cand.is_file():
            return cand
    return None


def prev_release_name(args: argparse.Namespace, prev_rel_dir: Path | None) -> str | None:
    if prev_rel_dir is not None:
        return prev_rel_dir.name
    raw = (getattr(args, "prev", "") or "").strip()
    return raw if raw and not raw.endswith(".json") else None


def describe_prev_source(args: argparse.Namespace, prev_rel_dir: Path | None) -> tuple[str | None, str]:
    name = prev_release_name(args, prev_rel_dir)
    if prev_git_tag(name):
        return "git-tag", f"git tag {name}"
    tb = find_prev_tarball(prev_rel_dir)
    if tb is not None:
        return "tarball", str(tb)
    return None, f"no git tag {name or '(none)'} and no ecef-*.tar.gz in {prev_rel_dir or '(no release folder)'}"


def build_prev_release(tarball: Path, scratch_dir: Path, log_path: Path,
                       art_dir: Path | None = None) -> tuple[Path | None, dict]:
    """Extract and build a previous ecef release tarball once into scratch_dir."""
    t0 = time.monotonic()
    extract_root = scratch_dir / "prev-release"
    shutil.rmtree(extract_root, ignore_errors=True)
    extract_root.mkdir(parents=True, exist_ok=True)
    log_rel = str(log_path.relative_to(art_dir)) if art_dir is not None else str(log_path)

    rc_tar, _ = run_cmd_logged(
        ["tar", "-xzf", str(tarball), "-C", str(extract_root)],
        log_path, header=f"extract {tarball.name}",
    )
    if rc_tar != 0:
        return None, {
            "tarball": str(tarball), "status": "FAIL",
            "duration_s": round(time.monotonic() - t0, 2),
            "log": log_rel, "error": f"tar extract failed (rc={rc_tar})",
        }

    if (extract_root / "CMakeLists.txt").is_file():
        prev_dir = extract_root
    else:
        subdirs = [d for d in sorted(extract_root.iterdir()) if d.is_dir() and (d / "CMakeLists.txt").is_file()]
        if not subdirs:
            return None, {
                "tarball": str(tarball), "status": "FAIL",
                "duration_s": round(time.monotonic() - t0, 2),
                "log": log_rel, "error": "no CMakeLists.txt found in extracted tarball",
            }
        prev_dir = subdirs[0]

    cfg_cmd = ["cmake", "-S", str(prev_dir), "-B", str(prev_dir / "build"), "-G", "Ninja"]
    cef_root_env = os.environ.get("CEF_ROOT", "").strip()
    if not cef_root_env:
        cache_file = PROJ_DIR / "build" / "CMakeCache.txt"
        if cache_file.is_file():
            for line in cache_file.read_text(errors="replace").splitlines():
                if line.startswith("CEF_ROOT:") and "=" in line:
                    cef_root_env = line.split("=", 1)[1].strip()
                    break
    if cef_root_env:
        cfg_cmd.append(f"-DCEF_ROOT={cef_root_env}")
    else:
        for base in (PROJ_DIR.parent / "deps" / "cef" / "selfbuilt",
                     PROJ_DIR.parent / "ecef-deps" / "selfbuilt"):
            if base.is_dir():
                cands = sorted(base.glob("*/cef_binary_*_linux64"), key=lambda p: p.stat().st_mtime)
                if cands:
                    cfg_cmd.append(f"-DCEF_ROOT={cands[-1]}")
                    break

    rc_cfg, _ = run_cmd_logged(cfg_cmd, log_path, cwd=prev_dir, append=True, header=f"configure {prev_dir.name}")
    if rc_cfg != 0:
        return None, {
            "tarball": str(tarball), "status": "FAIL",
            "duration_s": round(time.monotonic() - t0, 2),
            "log": log_rel, "error": f"cmake configure failed (rc={rc_cfg})",
        }
    rc_bld, _ = run_cmd_logged(
        ["cmake", "--build", str(prev_dir / "build"), "-j", "4"],
        log_path, cwd=prev_dir, append=True, header=f"build {prev_dir.name}",
    )
    dur = round(time.monotonic() - t0, 2)
    mod_ok = (prev_dir / "build" / "module" / "ecef-module.so").is_file()
    host_ok = (prev_dir / "build" / "host" / "ecef-host").is_file()
    if rc_bld != 0 or not mod_ok or not host_ok:
        err = f"cmake build failed (rc={rc_bld})" if rc_bld != 0 else "missing build/module/ecef-module.so or build/host/ecef-host"
        return None, {
            "tarball": str(tarball), "status": "FAIL",
            "duration_s": dur, "log": log_rel, "error": err,
        }
    return prev_dir, {
        "tarball": str(tarball), "status": "PASS",
        "duration_s": dur, "log": log_rel, "error": None,
    }


def get_path_fstype(path: Path) -> str:
    """Return the Linux filesystem type (e.g. 'ext4', 'tmpfs') for path."""
    resolved = path.resolve()
    try:
        res = subprocess.run(
            ["stat", "-f", "-c", "%T", str(resolved)],
            capture_output=True, text=True, check=False, timeout=5,
        )
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
    except OSError:
        pass
    return "unknown"


def check_ab_fs_symmetry(cur_path: Path, prev_path: Path) -> dict:
    """Verify A/B comparison builds reside on the same filesystem type.

    WHY: Mixing ext4 and tmpfs across A/B builds skewed PSS deltas by 13.6x
    during the CEF 158->160 upgrade (-46.2 MB vs true -3.4 MB). Recording both
    resolved paths and filesystem types catches asymmetric setups automatically.
    """
    cur_res = cur_path.resolve()
    prev_res = prev_path.resolve()
    cur_fs = get_path_fstype(cur_res)
    prev_fs = get_path_fstype(prev_res)
    symmetric = (cur_fs == prev_fs) and (cur_fs != "unknown")
    return {
        "cur_path": str(cur_res),
        "cur_fstype": cur_fs,
        "prev_path": str(prev_res),
        "prev_fstype": prev_fs,
        "symmetric": symmetric,
    }


def pick_prev_build_root(cur_path: Path, scratch_dir: Path) -> Path:
    """Choose an extraction root for build_prev_release on the same filesystem as cur_path.

    WHY: scratch_dir defaults to /tmp (tmpfs) while PROJ_DIR normally lives on
    ext4. Extracting prev into scratch_dir by default would always trigger an
    asymmetric ext4-vs-tmpfs A/B comparison. Placing prev on cur_path's own
    filesystem makes A/B runs symmetric by construction.
    """
    cur_res = cur_path.resolve()
    cur_fs = get_path_fstype(cur_res)
    if cur_fs == "unknown":
        return scratch_dir

    # 1. scratch_dir already shares cur_path's filesystem.
    scratch_probe = scratch_dir if scratch_dir.exists() else scratch_dir.parent
    if scratch_probe.exists() and get_path_fstype(scratch_probe) == cur_fs:
        return scratch_dir

    # 2. User cache dir (~/.cache/ecef/...) when on the same filesystem as cur_path.
    cache_base = Path(os.environ.get("XDG_CACHE_HOME") or (Path.home() / ".cache"))
    cache_probe = cache_base if cache_base.exists() else Path.home()
    if cache_probe.exists() and get_path_fstype(cache_probe) == cur_fs and os.access(cache_probe, os.W_OK):
        return cache_base / "ecef" / f"release-gate-prev-{os.getpid()}"

    # 3. Sibling directory next to cur_path (same mount by construction).
    if cur_res.parent.exists() and os.access(cur_res.parent, os.W_OK):
        return cur_res.parent / f".ecef-prev-release-{os.getpid()}"

    return scratch_dir


def evaluate_ab_fs_symmetry(cur_path: Path, prev_path: Path, profile: str) -> tuple[dict, dict | None]:
    """Evaluate A/B filesystem symmetry; return (fs_sym, fail_suite_or_none).

    Any profile that reports an A/B verdict (all profiles except 'smoke') MUST
    fail when cur_path and prev_path reside on different filesystem types, with
    no environment-variable bypass. 'smoke' still records fs_symmetry in
    summary.json without failing the phase.
    """
    fs_sym = check_ab_fs_symmetry(cur_path, prev_path)
    if not fs_sym["symmetric"] and profile != "smoke":
        detail = (
            f"asymmetric A/B filesystems: cur={fs_sym['cur_path']} ({fs_sym['cur_fstype']}) "
            f"vs prev={fs_sym['prev_path']} ({fs_sym['prev_fstype']}); "
            "both A/B builds must reside on the same filesystem type"
        )
        return fs_sym, {
            "name": "ab-fs-symmetry",
            "status": "FAIL",
            "rc": 1,
            "duration_s": 0.0,
            "detail": detail,
        }
    return fs_sym, None


def _load_json_if_exists(path: Path) -> dict | None:
    if not path.is_file():
        return None
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None


def _extract_ecef_row(doc: dict | None) -> dict | None:
    """Extract the 'ecef' engine result dict from one ecef/bench/bench.py JSON output."""
    if not isinstance(doc, dict):
        return None
    if isinstance(doc.get("results"), list):
        for r in doc["results"]:
            if isinstance(r, dict) and r.get("engine") == "ecef":
                return r
    return None


def _extract_bench_metrics(doc: dict | None) -> dict[str, dict]:
    """Normalize aggregated ecef/bench JSON into metric_id -> {samples, median, unit, ...}."""
    metrics: dict[str, dict] = {}
    if not isinstance(doc, dict):
        return metrics

    runs = doc.get("raw_runs")
    if not isinstance(runs, list) or not runs:
        row = _extract_ecef_row(doc)
        runs = [row] if row else []

    keys: set[str] = set()
    for r in runs:
        if isinstance(r, dict):
            for k, v in r.items():
                if isinstance(v, (int, float)) and not isinstance(v, bool):
                    keys.add(k)
    for k in sorted(keys):
        vals = [float(r[k]) for r in runs if isinstance(r, dict) and isinstance(r.get(k), (int, float)) and not isinstance(r.get(k), bool)]
        if not vals:
            continue
        unit, floor, higher = DEFAULT_METRIC_FLOORS.get(k, ("", 0.5, False))
        metrics[f"bench.{k}"] = {
            "group": "bench",
            "samples": vals,
            "median": round(float(statistics.median(vals)), 3),
            "unit": unit,
            "higher_is_better": higher,
            "min_rel_delta": MIN_REL_DELTA,
            "min_abs_delta": floor,
            "informational": k in INFORMATIONAL_BENCH_METRICS,
        }
    return metrics


def _collect_perf_metrics(bench_doc: dict | None, chrome_doc: dict | None,
                          std_doc: dict | None, power_doc: dict | None) -> dict[str, dict]:
    """Normalize all performance benchmark metrics into metric_id -> {samples, median, unit, ...}."""
    metrics = _extract_bench_metrics(bench_doc)

    if chrome_doc:
        for mode_key, runs_key in (("reparent", "ecef_reparent_runs"), ("exwm", "ecef_exwm_runs")):
            runs = chrome_doc.get(runs_key) or []
            for mk, (unit, floor) in CHROME_METRIC_FLOORS.items():
                vals = [float(r[mk]) for r in runs if isinstance(r, dict) and r.get(mk) is not None]
                if vals:
                    metrics[f"chrome.{mode_key}.{mk}"] = {
                        "group": "bench-chrome",
                        "samples": vals,
                        "median": round(float(statistics.median(vals)), 3),
                        "unit": unit,
                        "higher_is_better": False,
                        "min_rel_delta": MIN_REL_DELTA,
                        "min_abs_delta": floor,
                    }

    if std_doc and isinstance(std_doc.get("runs"), dict):
        for mode_key, runs_key in (("reparent", "ecef_reparent"), ("exwm", "ecef_exwm")):
            runs = std_doc["runs"].get(runs_key) or []
            for sk, (unit, floor) in STD_METRIC_FLOORS.items():
                vals = []
                for r in runs:
                    suites_d = r.get("suites") if isinstance(r, dict) else None
                    sres = (suites_d.get(sk) if isinstance(suites_d, dict) else None) or (r.get(sk) if isinstance(r, dict) else None)
                    if isinstance(sres, dict) and sres.get("score") is not None:
                        vals.append(float(sres["score"]))
                if vals:
                    metrics[f"std.{mode_key}.{sk}"] = {
                        "group": "bench-std",
                        "samples": vals,
                        "median": round(float(statistics.median(vals)), 3),
                        "unit": unit,
                        "higher_is_better": True,
                        "min_rel_delta": MIN_REL_DELTA,
                        "min_abs_delta": floor,
                    }

    if power_doc and isinstance(power_doc.get("runs"), dict):
        for path_key in ("gpu", "swdec", "dri3", "gl"):
            runs = power_doc["runs"].get(path_key) or []
            workloads: set[str] = set()
            for r in runs:
                if isinstance(r, dict) and isinstance(r.get("workloads"), dict):
                    workloads.update(r["workloads"].keys())
            for wl in sorted(workloads):
                for mk, (unit, floor) in POWER_METRIC_FLOORS.items():
                    vals = []
                    for r in runs:
                        wobj = (r.get("workloads") or {}).get(wl) if isinstance(r, dict) else None
                        if isinstance(wobj, dict) and wobj.get(mk) is not None:
                            vals.append(float(wobj[mk]))
                    if vals:
                        metrics[f"power.{path_key}.{wl}.{mk}"] = {
                            "group": "bench-power",
                            "samples": vals,
                            "median": round(float(statistics.median(vals)), 3),
                            "unit": unit,
                            "higher_is_better": False,
                            "min_rel_delta": MIN_REL_DELTA,
                            "min_abs_delta": floor,
                            "informational": mk in INFORMATIONAL_POWER_METRICS,
                        }
    return metrics


def _median_dict_runs(runs: list[dict]) -> dict:
    if not runs:
        return {}
    keys: set[str] = set()
    for r in runs:
        if isinstance(r, dict):
            for k, v in r.items():
                if isinstance(v, (int, float)) and not isinstance(v, bool):
                    keys.add(k)
    out: dict = {}
    for k in sorted(keys):
        vals = [float(r[k]) for r in runs if isinstance(r, dict) and isinstance(r.get(k), (int, float)) and not isinstance(r.get(k), bool)]
        if vals:
            out[k] = round(float(statistics.median(vals)), 3)
    return out


def _merge_bench_docs(docs: list[dict]) -> dict | None:
    raw_runs: list[dict] = []
    for d in docs:
        if not isinstance(d, dict):
            continue
        if isinstance(d.get("raw_runs"), list) and d["raw_runs"]:
            raw_runs.extend(d["raw_runs"])
        else:
            row = _extract_ecef_row(d)
            if row:
                raw_runs.append(row)
    if not raw_runs:
        return None
    base = dict(docs[-1])
    base["runs"] = len(raw_runs)
    base["raw_runs"] = raw_runs
    base["medians"] = _median_dict_runs(raw_runs)
    return base


def _merge_chrome_docs(docs: list[dict]) -> dict | None:
    if not docs:
        return None
    rep: list[dict] = []
    exw: list[dict] = []
    chr_r: list[dict] = []
    for d in docs:
        if not isinstance(d, dict):
            continue
        rep.extend(d.get("ecef_reparent_runs") or [])
        exw.extend(d.get("ecef_exwm_runs") or [])
        chr_r.extend(d.get("chrome_runs") or [])
    if not (rep or exw or chr_r):
        return None
    base = dict(docs[-1])
    meta = dict(base.get("meta") or {})
    meta["runs"] = max(len(rep), len(exw), len(chr_r))
    base["meta"] = meta
    base["ecef_reparent_runs"] = rep
    base["ecef_exwm_runs"] = exw
    base["chrome_runs"] = chr_r
    base["ecef_reparent_median"] = _median_dict_runs(rep)
    base["ecef_exwm_median"] = _median_dict_runs(exw)
    base["chrome_median"] = _median_dict_runs(chr_r)
    return base


def _merge_std_docs(docs: list[dict]) -> dict | None:
    if not docs:
        return None
    merged_runs: dict[str, list[dict]] = {"ecef_reparent": [], "ecef_exwm": [], "chrome": []}
    for d in docs:
        runs = d.get("runs") if isinstance(d, dict) else None
        if isinstance(runs, dict):
            for k in merged_runs:
                merged_runs[k].extend(runs.get(k) or [])
    if not any(merged_runs.values()):
        return None
    base = dict(docs[-1])
    meta = dict(base.get("meta") or {})
    suites = list(meta.get("suites") or STD_METRIC_FLOORS.keys())
    meta["runs"] = max(len(v) for v in merged_runs.values())
    base["meta"] = meta
    base["runs"] = merged_runs
    medians: dict[str, dict | None] = {}
    for mode_key, rlist in merged_runs.items():
        if not rlist:
            medians[mode_key] = None
            continue
        m_scores: dict[str, float] = {}
        for sk in suites:
            vals = []
            for r in rlist:
                suites_d = r.get("suites") if isinstance(r, dict) else None
                sres = (suites_d.get(sk) if isinstance(suites_d, dict) else None) or (r.get(sk) if isinstance(r, dict) else None)
                if isinstance(sres, dict) and sres.get("score") is not None:
                    vals.append(float(sres["score"]))
            if vals:
                m_scores[sk] = round(float(statistics.median(vals)), 3)
        medians[mode_key] = m_scores
    base["medians"] = medians
    return base


def _merge_power_docs(docs: list[dict]) -> dict | None:
    if not docs:
        return None
    merged_runs: dict[str, list[dict]] = {"gpu": [], "swdec": []}
    for d in docs:
        runs = d.get("runs") if isinstance(d, dict) else None
        if isinstance(runs, dict):
            for k in merged_runs:
                merged_runs[k].extend(runs.get(k) or [])
    if not any(merged_runs.values()):
        return None
    base = dict(docs[-1])
    meta = dict(base.get("meta") or {})
    meta["runs"] = max(len(v) for v in merged_runs.values())
    base["meta"] = meta
    base["runs"] = merged_runs
    medians: dict[str, dict] = {}
    for path_key, rlist in merged_runs.items():
        wl_map: dict[str, dict[str, list[float]]] = {}
        for r in rlist:
            for wl, wobj in (r.get("workloads") or {}).items():
                if not isinstance(wobj, dict):
                    continue
                bucket = wl_map.setdefault(wl, {})
                for mk, val in wobj.items():
                    if isinstance(val, (int, float)) and not isinstance(val, bool):
                        bucket.setdefault(mk, []).append(float(val))
        medians[path_key] = {
            wl: {mk: round(float(statistics.median(vs)), 3) for mk, vs in mdict.items()}
            for wl, mdict in sorted(wl_map.items())
        }
    base["medians"] = medians
    return base


def _run_interleaved_group(
    group_name: str,
    n_pairs: int,
    log_path: Path,
    art_dir: Path,
    make_step_fn,
    merge_fn,
    cur_out_path: Path,
    prev_out_path: Path,
) -> tuple[dict | None, dict | None, dict, list[str]]:
    prev_docs: list[dict] = []
    cur_docs: list[dict] = []
    order: list[str] = []
    total_dur = 0.0
    first_rc = 0
    for idx in range(1, n_pairs + 1):
        for side in ("prev", "cur"):
            order.append(side)
            cmd, env, iter_json = make_step_fn(side, idx)
            if iter_json.exists():
                iter_json.unlink()
            rc, dur = run_cmd_logged(
                cmd, log_path, env=env,
                append=(len(order) > 1),
                header=f"{group_name} [{side} {idx}/{n_pairs}]",
            )
            total_dur = round(total_dur + dur, 2)
            if rc != 0 and first_rc == 0:
                first_rc = rc
            doc = _load_json_if_exists(iter_json) if rc == 0 else None
            if doc is not None:
                (prev_docs if side == "prev" else cur_docs).append(doc)
    cur_merged = merge_fn(cur_docs)
    prev_merged = merge_fn(prev_docs)
    if cur_merged is not None:
        cur_out_path.write_text(json.dumps(cur_merged, indent=2) + "\n", encoding="utf-8")
    if prev_merged is not None:
        prev_out_path.write_text(json.dumps(prev_merged, indent=2) + "\n", encoding="utf-8")
    status_rec = {
        "name": group_name,
        "status": "PASS" if first_rc == 0 else "FAIL",
        "rc": first_rc,
        "duration_s": total_dur,
        "interleaved": True,
        "runs_per_side": n_pairs,
        "log": str(log_path.relative_to(art_dir)),
    }
    return cur_merged, prev_merged, status_rec, order


def compare_metrics_mwu(cur_metrics: dict[str, dict], prev_metrics: dict[str, dict] | None,
                        baselines_path: Path, source_label: str = "prev_release") -> list[dict]:
    rows: list[dict] = []
    base_fallback: dict = {}
    if baselines_path.is_file():
        try:
            base_fallback = json.loads(baselines_path.read_text()).get("metrics", {})
        except (OSError, json.JSONDecodeError):
            base_fallback = {}

    for name, cur in cur_metrics.items():
        cur_samples = [float(x) for x in cur.get("samples", [])]
        if not cur_samples:
            continue
        cur_med = float(statistics.median(cur_samples))
        higher_better = bool(cur.get("higher_is_better", False))
        min_rel = float(cur.get("min_rel_delta", MIN_REL_DELTA))
        min_abs = float(cur.get("min_abs_delta", 0.0))

        prev = (prev_metrics or {}).get(name)
        prev_samples = [float(x) for x in prev.get("samples", [])] if isinstance(prev, dict) else []

        if prev_samples:
            base_med = float(statistics.median(prev_samples))
            abs_delta = cur_med - base_med
            rel_delta = (abs_delta / base_med) if base_med > 0 else (0.0 if abs_delta == 0 else math.copysign(1.0, abs_delta))
            _, p_val = mann_whitney_u(cur_samples, prev_samples)
            worse = (abs_delta < 0) if higher_better else (abs_delta > 0)
            better = (abs_delta > 0) if higher_better else (abs_delta < 0)
            significant = (p_val < MWU_ALPHA and abs(abs_delta) >= min_abs and abs(rel_delta) >= min_rel)
            if worse and significant:
                verdict = "INFO-WORSE" if cur.get("informational") else "REGRESSION"
            elif better and significant:
                verdict = "IMPROVED"
            else:
                verdict = "PASS"
            source = source_label
        elif name.startswith("bench.") and name[6:] in base_fallback:
            bkey = name[6:]
            base_med = float(base_fallback[bkey]["baseline"])
            abs_delta = cur_med - base_med
            rel_delta = (abs_delta / base_med) if base_med > 0 else 0.0
            p_val = None
            limit = max(base_med * float(base_fallback[bkey].get("max_ratio", 1.35)),
                        base_med + float(base_fallback[bkey].get("max_abs_delta", 0.0)))
            info_only = bool(cur.get("informational") or base_fallback[bkey].get("informational"))
            ok_val = (cur_med >= limit if higher_better else cur_med <= limit)
            verdict = "PASS" if ok_val else ("INFO-WORSE" if info_only else "REGRESSION")
            source = "baselines.json"
        else:
            base_med = abs_delta = rel_delta = p_val = None
            verdict = "BASELINE"
            source = "first_release"

        rows.append({
            "metric": name,
            "group": cur.get("group", ""),
            "unit": cur.get("unit", ""),
            "higher_is_better": higher_better,
            "source": source,
            "prev_median": round(base_med, 3) if base_med is not None else None,
            "cur_median": round(cur_med, 3),
            "abs_delta": round(abs_delta, 3) if abs_delta is not None else None,
            "rel_delta_pct": round(rel_delta * 100.0, 2) if rel_delta is not None else None,
            "p_value": round(p_val, 4) if p_val is not None else None,
            "n_prev": len(prev_samples),
            "n_cur": len(cur_samples),
            "verdict": verdict,
            "informational": bool(cur.get("informational")),
        })
    return rows


def run_performance(args: argparse.Namespace, rel_dir: Path, scratch_dir: Path,
                    displays: list[str], prev_summary: dict | None,
                    art_dir: Path | None = None,
                    prev_rel_dir: Path | None = None,
                    dm: DisplayManager | None = None) -> dict:
    print("\n=== Phase: Performance ===", flush=True)
    t0 = time.monotonic()
    art_dir = art_dir or rel_dir
    perf_dir = rel_dir / "perf"
    logs_dir = art_dir / "logs" / "performance"
    perf_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    bench_script = PROJ_DIR / "bench" / "bench.py"
    chrome_script = PROJ_DIR / "bench" / "bench-chrome.py"
    std_script = PROJ_DIR / "bench" / "bench-std.py"
    power_script = PROJ_DIR / "bench" / "bench-power.py"
    if not bench_script.is_file():
        msg = f"missing benchmark suite: {bench_script}"
        log_missing = logs_dir / "bench.log"
        log_missing.write_text(msg + "\n", encoding="utf-8")
        print(f"  [performance] FAIL: {msg}", flush=True)
        return {
            "verdict": "FAIL",
            "duration_s": round(time.monotonic() - t0, 2),
            "comparison_mode": "missing",
            "error": msg,
            "suites": [{"name": "bench", "status": "FAIL", "rc": 2, "duration_s": 0.0,
                        "log": str(log_missing.relative_to(art_dir))}],
            "metrics": {},
            "deltas": [],
            "regressions": [],
        }

    perf_lock = PROJ_DIR / "scripts" / "perf-run.sh"
    lock_prefix = [] if (args.no_perf_lock or not perf_lock.is_file()) else [str(perf_lock)]
    base_env = os.environ.copy()
    base_env["ECEF_TEST_DISPLAYS"] = " ".join(displays)
    base_env["ECEF_TEST_EMACS"] = args.emacs
    _cache_root = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    _elpa_cands = [
        os.path.join(_cache_root, "ecef-test-elpa"),
        os.path.expanduser("~/.cache/ecef-test-elpa"),
    ]
    _elpa_picked = next(
        (d for d in _elpa_cands
         if os.path.isdir(d) and any(Path(d).glob("exwm-*")) and any(p.is_dir() for p in Path(d).glob("exwm-*"))),
        _elpa_cands[0],
    )
    base_env.setdefault("ECEF_TEST_ELPA", _elpa_picked)
    disp0 = displays[0]
    disp1 = displays[1] if len(displays) > 1 else displays[0]

    prev_kind, prev_src = describe_prev_source(args, prev_rel_dir)
    prev_tarball = None
    if prev_kind == "git-tag":
        prev_tarball = git_archive_prev(prev_release_name(args, prev_rel_dir), scratch_dir / "prev-src")
    elif prev_kind == "tarball":
        prev_tarball = Path(prev_src)

    prev_dir: Path | None = None
    prev_build_root: Path | None = None
    prev_build_info: dict = {
        "source": prev_src,
        "tarball": str(prev_tarball) if prev_tarball else None,
        "status": "SKIP", "duration_s": 0.0, "log": None, "error": None,
    }
    try:
        if prev_tarball is not None:
            prev_build_root = pick_prev_build_root(PROJ_DIR, scratch_dir)
            prev_build_root.mkdir(parents=True, exist_ok=True)
            print(f"  [performance] building prev release from {prev_src} (root={prev_build_root})...", flush=True)
            prev_dir, prev_build_info = build_prev_release(
                prev_tarball, prev_build_root, logs_dir / "prev-build.log", art_dir=art_dir,
            )
            prev_build_info["source"] = prev_src

        return _run_performance_body(
            args, rel_dir, scratch_dir, displays, prev_summary, t0,
            art_dir, prev_rel_dir, dm, logs_dir, perf_dir, base_env,
            disp0, disp1, prev_dir, prev_build_info,
        )
    finally:
        if prev_build_root is not None and prev_build_root != scratch_dir:
            shutil.rmtree(prev_build_root, ignore_errors=True)


def _run_performance_body(
    args: argparse.Namespace, rel_dir: Path, scratch_dir: Path,
    displays: list[str], prev_summary: dict | None, t0: float,
    art_dir: Path, prev_rel_dir: Path | None, dm: DisplayManager | None,
    logs_dir: Path, perf_dir: Path, base_env: dict[str, str],
    disp0: str, disp1: str, prev_dir: Path | None, prev_build_info: dict,
) -> dict:
    bench_script = PROJ_DIR / "bench" / "bench.py"
    chrome_script = PROJ_DIR / "bench" / "bench-chrome.py"
    std_script = PROJ_DIR / "bench" / "bench-std.py"
    power_script = PROJ_DIR / "bench" / "bench-power.py"
    perf_run = PROJ_DIR / "scripts" / "perf-run.sh"
    lock_prefix = [] if getattr(args, "no_perf_lock", False) else ["sh", str(perf_run)]

    suites_status: list[dict] = []
    bench_doc = chrome_doc = std_doc = power_doc = None
    prev_bench_doc = prev_chrome_doc = prev_std_doc = prev_power_doc = None
    interleaving_orders: dict[str, list[str]] = {}
    iter_dir = scratch_dir / "performance-runs"
    iter_dir.mkdir(parents=True, exist_ok=True)
    h2h_enabled = bool(getattr(args, "head_to_head", False))

    fs_sym: dict | None = None
    if prev_dir is not None:
        fs_sym, fs_fail = evaluate_ab_fs_symmetry(PROJ_DIR, prev_dir, args.profile)
        prev_build_info["fs_symmetry"] = fs_sym
        print(
            f"  [performance] A/B paths: cur={fs_sym['cur_path']} ({fs_sym['cur_fstype']}) "
            f"vs prev={fs_sym['prev_path']} ({fs_sym['prev_fstype']}) "
            f"symmetric={fs_sym['symmetric']}",
            flush=True,
        )
        if fs_fail is not None:
            print(f"  [performance] FAIL: {fs_fail['detail']}", flush=True)
            suites_status.append(fs_fail)
            return {
                "verdict": "FAIL",
                "duration_s": round(time.monotonic() - t0, 2),
                "comparison_mode": "interleaved",
                "prev_build": prev_build_info,
                "fs_symmetry": fs_sym,
                "interleaving": None,
                "suites": suites_status,
                "metrics": {},
                "prev_interleaved_metrics": None,
                "deltas": [],
                "interleaved_deltas": None,
                "stored_deltas": [],
                "regressions": ["ab-fs-symmetry"],
                "informational_worse": [],
                "head_to_head": None,
                "chrome_comparison": None,
                "std_medians": None,
                "power_medians": None,
            }
        prev_bench_script = prev_dir / "bench" / "bench.py"
        if not prev_bench_script.is_file():
            shutil.copytree(PROJ_DIR / "bench", prev_dir / "bench", dirs_exist_ok=True)

        # 1. bench/bench.py (interleaved ABAB)
        bench_pairs = 2 if args.profile == "smoke" else PERF_INTERLEAVED_RUNS
        bench_idle = 2.0 if args.profile == "smoke" else 5.0
        print(f"  [performance] bench.py interleaved ABAB (pairs={bench_pairs})...", flush=True)

        def _bench_step(side: str, idx: int):
            ecef_path = prev_dir if side == "prev" else PROJ_DIR
            script = prev_bench_script if side == "prev" else bench_script
            out_json = iter_dir / f"bench-{side}-{idx}.json"
            engines = ["ecef"] if (side == "prev" or args.profile == "smoke") else ["ecef", "chrome"]
            cmd = [
                *lock_prefix, "python3", str(script),
                "--engines", *engines, "--runs", "1",
                "--idle-secs", str(bench_idle), "--display", disp0,
                "--emacs", args.emacs, "--ecef-dir", str(ecef_path),
                "--no-history", "--out", str(out_json),
            ]
            return cmd, base_env, out_json

        if dm is not None:
            dm.start_x(disp0, "1280x1024x24")
        try:
            bench_doc, prev_bench_doc, st_b, ord_b = _run_interleaved_group(
                "bench", bench_pairs, logs_dir / "bench.log", art_dir,
                _bench_step, _merge_bench_docs,
                perf_dir / "bench-results.json", perf_dir / "bench-results-prev.json",
            )
        finally:
            if dm is not None:
                dm.stop_x(disp0)
        suites_status.append(st_b)
        interleaving_orders["bench"] = ord_b

        # 2. bench/bench-chrome.py (dual mode ABAB)
        if chrome_script.is_file():
            chrome_pairs = 1 if args.profile == "smoke" else PERF_INTERLEAVED_RUNS
            print(f"  [performance] bench-chrome-dual interleaved ABAB (pairs={chrome_pairs})...", flush=True)

            def _chrome_step(side: str, idx: int):
                ecef_path = prev_dir if side == "prev" else PROJ_DIR
                out_json = iter_dir / f"chrome-{side}-{idx}.json"
                browsers = "ecef" if (side == "prev" or args.profile == "smoke") else "ecef,chrome"
                cmd = [
                    *lock_prefix, "python3", str(chrome_script),
                    "--runs", "1", "--display", disp0,
                    "--mode", "both", "--browsers", browsers,
                    "--exwm-dir", base_env["ECEF_TEST_ELPA"],
                    "--emacs", args.emacs, "--ecef-dir", str(ecef_path),
                    "--out-dir", str(scratch_dir / "performance-chrome"),
                    "--scorecard", "", "--json-out", str(out_json),
                ]
                if args.profile == "smoke":
                    cmd.extend(["--idle-secs", "3", "--video-secs", "3"])
                return cmd, base_env, out_json

            if dm is not None:
                dm.start_x(disp0, "1280x1024x24")
            try:
                chrome_doc, prev_chrome_doc, st_c, ord_c = _run_interleaved_group(
                    "bench-chrome-dual", chrome_pairs, logs_dir / "bench-chrome.log", art_dir,
                    _chrome_step, _merge_chrome_docs,
                    perf_dir / "bench-chrome.json", perf_dir / "bench-chrome-prev.json",
                )
            finally:
                if dm is not None:
                    dm.stop_x(disp0)
            if chrome_doc is not None and (perf_dir / "bench-chrome.json").is_file():
                run_cmd_logged(
                    ["python3", str(chrome_script),
                     "--from-json", str(perf_dir / "bench-chrome.json"),
                     "--scorecard", str(perf_dir / "scorecard.md")],
                    logs_dir / "bench-chrome.log", env=base_env, append=True, header="render scorecard",
                )
            suites_status.append(st_c)
            interleaving_orders["bench-chrome-dual"] = ord_c

        # 3. bench/bench-std.py (ABAB)
        if std_script.is_file():
            std_pairs = 1 if args.profile == "smoke" else PERF_INTERLEAVED_RUNS
            print(f"  [performance] bench-std interleaved ABAB (pairs={std_pairs})...", flush=True)

            def _std_step(side: str, idx: int):
                ecef_path = prev_dir if side == "prev" else PROJ_DIR
                out_json = iter_dir / f"std-{side}-{idx}.json"
                cmd = [
                    *lock_prefix, "python3", str(std_script),
                    "--runs", "1", "--display", disp1,
                    "--exwm-dir", base_env["ECEF_TEST_ELPA"],
                    "--emacs", args.emacs, "--ecef-dir", str(ecef_path),
                    "--out-dir", str(scratch_dir / "performance-std"),
                    "--scorecard", "", "--history", "",
                    "--json-out", str(out_json),
                ]
                if args.profile == "smoke":
                    cmd.extend([
                        "--mode", "reparent", "--browsers", "ecef",
                        "--suites", "speedometer3",
                        "--speedometer-iterations", "1",
                        "--speedometer-suites", "TodoMVC-JavaScript-ES5",
                    ])
                else:
                    browsers = "ecef" if side == "prev" else "ecef,chrome"
                    cmd.extend(["--mode", "both", "--browsers", browsers, "--profile", "standard"])
                return cmd, base_env, out_json

            if dm is not None:
                dm.start_x(disp1, "1280x1024x24")
            try:
                std_doc, prev_std_doc, st_s, ord_s = _run_interleaved_group(
                    "bench-std", std_pairs, logs_dir / "bench-std.log", art_dir,
                    _std_step, _merge_std_docs,
                    perf_dir / "bench-std.json", perf_dir / "bench-std-prev.json",
                )
            finally:
                if dm is not None:
                    dm.stop_x(disp1)
            suites_status.append(st_s)
            interleaving_orders["bench-std"] = ord_s

        # 4. bench/bench-power.py (ABAB)
        if power_script.is_file():
            power_pairs = 1 if args.profile == "smoke" else PERF_INTERLEAVED_RUNS
            print(f"  [performance] bench-power interleaved ABAB (pairs={power_pairs})...", flush=True)

            def _power_step(side: str, idx: int):
                ecef_path = prev_dir if side == "prev" else PROJ_DIR
                out_json = iter_dir / f"power-{side}-{idx}.json"
                cmd = [
                    *lock_prefix, "python3", str(power_script),
                    "--runs", "1", "--display", disp1,
                    "--emacs", args.emacs, "--ecef-dir", str(ecef_path),
                    "--out-dir", str(scratch_dir / "performance-power"),
                    "--json", str(out_json),
                ]
                if args.profile == "smoke":
                    cmd.extend(["--duration", "2", "--warmup", "1", "--only", "gpu"])
                else:
                    cmd.extend(["--duration", "5"])
                return cmd, base_env, out_json

            if dm is not None:
                dm.start_x(disp1, "3840x2160x24")
            try:
                power_doc, prev_power_doc, st_p, ord_p = _run_interleaved_group(
                    "bench-power", power_pairs, logs_dir / "bench-power.log", art_dir,
                    _power_step, _merge_power_docs,
                    perf_dir / "bench-power.json", perf_dir / "bench-power-prev.json",
                )
            finally:
                if dm is not None:
                    dm.stop_x(disp1)
            suites_status.append(st_p)
            interleaving_orders["bench-power"] = ord_p
    else:
        # Fallback / live head-to-head mode
        bench_runs = (5 if h2h_enabled else (2 if args.profile == "smoke" else PERF_FALLBACK_RUNS))
        bench_idle = 3.0 if args.profile == "smoke" else 5.0
        bench_out = perf_dir / "bench-results.json"
        log_bench = logs_dir / "bench.log"
        if h2h_enabled:
            engines = ["ecef", "chrome"]
            bench_cmd = [
                *lock_prefix, "python3", str(bench_script),
                "--head-to-head", "--no-fail",
                "--engines", *engines,
                "--runs", str(bench_runs),
                "--idle-secs", str(bench_idle),
                "--display", disp0,
                "--emacs", args.emacs,
                "--no-history",
                "--out", str(bench_out),
            ]
            print(f"  [performance] bench.py --head-to-head ({' vs '.join(engines)}, runs={bench_runs})...", flush=True)
        else:
            engines = ["ecef"] if args.profile == "smoke" else ["ecef", "chrome"]
            bench_cmd = [
                *lock_prefix, "python3", str(bench_script),
                "--engines", *engines,
                "--runs", str(bench_runs),
                "--idle-secs", str(bench_idle),
                "--display", disp0,
                "--emacs", args.emacs,
                "--no-history",
                "--out", str(bench_out),
            ]
            print(f"  [performance] bench.py (engines={','.join(engines)}, runs={bench_runs})...", flush=True)

        if dm is not None:
            dm.start_x(disp0, "1280x1024x24")
        try:
            rc_b, dur_b = run_cmd_logged(bench_cmd, log_bench, env=base_env)
            bench_doc = _load_json_if_exists(bench_out)
            suites_status.append({
                "name": "bench", "status": "PASS" if rc_b == 0 else "FAIL",
                "rc": rc_b, "duration_s": dur_b, "interleaved": h2h_enabled,
                "runs_per_side": bench_runs, "log": str(log_bench.relative_to(art_dir)),
            })

            if chrome_script.is_file():
                chrome_json = perf_dir / "bench-chrome.json"
                chrome_runs = 1 if args.profile == "smoke" else PERF_FALLBACK_RUNS
                chrome_browsers = "ecef" if args.profile == "smoke" else "ecef,chrome"
                chrome_cmd = [
                    *lock_prefix, "python3", str(chrome_script),
                    "--runs", str(chrome_runs), "--display", disp0,
                    "--mode", "both", "--browsers", chrome_browsers,
                    "--exwm-dir", base_env["ECEF_TEST_ELPA"],
                    "--emacs", args.emacs, "--ecef-dir", str(PROJ_DIR),
                    "--out-dir", str(scratch_dir / "performance-chrome"),
                    "--scorecard", str(perf_dir / "scorecard.md"),
                    "--json-out", str(chrome_json),
                ]
                if args.profile == "smoke":
                    chrome_cmd.extend(["--idle-secs", "3", "--video-secs", "3"])
                log_chrome = logs_dir / "bench-chrome.log"
                print(f"  [performance] bench-chrome-dual (runs={chrome_runs})...", flush=True)
                rc_c, dur_c = run_cmd_logged(chrome_cmd, log_chrome, env=base_env)
                chrome_doc = _load_json_if_exists(chrome_json)
                suites_status.append({
                    "name": "bench-chrome-dual", "status": "PASS" if rc_c == 0 else "FAIL",
                    "rc": rc_c, "duration_s": dur_c, "interleaved": False,
                    "runs_per_side": chrome_runs, "log": str(log_chrome.relative_to(art_dir)),
                })

            if std_script.is_file():
                if disp1 != disp0 and dm is not None:
                    dm.start_x(disp1, "1280x1024x24")
                std_json = perf_dir / "bench-std.json"
                std_runs = 1 if args.profile == "smoke" else PERF_FALLBACK_RUNS
                std_cmd = [
                    *lock_prefix, "python3", str(std_script),
                    "--runs", str(std_runs), "--display", disp1,
                    "--exwm-dir", base_env["ECEF_TEST_ELPA"],
                    "--emacs", args.emacs, "--ecef-dir", str(PROJ_DIR),
                    "--out-dir", str(scratch_dir / "performance-std"),
                    "--scorecard", str(perf_dir / "scorecard.md"),
                    "--history", str(perf_dir / "std-history.jsonl"),
                    "--json-out", str(std_json),
                ]
                if args.profile == "smoke":
                    std_cmd.extend([
                        "--mode", "reparent", "--browsers", "ecef",
                        "--suites", "speedometer3",
                        "--speedometer-iterations", "1",
                        "--speedometer-suites", "TodoMVC-JavaScript-ES5",
                    ])
                else:
                    std_cmd.extend(["--mode", "both", "--profile", "standard"])
                log_std = logs_dir / "bench-std.log"
                print(f"  [performance] bench-std (runs={std_runs})...", flush=True)
                rc_s, dur_s = run_cmd_logged(std_cmd, log_std, env=base_env)
                std_doc = _load_json_if_exists(std_json)
                suites_status.append({
                    "name": "bench-std", "status": "PASS" if rc_s == 0 else "FAIL",
                    "rc": rc_s, "duration_s": dur_s, "interleaved": False,
                    "runs_per_side": std_runs, "log": str(log_std.relative_to(art_dir)),
                })
        finally:
            if dm is not None:
                dm.stop_x(disp0)
                if disp1 != disp0:
                    dm.stop_x(disp1)

        if power_script.is_file():
            power_json = perf_dir / "bench-power.json"
            power_runs = 1 if args.profile == "smoke" else PERF_FALLBACK_RUNS
            power_cmd = [
                *lock_prefix, "python3", str(power_script),
                "--runs", str(power_runs), "--display", disp1,
                "--emacs", args.emacs, "--ecef-dir", str(PROJ_DIR),
                "--out-dir", str(scratch_dir / "performance-power"),
                "--json", str(power_json),
            ]
            if args.profile == "smoke":
                power_cmd.extend(["--duration", "2", "--warmup", "1", "--only", "gpu"])
            else:
                power_cmd.extend(["--duration", "5"])
            log_power = logs_dir / "bench-power.log"
            print(f"  [performance] bench-power (runs={power_runs})...", flush=True)
            rc_p, dur_p = run_cmd_logged(power_cmd, log_power, env=base_env)
            power_doc = _load_json_if_exists(power_json)
            suites_status.append({
                "name": "bench-power", "status": "PASS" if rc_p == 0 else "FAIL",
                "rc": rc_p, "duration_s": dur_p, "interleaved": False,
                "runs_per_side": power_runs, "log": str(log_power.relative_to(art_dir)),
            })

    cur_metrics = _collect_perf_metrics(bench_doc, chrome_doc, std_doc, power_doc)
    prev_stored_metrics = (prev_summary.get("phases") or {}).get("performance", {}).get("metrics") if prev_summary else None
    prev_interleaved_metrics = None
    interleaved_deltas = None
    if prev_dir is not None:
        prev_interleaved_metrics = _collect_perf_metrics(
            prev_bench_doc, prev_chrome_doc, prev_std_doc, prev_power_doc,
        )
        interleaved_deltas = compare_metrics_mwu(
            cur_metrics, prev_interleaved_metrics, SCRIPT_DIR / "baselines.json", "interleaved_prev",
        )
    stored_deltas = None
    if prev_stored_metrics or prev_dir is None:
        stored_deltas = compare_metrics_mwu(
            cur_metrics, prev_stored_metrics, SCRIPT_DIR / "baselines.json", "prev_release",
        )

    if interleaved_deltas is not None:
        comparison_mode = "interleaved"
        deltas = interleaved_deltas
    elif h2h_enabled and bench_doc and bench_doc.get("head_to_head"):
        comparison_mode = "head_to_head"
        deltas = stored_deltas or []
    else:
        comparison_mode = "stored" if prev_stored_metrics else "baseline"
        deltas = stored_deltas or []

    h2h_doc = bench_doc.get("head_to_head") if isinstance(bench_doc, dict) else None
    h2h_regs = list((h2h_doc or {}).get("regressions") or [])
    regressions = [d["metric"] for d in deltas if d["verdict"] == "REGRESSION"]
    if h2h_enabled and h2h_regs:
        for hr in h2h_regs:
            if f"h2h.{hr}" not in regressions:
                regressions.append(f"h2h.{hr}")
    informational_worse = [d["metric"] for d in deltas if d["verdict"] == "INFO-WORSE"]
    suites_ok = all(s["status"] == "PASS" for s in suites_status)
    verdict = "PASS" if (suites_ok and not regressions) else "FAIL"
    chrome_vs = None
    if chrome_doc:
        chrome_vs = {
            "ecef_reparent": chrome_doc.get("ecef_reparent_median"),
            "ecef_exwm": chrome_doc.get("ecef_exwm_median"),
            "chrome": chrome_doc.get("chrome_median"),
        }

    print(f"  [performance] Verdict: {verdict} (mode={comparison_mode}, {len(deltas)} metrics, "
          f"{len(regressions)} regressions, {time.monotonic() - t0:.1f}s)", flush=True)
    return {
        "verdict": verdict,
        "duration_s": round(time.monotonic() - t0, 2),
        "comparison_mode": comparison_mode,
        "prev_build": prev_build_info,
        "fs_symmetry": fs_sym,
        "interleaving": interleaving_orders if interleaving_orders else None,
        "suites": suites_status,
        "metrics": cur_metrics,
        "prev_interleaved_metrics": prev_interleaved_metrics,
        "deltas": deltas,
        "interleaved_deltas": interleaved_deltas,
        "stored_deltas": stored_deltas,
        "regressions": regressions,
        "informational_worse": informational_worse,
        "head_to_head": h2h_doc,
        "chrome_comparison": chrome_vs,
        "std_medians": std_doc.get("medians") if std_doc else None,
        "power_medians": power_doc.get("medians") if power_doc else None,
    }


# ---------------------------------------------------------------------------
# Soak & stability + Resource CSV/SVG
# ---------------------------------------------------------------------------

def _find_pids_by_env_substr(marker: str) -> list[int]:
    marker_b = marker.encode()
    roots: list[int] = []
    ppid_children: dict[int, list[int]] = {}
    comms: dict[int, str] = {}
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        try:
            raw_stat = Path(f"/proc/{pid}/stat").read_text(errors="replace")
            rparen = raw_stat.rfind(")")
            if rparen != -1:
                fields = raw_stat[rparen + 2:].split()
                if len(fields) >= 2 and fields[0] not in ("Z", "X"):
                    ppid_children.setdefault(int(fields[1]), []).append(pid)
            with open(f"/proc/{pid}/comm", "rb") as cf:
                comm = cf.read().decode(errors="replace").strip()
            comms[pid] = comm
            with open(f"/proc/{pid}/environ", "rb") as f:
                data = f.read()
            if marker_b in data and any(k in comm for k in ("emacs", "ecef-host", "ecef-helper")):
                roots.append(pid)
        except OSError:
            continue
    seen = set(roots)
    q = [p for p in roots if "ecef-host" in comms.get(p, "")]
    while q:
        cur = q.pop()
        for ch in ppid_children.get(cur, ()):
            if ch not in seen:
                seen.add(ch)
                roots.append(ch)
                q.append(ch)
    return roots


def _read_pid_metrics(pid: int) -> tuple[int, int, int, int, int]:
    rss_kb = pss_kb = fds = memfd = cpu_ticks = 0
    try:
        st = Path(f"/proc/{pid}/status").read_text(errors="replace")
        m = re.search(r"^VmRSS:\s+(\d+)", st, re.M)
        if m:
            rss_kb = int(m.group(1))
    except OSError:
        pass
    try:
        sr = Path(f"/proc/{pid}/smaps_rollup").read_text(errors="replace")
        anon = re.search(r"^Pss_Anon:\s+(\d+)", sr, re.M)
        shmem = re.search(r"^Pss_Shmem:\s+(\d+)", sr, re.M)
        m = re.search(r"^Pss:\s+(\d+)", sr, re.M)
        if anon:
            pss_kb = int(anon.group(1)) + (int(shmem.group(1)) if shmem else 0)
        elif m:
            pss_kb = int(m.group(1))
    except OSError:
        pss_kb = rss_kb
    try:
        fd_entries = os.listdir(f"/proc/{pid}/fd")
        for fe in fd_entries:
            try:
                tgt = os.readlink(f"/proc/{pid}/fd/{fe}")
                if "/dev/shm/.org.chromium.Chromium." in tgt:
                    continue
                fds += 1
                if "memfd:" in tgt:
                    memfd += 1
            except OSError:
                pass
    except OSError:
        pass
    try:
        raw = Path(f"/proc/{pid}/stat").read_text(errors="replace")
        rparen = raw.rfind(")")
        if rparen != -1:
            fields = raw[rparen + 2:].split()
            cpu_ticks = int(fields[11]) + int(fields[12])
    except (OSError, IndexError, ValueError):
        pass
    return rss_kb, pss_kb, fds, memfd, cpu_ticks


def _is_web_pid(pid: int) -> bool:
    try:
        comm = Path(f"/proc/{pid}/comm").read_text(errors="replace").strip()
        cmdline = Path(f"/proc/{pid}/cmdline").read_text(errors="replace")
        if "ecef-helper" in comm or "ecef-helper" in cmdline:
            return "--type=renderer" in cmdline
        return False
    except OSError:
        return False


def _soak_warmup(n: int) -> int:
    return min(max(1, int(n * 0.25)), max(0, n - 2))


def _persistent_web_pids(el_rows: list[dict]) -> set[int] | None:
    if not el_rows or not all("web_each" in r for r in el_rows):
        return None
    steady = el_rows[_soak_warmup(len(el_rows)):] if len(el_rows) >= 3 else el_rows
    sets = [{int(e[0]) for e in r["web_each"]} for r in steady]
    return set.intersection(*sets) if sets else set()


class ResourceSampler:
    def __init__(self, marker: str, interval_s: float) -> None:
        self.marker = marker
        self.interval_s = max(2.0, interval_s)
        self.samples: list[dict] = []
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._thread.join(timeout=5)

    def _run(self) -> None:
        t0 = time.monotonic()
        prev_ticks: dict[int, int] = {}
        prev_t = t0
        while not self._stop.is_set():
            now = time.monotonic()
            wall_ts = time.time()
            pids = _find_pids_by_env_substr(self.marker)
            if len(pids) >= 2 or (pids and prev_ticks):
                tot_rss = tot_pss = tot_fds = tot_memfd = 0
                cur_ticks: dict[int, int] = {}
                web_pss: dict[int, int] = {}
                for pid in pids:
                    r, p, fd, mf, ticks = _read_pid_metrics(pid)
                    tot_rss += r
                    tot_pss += p
                    tot_fds += fd
                    tot_memfd += mf
                    cur_ticks[pid] = ticks
                    if _is_web_pid(pid):
                        web_pss[pid] = p
                dt = max(0.1, now - prev_t)
                if prev_ticks:
                    delta_ticks = sum(
                        max(0, t - prev_ticks[pid]) if pid in prev_ticks else t
                        for pid, t in cur_ticks.items()
                    )
                    cpu_pct: float | None = round((delta_ticks / (CLK_TCK * dt)) * 100.0, 2)
                else:
                    cpu_pct = None
                prev_ticks = cur_ticks
                prev_t = now
                self.samples.append({
                    "t_sec": round(now - t0, 1),
                    "wall_ts": round(wall_ts, 3),
                    "rss_mb": round(tot_rss / 1024.0, 2),
                    "pss_mb": round(tot_pss / 1024.0, 2),
                    "fds": tot_fds,
                    "memfd": tot_memfd,
                    "cpu_pct": cpu_pct,
                    "web_pss_kb": web_pss,
                })
                self._stop.wait(self.interval_s)
            else:
                self._stop.wait(min(1.0, self.interval_s))


def merge_soak_samples(soak_jsonl: Path, bg_samples: list[dict]) -> list[dict]:
    el_rows: list[dict] = []
    if soak_jsonl.is_file():
        for line in soak_jsonl.read_text(errors="replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                el_rows.append(json.loads(line))
            except json.JSONDecodeError:
                pass

    merged: list[dict] = []
    if el_rows:
        use_wall = bool(bg_samples) and all("wall_ts" in b for b in bg_samples)
        persistent = _persistent_web_pids(el_rows)
        for r in el_rows:
            t_s = float(r.get("t", 0))
            if persistent is None:
                web_rss, web_fd = r.get("web_rss", 0), r.get("web_fd", 0)
            else:
                web_rss = sum(e[2] for e in r["web_each"] if int(e[0]) in persistent)
                web_fd = sum(e[1] for e in r["web_each"] if int(e[0]) in persistent)
            rss_mb = round((r.get("emacs_rss", 0) + r.get("host_rss", 0) + web_rss) / 1024.0, 2)
            fds = int(r.get("emacs_fd", 0) + r.get("host_fd", 0) + web_fd)
            memfd = int(r.get("memfd", 0))
            if bg_samples and use_wall and "wall_ts" in r:
                nearest = min(bg_samples, key=lambda b: abs(b["wall_ts"] - float(r["wall_ts"])))
            elif bg_samples:
                nearest = min(bg_samples, key=lambda b: abs(b["t_sec"] - t_s))
            else:
                nearest = None
            pss_mb = nearest["pss_mb"] if nearest else rss_mb
            if nearest and persistent is not None and "web_pss_kb" in nearest:
                transient = sum(v for pid, v in nearest["web_pss_kb"].items() if pid not in persistent)
                pss_mb = round(pss_mb - transient / 1024.0, 2)
            merged.append({
                "t_sec": round(t_s, 1),
                "rss_mb": rss_mb,
                "pss_mb": pss_mb,
                "web_procs": r.get("web_procs"),
                "fds": fds,
                "memfd": memfd,
                "x_res": int(r.get("x_res", 0)),
                "cpu_pct": nearest.get("cpu_pct") if nearest else None,
            })
    else:
        for b in bg_samples:
            merged.append({
                "t_sec": b["t_sec"],
                "rss_mb": b["rss_mb"],
                "pss_mb": b["pss_mb"],
                "fds": b["fds"],
                "memfd": b["memfd"],
                "x_res": 0,
                "cpu_pct": b.get("cpu_pct"),
            })
    return merged


def _fit_slope(vals: list[float]) -> float:
    m = len(vals)
    mx = (m - 1) / 2.0
    my = sum(vals) / m
    den = sum((i - mx) ** 2 for i in range(m))
    return sum((i - mx) * (y - my) for i, y in enumerate(vals)) / den if den > 0 else 0.0


def _median(vals: list[float]) -> float:
    s = sorted(vals)
    k = len(s)
    return s[k // 2] if k % 2 else (s[k // 2 - 1] + s[k // 2]) / 2.0


def _theil_sen_slope(vals: list[float]) -> float:
    """Return the Theil-Sen median pairwise slope of vals per sample.

    WHY: Ordinary least squares on the soak tail has a 0% breakdown point, so a
    single transient V8/GC allocation spike at the final sample (highest
    leverage point) can fail the 5% tail check even when memory is flat.
    Theil-Sen has a ~29.3% breakdown point while preserving exact sensitivity
    to sustained linear, staircase, and late-starting leaks.
    """
    m = len(vals)
    if m < 2:
        return 0.0
    slopes = [
        (vals[j] - vals[i]) / (j - i)
        for i in range(m - 1)
        for j in range(i + 1, m)
    ]
    return _median(slopes)


def plateau_growth(warm: list[float], steady: list[float], max_pct: float, min_abs: float) -> dict:
    n = len(steady)
    q = max(1, n // 4)
    early = list(warm) + list(steady[:q])
    ref = max(_median(early[max(0, i - 1):i + 2]) for i in range(len(early)))
    final = _median(steady[n - q:])
    tail = steady[n // 2:]
    tail_delta = _theil_sen_slope(tail) * (n - 1) if len(tail) >= 2 else 0.0
    growth = final - ref
    limit_abs = max(min_abs, (max_pct / 100.0) * max(ref, 1.0))
    return {"ref": ref, "final": final, "growth": growth, "tail_delta": tail_delta,
            "limit_abs": limit_abs, "ok": growth <= limit_abs and tail_delta <= limit_abs}


def evaluate_resource_growth(rows: list[dict]) -> list[dict]:
    memory_keys = ("rss_mb", "pss_mb")
    specs = [
        ("rss_mb", "RSS (MB)", 8.0),
        ("pss_mb", "PSS anon+shmem (MB)", 8.0),
        ("fds", "Open FDs", 6.0),
        ("memfd", "memfd", 4.0),
        ("x_res", "X Resources", 5.0),
        ("cpu_pct", "CPU (%)", 5.0),
    ]
    n = len(rows)
    steady = rows[_soak_warmup(n):] if n >= 3 else rows
    checks: list[dict] = []
    for key, label, min_abs in specs:
        vals = [float(r[key]) for r in steady if r.get(key) is not None]
        m = len(vals)
        if m < 2:
            checks.append({
                "key": key, "label": label, "y0": vals[0] if vals else 0.0,
                "y1": vals[-1] if vals else 0.0, "delta": 0.0, "growth_pct": 0.0,
                "ok": True, "n": m,
            })
            continue
        if key in memory_keys:
            warm = [float(r[key]) for r in rows[:n - len(steady)] if r.get(key) is not None]
            g = plateau_growth(warm, vals, SOAK_MAX_GROWTH_PCT, min_abs)
            ref = g["ref"]
            checks.append({
                "key": key, "label": label, "y0": round(ref, 2), "y1": round(g["final"], 2),
                "delta": round(g["growth"], 2),
                "growth_pct": round(100.0 * g["growth"] / ref, 2) if ref > 0 else 0.0,
                "tail_delta": round(g["tail_delta"], 2),
                "limit_abs": round(g["limit_abs"], 2), "ok": g["ok"], "n": m,
            })
            continue
        mx = (m - 1) / 2.0
        my = sum(vals) / m
        slope = _fit_slope(vals)
        y0 = my + slope * (0.0 - mx)
        y1 = my + slope * ((m - 1) - mx)
        delta = y1 - y0
        base = max(y0, 0.0)
        pct = (100.0 * delta / base) if base > 0 else (100.0 if y1 > 0 else 0.0)
        limit_abs = max(min_abs, (SOAK_MAX_GROWTH_PCT / 100.0) * max(base, 1.0))
        checks.append({
            "key": key, "label": label, "y0": round(y0, 2), "y1": round(y1, 2),
            "delta": round(delta, 2), "growth_pct": round(pct, 2),
            "limit_abs": round(limit_abs, 2), "ok": (delta <= limit_abs), "n": m,
        })
    return checks


def write_soak_csv(path: Path, rows: list[dict]) -> None:
    cols = ["t_sec", "rss_mb", "pss_mb", "fds", "memfd", "x_res", "cpu_pct", "web_procs"]
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=cols)
        w.writeheader()
        for r in rows:
            w.writerow({c: ("" if r.get(c) is None else r.get(c, 0)) for c in cols})


def render_soak_svg(path: Path, rows: list[dict], checks: list[dict]) -> str:
    cols_n, rows_n = 2, 3
    pw, ph = 420, 150
    pad_x, pad_y = 20, 16
    w = cols_n * pw + (cols_n + 1) * pad_x
    h = rows_n * ph + (rows_n + 1) * pad_y + 32

    check_by_key = {c["key"]: c for c in checks}
    ts = [float(r.get("t_sec", 0.0)) for r in rows] or [0.0, 1.0]
    t_min, t_max = min(ts), max(ts)
    if t_max <= t_min:
        t_max = t_min + 1.0

    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
        f'style="font-family:ui-monospace,SFMono-Regular,Menlo,monospace;background:#ffffff;border:1px solid #e2e8f0;border-radius:8px">',
        f'<text x="{pad_x}" y="22" font-size="14" font-weight="700" fill="#0f172a">'
        f'ecef Soak Resource Curves ({len(rows)} samples, {t_max:.0f}s)</text>',
    ]

    panels = [
        ("rss_mb", "RSS (MB)", "#2563eb"),
        ("pss_mb", "PSS anon+shmem (MB)", "#0891b2"),
        ("fds", "Open FDs", "#7c3aed"),
        ("memfd", "memfd Count", "#db2777"),
        ("x_res", "X Resources", "#ea580c"),
        ("cpu_pct", "CPU (%)", "#ca8a04"),
    ]

    for idx, (key, title, color) in enumerate(panels):
        col = idx % cols_n
        row = idx // cols_n
        ox = pad_x + col * (pw + pad_x)
        oy = 32 + pad_y + row * (ph + pad_y)
        gx, gy, gw, gh = ox + 46, oy + 26, pw - 60, ph - 48

        pts_data = [(t_v, float(r[key])) for t_v, r in zip(ts, rows) if r.get(key) is not None]
        vals = [y for _, y in pts_data] or [0.0]
        vmin, vmax = min(vals), max(vals)
        if vmax <= vmin:
            vmax = vmin + 1.0
        span = vmax - vmin
        ymin = max(0.0, vmin - span * 0.1)
        ymax = vmax + span * 0.15

        chk = check_by_key.get(key, {})
        ok = chk.get("ok", True)
        badge_col = "#16a34a" if ok else "#dc2626"
        badge_txt = f"{chk.get('growth_pct', 0.0):+.1f}% {'PASS' if ok else 'FAIL'}"

        parts.append(f'<rect x="{ox}" y="{oy}" width="{pw}" height="{ph}" rx="6" fill="#f8fafc" stroke="#e2e8f0"/>')
        parts.append(f'<text x="{ox + 10}" y="{oy + 17}" font-size="11" font-weight="700" fill="#1e293b">{html.escape(title)}</text>')
        parts.append(f'<text x="{ox + pw - 10}" y="{oy + 17}" text-anchor="end" font-size="10" font-weight="700" fill="{badge_col}">{html.escape(badge_txt)}</text>')
        parts.append(f'<rect x="{gx}" y="{gy}" width="{gw}" height="{gh}" fill="#ffffff" stroke="#cbd5e1"/>')
        parts.append(f'<text x="{gx - 4}" y="{gy + 8}" text-anchor="end" font-size="9" fill="#64748b">{ymax:.1f}</text>')
        parts.append(f'<text x="{gx - 4}" y="{gy + gh}" text-anchor="end" font-size="9" fill="#64748b">{ymin:.1f}</text>')
        parts.append(f'<text x="{gx}" y="{gy + gh + 12}" font-size="9" fill="#64748b">0s</text>')
        parts.append(f'<text x="{gx + gw}" y="{gy + gh + 12}" text-anchor="end" font-size="9" fill="#64748b">{t_max:.0f}s</text>')

        if len(pts_data) >= 2:
            pts = []
            for t_v, y_v in pts_data:
                px = gx + ((t_v - t_min) / (t_max - t_min)) * gw
                py = gy + gh - ((y_v - ymin) / max(1e-6, ymax - ymin)) * gh
                pts.append(f"{px:.1f},{py:.1f}")
            parts.append(f'<polyline fill="none" stroke="{color}" stroke-width="2" points="{" ".join(pts)}"/>')

    parts.append("</svg>")
    svg_text = "\n".join(parts) + "\n"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(svg_text, encoding="utf-8")
    return svg_text


def run_soak(args: argparse.Namespace, rel_dir: Path, scratch_dir: Path,
             dm: DisplayManager, art_dir: Path | None = None) -> dict:
    print("\n=== Phase: Soak & stability ===", flush=True)
    t0 = time.monotonic()
    art_dir = art_dir or rel_dir
    logs_dir = art_dir / "logs" / "soak"
    logs_dir.mkdir(parents=True, exist_ok=True)
    cfg = profile_config(args.profile)
    disp = dm.pick_display()
    backtraces: list[str] = []
    soak_raw_skips: list[dict] = []

    def _run_x11_soak(mode_tag: str, wm_mode: str, minutes: float,
                      sample_s: float, csv_name: str, svg_name: str) -> dict:
        s_out = scratch_dir / f"soak-{mode_tag}"
        s_out.mkdir(parents=True, exist_ok=True)
        s_log = logs_dir / f"soak-{mode_tag}.log"
        if not display_active(disp):
            dm.start_x(disp, "1280x1024x24")
        s_env = os.environ.copy()
        s_env["ECEF_TEST_DISPLAY"] = disp
        s_env["ECEF_TEST_OUT_DIR"] = str(s_out)
        s_env["ECEF_TEST_EMACS"] = args.emacs
        s_env["ECEF_TEST_WM"] = wm_mode
        s_env["ECEF_TEST_SOAK_MIN"] = str(minutes)
        s_env["ECEF_TEST_SOAK_SAMPLE_SEC"] = str(sample_s)
        s_env["ECEF_TEST_TIMEOUT"] = str(int(minutes * 60 + 240))
        print(f"  [soak] soak.el ({mode_tag}, duration={minutes}m, sample={sample_s}s)...", flush=True)
        sampler = ResourceSampler(str(s_out), sample_s)
        sampler.start()
        try:
            rc_s, dur_s = run_cmd_logged([str(SCRIPT_DIR / "run-test.sh"), "soak"], s_log, env=s_env)
        finally:
            sampler.stop()
        passes, fails, fail_lines, skips = parse_result_counts(s_out, "soak")
        rows = merge_soak_samples(s_out / "soak-samples.jsonl", sampler.samples)
        if (s_out / "soak-samples.jsonl").is_file():
            shutil.copy2(s_out / "soak-samples.jsonl", logs_dir / f"soak-{mode_tag}-samples.jsonl")
        c_path = rel_dir / csv_name
        g_path = rel_dir / svg_name
        write_soak_csv(c_path, rows)
        g_checks = evaluate_resource_growth(rows)
        render_soak_svg(g_path, rows, g_checks)
        art = harvest_artifacts(s_out, art_dir / "artifacts" / f"soak-{mode_tag}", art_dir)
        backtraces.extend(art["backtraces"])
        g_ok = (all(c["ok"] for c in g_checks)
                if (cfg["check_soak_growth"] and len(rows) >= 8) else True)
        raw_skips = _collect_skips_from_dir(s_out, "soak", default_suite=f"soak-{mode_tag}")
        classified_skips = classify_skips(raw_skips)
        soak_raw_skips.extend(classified_skips)
        unallow = [s for s in classified_skips if not s["allowlisted"]]
        skipped = (rc_s == 0 and fails == 0 and passes == 0 and bool(skips) and not unallow)
        ok = (rc_s == 0 and fails == 0 and (passes > 0 or skipped) and g_ok and not unallow)
        return {
            "mode": mode_tag,
            "status": "SKIP" if skipped else ("PASS" if ok else "FAIL"),
            "rc": rc_s,
            "duration_min": minutes,
            "duration_s": dur_s,
            "sample_sec": sample_s,
            "sample_count": len(rows),
            "passes": passes,
            "fails": fails,
            "fail_lines": fail_lines[:10],
            "skips": classified_skips,
            "growth_ok": g_ok,
            "growth_checks": g_checks,
            "csv": str(c_path.relative_to(rel_dir)),
            "svg": str(g_path.relative_to(rel_dir)),
            "log": str(s_log.relative_to(art_dir)),
            "rows": rows,
        }

    # 1 & 2. X11 soak runs (reusing disp across reparent/EXWM soak and focus-fuzz)
    soak_min = float(os.environ.get("ECEF_GATE_SOAK_MIN", str(cfg["soak_min"])))
    exwm_soak_min = float(os.environ.get("ECEF_GATE_EXWM_SOAK_MIN", str(cfg["exwm_soak_min"])))
    sample_sec = float(cfg["soak_sample_sec"])
    fuzz_steps = int(cfg["fuzz_steps"])
    modes = tuple(cfg["fuzz_modes"])
    fuzz_results: list[dict] = []
    dm.start_x(disp, "1280x1024x24")
    try:
        rep_soak = _run_x11_soak("xfwm4", "xfwm4", soak_min, sample_sec,
                                 "soak-resources.csv", "soak-resources.svg")
        exwm_soak = _run_x11_soak("exwm", "exwm", exwm_soak_min, sample_sec,
                                  "soak-exwm-resources.csv", "soak-exwm-resources.svg")
        merged_rows = rep_soak.pop("rows")
        exwm_soak.pop("rows", None)
        soak_ok = (rep_soak["status"] == "PASS") and (exwm_soak["status"] in ("PASS", "SKIP"))

        for mode in modes:
            ff_out = scratch_dir / f"soak-focus-fuzz-{mode}"
            ff_out.mkdir(parents=True, exist_ok=True)
            ff_log = logs_dir / f"focus-fuzz-{mode}.log"
            if not display_active(disp):
                dm.start_x(disp, "1280x1024x24")
            ff_env = os.environ.copy()
            ff_env["ECEF_TEST_DISPLAY"] = disp
            ff_env["ECEF_TEST_OUT_DIR"] = str(ff_out)
            ff_env["ECEF_TEST_EMACS"] = args.emacs
            ff_env["ECEF_TEST_FUZZ_STEPS"] = str(fuzz_steps)
            ff_env["ECEF_TEST_TIMEOUT"] = str(cfg["fuzz_timeout"])
            if mode == "ime":
                cmd_ff = [str(SCRIPT_DIR / "ime-run.sh"), "focus-fuzz"]
            else:
                cmd_ff = [str(SCRIPT_DIR / "run-test.sh"), "focus-fuzz"]
                ff_env["ECEF_TEST_WM"] = mode
                if mode == "exwm":
                    ff_env["ECEF_TEST_EXWM"] = "1"
            print(f"  [soak] focus-fuzz ({mode}, steps={fuzz_steps})...", flush=True)
            rc_ff, dur_ff = run_cmd_logged(cmd_ff, ff_log, env=ff_env)
            p_cnt, f_cnt, f_lines, skips = parse_result_counts(ff_out, "focus-fuzz")
            art_ff = harvest_artifacts(ff_out, art_dir / "artifacts" / f"soak-focus-fuzz-{mode}", art_dir)
            backtraces.extend(art_ff["backtraces"])
            ff_skips = classify_skips(_collect_skips_from_dir(ff_out, "soak", default_suite=f"focus-fuzz-{mode}"))
            soak_raw_skips.extend(ff_skips)
            ff_unallow = [s for s in ff_skips if not s["allowlisted"]]
            skipped = (rc_ff == 0 and f_cnt == 0 and p_cnt == 0 and bool(skips) and not ff_unallow)
            ff_ok = (rc_ff == 0 and f_cnt == 0 and (p_cnt > 0 or skipped) and not ff_unallow)
            fuzz_results.append({
                "mode": mode, "steps": fuzz_steps,
                "status": "SKIP" if skipped else ("PASS" if ff_ok else "FAIL"),
                "rc": rc_ff, "passes": p_cnt, "fails": f_cnt, "fail_lines": f_lines[:10],
                "skips": ff_skips,
                "duration_s": dur_ff, "log": str(ff_log.relative_to(art_dir)),
                "backtraces": art_ff["backtraces"],
            })
    finally:
        dm.stop_x(disp)

    # 3. EWM soak (both PGTK and pwayl Wayland builds if present) with ResourceSampler
    ewm_soak_secs = int(os.environ.get("ECEF_GATE_EWM_SOAK_SECS", str(cfg["ewm_soak_secs"])))
    ewm_sample_sec = float(cfg["ewm_sample_sec"])
    ewm_soak_results: list[dict] = []
    ewm_sh = SCRIPT_DIR / "ewm-real.sh"
    if ewm_sh.is_file():
        for ws, env_var in (
            ("pwayl", "ECEF_TEST_EMACS_PWAYL"),
            ("pgtk", "ECEF_TEST_EMACS_PGTK"),
        ):
            eb = os.environ.get(env_var, "").strip()
            if not eb:
                base = os.environ.get("ECEF_EWM_EMACS_DIR") or os.path.expanduser("~/.cache/ecef-test-emacs")
                cand = os.path.join(base, ws, "bin", "emacs")
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    eb = cand
            es_out = scratch_dir / f"soak-ewm-{ws}"
            es_out.mkdir(parents=True, exist_ok=True)
            es_log = logs_dir / f"ewm-soak-{ws}.log"
            if not eb or not os.access(eb, os.X_OK):
                miss_skips = classify_skips([{
                    "phase": "soak", "suite": f"ewm-soak-{ws}",
                    "check": f"ewm-soak-{ws}", "reason": f"{env_var} binary missing or not executable",
                }])
                soak_raw_skips.extend(miss_skips)
                ewm_soak_results.append({
                    "ws": ws, "secs": ewm_soak_secs,
                    "status": "SKIP" if all(s["allowlisted"] for s in miss_skips) else "FAIL",
                    "rc": 0, "passes": 0, "fails": 0,
                    "fail_lines": [], "skips": miss_skips, "duration_s": 0.0,
                    "log": None, "backtraces": [],
                })
                continue
            es_env = os.environ.copy()
            es_env["ECEF_EWM_EMACS"] = eb
            es_env["ECEF_TEST_OUT_DIR"] = str(es_out)
            es_env["ECEF_EWM_SOAK_SECS"] = str(ewm_soak_secs)
            print(f"  [soak] ewm-soak ({ws}, {ewm_soak_secs}s)...", flush=True)
            es_sampler = ResourceSampler(str(es_out), ewm_sample_sec)
            es_sampler.start()
            try:
                rc_es, dur_es = run_cmd_logged([str(ewm_sh)], es_log, env=es_env)
            finally:
                es_sampler.stop()
            ep_cnt, ef_cnt, ef_lines, eskips = parse_result_counts(es_out, "ewm-real")
            es_rows = merge_soak_samples(es_out / "soak-samples.jsonl", es_sampler.samples)
            es_csv = rel_dir / f"soak-ewm-{ws}-resources.csv"
            es_svg = rel_dir / f"soak-ewm-{ws}-resources.svg"
            write_soak_csv(es_csv, es_rows)
            es_growth_checks = evaluate_resource_growth(es_rows) if len(es_rows) >= 4 else []
            render_soak_svg(es_svg, es_rows, es_growth_checks)
            es_growth_ok = (all(c["ok"] for c in es_growth_checks)
                            if (cfg["check_soak_growth"] and len(es_rows) >= 8 and es_growth_checks) else True)
            art_es = harvest_artifacts(es_out, art_dir / "artifacts" / f"soak-ewm-{ws}", art_dir)
            backtraces.extend(art_es["backtraces"])
            es_skips = classify_skips(_collect_skips_from_dir(es_out, "soak", default_suite=f"ewm-soak-{ws}"))
            soak_raw_skips.extend(es_skips)
            es_unallow = [s for s in es_skips if not s["allowlisted"]]
            es_skipped = (rc_es == 0 and ef_cnt == 0 and ep_cnt == 0 and bool(eskips) and not es_unallow)
            es_ok = (rc_es == 0 and ef_cnt == 0 and (ep_cnt > 0 or es_skipped) and es_growth_ok and not es_unallow)
            ewm_soak_results.append({
                "ws": ws, "secs": ewm_soak_secs,
                "status": "SKIP" if es_skipped else ("PASS" if es_ok else "FAIL"),
                "rc": rc_es, "passes": ep_cnt, "fails": ef_cnt,
                "fail_lines": ef_lines[:10], "skips": es_skips, "duration_s": dur_es,
                "sample_count": len(es_rows),
                "growth_ok": es_growth_ok,
                "growth_checks": es_growth_checks,
                "csv": str(es_csv.relative_to(rel_dir)),
                "svg": str(es_svg.relative_to(rel_dir)),
                "log": str(es_log.relative_to(art_dir)),
                "backtraces": art_es["backtraces"],
            })

            ewm_ff_sh = SCRIPT_DIR / "ewm-focus-fuzz.sh"
            if cfg["ewm_focus_fuzz"] and ewm_ff_sh.is_file():
                eff_out = scratch_dir / f"soak-focus-fuzz-ewm-{ws}"
                eff_out.mkdir(parents=True, exist_ok=True)
                eff_log = logs_dir / f"focus-fuzz-ewm-{ws}.log"
                eff_env = os.environ.copy()
                eff_env["ECEF_EWM_EMACS"] = eb
                eff_env["ECEF_TEST_OUT_DIR"] = str(eff_out)
                eff_env["ECEF_TEST_FUZZ_STEPS"] = str(fuzz_steps)
                print(f"  [soak] focus-fuzz (ewm-{ws}, steps={fuzz_steps})...", flush=True)
                rc_eff, dur_eff = run_cmd_logged([str(ewm_ff_sh)], eff_log, env=eff_env)
                ep, ef, efl, eskip = parse_result_counts(eff_out, "ewm-focus-fuzz")
                art_eff = harvest_artifacts(eff_out, art_dir / "artifacts" / f"soak-focus-fuzz-ewm-{ws}", art_dir)
                backtraces.extend(art_eff["backtraces"])
                eff_skips = classify_skips(_collect_skips_from_dir(eff_out, "soak", default_suite=f"focus-fuzz-ewm-{ws}"))
                soak_raw_skips.extend(eff_skips)
                eff_unallow = [s for s in eff_skips if not s["allowlisted"]]
                eff_skipped = (rc_eff == 0 and ef == 0 and ep == 0 and bool(eskip) and not eff_unallow)
                eff_ok = (rc_eff == 0 and ef == 0 and (ep > 0 or eff_skipped) and not eff_unallow)
                fuzz_results.append({
                    "mode": f"ewm-{ws}", "steps": fuzz_steps,
                    "status": "SKIP" if eff_skipped else ("PASS" if eff_ok else "FAIL"),
                    "rc": rc_eff, "passes": ep, "fails": ef, "fail_lines": efl[:10],
                    "skips": eff_skips,
                    "duration_s": dur_eff, "log": str(eff_log.relative_to(art_dir)),
                    "backtraces": art_eff["backtraces"],
                })

    phase_skips = classify_skips(soak_raw_skips)
    verdict = "PASS" if (
        soak_ok
        and all(f["status"] in ("PASS", "SKIP") for f in fuzz_results)
        and all(e["status"] in ("PASS", "SKIP") for e in ewm_soak_results)
        and all(s["allowlisted"] for s in phase_skips)
    ) else "FAIL"
    print(f"  [soak] Verdict: {verdict} (reparent={rep_soak['status']}, exwm={exwm_soak['status']}, "
          f"samples={len(merged_rows)}, {time.monotonic() - t0:.1f}s)", flush=True)
    return {
        "verdict": verdict,
        "duration_s": round(time.monotonic() - t0, 2),
        "soak": rep_soak,
        "soak_exwm": exwm_soak,
        "focus_fuzz": fuzz_results,
        "ewm_soak": ewm_soak_results,
        "skips": phase_skips,
        "backtraces": backtraces,
    }


# ---------------------------------------------------------------------------
# HTML report renderer
# ---------------------------------------------------------------------------

def _badge(status: str) -> str:
    cls = {
        "PASS": "ok", "IMPROVED": "ok", "BASELINE": "neutral",
        "FLAKY": "warn", "QUAR": "warn", "SKIP": "neutral",
        "ALLOWLISTED": "warn",
        "FAIL": "bad", "REGRESSION": "bad", "INFO-WORSE": "warn",
    }.get(status, "neutral")
    return f'<span class="badge {cls}">{html.escape(status)}</span>'


def _artifact_href(path_str: str | None, art_dir: Path | None, rel_dir: Path) -> str:
    if not path_str:
        return ""
    if path_str.startswith(("file://", "http://", "https://")):
        return path_str
    if art_dir is None or art_dir.resolve() == rel_dir.resolve():
        return path_str
    return (art_dir / path_str).resolve().as_uri()


def render_html_report(summary: dict, rel_dir: Path, art_dir: Path | None = None) -> str:
    ver = summary["version"]
    verdict = summary["verdict"]
    phases = summary["phases"]
    fp = summary["flake_policy"]
    sp = summary.get("skip_policy") or summarize_skips(phases)
    if art_dir is None and summary.get("artifacts_dir"):
        art_dir = Path(summary["artifacts_dir"])

    def ahref(path_str: str | None) -> str:
        return html.escape(_artifact_href(path_str, art_dir, rel_dir))

    func_rows = []
    for it in (phases.get("functional") or {}).get("items", []):
        bt_links = " ".join(f'<a href="{ahref(b)}">bt</a>' for b in it.get("backtraces", []))
        func_rows.append(
            f"<tr><td>{html.escape(it['name'])}</td><td>{_badge(it['status'])}</td>"
            f"<td>{it.get('duration_s', 0):.1f}s</td>"
            f"<td><a href=\"{ahref(it.get('log'))}\">log</a> {bt_links}</td></tr>"
        )

    journey_rows = []
    for c in (phases.get("journeys") or {}).get("cujs", []):
        v = c.get("visual") or {}
        links = []
        if c.get("video"):
            links.append(f'<a href="{ahref(c["video"])}">MP4</a>')
        if c.get("diff_video"):
            links.append(f'<a href="{ahref(c["diff_video"])}">Diff MP4</a>')
        if c.get("log"):
            links.append(f'<a href="{ahref(c["log"])}">log</a>')
        for idx, png in enumerate(c.get("pngs", [])[:3], 1):
            links.append(f'<a href="{ahref(png)}">png{idx}</a>')
        journey_rows.append(
            f"<tr><td>{html.escape(c['name'])}</td><td>{html.escape(c['mode'])}</td>"
            f"<td>{_badge(c['status'])}</td>"
            f"<td>{c.get('passes', 0)}/{c.get('fails', 0)}</td>"
            f"<td>{v.get('fvc_ms', '—')} / {v.get('si_ms', '—')} / {v.get('lvc_ms', '—')}</td>"
            f"<td>{v.get('final_ssim', '—')}</td>"
            f"<td>{' · '.join(links)}</td></tr>"
        )

    perf = phases.get("performance") or {}
    mwu_rows = []
    for d in perf.get("deltas", []):
        prev_s = f"{d['prev_median']:.2f}" if d["prev_median"] is not None else "—"
        abs_s = f"{d['abs_delta']:+.2f}" if d["abs_delta"] is not None else "—"
        rel_s = f"{d['rel_delta_pct']:+.1f}%" if d["rel_delta_pct"] is not None else "—"
        p_s = f"{d['p_value']:.4f}" if d["p_value"] is not None else "—"
        mwu_rows.append(
            f"<tr><td><code>{html.escape(d['metric'])}</code></td>"
            f"<td>{prev_s}</td><td>{d['cur_median']:.2f} {html.escape(d['unit'])}</td>"
            f"<td>{abs_s}</td><td>{rel_s}</td><td>{p_s}</td>"
            f"<td>{_badge(d['verdict'])}</td></tr>"
        )
    h2h_rows_html = []
    for r in ((perf.get("head_to_head") or {}).get("rows") or []):
        h2h_rows_html.append(
            f"<tr><td><code>{html.escape(r['metric'])}</code></td>"
            f"<td>{r['ref_median']:.2f}</td>"
            f"<td>{r['ecef_median']:.2f} {html.escape(r['unit'])}</td>"
            f"<td>{r['limit']:.2f}</td>"
            f"<td>{r['abs_delta']:+.2f}</td>"
            f"<td>{r['p_value']:.4f}</td>"
            f"<td>{_badge(r['verdict'])}</td></tr>"
        )
    h2h_section = ""
    if h2h_rows_html:
        h2h_section = (
            "<h3>Head-to-Head (ecef vs live chrome, baselines.json tolerances)</h3>"
            "<table><thead><tr><th>Metric</th><th>chrome</th><th>ecef</th><th>Limit</th>"
            "<th>Delta</th><th>p-value</th><th>Verdict</th></tr></thead>"
            f"<tbody>{''.join(h2h_rows_html)}</tbody></table>"
        )

    soak_phase = phases.get("soak") or {}
    soak = soak_phase.get("soak") or {}
    svg_inline = ""
    if soak.get("svg") and (rel_dir / soak["svg"]).is_file():
        svg_inline = (rel_dir / soak["svg"]).read_text(encoding="utf-8", errors="replace")

    growth_rows = []
    for g in soak.get("growth_checks", []):
        growth_rows.append(
            f"<tr><td>{html.escape(g['label'])}</td><td>{g['y0']:.2f} → {g['y1']:.2f}</td>"
            f"<td>{g['delta']:+.2f} ({g['growth_pct']:+.1f}%)</td>"
            f"<td>{_badge('PASS' if g['ok'] else 'FAIL')}</td></tr>"
        )

    ff_rows = []
    for f in soak_phase.get("focus_fuzz", []):
        ff_rows.append(
            f"<tr><td>{html.escape(f['mode'])}</td><td>{f['steps']}</td>"
            f"<td>{_badge(f['status'])}</td><td>{f['passes']}/{f['fails']}</td>"
            f"<td>{f['duration_s']:.1f}s</td>"
            f"<td><a href=\"{ahref(f.get('log'))}\">log</a></td></tr>"
        )
    ewm_soak_rows = []
    for e in soak_phase.get("ewm_soak", []):
        log_cell = f'<a href="{ahref(e.get("log"))}">log</a>' if e.get("log") else "—"
        ewm_soak_rows.append(
            f"<tr><td>{html.escape(e['ws'])}</td><td>{e['secs']}s</td>"
            f"<td>{_badge(e['status'])}</td><td>{e['passes']}/{e['fails']}</td>"
            f"<td>{e['duration_s']:.1f}s</td><td>{log_cell}</td></tr>"
        )
    ewm_soak_section = ""
    if ewm_soak_rows:
        ewm_soak_section = (
            "<h3>EWM Soak (PGTK &amp; pwayl)</h3>"
            "<table><thead><tr><th>Emacs</th><th>Duration</th><th>Status</th>"
            "<th>Pass/Fail</th><th>Elapsed</th><th>Log</th></tr></thead>"
            f"<tbody>{''.join(ewm_soak_rows)}</tbody></table>"
        )

    test_env = summary.get("test_env") or {}
    test_env_banner = ""
    if test_env and not test_env.get("complete", True):
        bad = ", ".join(test_env.get("missing_or_stale") or [])
        test_env_banner = (
            '<div class="banner" style="margin-top:12px;border-color:#f59e0b;background:#fffbeb">'
            '<div><strong>INCOMPLETE TEST ENVIRONMENT — NOT A RELEASE GATE</strong>'
            f'<div class="meta">Missing or stale variants: <code>{html.escape(bad)}</code>. '
            'Run <code>make test-emacs</code> and <code>make release-gate</code>.</div></div>'
            f'<div>{_badge("WARN")}</div></div>'
        )

    skip_rows = []
    for sk in sp.get("entries", []):
        skip_rows.append(
            f"<tr><td>{html.escape(sk.get('phase', ''))}</td>"
            f"<td><code>{html.escape(sk.get('suite', ''))}</code></td>"
            f"<td><code>{html.escape(sk.get('check', ''))}</code></td>"
            f"<td>{_badge(sk.get('status', 'FAIL'))}</td>"
            f"<td>{html.escape(sk.get('reason', '') or '—')}</td>"
            f"<td>{html.escape(sk.get('allowlist_reason', '') or 'NOT IN SKIP_ALLOWLIST (FAIL)')}</td></tr>"
        )

    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>ecef Release Gate — {html.escape(ver)}</title>
<style>
  body {{ font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
         max-width: 1120px; margin: 24px auto; padding: 0 20px; color: #0f172a; background: #f8fafc; }}
  .banner {{ padding: 16px 20px; border-radius: 10px; background: #ffffff;
             border: 1px solid #e2e8f0; display: flex; justify-content: space-between; align-items: center; }}
  .cards {{ display: grid; grid-template-columns: repeat(4, 1fr); gap: 12px; margin: 16px 0; }}
  .card {{ background: #fff; border: 1px solid #e2e8f0; border-radius: 8px; padding: 12px 14px; }}
  .card h3 {{ margin: 0 0 6px; font-size: 14px; color: #475569; }}
  .badge {{ display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; font-weight: 700; }}
  .badge.ok {{ background: #dcfce7; color: #166534; }}
  .badge.bad {{ background: #fee2e2; color: #991b1b; }}
  .badge.warn {{ background: #fef3c7; color: #92400e; }}
  .badge.neutral {{ background: #e2e8f0; color: #334155; }}
  section {{ background: #fff; border: 1px solid #e2e8f0; border-radius: 10px; padding: 16px 20px; margin: 18px 0; }}
  table {{ width: 100%; border-collapse: collapse; font-size: 13px; margin-top: 8px; }}
  th, td {{ padding: 7px 10px; border-bottom: 1px solid #e2e8f0; text-align: left; }}
  th {{ background: #f1f5f9; font-weight: 600; }}
  code {{ background: #f1f5f9; padding: 1px 4px; border-radius: 4px; font-size: 12px; }}
  a {{ color: #2563eb; text-decoration: none; }}
  .meta {{ color: #475569; font-size: 13px; }}
</style></head><body>
<div class="banner">
  <div>
    <h1 style="margin:0 0 4px">ecef Release Gate — {html.escape(ver)}</h1>
    <div class="meta">Profile: <code>{html.escape(summary['profile'])}</code> ·
      Timestamp: {html.escape(summary['timestamp'])} ·
      Duration: {summary['duration_s']:.1f}s ·
      Prev: <code>{html.escape(str(summary.get('prev_version') or 'none'))}</code> ·
      Flakes: {fp['flaky_count']}/{fp['max_flaky']} {_badge('PASS' if fp['passed'] else 'FAIL')} ·
      Skips: {sp['total_skips']} ({sp['allowlisted_count']} allowlisted, {sp['unallowlisted_count']} unallowlisted) {_badge('PASS' if sp['passed'] else 'FAIL')}
    </div>
  </div>
  <div style="font-size:18px">{_badge(verdict)}</div>
</div>
{test_env_banner}

<div class="cards">
  <div class="card"><h3>Functional &amp; safety</h3>{_badge((phases.get('functional') or {}).get('verdict', 'SKIP'))}
    <div class="meta">{(phases.get('functional') or {}).get('duration_s', 0):.1f}s</div></div>
  <div class="card"><h3>User journeys</h3>{_badge((phases.get('journeys') or {}).get('verdict', 'SKIP'))}
    <div class="meta">{(phases.get('journeys') or {}).get('duration_s', 0):.1f}s</div></div>
  <div class="card"><h3>Performance</h3>{_badge((phases.get('performance') or {}).get('verdict', 'SKIP'))}
    <div class="meta">{(phases.get('performance') or {}).get('duration_s', 0):.1f}s</div></div>
  <div class="card"><h3>Soak &amp; stability</h3>{_badge((phases.get('soak') or {}).get('verdict', 'SKIP'))}
    <div class="meta">{(phases.get('soak') or {}).get('duration_s', 0):.1f}s</div></div>
</div>

<section>
  <h2>Functional &amp; safety</h2>
  <table><thead><tr><th>Check</th><th>Status</th><th>Duration</th><th>Logs / Backtraces</th></tr></thead>
  <tbody>{"".join(func_rows) or '<tr><td colspan="4">Skipped</td></tr>'}</tbody></table>
</section>

<section>
  <h2>User journeys</h2>
  <table><thead><tr><th>CUJ</th><th>Mode</th><th>Status</th><th>Pass/Fail</th>
    <th>FVC / SI / LVC (ms)</th><th>Final SSIM</th><th>Artifacts</th></tr></thead>
  <tbody>{"".join(journey_rows) or '<tr><td colspan="7">Skipped</td></tr>'}</tbody></table>
</section>

<section>
  <h2>Performance</h2>
  <p class="meta">Mode: <code>{html.escape(str(perf.get('comparison_mode') or 'skipped'))}</code>
    {f' · Error: {html.escape(str(perf["error"]))}' if perf.get("error") else ''}</p>
  <table><thead><tr><th>Metric</th><th>Previous</th><th>Current</th><th>Abs Δ</th>
    <th>Rel Δ</th><th>p-value</th><th>Verdict</th></tr></thead>
  <tbody>{"".join(mwu_rows) or '<tr><td colspan="7">No performance metrics</td></tr>'}</tbody></table>
  {h2h_section}
</section>

<section>
  <h2>Soak &amp; stability</h2>
  <p class="meta">Soak: {_badge(soak.get('status', 'SKIP'))} ·
    <a href="{html.escape(soak.get('csv', ''))}">soak-resources.csv</a> ·
    <a href="{html.escape(soak.get('svg', ''))}">soak-resources.svg</a> ·
    <a href="{ahref(soak.get('log', ''))}">soak.log</a></p>
  <div>{svg_inline}</div>
  <h3>Steady-State Resource Growth (&le; 5%)</h3>
  <table><thead><tr><th>Resource</th><th>Linear Fit</th><th>Delta</th><th>Status</th></tr></thead>
  <tbody>{"".join(growth_rows) or '<tr><td colspan="4">No soak samples</td></tr>'}</tbody></table>
  <h3>Focus-Fuzz</h3>
  <table><thead><tr><th>Mode</th><th>Steps</th><th>Status</th><th>Pass/Fail</th><th>Duration</th><th>Log</th></tr></thead>
  <tbody>{"".join(ff_rows) or '<tr><td colspan="6">Skipped</td></tr>'}</tbody></table>
  {ewm_soak_section}
</section>

<section>
  <h2>Skips &amp; Allowlist Audit</h2>
  <p class="meta">Total skips: {sp['total_skips']} ({sp['allowlisted_count']} allowlisted, {sp['unallowlisted_count']} unallowlisted) {_badge('PASS' if sp['passed'] else 'FAIL')}</p>
  <table><thead><tr><th>Phase</th><th>Suite</th><th>Check</th><th>Status</th><th>Runtime Reason</th><th>Allowlist Reason</th></tr></thead>
  <tbody>{"".join(skip_rows) or '<tr><td colspan="6">0 skips</td></tr>'}</tbody></table>
</section>

<p class="meta">Raw JSON: <a href="summary.json">summary.json</a></p>
</body></html>
"""


# ---------------------------------------------------------------------------
# Previous release discovery & CLI
# ---------------------------------------------------------------------------

def resolve_prev_summary(prev_arg: str, releases_dir: Path, cur_ver: str) -> tuple[dict | None, Path | None, str | None]:
    if prev_arg:
        p = Path(prev_arg)
        if p.is_file():
            return json.loads(p.read_text()), p.parent, p.parent.name
        cand = releases_dir / prev_arg / "summary.json"
        if cand.is_file():
            return json.loads(cand.read_text()), cand.parent, prev_arg
        if cand.parent.is_dir():
            return None, cand.parent, prev_arg
        print(f"[release-gate] Warning: previous release {prev_arg!r} not found", file=sys.stderr)
        return None, None, None

    if not releases_dir.is_dir():
        return None, None, None
    cands = [p for p in releases_dir.glob("*/summary.json") if p.parent.name != cur_ver]
    if not cands:
        return None, None, None
    latest = max(cands, key=lambda p: p.stat().st_mtime)
    try:
        return json.loads(latest.read_text()), latest.parent, latest.parent.name
    except (OSError, json.JSONDecodeError):
        return None, None, None


def default_version(profile: str) -> str:
    meta = collect_tree_metadata(PROJ_DIR)
    base = meta.get("version") or "0.0.0"
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%S")
    suffix = f"-{profile}" if profile not in ("full", "release") else ""
    return f"v{base}{suffix}-{ts}"


def check_test_environment(require: bool = False) -> dict:
    """Run tests/env/test-emacs.sh check and return structured variant status."""
    script = SCRIPT_DIR / "env" / "test-emacs.sh"
    if not script.is_file():
        return {"complete": True, "require": require, "rc": 0, "variants": {}, "missing_or_stale": []}
    cmd = ["bash", str(script), "check"] + (["--require"] if require else [])
    env = os.environ.copy()
    # WHY: Under `LD_PRELOAD=libtsan.so ctest`, Debian's /bin/bash crashes on startup.
    if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
        env.pop("LD_PRELOAD", None)
    proc = subprocess.run(cmd, cwd=str(PROJ_DIR), env=env, capture_output=True, text=True)
    if proc.stdout:
        sys.stdout.write(proc.stdout)
        sys.stdout.flush()
    if proc.stderr:
        sys.stderr.write(proc.stderr)
        sys.stderr.flush()
    variants: dict[str, dict[str, str]] = {}
    missing_or_stale: list[str] = []
    for raw in proc.stdout.splitlines():
        parts = raw.strip().split(None, 2)
        if len(parts) >= 2 and parts[1] in ("OK", "MISSING", "STALE"):
            v, st = parts[0], parts[1]
            variants[v] = {"status": st, "detail": parts[2] if len(parts) > 2 else ""}
            if st != "OK":
                missing_or_stale.append(v)
    return {
        "complete": (proc.returncode == 0 and not missing_or_stale),
        "require": require,
        "rc": proc.returncode,
        "variants": variants,
        "missing_or_stale": missing_or_stale,
    }


def format_failure_summary_lines(phases_out: dict) -> list[str]:
    """Return concise footer lines listing every failed item/suite across phases."""
    lines: list[str] = []
    for pname, pdata in phases_out.items():
        if not isinstance(pdata, dict):
            continue
        for it in pdata.get("items") or []:
            if it.get("status") not in ("PASS", "FLAKY", "QUAR", "SKIP"):
                lines.append(f"[FAIL] {pname}/{it.get('name', '?')} (status={it.get('status')} rc={it.get('rc')})")
                for s in it.get("suites") or []:
                    if s.get("status") not in ("PASS", "FLAKY", "QUAR", "SKIP"):
                        lines.append(f"  [FAIL] {pname}/{it.get('name', '?')}/{s.get('suite', '?')}: fails={s.get('fails', '?')}")
        for j in pdata.get("journeys") or []:
            if j.get("status") not in ("PASS", "FLAKY", "QUAR", "SKIP"):
                lines.append(f"[FAIL] {pname}/{j.get('id', j.get('name', '?'))} (status={j.get('status')})")
        if pname == "soak":
            for skey in ("soak", "soak_exwm"):
                sv = pdata.get(skey)
                if isinstance(sv, dict) and sv.get("status") not in ("PASS", "SKIP", None):
                    detail = "; ".join((sv.get("fail_lines") or [])[:3]) or f"rc={sv.get('rc')}"
                    lines.append(f"[FAIL] soak/{skey}: {detail}")
            for ff in pdata.get("focus_fuzz") or []:
                if ff.get("status") not in ("PASS", "SKIP", None):
                    lines.append(f"[FAIL] soak/focus-fuzz-{ff.get('mode', '?')} (rc={ff.get('rc')})")
            for es in pdata.get("ewm_soak") or []:
                if es.get("status") not in ("PASS", "SKIP", None):
                    lines.append(f"[FAIL] soak/ewm-soak-{es.get('ws', '?')} (rc={es.get('rc')})")
        if pname == "performance":
            for row in pdata.get("comparisons") or []:
                if row.get("verdict") == "REGRESSION":
                    lines.append(f"[FAIL] performance/{row.get('metric', '?')}: {row.get('prev_median')} -> {row.get('cur_median')}")
    if not lines:
        return []
    return [f"Failures ({len(lines)}):"] + [f"  {l}" for l in lines]


def main() -> int:
    emacs_dir = os.environ.get("ECEF_EWM_EMACS_DIR") or str(Path.home() / ".cache" / "ecef-test-emacs")
    default_emacs = ""
    for cand in (
        Path(emacs_dir) / "notk" / "bin" / "emacs",
        PROJ_DIR.parent / "build-notk" / "src" / "emacs",
        Path.cwd().parent / "build-notk" / "src" / "emacs",
        Path.home() / "Src" / "emacs-browser" / "build-notk" / "src" / "emacs",
    ):
        if cand.is_file() and os.access(cand, os.X_OK):
            default_emacs = str(cand)
            break
    if not default_emacs:
        default_emacs = shutil.which("emacs") or "emacs"

    ap = argparse.ArgumentParser(description="ecef release gate (functional, journeys, performance, soak)")
    ap.add_argument("--profile", choices=["release", "nightly", "fast", "smoke", "full"],
                    default=os.environ.get("RELEASE_GATE_PROFILE", "release"),
                    help="Gate profile: release (default, alias: full), nightly, fast, or smoke")
    ap.add_argument("--version", default=os.environ.get("RELEASE_VERSION", ""),
                    help="Release version directory name under <releases-dir>/<ver>/")
    ap.add_argument("--prev", default=os.environ.get("RELEASE_PREV", ""),
                    help="Previous release version name or path to summary.json")
    ap.add_argument("--releases-dir",
                    default=os.environ.get("RELEASE_DIR") or str(Path.home() / ".cache" / "ecef" / "release-gate"),
                    help="Release folder root outside the tree (default: ~/.cache/ecef/release-gate)")
    ap.add_argument("--artifacts-dir", default=os.environ.get("RELEASE_ARTIFACTS_DIR", ""),
                    help="Bulky evidence root (default: $XDG_CACHE_HOME/ecef/release-gate)")
    ap.add_argument("--keep-artifacts", action="store_true",
                    help="Skip pruning old runs from --artifacts-dir")
    ap.add_argument("--emacs", default=os.environ.get("ECEF_TEST_EMACS") or os.environ.get("EMACS") or default_emacs,
                    help="Emacs binary path")
    ap.add_argument("--displays", default=os.environ.get("ECEF_TEST_DISPLAYS", ""),
                    help="Space-separated X displays in :150-:169")
    ap.add_argument("--dist-tarball", default=os.environ.get("ECEF_DIST_TARBALL", ""),
                    help="Optional prebuilt release tarball for dist-smoke (skips local make dist)")
    ap.add_argument("--phases", default="functional,journeys,performance,soak",
                    help="Comma-separated phases to run: functional, journeys, performance, soak (default: functional,journeys,performance,soak)")
    ap.add_argument("--skip-covered-by", default="",
                    help="Comma-separated phases (e.g. journeys,soak) run separately so functional skips their covered extended suites")
    ap.add_argument("--journeys", default="",
                    help="Optional comma-separated user-journey IDs or prefixes (e.g. cuj9,cuj10)")
    ap.add_argument("--no-perf-lock", action="store_true",
                    help="Skip scripts/perf-run.sh wrapper for performance benchmarks")
    ap.add_argument("--head-to-head", action="store_true",
                    help="Run ecef vs chrome interleaved x5 in performance phase and judge against baselines.json")
    ap.add_argument("--allow-missing-test-env", action="store_true",
                    help="Allow running even when test-emacs variants are missing/stale (skips those configurations)")
    ap.add_argument("--changed-base", default="",
                    help="Git base ref for fast-gate test-impact selection (via tests/test_impact.py)")
    ap.add_argument("--parallel-phases", action="store_true",
                    help="Run quiet performance first, then run soak in parallel with functional/journeys across partitioned displays")
    ap.add_argument("--remote-hosts", default=os.environ.get("ECEF_REMOTE_HOSTS", ""),
                    help="Optional remote build hosts (SSH aliases) for sharded CPU fuzzing/tasks")
    ap.add_argument("--dry-run", action="store_true",
                    help="Print execution plan and exit 0")
    args = ap.parse_args()

    version = args.version.strip() or default_version(args.profile)
    releases_dir = Path(args.releases_dir).resolve()
    rel_dir = releases_dir / version
    artifacts_root = resolve_artifacts_root(args.artifacts_dir)
    art_dir = artifacts_root / version
    phases_req = {p.strip().lower() for p in args.phases.split(",") if p.strip()}

    if args.displays.strip():
        displays = [validate_display(d) for d in re.split(r"[\s,]+", args.displays.strip()) if d]
    else:
        displays = probe_free_displays(8 if args.parallel_phases else 3)
    if not displays:
        print(f"No free X displays available in :{ALLOWED_DISPLAY_MIN}-:{ALLOWED_DISPLAY_MAX}.", file=sys.stderr)
        return 2

    prev_summary, prev_rel_dir, prev_ver = resolve_prev_summary(args.prev.strip(), releases_dir, version)
    prev_kind, prev_src = describe_prev_source(args, prev_rel_dir)
    if not (PROJ_DIR / "bench" / "bench.py").is_file():
        perf_plan = "MISSING ecef/bench/bench.py (performance phase will fail clearly until bench/ exists)"
    elif prev_kind == "git-tag":
        perf_plan = f"interleaved ({prev_src})"
    elif prev_kind == "tarball":
        perf_plan = f"interleaved ({Path(prev_src).name})"
    elif prev_summary:
        perf_plan = f"stored-fallback ({prev_src})"
    else:
        perf_plan = f"baseline ({prev_src})"

    print(f"ecef release-gate: version={version} profile={args.profile} "
          f"phases={sorted(phases_req)} displays={' '.join(displays)} "
          f"emacs={args.emacs} prev={prev_ver or 'none'} performance={perf_plan} "
          f"artifacts={art_dir}", flush=True)
    if args.dry_run:
        return 0

    test_env_info: dict = {"complete": True, "require": False, "rc": 0, "variants": {}, "missing_or_stale": []}
    if phases_req:
        require_test_env = profile_config(args.profile)["require_test_env"] and not args.allow_missing_test_env
        test_env_info = check_test_environment(require=require_test_env)
        if test_env_info["rc"] != 0:
            print(
                "Refusing to start release gate without a complete pinned test environment "
                "(run 'make test-emacs' or pass --allow-missing-test-env for non-release runs).",
                file=sys.stderr,
            )
            return 2
        if not test_env_info["complete"]:
            print(
                f"WARNING: incomplete test environment ({', '.join(test_env_info['missing_or_stale'])}) "
                "— missing configurations will SKIP; NOT A RELEASE GATE.",
                file=sys.stderr,
                flush=True,
            )

    if not args.keep_artifacts:
        keep_runs = {version}
        if prev_ver:
            keep_runs.add(prev_ver)
        if args.prev.strip():
            keep_runs.add(Path(args.prev.strip()).name)
        if prev_rel_dir is not None:
            keep_runs.add(prev_rel_dir.name)
        prune_artifacts(artifacts_root, keep_names=keep_runs)

    rel_dir.mkdir(parents=True, exist_ok=True)
    art_dir.mkdir(parents=True, exist_ok=True)
    auto_scratch = not bool(os.environ.get("ECEF_TEST_OUT_DIR"))
    scratch_dir = Path(os.environ.get("ECEF_TEST_OUT_DIR") or f"/tmp/ecef-release-gate-{os.getpid()}")
    scratch_dir.mkdir(parents=True, exist_ok=True)

    dm = DisplayManager(displays)
    active_dms: list[DisplayManager] = [dm]
    flakes = FlakeTracker(MAX_FLAKY_ALLOWED)

    def _cleanup(*_a):
        for mgr in list(active_dms):
            mgr.stop_all()

    signal.signal(signal.SIGTERM, lambda s, _f: (_cleanup(), sys.exit(128 + s)))
    signal.signal(signal.SIGINT, lambda s, _f: (_cleanup(), sys.exit(128 + s)))

    t_start = time.monotonic()
    phases_out: dict[str, dict] = {}
    try:
        can_parallel = (
            bool(getattr(args, "parallel_phases", False))
            and "soak" in phases_req
            and bool(phases_req & {"functional", "journeys"})
            and len(displays) >= 4
        )
        if can_parallel:
            # Quiet performance ALWAYS runs first and exclusively under ECEF_PERF_LOCK.
            if "performance" in phases_req:
                phases_out["performance"] = run_performance(
                    args, rel_dir, scratch_dir, displays, prev_summary,
                    art_dir=art_dir, prev_rel_dir=prev_rel_dir, dm=dm,
                )
                dm.stop_all()
            soak_disps = displays[:2]
            other_disps = displays[2:]
            dm_soak = DisplayManager(soak_disps)
            dm_other = DisplayManager(other_disps)
            active_dms.extend([dm_soak, dm_other])

            def _run_other() -> dict[str, dict]:
                out_other: dict[str, dict] = {}
                if "functional" in phases_req:
                    out_other["functional"] = run_functional_safety(
                        args, rel_dir, scratch_dir, other_disps, flakes,
                        art_dir=art_dir, reserved_displays=set(soak_disps),
                        defer_ceftests=True,
                    )
                if "journeys" in phases_req:
                    out_other["journeys"] = run_journeys(
                        args, rel_dir, scratch_dir, dm_other, prev_rel_dir, flakes,
                        art_dir=art_dir, prev_ver=prev_ver, artifacts_root=artifacts_root, prev_summary=prev_summary,
                    )
                return out_other

            try:
                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
                    f_soak = ex.submit(run_soak, args, rel_dir, scratch_dir, dm_soak, art_dir=art_dir)
                    f_other = ex.submit(_run_other)
                    phases_out["soak"] = f_soak.result()
                    phases_out.update(f_other.result())
            finally:
                dm_soak.stop_all()
                dm_other.stop_all()

            # WHY: Run ceftests serialized after parallel soak/journeys finish
            # so focus-sensitive windowed keyboard tests have zero contention.
            if "functional" in phases_out:
                _run_deferred_ceftests(
                    phases_out["functional"], args, scratch_dir, displays, art_dir=art_dir,
                )
        else:
            if "functional" in phases_req:
                phases_out["functional"] = run_functional_safety(args, rel_dir, scratch_dir, displays, flakes, art_dir=art_dir)
            if "journeys" in phases_req:
                phases_out["journeys"] = run_journeys(
                    args, rel_dir, scratch_dir, dm, prev_rel_dir, flakes,
                    art_dir=art_dir, prev_ver=prev_ver, artifacts_root=artifacts_root, prev_summary=prev_summary,
                )
            if "performance" in phases_req:
                phases_out["performance"] = run_performance(
                    args, rel_dir, scratch_dir, displays, prev_summary,
                    art_dir=art_dir, prev_rel_dir=prev_rel_dir, dm=dm,
                )
            if "soak" in phases_req:
                phases_out["soak"] = run_soak(args, rel_dir, scratch_dir, dm, art_dir=art_dir)
    finally:
        _cleanup()
        if auto_scratch:
            shutil.rmtree(scratch_dir, ignore_errors=True)

    skip_policy = summarize_skips(phases_out)
    phase_ok = all(p.get("verdict") == "PASS" for p in phases_out.values())
    overall = "PASS" if (phase_ok and flakes.passed and skip_policy["passed"]) else "FAIL"
    total_wall_s = round(time.monotonic() - t_start, 2)
    wall_times = summarize_wall_times(phases_out, total_wall_s, args.profile)

    summary = {
        "schema_version": "1.0",
        "version": version,
        "profile": args.profile,
        "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "duration_s": total_wall_s,
        "wall_times": wall_times,
        "verdict": overall,
        "prev_version": prev_ver,
        "artifacts_dir": str(art_dir),
        "tree": collect_tree_metadata(PROJ_DIR),
        "host": {
            "hostname": platform.node(),
            "kernel": platform.release(),
            "nproc": os.cpu_count() or 1,
        },
        "flake_policy": flakes.to_dict(),
        "skip_policy": skip_policy,
        "test_env": test_env_info,
        "phases": phases_out,
    }

    summary_path = rel_dir / "summary.json"
    summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    report_path = rel_dir / "report.html"
    report_path.write_text(render_html_report(summary, rel_dir, art_dir=art_dir), encoding="utf-8")

    print(f"\n==== RELEASE GATE {overall} ({summary['duration_s']:.1f}s / budget {wall_times['budget_s']}s, within_budget={wall_times['within_budget']}) ====", flush=True)
    for pname, pdur in wall_times["phases"].items():
        print(f"  phase {pname:<12} {pdur:7.1f}s", flush=True)
    for fail_line in format_failure_summary_lines(phases_out):
        print(f"  {fail_line}", flush=True)
    for skip_line in format_skip_summary_lines(skip_policy):
        print(f"  {skip_line}", flush=True)
    print(f"  summary:   {summary_path}", flush=True)
    print(f"  report:    {report_path}", flush=True)
    print(f"  artifacts: {art_dir}", flush=True)
    return 0 if overall == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
