# SPDX-License-Identifier: GPL-3.0-or-later
"""Pick the Emacs binary that ecef's tests and benchmarks run by default.

Order: explicit values (--emacs, ECEF_TEST_EMACS, EMACS), the pinned test
Emacs from `make test-emacs', a sibling ../build-notk development build,
and only then `emacs' on PATH.

WHY: Emacs on PATH is usually the developer's own build (or a broken one),
so results would depend on it.  The top-level CMakeLists.txt,
module/CMakeLists.txt, tests/run-test.sh and the Makefile use the same order.
"""

from __future__ import annotations

import os
import shutil
from pathlib import Path

ECEF_ROOT = Path(__file__).resolve().parent.parent


def test_emacs_dir() -> Path:
    """Return the pinned test Emacs directory (ECEF_EWM_EMACS_DIR or the XDG cache)."""
    cache = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    return Path(os.environ.get("ECEF_EWM_EMACS_DIR") or os.path.join(cache, "ecef-test-emacs"))


def pinned_emacs(variant: str = "notk") -> Path:
    """Return the pinned test Emacs binary for VARIANT (it may not exist)."""
    return test_emacs_dir() / variant / "bin" / "emacs"


def _executable(path: str) -> bool:
    return os.path.isfile(path) and os.access(path, os.X_OK)


def default_emacs(*explicit: str | None) -> str:
    """Return the Emacs to use: the first non-empty EXPLICIT value, else the pinned build.

    Explicit values are returned as given, so a wrong one fails loudly.
    Without one, falls back to a sibling ../build-notk build, then `emacs'
    on PATH, then the pinned path (so a missing build fails with a clear
    file name)."""
    for value in explicit:
        if value:
            return value
    for cand in (pinned_emacs(), ECEF_ROOT.parent / "build-notk" / "src" / "emacs"):
        if _executable(str(cand)):
            return str(cand)
    return shutil.which("emacs") or str(pinned_emacs())
