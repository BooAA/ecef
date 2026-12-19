#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fast, deterministic video frame stripe/tiling-corruption detector for ecef.

Detects Intel Tile4-imported-as-linear, Y-tile/X-tile swizzle artifacts, and
pitch/stride-mismatch diagonal striping in captured video frames (PNG, PPM,
PIL Image, or raw RGB24 buffer).

Metrics computed:
  - adj_row_corr:       Pearson correlation between adjacent rows gray[:-1] and gray[1:]
  - horiz_period_ratio: Max periodic column-diff boundary ratio across tile periods (4,8,16,32)
  - vert_period_ratio:  Max periodic row-diff boundary ratio across tile periods (4,8,16,32)
  - horiz_fft_peak:     High-frequency periodic stripe peak-to-median ratio in column diff (<=40px)
  - vert_fft_peak:      High-frequency periodic stripe peak-to-median ratio in row diff (<=40px)
  - diag_stride_gain:   Max shifted-row correlation minus adj_row_corr (catches pitch mismatch)
  - ref_corr_drop:      (When --reference given) ref_adj_row_corr - cap_adj_row_corr

Usage:
  python3 tests/vaapi/stripe_detector.py --self-test
  python3 tests/vaapi/stripe_detector.py --image FRAME.png [--reference REF.png] [--rect X,Y,W,H] [--json]
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any

import numpy as np

try:
    from PIL import Image
except ImportError:  # pragma: no cover - PIL optional when reading raw PPM/RGB
    Image = None  # type: ignore[assignment]

TILE_PERIODS: tuple[int, ...] = (4, 8, 16, 32)


def _read_ppm(path: Path) -> np.ndarray:
    """Parse binary PPM (P6) without external dependencies."""
    data = path.read_bytes()
    if not data.startswith(b"P6"):
        raise ValueError(f"unsupported PPM header in {path}")
    tokens: list[bytes] = []
    idx = 2
    n = len(data)
    while len(tokens) < 3 and idx < n:
        ch = data[idx:idx + 1]
        if ch in b" \t\r\n":
            idx += 1
        elif ch == b"#":
            nl = data.find(b"\n", idx)
            idx = n if nl < 0 else nl + 1
        else:
            start = idx
            while idx < n and data[idx:idx + 1] not in b" \t\r\n#":
                idx += 1
            tokens.append(data[start:idx])
    if len(tokens) < 3:
        raise ValueError(f"incomplete PPM header in {path}")
    w, h, maxval = int(tokens[0]), int(tokens[1]), int(tokens[2])
    if maxval != 255 or w <= 0 or h <= 0:
        raise ValueError(f"unsupported PPM dimensions/maxval ({w}x{h}, max={maxval})")
    if idx < n and data[idx:idx + 1] in b" \t\r\n":
        idx += 1
    expected = w * h * 3
    if len(data) - idx < expected:
        raise ValueError(f"truncated PPM payload in {path}")
    return np.frombuffer(data, dtype=np.uint8, count=expected, offset=idx).reshape((h, w, 3)).copy()


def load_rgb_array(
    source: str | Path | bytes | bytearray | memoryview | np.ndarray | Any,
    width: int | None = None,
    height: int | None = None,
    rect: tuple[int, int, int, int] | None = None,
) -> np.ndarray:
    """Load an RGB uint8 numpy array (H, W, 3) from PNG/PPM path, PIL Image, bytes, or ndarray."""
    if isinstance(source, np.ndarray):
        arr = source
        if arr.ndim == 2:
            arr = np.repeat(arr[:, :, None], 3, axis=2)
        elif arr.ndim == 3 and arr.shape[2] >= 3:
            arr = arr[:, :, :3]
        else:
            raise ValueError(f"unsupported ndarray shape: {arr.shape}")
        arr = np.asarray(arr, dtype=np.uint8)
    elif isinstance(source, (bytes, bytearray, memoryview)):
        if width is None or height is None or width <= 0 or height <= 0:
            raise ValueError("width and height are required for raw RGB buffer input")
        buf = bytes(source)
        expected = width * height * 3
        if len(buf) < expected:
            raise ValueError(f"RGB buffer too small: got {len(buf)} bytes, expected {expected}")
        arr = np.frombuffer(buf, dtype=np.uint8, count=expected).reshape((height, width, 3)).copy()
    elif isinstance(source, (str, Path)):
        p = Path(source)
        if p.suffix.lower() == ".ppm":
            arr = _read_ppm(p)
        elif Image is not None:
            arr = np.asarray(Image.open(p).convert("RGB"), dtype=np.uint8)
        else:
            raise RuntimeError("PIL (Pillow) is required for non-PPM image files")
    elif Image is not None and isinstance(source, Image.Image):
        arr = np.asarray(source.convert("RGB"), dtype=np.uint8)
    else:
        raise TypeError(f"unsupported frame source type: {type(source).__name__}")

    if rect is not None:
        rx, ry, rw, rh = rect
        h, w = arr.shape[:2]
        x0 = max(0, rx)
        y0 = max(0, ry)
        x1 = min(w, rx + rw)
        y1 = min(h, ry + rh)
        if x1 <= x0 or y1 <= y0:
            raise ValueError(f"empty crop rect {rect} for image {w}x{h}")
        arr = arr[y0:y1, x0:x1]
    return arr


def _to_luma(rgb: np.ndarray) -> np.ndarray:
    f = rgb.astype(np.float64)
    return 0.299 * f[:, :, 0] + 0.587 * f[:, :, 1] + 0.114 * f[:, :, 2]


def _pearson_corr(a: np.ndarray, b: np.ndarray) -> float:
    af = a.ravel()
    bf = b.ravel()
    if af.size == 0:
        return 1.0
    sa = float(af.std())
    sb = float(bf.std())
    if sa < 1e-3 and sb < 1e-3:
        return 1.0
    if sa < 1e-3 or sb < 1e-3:
        return 0.0
    am = af - float(af.mean())
    bm = bf - float(bf.mean())
    denom = math.sqrt(float((am * am).sum()) * float((bm * bm).sum()))
    if denom <= 1e-9:
        return 1.0
    return max(-1.0, min(1.0, float((am * bm).sum()) / denom))


def _periodic_phase_ratio(energy: np.ndarray, periods: tuple[int, ...] = TILE_PERIODS) -> tuple[float, int]:
    """Measure periodic spike ratio at candidate tile periods using cycle-wise medians.

    Using the median across cycles (instead of the mean) ensures isolated sharp UI
    edges or box borders that happen to align with a multiple of P do not trigger
    false positives, while true tiling/stripe artifacts spanning the frame spike
    consistently across cycles.
    """
    n = int(energy.size)
    best_ratio = 1.0
    best_period = 0
    for p in periods:
        if n < p * 4:
            continue
        usable = (n // p) * p
        blocks = energy[:usable].reshape(-1, p)
        # 40th percentile across cycles: requires periodicity in >=60% of tile cycles.
        phases = np.percentile(blocks, 40, axis=0)
        med = float(np.median(phases))
        peak = float(np.max(phases))
        # Noise floor (1.0 luma) suppresses tiny rounding/compression diffs on smooth areas.
        ratio = (peak + 1.0) / (med + 1.0)
        if ratio > best_ratio:
            best_ratio = ratio
            best_period = p
    return best_ratio, best_period


def _fft_stripe_peak(energy: np.ndarray, max_period_px: int = 40, min_period_px: int = 2) -> float:
    """Detect arbitrary-period (including scaled) stripe energy via 1D FFT peak-to-median."""
    n = int(energy.size)
    if n < 32:
        return 1.0
    sig = energy.astype(np.float64) - float(energy.mean())
    if float(sig.std()) < 0.35:
        return 1.0
    mag = np.abs(np.fft.rfft(sig))
    # Frequency bin k corresponds to period n / k pixels.
    k_min = max(4, int(math.floor(n / float(max_period_px))))
    k_max = min(mag.size - 1, int(math.ceil(n / float(min_period_px))))
    if k_max <= k_min + 2:
        return 1.0
    band = mag[k_min:k_max + 1]
    med = float(np.median(band))
    peak = float(np.max(band))
    if peak < float(n) * 0.25:
        return 1.0
    return (peak + 1.0) / (med + 1.0)


def _diag_stride_gain(gray: np.ndarray, base_corr: float, max_shift: int = 32) -> tuple[float, int]:
    """Detect pitch/stride-mismatch diagonal stripes via horizontally shifted row correlation."""
    h, w = gray.shape
    if h < 4 or w <= max_shift * 2 + 16:
        return 0.0, 0
    best_gain = 0.0
    best_shift = 0
    for s in range(1, min(max_shift, w // 4) + 1):
        c_pos = _pearson_corr(gray[:-1, s:], gray[1:, :-s])
        if c_pos - base_corr > best_gain:
            best_gain = c_pos - base_corr
            best_shift = s
        c_neg = _pearson_corr(gray[:-1, :-s], gray[1:, s:])
        if c_neg - base_corr > best_gain:
            best_gain = c_neg - base_corr
            best_shift = -s
    return max(0.0, best_gain), best_shift


def detect_stripes(
    frame: str | Path | bytes | bytearray | memoryview | np.ndarray | Any,
    reference: str | Path | bytes | bytearray | memoryview | np.ndarray | Any | None = None,
    width: int | None = None,
    height: int | None = None,
    rect: tuple[int, int, int, int] | None = None,
    min_adj_row_corr: float = 0.80,
    max_period_ratio: float = 2.0,
    max_fft_peak: float = 10.5,
    max_diag_gain: float = 0.12,
    max_ref_corr_drop: float = 0.12,
) -> dict[str, Any]:
    """Analyze FRAME (and optional software-decoded REFERENCE) for stripe/tiling corruption."""
    rgb = load_rgb_array(frame, width=width, height=height, rect=rect)
    h, w = rgb.shape[:2]
    if w < 32 or h < 32:
        return {
            "ok": False,
            "striped": True,
            "size": [int(w), int(h)],
            "reasons": [f"frame too small for stripe analysis: {w}x{h}"],
        }

    gray = _to_luma(rgb)
    # Near-flat frames (e.g. blank screen) have no texture to show tile stripes.
    luma_std = float(gray.std())
    adj_row_corr = _pearson_corr(gray[:-1, :], gray[1:, :])

    dx = np.abs(gray[:, 1:] - gray[:, :-1])
    dy = np.abs(gray[1:, :] - gray[:-1, :])
    col_energy = dx.mean(axis=0)
    row_energy = dy.mean(axis=1)

    horiz_period_ratio, horiz_period = _periodic_phase_ratio(col_energy)
    vert_period_ratio, vert_period = _periodic_phase_ratio(row_energy)
    horiz_fft_peak = _fft_stripe_peak(col_energy)
    vert_fft_peak = _fft_stripe_peak(row_energy)
    diag_gain, diag_shift = _diag_stride_gain(gray, adj_row_corr)

    ref_corr: float | None = None
    ref_drop: float | None = None
    ref_h_ratio: float | None = None
    ref_v_ratio: float | None = None
    if reference is not None:
        ref_rgb = load_rgb_array(reference, width=width, height=height, rect=rect)
        ref_gray = _to_luma(ref_rgb)
        ref_corr = _pearson_corr(ref_gray[:-1, :], ref_gray[1:, :])
        ref_drop = ref_corr - adj_row_corr
        ref_dx = np.abs(ref_gray[:, 1:] - ref_gray[:, :-1]).mean(axis=0)
        ref_dy = np.abs(ref_gray[1:, :] - ref_gray[:-1, :]).mean(axis=1)
        ref_h_ratio, _ = _periodic_phase_ratio(ref_dx)
        ref_v_ratio, _ = _periodic_phase_ratio(ref_dy)

    reasons: list[str] = []
    if luma_std >= 3.0:
        if adj_row_corr < min_adj_row_corr:
            reasons.append(
                f"low adjacent-row correlation ({adj_row_corr:.4f} < {min_adj_row_corr:.2f})"
            )
        if horiz_period_ratio > max_period_ratio and (
            ref_h_ratio is None or horiz_period_ratio > ref_h_ratio * 1.35
        ):
            reasons.append(
                f"periodic horizontal tile discontinuity (ratio={horiz_period_ratio:.2f} > "
                f"{max_period_ratio:.2f} at period={horiz_period}px)"
            )
        if vert_period_ratio > max_period_ratio and (
            ref_v_ratio is None or vert_period_ratio > ref_v_ratio * 1.35
        ):
            reasons.append(
                f"periodic vertical tile discontinuity (ratio={vert_period_ratio:.2f} > "
                f"{max_period_ratio:.2f} at period={vert_period}px)"
            )
        if horiz_fft_peak > max_fft_peak:
            reasons.append(
                f"periodic horizontal stripe FFT peak ({horiz_fft_peak:.2f} > {max_fft_peak:.2f})"
            )
        if vert_fft_peak > max_fft_peak:
            reasons.append(
                f"periodic vertical stripe FFT peak ({vert_fft_peak:.2f} > {max_fft_peak:.2f})"
            )
        if diag_gain > max_diag_gain:
            reasons.append(
                f"diagonal stride/pitch discontinuity (gain=+{diag_gain:.4f} at shift={diag_shift}px)"
            )
        if ref_drop is not None and ref_drop > max_ref_corr_drop:
            reasons.append(
                f"adjacent-row correlation dropped vs reference ({ref_corr:.4f} -> {adj_row_corr:.4f}, drop={ref_drop:.4f})"
            )

    stripe_energy = max(
        horiz_period_ratio,
        vert_period_ratio,
        horiz_fft_peak / 4.0,
        vert_fft_peak / 4.0,
    )
    ok = len(reasons) == 0
    return {
        "ok": ok,
        "striped": not ok,
        "size": [int(w), int(h)],
        "luma_std": round(luma_std, 2),
        "adj_row_corr": round(adj_row_corr, 4),
        "horiz_period_ratio": round(horiz_period_ratio, 3),
        "horiz_period": int(horiz_period),
        "vert_period_ratio": round(vert_period_ratio, 3),
        "vert_period": int(vert_period),
        "horiz_fft_peak": round(horiz_fft_peak, 2),
        "vert_fft_peak": round(vert_fft_peak, 2),
        "diag_stride_gain": round(diag_gain, 4),
        "diag_shift": int(diag_shift),
        "stripe_energy": round(stripe_energy, 3),
        "ref_adj_row_corr": round(ref_corr, 4) if ref_corr is not None else None,
        "ref_corr_drop": round(ref_drop, 4) if ref_drop is not None else None,
        "reasons": reasons,
    }


def analyze_file(
    image_path: str | Path,
    reference_path: str | Path | None = None,
    rect: tuple[int, int, int, int] | None = None,
) -> dict[str, Any]:
    """Convenience wrapper to analyze an image file on disk."""
    return detect_stripes(Path(image_path), reference=Path(reference_path) if reference_path else None, rect=rect)


# ---------------------------------------------------------------------------
# Synthetic frame generators & self-test
# ---------------------------------------------------------------------------

def synthesize_clean_frame(width: int = 640, height: int = 384) -> np.ndarray:
    """Synthesize a clean video-like frame with smooth gradients, diagonal sweep, and UI blocks."""
    yy, xx = np.mgrid[0:height, 0:width].astype(np.float64)
    nx = xx / max(1, width - 1)
    ny = yy / max(1, height - 1)
    r = np.clip(35.0 + 185.0 * nx + 30.0 * np.sin(2.0 * math.pi * (nx * 1.5 + ny * 0.7)), 0, 255)
    g = np.clip(40.0 + 170.0 * ny + 25.0 * np.cos(2.0 * math.pi * (nx * 0.9 - ny * 1.2)), 0, 255)
    b = np.clip(210.0 - 150.0 * nx + 25.0 * np.sin(2.0 * math.pi * ny * 1.8), 0, 255)
    img = np.stack([r, g, b], axis=2).astype(np.uint8)
    # Add a clean crisp overlay box (simulating subtitles / player bar / barcode edges).
    bx0, bx1 = width // 5, (4 * width) // 5
    by0, by1 = (2 * height) // 5, (3 * height) // 5
    img[by0:by1, bx0:bx1] = (24, 24, 28)
    bar_w = max(1, (bx1 - bx0) // 8)
    for bit in range(8):
        val = 235 if (bit % 2 == 0) else 32
        img[by0 + 8:by1 - 8, bx0 + bit * bar_w + 4:bx0 + (bit + 1) * bar_w - 4] = (val, val, val)
    return img


def _tile4_coord(tx: int, ty: int) -> tuple[int, int]:
    """Decode linear in-tile byte offset `(ty * 128 + tx * 4)` to Intel Tile4 `(sx, sy)` pixel coords.

    Intel Tile4 is 4 KiB = 128 bytes (32 x 32-bit pixels) wide x 32 rows tall:
      - 64B x 8-row OWord blocks (4x2 inside 4KiB) with 16B x 4-row sub-tiles.
    """
    in_tile = ty * 128 + tx * 4
    blk_512 = in_tile >> 9        # 0..7 -> 64B x 8-row blocks
    in_512 = in_tile & 511
    blk_64 = in_512 >> 6          # 0..7 -> 16B x 4-row sub-tiles
    in_64 = in_512 & 63
    y_in_sub = in_64 >> 4         # 0..3
    x_in_sub = (in_64 & 15) >> 2  # 0..3

    # Map 64B sub-tile within 512B (64B x 8 rows) and 512B within 4KiB (128B x 32 rows).
    sub_x = (blk_64 & 3) * 4 + x_in_sub          # 0..15 pixels (64B)
    sub_y = (blk_64 >> 2) * 4 + y_in_sub         # 0..7 rows
    sx = (blk_512 & 1) * 16 + sub_x              # 0..31 pixels (128B)
    sy = (blk_512 >> 1) * 8 + sub_y              # 0..31 rows
    return sx, sy


def synthesize_tile4_as_linear(frame: np.ndarray) -> np.ndarray:
    """Scramble FRAME into Intel Tile4 (128B x 32 rows) and read it linearly."""
    h, w = frame.shape[:2]
    tw = (w // 32) * 32
    th = (h // 32) * 32
    if tw < 32 or th < 32:
        raise ValueError(f"frame too small for Tile4 simulation: {w}x{h}")
    src = frame[:th, :tw]
    # Build lookup map for one 32x32 tile and tile it across (th, tw).
    lx = np.zeros((32, 32), dtype=np.int32)
    ly = np.zeros((32, 32), dtype=np.int32)
    for ty in range(32):
        for tx in range(32):
            sx, sy = _tile4_coord(tx, ty)
            lx[ty, tx] = sx
            ly[ty, tx] = sy
    tiles_y = th // 32
    tiles_x = tw // 32
    base_y = np.arange(tiles_y, dtype=np.int32)[:, None, None, None] * 32
    base_x = np.arange(tiles_x, dtype=np.int32)[None, None, :, None] * 32
    map_y = np.broadcast_to(base_y + ly[None, :, None, :], (tiles_y, 32, tiles_x, 32)).reshape(th, tw)
    map_x = np.broadcast_to(base_x + lx[None, :, None, :], (tiles_y, 32, tiles_x, 32)).reshape(th, tw)
    out = frame.copy()
    out[:th, :tw] = src[map_y, map_x]
    return out


def synthesize_pitch_mismatch(frame: np.ndarray, delta_px: int = 16) -> np.ndarray:
    """Shift each row y by y * delta_px modulo width (simulating wrong linear pitch/stride)."""
    h, w = frame.shape[:2]
    out = np.empty_like(frame)
    for y in range(h):
        out[y] = np.roll(frame[y], (y * delta_px) % w, axis=0)
    return out


def _synthesize_quad_pattern(width: int = 640, height: int = 384) -> np.ndarray:
    """Synthesize a clean 4-quadrant + 8-bit barcode pattern matching video_pixels.py."""
    img = np.zeros((height, width, 3), dtype=np.uint8)
    hw, hh = width // 2, height // 2
    img[:hh, :hw] = (235, 30, 30)
    img[:hh, hw:] = (30, 220, 30)
    img[hh:, :hw] = (30, 60, 235)
    img[hh:, hw:] = (235, 220, 30)
    bx0, bx1 = int(0.18 * width), int(0.82 * width)
    by0, by1 = int(0.44 * height), int(0.56 * height)
    img[max(0, by0 - 4):min(height, by1 + 4), max(0, bx0 - 4):min(width, bx1 + 4)] = (16, 16, 16)
    bit_w = (bx1 - bx0) / 8.0
    code = 0xA5
    for b in range(8):
        x0 = int(bx0 + b * bit_w)
        x1 = int(bx0 + (b + 1) * bit_w)
        val = 240 if ((code >> (7 - b)) & 1) else 20
        img[by0:by1, x0:x1] = (val, val, val)
    return img


def run_self_test() -> int:
    """Verify 100% detection on Tile4-as-linear and pitch-mismatch, 0% false positives on clean."""
    clean = synthesize_clean_frame(640, 384)
    quad = _synthesize_quad_pattern(640, 384)
    tile4 = synthesize_tile4_as_linear(clean)
    tile4_quad = synthesize_tile4_as_linear(quad)
    pitch = synthesize_pitch_mismatch(clean, delta_px=12)

    # Also test a scaled Tile4-as-linear frame (power-of-two 480x288 and non-multiple 500x300).
    if Image is not None:
        tile4_scaled = np.asarray(
            Image.fromarray(tile4).resize((480, 288), Image.Resampling.BILINEAR),
            dtype=np.uint8,
        )
        clean_scaled = np.asarray(
            Image.fromarray(clean).resize((480, 288), Image.Resampling.BILINEAR),
            dtype=np.uint8,
        )
        tile4_odd = np.asarray(
            Image.fromarray(tile4).resize((500, 300), Image.Resampling.BILINEAR),
            dtype=np.uint8,
        )
        clean_odd = np.asarray(
            Image.fromarray(clean).resize((500, 300), Image.Resampling.BILINEAR),
            dtype=np.uint8,
        )
    else:
        tile4_scaled = tile4[::2, ::2]
        clean_scaled = clean[::2, ::2]
        tile4_odd = tile4
        clean_odd = clean

    cases = [
        ("clean-gradient", clean, None, True),
        ("clean-scaled", clean_scaled, None, True),
        ("clean-odd-scaled", clean_odd, None, True),
        ("clean-quad-barcode", quad, None, True),
        ("tile4-as-linear", tile4, clean, False),
        ("tile4-standalone", tile4, None, False),
        ("tile4-scaled-standalone", tile4_scaled, None, False),
        ("tile4-odd-scaled", tile4_odd, None, False),
        ("tile4-quad-barcode", tile4_quad, quad, False),
        ("pitch-mismatch-diag", pitch, clean, False),
    ]

    all_ok = True
    for name, frame, ref, expect_ok in cases:
        res = detect_stripes(frame, reference=ref)
        passed = (res["ok"] == expect_ok)
        if not passed:
            all_ok = False
        tag = "PASS" if passed else "FAIL"
        print(
            f"[{tag}] {name:<25} ok={res['ok']} (want={expect_ok}) "
            f"corr={res['adj_row_corr']:.4f} h_ratio={res['horiz_period_ratio']:.2f}(p={res['horiz_period']}) "
            f"v_ratio={res['vert_period_ratio']:.2f}(p={res['vert_period']}) "
            f"diag={res['diag_stride_gain']:.4f} reasons={res['reasons']}",
            flush=True,
        )

    # Also verify raw RGB buffer + PPM round-trip in a temp directory.
    import tempfile
    with tempfile.TemporaryDirectory(prefix="ecef-stripe-selftest-") as td:
        ppm_path = Path(td) / "tile4.ppm"
        h, w = tile4.shape[:2]
        ppm_path.write_bytes(f"P6\n{w} {h}\n255\n".encode("ascii") + tile4.tobytes())
        r_ppm = analyze_file(ppm_path)
        r_buf = detect_stripes(clean.tobytes(), width=clean.shape[1], height=clean.shape[0])
        if r_ppm["ok"] is not False or r_buf["ok"] is not True:
            all_ok = False
            print(f"[FAIL] io-roundtrip ppm_ok={r_ppm['ok']} buf_ok={r_buf['ok']}", flush=True)
        else:
            print("[PASS] io-roundtrip           ppm=striped buf=clean", flush=True)

    return 0 if all_ok else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Video frame stripe / Tile4 corruption detector")
    ap.add_argument("--self-test", action="store_true", help="Run synthetic clean vs Tile4 self-test")
    ap.add_argument("--image", default="", help="Path to captured frame (PNG/PPM)")
    ap.add_argument("--reference", default="", help="Optional software-decoded reference frame")
    ap.add_argument("--rect", default="", help="Optional crop X,Y,W,H")
    ap.add_argument("--json", action="store_true", help="Print JSON result")
    args = ap.parse_args()

    if args.self_test:
        return run_self_test()

    if not args.image:
        ap.error("--image or --self-test is required")

    rect = None
    if args.rect:
        parts = [int(x) for x in args.rect.split(",")]
        if len(parts) != 4:
            print(json.dumps({"ok": False, "error": f"bad --rect: {args.rect}"}))
            return 2
        rect = (parts[0], parts[1], parts[2], parts[3])

    res = analyze_file(args.image, reference_path=args.reference or None, rect=rect)
    if args.json:
        print(json.dumps(res))
    else:
        tag = "PASS" if res["ok"] else "FAIL"
        print(
            f"[{tag}] {args.image}: corr={res.get('adj_row_corr')} "
            f"h_ratio={res.get('horiz_period_ratio')} v_ratio={res.get('vert_period_ratio')} "
            f"diag={res.get('diag_stride_gain')} reasons={res.get('reasons')}"
        )
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
