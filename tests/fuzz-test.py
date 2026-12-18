#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Self-test for ecef fuzz corpora, fuzzers, and run-fuzz.sh."""

import os
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
CORPUS_ROOT = os.path.join(HERE, "fuzz-corpus")
RUN_FUZZ = os.path.join(HERE, "run-fuzz.sh")
TARGETS = ("proto", "wayland-wire", "ipc")


def check_corpora() -> None:
    for target in TARGETS:
        d = os.path.join(CORPUS_ROOT, target)
        assert os.path.isdir(d), f"missing corpus dir: {d}"
        entries = [
            f for f in sorted(os.listdir(d))
            if not f.startswith(".") and os.path.isfile(os.path.join(d, f))
        ]
        assert entries, f"empty corpus dir: {d}"
        print(f"[PASS] corpus {target}: {len(entries)} seeds")


def check_run_fuzz() -> None:
    assert os.path.isfile(RUN_FUZZ) and os.access(RUN_FUZZ, os.X_OK), (
        f"run-fuzz.sh missing or not executable: {RUN_FUZZ}"
    )
    with tempfile.TemporaryDirectory(prefix="ecef-fuzz-selftest-") as tmp:
        env = os.environ.copy()
        # WHY: run-fuzz.sh compiles fuzzers with Clang's own static ASan/UBSan
        # libFuzzer runtime; inheriting GCC's LD_PRELOAD=libasan.so/libtsan.so
        # from `ctest` under sanitizer builds clashes with incompatible runtimes.
        for k in ("LD_PRELOAD", "ASAN_OPTIONS", "TSAN_OPTIONS", "UBSAN_OPTIONS"):
            env.pop(k, None)
        env["ECEF_FUZZ_BUILD_DIR"] = tmp
        t0 = time.monotonic()
        r = subprocess.run(
            [RUN_FUZZ, "--replay", "--short-time", "2"],
            env=env,
            capture_output=True,
            text=True,
        )
        dt = time.monotonic() - t0
        if r.returncode != 0:
            sys.stderr.write(r.stdout)
            sys.stderr.write(r.stderr)
            raise AssertionError(f"run-fuzz.sh failed (rc={r.returncode})")
        combined = r.stdout + "\n" + r.stderr
        for bad in (
            "ERROR: AddressSanitizer",
            "ERROR: LeakSanitizer",
            "ERROR: UndefinedBehaviorSanitizer",
            "runtime error:",
            "SUMMARY: libFuzzer:",
        ):
            assert bad not in combined, f"sanitizer/fuzzer error found: {bad}\n{combined[-1000:]}"
        for target in TARGETS:
            bin_path = os.path.join(tmp, f"{target}-fuzz")
            assert os.path.isfile(bin_path) and os.access(bin_path, os.X_OK), (
                f"missing compiled fuzzer binary: {bin_path}"
            )
        print(f"[PASS] run-fuzz.sh --replay --short-time 2 ({dt:.1f}s, 0 sanitizer/crash errors)")


def main() -> int:
    check_corpora()
    check_run_fuzz()
    print("=== FUZZ SELF-TEST PASSED ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
