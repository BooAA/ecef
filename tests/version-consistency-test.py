#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify CEF/Chromium pin and patch-count consistency across build scripts, Makefile, and docs.

Exempts scripts/patches/*.patch headers intentionally: editing existing patch
headers would change patch_set_sha256_16 and invalidate the pinned CEF build
and prebuilt tarballs (ADR-022). Stale target comments inside patch headers are
refreshed only during an actual CEF upgrade rebase (stage S1).
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

PROJ_DIR = Path(__file__).resolve().parent.parent
BUILD_CEF = PROJ_DIR / "scripts" / "build-cef.sh"
PACK_UPLOAD = PROJ_DIR / "scripts" / "pack-upload.sh"
MAKEFILE = PROJ_DIR / "Makefile"
PATCHES_DIR = PROJ_DIR / "scripts" / "patches"


def parse_build_cef_pin() -> tuple[str, str, str, str]:
    """Return (cef_branch, cef_commit, chromium_full, chromium_major) from scripts/build-cef.sh."""
    text = BUILD_CEF.read_text(encoding="utf-8")
    m_br = re.search(r'^CEF_BRANCH="([^"]+)"', text, re.MULTILINE)
    m_co = re.search(r'^CEF_COMMIT="([^"]+)"', text, re.MULTILINE)
    m_cr = re.search(r"Chromium\s+(\d+\.\d+\.\d+\.\d+)", text)
    assert m_br and m_co and m_cr, "Failed to parse CEF pin from scripts/build-cef.sh"
    cr_full = m_cr.group(1)
    cr_major = cr_full.split(".", 1)[0]
    return m_br.group(1), m_co.group(1), cr_full, cr_major


class VersionConsistencyTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.branch, cls.commit, cls.cr_full, cls.cr_major = parse_build_cef_pin()

    def test_makefile_help_matches_cef_pin(self) -> None:
        text = MAKEFILE.read_text(encoding="utf-8")
        self.assertIn(
            f"CEF {self.branch} + Chromium {self.cr_major}",
            text,
            f"Makefile help should mention 'CEF {self.branch} + Chromium {self.cr_major}'",
        )

    def test_pack_upload_computes_patch_count_dynamically(self) -> None:
        text = PACK_UPLOAD.read_text(encoding="utf-8")
        self.assertNotRegex(
            text,
            r"with \d+ minimal CEF/Chromium patches",
            "scripts/pack-upload.sh must compute patch count dynamically, not hardcode a number",
        )
        self.assertIn("${PATCH_COUNT}", text)

    def test_docs_reference_pinned_chromium_version(self) -> None:
        readme = (PROJ_DIR / "README.md").read_text(encoding="utf-8")
        self.assertIn(
            self.cr_full,
            readme,
            f"README.md does not mention pinned Chromium version {self.cr_full}",
        )
        building = (PROJ_DIR / "docs/building.md").read_text(encoding="utf-8")
        for token in (self.branch, self.commit, self.cr_full):
            self.assertIn(
                token,
                building,
                f"docs/building.md does not mention pinned token {token!r}",
            )
        for rel in ("docs/patches.md", "docs/compatibility.md"):
            p = PROJ_DIR / rel
            text = p.read_text(encoding="utf-8")
            with self.subTest(doc=rel):
                self.assertTrue(
                    (f"CEF {self.cr_major}" in text) or (f"Chromium {self.cr_major}" in text),
                    f"{rel} does not mention pinned CEF/Chromium {self.cr_major}",
                )

    def test_docs_patch_count_matches_patches_dir(self) -> None:
        # WHY: docs/building.md said "nine" patches for a whole release after
        # Patch #10 landed; spell-out counts drift unless they are checked.
        words = {1: "one", 2: "two", 3: "three", 4: "four", 5: "five", 6: "six",
                 7: "seven", 8: "eight", 9: "nine", 10: "ten", 11: "eleven",
                 12: "twelve", 13: "thirteen", 14: "fourteen", 15: "fifteen"}
        count = len(list(PATCHES_DIR.glob("*.patch")))
        text = (PROJ_DIR / "docs/building.md").read_text(encoding="utf-8")
        stated = re.findall(r"\b(" + "|".join(words.values()) + r") (?:audited )?patches\b", text)
        self.assertTrue(stated, "docs/building.md should state the engine patch count")
        for w in stated:
            self.assertEqual(w, words.get(count, str(count)),
                             f"docs/building.md says '{w} patches' but scripts/patches/ has {count}")

    def test_readme_tarball_examples_match_release_version(self) -> None:
        mk = MAKEFILE.read_text(encoding="utf-8")
        m = re.search(r"^ECEF_VERSION \?= (v\d+\.\d+\.\d+)$", mk, re.MULTILINE)
        self.assertIsNotNone(m, "Makefile must define ECEF_VERSION ?= vX.Y.Z")
        readme = (PROJ_DIR / "README.md").read_text(encoding="utf-8")
        versions = set(re.findall(r"ecef-(v\d+\.\d+\.\d+)-linux-x86_64", readme))
        self.assertTrue(versions, "README.md should show the release tarball name")
        self.assertEqual(versions, {m.group(1)},
                         "README.md tarball/load-path examples must use the Makefile ECEF_VERSION")

    def test_native_bundle_pin_matches_lisp_version(self) -> None:
        """A pinned native bundle must describe this Lisp version (or be unset)."""
        lisp = PROJ_DIR / "lisp"
        ver = re.search(r'^\(defconst ecef-version "([^"]+)"',
                        (lisp / "ecef.el").read_text(encoding="utf-8"), re.MULTILINE)
        native = (lisp / "ecef-native.el").read_text(encoding="utf-8")
        pin = re.search(r"\(defconst ecef-native-pin\s*\(list :version (nil|\"[^\"]*\")\s+"
                        r":sha256 (nil|\"[^\"]*\")\s+:size (nil|\d+)\s+"
                        r":unpacked-size (nil|\d+)\)", native)
        self.assertIsNotNone(ver, "ecef-version not found in lisp/ecef.el")
        self.assertIsNotNone(pin, "ecef-native-pin form not found in lisp/ecef-native.el")
        if pin.group(1) == "nil":
            self.assertEqual(pin.groups()[1:], ("nil", "nil", "nil"),
                             "an unpinned ecef-native-pin must be all nil")
            return
        self.assertEqual(pin.group(1).strip('"'), ver.group(1),
                         "ecef-native-pin :version must equal ecef-version")
        # The release commit changes the `Version:' header together with the
        # pin, so package-vc's :last-release resolves to the pinned commit.
        header = re.search(r"^;; Version: (\S+)$",
                           (lisp / "ecef.el").read_text(encoding="utf-8"), re.MULTILINE)
        self.assertIsNotNone(header, "lisp/ecef.el has no ';; Version:' header")
        self.assertEqual(header.group(1), pin.group(1).strip('"'),
                         "lisp/ecef.el 'Version:' header must equal ecef-native-pin :version")
        self.assertRegex(pin.group(2), r'^"[0-9a-f]{64}"$', ":sha256 must be 64 hex digits")
        self.assertNotEqual(pin.group(3), "nil", ":size must be set")
        self.assertNotEqual(pin.group(4), "nil", ":unpacked-size must be set")

    def test_cef_work_default_is_in_cache_dir(self) -> None:
        # WHY: the from-source CEF checkout is 100+ GB of regenerable data; it
        # belongs in the XDG cache dir, not as a loose ~/cef-build directory.
        # The Makefile and build-cef.sh defaults must agree.
        mk = MAKEFILE.read_text(encoding="utf-8")
        self.assertIsNotNone(
            re.search(r"(?m)^CACHE_HOME := \$\(or \$\(XDG_CACHE_HOME\),\$\(HOME\)/\.cache\)$", mk),
            "Makefile must define CACHE_HOME from XDG_CACHE_HOME")
        self.assertIsNotNone(
            re.search(r"(?m)^CEF_WORK \?= \$\(CACHE_HOME\)/ecef/cef-build$", mk),
            "Makefile must default CEF_WORK to $(CACHE_HOME)/ecef/cef-build")
        self.assertTrue(
            'WORK_DIR="${CEF_WORK:-${XDG_CACHE_HOME:-${HOME}/.cache}/ecef/cef-build}"'
            in BUILD_CEF.read_text(encoding="utf-8"),
            "scripts/build-cef.sh must default WORK_DIR to the XDG cache dir like the Makefile")
        for rel in ("Makefile", "scripts/build-cef.sh", "AGENTS.md", "README.md",
                    "docs/building.md", "doc/ecef.texi"):
            with self.subTest(file=rel):
                self.assertNotIn("~/cef-build", (PROJ_DIR / rel).read_text(encoding="utf-8"),
                                 f"{rel} still documents the old ~/cef-build default")

    def test_check_deps_covers_included_xcb_headers(self) -> None:
        # WHY: every XCB extension header ships in its own -dev package;
        # xcb/xinput.h was used by host/xcb_filter.cpp but missing from
        # `make deps', so fresh hosts failed mid-compile instead of in
        # --check-deps.
        sources = [*PROJ_DIR.glob("host/**/*.cpp"), *PROJ_DIR.glob("host/**/*.h")]
        headers = {m for p in sources
                   for m in re.findall(r"^#include <(xcb/[\w-]+\.h)>", p.read_text(encoding="utf-8"), re.MULTILINE)}
        self.assertIn("xcb/xinput.h", headers)
        script = BUILD_CEF.read_text(encoding="utf-8")
        for hdr in sorted(headers):
            with self.subTest(header=hdr):
                self.assertIn(f"/usr/include/{hdr}", script,
                              f"scripts/build-cef.sh --check-deps must check {hdr}")
        self.assertIn("libxcb-xinput-dev", script, "make deps must install libxcb-xinput-dev")

    def test_lisp_protocol_version_matches_header(self) -> None:
        proto = re.search(r"^#define ECEF_PROTO_VERSION (\d+)u", (PROJ_DIR / "protocol" / "ecef_proto.h")
                          .read_text(encoding="utf-8"), re.MULTILINE)
        lisp = re.search(r"^\(defconst ecef--protocol-version (\d+)",
                         (PROJ_DIR / "lisp" / "ecef.el").read_text(encoding="utf-8"), re.MULTILINE)
        self.assertIsNotNone(proto)
        self.assertIsNotNone(lisp)
        self.assertEqual(proto.group(1), lisp.group(1),
                         "ecef--protocol-version must equal ECEF_PROTO_VERSION")

    def test_changelog_latest_engine_matches_pin(self) -> None:
        text = (PROJ_DIR / "CHANGELOG.md").read_text(encoding="utf-8")
        self.assertIn(
            self.cr_full,
            text,
            f"CHANGELOG.md should record pinned Chromium version {self.cr_full}",
        )


if __name__ == "__main__":
    unittest.main()
