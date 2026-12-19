#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Pinned mock-i915 Intel iHD VA-API contract test runner.

Locates real unmodified iHD_drv_video.so + libigdgmm.so.12, compiles
tests/vaapi/ihd_contract_test.cpp (caching the binary in
build/tests/ihd_contract_test), and verifies VA_RT_FORMAT_RGB32 tiling
modifiers across Meteor Lake (0x7d45), Arrow Lake-S (0x7d67), Arrow Lake-H
(0x7d41), and Alder Lake-P (0x46a6).

Exit codes: 0 = all PASS, 77 = skipped (iHD missing), non-zero = FAIL.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ECEF_ROOT = HERE.parent.parent
SRC_CPP = HERE / "ihd_contract_test.cpp"
FETCH_SH = HERE / "fetch-ihd-debs.sh"
MTL_FIXTURE = HERE / "fixtures" / "mtl-0x7d45-ihd-26.1.6.txt"
VERSIONS_MK = ECEF_ROOT / "tests" / "env" / "versions.mk"


def _load_mtl_fixture_expected() -> dict[str, int]:
    """Parse real-hardware MTL 0x7d45 probe output into expected modifiers."""
    if not MTL_FIXTURE.is_file():
        return {}
    rows: dict[tuple[str, str, str, str], int] = {}
    for line in MTL_FIXTURE.read_text(encoding="utf-8").splitlines():
        parts = [p.strip() for p in line.split("|")]
        if len(parts) != 7 or parts[0] not in ("BGRA", "ARGB", "NV12"):
            continue
        m = re.search(r"\((0x[0-9a-fA-F]+)\)", parts[6])
        if m:
            rows[(parts[0], parts[1], parts[2], parts[3])] = int(m.group(1), 16)
    expected: dict[str, int] = {}
    if ("ARGB", "GENERIC", "no", "no") in rows:
        expected["generic"] = rows[("ARGB", "GENERIC", "no", "no")]
    if ("ARGB", "GENERIC", "yes", "no") in rows:
        expected["x11_patched"] = rows[("ARGB", "GENERIC", "yes", "no")]
    if ("ARGB", "VPP_WRITE", "no", "no") in rows:
        expected["vpp_write"] = rows[("ARGB", "VPP_WRITE", "no", "no")]
    if ("ARGB", "GENERIC|VPP_WRITE", "no", "no") in rows:
        expected["wayland_mode"] = rows[("ARGB", "GENERIC|VPP_WRITE", "no", "no")]
    return expected


def _verify_mtl_against_fixture(stdout: str) -> None:
    expected = _load_mtl_fixture_expected()
    if not expected:
        return
    mtl_line = next((ln for ln in stdout.splitlines() if ln.startswith("PASS 0x7d45 ")), None)
    if mtl_line is None:
        raise RuntimeError("missing PASS 0x7d45 line to cross-check against MTL hardware fixture")
    for key, exp_mod in expected.items():
        m = re.search(rf"\b{key}=[A-Za-z0-9_]+\((0x[0-9a-fA-F]+),", mtl_line)
        if not m:
            raise RuntimeError(f"could not parse {key} modifier from: {mtl_line}")
        got_mod = int(m.group(1), 16)
        if got_mod != exp_mod:
            raise RuntimeError(
                f"MTL 0x7d45 mock mismatch vs hardware fixture for {key}: "
                f"mock=0x{got_mod:x} fixture=0x{exp_mod:x}"
            )
    print(f"PASS fixture-check 0x7d45 matched {MTL_FIXTURE.name} ({len(expected)} cases)", flush=True)


def _read_ihd_cache_dir() -> Path:
    cache_name = "ihd-26.1.6"
    if VERSIONS_MK.is_file():
        for line in VERSIONS_MK.read_text(encoding="utf-8").splitlines():
            m = re.match(r"^\s*IHD_CACHE_DIR\s*:=\s*(\S+)\s*$", line)
            if m:
                cache_name = m.group(1)
                break
    return ECEF_ROOT / "tests" / "env" / "cache" / cache_name


def _find_in_dir(root: Path) -> tuple[Path | None, Path | None, Path | None]:
    """Return (driver_so, gmm_dir, include_dir) within a directory or sysroot."""
    if not root.is_dir():
        return None, None, None
    drv_candidates = (
        root / "iHD_drv_video.so",
        root / "dri" / "iHD_drv_video.so",
        root / "usr" / "lib" / "x86_64-linux-gnu" / "dri" / "iHD_drv_video.so",
    )
    drv = next((p for p in drv_candidates if p.is_file()), None)
    gmm_candidates = (
        root / "libigdgmm.so.12",
        root / "usr" / "lib" / "x86_64-linux-gnu" / "libigdgmm.so.12",
    )
    gmm = next((p.parent for p in gmm_candidates if p.exists()), None)
    inc_candidates = (
        root / "include",
        root / "usr" / "include",
    )
    inc = next((p for p in inc_candidates if (p / "va" / "va.h").is_file()), None)
    return drv, gmm, inc


def _system_has_libigdgmm() -> bool:
    for p in (
        Path("/usr/lib/x86_64-linux-gnu/libigdgmm.so.12"),
        Path("/usr/lib64/libigdgmm.so.12"),
        Path("/lib/x86_64-linux-gnu/libigdgmm.so.12"),
    ):
        if p.exists():
            return True
    ldconfig = shutil.which("ldconfig")
    if ldconfig:
        r = subprocess.run([ldconfig, "-p"], capture_output=True, text=True)
        if r.returncode == 0 and "libigdgmm.so.12" in r.stdout:
            return True
    return False


def locate_ihd(cache_dir: Path, explicit_driver: str | None) -> tuple[Path | None, Path | None, Path | None, str]:
    """Locate (driver_so, lib_dir, include_dir, source_label)."""
    if explicit_driver:
        drv = Path(explicit_driver)
        if drv.is_file():
            gmm_dir = drv.parent if (drv.parent / "libigdgmm.so.12").exists() else None
            if gmm_dir is None:
                _, gmm_dir, _ = _find_in_dir(cache_dir)
            if gmm_dir is not None or _system_has_libigdgmm():
                return drv, gmm_dir, None, "explicit:--driver"

    env_dir = os.environ.get("ECEF_IHD_LIB_DIR", "").strip()
    if env_dir:
        drv, gmm_dir, inc = _find_in_dir(Path(env_dir))
        if drv is not None and (gmm_dir is not None or _system_has_libigdgmm()):
            return drv, gmm_dir, inc, f"env:ECEF_IHD_LIB_DIR={env_dir}"

    drv, gmm_dir, inc = _find_in_dir(cache_dir)
    if drv is not None and gmm_dir is not None:
        return drv, gmm_dir, inc, f"cache:{cache_dir}"

    sys_drv = Path("/usr/lib/x86_64-linux-gnu/dri/iHD_drv_video.so")
    if sys_drv.is_file() and _system_has_libigdgmm():
        return sys_drv, None, None, "system:/usr/lib/x86_64-linux-gnu/dri"

    return None, None, None, ""


def _resolve_include_dir(cache_dir: Path, discovered_inc: Path | None) -> Path | None:
    if Path("/usr/include/va/va.h").is_file():
        return None
    if discovered_inc is not None and (discovered_inc / "va" / "va.h").is_file():
        return discovered_inc
    _, _, cache_inc = _find_in_dir(cache_dir)
    return cache_inc


def _compile_binary(bin_path: Path, include_dir: Path | None) -> Path:
    cxx = os.environ.get("CXX", "g++")
    if not shutil.which(cxx):
        raise RuntimeError(f"C++ compiler not found: {cxx}")

    need_build = not bin_path.is_file()
    if not need_build:
        src_mtime = SRC_CPP.stat().st_mtime
        bin_mtime = bin_path.stat().st_mtime
        need_build = src_mtime > bin_mtime

    if not need_build:
        return bin_path

    bin_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".ihd_contract_test.", dir=str(bin_path.parent))
    os.close(fd)
    tmp_bin = Path(tmp_name)
    try:
        cmd = [
            cxx,
            "-O2",
            "-std=c++17",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-rdynamic",
        ]
        if include_dir is not None:
            cmd.extend(["-isystem", str(include_dir)])
        cmd.extend([str(SRC_CPP), "-o", str(tmp_bin), "-ldl"])
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"compile failed:\n{res.stdout}{res.stderr}")
        os.chmod(tmp_bin, 0o755)
        os.replace(tmp_bin, bin_path)
    finally:
        if tmp_bin.exists():
            tmp_bin.unlink()
    return bin_path


def main() -> int:
    ap = argparse.ArgumentParser(description="Run pinned mock-i915 Intel iHD VA-API contract test.")
    ap.add_argument(
        "--fetch",
        action="store_true",
        default=os.environ.get("ECEF_IHD_AUTO_FETCH", "") == "1",
        help="Invoke fetch-ihd-debs.sh automatically if iHD_drv_video.so is missing",
    )
    ap.add_argument("--driver", default=None, help="Explicit path to iHD_drv_video.so")
    ap.add_argument(
        "--build-dir",
        default=None,
        help="Directory for compiled binary (default: build/tests)",
    )
    ap.add_argument("--verbose", action="store_true", help="Log unhandled mock ioctls")
    args = ap.parse_args()

    cache_dir = _read_ihd_cache_dir()
    drv, lib_dir, inc_dir, source = locate_ihd(cache_dir, args.driver)

    if drv is None and args.fetch:
        r = subprocess.run(["bash", str(FETCH_SH)], check=False)
        if r.returncode != 0:
            print(f"FAIL: fetch-ihd-debs.sh exited with {r.returncode}", file=sys.stderr)
            return 1
        drv, lib_dir, inc_dir, source = locate_ihd(cache_dir, args.driver)

    if drv is None:
        print("SKIP: iHD_drv_video.so not installed; run tests/vaapi/fetch-ihd-debs.sh")
        return 77

    resolved_inc = _resolve_include_dir(cache_dir, inc_dir)
    if not Path("/usr/include/va/va.h").is_file() and resolved_inc is None:
        if args.fetch:
            r = subprocess.run(["bash", str(FETCH_SH)], check=False)
            if r.returncode != 0:
                print(f"FAIL: fetch-ihd-debs.sh exited with {r.returncode}", file=sys.stderr)
                return 1
            resolved_inc = _resolve_include_dir(cache_dir, inc_dir)
        if resolved_inc is None:
            print("SKIP: va/va.h headers not installed; run tests/vaapi/fetch-ihd-debs.sh")
            return 77

    tmp_dir_ctx = None
    try:
        if args.build_dir:
            bin_path = Path(args.build_dir) / "ihd_contract_test"
        else:
            default_build_dir = ECEF_ROOT / "build" / "tests"
            try:
                default_build_dir.mkdir(parents=True, exist_ok=True)
                bin_path = default_build_dir / "ihd_contract_test"
            except OSError:
                tmp_dir_ctx = tempfile.TemporaryDirectory(prefix="ecef-ihd-contract-")
                bin_path = Path(tmp_dir_ctx.name) / "ihd_contract_test"

        compiled = _compile_binary(bin_path, resolved_inc)
        env = os.environ.copy()
        if lib_dir is not None:
            prev_ld = env.get("LD_LIBRARY_PATH", "")
            env["LD_LIBRARY_PATH"] = f"{lib_dir}:{prev_ld}" if prev_ld else str(lib_dir)

        cmd = [str(compiled), str(drv)]
        if args.verbose:
            cmd.append("--verbose")
        print(f"INFO: driver={drv} source={source}", flush=True)
        run = subprocess.run(cmd, env=env, capture_output=True, text=True)
        if run.stdout:
            sys.stdout.write(run.stdout)
            sys.stdout.flush()
        if run.stderr:
            sys.stderr.write(run.stderr)
            sys.stderr.flush()
        if run.returncode == 0:
            _verify_mtl_against_fixture(run.stdout)
        return run.returncode
    finally:
        if tmp_dir_ctx is not None:
            tmp_dir_ctx.cleanup()


if __name__ == "__main__":
    sys.exit(main())
