#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Test-impact selector mapping changed files to a fast-gate execution plan.

Usage:
  python3 tests/test_impact.py --base v1.1.0 --json
  python3 tests/test_impact.py --files lisp/ecef.el host/x11_embed.cpp
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))
from suite_order import suite_schedule_group  # noqa: E402

PROJ_DIR = TESTS_DIR.parent

ALWAYS_CORE_SUITES: tuple[str, ...] = (
    "lifecycle",
    "embed",
    "keys",
)

# Include a headless EWM smoke suite alongside the core X11 suites in every
# non-doc fast-gate impact plan.
ALWAYS_EWM_PWAYL_SUITES: tuple[str, ...] = (
    "ewm-real-pwayl",
)

# Module/IPC/lifecycle/input-focused sanitizer subset (~18 suites) covering all
# C11 ecef-module.c and host IPC/focus/lifecycle paths without spending 65% of
# fast-gate sanitizer time on pure JS/DOM suites.
FAST_SAN_SUITES: tuple[str, ...] = (
    "lifecycle",
    "embed",
    "keys",
    "mouse",
    "nonblocking",
    "dialogs",
    "popups",
    "permissions",
    "perm-edge",
    "focus",
    "focus-race",
    "focus-fuzz",
    "downloads-ext",
    "ime-spot",
    "ime-hang",
    "camera",
    "webrtc",
    "scroll-e2e",
)

DOCS_PREFIXES = ("docs/", "doc/")
DOCS_FILES = {"README.md", "CHANGELOG.md", "AGENTS.md", "LICENSE", "CONTRIBUTING.md"}


def is_doc_path(path: str) -> bool:
    p = path.strip().lstrip("./")
    return p in DOCS_FILES or any(p.startswith(pref) for pref in DOCS_PREFIXES)


def changed_files_since(base_ref: str, repo_dir: Path = PROJ_DIR) -> list[str]:
    r = subprocess.run(
        ["git", "diff", "--name-only", f"{base_ref}..HEAD"],
        cwd=str(repo_dir), capture_output=True, text=True, check=True,
    )
    return [line.strip() for line in r.stdout.splitlines() if line.strip()]


def _add_unique(dst: list[str], items: tuple[str, ...] | list[str]) -> None:
    seen = set(dst)
    for it in items:
        if it not in seen:
            seen.add(it)
            dst.append(it)


def compute_impact_plan(changed_files: list[str]) -> dict:
    """Return a minimal authoritative fast-gate plan for `changed_files`."""
    files = [f.strip().lstrip("./") for f in changed_files if f.strip()]
    if not files:
        return {
            "changed_files": [],
            "docs_only": False,
            "full_fallback": True,
            "hermetic_suites": [],
            "extended_suites": [],
            "san_suites": list(FAST_SAN_SUITES),
            "steps": {
                "lint": True, "ctest": True, "fuzz": True, "ceftests": False,
                "dist_smoke": False, "ihd_contract": True, "vaapi_modifier": True,
                "wm_matrix": True, "wayland_session": True,
            },
        }

    if all(is_doc_path(f) for f in files):
        return {
            "changed_files": files,
            "docs_only": True,
            "full_fallback": False,
            "hermetic_suites": [],
            "extended_suites": [],
            "san_suites": [],
            "steps": {
                "lint": True, "ctest": False, "fuzz": False, "ceftests": False,
                "dist_smoke": False, "ihd_contract": False, "vaapi_modifier": False,
                "wm_matrix": False, "wayland_session": False,
            },
        }

    hermetic: list[str] = list(ALWAYS_CORE_SUITES)
    extended: list[str] = list(ALWAYS_EWM_PWAYL_SUITES)
    san_needed = False
    steps = {
        "lint": True,
        "ctest": True,
        "fuzz": False,
        "ceftests": False,
        "dist_smoke": False,
        "ihd_contract": False,
        "vaapi_modifier": False,
        "wm_matrix": False,
        "wayland_session": False,
    }

    for f in files:
        if is_doc_path(f):
            continue
        if f.startswith("lisp/"):
            _add_unique(hermetic, (
                "daily-driver-lisp", "daily-driver", "features", "hints", "caret",
                "scroll-e2e", "permissions", "perm-edge", "dialogs", "popups",
                "downloads-ext", "ui-prompts", "search-submit", "office", "community",
            ))
            _add_unique(extended, ("ewm-features-pwayl", "ewm-features"))
            if "ecef-media" in f:
                _add_unique(hermetic, ("media-download",))
                _add_unique(extended, ("ewm-media-download-pwayl", "ewm-media-download"))
            if "ecef-player" in f:
                _add_unique(hermetic, ("player",))
                _add_unique(extended, ("ewm-player-pwayl", "ewm-player"))
            if "ecef.el" in f or "hints" in f or "caret" in f:
                steps["wm_matrix"] = True
        elif f.startswith("module/") or f.startswith("protocol/"):
            san_needed = True
            steps["fuzz"] = True
            _add_unique(hermetic, ("nonblocking", "focus-race", "dialogs", "popups", "permissions"))
            _add_unique(extended, ("host-tests", "procs"))
        elif f.startswith("host/"):
            san_needed = True
            _add_unique(hermetic, ("nonblocking", "focus", "focus-race", "dialogs", "popups"))
            _add_unique(extended, ("host-tests", "hidden-resources@xfwm4", "hidden-resources@exwm"))
            if any(k in f for k in ("x11_embed", "xcb_filter", "keys")):
                steps["wm_matrix"] = True
                steps["ceftests"] = True
                _add_unique(hermetic, ("mouse", "mouse-ext", "click-blur", "escape-modal", "ime-spot", "ime-hang", "scale", "xsettings-scale"))
                _add_unique(extended, ("exwm-full", "exwm-hidpi", "exwm-crash", "exwm-switch", "exwm-wsdel", "ime", "ime@exwm"))
            if any(k in f for k in ("wayland", "ewm")):
                steps["fuzz"] = True
                steps["wayland_session"] = True
                _add_unique(extended, ("ewm-real-pwayl", "ewm-features-pwayl", "ewm-ime-pwayl", "ewm-real", "ewm-features", "ewm-ime"))
            if any(k in f for k in ("vaapi", "video", "media", "drm")):
                steps["ihd_contract"] = True
                steps["vaapi_modifier"] = True
                steps["wayland_session"] = True
                _add_unique(hermetic, ("video", "video-pixels", "hwdec-mse", "gpu-required"))
                _add_unique(extended, ("ewm-media-pwayl", "video-pixels-matrix", "ewm-media"))
            if any(k in f for k in ("hls_parser", "media_sniffer", "media_downloader")):
                steps["fuzz"] = True
                _add_unique(hermetic, ("media-download",))
                _add_unique(extended, ("ewm-media-download-pwayl", "ewm-media-download"))
        elif f.startswith("scripts/patches/") or f.startswith("scripts/cef-args"):
            san_needed = True
            steps["ihd_contract"] = True
            steps["vaapi_modifier"] = True
            steps["ceftests"] = True
            steps["wayland_session"] = True
            _add_unique(hermetic, ("video", "video-pixels", "hwdec-mse", "wpt-smoke"))
            _add_unique(extended, ("video-pixels-matrix", "ewm-media", "ewm-media-pwayl"))
        elif f in ("Makefile", "CMakeLists.txt") or f.startswith("scripts/pack-upload"):
            steps["dist_smoke"] = True
        elif f.startswith("tests/vaapi/"):
            steps["ihd_contract"] = True
            steps["vaapi_modifier"] = True
        elif f.startswith("tests/") and f.endswith(".el"):
            suite = Path(f).stem
            if suite not in ("test-init", "ecef-test-lib", "doc-sync-test", "qa-impl", "soak"):
                _add_unique(hermetic, (suite,))
        elif f.startswith("tests/") or f.startswith("scripts/"):
            _add_unique(hermetic, ("nonblocking",))

    # Preserve stable scheduling group order for extended suites.
    extended.sort(key=suite_schedule_group)

    return {
        "changed_files": files,
        "docs_only": False,
        "full_fallback": False,
        "hermetic_suites": hermetic,
        "extended_suites": extended,
        "san_suites": list(FAST_SAN_SUITES) if san_needed else [],
        "steps": steps,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Compute minimal impacted fast-gate tests for changed files")
    ap.add_argument("--base", default="", help="Git base ref for 'git diff --name-only <base>..HEAD'")
    ap.add_argument("--files", nargs="*", default=[], help="Explicit list of changed file paths")
    ap.add_argument("--json", action="store_true", help="Emit JSON plan")
    args = ap.parse_args(argv)

    if args.files:
        files = list(args.files)
    elif args.base:
        files = changed_files_since(args.base)
    else:
        files = []

    plan = compute_impact_plan(files)
    if args.json:
        print(json.dumps(plan, indent=2))
    else:
        print(f"docs_only={plan['docs_only']} hermetic={len(plan['hermetic_suites'])} "
              f"extended={len(plan['extended_suites'])} san={len(plan['san_suites'])}")
        active = [k for k, v in plan["steps"].items() if v]
        print(f"steps={','.join(active)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
