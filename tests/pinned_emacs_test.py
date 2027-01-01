#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic tests for tests/pinned_emacs.py and its use by the test scripts."""

from __future__ import annotations

import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import pinned_emacs  # noqa: E402


def _stub(path: Path) -> str:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\nexit 0\n")
    path.chmod(0o755)
    return str(path)


class PinnedEmacsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="ecef-pinned-emacs-"))
        self.addCleanup(__import__("shutil").rmtree, self.tmp, True)
        self.path_emacs = _stub(self.tmp / "path-bin" / "emacs")
        env = {"ECEF_EWM_EMACS_DIR": str(self.tmp / "test-emacs"),
               "PATH": f"{self.tmp / 'path-bin'}:{os.environ['PATH']}"}
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)
        # Keep a real sibling ../build-notk (from an old checkout layout) out of the way.
        nb = mock.patch.object(pinned_emacs, "ECEF_ROOT", self.tmp / "ws" / "ecef")
        nb.start()
        self.addCleanup(nb.stop)

    def test_pinned_build_beats_emacs_on_path(self):
        pinned = _stub(self.tmp / "test-emacs" / "notk" / "bin" / "emacs")
        self.assertEqual(pinned_emacs.default_emacs(), pinned)

    def test_explicit_value_wins_verbatim(self):
        _stub(self.tmp / "test-emacs" / "notk" / "bin" / "emacs")
        self.assertEqual(pinned_emacs.default_emacs(None, "", "/no/such/emacs"), "/no/such/emacs")

    def test_sibling_build_notk_before_path(self):
        sibling = _stub(self.tmp / "ws" / "build-notk" / "src" / "emacs")
        self.assertEqual(pinned_emacs.default_emacs(), sibling)

    def test_path_only_without_pinned_or_sibling_build(self):
        self.assertEqual(pinned_emacs.default_emacs(), self.path_emacs)

    def test_xdg_cache_home_locates_pinned_dir(self):
        with mock.patch.dict(os.environ, {"XDG_CACHE_HOME": str(self.tmp / "xdg")}):
            os.environ.pop("ECEF_EWM_EMACS_DIR")
            self.assertEqual(pinned_emacs.pinned_emacs("pgtk"),
                             self.tmp / "xdg" / "ecef-test-emacs" / "pgtk" / "bin" / "emacs")


class NoPathEmacsFallbackTests(unittest.TestCase):
    def test_scripts_use_pinned_emacs_helper(self):
        # WHY: each script used to look for ../build-notk and then Emacs on
        # PATH (the developer's own Emacs), skipping the pinned test build.
        root = HERE.parent
        offenders = []
        for p in sorted([*root.glob("tests/**/*.py"), *root.glob("bench/*.py"), *root.glob("scripts/*.py")]):
            if p.name in ("pinned_emacs.py", Path(__file__).name):
                continue
            text = p.read_text(encoding="utf-8")
            if re.search(r"""which\(\s*["']emacs["']\s*\)|build-notk|emacs-browser""", text):
                offenders.append(str(p.relative_to(root)))
        self.assertEqual(offenders, [], "use tests/pinned_emacs.default_emacs() instead")


if __name__ == "__main__":
    unittest.main()
