#!/usr/bin/env python3
"""Pixel golden SSIM comparator and multi-scale runner for ecef.

Usage:
  # Compare an actual screenshot against a golden PNG (or update it):
  python3 tests/goldens.py compare --golden tests/goldens/hidpi-1x.png \
      --actual /tmp/out/hidpi-1x-actual.png --diff /tmp/out/hidpi-1x-diff.png

  # Run the full golden suite (scales 1x, 1.5x, 2x; CJK/RTL; hints; splits; popups;
  # plus injected rendering regression check):
  python3 tests/goldens.py --run
  python3 tests/goldens.py --run --update-goldens
"""

import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
from PIL import Image

DEFAULT_THRESHOLD = 0.98
GAUSS_SIZE = 11
GAUSS_SIGMA = 1.5


def _gaussian_kernel_1d(size: int = GAUSS_SIZE, sigma: float = GAUSS_SIGMA) -> np.ndarray:
    half = size // 2
    x = np.arange(-half, half + 1, dtype=np.float64)
    k = np.exp(-(x * x) / (2.0 * sigma * sigma))
    return k / k.sum()


def _blur2d(img: np.ndarray, kernel: np.ndarray) -> np.ndarray:
    """Separable 2D Gaussian blur on a 2D float64 array using reflect padding."""
    r = len(kernel) // 2
    padded = np.pad(img, ((0, 0), (r, r)), mode="reflect")
    h, w = img.shape
    tmp = np.zeros((h, w), dtype=np.float64)
    for i, weight in enumerate(kernel):
        tmp += weight * padded[:, i:i + w]
    padded = np.pad(tmp, ((r, r), (0, 0)), mode="reflect")
    out = np.zeros((h, w), dtype=np.float64)
    for i, weight in enumerate(kernel):
        out += weight * padded[i:i + h, :]
    return out


def compute_ssim(arr_a: np.ndarray, arr_b: np.ndarray) -> float:
    """Compute Wang et al. (2004) mean SSIM across RGB channels in [0, 1]."""
    if arr_a.shape != arr_b.shape:
        return 0.0
    if arr_a.shape[0] < GAUSS_SIZE or arr_a.shape[1] < GAUSS_SIZE:
        return 1.0 if np.array_equal(arr_a, arr_b) else 0.0

    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    kernel = _gaussian_kernel_1d()

    scores = []
    for ch in range(3):
        x = arr_a[:, :, ch].astype(np.float64)
        y = arr_b[:, :, ch].astype(np.float64)
        mu_x = _blur2d(x, kernel)
        mu_y = _blur2d(y, kernel)
        mu_x2 = mu_x * mu_x
        mu_y2 = mu_y * mu_y
        mu_xy = mu_x * mu_y

        sigma_x2 = np.maximum(_blur2d(x * x, kernel) - mu_x2, 0.0)
        sigma_y2 = np.maximum(_blur2d(y * y, kernel) - mu_y2, 0.0)
        sigma_xy = _blur2d(x * y, kernel) - mu_xy

        num = (2.0 * mu_xy + c1) * (2.0 * sigma_xy + c2)
        den = (mu_x2 + mu_y2 + c1) * (sigma_x2 + sigma_y2 + c2)
        scores.append(float(np.mean(num / den)))
    return sum(scores) / len(scores)


def save_diff_image(arr_golden: np.ndarray, arr_actual: np.ndarray, diff_path: Path) -> None:
    """Save a visual diff PNG highlighting pixel differences in bright red/magenta."""
    diff_path.parent.mkdir(parents=True, exist_ok=True)
    if arr_golden.shape != arr_actual.shape:
        h = max(arr_golden.shape[0], arr_actual.shape[0])
        w = arr_golden.shape[1] + arr_actual.shape[1] + 4
        canvas = np.full((h, w, 3), 255, dtype=np.uint8)
        canvas[:, arr_golden.shape[1]:arr_golden.shape[1] + 4] = (255, 0, 255)
        canvas[:arr_golden.shape[0], :arr_golden.shape[1]] = arr_golden
        canvas[:arr_actual.shape[0], arr_golden.shape[1] + 4:] = arr_actual
        Image.fromarray(canvas, mode="RGB").save(diff_path)
        return

    abs_diff = np.abs(arr_actual.astype(np.int16) - arr_golden.astype(np.int16))
    max_diff = abs_diff.max(axis=2)
    gray = (0.299 * arr_actual[:, :, 0] + 0.587 * arr_actual[:, :, 1] + 0.114 * arr_actual[:, :, 2]) * 0.35
    out = np.stack([gray, gray, gray], axis=2).astype(np.uint8)
    changed = max_diff > 2
    if np.any(changed):
        amp = np.clip(max_diff[changed].astype(np.int32) * 4 + 96, 0, 255).astype(np.uint8)
        out[changed, 0] = amp
        out[changed, 1] = 0
        out[changed, 2] = np.minimum(amp // 2, 160).astype(np.uint8)
    Image.fromarray(out, mode="RGB").save(diff_path)


def cmd_compare(args: argparse.Namespace) -> int:
    golden = Path(args.golden)
    actual = Path(args.actual)
    diff = Path(args.diff) if args.diff else actual.with_name(actual.stem + "-diff.png")
    threshold = args.threshold

    if not actual.exists():
        print(f"FAIL missing-actual path={actual}")
        return 1

    update = args.update or (os.environ.get("ECEF_UPDATE_GOLDENS") in ("1", "true", "yes"))
    if args.no_update:
        update = False

    if update:
        golden.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(actual, golden)
        with Image.open(golden) as im:
            w, h = im.size
        print(f"UPDATED golden={golden} size={w}x{h}")
        return 0

    if not golden.exists():
        print(f"FAIL missing-golden path={golden} (run with --update-goldens or ECEF_UPDATE_GOLDENS=1)")
        return 1

    with Image.open(golden) as im_g, Image.open(actual) as im_a:
        arr_g = np.asarray(im_g.convert("RGB"))
        arr_a = np.asarray(im_a.convert("RGB"))

    if arr_g.shape != arr_a.shape:
        save_diff_image(arr_g, arr_a, diff)
        print(
            f"FAIL ssim=0.000000 threshold={threshold:.4f} size-mismatch "
            f"golden={arr_g.shape[1]}x{arr_g.shape[0]} actual={arr_a.shape[1]}x{arr_a.shape[0]} "
            f"actual_path={actual} diff_path={diff}"
        )
        return 1

    ssim = compute_ssim(arr_g, arr_a)
    if ssim >= threshold:
        print(f"PASS ssim={ssim:.6f} threshold={threshold:.4f} size={arr_a.shape[1]}x{arr_a.shape[0]}")
        return 0

    save_diff_image(arr_g, arr_a, diff)
    print(
        f"FAIL ssim={ssim:.6f} threshold={threshold:.4f} size={arr_a.shape[1]}x{arr_a.shape[0]} "
        f"actual_path={actual} diff_path={diff}"
    )
    return 1


def cmd_run(args: argparse.Namespace) -> int:
    test_dir = Path(__file__).resolve().parent
    out_dir = Path(args.out_dir or os.environ.get("ECEF_TEST_OUT_DIR") or "/tmp/ecef-test")
    out_dir.mkdir(parents=True, exist_ok=True)
    merged_result = out_dir / "goldens.result"

    base_env = os.environ.copy()
    if args.display:
        base_env["ECEF_TEST_DISPLAY"] = args.display
    if args.emacs:
        base_env["ECEF_TEST_EMACS"] = args.emacs
    if args.update_goldens:
        base_env["ECEF_UPDATE_GOLDENS"] = "1"
    if args.threshold is not None:
        base_env["ECEF_GOLDEN_THRESHOLD"] = str(args.threshold)

    phases = [
        ("1", "all"),
        ("1.5", "hidpi"),
        ("2", "hidpi"),
    ]

    all_lines: list[str] = []
    worst_rc = 0
    for scale, scenarios in phases:
        phase_out = out_dir / f"scale-{scale}"
        phase_out.mkdir(parents=True, exist_ok=True)
        env = base_env.copy()
        env["ECEF_SCALE"] = scale
        env["ECEF_GOLDEN_SCENARIOS"] = scenarios
        env["ECEF_TEST_OUT_DIR"] = str(phase_out)
        proc = subprocess.run([str(test_dir / "run-test.sh"), "goldens"], env=env)
        if proc.returncode != 0:
            worst_rc = proc.returncode
        res_file = phase_out / "goldens.result"
        if res_file.exists():
            all_lines.extend(res_file.read_text(errors="replace").splitlines())
        else:
            all_lines.append(f"FAIL goldens-scale-{scale}-no-result rc={proc.returncode}")
            worst_rc = 1

    merged_result.write_text("\n".join(all_lines) + ("\n" if all_lines else ""), encoding="utf-8")
    passes = sum(1 for l in all_lines if l.startswith("PASS "))
    fails = [l for l in all_lines if l.startswith("FAIL ")]
    print(f"==== goldens (all scales): {passes} PASS, {len(fails)} FAIL ====")
    return 0 if (worst_rc == 0 and passes > 0 and not fails) else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="ecef pixel golden SSIM comparator and runner")
    ap.add_argument("--run", action="store_true", help="Run the full multi-scale golden test suite")
    ap.add_argument("--update-goldens", action="store_true", help="Regenerate reference PNGs in tests/goldens/")
    ap.add_argument("--display", default="", help="X display for --run")
    ap.add_argument("--out-dir", default="", help="Output directory for --run")
    ap.add_argument("--emacs", default="", help="Emacs binary path for --run")
    ap.add_argument(
        "--threshold",
        type=float,
        default=float(os.environ.get("ECEF_GOLDEN_THRESHOLD", str(DEFAULT_THRESHOLD))),
        help=f"Minimum SSIM threshold (default: {DEFAULT_THRESHOLD})",
    )

    sub = ap.add_subparsers(dest="cmd")
    cp = sub.add_parser("compare", help="Compare actual PNG against golden PNG")
    cp.add_argument("--golden", required=True, help="Path to reference golden PNG")
    cp.add_argument("--actual", required=True, help="Path to captured actual PNG")
    cp.add_argument("--diff", default="", help="Path to write diff PNG on failure")
    cp.add_argument("--threshold", type=float, default=float(os.environ.get("ECEF_GOLDEN_THRESHOLD", str(DEFAULT_THRESHOLD))))
    cp.add_argument("--update", action="store_true", help="Overwrite golden with actual")
    cp.add_argument("--no-update", action="store_true", help="Never overwrite golden (even if ECEF_UPDATE_GOLDENS=1)")

    args = ap.parse_args()
    if args.cmd == "compare":
        return cmd_compare(args)
    if args.run or args.update_goldens:
        return cmd_run(args)
    ap.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
