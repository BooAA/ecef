#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Video pixel-correctness clip generator, verifier, and matrix runner for ecef.

Catches decoded-frame AND compositor/dmabuf/EGL/DRI3 import corruption
(stripes, pitch/tiling glitches, green frames, UV swaps, tearing, frozen frames):

Pattern (16:9, nearest-neighbor scaled to target resolution):
  - Top-Left quadrant:     Red    (235,  30,  30)
  - Top-Right quadrant:    Green  ( 30, 220,  30)
  - Bottom-Left quadrant:  Blue   ( 30,  60, 235)
  - Bottom-Right quadrant: Yellow (235, 220,  30)
  - Center barcode strip (y=44%..56%, x=18%..82%): 8 binary bars encoding
    (frame_idx & 0xff) in MSB-first order (bright=240, dark=20) with a
    dark border so every frame has a distinct verifiable barcode.

Subcommands:
  generate  --out-dir DIR [--clips LIST]   Generate test clips with ffmpeg -nostdin
  verify    --image PNG [--rect X,Y,W,H]   Verify quadrant RGB, stddev, and barcode
  matrix    [--clips LIST] [--modes LIST]  Run Tier-2 full clip x mode matrix
  check     [--emacs PATH] [--out-dir DIR] 30-second field check (`make video-check`)
"""

from __future__ import annotations

import argparse
import http.server
import json
import math
import os
import shutil
import socketserver
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from PIL import Image, ImageDraw

import gpu_x

_VAAPI_DIR = Path(__file__).resolve().parent / "vaapi"
if str(_VAAPI_DIR) not in sys.path:
    sys.path.insert(0, str(_VAAPI_DIR))
import stripe_detector  # noqa: E402

# Expected quadrant colors (sRGB)
QUAD_COLORS = {
    "TL": (235, 30, 30),   # Red
    "TR": (30, 220, 30),   # Green
    "BL": (30, 60, 235),   # Blue
    "BR": (235, 220, 30),  # Yellow
}

# Quadrant sample boxes in normalized coordinates [0..1] (well inside each quadrant,
# avoiding edges and the center barcode strip at y=0.40..0.60).
QUAD_BOXES = {
    "TL": (0.10, 0.10, 0.40, 0.35),
    "TR": (0.60, 0.10, 0.90, 0.35),
    "BL": (0.10, 0.65, 0.40, 0.90),
    "BR": (0.60, 0.65, 0.90, 0.90),
}

# Barcode strip: 8 equal bits across x=[0.18..0.82], y=[0.44..0.56]
BARCODE_X0 = 0.18
BARCODE_X1 = 0.82
BARCODE_Y0 = 0.44
BARCODE_Y1 = 0.56
BARCODE_BITS = 8

# Clip definitions: (name, filename, width, height, fps, duration_s, ffmpeg_args, encoder_name, mime)
CLIP_SPECS = {
    "h264-1080p60": {
        "file": "h264-1080p60.mp4",
        "w": 1920,
        "h": 1080,
        "fps": 60,
        "dur": 5.0,
        "encoder": "libx264",
        "ffargs": ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "18",
                   "-g", "30", "-pix_fmt", "yuv420p", "-profile:v", "high",
                   "-colorspace", "bt709", "-color_primaries", "bt709",
                   "-color_trc", "bt709", "-movflags", "+faststart"],
        "mime": 'video/mp4; codecs="avc1.64002a"',
        "optional": False,
    },
    "vp9-1080p": {
        "file": "vp9-1080p.webm",
        "w": 1920,
        "h": 1080,
        "fps": 30,
        "dur": 2.0,
        "encoder": "libvpx-vp9",
        "ffargs": ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8",
                   "-b:v", "2M", "-pix_fmt", "yuv420p"],
        "mime": 'video/webm; codecs="vp09.00.41.08"',
        "optional": False,
    },
    "av1-1080p": {
        "file": "av1-1080p.mp4",
        "w": 1920,
        "h": 1080,
        "fps": 30,
        "dur": 2.0,
        "encoder": "libsvtav1",
        "ffargs": ["-c:v", "libsvtav1", "-preset", "8", "-crf", "10", "-g", "15",
                   "-svtav1-params", "pred-struct=1:hierarchical-levels=2:enable-tf=0",
                   "-pix_fmt", "yuv420p", "-movflags", "+faststart"],
        "mime": 'video/mp4; codecs="av01.0.08M.08"',
        "optional": True,
    },
    "hevc-1080p": {
        "file": "hevc-1080p.mp4",
        "w": 1920,
        "h": 1080,
        "fps": 30,
        "dur": 2.0,
        "encoder": "libx265",
        "ffargs": ["-c:v", "libx265", "-preset", "ultrafast", "-crf", "22",
                   "-x265-params", "log-level=error", "-tag:v", "hvc1",
                   "-pix_fmt", "yuv420p", "-movflags", "+faststart"],
        "mime": 'video/mp4; codecs="hvc1.1.6.L120.90"',
        "optional": True,
    },
    "h264-4k30": {
        "file": "h264-4k30.mp4",
        "w": 3840,
        "h": 2160,
        "fps": 30,
        "dur": 1.5,
        "encoder": "libx264",
        "ffargs": ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "20",
                   "-pix_fmt", "yuv420p", "-profile:v", "high",
                   "-colorspace", "bt709", "-color_primaries", "bt709",
                   "-color_trc", "bt709", "-movflags", "+faststart"],
        "mime": 'video/mp4; codecs="avc1.640033"',
        "optional": False,
    },
}


def available_encoders() -> set[str]:
    p = subprocess.run(
        ["ffmpeg", "-nostdin", "-hide_banner", "-encoders"],
        capture_output=True, text=True, check=False,
    )
    encs: set[str] = set()
    for line in p.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].startswith("V"):
            encs.add(parts[1])
    return encs


def render_pattern_frame(frame_idx: int, bw: int = 320, bh: int = 180) -> bytes:
    """Render one RGB24 pattern frame at base resolution bw x bh."""
    img = Image.new("RGB", (bw, bh))
    draw = ImageDraw.Draw(img)
    hw, hh = bw // 2, bh // 2
    draw.rectangle((0, 0, hw - 1, hh - 1), fill=QUAD_COLORS["TL"])
    draw.rectangle((hw, 0, bw - 1, hh - 1), fill=QUAD_COLORS["TR"])
    draw.rectangle((0, hh, hw - 1, bh - 1), fill=QUAD_COLORS["BL"])
    draw.rectangle((hw, hh, bw - 1, bh - 1), fill=QUAD_COLORS["BR"])

    # Dark border box around barcode strip so bits have crisp contrast
    bx0 = int(round(BARCODE_X0 * bw))
    bx1 = int(round(BARCODE_X1 * bw))
    by0 = int(round(BARCODE_Y0 * bh))
    by1 = int(round(BARCODE_Y1 * bh))
    draw.rectangle((bx0 - 3, by0 - 3, bx1 + 2, by1 + 2), fill=(16, 16, 16))

    # Encode (frame_idx + 1) & 0xff so frame 0 isn't all-dark; bits MSB first
    code = ((frame_idx + 1) & 0xff) or 1
    bit_w = (bx1 - bx0) / BARCODE_BITS
    for b in range(BARCODE_BITS):
        bit_val = (code >> (BARCODE_BITS - 1 - b)) & 1
        x0 = int(round(bx0 + b * bit_w))
        x1 = int(round(bx0 + (b + 1) * bit_w)) - 1
        fill = (240, 240, 240) if bit_val else (20, 20, 20)
        draw.rectangle((x0, by0, x1, by1), fill=fill)
    return img.tobytes()


def generate_clip(name: str, out_dir: Path, encs: set[str]) -> dict:
    spec = CLIP_SPECS[name]
    out_path = out_dir / spec["file"]
    if spec["encoder"] not in encs:
        return {"name": name, "status": "skip", "reason": f"encoder {spec['encoder']} unavailable"}
    if out_path.exists() and out_path.stat().st_size > 1024:
        return {"name": name, "status": "ok", "path": str(out_path), "cached": True}

    bw, bh = 320, 180
    fps = spec["fps"]
    n_frames = max(12, int(round(fps * spec["dur"])))
    cmd = [
        "ffmpeg", "-nostdin", "-y", "-loglevel", "error",
        "-f", "rawvideo", "-pix_fmt", "rgb24",
        "-s", f"{bw}x{bh}", "-r", str(fps), "-i", "pipe:0",
        "-vf", f"scale={spec['w']}:{spec['h']}:flags=neighbor",
        *spec["ffargs"],
        str(out_path),
    ]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdin is not None
    try:
        for i in range(n_frames):
            proc.stdin.write(render_pattern_frame(i, bw, bh))
        proc.stdin.close()
    except BrokenPipeError:
        pass
    _, err = proc.communicate(timeout=120)
    if proc.returncode != 0 or not out_path.exists():
        return {
            "name": name,
            "status": "error",
            "reason": f"ffmpeg rc={proc.returncode}: {err.decode(errors='replace').strip()}",
        }
    return {"name": name, "status": "ok", "path": str(out_path), "frames": n_frames}


def _region_stats(img: Image.Image, box: tuple[int, int, int, int]) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
    crop = img.crop(box)
    getter = getattr(crop, "get_flattened_data", crop.getdata)
    pixels = list(getter())
    n = len(pixels)
    if n == 0:
        return (0.0, 0.0, 0.0), (999.0, 999.0, 999.0)
    sr = sg = sb = 0.0
    for r, g, b in pixels:
        sr += r
        sg += g
        sb += b
    mr, mg, mb = sr / n, sg / n, sb / n
    vr = vg = vb = 0.0
    for r, g, b in pixels:
        vr += (r - mr) ** 2
        vg += (g - mg) ** 2
        vb += (b - mb) ** 2
    return (mr, mg, mb), (math.sqrt(vr / n), math.sqrt(vg / n), math.sqrt(vb / n))


def verify_image(
    image_path: str,
    rect: tuple[int, int, int, int] | None = None,
    color_tol: float = 40.0,
    max_std: float = 22.0,
    reference_path: str | None = None,
) -> dict:
    """Verify quadrant RGB means, interior uniformity (stddev), 8-bit barcode, and stripe freedom."""
    img = Image.open(image_path).convert("RGB")
    if rect is not None:
        rx, ry, rw, rh = rect
        img = img.crop((rx, ry, rx + rw, ry + rh))
    w, h = img.size
    if w < 64 or h < 36:
        return {"ok": False, "error": f"image too small: {w}x{h}"}

    quads = {}
    failures = []
    for qname, (nx0, ny0, nx1, ny1) in QUAD_BOXES.items():
        box = (int(nx0 * w), int(ny0 * h), int(nx1 * w), int(ny1 * h))
        mean, std = _region_stats(img, box)
        exp = QUAD_COLORS[qname]
        diff = [abs(mean[i] - exp[i]) for i in range(3)]
        max_diff = max(diff)
        max_s = max(std)
        quads[qname] = {
            "mean": [round(x, 1) for x in mean],
            "std": [round(x, 1) for x in std],
            "expected": list(exp),
            "max_diff": round(max_diff, 1),
            "max_std": round(max_s, 1),
        }
        if max_diff > color_tol:
            failures.append(f"{qname} color mismatch: got={[round(x) for x in mean]} exp={list(exp)} (diff={max_diff:.1f}>{color_tol})")
        if max_s > max_std:
            failures.append(f"{qname} non-uniform (stripes/tiling/noise): std={[round(x,1) for x in std]} (max={max_s:.1f}>{max_std})")

    # Decode 8-bit barcode in center strip
    bx0 = BARCODE_X0 * w
    bx1 = BARCODE_X1 * w
    by0 = BARCODE_Y0 * h
    by1 = BARCODE_Y1 * h
    bit_w = (bx1 - bx0) / BARCODE_BITS
    barcode_val = 0
    bit_lumas = []
    ambiguous = []
    for b in range(BARCODE_BITS):
        # Sample inner 50% of each bit cell
        cx0 = int(bx0 + (b + 0.25) * bit_w)
        cx1 = max(cx0 + 1, int(bx0 + (b + 0.75) * bit_w))
        cy0 = int(by0 + 0.25 * (by1 - by0))
        cy1 = max(cy0 + 1, int(by0 + 0.75 * (by1 - by0)))
        mean, _ = _region_stats(img, (cx0, cy0, cx1, cy1))
        luma = 0.299 * mean[0] + 0.587 * mean[1] + 0.114 * mean[2]
        bit_lumas.append(round(luma, 1))
        if luma >= 165.0:
            barcode_val = (barcode_val << 1) | 1
        elif luma <= 95.0:
            barcode_val = (barcode_val << 1) | 0
        else:
            barcode_val = (barcode_val << 1) | (1 if luma >= 130.0 else 0)
            ambiguous.append((b, round(luma, 1)))
    if ambiguous:
        failures.append(f"barcode ambiguous bits (tearing/blur): {ambiguous}")
    if barcode_val == 0:
        failures.append("barcode decoded to 0 (expected non-zero frame code)")

    ref_img = None
    if reference_path:
        ref_img = Image.open(reference_path).convert("RGB")
        if rect is not None:
            rx, ry, rw, rh = rect
            ref_img = ref_img.crop((rx, ry, rx + rw, ry + rh))
    stripes = stripe_detector.detect_stripes(img, reference=ref_img)
    if not stripes["ok"]:
        failures.append(f"stripe corruption: {'; '.join(stripes['reasons'])}")

    return {
        "ok": len(failures) == 0,
        "size": [w, h],
        "quads": quads,
        "barcode": barcode_val,
        "bit_lumas": bit_lumas,
        "stripes": stripes,
        "failures": failures,
    }


def _find_emacs(explicit: str | None) -> str:
    if explicit and os.path.isfile(explicit):
        return explicit
    proj = Path(__file__).resolve().parent.parent
    cand = proj.parent / "build-notk" / "src" / "emacs"
    if cand.is_file():
        return str(cand)
    return shutil.which("emacs") or "emacs"


def run_matrix(
    clips: list[str],
    modes: list[str],
    emacs: str,
    display: str,
    out_dir: Path,
    timeout: int = 120,
) -> int:
    """Run tests/video-pixels.el across decode modes (auto/vaapi/sw) and clips."""
    test_dir = Path(__file__).resolve().parent
    out_dir.mkdir(parents=True, exist_ok=True)

    # Pre-generate all requested clips once so modes share them
    clips_dir = out_dir / "clips"
    clips_dir.mkdir(parents=True, exist_ok=True)
    encs = available_encoders()
    for c in clips:
        r = generate_clip(c, clips_dir, encs)
        print(f"[gen] {c}: {r['status']}" + (f" ({r.get('reason','')})" if r["status"] != "ok" else ""), flush=True)

    total_pass = 0
    total_fail = 0
    total_skip = 0
    all_ok = True

    ctx = gpu_x.GpuX(display) if not gpu_x.has_dri3(display) else None
    if ctx is not None:
        ctx.__enter__()
    try:
      for mode in modes:
        mode_out = out_dir / f"mode-{mode}"
        mode_out.mkdir(parents=True, exist_ok=True)
        env = os.environ.copy()
        env["ECEF_TEST_DISPLAY"] = display
        env["ECEF_TEST_EMACS"] = emacs
        env["ECEF_TEST_OUT_DIR"] = str(mode_out)
        env["ECEF_TEST_TIMEOUT"] = str(timeout)
        env["ECEF_VIDEO_DECODE_MODE"] = mode
        env["ECEF_VIDEO_PIXELS_CLIPS"] = ",".join(clips)
        env["ECEF_VIDEO_PIXELS_CLIP_DIR"] = str(clips_dir)
        env.pop("ECEF_VIDEO_PIXELS_QUICK", None)

        print(f"\n=== video-pixels mode={mode} clips={','.join(clips)} display={display} ===", flush=True)
        t0 = time.monotonic()
        proc = subprocess.run(
            [str(test_dir / "run-test.sh"), "video-pixels"],
            env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
        )
        dur = time.monotonic() - t0
        res_file = mode_out / "video-pixels.result"
        lines = res_file.read_text(errors="replace").splitlines() if res_file.exists() else []
        mp = sum(1 for l in lines if l.startswith("PASS "))
        mf = sum(1 for l in lines if l.startswith("FAIL "))
        ms = sum(1 for l in lines if l.startswith("SKIP "))
        total_pass += mp
        total_fail += mf
        total_skip += ms
        for l in lines:
            prefix = "[PASS]" if l.startswith("PASS ") else ("[FAIL]" if l.startswith("FAIL ") else "[SKIP]")
            print(f"  {prefix} [{mode}] {l[5:]}", flush=True)
        if proc.returncode != 0 or mf > 0 or (mp == 0 and ms == 0):
            all_ok = False
            print(f"  [FAIL] mode={mode} rc={proc.returncode} ({dur:.1f}s)", flush=True)
            if proc.stderr:
                for sl in proc.stderr.strip().splitlines()[-15:]:
                    print(f"    stderr: {sl}", flush=True)
        else:
            print(f"  [PASS] mode={mode}: {mp} pass, {ms} skip, 0 fail ({dur:.1f}s)", flush=True)

        shots = sorted(mode_out.glob("*.png"))
        if shots:
            print(f"  screenshots ({mode}): {', '.join(str(s) for s in shots)}", flush=True)
    finally:
        if ctx is not None:
            ctx.__exit__(None, None, None)

    print(
        f"\nSUMMARY: {total_pass} PASS, {total_skip} SKIP, {total_fail} FAIL "
        f"(artifacts: {out_dir})",
        flush=True,
    )
    return 0 if all_ok else 1


def make_range_handler(root_dir: str):
    """Return a SimpleHTTPRequestHandler subclass supporting HTTP Range (206)."""
    root = os.path.abspath(root_dir)

    class RangeHandler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **kw):
            super().__init__(*a, directory=root, **kw)

        def log_message(self, *a):
            pass

        def send_head(self):
            path = self.translate_path(self.path)
            if not os.path.isfile(path):
                return super().send_head()
            size = os.path.getsize(path)
            ctype = self.guess_type(path)
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                spec = rng[6:].split(",", 1)[0].strip()
                s_part, e_part = (spec.split("-", 1) + [""])[:2]
                if s_part:
                    start = int(s_part)
                    end = int(e_part) if e_part else size - 1
                else:
                    start = max(0, size - int(e_part or 0))
                    end = size - 1
                end = min(end, size - 1)
                if start > end or start >= size:
                    self.send_error(416, "Requested Range Not Satisfiable")
                    return None
                f = open(path, "rb")
                f.seek(start)
                self.send_response(206)
                self.send_header("Content-Type", ctype)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                self.send_header("Content-Length", str(end - start + 1))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self._range_rem = end - start + 1
                return f
            self._range_rem = None
            f = open(path, "rb")
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(size))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return f

        def copyfile(self, source, outputfile):
            rem = getattr(self, "_range_rem", None)
            if rem is None:
                return super().copyfile(source, outputfile)
            while rem > 0:
                chunk = source.read(min(65536, rem))
                if not chunk:
                    break
                outputfile.write(chunk)
                rem -= len(chunk)

    return RangeHandler


def main() -> int:
    ap = argparse.ArgumentParser(description="ecef video pixel-correctness tool")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_gen = sub.add_parser("generate", help="Generate test clips with ffmpeg -nostdin")
    p_gen.add_argument("--out-dir", required=True)
    p_gen.add_argument("--clips", default=",".join(CLIP_SPECS.keys()))

    p_ver = sub.add_parser("verify", help="Verify a PNG screenshot or canvas capture")
    p_ver.add_argument("--image", required=True)
    p_ver.add_argument("--reference", default="", help="Optional software-decoded reference PNG")
    p_ver.add_argument("--rect", default="", help="Optional crop X,Y,W,H")
    p_ver.add_argument("--color-tol", type=float, default=40.0)
    p_ver.add_argument("--max-std", type=float, default=22.0)

    p_mat = sub.add_parser("matrix", help="Run full Tier-2 clip x decode-mode matrix")
    p_mat.add_argument("--clips", default="h264-1080p60,vp9-1080p,av1-1080p,hevc-1080p,h264-4k30")
    p_mat.add_argument("--modes", default="auto,vaapi,sw")
    p_mat.add_argument("--emacs", default="")
    p_mat.add_argument("--display", default=os.environ.get("ECEF_TEST_DISPLAY", ":120"))
    p_mat.add_argument("--out-dir", default="")
    p_mat.add_argument("--timeout", type=int, default=120)

    p_chk = sub.add_parser("check", help="30-second field verification (`make video-check`)")
    p_chk.add_argument("--clips", default="h264-1080p60,vp9-1080p")
    p_chk.add_argument("--modes", default=os.environ.get("VIDEO_CHECK_MODES", "vaapi,sw"))
    p_chk.add_argument("--emacs", default="")
    p_chk.add_argument("--display", default=os.environ.get("ECEF_TEST_DISPLAY", ":120"))
    p_chk.add_argument("--out-dir", default="/tmp/ecef-video-check")
    p_chk.add_argument("--timeout", type=int, default=90)

    p_srv = sub.add_parser("serve", help="Serve clip directory with HTTP Range (206) support")
    p_srv.add_argument("--dir", required=True)

    args = ap.parse_args()
    if args.cmd == "generate":
        out_dir = Path(args.out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        encs = available_encoders()
        results = [generate_clip(c.strip(), out_dir, encs) for c in args.clips.split(",") if c.strip()]
        print(json.dumps(results))
        return 0 if all(r["status"] in ("ok", "skip") for r in results) else 1

    if args.cmd == "verify":
        rect = None
        if args.rect:
            parts = [int(x) for x in args.rect.split(",")]
            if len(parts) != 4:
                print(json.dumps({"ok": False, "error": f"bad --rect: {args.rect}"}))
                return 2
            rect = (parts[0], parts[1], parts[2], parts[3])
        res = verify_image(
            args.image, rect=rect, color_tol=args.color_tol, max_std=args.max_std,
            reference_path=args.reference or None,
        )
        print(json.dumps(res))
        return 0 if res["ok"] else 1

    if args.cmd in ("matrix", "check"):
        clips = [c.strip() for c in args.clips.split(",") if c.strip()]
        modes = [m.strip() for m in args.modes.split(",") if m.strip()]
        emacs = _find_emacs(args.emacs or None)
        out_dir = Path(args.out_dir) if args.out_dir else Path(tempfile.mkdtemp(prefix="ecef-video-pixels-"))
        return run_matrix(clips, modes, emacs, args.display, out_dir, timeout=args.timeout)

    if args.cmd == "serve":
        class RangeSrv(socketserver.ThreadingMixIn, http.server.HTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        srv = RangeSrv(("127.0.0.1", 0), make_range_handler(args.dir))
        print("PORT", srv.server_address[1], flush=True)
        srv.serve_forever()
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
