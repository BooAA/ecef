#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify doc/ecef-dev.info generation, node coverage, and zero-warning builds."""

from __future__ import annotations

import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DOC_DIR = REPO_ROOT / "doc"
DOCS_DIR = REPO_ROOT / "docs"

sys.dont_write_bytecode = True
_SPEC = importlib.util.spec_from_file_location("build_dev_texi", DOC_DIR / "build-dev-texi.py")
assert _SPEC and _SPEC.loader
build_dev_texi = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(build_dev_texi)


def write_version_texi(dest_dir: Path) -> None:
    """Write version.texi into DEST_DIR, like `make doc/version.texi'.

    WHY: doc/version.texi is generated and git-ignored, so a fresh checkout
    has none; the tests must not depend on a leftover local copy."""
    el = (REPO_ROOT / "lisp" / "ecef.el").read_text(encoding="utf-8")
    m = re.search(r'\(defconst ecef-version "([^"]+)"', el)
    ver = m.group(1) if m else "0.0.0"
    (dest_dir / "version.texi").write_text(f"@set VERSION {ver}\n@set UPDATED test\n", encoding="utf-8")


class DocDevTest(unittest.TestCase):
    def test_all_markdown_docs_are_listed(self) -> None:
        nodes_file = DOC_DIR / "ecef-dev-nodes.txt"
        self.assertTrue(nodes_file.is_file(), f"Missing {nodes_file}")
        entries = build_dev_texi.parse_nodes_file(nodes_file)
        listed = {(DOCS_DIR / e["rel_path"]).resolve() for e in entries}

        on_disk = {
            p.resolve()
            for p in list(DOCS_DIR.glob("*.md")) + list((DOCS_DIR / "agents").glob("*.md"))
        }

        missing = sorted(p.relative_to(REPO_ROOT).as_posix() for p in (on_disk - listed))
        extra = sorted(p.as_posix() for p in listed if not p.is_file())
        self.assertEqual(missing, [], f"Markdown docs missing from ecef-dev-nodes.txt: {missing}")
        self.assertEqual(extra, [], f"Missing files listed in ecef-dev-nodes.txt: {extra}")

        node_names = [e["node"] for e in entries]
        self.assertEqual(len(node_names), len(set(node_names)), "Duplicate node names in ecef-dev-nodes.txt")

    def test_user_manual_makeinfo_zero_warnings(self) -> None:
        makeinfo = shutil.which("makeinfo")
        if not makeinfo:
            self.skipTest("makeinfo not installed")
        with tempfile.TemporaryDirectory() as tmp:
            out_info = Path(tmp) / "ecef.info"
            write_version_texi(Path(tmp))
            res = subprocess.run(
                [
                    makeinfo,
                    "--no-split",
                    "-I",
                    tmp,
                    "-I",
                    str(DOC_DIR),
                    "-I",
                    str(DOCS_DIR),
                    "-o",
                    str(out_info),
                    str(DOC_DIR / "ecef.texi"),
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
            )
            self.assertEqual(res.returncode, 0, f"makeinfo failed:\n{res.stderr}")
            self.assertEqual(res.stderr.strip(), "", f"makeinfo emitted warnings:\n{res.stderr}")
            self.assertTrue(out_info.is_file())

    def test_dev_manual_build_links_and_zero_warnings(self) -> None:
        pandoc = shutil.which("pandoc")
        makeinfo = shutil.which("makeinfo")
        if not pandoc or not makeinfo:
            self.skipTest("pandoc and makeinfo required to build ecef-dev.info")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            write_version_texi(tmp_path)
            out_texi = tmp_path / "ecef-dev.texi"
            out_info = tmp_path / "ecef-dev.info"

            build_dev_texi.build_dev_texi(REPO_ROOT, DOC_DIR / "ecef-dev-nodes.txt", out_texi)
            texi_text = out_texi.read_text(encoding="utf-8")

            # Ensure no relative .md link survived as an unresolved @uref
            bad_urefs = re.findall(r"@uref\{([^}]*\.md[^}]*)\}", texi_text)
            bad_rel_urefs = [u for u in bad_urefs if not u.startswith(("http://", "https://"))]
            self.assertEqual(bad_rel_urefs, [], f"Unresolved relative .md @uref links: {bad_rel_urefs}")

            res = subprocess.run(
                [
                    makeinfo,
                    "--no-split",
                    "-I",
                    str(tmp_path),
                    "-I",
                    str(DOCS_DIR),
                    "-o",
                    str(out_info),
                    str(out_texi),
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
            )
            self.assertEqual(res.returncode, 0, f"makeinfo failed on ecef-dev:\n{res.stderr}")
            self.assertEqual(res.stderr.strip(), "", f"makeinfo warnings on ecef-dev:\n{res.stderr}")
            self.assertTrue(out_info.is_file())

    def test_dev_texi_up_to_date(self) -> None:
        dev_texi = DOC_DIR / "ecef-dev.texi"
        if not dev_texi.is_file():
            return
        on_disk = dev_texi.read_text(encoding="utf-8")

        # Always verify key version/CEF/node markers even without pandoc.
        entries = build_dev_texi.parse_nodes_file(DOC_DIR / "ecef-dev-nodes.txt")
        for entry in entries:
            if entry["kind"] != "top":
                self.assertTrue(
                    f"@node {entry['node']}" in on_disk,
                    f"doc/ecef-dev.texi is missing @node {entry['node']}; run 'make info'",
                )
        perf_md = (DOCS_DIR / "performance.md").read_text(encoding="utf-8")
        m_cef = re.search(r"\b(\d+\.\d+\.\d+\+g[0-9a-f]+\+chromium-\d+\.\d+\.\d+\.\d+)\b", perf_md)
        if m_cef:
            self.assertTrue(
                m_cef.group(1) in on_disk,
                f"doc/ecef-dev.texi is missing CEF version {m_cef.group(1)} from docs/performance.md; run 'make info'",
            )
        m_ps = re.search(r"patch_set\s+([0-9a-f]{16})", perf_md)
        if m_ps:
            self.assertTrue(
                m_ps.group(1) in on_disk,
                f"doc/ecef-dev.texi is missing patch_set {m_ps.group(1)} from docs/performance.md; run 'make info'",
            )

        # When pandoc is available, require exact byte-for-byte freshness.
        if shutil.which("pandoc"):
            with tempfile.TemporaryDirectory() as tmp:
                fresh = Path(tmp) / "ecef-dev.texi"
                build_dev_texi.build_dev_texi(REPO_ROOT, DOC_DIR / "ecef-dev-nodes.txt", fresh)
                self.assertTrue(
                    on_disk == fresh.read_text(encoding="utf-8"),
                    "doc/ecef-dev.texi is stale vs docs/*.md; run 'make info' to regenerate",
                )

    def test_diagrams_up_to_date(self) -> None:
        diagrams_dir = DOCS_DIR / "diagrams"
        self.assertTrue(diagrams_dir.is_dir(), f"Missing {diagrams_dir}")
        dot_files = sorted(diagrams_dir.glob("*.dot"))
        self.assertTrue(dot_files, "Expected at least one .dot diagram source in docs/diagrams/")
        for dot in dot_files:
            dot_mtime = dot.stat().st_mtime
            for ext in (".svg", ".png", ".txt"):
                out = dot.with_suffix(ext)
                self.assertTrue(out.is_file(), f"Missing rendered diagram {out} for {dot.name}")
                if ext in (".svg", ".png"):
                    self.assertGreaterEqual(
                        out.stat().st_mtime,
                        dot_mtime,
                        f"Rendered diagram {out.name} is older than {dot.name}; run 'make docs'",
                    )

    def test_markdown_images_exist(self) -> None:
        md_files = [REPO_ROOT / "README.md"] + sorted(DOCS_DIR.glob("*.md")) + sorted((DOCS_DIR / "agents").glob("*.md"))
        missing: list[str] = []
        for md in md_files:
            text = md.read_text(encoding="utf-8")
            if md.name == "README.md":
                self.assertNotIn("TODO(release)", text, "Unresolved TODO(release) marker in README.md")
            for m in re.finditer(r"!\[[^\]]*\]\(([^)#]+)\)", text):
                target = m.group(1)
                if target.startswith(("http://", "https://")):
                    continue
                resolved = (md.parent / target).resolve()
                if not resolved.is_file():
                    missing.append(f"{md.relative_to(REPO_ROOT)} -> {target}")
        self.assertEqual(missing, [], f"Missing Markdown image targets: {missing}")


if __name__ == "__main__":
    unittest.main()
