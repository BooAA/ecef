#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression test: VA-API VPP output surfaces must be requested LINEAR.

ecef's Chromium VA-API VPP patch
creates the ARGB surfaces that VPP writes decoded video into with
VASurfaceAttribDRMFormatModifiers = {DRM_FORMAT_MOD_LINEAR}, because on the
X11/GLX path they reach the X server via DRI3 PixmapFromBuffer without a DRM
modifier.  A tiled layout there is only correct by luck (it is on AMD, it is
not on Intel Tile4/CCS), so a pixel test on AMD cannot catch a regression;
this test asserts the allocation itself, on every GPU.

It plays a 1920x1080 H.264 clip in ecef-host with hardware decode enabled
(--hw-video-decode) and Chromium logging into the host log, then checks that
VaapiVideoDecoder ran and the patched VaapiWrapper created LINEAR VPP output
surfaces ("VPP output: N LINEAR WxH surfaces").  Verdicts: LINEAR;
FALLBACK-SAFE (driver rejected LINEAR but exported an implicit layout, or the
patch's safety net disabled hardware decode); GARBAGE (never acceptable).
A second run forces an explicit tiled modifier (ECEF_VAAPI_TEST_FAKE_MODIFIER)
and asserts the safety net: software fallback, video plays, and
ECEF_EVT_DIAG reports "hw_decode_disabled".

Exit 0 = pass, 1 = fail, 77 = skipped (no VA-API driver / no H.264 encoder).

  tests/vaapi/vaapi_modifier_test.py [--display :176] [--host build/host/ecef-host]
"""
import argparse
import functools
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ECEF_ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(ECEF_ROOT, "host", "test"))
sys.path.insert(0, os.path.join(ECEF_ROOT, "tests"))
import gpu_x  # noqa: E402
import test_host as th  # noqa: E402

PAGE = """<!doctype html><html><head><meta charset="utf-8"><title>v</title></head>
<body style="margin:0;background:#000">
<video id="v" src="clip.mp4" muted loop playsinline style="width:960px;height:540px"></video>
</body></html>"""


def make_clip(path):
    r = subprocess.run(["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-f", "lavfi",
                        "-i", "testsrc2=size=1920x1080:rate=30:duration=6", "-c:v", "libx264",
                        "-profile:v", "high", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                        path], capture_output=True, text=True)
    return r.returncode == 0


def play_once(args, tmp, url, fake_modifier):
    """Play the clip once in ecef-host with hardware decode on; return facts."""
    hostlog = os.path.join(tmp, f"host-{fake_modifier or 'real'}.log")
    flags = ("--disable-software-rasterizer --enable-features=AcceleratedVideoDecodeLinuxGL "
             "--enable-logging=stderr "
             "--vmodule=vaapi_video_decoder=2,video_decoder_pipeline=2,vaapi_wrapper=1")
    extra_args = ["--hw-video-decode", "--log-file=" + hostlog]
    if fake_modifier == "DISABLE_HWDEC":
        flags = ("--disable-software-rasterizer --disable-accelerated-video-decode "
                 "--disable-features=AcceleratedVideoDecodeLinuxGL "
                 "--enable-logging=stderr "
                 "--vmodule=vaapi_video_decoder=2,video_decoder_pipeline=2,vaapi_wrapper=1")
        extra_args = ["--log-file=" + hostlog]
    env = {"ECEF_CHROMIUM_FLAGS": flags,
           "ECEF_VAAPI_TEST_FAKE_MODIFIER": fake_modifier or ""}
    cl = th.HostClient(args.host, args.display, extra_args=extra_args, extra_env=env)
    res = {}
    try:
        cl.send(th.ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        hello = cl.wait_event(lambda e: e[0] == th.ECEF_MSG_HELLO_REPLY)[4]
        res["backend"] = hello.get("backend", "")
        if fake_modifier != "DISABLE_HWDEC" and not hello.get("vaapi_requested"):
            return {"skip": f"hardware decode not requested by this host build: {hello}"}
        cl.send(th.ECEF_CMD_CREATE_VIEW, 1, {"url": url, "toplevel": True})
        cl.wait_event(lambda e: e[0] == th.ECEF_EVT_LOAD_STATE and e[2] == 1
                      and e[4].get("state") == "succeeded", timeout=30)
        cl.send(th.ECEF_CMD_EXEC_JS, 1, {"code": "document.getElementById('v').play(); 1",
                                        "world": 0}, serial=10)
        time.sleep(5)
        cl.send(th.ECEF_CMD_EXEC_JS, 1, {"code": (
            "(()=>{const v=document.getElementById('v');const q=v.getVideoPlaybackQuality();"
            "return JSON.stringify({t:v.currentTime,w:v.videoWidth,h:v.videoHeight,"
            "frames:q.totalVideoFrames,dropped:q.droppedVideoFrames});})()"),
            "world": 0}, serial=11)
        r = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_JS_RESULT and e[3] == 11)[4]
        res["play"] = json.loads(r.get("value") or "{}")
        maps = open(f"/proc/{cl.proc.pid}/maps").read()
        res["va_libs"] = sorted(set(re.findall(r"/(libva[\w.-]*\.so[\w.]*|[\w.-]*drv_video[\w.-]*)", maps)))
        cl.send(th.ECEF_CMD_DIAG, 0, {}, serial=12)
        diag = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_DIAG and e[3] == 12, timeout=15)[4]
        res["diag_disabled"] = diag.get("hw_decode_disabled", "")
        cl.send(th.ECEF_MSG_SHUTDOWN, 0, {})
        cl.proc.wait(timeout=10)
    finally:
        cl.close()
    log_text = open(hostlog, errors="replace").read() if os.path.exists(hostlog) else ""
    res["has_vaapi_decoder"] = "VaapiVideoDecoder()" in log_text
    if fake_modifier is None and not res["has_vaapi_decoder"]:
        return {"skip": f"Chromium did not use VaapiVideoDecoder (no VA-API H.264 decode); play={res.get('play')}"}
    res["processor"] = re.findall(r"ImageProcessor is created: (\w+)", log_text)
    res["import"] = sorted(set(re.findall(r"Native Pixmap Support Type: (\w+)", log_text)))
    res["linear"] = re.findall(r"VPP output: (\d+) LINEAR (\d+x\d+) surfaces", log_text)
    res["rejected"] = re.findall(r"VPP output: LINEAR surfaces rejected \(([^)]*)\)", log_text)
    res["safe"] = re.findall(r"VPP output layout safe for X11 import \(modifier (0x[0-9a-f]+)\)", log_text)
    res["disabled"] = re.findall(r"ecef: hw decode disabled: ([^\n]*)", log_text)
    p = res.get("play", {})
    res["played"] = p.get("t", 0) > 1 and p.get("frames", 0) > 0
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--display", default=os.environ.get("ECEF_TEST_DISPLAY", ":176"))
    ap.add_argument("--host", default=os.path.join(ECEF_ROOT, "build", "host", "ecef-host"))
    ap.add_argument("--keep", action="store_true")
    args = ap.parse_args()
    lo = int(args.display[1:])
    if not any(a <= lo <= b for a, b in gpu_x.ALLOWED_DISPLAY_RANGES):
        gpu_x.ALLOWED_DISPLAY_RANGES = gpu_x.ALLOWED_DISPLAY_RANGES + ((lo, lo),)
    tmp = tempfile.mkdtemp(prefix="ecef-vaapi-mod-")
    try:
        if not shutil.which("ffmpeg") or not make_clip(os.path.join(tmp, "clip.mp4")):
            print("SKIP: cannot encode an H.264 test clip (ffmpeg/libx264)")
            return 77
        with open(os.path.join(tmp, "v.html"), "w") as f:
            f.write(PAGE)
        handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=tmp)
        handler.log_message = lambda *a: None
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{srv.server_address[1]}/v.html"
        with gpu_x.GpuX(args.display, "1280x900"):
            real = play_once(args, tmp, url, None)
            if real.get("skip"):
                print("SKIP: " + real["skip"])
                return 77
            if real.get("backend") == "cef":
                sw = play_once(args, tmp, url, "DISABLE_HWDEC")
                srv.shutdown()
                ok_real = real["played"] and real["has_vaapi_decoder"]
                ok_sw = sw["played"] and not sw["has_vaapi_decoder"]
                print(("[PASS] " if ok_real else "[FAIL] ") +
                      f"vaapi-cef-hwdec: decoder=VaapiVideoDecoder processor={real['processor']} "
                      f"play={real['play']}")
                print(("[PASS] " if ok_sw else "[FAIL] ") +
                      f"vaapi-cef-sw-fallback: has_vaapi={sw['has_vaapi_decoder']} play={sw['play']}")
                return 0 if ok_real and ok_sw else 1
            # Safety net: a driver that rejects LINEAR and exports an explicit
            # tiled layout must make the host fall back to software decoding.
            fake = play_once(args, tmp, url, "0x0100000000000009")  # I915_FORMAT_MOD_4_TILED
        srv.shutdown()
        # Real run classification: LINEAR / FALLBACK-SAFE (implicit layout,
        # or hw decode turned off) / GARBAGE (unsafe layout still displayed).
        if real["linear"]:
            verdict = "LINEAR"
        elif real["disabled"]:
            verdict = "FALLBACK-SAFE(software)"
        elif real["safe"]:
            verdict = "FALLBACK-SAFE(implicit)"
        else:
            verdict = "GARBAGE"
        ok_real = real["played"] and verdict != "GARBAGE"
        print(("[PASS] " if ok_real else "[FAIL] ") +
              f"vaapi-vpp-output: {verdict} decoder=VaapiVideoDecoder processor={real['processor']} "
              f"import={real['import']} va_libs={real['va_libs']} play={real['play']} "
              f"linear={real['linear'][:2]} rejected={real['rejected'][:1]} safe={real['safe'][:1]}")
        ok_fake = fake["played"] and bool(fake["disabled"]) and bool(fake["diag_disabled"])
        print(("[PASS] " if ok_fake else "[FAIL] ") +
              f"vaapi-unsafe-layout-falls-back: disabled={fake['disabled'][:1]} "
              f"diag={fake['diag_disabled']!r} play={fake['play']}")
        return 0 if ok_real and ok_fake else 1
    finally:
        if not args.keep:
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print("kept", tmp)


if __name__ == "__main__":
    sys.exit(main())
