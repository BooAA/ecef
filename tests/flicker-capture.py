#!/usr/bin/env python3
"""Rapid X11 frame capture and visual-stability (flicker) detector for ecef.

Captures a rectangular region of the X root window via libX11 XGetImage at
~60 fps, divides each frame into a grid of tiles, and flags:
  - aba_whole:   whole-frame A-B-A temporal regression (frame returns to an
                 earlier frame within 2..6 distinct frames)
  - aba_region:  >= 25% of non-uniform tiles simultaneously revert to an
                 earlier frame's exact hash after differing in the prior frame
  - blank_whole: whole-frame blank/solid flash after content was shown
  - blank_tile_exact: a non-uniform tile flashes to uniform/blank and returns
                 to the exact same non-uniform hash
"""

import argparse
import ctypes
import hashlib
import json
import os
import signal
import sys
import time


class XImage(ctypes.Structure):
    _fields_ = [
        ("width", ctypes.c_int),
        ("height", ctypes.c_int),
        ("xoffset", ctypes.c_int),
        ("format", ctypes.c_int),
        ("data", ctypes.c_void_p),
        ("byte_order", ctypes.c_int),
        ("bitmap_unit", ctypes.c_int),
        ("bitmap_bit_order", ctypes.c_int),
        ("bitmap_pad", ctypes.c_int),
        ("depth", ctypes.c_int),
        ("bytes_per_line", ctypes.c_int),
        ("bits_per_pixel", ctypes.c_int),
        ("red_mask", ctypes.c_ulong),
        ("green_mask", ctypes.c_ulong),
        ("blue_mask", ctypes.c_ulong),
        ("obdata", ctypes.c_void_p),
    ]


def load_x11():
    x11 = ctypes.CDLL("libX11.so.6")
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    x11.XCloseDisplay.restype = ctypes.c_int
    x11.XDefaultScreen.argtypes = [ctypes.c_void_p]
    x11.XDefaultScreen.restype = ctypes.c_int
    x11.XRootWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XRootWindow.restype = ctypes.c_ulong
    x11.XDisplayWidth.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XDisplayWidth.restype = ctypes.c_int
    x11.XDisplayHeight.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XDisplayHeight.restype = ctypes.c_int
    x11.XGetImage.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong,
        ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint,
        ctypes.c_ulong, ctypes.c_int,
    ]
    x11.XGetImage.restype = ctypes.POINTER(XImage)
    x11.XDestroyImage.argtypes = [ctypes.POINTER(XImage)]
    x11.XDestroyImage.restype = ctypes.c_int
    x11.XTranslateCoordinates.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
        ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
        ctypes.POINTER(ctypes.c_ulong),
    ]
    x11.XTranslateCoordinates.restype = ctypes.c_int
    x11.XGetGeometry.argtypes = [
        ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
        ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
        ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
        ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint),
    ]
    x11.XGetGeometry.restype = ctypes.c_int
    x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XSync.restype = ctypes.c_int
    return x11


def window_source(x11, dpy, root, win, rx, ry, rw, rh):
    """(win, x, y, w, h) reading root rect RX,RY,RW,RH from window WIN, or None.

    Under rootless Xwayland (GNOME/KDE Wayland sessions) and some compositing
    setups the root window has no readable contents: XGetImage on it fails
    with BadMatch every time.  Top-level windows are redirected there, so
    their own contents (children included) can still be read."""
    wx, wy = ctypes.c_int(), ctypes.c_int()
    child = ctypes.c_ulong()
    if not x11.XTranslateCoordinates(dpy, root, win, rx, ry,
                                     ctypes.byref(wx), ctypes.byref(wy), ctypes.byref(child)):
        return None
    r = ctypes.c_ulong()
    gx, gy = ctypes.c_int(), ctypes.c_int()
    gw, gh, bw, dep = ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint(), ctypes.c_uint()
    if not x11.XGetGeometry(dpy, win, ctypes.byref(r), ctypes.byref(gx), ctypes.byref(gy),
                            ctypes.byref(gw), ctypes.byref(gh), ctypes.byref(bw), ctypes.byref(dep)):
        return None
    x, y = max(0, wx.value), max(0, wy.value)
    w = min(rw - (x - wx.value), gw.value - x)
    h = min(rh - (y - wy.value), gh.value - y)
    if w <= 0 or h <= 0:
        return None
    return (win, x, y, w, h)


def analyze_frame(buf, width, height, bpl, bpp, cols, rows):
    """Return (frame_hash, tile_hashes, tile_uniform, non_uniform_count)."""
    px_bytes = bpp // 8
    # Crop 2px margin and rightmost 18px (scrollbar) if wide enough.
    x0 = 2 if width > 40 else 0
    y0 = 2 if height > 40 else 0
    x1 = width - 18 if width > 80 else width - x0
    y1 = height - 2 if height > 40 else height
    cw = max(1, x1 - x0)
    ch = max(1, y1 - y0)

    tile_hashes = []
    tile_uniform = []
    non_uniform = 0
    fh = hashlib.blake2b(digest_size=8)

    for r in range(rows):
        ty0 = y0 + (r * ch) // rows
        ty1 = y0 + ((r + 1) * ch) // rows
        row_step = 2 if (ty1 - ty0) >= 8 else 1
        for c in range(cols):
            tx0 = x0 + (c * cw) // cols
            tx1 = x0 + ((c + 1) * cw) // cols
            if tx1 <= tx0 or ty1 <= ty0:
                h = b"\x00" * 8
                tile_hashes.append(h)
                tile_uniform.append(True)
                fh.update(h)
                continue

            th = hashlib.blake2b(digest_size=8)
            first_px = None
            uniform = True
            row_start_off = tx0 * px_bytes
            row_len = (tx1 - tx0) * px_bytes

            for y in range(ty0, ty1, row_step):
                off = y * bpl + row_start_off
                row_slice = buf[off : off + row_len]
                th.update(row_slice)
                if uniform:
                    if first_px is None:
                        first_px = row_slice[:px_bytes]
                    if row_slice != first_px * (tx1 - tx0):
                        uniform = False

            h = th.digest()
            tile_hashes.append(h)
            tile_uniform.append(uniform)
            if not uniform:
                non_uniform += 1
            fh.update(h)

    return fh.digest(), tile_hashes, tile_uniform, non_uniform


def detect_flicker(distinct_frames, total_tiles, check_whole_aba=True):
    """Run all flicker detectors on deduplicated frames."""
    events = []
    aba_whole = 0
    aba_region = 0
    blank_whole = 0
    blank_tile_exact = 0
    max_non_uniform = 0
    region_thresh = max(4, total_tiles // 4)

    for i, fr in enumerate(distinct_frames):
        nu = fr["non_uniform"]
        if nu > max_non_uniform:
            max_non_uniform = nu

        # 1. Whole-frame or large-region blank flash after rich content was shown
        # (e.g. sticky top bar stays non-uniform while content area blanks out).
        if (max_non_uniform >= 8 and nu <= 2) or (max_non_uniform >= 16 and nu <= max_non_uniform // 3):
            blank_whole += 1
            if len(events) < 20:
                events.append({
                    "type": "blank_whole",
                    "frame": i,
                    "t_ms": round(fr["t_ms"], 1),
                    "non_uniform": nu,
                    "prev_max": max_non_uniform,
                })

        if i >= 2:
            # 2. Whole-frame A-B-A temporal regression.
            if check_whole_aba:
                fh = fr["frame_hash"]
                if fh != distinct_frames[i - 1]["frame_hash"]:
                    for k in range(2, min(7, i + 1)):
                        if fh == distinct_frames[i - k]["frame_hash"]:
                            aba_whole += 1
                            if len(events) < 20:
                                events.append({
                                    "type": "aba_whole",
                                    "frame": i,
                                    "match_back": k,
                                    "t_ms": round(fr["t_ms"], 1),
                                })
                            break

            # 3. Large-region A-B-A regression (>= 25% of non-uniform tiles).
            th_cur = fr["tile_hashes"]
            tu_cur = fr["tile_uniform"]
            th_prev = distinct_frames[i - 1]["tile_hashes"]
            for k in range(2, min(7, i + 1)):
                th_old = distinct_frames[i - k]["tile_hashes"]
                reverted = 0
                for t in range(total_tiles):
                    if not tu_cur[t] and th_cur[t] != th_prev[t] and th_cur[t] == th_old[t]:
                        reverted += 1
                if reverted >= region_thresh:
                    aba_region += 1
                    if len(events) < 20:
                        events.append({
                            "type": "aba_region",
                            "frame": i,
                            "match_back": k,
                            "reverted_tiles": reverted,
                            "t_ms": round(fr["t_ms"], 1),
                        })
                    break

    # 4. Per-tile exact blank blink: non-uniform H -> uniform -> same non-uniform H.
    for t in range(total_tiles):
        seq = []
        for fr in distinct_frames:
            st = (fr["tile_hashes"][t], fr["tile_uniform"][t])
            if not seq or seq[-1][0] != st:
                seq.append((st, fr["t_ms"]))
        for j in range(1, len(seq) - 1):
            (h_prev, u_prev), _ = seq[j - 1]
            (_, u_mid), t_mid = seq[j]
            (h_next, u_next), t_next = seq[j + 1]
            if (not u_prev) and u_mid and (not u_next) and h_prev == h_next:
                blank_tile_exact += 1
                if len(events) < 20:
                    events.append({
                        "type": "blank_tile_exact",
                        "tile": t,
                        "t_ms": round(t_mid, 1),
                        "blank_ms": round(t_next - t_mid, 1),
                    })

    min_nu = min((f["non_uniform"] for f in distinct_frames), default=0)
    return {
        "max_non_uniform": max_non_uniform,
        "min_non_uniform": min_nu,
        "aba_whole": aba_whole,
        "aba_region": aba_region,
        "blank_whole": blank_whole,
        "blank_tile_exact": blank_tile_exact,
        "total_flickers": aba_whole + aba_region + blank_whole + blank_tile_exact,
        "events": events,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("DISPLAY", ":99"))
    ap.add_argument("--rect", required=True, help="X,Y,W,H in root window coordinates")
    ap.add_argument("--out", required=True, help="Output JSON path")
    ap.add_argument("--stop-file", default="", help="Stop when this file exists")
    ap.add_argument("--max-secs", type=float, default=15.0)
    ap.add_argument("--fps", type=float, default=60.0)
    ap.add_argument("--grid", default="8x6", help="COLSxROWS")
    ap.add_argument("--no-whole-aba", action="store_true")
    ap.add_argument("--window", default="",
                    help="X window (e.g. the Emacs frame) to read from when the "
                    "root window cannot be read (rootless Xwayland)")
    args = ap.parse_args()

    def write_result(res):
        with open(args.out, "w") as f:
            json.dump(res, f, indent=2)

    rx, ry, rw, rh = [int(v) for v in args.rect.split(",")]
    cols, rows = [int(v) for v in args.grid.split("x")]
    interval = 1.0 / max(1.0, args.fps)

    stop = False

    def handle_sig(_sig, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    x11 = load_x11()
    dpy = x11.XOpenDisplay(args.display.encode())
    if not dpy:
        msg = f"cannot open display {args.display}"
        sys.stderr.write(f"flicker-capture: {msg}\n")
        write_result({"captured_frames": 0, "distinct_frames": 0, "capture_fps": 0.0,
                      "capture_unavailable": msg})
        return 2
    x_errors = []

    def on_error(_d, e):
        # XErrorEvent: type, display, resourceid, serial, error_code, request_code
        code = ctypes.cast(e, ctypes.POINTER(ctypes.c_ubyte))
        off = ctypes.sizeof(ctypes.c_int) + 2 * ctypes.sizeof(ctypes.c_void_p) + ctypes.sizeof(ctypes.c_ulong)
        off = (off + ctypes.sizeof(ctypes.c_void_p) - 1) // ctypes.sizeof(ctypes.c_void_p) * ctypes.sizeof(ctypes.c_void_p)
        if len(x_errors) < 4:
            x_errors.append(f"error_code={code[off]} request={code[off + 1]}")
        return 0

    err_cb_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)
    err_cb = err_cb_type(on_error)
    x11.XSetErrorHandler(err_cb)
    scr = x11.XDefaultScreen(dpy)
    root = x11.XRootWindow(dpy, scr)
    sw = x11.XDisplayWidth(dpy, scr)
    sh = x11.XDisplayHeight(dpy, scr)
    rx = max(0, min(rx, sw - 1))
    ry = max(0, min(ry, sh - 1))
    rw = max(1, min(rw, sw - rx))
    rh = max(1, min(rh, sh - ry))

    ZPixmap = 2
    AllPlanes = ctypes.c_ulong(-1).value

    def probe(s):
        """Non-uniform tile count of one read of source S, or None."""
        img = x11.XGetImage(dpy, s[0], s[1], s[2], s[3], s[4], AllPlanes, ZPixmap)
        if not img:
            return None
        im = img.contents
        raw = ctypes.string_at(im.data, im.bytes_per_line * im.height)
        nu = analyze_frame(raw, im.width, im.height, im.bytes_per_line,
                           im.bits_per_pixel, cols, rows)[3]
        x11.XDestroyImage(img)
        return nu

    # Source: the root window, unless it cannot be read or reads as one
    # flat colour (rootless Xwayland) while the given window has content.
    src = (root, rx, ry, rw, rh)
    source = "root"
    root_nu = probe(src)
    win = int(args.window, 0) if args.window else 0
    if win and not root_nu:
        alt = window_source(x11, dpy, root, win, rx, ry, rw, rh)
        alt_nu = probe(alt) if alt else None
        if alt_nu is not None and (root_nu is None or alt_nu > 0):
            src, source = alt, "window"
    root_errors = list(x_errors)

    distinct = []
    captured = 0
    failed = 0
    t_start = time.monotonic()

    try:
        while not stop:
            now = time.monotonic()
            elapsed = now - t_start
            if elapsed >= args.max_secs:
                break
            if args.stop_file and os.path.exists(args.stop_file):
                break

            ximg_ptr = x11.XGetImage(dpy, src[0], src[1], src[2], src[3], src[4],
                                     AllPlanes, ZPixmap)
            if not ximg_ptr:
                failed += 1
            if ximg_ptr:
                img = ximg_ptr.contents
                size = img.bytes_per_line * img.height
                raw = ctypes.string_at(img.data, size)
                bpl = img.bytes_per_line
                bpp = img.bits_per_pixel
                w, h = img.width, img.height
                x11.XDestroyImage(ximg_ptr)

                captured += 1
                fhash, thashes, tuniform, non_uni = analyze_frame(
                    raw, w, h, bpl, bpp, cols, rows
                )
                if not distinct or distinct[-1]["frame_hash"] != fhash:
                    distinct.append({
                        "t_ms": elapsed * 1000.0,
                        "frame_hash": fhash,
                        "tile_hashes": thashes,
                        "tile_uniform": tuniform,
                        "non_uniform": non_uni,
                    })

            sleep_for = interval - (time.monotonic() - now)
            if sleep_for > 0.001:
                time.sleep(sleep_for)
    finally:
        x11.XCloseDisplay(dpy)

    dur = max(0.001, time.monotonic() - t_start)
    res = detect_flicker(distinct, cols * rows, check_whole_aba=not args.no_whole_aba)
    res["captured_frames"] = captured
    res["distinct_frames"] = len(distinct)
    res["capture_fps"] = round(captured / dur, 1)
    res["duration_s"] = round(dur, 2)
    res["rect"] = [rx, ry, rw, rh]
    res["source"] = source
    res["failed_reads"] = failed
    if captured == 0:
        res["capture_unavailable"] = (
            "XGetImage failed on the root window (%s)%s; this happens on rootless "
            "Xwayland (Wayland sessions) and some compositors" % (
                ", ".join(root_errors) or "no image",
                "" if args.window else " and no --window was given"))
    write_result(res)
    return 0


if __name__ == "__main__":
    sys.exit(main())
