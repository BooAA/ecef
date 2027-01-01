#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Hermetic tests of tests/release-gate.py result bookkeeping and phase logic (no X, no Emacs).

  python3 tests/release-gate-test.py
"""
import argparse
import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("release_gate", HERE / "release-gate.py")
rg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rg)
# Hermetic: never pick up real release tags of the checkout under test.
rg.GIT_DIR = Path("/nonexistent-ecef-git-dir")


class ResultCounts(unittest.TestCase):
    def test_qa_reads_every_part_not_just_last(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "results").mkdir()
            (out / "results" / "perf.result").write_text("PASS a\nFAIL qa-perf-main-loop stall\n")
            (out / "results" / "heap.result").write_text("PASS b\nSKIP c skipped\n")
            (out / "qa.result").write_text("PASS b\n")  # fallback only if qa.result absent; wait: if results/ exists and qa.result absent:
            (out / "qa.result").unlink()
            passes, nfail, lines, skips = rg.parse_result_counts(out, "qa")
            self.assertEqual((passes, nfail), (2, 1))
            self.assertEqual(lines, ["FAIL qa-perf-main-loop stall"])
            self.assertEqual(skips, ["SKIP c skipped"])

    def test_plain_suite(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "keys.result").write_text("PASS a\nFAIL b\nSKIP c r\n")
            self.assertEqual(rg.parse_result_counts(out, "keys"), (1, 1, ["FAIL b"], ["SKIP c r"]))


class RetriesKept(unittest.TestCase):
    def test_every_attempt_log_and_fail_lines_kept(self):
        calls = []

        def fake_once(spec, disp, out_dir, mp4_path, log_path, emacs, fps, dm):
            n = len(calls) + 1
            calls.append(n)
            log_path.write_text(f"log of attempt {n}\n")
            (out_dir / "results").mkdir(exist_ok=True)
            (out_dir / "results" / "perf.result").write_text(f"FAIL stall-{n}\n")
            return 1, 1.0, 0, 1, [f"FAIL stall-{n}"]

        class DM:
            def pick_display(self):
                return ":189"

        saved = (rg._run_cuj_once, rg._cuj_specs, rg.score_recording)
        rg._run_cuj_once = fake_once
        rg._cuj_specs = lambda profile: [{
            "id": "cuj8-qa-sites", "name": "qa", "suite": "qa",
            "mode": "reparent", "live_net": True, "criteria": "",
        }]
        rg.score_recording = lambda mp4: {}
        try:
            with tempfile.TemporaryDirectory() as d:
                rel, scratch = Path(d) / "rel", Path(d) / "scratch"
                args = argparse.Namespace(profile="full", emacs="emacs")
                with contextlib.redirect_stdout(io.StringIO()):
                    res = rg.run_journeys(args, rel, scratch, DM(), None, rg.FlakeTracker())
                cuj = res["cujs"][0]
                self.assertEqual(cuj["attempts"], 3)
                logs = rel / "logs" / "journeys"
                self.assertEqual((logs / "cuj8-qa-sites.attempt1.log").read_text(), "log of attempt 1\n")
                self.assertEqual((logs / "cuj8-qa-sites.attempt2.log").read_text(), "log of attempt 2\n")
                self.assertEqual((logs / "cuj8-qa-sites.log").read_text(), "log of attempt 3\n")
                jdir = scratch / "journeys" / "cuj8-qa-sites"
                self.assertEqual((jdir / "results.attempt1" / "perf.result").read_text(), "FAIL stall-1\n")
                self.assertEqual(
                    [a["fail_lines"] for a in cuj["retried_attempts"]],
                    [["FAIL stall-1"], ["FAIL stall-2"]],
                )
                self.assertEqual(cuj["fail_lines"], ["FAIL stall-3"])
        finally:
            rg._run_cuj_once, rg._cuj_specs, rg.score_recording = saved


class SoakGrowth(unittest.TestCase):
    """Growth totals use only web processes alive for the whole steady window."""

    def _rows(self, leak_per_sample):
        rows = []
        for i in range(40):
            each = [[10, 30, 50000], [20, 60 + int(leak_per_sample * i), 150000]]
            each.append([100 + i // 6, 60, 150000])
            if i % 6 == 0 and i:
                each.append([100 + i // 6 - 1, 60, 150000])
            rows.append({
                "t": 30 * i, "emacs_fd": 30, "host_fd": 75, "emacs_rss": 70000,
                "host_rss": 187000, "web_fd": sum(e[1] for e in each),
                "web_rss": sum(e[2] for e in each), "web_procs": len(each),
                "web_each": each,
            })
        return rows

    def _checks(self, rows):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "soak-samples.jsonl"
            path.write_text("".join(rg.json.dumps(r) + "\n" for r in rows))
            merged = rg.merge_soak_samples(path, [])
            return {c["key"]: c for c in rg.evaluate_resource_growth(merged)}, merged

    def test_churn_alone_passes_and_excludes_transient(self):
        checks, merged = self._checks(self._rows(0))
        self.assertTrue(checks["fds"]["ok"] and checks["rss_mb"]["ok"])
        self.assertEqual(merged[-1]["fds"], 30 + 75 + 30 + 60)
        self.assertIn("web_procs", merged[-1])

    def test_leak_in_persistent_process_fails(self):
        checks, _ = self._checks(self._rows(1.0))
        self.assertFalse(checks["fds"]["ok"])

    def test_rows_without_web_each_keep_totals(self):
        rows = [{k: v for k, v in r.items() if k != "web_each"} for r in self._rows(0)]
        _, merged = self._checks(rows)
        self.assertEqual(merged[0]["fds"], 30 + 75 + rows[0]["web_fd"])


def _memory_curves():
    """(name, warm-up, steady, should_pass) memory curves in KB, 22 + 68 samples."""
    wobble = [0, 300, -200, 100, -300, 200]
    w = lambda i: wobble[i % len(wobble)]
    gate_warm = [400000 + 15000 * i for i in range(8)] + [500000, 470000] + [463000 + w(i) for i in range(12)]
    gate_steady = (
        [463000 + w(i) for i in range(18)]
        + [477000, 488000, 505000, 509000]
        + [509000 + w(i) for i in range(46)]
    )
    flat_warm = [480000 + w(i) for i in range(22)]
    return [
        ("flat", flat_warm, [500000 + w(i) for i in range(68)], True),
        ("gate-dip-then-regrow", gate_warm, gate_steady, True),
        ("dip-then-recover", flat_warm,
         [500000 + w(i) for i in range(10)] + [440000 + w(i) for i in range(15)]
         + [500000 + w(i) for i in range(43)], True),
        ("linear-leak", flat_warm, [500000 + 1000 * i + w(i) for i in range(68)], False),
        ("staircase-leak", flat_warm, [500000 + 12000 * (i // 17) + w(i) for i in range(68)], False),
        ("leak-starting-late", flat_warm,
         [500000 + w(i) for i in range(40)] + [500000 + 1500 * i + w(i) for i in range(28)], False),
        ("final-sample-gc-spike", flat_warm,
         [500000 + w(i) for i in range(67)] + [580000], True),
        ("two-sample-end-gc-spike", flat_warm,
         [500000 + w(i) for i in range(66)] + [560000, 580000], True),
        ("sustained-late-tail-leak", flat_warm,
         [500000 + w(i) for i in range(50)] + [500000 + 2500 * (i + 1) + w(i) for i in range(18)], False),
    ]


class SoakPlateauGrowth(unittest.TestCase):
    """Memory growth ignores allocator dip/re-grow but catches leaks (plateau_growth)."""

    def test_cases(self):
        for name, warm, steady, should_pass in _memory_curves():
            with self.subTest(name):
                g = rg.plateau_growth(warm, steady, rg.SOAK_MAX_GROWTH_PCT, 8192)
                self.assertEqual(g["ok"], should_pass, (name, g))

    def test_old_linear_fit_failed_the_gate_shape(self):
        _, warm, steady, _ = _memory_curves()[1]
        delta = rg._fit_slope(steady) * (len(steady) - 1)
        self.assertGreater(delta, 0.05 * steady[0])

    def test_old_ols_tail_failed_final_sample_gc_spike(self):
        spike = next(c for c in _memory_curves() if c[0] == "final-sample-gc-spike")
        _, warm, steady, _ = spike
        tail = steady[len(steady) // 2:]
        ols_tail_delta = rg._fit_slope(tail) * (len(steady) - 1)
        self.assertGreater(ols_tail_delta, 0.05 * steady[0])
        g = rg.plateau_growth(warm, steady, rg.SOAK_MAX_GROWTH_PCT, 8192)
        self.assertTrue(g["ok"], g)
        self.assertLess(abs(g["tail_delta"]), 1000.0, g)

    def test_evaluate_resource_growth_uses_it_for_memory(self):
        _, warm, steady, _ = _memory_curves()[1]
        rows = [{"rss_mb": v / 1024.0, "pss_mb": v / 2048.0, "fds": 100} for v in warm + steady]
        checks = {c["key"]: c for c in rg.evaluate_resource_growth(rows)}
        self.assertTrue(checks["rss_mb"]["ok"] and checks["pss_mb"]["ok"], checks)
        _, warm, steady, _ = _memory_curves()[4]
        rows = [{"rss_mb": v / 1024.0, "pss_mb": v / 2048.0, "fds": 100} for v in warm + steady]
        checks = {c["key"]: c for c in rg.evaluate_resource_growth(rows)}
        self.assertFalse(checks["rss_mb"]["ok"] or checks["pss_mb"]["ok"], checks)

    def test_soak_el_matches(self):
        """soak.el's ecef-soak--plateau-growth gives the same results."""
        # WHY: prefer the pinned test Emacs (as CMake and run-test.sh do)
        # over Emacs on PATH, which may be the developer's own or broken.
        cache = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
        pinned = Path(os.environ.get("ECEF_EWM_EMACS_DIR") or cache / "ecef-test-emacs") / "notk" / "bin" / "emacs"
        emacs = None
        for cand in (os.environ.get("ECEF_TEST_EMACS"), os.environ.get("EMACS"), str(pinned),
                     str(HERE.parent.parent / "build-notk" / "src" / "emacs"), shutil.which("emacs")):
            if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
                emacs = cand
                break
        if not emacs:
            self.skipTest("no emacs")
        cases = _memory_curves()
        forms = " ".join(
            "(let ((g (ecef-soak--plateau-growth '(%s) '(%s) 5.0 8192)))"
            " (princ (format \"%%s %%.1f %%.1f\\n\" (if (plist-get g :ok) 1 0)"
            " (plist-get g :growth) (plist-get g :tail))))"
            % (" ".join(map(str, warm)), " ".join(map(str, steady)))
            for _, warm, steady, _ in cases
        )
        with tempfile.TemporaryDirectory() as d:
            env = dict(
                os.environ, ECEF_TEST_OUT_DIR=d, ECEF_TEST_OUT=d,
                ECEF_TEST_RESULT=str(Path(d) / "r"), XDG_CACHE_HOME=d,
            )
            out = subprocess.run(
                [emacs, "-Q", "--batch", "-L", str(HERE), "-L", str(HERE.parent / "lisp"),
                 "-l", str(HERE / "soak.el"), "--eval", f"(progn {forms})"],
                env=env, capture_output=True, text=True, timeout=60, check=True,
            ).stdout
        lines = [l.split() for l in out.splitlines() if l[:1] in "01" and l.strip()]
        self.assertEqual(len(lines), len(cases), out)
        for (name, warm, steady, should_pass), (ok, growth, tail) in zip(cases, lines):
            g = rg.plateau_growth(warm, steady, rg.SOAK_MAX_GROWTH_PCT, 8192)
            self.assertEqual(ok == "1", should_pass, name)
            self.assertAlmostEqual(float(growth), g["growth"], delta=0.1, msg=name)
            self.assertAlmostEqual(float(tail), g["tail_delta"], delta=0.1, msg=name)


class ArtifactsLayout(unittest.TestCase):
    def test_default_artifacts_dir_respects_xdg_and_fallback(self):
        with mock.patch.dict(os.environ, {"XDG_CACHE_HOME": "/tmp/custom-xdg"}, clear=False):
            self.assertEqual(rg.default_artifacts_dir(), Path("/tmp/custom-xdg/ecef/release-gate"))
        env = {k: v for k, v in os.environ.items() if k != "XDG_CACHE_HOME"}
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(rg.default_artifacts_dir(), Path.home() / ".cache" / "ecef" / "release-gate")

    def test_resolve_artifacts_root_explicit_override(self):
        with tempfile.TemporaryDirectory() as d:
            explicit = Path(d) / "my-artifacts"
            self.assertEqual(rg.resolve_artifacts_root(str(explicit)), explicit.resolve())

    def test_prev_artifact_lookup_prefers_artifacts_dir_then_legacy(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            art_root = root / "cache"
            prev_rel = root / "releases" / "v0.1.0"
            art_vid = art_root / "v0.1.0" / "videos" / "cuj1.mp4"
            leg_vid = prev_rel / "videos" / "cuj1.mp4"
            leg_vid.parent.mkdir(parents=True)
            leg_vid.write_bytes(b"legacy")

            self.assertEqual(
                rg.find_prev_artifact("videos/cuj1.mp4", "v0.1.0", art_root, prev_rel),
                leg_vid,
            )

            art_vid.parent.mkdir(parents=True)
            art_vid.write_bytes(b"cached")
            self.assertEqual(
                rg.find_prev_artifact("videos/cuj1.mp4", "v0.1.0", art_root, prev_rel),
                art_vid,
            )

            self.assertIsNone(
                rg.find_prev_artifact("videos/missing.mp4", "v0.1.0", art_root, prev_rel)
            )

    def test_journeys_routes_bulky_outputs_to_art_dir_and_diff_uses_prev_lookup(self):
        seen_prev = []

        def fake_once(spec, disp, out_dir, mp4_path, log_path, emacs, fps, dm):
            mp4_path.parent.mkdir(parents=True, exist_ok=True)
            mp4_path.write_bytes(b"new-mp4")
            log_path.write_text("cuj failed\n")
            (out_dir / "shot.png").write_bytes(b"png")
            return 1, 1.0, 0, 1, ["FAIL boom"]

        def fake_diff(mp4_path, diff_path, prev_mp4=None):
            seen_prev.append(prev_mp4)
            diff_path.write_bytes(b"diff-mp4")
            return True

        class DM:
            def pick_display(self):
                return ":189"

        saved = (rg._run_cuj_once, rg._cuj_specs, rg.score_recording, rg.make_diff_clip)
        rg._run_cuj_once = fake_once
        rg._cuj_specs = lambda profile: [{
            "id": "cuj1-test", "name": "CUJ 1", "suite": "lifecycle",
            "mode": "reparent", "live_net": False, "criteria": "",
        }]
        rg.score_recording = lambda mp4: {"fvc_ms": 10.0}
        rg.make_diff_clip = fake_diff
        try:
            with tempfile.TemporaryDirectory() as d:
                root = Path(d)
                rel = root / "releases" / "v0.2.0"
                prev_rel = root / "releases" / "v0.1.0"
                art_root = root / "cache"
                art = art_root / "v0.2.0"
                scratch = root / "scratch"
                prev_art_vid = art_root / "v0.1.0" / "videos" / "cuj1-test.mp4"
                prev_art_vid.parent.mkdir(parents=True)
                prev_art_vid.write_bytes(b"prev-mp4")

                args = argparse.Namespace(profile="smoke", emacs="emacs")
                with contextlib.redirect_stdout(io.StringIO()):
                    res = rg.run_journeys(
                        args, rel, scratch, DM(), prev_rel, rg.FlakeTracker(),
                        art_dir=art, prev_ver="v0.1.0", artifacts_root=art_root,
                    )
                self.assertEqual(seen_prev, [prev_art_vid])
                self.assertTrue((art / "videos" / "cuj1-test.mp4").is_file())
                self.assertTrue((art / "videos" / "cuj1-test-diff.mp4").is_file())
                self.assertTrue((art / "logs" / "journeys" / "cuj1-test.log").is_file())
                self.assertTrue((art / "artifacts" / "cuj1-test" / "pngs" / "shot.png").is_file())
                self.assertFalse((rel / "videos").exists())
                self.assertFalse((rel / "logs").exists())
                self.assertFalse((rel / "artifacts").exists())

                cuj = res["cujs"][0]
                self.assertEqual(cuj["video"], "videos/cuj1-test.mp4")
                self.assertEqual(cuj["diff_video"], "videos/cuj1-test-diff.mp4")
                self.assertEqual(cuj["log"], "logs/journeys/cuj1-test.log")
                self.assertEqual(cuj["pngs"], ["artifacts/cuj1-test/pngs/shot.png"])
        finally:
            rg._run_cuj_once, rg._cuj_specs, rg.score_recording, rg.make_diff_clip = saved

    def test_report_html_renders_file_uris_for_bulky_artifacts(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rel = root / "releases" / "v0.2.0"
            art = root / "cache" / "v0.2.0"
            rel.mkdir(parents=True)
            art.mkdir(parents=True)
            summary = {
                "version": "v0.2.0",
                "profile": "smoke",
                "timestamp": "2026-12-10T00:00:00Z",
                "duration_s": 1.0,
                "verdict": "PASS",
                "prev_version": "v0.1.0",
                "artifacts_dir": str(art),
                "flake_policy": {"flaky_count": 0, "max_flaky": 2, "passed": True},
                "phases": {
                    "functional": {
                        "verdict": "PASS", "duration_s": 0.5,
                        "items": [{"name": "lint", "status": "PASS", "duration_s": 0.5,
                                   "log": "logs/functional/lint.log", "backtraces": ["artifacts/functional-hermetic/backtraces/bt.txt"]}],
                    },
                    "journeys": {
                        "verdict": "PASS", "duration_s": 0.5,
                        "cujs": [{"name": "CUJ 1", "mode": "reparent", "status": "PASS",
                                  "passes": 1, "fails": 0, "visual": {},
                                  "video": "videos/cuj1.mp4", "diff_video": "videos/cuj1-diff.mp4",
                                  "log": "logs/journeys/cuj1.log", "pngs": ["artifacts/cuj1/pngs/p.png"],
                                  "backtraces": []}],
                    },
                    "soak": {
                        "verdict": "PASS", "duration_s": 0.5,
                        "soak": {"status": "PASS", "csv": "soak-resources.csv",
                                 "svg": "soak-resources.svg", "log": "logs/soak/soak.log",
                                 "growth_checks": []},
                        "focus_fuzz": [{"mode": "reparent", "steps": 10, "status": "PASS",
                                        "passes": 1, "fails": 0, "duration_s": 0.1,
                                        "log": "logs/soak/focus-fuzz-reparent.log"}],
                        "backtraces": [],
                    },
                },
            }
            html_out = rg.render_html_report(summary, rel)
            self.assertIn((art / "logs/functional/lint.log").resolve().as_uri(), html_out)
            self.assertIn((art / "artifacts/functional-hermetic/backtraces/bt.txt").resolve().as_uri(), html_out)
            self.assertIn((art / "videos/cuj1.mp4").resolve().as_uri(), html_out)
            self.assertIn((art / "videos/cuj1-diff.mp4").resolve().as_uri(), html_out)
            self.assertIn((art / "artifacts/cuj1/pngs/p.png").resolve().as_uri(), html_out)
            self.assertIn((art / "logs/soak/soak.log").resolve().as_uri(), html_out)
            self.assertIn((art / "logs/soak/focus-fuzz-reparent.log").resolve().as_uri(), html_out)
            self.assertIn('href="soak-resources.csv"', html_out)
            self.assertIn('href="soak-resources.svg"', html_out)
            self.assertIn('href="summary.json"', html_out)

    def test_prune_keeps_only_current_and_prev_and_logs(self):
        with tempfile.TemporaryDirectory() as d:
            art_root = Path(d) / "cache"
            for name in ("v0.1.0", "v0.1.1", "v0.2.0-rc1", "v0.2.0"):
                (art_root / name / "videos").mkdir(parents=True)
            (art_root / "note.txt").write_text("keep plain files\n")
            ext = Path(d) / "outside"
            ext.mkdir()
            (art_root / "link-run").symlink_to(ext)

            with contextlib.redirect_stdout(io.StringIO()) as out:
                pruned = rg.prune_artifacts(art_root, keep_names={"v0.2.0", "v0.1.1"})
            self.assertEqual(pruned, ["v0.1.0", "v0.2.0-rc1"])
            self.assertFalse((art_root / "v0.1.0").exists())
            self.assertFalse((art_root / "v0.2.0-rc1").exists())
            self.assertTrue((art_root / "v0.1.1").is_dir())
            self.assertTrue((art_root / "v0.2.0").is_dir())
            self.assertTrue((art_root / "note.txt").is_file())
            self.assertTrue(ext.is_dir())
            self.assertIn("Pruned 2 artifact dir(s)", out.getvalue())

    def test_cli_keep_artifacts_and_summary_artifacts_dir(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            releases = root / "releases"
            art_root = root / "cache"
            (releases / "v0.1.0").mkdir(parents=True)
            (releases / "v0.1.0" / "summary.json").write_text(json.dumps({"version": "v0.1.0"}))
            for name in ("v0.0.9", "v0.1.0"):
                (art_root / name).mkdir(parents=True)

            argv_keep = [
                "release-gate.py", "--profile", "smoke", "--version", "v0.2.0",
                "--prev", "v0.1.0", "--releases-dir", str(releases),
                "--artifacts-dir", str(art_root), "--displays", ":189",
                "--phases", "", "--keep-artifacts",
            ]
            with mock.patch.object(sys, "argv", argv_keep), contextlib.redirect_stdout(io.StringIO()):
                rc = rg.main()
            self.assertEqual(rc, 0)
            self.assertTrue((art_root / "v0.0.9").is_dir())
            summary = json.loads((releases / "v0.2.0" / "summary.json").read_text())
            self.assertEqual(summary["artifacts_dir"], str((art_root / "v0.2.0").resolve()))

            argv_prune = [a for a in argv_keep if a != "--keep-artifacts"]
            with mock.patch.object(sys, "argv", argv_prune), contextlib.redirect_stdout(io.StringIO()) as out:
                rc = rg.main()
            self.assertEqual(rc, 0)
            self.assertFalse((art_root / "v0.0.9").exists())
            self.assertTrue((art_root / "v0.1.0").is_dir())
            self.assertTrue((art_root / "v0.2.0").is_dir())
            self.assertIn("v0.0.9", out.getvalue())


class SanitizerE2E(unittest.TestCase):
    """Verify functional sanitizer build + CTest + E2E run-suite wiring."""

    def test_san_options_include_tsan_supp(self):
        opts_asan = rg._san_options_env("address,undefined", {})
        self.assertIn("detect_leaks=0", opts_asan["ASAN_OPTIONS"])
        self.assertIn("new_delete_type_mismatch=0", opts_asan["ASAN_OPTIONS"])
        self.assertIn("halt_on_error=1", opts_asan["UBSAN_OPTIONS"])

        opts_tsan = rg._san_options_env("thread", {})
        self.assertIn("halt_on_error=1", opts_tsan["TSAN_OPTIONS"])
        if (HERE / "tsan.supp").is_file():
            self.assertIn("suppressions=", opts_tsan["TSAN_OPTIONS"])
            self.assertIn("tsan.supp", opts_tsan["TSAN_OPTIONS"])

    def test_run_san_build_and_test_runs_ctest_and_e2e_and_cleans_bdir(self):
        calls = []
        with tempfile.TemporaryDirectory() as d:
            scratch = Path(d) / "scratch"
            scratch.mkdir()
            log_path = Path(d) / "san.log"

            def fake_run(cmd, lp, env=None, cwd=None, timeout=None, append=False, header=""):
                lp.parent.mkdir(parents=True, exist_ok=True)
                with open(lp, "ab" if append else "wb") as f:
                    f.write(f"fake: {header}\n".encode())
                calls.append({"cmd": list(cmd), "env": dict(env or {}), "header": header})
                if cmd[:2] == ["cmake", "--build"]:
                    bdir = Path(cmd[cmd.index("--build") + 1])
                    (bdir / "module").mkdir(parents=True, exist_ok=True)
                    (bdir / "host").mkdir(parents=True, exist_ok=True)
                    (bdir / "module" / "ecef-module.so").write_bytes(b"")
                    (bdir / "host" / "ecef-host").write_bytes(b"")
                elif cmd[0] == "ctest":
                    bdir = Path(cmd[cmd.index("--test-dir") + 1])
                    self.assertTrue(
                        (bdir / ".qt" / "prefix").is_symlink()
                        or not (rg.PROJ_DIR / ".qt" / "prefix").exists()
                    )
                return 0, 0.1

            with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 mock.patch.object(rg, "_find_san_preload", return_value="/tmp/fake-libtsan.so"):
                rc, _dur = rg._run_san_build_and_test(
                    "thread", "tsan", "/usr/bin/emacs", scratch, log_path,
                    {"ECEF_TEST_DISPLAYS": ":189"}, profile="full",
                    san_out=Path(d) / "san-out", flake_history=Path(d) / "fh.jsonl",
                )
            self.assertEqual(rc, 0)
            self.assertFalse((scratch / "build-tsan").exists())
            headers = [c["header"] for c in calls]
            self.assertTrue(any(h.startswith("ctest ") for h in headers), headers)
            e2e = [c for c in calls if h_match(c["header"])]
            self.assertEqual(len(e2e), 1, headers)
            cmd = e2e[0]["cmd"]
            self.assertIn("--tier", cmd)
            self.assertIn("1", cmd)
            self.assertEqual(e2e[0]["env"]["ECEF_TEST_SAN"], "thread")
            self.assertEqual(e2e[0]["env"]["ECEF_TEST_PRELOAD"], "/tmp/fake-libtsan.so")
            self.assertNotIn("LD_PRELOAD", e2e[0]["env"])
            self.assertTrue(e2e[0]["env"]["ECEF_TEST_MODULE"].endswith("module/ecef-module.so"))
            self.assertTrue(e2e[0]["env"]["ECEF_TEST_HOST"].endswith("host/ecef-host"))


def h_match(h: str) -> bool:
    return h.startswith("e2e run-suite ")


class PerformanceInterleavedBaseline(unittest.TestCase):
    """Hermetic tests for performance interleaved A/B baseline, fallback, and verdict logic."""

    @staticmethod
    def _fake_prev_summary(page_load_samples):
        return {
            "version": "v0.1.1",
            "phases": {
                "performance": {
                    "metrics": {
                        "bench.page_load_ms": {
                            "group": "bench",
                            "samples": list(page_load_samples),
                            "median": float(sorted(page_load_samples)[len(page_load_samples) // 2]),
                            "unit": "ms",
                            "higher_is_better": False,
                            "min_rel_delta": 0.05,
                            "min_abs_delta": 15.0,
                        },
                    }
                }
            },
        }

    def _make_fake_runner(self, prev_dir, prev_pl, cur_pl, calls, power=None):
        def fake_run(cmd, log_path, env=None, cwd=None, timeout=None, append=False, header=""):
            log_path.parent.mkdir(parents=True, exist_ok=True)
            with open(log_path, "ab" if append else "wb") as f:
                f.write(f"fake: {header}\n".encode())
            if "--from-json" in cmd:
                return 0, 0.1
            ecef_dir = cmd[cmd.index("--ecef-dir") + 1] if "--ecef-dir" in cmd else ""
            script = next((c for c in cmd if c.endswith(".py")), "")
            name = Path(script).name
            is_prev = (ecef_dir == str(prev_dir)) or (str(prev_dir) in script)
            side = "prev" if is_prev else "cur"
            pl = prev_pl if is_prev else cur_pl
            calls.append({"script": name, "side": side, "cmd": list(cmd)})
            n_runs = int(cmd[cmd.index("--runs") + 1]) if "--runs" in cmd else 1
            if name == "bench.py":
                out_p = Path(cmd[cmd.index("--out") + 1])
                out_p.parent.mkdir(parents=True, exist_ok=True)
                raw = [{"engine": "ecef", "page_load_ms": pl + i * 0.1, "idle_cpu_pct": 0.2} for i in range(n_runs)]
                doc = {"raw_runs": raw, "results": [raw[0]]}
                out_p.write_text(json.dumps(doc))
            elif name == "bench-chrome.py":
                out_p = Path(cmd[cmd.index("--json-out") + 1])
                out_p.parent.mkdir(parents=True, exist_ok=True)
                browsers = cmd[cmd.index("--browsers") + 1] if "--browsers" in cmd else "ecef,chrome"
                doc = {
                    "meta": {"runs": n_runs},
                    "ecef_reparent_runs": [{"first_paint_ms": pl + i * 0.1} for i in range(n_runs)],
                    "ecef_exwm_runs": [{"first_paint_ms": pl + 1.0 + i * 0.1} for i in range(n_runs)],
                    "chrome_runs": [{"first_paint_ms": 60.0}] if "chrome" in browsers else [],
                    "ecef_reparent_median": {"first_paint_ms": pl},
                    "ecef_exwm_median": {"first_paint_ms": pl + 1.0},
                    "chrome_median": {"first_paint_ms": 60.0} if "chrome" in browsers else None,
                }
                out_p.write_text(json.dumps(doc))
            elif name == "bench-std.py":
                out_p = Path(cmd[cmd.index("--json-out") + 1])
                out_p.parent.mkdir(parents=True, exist_ok=True)
                browsers = cmd[cmd.index("--browsers") + 1] if "--browsers" in cmd else "ecef,chrome"
                doc = {
                    "meta": {"runs": n_runs, "suites": ["speedometer3"]},
                    "medians": {"ecef_reparent": {"speedometer3": 20.0}, "ecef_exwm": None, "chrome": None},
                    "runs": {
                        "ecef_reparent": [{"suites": {"speedometer3": {"score": 20.0}}}] * n_runs,
                        "ecef_exwm": [{"suites": {"speedometer3": {"score": 19.8}}}] * n_runs if "--mode" in cmd and cmd[cmd.index("--mode") + 1] == "both" else [],
                        "chrome": [{"suites": {"speedometer3": {"score": 30.0}}}] if "chrome" in browsers else [],
                    },
                }
                out_p.write_text(json.dumps(doc))
            elif name == "bench-power.py":
                out_p = Path(cmd[cmd.index("--json") + 1])
                out_p.parent.mkdir(parents=True, exist_ok=True)
                wl = {"browser_cpu_pct": 12.0}
                if power:
                    jitter = 0.01 * sum(1 for c in calls if c["script"] == name)
                    wl = {k: v + jitter for k, v in power[side].items()}
                doc = {
                    "meta": {"runs": n_runs},
                    "medians": {"gpu": {"scroll-1080p": wl}, "sw": {}},
                    "runs": {
                        "gpu": [{"workloads": {"scroll-1080p": dict(wl)}} for _ in range(n_runs)],
                        "sw": [],
                    },
                }
                out_p.write_text(json.dumps(doc))
            return 0, 0.25
        return fake_run

    def test_find_prev_tarball(self):
        with tempfile.TemporaryDirectory() as d:
            prev_rel = Path(d) / "v0.1.1"
            self.assertIsNone(rg.find_prev_tarball(None))
            self.assertIsNone(rg.find_prev_tarball(prev_rel))
            prev_rel.mkdir(parents=True)
            self.assertIsNone(rg.find_prev_tarball(prev_rel))
            other = prev_rel / "ecef-0.1.1-rc1.tar.gz"
            other.write_bytes(b"fake-tarball")
            self.assertEqual(rg.find_prev_tarball(prev_rel), other)
            tb = prev_rel / "ecef-0.1.1.tar.gz"
            tb.write_bytes(b"fake-tarball")
            self.assertEqual(rg.find_prev_tarball(prev_rel), tb)
            args = argparse.Namespace(prev="v0.1.1")
            self.assertEqual(rg.describe_prev_source(args, prev_rel), ("tarball", str(tb)))
            kind, why = rg.describe_prev_source(args, None)
            self.assertIsNone(kind)
            self.assertIn("no git tag v0.1.1", why)

    @unittest.skipUnless(shutil.which("git"), "git not installed")
    def test_prev_source_from_git_tag(self):
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d) / "repo"
            repo.mkdir()
            (repo / "Makefile").write_text("all:\n")
            git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t",
                   "-c", "core.hooksPath=/dev/null",
                   "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"]
            git_env = {k: v for k, v in os.environ.items() if k != "LD_PRELOAD"}
            for cmd in (["init", "-q"], ["add", "Makefile"], ["commit", "--no-verify", "-q", "-m", "r"],
                        ["tag", "-a", "-m", "v0.1.1", "v0.1.1"]):
                subprocess.run(git + cmd, check=True, stdout=subprocess.DEVNULL, env=git_env)
            prev_rel = Path(d) / "releases" / "v0.1.1"
            prev_rel.mkdir(parents=True)
            (prev_rel / "ecef-0.1.1.tar.gz").write_bytes(b"fake")
            with mock.patch.object(rg, "GIT_DIR", repo):
                self.assertEqual(rg.prev_git_tag("v0.1.1"), "v0.1.1")
                self.assertIsNone(rg.prev_git_tag("v9.9.9"))
                args = argparse.Namespace(prev="v0.1.1")
                self.assertEqual(rg.describe_prev_source(args, prev_rel), ("git-tag", "git tag v0.1.1"))
                self.assertEqual(rg.describe_prev_source(args, None)[0], "git-tag")
                tb = rg.git_archive_prev("v0.1.1", Path(d) / "out")
            self.assertEqual(tb.name, "ecef-0.1.1.tar.gz")
            with tarfile.open(tb) as t:
                self.assertIn("ecef-0.1.1/Makefile", t.getnames())

    def test_default_releases_dir_outside_tree(self):
        argv = ["release-gate.py", "--phases", "", "--dry-run", "--displays", ":189"]
        for env, want in (({}, Path.home() / ".cache" / "ecef" / "release-gate"),
                          ({"RELEASE_DIR": "/nonexistent/rel"}, Path("/nonexistent/rel"))):
            with mock.patch.dict(os.environ, env), mock.patch.object(sys, "argv", argv), \
                 mock.patch.object(rg, "resolve_prev_summary", return_value=(None, None, None)) as rps, \
                 contextlib.redirect_stdout(io.StringIO()):
                if not env:
                    os.environ.pop("RELEASE_DIR", None)
                self.assertEqual(rg.main(), 0)
            self.assertEqual(rps.call_args[0][1], want.resolve())

    def test_interleaved_abab_order_and_regression(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rel = root / "releases" / "v0.3.0"
            prev_rel = root / "releases" / "v0.1.1"
            prev_rel.mkdir(parents=True)
            tb = prev_rel / "ecef-0.1.1.tar.gz"
            tb.write_bytes(b"fake")
            prev_built = root / "prev-built"
            (prev_built / "bench").mkdir(parents=True)
            (prev_built / "bench" / "bench.py").write_text("# stub\n")
            calls = []
            build_calls = []

            def fake_build(tarball, scratch_dir, log_path, art_dir=None):
                build_calls.append(tarball)
                return prev_built, {
                    "tarball": str(tarball), "status": "PASS", "duration_s": 1.2,
                    "log": "logs/performance/prev-build.log", "error": None,
                }

            fake_run = self._make_fake_runner(prev_built, prev_pl=125.0, cur_pl=125.0, calls=calls)
            args = argparse.Namespace(profile="full", emacs="emacs", no_perf_lock=True)
            with mock.patch.object(rg, "build_prev_release", side_effect=fake_build), \
                 mock.patch.object(rg, "get_path_fstype", return_value="ext4"), \
                 mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()):
                perf = rg.run_performance(
                    args, rel, root / "scratch", [":189"], None,
                    art_dir=rel, prev_rel_dir=prev_rel, dm=None,
                )
            self.assertEqual(build_calls, [tb])
            self.assertEqual(perf["comparison_mode"], "interleaved")
            self.assertEqual(perf["verdict"], "PASS")
            expected_abab = ["prev", "cur"] * rg.PERF_INTERLEAVED_RUNS
            self.assertEqual(perf["interleaving"]["bench"], expected_abab)
            for group, script in (
                ("bench", "bench.py"),
                ("bench-chrome-dual", "bench-chrome.py"),
                ("bench-std", "bench-std.py"),
                ("bench-power", "bench-power.py"),
            ):
                if group in perf["interleaving"]:
                    seq = [c["side"] for c in calls if c["script"] == script]
                    self.assertEqual(seq, expected_abab, f"{group} not ABAB: {seq}")
                    self.assertEqual(perf["interleaving"][group], expected_abab)

            # Now simulate real regression (cur 160ms vs prev 100ms).
            calls.clear()
            fake_bad = self._make_fake_runner(prev_built, prev_pl=100.0, cur_pl=160.0, calls=calls)
            with mock.patch.object(rg, "build_prev_release", side_effect=fake_build), \
                 mock.patch.object(rg, "get_path_fstype", return_value="ext4"), \
                 mock.patch.object(rg, "run_cmd_logged", side_effect=fake_bad), \
                 contextlib.redirect_stdout(io.StringIO()):
                perf_bad = rg.run_performance(
                    args, rel, root / "scratch2", [":189"], None,
                    art_dir=rel, prev_rel_dir=prev_rel, dm=None,
                )
            self.assertEqual(perf_bad["verdict"], "FAIL")
            self.assertIn("bench.page_load_ms", perf_bad["regressions"])

    def test_fallback_to_stored_when_build_fails(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rel = root / "releases" / "v0.3.0"
            prev_rel = root / "releases" / "v0.1.1"
            prev_rel.mkdir(parents=True)
            (prev_rel / "ecef-0.1.1.tar.gz").write_bytes(b"corrupt")
            prev_summary = self._fake_prev_summary([100.0, 100.5, 99.5, 100.2, 99.8])

            def fake_fail_build(tarball, scratch_dir, log_path, art_dir=None):
                return None, {"tarball": str(tarball), "status": "FAIL", "duration_s": 0.2, "log": None, "error": "boom"}

            fake_run = self._make_fake_runner(root / "unused", prev_pl=100.0, cur_pl=140.0, calls=[])
            args = argparse.Namespace(profile="full", emacs="emacs", no_perf_lock=True)
            with mock.patch.object(rg, "build_prev_release", side_effect=fake_fail_build), \
                 mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()):
                perf = rg.run_performance(
                    args, rel, root / "scratch", [":189"], prev_summary,
                    art_dir=rel, prev_rel_dir=prev_rel, dm=None,
                )
            self.assertEqual(perf["comparison_mode"], "stored")
            self.assertEqual(perf["verdict"], "FAIL")
            self.assertIn("bench.page_load_ms", perf["regressions"])
            self.assertEqual(perf["prev_build"]["status"], "FAIL")

    def _perf_with_power(self, power):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rel = root / "releases" / "v0.3.0"
            prev_rel = root / "releases" / "v0.1.1"
            prev_rel.mkdir(parents=True)
            (prev_rel / "ecef-0.1.1.tar.gz").write_bytes(b"fake")
            prev_built = root / "prev-built"
            (prev_built / "bench").mkdir(parents=True)
            (prev_built / "bench" / "bench.py").write_text("# stub\n")

            def fake_build(tarball, scratch_dir, log_path, art_dir=None):
                return prev_built, {"tarball": str(tarball), "status": "PASS", "duration_s": 0.5, "log": None, "error": None}

            fake_run = self._make_fake_runner(prev_built, prev_pl=100.0, cur_pl=100.0, calls=[], power=power)
            args = argparse.Namespace(profile="full", emacs="emacs", no_perf_lock=True)
            with mock.patch.object(rg, "build_prev_release", side_effect=fake_build), \
                 mock.patch.object(rg, "get_path_fstype", return_value="ext4"), \
                 mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 contextlib.redirect_stdout(io.StringIO()):
                perf = rg.run_performance(args, rel, root / "scratch", [":189"], None,
                                          art_dir=rel, prev_rel_dir=prev_rel, dm=None)
            html_out = rg.render_html_report({
                "version": "v0.3.0", "profile": "full", "timestamp": "2026-12-11T00:00:00Z",
                "duration_s": 1.0, "verdict": perf["verdict"], "prev_version": "v0.1.1",
                "artifacts_dir": str(rel), "flake_policy": {"flaky_count": 0, "max_flaky": 2, "passed": True},
                "phases": {"performance": perf},
            }, rel)
            return perf, html_out

    def test_power_is_informational_cpu_gates(self):
        if not (rg.PROJ_DIR / "bench" / "bench-power.py").is_file():
            self.skipTest("bench-power.py absent")
        base = {"browser_cpu_pct": 12.0, "gpu_busy_pct": 20.0}
        perf, html_out = self._perf_with_power({
            "prev": dict(base, gpu_power_w=20.0, rapl_pkg_w=10.0),
            "cur": dict(base, gpu_power_w=25.0, rapl_pkg_w=13.0),
        })
        self.assertEqual(perf["comparison_mode"], "interleaved")
        self.assertEqual(perf["verdict"], "PASS")
        self.assertEqual(perf["regressions"], [])
        self.assertEqual(sorted(perf["informational_worse"]),
                         ["power.gpu.scroll-1080p.gpu_power_w", "power.gpu.scroll-1080p.rapl_pkg_w"])
        row = next(d for d in perf["deltas"] if d["metric"] == "power.gpu.scroll-1080p.gpu_power_w")
        self.assertTrue(row["informational"])
        self.assertEqual(row["verdict"], "INFO-WORSE")
        self.assertAlmostEqual(row["rel_delta_pct"], 25.0, delta=0.5)
        self.assertIn("INFO-WORSE", html_out)
        self.assertIn("badge warn", html_out)

        perf_bad, _ = self._perf_with_power({
            "prev": dict(base, gpu_power_w=20.0),
            "cur": dict(base, browser_cpu_pct=18.0, gpu_power_w=20.0),
        })
        self.assertEqual(perf_bad["verdict"], "FAIL")
        self.assertEqual(perf_bad["regressions"], ["power.gpu.scroll-1080p.browser_cpu_pct"])
        cpu = next(d for d in perf_bad["deltas"] if d["metric"] == "power.gpu.scroll-1080p.browser_cpu_pct")
        self.assertFalse(cpu["informational"])


class MannWhitneyAndBaselines(unittest.TestCase):
    """Direct tests for mann_whitney_u and baselines.json threshold fallback."""

    def test_mann_whitney_u(self):
        _, p_empty = rg.mann_whitney_u([], [1.0, 2.0])
        self.assertEqual(p_empty, 1.0)
        _, p_same = rg.mann_whitney_u([10.0, 10.2, 10.1, 9.9, 10.0], [10.0, 10.1, 9.9, 10.2, 10.0])
        self.assertGreater(p_same, rg.MWU_ALPHA)
        _, p_diff = rg.mann_whitney_u([20.0, 20.1, 20.2, 20.3, 20.4], [10.0, 10.1, 10.2, 10.3, 10.4])
        self.assertLess(p_diff, rg.MWU_ALPHA)
        _, p_ties = rg.mann_whitney_u([5.0, 5.0, 5.0, 5.0, 5.0], [5.0, 5.0, 5.0, 5.0, 5.0])
        self.assertEqual(p_ties, 1.0)

    def test_baselines_json_fallback_thresholds(self):
        with tempfile.TemporaryDirectory() as d:
            bpath = Path(d) / "baselines.json"
            bpath.write_text(json.dumps({
                "metrics": {
                    "idle_cpu_pct": {"baseline": 0.1, "max_ratio": 1.5, "max_abs_delta": 0.5, "unit": "%"},
                    "first_paint_ms": {"baseline": 100.0, "max_ratio": 1.35, "max_abs_delta": 10.0, "unit": "ms"},
                }
            }))
            cur = {
                # max(0.1*1.5=0.15, 0.1+0.5=0.6) -> 0.6; 0.55 <= 0.6 PASS
                "bench.idle_cpu_pct": {"group": "bench", "samples": [0.55], "unit": "%", "higher_is_better": False},
                # max(100*1.35=135, 100+10=110) -> 135; 140 > 135 REGRESSION
                "bench.first_paint_ms": {"group": "bench", "samples": [140.0], "unit": "ms", "higher_is_better": False},
                # Not in baselines.json -> BASELINE
                "bench.unknown_metric": {"group": "bench", "samples": [42.0], "unit": "ms", "higher_is_better": False},
            }
            rows = {r["metric"]: r for r in rg.compare_metrics_mwu(cur, None, bpath)}
            self.assertEqual(rows["bench.idle_cpu_pct"]["source"], "baselines.json")
            self.assertEqual(rows["bench.idle_cpu_pct"]["verdict"], "PASS")
            self.assertEqual(rows["bench.first_paint_ms"]["source"], "baselines.json")
            self.assertEqual(rows["bench.first_paint_ms"]["verdict"], "REGRESSION")
            self.assertEqual(rows["bench.unknown_metric"]["source"], "first_release")
            self.assertEqual(rows["bench.unknown_metric"]["verdict"], "BASELINE")

    def test_repo_baselines_json_schema_matches_gate(self):
        bpath = HERE / "baselines.json"
        self.assertTrue(bpath.is_file(), "tests/baselines.json missing")
        doc = json.loads(bpath.read_text(encoding="utf-8"))
        self.assertIn("metrics", doc)
        for key in ("idle_cpu_pct", "first_paint_ms", "max_stall_ms", "pss_total_mb", "pss_web_per_view_mb"):
            self.assertIn(key, doc["metrics"])
            self.assertIn("baseline", doc["metrics"][key])
        self.assertFalse(doc["metrics"]["pss_total_mb"].get("informational", False))
        self.assertFalse(doc["metrics"]["pss_web_per_view_mb"].get("informational", False))
        self.assertTrue(doc["metrics"]["pss_host_mb"].get("informational", False))
        self.assertIn("pss_priv_mb", rg.INFORMATIONAL_BENCH_METRICS)
        self.assertIn("pss_host_mb", rg.INFORMATIONAL_BENCH_METRICS)
        self.assertNotIn("pss_total_mb", rg.INFORMATIONAL_BENCH_METRICS)
        th = doc.get("p3_p4_thresholds", {})
        self.assertEqual(th.get("mwu_alpha"), rg.MWU_ALPHA)
        self.assertEqual(th.get("min_rel_delta"), rg.MIN_REL_DELTA)
        self.assertEqual(th.get("soak_max_growth_pct"), rg.SOAK_MAX_GROWTH_PCT)


class JourneysSpecsAndDispatch(unittest.TestCase):
    """Verify user-journey specs cover required areas and dispatch specialized runners."""

    def test_full_specs_cover_hidpi_exwm_ime_flicker_youtube(self):
        specs = rg._cuj_specs("full")
        suites = {s["suite"] for s in specs}
        modes = {s["mode"] for s in specs}
        self.assertTrue(any(s.get("scale") == "2" for s in specs), specs)
        self.assertIn("exwm", modes)
        self.assertIn("ime", suites)
        self.assertIn("flicker", suites)
        self.assertIn("yt-nav", suites)
        self.assertIn("qa", suites)

    def test_run_cuj_once_dispatches_ime_and_qa(self):
        seen_cmds = []

        class DM:
            def start_x(self, disp, geom):
                pass

            def stop_x(self, disp):
                pass

        def fake_run(cmd, log_path, env=None, cwd=None, timeout=None, append=False, header=""):
            seen_cmds.append((list(cmd), dict(env or {})))
            return 0, 0.1

        with tempfile.TemporaryDirectory() as d:
            out_dir = Path(d) / "out"
            out_dir.mkdir()
            mp4 = Path(d) / "v.mp4"
            log = Path(d) / "cuj.log"
            with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 mock.patch.object(rg.subprocess, "Popen") as popen_m, \
                 mock.patch.object(rg, "stop_ffmpeg"):
                popen_m.return_value = mock.MagicMock()
                rg._run_cuj_once(
                    {"id": "cuj15-ime", "suite": "ime", "mode": "reparent", "geom": "1280x1024x24"},
                    ":189", out_dir, mp4, log, "emacs", 30, DM(),
                )
                rg._run_cuj_once(
                    {"id": "cuj17-qa-sites", "suite": "qa", "mode": "reparent", "geom": "1280x1024x24"},
                    ":189", out_dir, mp4, log, "emacs", 30, DM(),
                )
            self.assertTrue(seen_cmds[0][0][0].endswith("ime-run.sh"))
            self.assertEqual(seen_cmds[0][0][1], "ime")
            self.assertEqual(seen_cmds[1][0][0], "bash")
            self.assertTrue(seen_cmds[1][0][1].endswith("qa-run.sh"))
            self.assertEqual(seen_cmds[1][1]["QA_RESULTS"], str(out_dir / "results"))


class TestEnvPreflight(unittest.TestCase):
    """Verify release-gate test-environment preflight and incomplete banner."""

    def test_check_test_environment_detects_missing_variants(self):
        with tempfile.TemporaryDirectory() as d:
            env = {
                "ECEF_EWM_EMACS_DIR": str(Path(d) / "no-emacs"),
                "ECEF_TEST_ELPA": str(Path(d) / "no-elpa"),
                "ECEF_TEST_EMACS": str(Path(d) / "no-notk"),
            }
            with mock.patch.dict(os.environ, env), \
                 contextlib.redirect_stdout(io.StringIO()), \
                 contextlib.redirect_stderr(io.StringIO()):
                info = rg.check_test_environment(require=True)
            self.assertFalse(info["complete"])
            self.assertEqual(info["rc"], 1)
            self.assertEqual(set(info["missing_or_stale"]), {"notk", "pwayl", "pgtk", "ewm", "exwm"})

    def test_full_gate_refuses_incomplete_unless_allowed(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            incomplete = {
                "complete": False, "require": True, "rc": 1,
                "variants": {"pwayl": {"status": "MISSING", "detail": "not found"}},
                "missing_or_stale": ["pwayl"],
            }
            argv = [
                "release-gate.py", "--profile", "full", "--version", "v0.9.0",
                "--releases-dir", str(root / "rel"), "--artifacts-dir", str(root / "art"),
                "--displays", ":189", "--phases", "functional",
            ]
            with mock.patch.object(sys, "argv", argv), \
                 mock.patch.object(rg, "check_test_environment", return_value=incomplete), \
                 contextlib.redirect_stdout(io.StringIO()), \
                 contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(rg.main(), 2)

            allowed = dict(incomplete, require=False, rc=0)
            func_pass = {"verdict": "PASS", "duration_s": 0.1, "items": []}
            with mock.patch.object(sys, "argv", argv + ["--allow-missing-test-env"]), \
                 mock.patch.object(rg, "check_test_environment", return_value=allowed), \
                 mock.patch.object(rg, "run_functional_safety", return_value=func_pass), \
                 contextlib.redirect_stdout(io.StringIO()), \
                 contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(rg.main(), 0)
            summary = json.loads((root / "rel" / "v0.9.0" / "summary.json").read_text())
            self.assertFalse(summary["test_env"]["complete"])
            report = (root / "rel" / "v0.9.0" / "report.html").read_text()
            self.assertIn("INCOMPLETE TEST ENVIRONMENT", report)


class ProfileSelectionAndDedup(unittest.TestCase):
    """Verify --profile support (fast/nightly/release/full/smoke) and functional/journeys/soak dedup."""

    def test_profile_configs_and_aliases(self):
        for p in ("smoke", "fast", "nightly", "release", "full"):
            cfg = rg.profile_config(p)
            self.assertIn("soak_min", cfg)
        self.assertEqual(rg.profile_config("full"), rg.profile_config("release"))

        rel = rg.profile_config("release")
        self.assertTrue(rel["full_suites"])
        self.assertTrue(rel["require_test_env"])
        self.assertEqual((rel["fuzz_mode"], rel["fuzz_secs"]), ("proto", 600))
        self.assertEqual((rel["soak_min"], rel["exwm_soak_min"], rel["ewm_soak_secs"]), (60.0, 45.0, 600))

        nightly = rg.profile_config("nightly")
        self.assertTrue(nightly["full_suites"])
        self.assertTrue(nightly["require_test_env"])
        self.assertEqual((nightly["fuzz_mode"], nightly["fuzz_secs"]), ("all", 1200))
        self.assertEqual((nightly["soak_min"], nightly["exwm_soak_min"], nightly["ewm_soak_secs"]), (60.0, 45.0, 600))

        fast = rg.profile_config("fast")
        self.assertTrue(fast["full_suites"])
        self.assertFalse(fast["require_test_env"])
        self.assertEqual((fast["fuzz_mode"], fast["fuzz_secs"]), ("all", 60))
        self.assertEqual((fast["soak_min"], fast["exwm_soak_min"], fast["ewm_soak_secs"]), (15.0, 10.0, 300))

    def test_extended_dedup_depends_on_active_phases(self):
        all_ext = rg._load_extended_suites()
        self.assertGreater(len(all_ext), 50)

        sel_all, exc_all = rg.select_extended_suites(all_ext, {"functional", "journeys", "performance", "soak"})
        expected_exc = set(rg.JOURNEYS_COVERED_SUITES) | set(rg.SOAK_COVERED_SUITES)
        self.assertEqual(set(exc_all), expected_exc)
        for s in expected_exc:
            self.assertNotIn(s, sel_all)

        sel_fj, exc_fj = rg.select_extended_suites(all_ext, {"functional", "journeys"})
        self.assertEqual(set(exc_fj), set(rg.JOURNEYS_COVERED_SUITES))
        for s in rg.SOAK_COVERED_SUITES:
            self.assertIn(s, sel_fj)

        sel_f, exc_f = rg.select_extended_suites(all_ext, {"functional"})
        self.assertEqual(exc_f, [])
        self.assertEqual(sel_f, all_ext)

    def test_wm_matrix_dedup_exwm_suites_covered_by_extended(self):
        all_ext = set(rg._load_extended_suites())
        for s in rg.WM_MATRIX_REDUNDANT_EXWM:
            self.assertIn(s, all_ext)
        wm = rg.select_wm_matrix_suites(include_exwm_dups=False)
        self.assertEqual(len(wm), len(rg.WM_MATRIX_MUTTER_SUITES))
        self.assertTrue(all(s.endswith("@mutter-like") for s in wm))
        for s in rg.WM_MATRIX_REDUNDANT_EXWM:
            self.assertNotIn(s, wm)

    def test_functional_safety_profiles_and_dedup_commands(self):
        for prof, want_fuzz_name, want_fuzz_arg, phases_str in (
            ("fast", "fuzz-all-60s", "60", "functional,journeys,performance,soak"),
            ("nightly", "fuzz-all-1200s", "1200", "functional,journeys,performance,soak"),
            ("release", "fuzz-600s", "FUZZ_TIME=600", "functional,journeys,performance,soak"),
            ("release", "fuzz-600s", "FUZZ_TIME=600", "functional"),
        ):
            with self.subTest(prof=prof, phases=phases_str):
                seen = []

                def fake_run(cmd, lp, env=None, cwd=None, timeout=None, append=False, header=""):
                    lp.parent.mkdir(parents=True, exist_ok=True)
                    lp.write_text("ok\n")
                    seen.append(list(cmd))
                    return 0, 0.1

                with tempfile.TemporaryDirectory() as d:
                    root = Path(d)
                    args = argparse.Namespace(
                        profile=prof, emacs="emacs", displays=":189", phases=phases_str,
                    )
                    with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                         mock.patch.object(rg, "_run_san_build_and_test", return_value=(0, 0.1)), \
                         contextlib.redirect_stdout(io.StringIO()):
                        res = rg.run_functional_safety(
                            args, root / "rel", root / "scratch", [":189"], rg.FlakeTracker(),
                            art_dir=root / "art",
                        )
                    self.assertEqual(res["verdict"], "PASS")
                    item_names = [it["name"] for it in res["items"]]
                    self.assertIn(want_fuzz_name, item_names)
                    self.assertIn("fuzz-replay", item_names)
                    self.assertIn("wm-matrix", item_names)

                    fuzz_cmds = [c for c in seen if any("run-fuzz.sh" in a or a == "fuzz" for a in c) and "--replay" not in c]
                    self.assertTrue(any(want_fuzz_arg in c for c in fuzz_cmds), fuzz_cmds)

                    cef_cmds = [c for c in seen if any("run-ceftests.sh" in a for a in c)]
                    if cef_cmds:
                        self.assertNotIn("--dry-run", cef_cmds[0])
                    ds_cmds = [c for c in seen if any("test_dist_smoke.py" in a for a in c)]
                    if ds_cmds:
                        self.assertIn("--make-dist", ds_cmds[0])

                    ext_cmds = [c for c in seen if any("extended-flake.jsonl" in a for a in c)]
                    self.assertEqual(len(ext_cmds), 1)
                    if "journeys" in phases_str and "soak" in phases_str:
                        self.assertNotIn("--tier", ext_cmds[0])
                        self.assertNotIn("qa", ext_cmds[0])
                        self.assertNotIn("ewm-soak", ext_cmds[0])
                        self.assertNotIn("focus-fuzz@exwm", ext_cmds[0])
                    else:
                        self.assertIn("--tier", ext_cmds[0])
                        self.assertIn("2", ext_cmds[0])

                    wm_cmds = [c for c in seen if any("wm-matrix-flake.jsonl" in a for a in c)]
                    self.assertEqual(len(wm_cmds), 1)
                    self.assertNotIn("keys@exwm", wm_cmds[0])
                    self.assertIn("keys@mutter-like", wm_cmds[0])

    def test_performance_benchmark_pair_counts_intact_for_fast_nightly_release(self):
        for prof in ("fast", "nightly", "release", "full"):
            with self.subTest(prof=prof), tempfile.TemporaryDirectory() as d:
                root = Path(d)
                rel = root / "releases" / "v1.1.0"
                prev_rel = root / "releases" / "v1.0.0"
                prev_rel.mkdir(parents=True)
                (prev_rel / "ecef-1.0.0.tar.gz").write_bytes(b"fake")
                prev_built = root / "prev-built"
                (prev_built / "bench").mkdir(parents=True)
                (prev_built / "bench" / "bench.py").write_text("# stub\n")
                calls = []
                helper = PerformanceInterleavedBaseline()
                fake_run = helper._make_fake_runner(prev_built, prev_pl=100.0, cur_pl=100.0, calls=calls)
                args = argparse.Namespace(profile=prof, emacs="emacs", no_perf_lock=True)
                with mock.patch.object(rg, "build_prev_release", return_value=(prev_built, {
                    "tarball": "tb", "status": "PASS", "duration_s": 0.1, "log": None, "error": None,
                })), \
                     mock.patch.object(rg, "get_path_fstype", return_value="ext4"), \
                     mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                     contextlib.redirect_stdout(io.StringIO()):
                    perf = rg.run_performance(
                        args, rel, root / "scratch", [":189"], None,
                        art_dir=rel, prev_rel_dir=prev_rel, dm=None,
                    )
                self.assertEqual(perf["verdict"], "PASS")
                for group in ("bench", "bench-chrome-dual", "bench-std", "bench-power"):
                    if group in perf["interleaving"]:
                        self.assertEqual(
                            len(perf["interleaving"][group]),
                            2 * rg.PERF_INTERLEAVED_RUNS,
                            f"{prof} {group} must keep {rg.PERF_INTERLEAVED_RUNS} pairs",
                        )

    def test_soak_durations_per_profile(self):
        class DM:
            def start_x(self, disp, geom):
                pass

            def stop_x(self, disp):
                pass

            def pick_display(self):
                return ":189"

        for prof, want_rep, want_exwm, want_ewm in (
            ("fast", "15.0", "10.0", "300"),
            ("nightly", "60.0", "45.0", "600"),
            ("release", "60.0", "45.0", "600"),
        ):
            with self.subTest(prof=prof), tempfile.TemporaryDirectory() as d:
                root = Path(d)
                seen_envs = []

                def fake_run(cmd, lp, env=None, cwd=None, timeout=None, append=False, header=""):
                    lp.parent.mkdir(parents=True, exist_ok=True)
                    lp.write_text("ok\n")
                    out_dir = Path(env["ECEF_TEST_OUT_DIR"])
                    out_dir.mkdir(parents=True, exist_ok=True)
                    for name in ("soak", "focus-fuzz", "ewm-real", "ewm-focus-fuzz"):
                        (out_dir / f"{name}.result").write_text("PASS ok\n")
                    seen_envs.append((list(cmd), dict(env or {})))
                    return 0, 0.1

                with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                     mock.patch.object(rg, "display_active", return_value=True), \
                     mock.patch.dict(os.environ, {
                         "ECEF_TEST_EMACS_PGTK": sys.executable,
                         "ECEF_TEST_EMACS_PWAYL": sys.executable,
                     }, clear=False), \
                     contextlib.redirect_stdout(io.StringIO()):
                    args = argparse.Namespace(profile=prof, emacs="emacs")
                    res = rg.run_soak(args, root / "rel", root / "scratch", DM(), art_dir=root / "art")
                self.assertEqual(res["verdict"], "PASS")
                soak_envs = [e for c, e in seen_envs if c[-1] == "soak"]
                self.assertEqual(soak_envs[0]["ECEF_TEST_SOAK_MIN"], want_rep)
                self.assertEqual(soak_envs[1]["ECEF_TEST_SOAK_MIN"], want_exwm)
                ewm_envs = [e for c, e in seen_envs if c[0].endswith("ewm-real.sh")]
                self.assertTrue(ewm_envs and all(e["ECEF_EWM_SOAK_SECS"] == want_ewm for e in ewm_envs))

    def test_cli_dry_run_all_profiles(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for prof in ("fast", "nightly", "release", "full", "smoke"):
                argv = [
                    "release-gate.py", "--profile", prof,
                    "--releases-dir", str(root / "rel"),
                    "--artifacts-dir", str(root / "art"),
                    "--displays", ":189", "--dry-run",
                ]
                with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(rg.main(), 0, prof)


class LoudSkipsAndWaylandTier(unittest.TestCase):
    """Verify Loud Skips allowlist enforcement/reporting and Wayland-session functional tier."""

    def _run_gate_with_fake_functional(self, root: Path, profile: str, inject_fn):
        rel = root / "rel"
        art = root / "art"
        scratch = root / "scratch"
        complete_env = {"complete": True, "require": False, "rc": 0, "variants": {}, "missing_or_stale": []}

        def fake_run(cmd, lp, env=None, cwd=None, timeout=None, append=False, header=""):
            lp.parent.mkdir(parents=True, exist_ok=True)
            lp.write_text("ok\n")
            inject_fn(cmd, env or {})
            return 0, 0.1

        argv = [
            "release-gate.py", "--profile", profile, "--version", "v1.1.0-test",
            "--releases-dir", str(rel), "--artifacts-dir", str(art),
            "--displays", ":189", "--phases", "functional", "--emacs", sys.executable,
        ]
        buf = io.StringIO()
        with mock.patch.object(sys, "argv", argv), \
             mock.patch.dict(os.environ, {"ECEF_TEST_OUT_DIR": str(scratch)}, clear=False), \
             mock.patch.object(rg, "check_test_environment", return_value=complete_env), \
             mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
             mock.patch.object(rg, "_run_san_build_and_test", return_value=(0, 0.1)), \
             contextlib.redirect_stdout(buf), \
             contextlib.redirect_stderr(io.StringIO()):
            rc = rg.main()
        summary = json.loads((rel / "v1.1.0-test" / "summary.json").read_text())
        report = (rel / "v1.1.0-test" / "report.html").read_text()
        return rc, buf.getvalue(), summary, report

    def test_unallowlisted_skip_fails_gate_and_prints_summary(self):
        with tempfile.TemporaryDirectory() as d:
            def inject(cmd, env):
                if any("hermetic-flake.jsonl" in a for a in cmd):
                    out_dir = Path(env["ECEF_TEST_OUT_DIR"]) / "video"
                    out_dir.mkdir(parents=True, exist_ok=True)
                    (out_dir / "video.result").write_text(
                        "PASS video-plays-frames ok\n"
                        "SKIP video-vaapi-decode hardware VA-API unavailable\n"
                    )

            rc, stdout, summary, report = self._run_gate_with_fake_functional(Path(d), "fast", inject)
            self.assertEqual(rc, 1)
            self.assertEqual(summary["verdict"], "FAIL")
            self.assertEqual(summary["phases"]["functional"]["verdict"], "FAIL")
            sp = summary["skip_policy"]
            self.assertFalse(sp["passed"])
            self.assertEqual(sp["total_skips"], 1)
            self.assertEqual(sp["unallowlisted_count"], 1)
            self.assertEqual(sp["entries"][0]["check"], "video-vaapi-decode")
            self.assertFalse(sp["entries"][0]["allowlisted"])
            self.assertIn("Skips: 1 total (0 allowlisted, 1 unallowlisted)", stdout)
            self.assertIn("[SKIP UNALLOWLISTED -> FAIL] functional/video/video-vaapi-decode", stdout)
            self.assertIn("video-vaapi-decode", report)
            self.assertIn("NOT IN SKIP_ALLOWLIST", report)

    def test_allowlisted_skip_passes_gate_and_prints_reason(self):
        with tempfile.TemporaryDirectory() as d:
            def inject(cmd, env):
                if any("extended-flake.jsonl" in a for a in cmd):
                    fh = Path(cmd[cmd.index("--flake-history") + 1])
                    fh.parent.mkdir(parents=True, exist_ok=True)
                    fh.write_text(json.dumps({
                        "suite": "drm-widevine", "status": "SKIP", "live_net": True,
                        "skip_reason": "libwidevinecdm.so absent",
                        "skip_lines": ["SKIP drm-widevine libwidevinecdm.so absent"],
                    }) + "\n")
                    out_dir = Path(env["ECEF_TEST_OUT_DIR"]) / "office-server"
                    out_dir.mkdir(parents=True, exist_ok=True)
                    (out_dir / "office-server.result").write_text(
                        "PASS etherpad ok\n"
                        "SKIP cryptpad-rootless-config needs custom config.js\n"
                    )

            rc, stdout, summary, report = self._run_gate_with_fake_functional(Path(d), "fast", inject)
            self.assertEqual(rc, 0)
            self.assertEqual(summary["verdict"], "PASS")
            sp = summary["skip_policy"]
            self.assertTrue(sp["passed"])
            self.assertEqual(sp["total_skips"], 2)
            self.assertEqual(sp["allowlisted_count"], 2)
            self.assertEqual(sp["unallowlisted_count"], 0)
            self.assertIn("Skips: 2 total (2 allowlisted, 0 unallowlisted)", stdout)
            self.assertIn("[SKIP ALLOWLISTED] functional/drm-widevine/drm-widevine", stdout)
            self.assertIn(rg.SKIP_ALLOWLIST["drm-widevine"], stdout)
            self.assertIn("[SKIP ALLOWLISTED] functional/office-server/cryptpad-rootless-config", stdout)
            self.assertIn(rg.SKIP_ALLOWLIST["cryptpad-rootless-config"], stdout)
            self.assertIn("Skips &amp; Allowlist Audit", report)
            self.assertIn("cryptpad-rootless-config", report)
            self.assertIn("drm-widevine", report)

    def test_unallowlisted_skip_in_soak_fails(self):
        class DM:
            def start_x(self, disp, geom):
                pass

            def stop_x(self, disp):
                pass

            def pick_display(self):
                return ":189"

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)

            def fake_run(cmd, lp, env=None, cwd=None, timeout=None, append=False, header=""):
                lp.parent.mkdir(parents=True, exist_ok=True)
                lp.write_text("ok\n")
                out_dir = Path(env["ECEF_TEST_OUT_DIR"])
                out_dir.mkdir(parents=True, exist_ok=True)
                if env.get("ECEF_TEST_WM") == "exwm":
                    (out_dir / "soak.result").write_text("SKIP exwm-wm EXWM not installed\n")
                else:
                    for name in ("soak", "focus-fuzz", "ewm-real", "ewm-focus-fuzz"):
                        (out_dir / f"{name}.result").write_text("PASS ok\n")
                return 0, 0.1

            with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 mock.patch.object(rg, "display_active", return_value=True), \
                 mock.patch.dict(os.environ, {
                     "ECEF_TEST_EMACS_PGTK": sys.executable,
                     "ECEF_TEST_EMACS_PWAYL": sys.executable,
                 }, clear=False), \
                 contextlib.redirect_stdout(io.StringIO()):
                args = argparse.Namespace(profile="fast", emacs="emacs")
                res = rg.run_soak(args, root / "rel", root / "scratch", DM(), art_dir=root / "art")
            self.assertEqual(res["verdict"], "FAIL")
            self.assertEqual(res["soak_exwm"]["status"], "FAIL")
            self.assertTrue(any(s["check"] == "exwm-wm" and not s["allowlisted"] for s in res["skips"]))

    def test_wayland_session_tier_wired_for_release_and_full_only(self):
        for prof, want_wl in (("smoke", False), ("fast", False), ("release", True), ("full", True)):
            with self.subTest(prof=prof), tempfile.TemporaryDirectory() as d:
                seen = []

                def fake_run(cmd, lp, env=None, cwd=None, timeout=None, append=False, header=""):
                    lp.parent.mkdir(parents=True, exist_ok=True)
                    lp.write_text("ok\n")
                    seen.append(list(cmd))
                    return 0, 0.1

                root = Path(d)
                args = argparse.Namespace(profile=prof, emacs="emacs", displays=":189", phases="functional")
                with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                     mock.patch.object(rg, "_run_san_build_and_test", return_value=(0, 0.1)), \
                     contextlib.redirect_stdout(io.StringIO()):
                    res = rg.run_functional_safety(
                        args, root / "rel", root / "scratch", [":189"], rg.FlakeTracker(),
                        art_dir=root / "art",
                    )
                self.assertEqual(res["verdict"], "PASS")
                wl_cmds = [c for c in seen if any("wayland-xwayland-session.sh" in a for a in c)]
                item_names = [it["name"] for it in res["items"]]
                if want_wl:
                    self.assertIn("wayland-session", item_names)
                    self.assertEqual(len(wl_cmds), 1)
                    for suite in rg.WAYLAND_SESSION_SUITES:
                        self.assertIn(suite, wl_cmds[0])
                else:
                    self.assertNotIn("wayland-session", item_names)
                    self.assertEqual(wl_cmds, [])

    def test_wayland_xwayland_session_dry_run_and_display_guard(self):
        script = HERE / "wayland-xwayland-session.sh"
        self.assertTrue(script.is_file())
        self.assertTrue(os.access(script, os.X_OK))
        # WHY: Debian /bin/bash SIGSEGVs under LD_PRELOAD=libtsan.so from ctest.
        env = os.environ.copy()
        if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
            env.pop("LD_PRELOAD", None)
        r = subprocess.run(
            ["bash", str(script), "--dry-run", "--display", ":197"],
            capture_output=True, text=True, timeout=10, env=env,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("DISPLAY=:197", r.stdout)
        self.assertIn("SUITES=video-pixels hwdec-mse screen-share-source cuj5 ime", r.stdout)
        for bad_disp in (":0", ":20"):
            bad = subprocess.run(
                ["bash", str(script), "--dry-run", "--display", bad_disp],
                capture_output=True, text=True, timeout=10, env=env,
            )
            self.assertNotEqual(bad.returncode, 0)


class PerfLockUnificationTests(unittest.TestCase):
    """Verify a single canonical perf-lock path (/tmp/ecef-perf.lock) across scripts and docs."""

    def test_perf_run_exports_canonical_lock(self):
        script = HERE.parent / "scripts" / "perf-run.sh"
        self.assertTrue(script.is_file())
        env = os.environ.copy()
        if any(s in env.get("LD_PRELOAD", "") for s in ("libtsan", "libasan")):
            env.pop("LD_PRELOAD", None)
        with tempfile.TemporaryDirectory() as d:
            lock_path = str(Path(d) / "test-perf.lock")
            env["ECEF_PERF_LOCK"] = lock_path
            env["ECEF_PERF_MAX_LOAD"] = "9999"
            r = subprocess.run(
                ["sh", str(script), "sh", "-c", 'printf "%s|%s" "$ECEF_PERF_LOCK" "$ECEF_PERF_LOCK_HELD"'],
                capture_output=True, text=True, timeout=10, env=env,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(r.stdout, f"{lock_path}|1")
            self.assertIn(f"lock={lock_path}", r.stderr)
        text = script.read_text(encoding="utf-8")
        self.assertIn("/tmp/ecef-perf.lock", text)

    def test_no_conflicting_perf_lock_names_in_repo(self):
        import re
        pat = re.compile(r"/tmp/[A-Za-z0-9_.-]+-perf\.lock\b")
        mismatches = []
        for root_name in ("AGENTS.md", "Makefile", "scripts", "docs", "tests", "bench"):
            p = HERE.parent / root_name
            files = [p] if p.is_file() else [f for f in p.rglob("*") if f.is_file()]
            for f in files:
                if f.suffix in (".png", ".svg", ".info", ".pdf", ".gz", ".elc"):
                    continue
                try:
                    content = f.read_text(encoding="utf-8")
                except UnicodeDecodeError:
                    continue
                for m in pat.finditer(content):
                    if m.group(0) != "/tmp/ecef-perf.lock":
                        mismatches.append((str(f.relative_to(HERE.parent)), m.group(0)))
        self.assertEqual(mismatches, [], f"Non-canonical perf-lock names found: {mismatches}")


class ExclusiveDisplayAllocationTests(unittest.TestCase):
    """Verify ceftests and focus-sensitive suites receive an exclusive display."""

    def test_pick_exclusive_display_avoids_reserved_and_prefers_tail(self):
        with mock.patch("os.path.exists", return_value=False):
            d = rg._pick_exclusive_display([":190", ":191", ":192"])
            self.assertEqual(d, ":192")
            d2 = rg._pick_exclusive_display([":190", ":191", ":192"], reserved={":192"})
            self.assertEqual(d2, ":191")

    def test_pick_exclusive_display_probes_when_pool_busy(self):
        def fake_exists(p):
            return any(tag in p for tag in ("X190", "X191"))
        with mock.patch("os.path.exists", side_effect=fake_exists), \
             mock.patch.object(rg, "probe_free_displays", return_value=[":195", ":196"]):
            d = rg._pick_exclusive_display([":190", ":191"], reserved={":195"})
            self.assertEqual(d, ":196")

    def test_ceftests_uses_exclusive_display_and_clears_inherited_env(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            seen = []

            def fake_run(cmd, log_path, env=None, **_kw):
                seen.append((list(cmd), dict(env or {})))
                Path(log_path).parent.mkdir(parents=True, exist_ok=True)
                Path(log_path).write_text("ok\n", encoding="utf-8")
                return 0, 0.1

            args = argparse.Namespace(
                profile="release", phases="functional", emacs="emacs", displays="",
            )
            with mock.patch.dict(os.environ, {"ECEF_TEST_DISPLAY": ":196"}), \
                 mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 mock.patch.object(rg, "_run_san_build_and_test", return_value=(0, 0.1)), \
                 mock.patch.object(rg, "_pick_exclusive_display", return_value=":194"), \
                 contextlib.redirect_stdout(io.StringIO()):
                res = rg.run_functional_safety(
                    args, root / "rel", root / "scratch", [":190", ":191", ":194"],
                    rg.FlakeTracker(), art_dir=root / "art",
                )
            self.assertEqual(res["verdict"], "PASS")
            cef_calls = [(c, e) for c, e in seen if any("run-ceftests.sh" in a for a in c)]
            self.assertEqual(len(cef_calls), 1)
            cmd, env = cef_calls[0]
            self.assertIn("--display", cmd)
            self.assertEqual(cmd[cmd.index("--display") + 1], ":194")
            self.assertNotIn("ECEF_TEST_DISPLAY", env)
            cef_item = next(it for it in res["items"] if it["name"] == "ceftests")
            self.assertEqual(cef_item.get("display"), ":194")


class SuiteDedupAndSchedulingTests(unittest.TestCase):
    """Verify test deduplication and resource-locked parallel scheduling in run-suite.py."""

    def _load_run_suite(self):
        spec = importlib.util.spec_from_file_location("ecef_run_suite_test_mod", str(HERE / "run-suite.py"))
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_no_exact_duplicates_in_tier1_or_tier2(self):
        rs = self._load_run_suite()
        for redundant in ("gpu-x-test", "release-gate-test", "vaapi-modifier"):
            self.assertNotIn(redundant, rs.TIER1)
        for redundant in ("goldens@xfwm4", "hwdec-mse@xfwm4"):
            self.assertNotIn(redundant, rs.TIER2)
        self.assertIn("goldens", rs.TIER2)
        self.assertIn("hwdec-mse", rs.TIER1)
        self.assertIn("hwdec-mse@exwm", rs.TIER2)
        self.assertIn("ime", rg.JOURNEYS_COVERED_SUITES)

    def test_only_quiet_perf_is_exclusive_and_resource_locks_classified(self):
        rs = self._load_run_suite()
        self.assertEqual(rs.SERIAL_SUITES, {"perf", "perf@exwm"})
        self.assertTrue(rs.is_headless_suite("ewm-real"))
        self.assertTrue(rs.is_headless_suite("cuj@ewm-pgtk"))
        self.assertFalse(rs.is_headless_suite("lifecycle@exwm"))
        self.assertTrue(rs.uses_video10("camera"))
        self.assertTrue(rs.uses_video10("cuj@exwm"))
        self.assertTrue(rs.uses_video10("ewm-media-pwayl"))
        self.assertFalse(rs.uses_video10("lifecycle"))

    def test_skip_covered_by_deduplicates_split_functional_runs(self):
        all_ext = ["stress", "qa", "ime", "ewm-soak", "focus-fuzz@exwm", "host-tests"]
        sel_full, excl_full = rg.select_extended_suites(all_ext, {"functional", "journeys", "soak"})
        self.assertEqual(sel_full, ["stress", "host-tests"])
        self.assertEqual(set(excl_full), {"qa", "ime", "ewm-soak", "focus-fuzz@exwm"})
        sel_alone, excl_alone = rg.select_extended_suites(all_ext, {"functional"})
        self.assertEqual(sel_alone, all_ext)
        self.assertEqual(excl_alone, [])


class WallTimeAndImpactGateTests(unittest.TestCase):
    """Verify per-phase wall-time budget tracking and fast-gate impact selection."""

    def test_summarize_wall_times_budgets(self):
        phases = {"functional": {"duration_s": 600.0}, "soak": {"duration_s": 900.0}}
        wt_fast = rg.summarize_wall_times(phases, 1500.0, "fast")
        self.assertEqual(wt_fast["budget_s"], 2700)
        self.assertTrue(wt_fast["within_budget"])
        self.assertEqual(wt_fast["phases"], {"functional": 600.0, "soak": 900.0})

        wt_over = rg.summarize_wall_times(phases, 7500.0, "release")
        self.assertEqual(wt_over["budget_s"], 7200)
        self.assertFalse(wt_over["within_budget"])

    def test_fast_gate_docs_only_impact_skips_runtime_suites(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            seen = []

            def fake_run(cmd, log_path, env=None, **_kw):
                seen.append(list(cmd))
                Path(log_path).parent.mkdir(parents=True, exist_ok=True)
                Path(log_path).write_text("ok\n", encoding="utf-8")
                return 0, 0.1

            args = argparse.Namespace(
                profile="fast", phases="functional", emacs="emacs", displays="",
                changed_base="HEAD~1",
            )
            docs_plan = {
                "changed_files": ["docs/agents/maintenance.md"],
                "docs_only": True,
                "full_fallback": False,
                "hermetic_suites": [],
                "extended_suites": [],
                "san_suites": [],
                "steps": {"lint": True},
            }
            with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 mock.patch.object(rg, "_load_impact_plan", return_value=docs_plan), \
                 contextlib.redirect_stdout(io.StringIO()):
                res = rg.run_functional_safety(
                    args, root / "rel", root / "scratch", [":190"], rg.FlakeTracker(),
                    art_dir=root / "art",
                )
            self.assertEqual(res["verdict"], "PASS")
            self.assertEqual([it["name"] for it in res["items"]], ["lint"])
            self.assertEqual(len(seen), 1)

    def test_fast_gate_impact_wires_steps_and_extended_suites(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            seen = []

            def fake_run(cmd, log_path, env=None, **_kw):
                seen.append(list(cmd))
                Path(log_path).parent.mkdir(parents=True, exist_ok=True)
                Path(log_path).write_text("ok\n", encoding="utf-8")
                return 0, 0.1

            args = argparse.Namespace(
                profile="fast", phases="functional", emacs="emacs", displays="",
                changed_base="HEAD~1",
            )
            vaapi_plan = {
                "changed_files": ["host/vaapi_runtime_state.cpp"],
                "docs_only": False,
                "full_fallback": False,
                "hermetic_suites": ["lifecycle", "video-pixels"],
                "extended_suites": ["video-pixels-matrix"],
                "san_suites": [],
                "steps": {
                    "lint": True, "ctest": True, "fuzz": False, "ceftests": False,
                    "dist_smoke": False, "ihd_contract": True, "vaapi_modifier": True,
                    "wm_matrix": False, "wayland_session": True,
                },
            }
            with mock.patch.object(rg, "run_cmd_logged", side_effect=fake_run), \
                 mock.patch.object(rg, "_load_impact_plan", return_value=vaapi_plan), \
                 contextlib.redirect_stdout(io.StringIO()):
                res = rg.run_functional_safety(
                    args, root / "rel", root / "scratch", [":190"], rg.FlakeTracker(),
                    art_dir=root / "art",
                )
            self.assertEqual(res["verdict"], "PASS")
            names = [it["name"] for it in res["items"]]
            self.assertIn("ihd-contract", names)
            self.assertIn("vaapi-modifier", names)
            self.assertIn("wayland-session", names)
            self.assertNotIn("ceftests", names)
            self.assertNotIn("dist-smoke", names)
            self.assertNotIn("wm-matrix", names)
            ext_cmds = [c for c in seen if any("extended-flake.jsonl" in a for a in c)]
            self.assertEqual(len(ext_cmds), 1)
            self.assertIn("video-pixels-matrix", ext_cmds[0])
            self.assertNotIn("--tier", ext_cmds[0])


class ContribScripts(unittest.TestCase):
    """Validate contrib/ session launcher syntax, permissions, and desktop entry."""

    def test_ewm_ecef_session_syntax_and_shellcheck(self):
        script = rg.PROJ_DIR / "contrib" / "ewm-ecef-session"
        self.assertTrue(script.is_file(), f"missing {script}")
        self.assertTrue(os.access(script, os.X_OK), f"{script} must be executable")
        # Strip LD_PRELOAD so sanitizer preloads (e.g. libtsan.so) do not crash /bin/sh.
        clean_env = {k: v for k, v in os.environ.items() if k != "LD_PRELOAD"}
        syn = subprocess.run(["sh", "-n", str(script)], env=clean_env, capture_output=True, text=True)
        self.assertEqual(syn.returncode, 0, syn.stderr)
        if shutil.which("shellcheck"):
            sc = subprocess.run(["shellcheck", str(script)], env=clean_env, capture_output=True, text=True)
            self.assertEqual(sc.returncode, 0, sc.stdout + sc.stderr)

    def test_ewm_ecef_desktop_entry(self):
        desktop = rg.PROJ_DIR / "contrib" / "ewm-ecef.desktop"
        self.assertTrue(desktop.is_file(), f"missing {desktop}")
        txt = desktop.read_text(encoding="utf-8")
        for key in ("[Desktop Entry]", "Name=", "Exec=", "Type=Application"):
            self.assertIn(key, txt)

    def test_format_failure_summary_lines(self):
        phases = {
            "functional": {
                "items": [
                    {"name": "lint", "status": "PASS", "rc": 0},
                    {
                        "name": "extended-suites", "status": "FAIL", "rc": 1,
                        "suites": [{"suite": "foo@exwm", "status": "FAIL", "fails": 2}],
                    },
                ],
            },
            "soak": {
                "soak": {"status": "PASS", "rc": 0},
                "soak_exwm": {"status": "FAIL", "rc": 1, "fail_lines": ["FAIL soak-total-pss"]},
            },
        }
        lines = rg.format_failure_summary_lines(phases)
        joined = "\n".join(lines)
        self.assertIn("functional/extended-suites", joined)
        self.assertIn("foo@exwm", joined)
        self.assertIn("soak/soak_exwm", joined)
        self.assertEqual(rg.format_failure_summary_lines({"functional": {"items": [{"name": "lint", "status": "PASS"}]}}), [])


class SuiteScheduleOrderTests(unittest.TestCase):
    """Verify suite scheduling group ordering across test runners."""

    def test_suite_schedule_group_classifier(self):
        from suite_order import suite_schedule_group
        for s in ("ewm-real-pwayl", "ewm-media-download-pwayl", "hidden-resources-ewm-pwayl", "cuj@ewm-pwayl"):
            self.assertEqual(suite_schedule_group(s), 1, s)
        for s in ("lifecycle", "embed", "stress", "fullscreen-xfwm4", "hidden-resources@xfwm4", "cuj"):
            self.assertEqual(suite_schedule_group(s), 2, s)
        for s in ("exwm-full", "keys@exwm", "fullscreen-exwm", "cuj@exwm", "ewm-real", "hidden-resources-ewm", "cuj@ewm-pgtk"):
            self.assertEqual(suite_schedule_group(s), 3, s)

    def test_select_extended_suites_schedule_order(self):
        from suite_order import suite_schedule_group
        all_ext = rg._load_extended_suites()
        selected, _ = rg.select_extended_suites(all_ext, {"functional"})
        groups = [suite_schedule_group(s) for s in selected]
        self.assertEqual(groups, sorted(groups), "select_extended_suites must preserve scheduling order")
        self.assertIn("ewm-real-pwayl", selected)
        self.assertIn("stress", selected)
        self.assertIn("exwm-full", selected)
        self.assertIn("ewm-real", selected)
        self.assertLess(selected.index("ewm-real-pwayl"), selected.index("stress"))
        self.assertLess(selected.index("stress"), selected.index("exwm-full"))
        self.assertLess(selected.index("stress"), selected.index("ewm-real"))

    def test_run_suite_schedule_order(self):
        spec = importlib.util.spec_from_file_location("ecef_run_suite_order", str(rg.SCRIPT_DIR / "run-suite.py"))
        assert spec and spec.loader
        rs = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rs)
        sample = ["exwm-full", "ewm-real", "stress", "ewm-real-pwayl", "ewm-media-pwayl", "keys@exwm", "video-pixels-matrix"]
        scheduled = rs.schedule_suites(sample)
        groups = [rs.suite_schedule_group(s) for s in scheduled]
        self.assertEqual(groups, sorted(groups), f"schedule_suites out of scheduling order: {scheduled}")
        self.assertLess(scheduled.index("ewm-media-pwayl"), scheduled.index("stress"))
        self.assertLess(scheduled.index("stress"), scheduled.index("exwm-full"))
        self.assertLess(scheduled.index("stress"), scheduled.index("ewm-real"))


class AbFsSymmetryTest(unittest.TestCase):
    def test_symmetric_passes_all_profiles(self):
        with mock.patch.object(rg, "get_path_fstype", return_value="tmpfs"):
            for prof in ("release", "nightly", "fast", "smoke"):
                fs_sym, fail = rg.evaluate_ab_fs_symmetry(Path("/tmp/a"), Path("/tmp/b"), prof)
                self.assertTrue(fs_sym["symmetric"])
                self.assertEqual(fs_sym["cur_fstype"], "tmpfs")
                self.assertEqual(fs_sym["prev_fstype"], "tmpfs")
                self.assertIsNone(fail)

    def test_asymmetric_fails_non_smoke_with_no_env_bypass(self):
        def fake_fs(p: Path) -> str:
            return "ext4" if "cur" in str(p) else "tmpfs"

        with mock.patch.object(rg, "get_path_fstype", side_effect=fake_fs):
            for prof in ("release", "nightly", "fast"):
                fs_sym, fail = rg.evaluate_ab_fs_symmetry(Path("/cur"), Path("/prev"), prof)
                self.assertFalse(fs_sym["symmetric"])
                self.assertEqual(fs_sym["cur_fstype"], "ext4")
                self.assertEqual(fs_sym["prev_fstype"], "tmpfs")
                self.assertIsNotNone(fail)
                self.assertEqual(fail["name"], "ab-fs-symmetry")
                self.assertEqual(fail["status"], "FAIL")

            # smoke records fs_symmetry without failing the phase
            fs_sym, fail = rg.evaluate_ab_fs_symmetry(Path("/cur"), Path("/prev"), "smoke")
            self.assertFalse(fs_sym["symmetric"])
            self.assertIsNone(fail)

    def test_run_performance_fails_on_asymmetric_fs(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            rel = root / "releases" / "v1.3.0"
            prev_rel = root / "releases" / "v1.2.0"
            prev_rel.mkdir(parents=True)
            (prev_rel / "ecef-1.2.0.tar.gz").write_bytes(b"fake")
            prev_built = root / "prev-built"
            (prev_built / "bench").mkdir(parents=True)

            def fake_fs(p: Path) -> str:
                return "tmpfs" if str(p).startswith(str(prev_built)) else "ext4"

            args = argparse.Namespace(profile="release", emacs="emacs", no_perf_lock=True)
            with mock.patch.object(rg, "build_prev_release", return_value=(prev_built, {
                "tarball": "tb", "status": "PASS", "duration_s": 0.1, "log": None, "error": None,
            })), \
                 mock.patch.object(rg, "get_path_fstype", side_effect=fake_fs), \
                 contextlib.redirect_stdout(io.StringIO()):
                perf = rg.run_performance(
                    args, rel, root / "scratch", [":189"], None,
                    art_dir=rel, prev_rel_dir=prev_rel, dm=None,
                )
            self.assertEqual(perf["verdict"], "FAIL")
            self.assertEqual(perf["regressions"], ["ab-fs-symmetry"])
            self.assertFalse(perf["fs_symmetry"]["symmetric"])
            self.assertEqual(perf["fs_symmetry"]["cur_fstype"], "ext4")
            self.assertEqual(perf["fs_symmetry"]["prev_fstype"], "tmpfs")

    def test_pick_prev_build_root_matches_cur_fs(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            cur = root / "repo"
            cur.mkdir()
            scratch = root / "tmp-scratch"
            scratch.mkdir()

            def fake_fs(p: Path) -> str:
                return "tmpfs" if "tmp-scratch" in str(p) else "ext4"

            with mock.patch.object(rg, "get_path_fstype", side_effect=fake_fs):
                picked = rg.pick_prev_build_root(cur, scratch)
            self.assertNotEqual(picked, scratch)
            self.assertEqual(fake_fs(picked), "ext4")


class PruneArtifactsTest(unittest.TestCase):
    def test_preserves_prev_baseline_and_git_tagged_dirs_and_logs(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            repo = root / "repo"
            repo.mkdir()
            # Hermetic git env: ignore user global/system configs and hooks
            # (e.g. git-secrets) and strip sanitizer preloads under TSan ctest.
            git_env = _san_clean_env({
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_SYSTEM": "/dev/null",
            })
            git_base = ["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null"]
            subprocess.run(["git", "-C", str(repo), "init", "-q", "--template="], env=git_env, check=True)
            subprocess.run([*git_base, "config", "user.name", "Test"], env=git_env, check=True)
            subprocess.run([*git_base, "config", "user.email", "test@example.com"], env=git_env, check=True)
            (repo / "README").write_text("x\n", encoding="utf-8")
            subprocess.run([*git_base, "add", "README"], env=git_env, check=True)
            subprocess.run([*git_base, "commit", "-q", "-m", "init"], env=git_env, check=True)
            subprocess.run([*git_base, "tag", "v1.1.0"], env=git_env, check=True)
            subprocess.run([*git_base, "tag", "v1.2.0"], env=git_env, check=True)

            rel = root / "releases"
            rel.mkdir()
            for name in (
                "v1.3.0-rc1",
                "custom-prev-baseline",
                "v1.2.0",
                "v1.2.0-c961fd6-soak",
                "v1.1.0-rc2",
                "smoke-20261220",
                "dev-abcdef1",
            ):
                (rel / name).mkdir()

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                pruned = rg.prune_artifacts(
                    rel,
                    keep_names={"v1.3.0-rc1", "custom-prev-baseline"},
                    git_dir=repo,
                )

            self.assertEqual(sorted(pruned), ["dev-abcdef1", "smoke-20261220"])
            remaining = sorted(p.name for p in rel.iterdir())
            self.assertEqual(
                remaining,
                [
                    "custom-prev-baseline",
                    "v1.1.0-rc2",
                    "v1.2.0",
                    "v1.2.0-c961fd6-soak",
                    "v1.3.0-rc1",
                ],
            )
            out = buf.getvalue()
            self.assertIn("Kept 5 artifact dir(s)", out)
            self.assertIn("v1.2.0-c961fd6-soak (tag:v1.2.0)", out)
            self.assertIn("custom-prev-baseline (explicit)", out)
            self.assertIn("Pruned 2 artifact dir(s)", out)
            self.assertIn("smoke-20261220", out)


def _san_clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """Return os.environ stripped of sanitizer preloads/options for child shells and git."""
    env = {
        k: v for k, v in os.environ.items()
        if k not in ("LD_PRELOAD", "ASAN_OPTIONS", "TSAN_OPTIONS", "UBSAN_OPTIONS")
    }
    if extra:
        env.update(extra)
    return env


class SunPathGuardTest(unittest.TestCase):
    def test_run_test_allows_real_gate_long_out_dirs(self):
        long_gate_out = "/tmp/ecef-release-gate-1234567/functional-extended/video-pixels-matrix/mode-vaapi"
        # WHY: Debian /bin/bash SIGSEGVs under LD_PRELOAD=libtsan.so from SAN=thread ctest.
        env = _san_clean_env({
            "ECEF_TEST_OUT_DIR": long_gate_out,
            "ECEF_TEST_DISPLAY": ":0",  # rejected by display check after OUT parsing (no GPU)
        })
        res = subprocess.run(
            ["bash", str(HERE / "run-test.sh"), "nonexistent-suite"],
            env=env, capture_output=True, text=True, check=False,
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("refusing display :0", res.stderr)
        self.assertNotIn("too long", res.stderr)
        self.assertNotIn("sun_path", res.stderr)

    def test_ewm_scripts_reject_actual_overlong_emacs_socket(self):
        with tempfile.TemporaryDirectory() as d:
            too_long_out = os.path.join(d, "x" * 90)
            # WHY: Debian /bin/bash SIGSEGVs under LD_PRELOAD=libtsan.so from SAN=thread ctest.
            env = _san_clean_env({
                "ECEF_TEST_OUT_DIR": too_long_out,
                "ECEF_EWM_IME_IN_BUS": "1",
            })
            for script in ("ewm-real.sh", "ewm-ime.sh"):
                with self.subTest(script=script):
                    res = subprocess.run(
                        ["bash", str(HERE / script)],
                        env=env, capture_output=True, text=True, check=False,
                    )
                    self.assertEqual(res.returncode, 2, f"{script} stderr={res.stderr!r}")
                    self.assertIn("AF_UNIX sun_path", res.stderr)


class FailedSuiteLogPreservationTest(unittest.TestCase):
    def test_preserve_failed_suite_logs_copies_only_failed_and_skips_caches(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            scratch = root / "scratch" / "functional-extended"
            art_dir = root / "art"
            dst_dir = art_dir / "artifacts" / "failed-suites" / "functional-extended"

            # Passing suite: should NOT be copied.
            ok_dir = scratch / "embed"
            ok_dir.mkdir(parents=True)
            (ok_dir / "embed.log").write_text("ok\n")

            # Failing suite: logs, results, host.log, diff PNG copied; shader cache & symlink skipped.
            fail_dir = scratch / "goldens@xfwm4"
            (fail_dir / "xdg" / "state" / "ecef").mkdir(parents=True)
            (fail_dir / "xdg" / "cache" / "mesa_shader_cache").mkdir(parents=True)
            (fail_dir / "scale-1").mkdir(parents=True)
            (fail_dir / "goldens@xfwm4.log").write_text("FAIL ssim=0.91\n")
            (fail_dir / "goldens.result").write_text("FAIL goldens-hints\n")
            (fail_dir / "xdg" / "state" / "ecef" / "host.log").write_text("host log\n")
            (fail_dir / "scale-1" / "hints-diff.png").write_bytes(b"\x89PNG\r\n")
            (fail_dir / "xdg" / "cache" / "mesa_shader_cache" / "blob").write_bytes(b"cache")
            (fail_dir / "dangling").symlink_to("/nonexistent/path")

            recs = [
                {"suite": "embed", "status": "PASS", "fails": 0},
                {"suite": "goldens@xfwm4", "status": "FAIL", "fails": 1},
            ]
            preserved = rg.preserve_failed_suite_logs(scratch, recs, dst_dir, art_dir)
            self.assertEqual(preserved, ["artifacts/failed-suites/functional-extended/goldens@xfwm4"])

            # Delete scratch dir and verify failed suite evidence survives in art_dir.
            shutil.rmtree(scratch)
            kept = art_dir / preserved[0]
            self.assertFalse((dst_dir / "embed").exists())
            self.assertTrue((kept / "goldens@xfwm4.log").is_file())
            self.assertTrue((kept / "goldens.result").is_file())
            self.assertTrue((kept / "xdg" / "state" / "ecef" / "host.log").is_file())
            self.assertTrue((kept / "scale-1" / "hints-diff.png").is_file())
            self.assertFalse((kept / "xdg" / "cache" / "mesa_shader_cache").exists())
            self.assertFalse((kept / "dangling").exists())


class NativeTarballDiscovery(unittest.TestCase):
    """The gate uses the native bundle beside --dist-tarball only if it matches ecef-version."""

    def _bundle(self, d: Path, label: str, bundle_ver: str) -> str:
        import io
        import tarfile
        full = d / f"ecef-{label}-linux-x86_64.tar.gz"
        full.write_bytes(b"")
        data = f"bundle_name: ecef-native\nbundle_version: v{bundle_ver}+x\n".encode()
        with tarfile.open(d / f"ecef-native-{label}-linux-x86_64.tar.gz", "w:gz") as tf:
            info = tarfile.TarInfo("build/BUILD-MANIFEST")
            info.size = len(data)
            tf.addfile(info, io.BytesIO(data))
        return str(full)

    def test_match_mismatch_missing(self) -> None:
        ver = rg.collect_tree_metadata(rg.PROJ_DIR)["version"]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            full = self._bundle(d, f"v{ver}", ver)
            path, note = rg.native_tarball_for(full)
            self.assertTrue(path.endswith(f"ecef-native-v{ver}-linux-x86_64.tar.gz"))
            self.assertEqual(note, "")
            rc_full = self._bundle(d, f"v{ver}-rc-abc", f"{ver}-rc-abc")
            path, note = rg.native_tarball_for(rc_full)
            self.assertEqual(path, "")
            self.assertIn("!= ecef-version", note)
            lone = d / "ecef-v0.0.1-linux-x86_64.tar.gz"
            lone.write_bytes(b"")
            path, note = rg.native_tarball_for(str(lone))
            self.assertEqual(path, "")
            self.assertTrue(note.startswith("no native"))
        self.assertEqual(rg.native_tarball_for(""), ("", ""))


class ErtSkipsInCtestLogs(unittest.TestCase):
    """ERT skips in sanitizer CTest logs are surfaced and checked against SKIP_ALLOWLIST."""

    def test_collect_and_allowlist(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "san.log"
            log.write_text(
                "   passed  15/18  ecef-native-test-unpinned-version-never-downloads (0.06 sec)\n"
                "  skipped  16/18  ecef-native-test-url-retrieve-fallback (0.00 sec)\n"
                "  skipped   2/3  some-other-test (0.00 sec)\n")
            skips = rg._collect_ert_skips_from_log(log, "functional", "ctest-tsan")
            self.assertEqual([s["check"] for s in skips],
                             ["ecef-native-test-url-retrieve-fallback", "some-other-test"])
            self.assertIsNotNone(rg.lookup_skip_allowlist(skips[0]["check"], "ctest-tsan"))
            self.assertIsNone(rg.lookup_skip_allowlist(skips[1]["check"], "ctest-tsan"))
        self.assertEqual(rg._collect_ert_skips_from_log(Path("/nonexistent"), "f", "s"), [])


if __name__ == "__main__":
    sys.exit(unittest.main())
