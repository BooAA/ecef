#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline unit tests for scripts/fetch-widevine.sh and Makefile targets."""

import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "fetch-widevine.sh"
MAKEFILE = ROOT / "Makefile"


def cdm_arch() -> str:
    m = platform.machine()
    if m in ("x86_64", "amd64"):
        return "linux_x64"
    if m in ("aarch64", "arm64"):
        return "linux_arm64"
    raise RuntimeError(f"Unsupported arch: {m}")


def make_fake_deb(
    deb_path: Path,
    version: str = "4.10.3112.0",
    iface: str = "10",
    mod: str = "4",
    host: str = "10,11",
    include_so: bool = True,
    so_bytes: bytes = b"\x7fELFfake-widevine-cdm-binary",
) -> str:
    """Create a minimal valid .deb containing ./opt/google/chrome/WidevineCdm."""
    arch = cdm_arch()
    with tempfile.TemporaryDirectory(prefix="ecef-fakedeb-") as td:
        td_path = Path(td)
        fsroot = td_path / "fsroot"
        wv = fsroot / "opt" / "google" / "chrome" / "WidevineCdm"
        sub = wv / "_platform_specific" / arch
        sub.mkdir(parents=True, exist_ok=True)

        manifest = {
            "manifest_version": 2,
            "name": "WidevineCdm",
            "version": version,
            "x-cdm-module-versions": mod,
            "x-cdm-interface-versions": iface,
            "x-cdm-host-versions": host,
            "x-cdm-codecs": "vp8,vp09,avc1,av01",
            "x-cdm-persistent-license-support": False,
        }
        (wv / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        (wv / "LICENSE").write_text("Proprietary Google Widevine License\n")
        if include_so:
            (sub / "libwidevinecdm.so").write_bytes(so_bytes)

        debian_bin = td_path / "debian-binary"
        debian_bin.write_text("2.0\n")

        control_tar = td_path / "control.tar.gz"
        with tarfile.open(control_tar, "w:gz") as tf:
            ctrl = td_path / "control"
            ctrl.write_text("Package: google-chrome-stable\nVersion: 159.0.0.0-1\nArchitecture: amd64\n")
            tf.add(ctrl, arcname="./control")

        data_tar = td_path / "data.tar.xz"
        with tarfile.open(data_tar, "w:xz") as tf:
            tf.add(fsroot / "opt", arcname="./opt")

        subprocess.run(
            ["ar", "rcS", str(deb_path), str(debian_bin), str(control_tar), str(data_tar)],
            check=True,
        )

    return hashlib.sha256(deb_path.read_bytes()).hexdigest()


def clean_tool_env(extra=None):
    # WHY: When developers run `LD_PRELOAD=libtsan.so ctest`, Debian's /bin/dash
    # segfaults on startup with libtsan preloaded. This test invokes only system
    # tools (sh, ar, tar, make -n) and no ecef C/C++ binaries.
    e = os.environ.copy()
    if "libtsan" in e.get("LD_PRELOAD", ""):
        e.pop("LD_PRELOAD", None)
    if extra:
        e.update(extra)
    return e


def run_script(args, env=None, stdin_data=""):
    return subprocess.run(
        ["sh", str(SCRIPT), *args],
        input=stdin_data,
        text=True,
        capture_output=True,
        env=clean_tool_env(env),
    )


def main() -> int:
    arch = cdm_arch()
    with tempfile.TemporaryDirectory(prefix="ecef-fetch-wv-test-") as td:
        tmp = Path(td)
        xdg = tmp / "xdg-data"
        dest = xdg / "ecef" / "WidevineCdm"
        env = {"XDG_DATA_HOME": str(xdg)}
        env.pop("ECEF_WIDEVINE_DEST", None)

        # 1. --help exits 0
        r = run_script(["--help"], env=env)
        assert r.returncode == 0, f"--help failed: {r.stderr}"
        assert "--update" in r.stdout and "--remove" in r.stdout

        # 2. Unknown arg exits 2
        r = run_script(["--bogus-flag"], env=env)
        assert r.returncode == 2, f"expected exit 2, got {r.returncode}"

        # 3. --status when not installed
        r = run_script(["--status"], env=env)
        assert r.returncode == 0 and "not installed" in r.stdout, r.stdout

        # Create fake .deb v1
        deb1 = tmp / "chrome-v1.deb"
        sha1 = make_fake_deb(deb1, version="4.10.3112.0")

        # 4. Non-interactive without --yes prints notice and refuses cleanly
        r = run_script(["--from-deb", str(deb1)], env=env)
        assert r.returncode == 1, f"expected refusal without --yes, got {r.returncode}"
        assert "Proprietary Software Notice" in r.stdout
        assert "pass --yes" in r.stderr
        assert not dest.exists()

        # 5. Install with --yes + --sha256
        r = run_script(["--yes", "--from-deb", str(deb1), "--sha256", sha1], env=env)
        assert r.returncode == 0, f"install failed:\n{r.stdout}\n{r.stderr}"
        assert (dest / "manifest.json").is_file()
        assert (dest / "LICENSE").is_file()
        assert (dest / "_platform_specific" / arch / "libwidevinecdm.so").is_file()
        assert (dest / ".ecef-widevine-meta").is_file()

        # 6. --status reports installed path and version
        r = run_script(["--status"], env=env)
        assert r.returncode == 0
        assert "installed" in r.stdout
        assert "4.10.3112.0" in r.stdout
        assert str(dest) in r.stdout

        # 7. Idempotent re-run without --update/--force skips reinstall
        r = run_script(["--yes", "--from-deb", str(deb1)], env=env)
        assert r.returncode == 0
        assert "already installed" in r.stdout

        # 8. Wrong SHA-256 fails cleanly and preserves existing install
        r = run_script(["--yes", "--force", "--from-deb", str(deb1), "--sha256", "0" * 64], env=env)
        assert r.returncode == 1
        assert "SHA-256 mismatch" in r.stderr
        assert (dest / "manifest.json").is_file()

        # 9. Invalid manifest (incompatible CDM interface v9) is rejected, preserving install
        bad_deb = tmp / "chrome-bad-iface.deb"
        make_fake_deb(bad_deb, version="4.9.0.0", iface="9")
        r = run_script(["--yes", "--force", "--from-deb", str(bad_deb)], env=env)
        assert r.returncode == 1, f"expected invalid manifest rejection: {r.stdout}"
        assert "incompatible x-cdm-interface-versions" in r.stderr
        assert json.loads((dest / "manifest.json").read_text())["version"] == "4.10.3112.0"

        # 10. Missing libwidevinecdm.so is rejected, preserving install
        noso_deb = tmp / "chrome-no-so.deb"
        make_fake_deb(noso_deb, version="4.10.3113.0", include_so=False)
        r = run_script(["--yes", "--force", "--from-deb", str(noso_deb)], env=env)
        assert r.returncode == 1
        assert json.loads((dest / "manifest.json").read_text())["version"] == "4.10.3112.0"

        # 11. --update + --from-deb replaces atomically with newer version
        deb2 = tmp / "chrome-v2.deb"
        make_fake_deb(deb2, version="4.10.9999.0")
        r = run_script(["--yes", "--update", "--from-deb", str(deb2)], env=env)
        assert r.returncode == 0, f"update failed:\n{r.stdout}\n{r.stderr}"
        assert json.loads((dest / "manifest.json").read_text())["version"] == "4.10.9999.0"

        # 12. --remove deletes cleanly and is idempotent
        r = run_script(["--remove"], env=env)
        assert r.returncode == 0
        assert not dest.exists()
        r = run_script(["--remove"], env=env)
        assert r.returncode == 0
        assert "nothing to remove" in r.stdout

        # 13. Extracted prebuilt tarball layout test (Makefile + scripts/fetch-widevine.sh only,
        #     no CMakeLists.txt, no compiler, no build tree)
        prebuilt = tmp / "ecef-prebuilt-extracted"
        (prebuilt / "scripts").mkdir(parents=True)
        shutil.copy2(MAKEFILE, prebuilt / "Makefile")
        shutil.copy2(SCRIPT, prebuilt / "scripts" / "fetch-widevine.sh")
        (prebuilt / "scripts" / "fetch-widevine.sh").chmod(0o755)

        prebuilt_env = clean_tool_env({"XDG_DATA_HOME": str(xdg)})
        r = subprocess.run(
            [
                "make", "-C", str(prebuilt), "fetch-widevine",
                f"WIDEVINE_ARGS=--yes --from-deb {deb1} --sha256 {sha1}",
            ],
            text=True,
            capture_output=True,
            env=prebuilt_env,
        )
        assert r.returncode == 0, f"prebuilt make fetch-widevine failed:\n{r.stdout}\n{r.stderr}"
        assert json.loads((dest / "manifest.json").read_text())["version"] == "4.10.3112.0"

        r = subprocess.run(
            ["make", "-C", str(prebuilt), "fetch-widevine", "WIDEVINE_ARGS=--remove"],
            text=True,
            capture_output=True,
            env=prebuilt_env,
        )
        assert r.returncode == 0, f"prebuilt make fetch-widevine --remove failed:\n{r.stderr}"
        assert not dest.exists()

        # 14. Makefile opt-in check: plain `make -n` does NOT fetch Widevine;
        #     `make -n WIDEVINE=1` DOES invoke fetch-widevine.sh --yes.
        r_plain = subprocess.run(
            ["make", "-n", "-C", str(ROOT), "all"],
            text=True,
            capture_output=True,
            env=clean_tool_env(),
        )
        assert r_plain.returncode == 0
        assert "fetch-widevine.sh" not in r_plain.stdout, r_plain.stdout

        r_wv = subprocess.run(
            ["make", "-n", "-C", str(ROOT), "all", "WIDEVINE=1"],
            text=True,
            capture_output=True,
            env=clean_tool_env(),
        )
        assert r_wv.returncode == 0
        assert "fetch-widevine.sh" in r_wv.stdout and "--yes" in r_wv.stdout, r_wv.stdout

    print("fetch-widevine-test: PASS (14/14 checks)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
