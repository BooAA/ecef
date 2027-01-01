#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Parallel test suite runner for ecef.

Usage:
  tests/run-suite.py --tier 1
  tests/run-suite.py --tier 2
  tests/run-suite.py --tier all
  tests/run-suite.py lifecycle embed keys ...

Environment:
  ECEF_TEST_DISPLAYS        Space-separated X displays in :150-:169.
                           Default: probe free displays in :150-:169.
  ECEF_TEST_JOBS            Parallel workers (default: 4, hard cap: 4).
  ECEF_TEST_EMACS           Emacs binary path (default: pinned ~/.cache/ecef-test-emacs/notk, else build-notk next to the checkout).
  ECEF_TEST_EMACS_PGTK      PGTK Emacs binary (built from main) for ewm-real.
  ECEF_TEST_EMACS_PWAYL     Native Wayland (pwayl) Emacs binary for ewm-real-pwayl.
  ECEF_TEST_OUT_DIR         Base output directory (default: /tmp/ecef-test-suite-<pid>).
  ECEF_TEST_FLAKE_HISTORY   Path to flake history JSONL (default: tests/flake-history.jsonl).
  ECEF_TEST_QUARANTINE      Path to quarantine list (default: tests/quarantine.txt).
  ECEF_TEST_KEEP            If non-empty, keep $OUT even on passing runs.
"""

import argparse
import concurrent.futures
import datetime
import fcntl
import fnmatch
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gpu_x import (  # noqa: E402
    ALLOWED_DISPLAY_MAX,
    ALLOWED_DISPLAY_MIN,
    GpuX,
    has_dri3,
    validate_display,
)
from suite_order import suite_schedule_group  # noqa: E402
import test_isolation  # noqa: E402

MAX_WORKERS = 8
HEADLESS_MAX_CONCURRENT = 2
LIVE_NET_MAX_CONCURRENT = 2

TIER1 = [
    "lifecycle",
    "embed",
    "sandbox",
    "keys",
    "mouse",
    "hints",
    "nav",
    "js-world",
    "permissions",
    "dialogs",
    "popups",
    "camera",
    "webrtc",
    "video",
    "video-pixels",
    "flicker",
    "nonblocking",
    "features",
    "scroll-e2e",
    "escape-modal",
    "click-blur",
    "focus-race",
    "focus-fuzz",
    "mouse-ext",
    "popup-ext",
    "csp-sandbox",
    "perm-edge",
    "scale",
    "bug-report",
    "framehidden",
    "gpu-required",
    "lost-release",
    "search-submit",
    "xsettings-scale",
    "ui-prompts",
    "downloads-ext",
    "downloads-web",
    "media-download",
    "player",
    "plugins",
    "caret",
    "focus",
    "hover",
    "keyboard-coverage",
    "hwdec-mse",
    "ime-spot",
    "ime-hang",
    "daily-driver",
    "daily-driver-lisp",
    "community",
    "office",
    "wpt-smoke",
    "ua-client-hints",
]

TIER2 = [
    # Scheduling group 1: headless EWM pwayl suites
    "ewm-real-pwayl",
    "ewm-perm-edge-pwayl",
    "ewm-features-pwayl",
    "ewm-media-pwayl",
    "ewm-media-download-pwayl",
    "ewm-player-pwayl",
    "ewm-soak-pwayl",
    "ewm-ime-pwayl",
    "ewm-focus-fuzz-pwayl",
    "ewm-hidpi-pwayl",
    "hidden-resources-ewm-pwayl",
    "cuj@ewm-pwayl",
    # Scheduling group 2: X11 and general suites
    "stress",
    "procs",
    "drm-widevine",
    "perf",
    "host-tests",
    "fullscreen-xfwm4",
    "hidden-resources@xfwm4",
    "screen-share-source@xfwm4",
    "focus-fuzz@ime",
    "ime",
    "ime-restart",
    "office-ime",
    "video-pixels-matrix",
    "goldens",
    "screencast",
    "gpu",
    "youtube-ui",
    "youtube-human",
    "yt-nav",
    "qa",
    "cuj",
    "cuj@hidpi",
    # Scheduling group 3: EXWM and EWM PGTK suites
    "perf@exwm",
    "fullscreen-exwm",
    "exwm-switch",
    "exwm-full",
    "exwm-hidpi",
    "exwm-wsdel",
    "exwm-crash",
    "perm-edge-exwm@exwm",
    "ui-prompts@exwm",
    "downloads-ext@exwm",
    "downloads-web@exwm",
    "media-download@exwm",
    "player@exwm",
    "search-submit@exwm",
    "lost-release@exwm",
    "bug-report@exwm",
    "hints@exwm",
    "caret@exwm",
    "keys@exwm",
    "focus@exwm",
    "dialogs@exwm",
    "popups@exwm",
    "popup-ext@exwm",
    "plugins@exwm",
    "mouse-ext@exwm",
    "escape-modal@exwm",
    "hover@exwm",
    "keyboard-coverage@exwm",
    "features@exwm",
    "nav@exwm",
    "js-world@exwm",
    "nonblocking@exwm",
    "lifecycle@exwm",
    "permissions@exwm",
    "scale@exwm",
    "focus-fuzz@exwm",
    "hidden-resources@exwm",
    "screen-share-source@exwm",
    "ime@exwm",
    "ime-spot@exwm",
    "ime-hang@exwm",
    "ime-restart@exwm",
    "hwdec-mse@exwm",
    "cuj@exwm",
    "ewm-real",
    "ewm-perm-edge",
    "ewm-features",
    "ewm-media",
    "ewm-media-download",
    "ewm-player",
    "ewm-soak",
    "ewm-ime",
    "ewm-focus-fuzz",
    "ewm-hidpi",
    "hidden-resources-ewm",
    "cuj@ewm-pgtk",
]


def schedule_suites(suites: list[str]) -> list[str]:
    """Order suites by scheduling group first, then longest estimated runtime first."""
    return sorted(
        suites,
        key=lambda s: (suite_schedule_group(s), -SUITE_ESTIMATED_SECS.get(split_suite_wm(s)[0], 15)),
    )

# Suites sensitive to X11 window manager focus/raise/reparent policy.
# Tier-1 runs these under xfwm4 click-to-focus by default; `--wm all` runs the full matrix.
WM_SENSITIVE_SUITES: tuple[str, ...] = (
    "mouse",
    "mouse-ext",
    "keys",
    "embed",
    "escape-modal",
    "click-blur",
    "focus-fuzz",
    "hints",
    "dialogs",
    "popups",
    "popup-ext",
    "perm-edge",
    "scale",
    "bug-report",
    "lost-release",
    "search-submit",
    "ui-prompts",
    "daily-driver",
    "community",
    "office",
    "plugins",
    "caret",
    "focus",
    "hover",
    "keyboard-coverage",
    "hwdec-mse",
    "player",
    "goldens",
    "hidden-resources",
    "screen-share-source",
    "youtube-ui",
    "youtube-human",
    "yt-nav",
    "qa",
)
WM_MATRIX: tuple[str, ...] = ("none", "xfwm4", "mutter-like", "exwm")

SUITE_ESTIMATED_SECS = {
    "camera": 40,
    "features": 35,
    "lifecycle": 25,
    "embed": 22,
    "keys": 20,
    "hints": 18,
    "webrtc": 18,
    "nonblocking": 18,
    "scroll-e2e": 18,
    "escape-modal": 15,
    "click-blur": 15,
    "focus-race": 15,
    "focus-fuzz": 15,
    "mouse": 15,
    "mouse-ext": 20,
    "csp-sandbox": 18,
    "perm-edge": 30,
    "popup-ext": 18,
    "scale": 20,
    "nav": 15,
    "permissions": 15,
    "dialogs": 15,
    "popups": 15,
    "video": 15,
    "video-pixels": 12,
    "player": 35,
    "ewm-player": 35,
    "ewm-player-pwayl": 35,
    "flicker": 20,
    "video-pixels-matrix": 110,
    "goldens": 45,
    "js-world": 12,
    "stress": 35,
    "procs": 60,
    "host-tests": 120,
    "fullscreen-xfwm4": 25,
    "fullscreen-exwm": 25,
    "exwm-switch": 25,
    "exwm-full": 30,
    "exwm-hidpi": 35,
    "exwm-wsdel": 30,
    "ewm-real": 45,
    "ewm-real-pwayl": 45,
    "ewm-perm-edge": 20,
    "ewm-perm-edge-pwayl": 20,
    "ewm-features": 35,
    "ewm-features-pwayl": 35,
    "ewm-media": 90,
    "ewm-media-pwayl": 90,
    "ewm-soak": 140,
    "ewm-soak-pwayl": 140,
    "ewm-ime": 25,
    "ewm-ime-pwayl": 25,
    "ewm-focus-fuzz": 25,
    "ewm-focus-fuzz-pwayl": 25,
    "ewm-hidpi": 30,
    "ewm-hidpi-pwayl": 30,
    "ime": 45,
    "ime-spot": 15,
    "ime-hang": 12,
    "ime-restart": 35,
    "office-ime": 50,
    "ime@exwm": 55,
    "ime-spot@exwm": 25,
    "ime-hang@exwm": 20,
    "ime-restart@exwm": 45,
    "gpu": 60,
    "youtube-ui": 120,
    "youtube-human": 300,
    "yt-nav": 240,
    "qa": 600,
    "gpu-x-test": 12,
    "release-gate-test": 3,
    "bug-report": 18,
    "wpt-smoke": 15,
    "framehidden": 12,
    "gpu-required": 20,
    "lost-release": 15,
    "search-submit": 25,
    "xsettings-scale": 10,
    "ui-prompts": 20,
    "daily-driver": 35,
    "daily-driver-lisp": 25,
    "community": 45,
    "office": 120,
    "office-live": 120,
    "community-live": 120,
    "downloads-ext": 18,
    "downloads-web": 20,
    "plugins": 15,
    "caret": 10,
    "focus": 10,
    "hover": 22,
    "keyboard-coverage": 28,
    "hwdec-mse": 10,
    "perf": 35,
    "perf@exwm": 45,
    "exwm-crash": 12,
    "perm-edge-exwm": 60,
    "hidden-resources": 40,
    "hidden-resources@exwm": 40,
    "screen-share-source": 45,
    "screen-share-source@exwm": 50,
    "hidden-resources-ewm": 35,
    "hidden-resources-ewm-pwayl": 35,
    "screencast": 75,
    "vaapi-modifier": 30,
    "cuj": 120,
    "drm-widevine": 120,
}

# Only live-network suites are eligible for --retries and quarantine.txt.
# Hermetic suites always get 0 retries.
LIVE_NET_SUITES: set[str] = {
    "cuj", "gpu", "youtube-ui", "youtube-human", "yt-nav", "qa", "drm-widevine",
    "office-live", "community-live",
}

# Only quiet perf suites require exclusive machine access (no concurrent GPU suites).
PERF_EXCLUSIVE_SUITES: set[str] = {
    "perf",
    "perf@exwm",
}

# Suites that capture from or probe the shared /dev/video10 loopback device
# (host-tests test #14 feeds /dev/video10; screencast starts wireplumber whose
# v4l2 monitor opens /dev/video10; permissions invokes getUserMedia).
VIDEO10_SUITES: set[str] = {
    "camera",
    "ewm-media",
    "ewm-media-pwayl",
    "cuj",
    "host-tests",
    "screencast",
    "permissions",
}

# Kept as an alias for callers/tests inspecting SERIAL_SUITES: only quiet perf is exclusive;
# all other GPU/WM/EWM suites run in parallel with per-resource locks (video10, live-net,
# and per-display isolation across :190-:199).
SERIAL_SUITES: set[str] = set(PERF_EXCLUSIVE_SUITES)

# Suites that run headless (no X11 display needed; run concurrently alongside X11 displays).
HEADLESS_SUITES: set[str] = {
    "ewm-real", "ewm-real-pwayl", "ewm-perm-edge", "ewm-perm-edge-pwayl",
    "ewm-features", "ewm-features-pwayl",
    "ewm-media", "ewm-media-pwayl",
    "ewm-media-download", "ewm-media-download-pwayl",
    "ewm-player", "ewm-player-pwayl",
    "ewm-soak", "ewm-soak-pwayl",
    "ewm-ime", "ewm-ime-pwayl", "ewm-focus-fuzz", "ewm-focus-fuzz-pwayl",
    "ewm-hidpi", "ewm-hidpi-pwayl",
    "hidden-resources-ewm", "hidden-resources-ewm-pwayl", "gpu-x-test", "release-gate-test",
}


def is_headless_suite(suite_spec: str) -> bool:
    """Return True if suite_spec runs without an X11 display."""
    base_s, wm_mode = split_suite_wm(suite_spec)
    return base_s in HEADLESS_SUITES or wm_mode in ("ewm", "ewm-pgtk", "ewm-pwayl")


def uses_video10(suite_spec: str) -> bool:
    """Return True if suite_spec accesses the shared /dev/video10 device."""
    base_s, _ = split_suite_wm(suite_spec)
    return base_s in VIDEO10_SUITES
# Python suites that start their own GpuX(ECEF_TEST_DISPLAY) and report via stdout/exit code.
SELF_DISPLAY_SUITES: set[str] = {
    "host-tests", "fullscreen-xfwm4", "fullscreen-exwm",
    "video-pixels-matrix", "vaapi-modifier", "goldens", "screencast", "cuj",
}
HARNESS_FAIL_PREFIXES = ("harness-", "sanitizer")

def _find_cached_emacs(variant: str) -> str:
    base = os.environ.get("ECEF_EWM_EMACS_DIR") or os.path.expanduser("~/.cache/ecef-test-emacs")
    cand = os.path.join(base, variant, "bin", "emacs")
    if os.path.isfile(cand) and os.access(cand, os.X_OK):
        return cand
    return cand


DEFAULT_PGTK_EMACS = _find_cached_emacs("pgtk")
DEFAULT_PWAYL_EMACS = _find_cached_emacs("pwayl")


def display_active(disp: str) -> bool:
    env = os.environ.copy()
    env["DISPLAY"] = disp
    r = subprocess.run(
        ["xdpyinfo"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    return r.returncode == 0


def probe_free_displays(count: int) -> list[str]:
    cur = os.environ.get("DISPLAY", "")
    found = []
    for n in range(ALLOWED_DISPLAY_MIN, ALLOWED_DISPLAY_MAX + 1):
        if len(found) >= count:
            break
        disp = f":{n}"
        if disp == cur:
            continue
        if os.path.exists(f"/tmp/.X{n}-lock") or os.path.exists(f"/tmp/.X11-unix/X{n}"):
            continue
        if not display_active(disp):
            found.append(disp)
    return found


def load_quarantine(path: Path) -> dict[str, set[str]]:
    quar: dict[str, set[str]] = {}
    if not path.exists():
        return quar
    for lineno, raw in enumerate(path.read_text(errors="replace").splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line or ":" not in line:
            continue
        suite, check = (part.strip() for part in line.split(":", 1))
        if not suite or not check:
            continue
        if suite not in LIVE_NET_SUITES:
            print(
                f"Warning: {path}:{lineno}: refusing to quarantine hermetic suite {suite!r}",
                file=sys.stderr,
            )
            continue
        quar.setdefault(suite, set()).add(check)
    return quar


def split_quarantined(
    suite: str, fail_lines: list[str], quarantine: dict[str, set[str]]
) -> tuple[list[str], list[str]]:
    allowed = quarantine.get(suite) if suite in LIVE_NET_SUITES else None
    if not allowed:
        return list(fail_lines), []
    unquar, quar = [], []
    for line in fail_lines:
        parts = line.split(None, 2)
        check = parts[1] if len(parts) >= 2 else ""
        if any(fnmatch.fnmatchcase(check, pat) for pat in allowed) and not check.startswith(HARNESS_FAIL_PREFIXES):
            quar.append(line)
        else:
            unquar.append(line)
    return unquar, quar


def count_results(out_dir: Path, result_name: str) -> tuple[int, int, list[str], list[str]]:
    res_file = out_dir / f"{result_name}.result"
    # qa-run.sh stores per-part results under out_dir/results/*.result while
    # run-test.sh leaves only the last part in out_dir/qa.result.
    parts = sorted((out_dir / "results").glob("*.result")) if (out_dir / "results").is_dir() else []
    lines: list[str] = []
    if parts:
        for p in parts:
            lines.extend(p.read_text(errors="replace").splitlines())
    elif res_file.exists():
        lines = res_file.read_text(errors="replace").splitlines()
    else:
        return 0, 0, [], []
    passes = sum(1 for l in lines if l.startswith("PASS "))
    fails = [l for l in lines if l.startswith("FAIL ")]
    skips = [l for l in lines if l.startswith("SKIP ")]
    return passes, len(fails), fails, skips


def split_suite_wm(suite_spec: str) -> tuple[str, str | None]:
    """Split 'mouse@xfwm4' -> ('mouse', 'xfwm4') or 'mouse' -> ('mouse', None)."""
    if "@" in suite_spec:
        base, wm = suite_spec.split("@", 1)
        return base, wm
    return suite_spec, None


def expand_suites_for_wm(suites: list[str], wm_opt: str) -> list[str]:
    """Expand suite names according to --wm (default|none|xfwm4|mutter-like|exwm|all)."""
    out: list[str] = []
    for s in suites:
        base, explicit_wm = split_suite_wm(s)
        if explicit_wm is not None:
            out.append(s)
            continue
        if wm_opt == "default":
            if base in WM_SENSITIVE_SUITES:
                out.append(f"{base}@xfwm4")
            else:
                out.append(base)
        elif wm_opt == "all":
            if base in WM_SENSITIVE_SUITES:
                for w in WM_MATRIX:
                    out.append(f"{base}@{w}")
            else:
                out.append(base)
        elif wm_opt == "none":
            out.append(base)
        else:
            if base in HEADLESS_SUITES or base in SELF_DISPLAY_SUITES:
                out.append(base)
            else:
                out.append(f"{base}@{wm_opt}")
    return out


_EWM_SUITES = (
    "ewm-real", "ewm-perm-edge", "ewm-features", "ewm-media", "ewm-media-download",
    "ewm-player", "ewm-soak", "ewm-ime", "ewm-focus-fuzz", "ewm-hidpi",
    "hidden-resources-ewm",
)


def _skip_missing_variant_result(
    suite: str, suite_spec: str, out_dir: Path, disp: str, res_name: str, reason: str,
) -> dict:
    log_path = out_dir / f"{suite_spec}.log"
    log_path.write_text(f"SKIP {suite} {reason}\n")
    (out_dir / f"{res_name}.result").write_text(f"SKIP {suite} {reason}\n")
    return {
        "suite": suite_spec,
        "disp": disp,
        "rc": 0,
        "ok": True,
        "skipped": True,
        "skip_reason": reason,
        "live_net": False,
        "passes": 0,
        "fails": 0,
        "fail_lines": [],
        "quarantined": 0,
        "quarantined_lines": [],
        "dur": 0.0,
        "log": str(log_path),
        "result_name": res_name,
    }


def run_one(
    suite_spec: str,
    disp: str,
    test_dir: Path,
    base_out: Path,
    emacs: str,
    quarantine: dict[str, set[str]] | None = None,
) -> dict:
    suite, wm_mode = split_suite_wm(suite_spec)
    out_dir = base_out / suite_spec
    out_dir.mkdir(parents=True, exist_ok=True)
    env = test_isolation.build_clean_env(
        keep_home=True,
        preserve_xauth=True,
        inherit_private_audio=True,
    )
    env["ECEF_TEST_DISPLAY"] = disp
    env["ECEF_TEST_OUT_DIR"] = str(out_dir)
    if wm_mode == "ime":
        env.pop("ECEF_TEST_WM", None)
    elif wm_mode:
        env["ECEF_TEST_WM"] = wm_mode
    elif suite == "journeys":
        env["ECEF_TEST_WM"] = "xfwm4"
    else:
        env.pop("ECEF_TEST_WM", None)
    if emacs:
        env["ECEF_TEST_EMACS"] = emacs

    cmd = [str(test_dir / ("ime-run.sh" if wm_mode == "ime" else "run-test.sh")), suite]
    result_name = suite
    exit_code_only = False
    if suite in _EWM_SUITES or (suite.endswith("-pwayl") and suite[: -len("-pwayl")] in _EWM_SUITES):
        is_pwayl = suite.endswith("-pwayl")
        ewm_base = suite[: -len("-pwayl")] if is_pwayl else suite
        sh_name = "ewm-real" if ewm_base == "ewm-soak" else ewm_base
        result_name = "ewm-real" if ewm_base == "ewm-soak" else ewm_base
        env_var = "ECEF_TEST_EMACS_PWAYL" if is_pwayl else "ECEF_TEST_EMACS_PGTK"
        default_bin = DEFAULT_PWAYL_EMACS if is_pwayl else DEFAULT_PGTK_EMACS
        make_hint = "make test-emacs-pwayl" if is_pwayl else "make test-emacs-pgtk"
        cand = env.get(env_var, "").strip()
        if not cand and os.path.isfile(default_bin) and os.access(default_bin, os.X_OK):
            cand = default_bin
        resolved = shutil.which(cand) if cand else None
        if not resolved:
            reason = (
                f"{env_var} not set (run '{make_hint}')"
                if not cand
                else f"{env_var} not executable: {cand} (run '{make_hint}')"
            )
            return _skip_missing_variant_result(suite, suite_spec, out_dir, disp, result_name, reason)
        cmd = [str(test_dir / f"{sh_name}.sh")]
        if ewm_base == "ewm-soak":
            env.setdefault("ECEF_EWM_SOAK_SECS", "120")
        env["ECEF_EWM_EMACS"] = resolved
    elif suite in ("ime", "ime-spot", "ime-restart", "office-ime"):
        cmd = [str(test_dir / "ime-run.sh"), suite]
        if suite == "ime-restart":
            env["ECEF_TEST_IME_RESTART"] = "1"
    elif suite == "host-tests":
        cmd = ["python3", str(test_dir.parent / "host" / "test" / "test_host.py")]
        exit_code_only = True
    elif suite == "fullscreen-xfwm4":
        cmd = ["python3", str(test_dir.parent / "host" / "test" / "test_fullscreen_xfwm4.py")]
        exit_code_only = True
    elif suite == "fullscreen-exwm":
        cmd = ["python3", str(test_dir.parent / "host" / "test" / "test_fullscreen_exwm.py")]
        exit_code_only = True
    elif suite == "video-pixels":
        env.setdefault("ECEF_VIDEO_PIXELS_QUICK", "1")
    elif suite == "video-pixels-matrix":
        cmd = [
            "python3", str(test_dir / "video_pixels.py"), "matrix",
            "--display", disp,
            "--emacs", emacs,
            "--out-dir", str(out_dir),
        ]
        exit_code_only = True
    elif suite == "goldens":
        cmd = [
            "python3", str(test_dir / "goldens.py"), "--run",
            "--display", disp,
            "--emacs", emacs,
            "--out-dir", str(out_dir),
        ]
        exit_code_only = True
    elif suite == "vaapi-modifier":
        cmd = [
            "python3", str(test_dir / "vaapi" / "vaapi_modifier_test.py"),
            "--display", disp,
        ]
        exit_code_only = True
    elif suite == "wpt-smoke":
        cmd = [
            "python3", str(test_dir / "wpt-smoke" / "run-wpt-smoke.py"),
            "--display", disp,
            "--emacs", emacs,
            "--out", str(out_dir),
            "--result-file", str(out_dir / "wpt-smoke.result"),
        ]
    elif suite == "ua-client-hints":
        cmd = [
            "python3", str(test_dir / "ua_client_hints_test.py"),
            "--display", disp,
            "--out", str(out_dir),
        ]
        exit_code_only = True
    elif suite == "screencast":
        cmd = [
            "python3", str(test_dir / "screencast" / "screencast_test.py"),
            "--display", disp,
            "--modes", "wayland", "x11",
        ]
        exit_code_only = True
    elif suite == "cuj":
        if wm_mode == "hidpi":
            cmd = [
                "python3", str(test_dir / "cuj" / "runner.py"),
                "--engine", "ecef",
                "--wm", "xfwm4",
                "--hidpi", "2",
                "--display", disp,
                "--emacs", emacs,
            ]
        elif wm_mode in ("ewm", "ewm-pgtk", "ewm-pwayl"):
            cmd = [
                "python3", str(test_dir / "cuj" / "runner.py"),
                "--engine", "ecef",
                "--wm", wm_mode,
            ]
        else:
            cmd = [
                "python3", str(test_dir / "cuj" / "runner.py"),
                "--engine", "ecef",
                "--wm", wm_mode or "xfwm4",
                "--display", disp,
                "--emacs", emacs,
            ]
            if wm_mode in (None, "xfwm4"):
                cmd.append("--include-live")
        exit_code_only = True
    elif suite == "gpu-required":
        cmd = [str(test_dir / "gpu-required.sh")]
    elif suite == "gpu-x-test":
        cmd = ["python3", str(test_dir / "gpu-x-test.py")]
        exit_code_only = True
    elif suite == "release-gate-test":
        cmd = ["python3", str(test_dir / "release-gate-test.py")]
        exit_code_only = True
    elif suite == "yt-nav":
        env.setdefault("ECEF_TEST_TIMEOUT", "500")
    elif suite == "youtube-human":
        env.setdefault("ECEF_TEST_TIMEOUT", "600")
    elif suite == "qa":
        cmd = [str(test_dir / "qa-run.sh")]
        env["QA_RESULTS"] = str(out_dir / "results")
    elif suite == "camera":
        env.setdefault("ECEF_TEST_TIMEOUT", "160")
    elif suite == "office":
        env.setdefault("ECEF_TEST_TIMEOUT", "240")
    elif suite == "stress":
        env.setdefault("ECEF_TEST_TIMEOUT", "180")

    t0 = time.monotonic()
    log_path = out_dir / f"{suite_spec}.log"
    with open(log_path, "wb") as logf:
        proc = subprocess.run(
            cmd, env=env, stdin=subprocess.DEVNULL, stdout=logf, stderr=subprocess.STDOUT
        )
    rc = proc.returncode
    dur = time.monotonic() - t0

    if exit_code_only:
        text = log_path.read_text(errors="replace")
        log_skips = [
            l.strip() for l in text.splitlines()
            if l.strip().startswith("[SKIP]") or l.strip().startswith("SKIP ") or l.strip().startswith("SKIP:")
        ]
        if rc == 77:
            skip_line = next((l for l in text.splitlines() if "SKIP" in l), "skipped (rc=77)")
            passes, nfail, fail_lines, quar_lines, nquar = 0, 0, [], [], 0
            skipped, skip_reason, ok = True, skip_line.strip(), True
            skip_lines = log_skips or [skip_line.strip()]
        else:
            pass_cnt = sum(1 for l in text.splitlines() if l.strip().startswith("[PASS]"))
            passes = pass_cnt if pass_cnt > 0 else (1 if rc == 0 else 0)
            fail_lines = [] if rc == 0 else [f"FAIL {suite_spec} exit status {rc} (see {log_path})"]
            quar_lines, nfail, nquar = [], len(fail_lines), 0
            skipped, skip_reason, ok = False, "", (rc == 0)
            skip_lines = log_skips
    else:
        passes, _raw_nfail, raw_fail_lines, skip_lines = count_results(out_dir, result_name)
        fail_lines, quar_lines = split_quarantined(suite, raw_fail_lines, quarantine or {})
        nfail = len(fail_lines)
        nquar = len(quar_lines)
        skipped = rc == 0 and nfail == 0 and nquar == 0 and passes == 0 and bool(skip_lines)
        skip_reason = skip_lines[0][5:].strip() if skipped else ""
        only_quarantined = nfail == 0 and nquar > 0 and rc in (0, 1) and passes > 0
        ok = (rc == 0 and nfail == 0 and (passes > 0 or skipped)) or only_quarantined

    return {
        "suite": suite_spec,
        "disp": disp,
        "rc": rc,
        "ok": ok,
        "skipped": skipped,
        "skip_reason": skip_reason,
        "skip_lines": skip_lines,
        "live_net": suite in LIVE_NET_SUITES,
        "passes": passes,
        "fails": nfail,
        "fail_lines": fail_lines,
        "quarantined": nquar,
        "quarantined_lines": quar_lines,
        "dur": dur,
        "log": str(log_path),
        "result_name": result_name,
    }


def run_with_retries(
    suite_spec: str,
    disp: str,
    test_dir: Path,
    base_out: Path,
    emacs: str,
    max_retries: int,
    quarantine: dict[str, set[str]],
) -> dict:
    base_suite, _ = split_suite_wm(suite_spec)
    effective_retries = max(0, max_retries) if base_suite in LIVE_NET_SUITES else 0
    total_dur = 0.0
    retry_fail_lines: list[str] = []
    seen_fail_checks: set[str] = set()
    res: dict = {}

    for attempt in range(1, effective_retries + 2):
        res = run_one(suite_spec, disp, test_dir, base_out, emacs, quarantine)
        total_dur += res["dur"]
        if res["ok"]:
            break
        for fl in res["fail_lines"]:
            key = fl.split(None, 2)[1] if len(fl.split(None, 2)) >= 2 else fl
            if key not in seen_fail_checks:
                seen_fail_checks.add(key)
                retry_fail_lines.append(fl)
        if attempt <= effective_retries:
            print(
                f"  [RETRY {attempt}/{effective_retries}] {suite_spec:<14} "
                f"{res['fails']} fail (rc={res['rc']}) ({disp})",
                flush=True,
            )

    attempts = attempt
    if not res["ok"]:
        status = "FAIL"
        flaky_checks = 0
    elif res.get("skipped"):
        status = "SKIP"
        flaky_checks = 0
    elif attempts > 1:
        status = "FLAKY"
        flaky_checks = max(1, len(retry_fail_lines))
    elif res["quarantined"] > 0:
        status = "QUAR"
        flaky_checks = 0
    else:
        status = "PASS"
        flaky_checks = 0

    res["status"] = status
    res["attempts"] = attempts
    res["dur"] = total_dur
    res["flaky_checks"] = flaky_checks
    res["retry_fail_lines"] = retry_fail_lines
    return res


def append_flake_history(path: Path, results: list[dict]) -> None:
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a", encoding="utf-8") as fh:
        for r in results:
            rec = {
                "timestamp": ts,
                "suite": r["suite"],
                "live_net": r["live_net"],
                "status": r["status"],
                "attempts": r["attempts"],
                "passes": r["passes"],
                "fails": r["fails"],
                "quarantined": r["quarantined"],
                "flaky_checks": r["flaky_checks"],
                "dur": round(r["dur"], 2),
                "skip_reason": r.get("skip_reason", ""),
                "skip_lines": r.get("skip_lines", []),
                "retry_fail_lines": r["retry_fail_lines"],
                "quarantined_lines": r["quarantined_lines"],
            }
            fh.write(json.dumps(rec) + "\n")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--tier", choices=["1", "2", "all"], help="Run tier 1, tier 2, or all")
    ap.add_argument(
        "--wm",
        choices=["default", "none", "xfwm4", "mutter-like", "exwm", "all"],
        default="default",
        help="X11 WM policy (default: xfwm4 click-to-focus for WM-sensitive suites; all: full matrix)",
    )
    ap.add_argument("--emacs", default="", help="Path to Emacs binary")
    ap.add_argument("--jobs", type=int, default=0, help=f"Max parallel X11 workers (1..{MAX_WORKERS})")
    ap.add_argument("--serial", action="store_true", help="Run all suites serially (debug mode)")
    ap.add_argument("--retries", type=int, default=2, help="Retries for live-net suites only")
    ap.add_argument("--flake-history", default="", help="Flake history JSONL path")
    ap.add_argument("--quarantine-file", default="", help="Quarantine list path")
    ap.add_argument("suites", nargs="*", help="Explicit list of suites (optional @wm suffix)")
    args = ap.parse_args()

    if args.suites:
        raw_suites = args.suites
    elif args.tier == "all":
        raw_suites = TIER1 + TIER2
    elif args.tier == "2":
        raw_suites = list(TIER2)
    else:
        raw_suites = list(TIER1)
    suites = expand_suites_for_wm(raw_suites, args.wm)

    test_dir = Path(__file__).resolve().parent
    root_dir = test_dir.parent.parent
    notk_cached = _find_cached_emacs("notk")
    if os.path.isfile(notk_cached) and os.access(notk_cached, os.X_OK):
        default_emacs = notk_cached
    else:
        default_emacs = str(root_dir / "build-notk" / "src" / "emacs")
        if not os.path.exists(default_emacs):
            default_emacs = shutil.which("emacs") or default_emacs
    emacs = args.emacs or os.environ.get("ECEF_TEST_EMACS") or os.environ.get("EMACS") or default_emacs
    base_out = Path(os.environ.get("ECEF_TEST_OUT_DIR", f"/tmp/ecef-test-suite-{os.getpid()}"))
    base_out.mkdir(parents=True, exist_ok=True)
    history_path = Path(
        args.flake_history
        or os.environ.get("ECEF_TEST_FLAKE_HISTORY")
        or (test_dir / "flake-history.jsonl")
    )
    quar_path = Path(
        args.quarantine_file
        or os.environ.get("ECEF_TEST_QUARANTINE")
        or (test_dir / "quarantine.txt")
    )
    quarantine = load_quarantine(quar_path)

    disp_env = os.environ.get("ECEF_TEST_DISPLAYS", "").strip()
    env_disp_list = [validate_display(d) for d in re.split(r"[\s,]+", disp_env) if d] if disp_env else []
    default_jobs = len(env_disp_list) if env_disp_list else 4
    req_jobs = 1 if args.serial else (args.jobs or int(os.environ.get("ECEF_TEST_JOBS", str(default_jobs))))
    x_suites = [s for s in suites if not is_headless_suite(s)]
    jobs = max(1, min(MAX_WORKERS, req_jobs, max(1, len(x_suites))))

    need_x = bool(x_suites)
    need_prestart_x = any(
        split_suite_wm(s)[0] not in SELF_DISPLAY_SUITES
        for s in x_suites
    )
    if not need_x:
        displays = ["headless"]
    elif env_disp_list:
        displays = env_disp_list[:jobs]
    else:
        displays = probe_free_displays(jobs)
    if not displays:
        print(
            f"No free X displays found in :{ALLOWED_DISPLAY_MIN}-:{ALLOWED_DISPLAY_MAX}.",
            file=sys.stderr,
        )
        return 2

    started_gpux: dict[str, GpuX] = {}

    def stop_disp(disp: str) -> None:
        g = started_gpux.pop(disp, None)
        if not g:
            return
        g.stop()
        for _ in range(20):
            if not display_active(disp):
                break
            time.sleep(0.05)

    def start_disp(disp: str) -> None:
        last_err: Exception | None = None
        for _attempt in range(2):
            try:
                started_gpux[disp] = GpuX(disp).start()
                return
            except RuntimeError as exc:
                last_err = exc
                time.sleep(0.5)
        assert last_err is not None
        raise last_err

    audio_rig = None
    try:
        audio_rig = test_isolation.PrivateAudioRig()
        os.environ.update(audio_rig.start(reuse_existing=True))
    except Exception:
        audio_rig = None

    def cleanup(*_args) -> None:
        for d in list(started_gpux.keys()):
            stop_disp(d)
        if audio_rig is not None:
            audio_rig.stop()

    signal.signal(signal.SIGTERM, lambda s, f: (cleanup(), sys.exit(128 + s)))
    signal.signal(signal.SIGINT, lambda s, f: (cleanup(), sys.exit(128 + s)))

    try:
        print(
            f"Running {len(suites)} suite(s) across {len(displays)} display(s) "
            f"({' '.join(displays)}); out={base_out}",
            flush=True,
        )
        # Pre-start GPU X displays sequentially so multiple gnome-shell
        # instances do not contend on DRM/D-Bus during startup.
        ready_displays: list[str] = []
        if not need_x:
            ready_displays = ["headless"]
        elif not need_prestart_x:
            ready_displays = list(displays)
        else:
            for d in displays:
                if not display_active(d):
                    try:
                        start_disp(d)
                    except RuntimeError as exc:
                        print(f"warning: failed to start {d}: {exc}", flush=True)
                        continue
                elif not has_dri3(d):
                    print(f"warning: {d} has no DRI3", flush=True)
                ready_displays.append(d)
        if not ready_displays:
            print("Failed to start any GPU X display.", file=sys.stderr)
            return 2
        displays = ready_displays

        disp_q: queue.Queue[str] = queue.Queue()
        for d in displays:
            disp_q.put(d)

        # Resource locks acquired in fixed order: video10 -> live_net -> (headless | display)
        # to guarantee deadlock-free parallel execution.
        video10_lock = threading.Lock()
        live_net_sem = threading.Semaphore(1 if args.serial else LIVE_NET_MAX_CONCURRENT)
        headless_sem = threading.Semaphore(1 if args.serial else HEADLESS_MAX_CONCURRENT)
        gpux_lock = threading.Lock()

        def _run_on_resource(s: str) -> dict:
            base_s, _ = split_suite_wm(s)
            if is_headless_suite(s):
                with headless_sem:
                    res = run_with_retries(s, "headless", test_dir, base_out, emacs, args.retries, quarantine)
                    print(
                        f"  [{res['status']:<5}] {s:<26} {res['passes']:>3} pass  "
                        f"{res['fails']:>2} fail  {res['dur']:5.1f}s  (headless)",
                        flush=True,
                    )
                    return res
            d = disp_q.get()
            try:
                if base_s in SELF_DISPLAY_SUITES:
                    with gpux_lock:
                        stop_disp(d)
                elif d != "headless":
                    with gpux_lock:
                        if not display_active(d):
                            start_disp(d)
                res = run_with_retries(s, d, test_dir, base_out, emacs, args.retries, quarantine)
                print(
                    f"  [{res['status']:<5}] {s:<26} {res['passes']:>3} pass  "
                    f"{res['fails']:>2} fail  {res['dur']:5.1f}s  ({d})",
                    flush=True,
                )
                return res
            finally:
                disp_q.put(d)

        def worker(s: str) -> dict:
            base_s, _ = split_suite_wm(s)
            need_v10 = uses_video10(s)
            need_net = base_s in LIVE_NET_SUITES
            v10_fd = None
            if need_v10:
                video10_lock.acquire()
                try:
                    v10_fd = open(
                        os.environ.get("ECEF_VIDEO10_LOCK", "/tmp/ecef-video10.lock"),
                        "a+",
                        encoding="utf-8",
                    )
                    fcntl.flock(v10_fd.fileno(), fcntl.LOCK_EX)
                except OSError:
                    if v10_fd is not None:
                        v10_fd.close()
                        v10_fd = None
            try:
                if need_net:
                    live_net_sem.acquire()
                try:
                    return _run_on_resource(s)
                finally:
                    if need_net:
                        live_net_sem.release()
            finally:
                if v10_fd is not None:
                    try:
                        fcntl.flock(v10_fd.fileno(), fcntl.LOCK_UN)
                    except OSError:
                        pass
                    v10_fd.close()
                if need_v10:
                    video10_lock.release()

        scheduled = schedule_suites(suites)
        if args.serial:
            par_suites: list[str] = []
            ser_suites = scheduled
        else:
            par_suites = [s for s in scheduled if s not in SERIAL_SUITES and split_suite_wm(s)[0] not in SERIAL_SUITES]
            ser_suites = [s for s in scheduled if s in SERIAL_SUITES or split_suite_wm(s)[0] in SERIAL_SUITES]
        t0 = time.monotonic()
        results: list[dict] = []
        if par_suites:
            par_headless = [s for s in par_suites if is_headless_suite(s)]
            par_x11 = [s for s in par_suites if not is_headless_suite(s)]
            futs: list[concurrent.futures.Future] = []
            # Run headless suites in a dedicated pool so X11 suites waiting on
            # disp_q never cause head-of-line blocking for headless EWM runs.
            with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(displays))) as ex_x11, \
                 concurrent.futures.ThreadPoolExecutor(max_workers=max(1, HEADLESS_MAX_CONCURRENT)) as ex_hl:
                for s in par_x11:
                    futs.append(ex_x11.submit(worker, s))
                for s in par_headless:
                    futs.append(ex_hl.submit(worker, s))
                for fut in concurrent.futures.as_completed(futs):
                    results.append(fut.result())
        if ser_suites:
            for d in list(started_gpux.keys()):
                if d != displays[0]:
                    stop_disp(d)
            for s in ser_suites:
                results.append(worker(s))
        wall = time.monotonic() - t0
    finally:
        cleanup()

    by_name = {r["suite"]: r for r in results}
    ordered = [by_name[s] for s in suites]
    append_flake_history(history_path, ordered)

    tot_pass = sum(r["passes"] for r in ordered)
    tot_fail = sum(r["fails"] for r in ordered)
    n_pass = sum(1 for r in ordered if r["status"] == "PASS")
    n_skip = sum(1 for r in ordered if r["status"] == "SKIP")
    n_fail = sum(1 for r in ordered if r["status"] == "FAIL")
    all_ok = n_fail == 0

    print()
    print(f"{'Suite':<26} {'Status':<6} {'Pass':>5} {'Fail':>5} {'Time':>7}  Display")
    print("-" * 64)
    for r in ordered:
        print(
            f"{r['suite']:<26} {r['status']:<6} {r['passes']:>5} "
            f"{r['fails']:>5} {r['dur']:>6.1f}s  {r['disp']}"
        )
    print("-" * 64)
    print(f"{'TOTAL':<26} {'PASS' if all_ok else 'FAIL':<6} {tot_pass:>5} {tot_fail:>5} {wall:>6.1f}s  (wall)")
    print(f"Summary: {n_pass} PASS, {n_skip} SKIP, {n_fail} FAIL  (history: {history_path})")

    if n_fail > 0:
        print("\nFailures:")
        for r in ordered:
            if r["status"] == "FAIL":
                print(f"  {r['suite']} (rc={r['rc']}, log={r['log']}):")
                for fl in r["fail_lines"][:15]:
                    print(f"    {fl}")
                if not r["fail_lines"]:
                    print(f"    (no FAIL lines in .result; see {r['log']})")

    if all_ok and "ECEF_TEST_OUT_DIR" not in os.environ and not os.environ.get("ECEF_TEST_KEEP"):
        shutil.rmtree(base_out, ignore_errors=True)
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
