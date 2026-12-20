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
VaapiVideoDecoder ran and exported a safe VPP output modifier
("VPP output layout safe for X11 import (modifier 0x...)").  Verdicts: LINEAR;
FALLBACK-SAFE (driver exported an implicit layout, or the patch's safety net
disabled hardware decode); GARBAGE (never acceptable).
A second run forces an explicit tiled modifier (ECEF_VAAPI_TEST_FAKE_MODIFIER)
and asserts the safety net: software fallback, video plays, and
ECEF_EVT_DIAG reports `vaapi.hw_decode_disabled_reason`.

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
<canvas id="c" width="320" height="180" style="display:none"></canvas>
<script>
window.__checkPixels = function() {
  const v = document.getElementById('v');
  const c = document.getElementById('c');
  const ctx = c.getContext('2d', {willReadFrequently: true});
  if (!v || v.videoWidth <= 0 || v.videoHeight <= 0) {
    return {ok: false, reason: 'no_video_dims'};
  }
  ctx.drawImage(v, 0, 0, c.width, c.height);
  const d = ctx.getImageData(0, 0, c.width, c.height).data;
  function samplePatch(cx, cy) {
    let rSum = 0, gSum = 0, bSum = 0, n = 0;
    let rMin = 255, rMax = 0, gMin = 255, gMax = 0, bMin = 255, bMax = 0;
    for (let y = cy - 12; y <= cy + 12; y += 2) {
      for (let x = cx - 12; x <= cx + 12; x += 2) {
        const i = (y * c.width + x) * 4;
        const r = d[i], g = d[i+1], b = d[i+2];
        rSum += r; gSum += g; bSum += b; n++;
        if (r < rMin) rMin = r; if (r > rMax) rMax = r;
        if (g < gMin) gMin = g; if (g > gMax) gMax = g;
        if (b < bMin) bMin = b; if (b > bMax) bMax = b;
      }
    }
    return {
      r: Math.round(rSum / n), g: Math.round(gSum / n), b: Math.round(bSum / n),
      spread: Math.max(rMax - rMin, gMax - gMin, bMax - bMin)
    };
  }
  const tl = samplePatch(80, 45);
  const tr = samplePatch(240, 45);
  const bl = samplePatch(80, 135);
  const br = samplePatch(240, 135);
  const colorOk = (
    tl.r > 180 && tl.g < 80 && tl.b < 80 &&
    tr.r < 80 && tr.g > 180 && tr.b < 80 &&
    bl.r < 80 && bl.g < 80 && bl.b > 180 &&
    br.r > 180 && br.g > 180 && br.b < 80
  );
  const maxSpread = Math.max(tl.spread, tr.spread, bl.spread, br.spread);
  const stripeOk = maxSpread < 40;
  return {ok: colorOk && stripeOk, colorOk, stripeOk, maxSpread, tl, tr, bl, br};
};
</script>
</body></html>"""


def make_clip(path):
    fc = (
        "color=c=red:s=960x540:r=30:d=6[tl];"
        "color=c=lime:s=960x540:r=30:d=6[tr];"
        "color=c=blue:s=960x540:r=30:d=6[bl];"
        "color=c=yellow:s=960x540:r=30:d=6[br];"
        "[tl][tr]hstack[top];[bl][br]hstack[bot];[top][bot]vstack"
    )
    r = subprocess.run(["ffmpeg", "-nostdin", "-y", "-loglevel", "error",
                        "-filter_complex", fc, "-c:v", "libx264",
                        "-profile:v", "high", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                        path], capture_output=True, text=True)
    return r.returncode == 0


def play_once(args, tmp, url, fake_modifier, tag=None, extra_env=None):
    """Play the clip once in ecef-host with hardware decode on; return facts."""
    log_tag = tag or fake_modifier or "real"
    hostlog = os.path.join(tmp, f"host-{log_tag}.log")
    flags = ("--disable-software-rasterizer --enable-features=AcceleratedVideoDecodeLinuxGL "
             "--enable-logging=stderr "
             "--vmodule=vaapi_video_decoder=2,video_decoder_pipeline=2,vaapi_wrapper=1")
    extra_args = ["--hw-video-decode", "--log-file=" + hostlog]
    env = {"ECEF_CHROMIUM_FLAGS": flags,
           "ECEF_VAAPI_TEST_FAKE_MODIFIER": fake_modifier or ""}
    if extra_env:
        env.update(extra_env)
    cl = th.HostClient(args.host, args.display, extra_args=extra_args, extra_env=env)
    res = {}
    try:
        cl.send(th.ECEF_MSG_HELLO, 0, {"version": 1}, serial=1)
        hello = cl.wait_event(lambda e: e[0] == th.ECEF_MSG_HELLO_REPLY)[4]
        res["backend"] = hello.get("backend", "")
        if not hello.get("vaapi_requested"):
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
            "frames:q.totalVideoFrames,dropped:q.droppedVideoFrames,"
            "pixels:window.__checkPixels()});})()"),
            "world": 0}, serial=11)
        r = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_JS_RESULT and e[3] == 11)[4]
        res["play"] = json.loads(r.get("value") or "{}")
        maps = open(f"/proc/{cl.proc.pid}/maps").read()
        res["va_libs"] = sorted(set(re.findall(r"/(libva[\w.-]*\.so[\w.]*|[\w.-]*drv_video[\w.-]*)", maps)))
        cl.send(th.ECEF_CMD_DIAG, 0, {}, serial=12)
        diag = cl.wait_event(lambda e: e[0] == th.ECEF_EVT_DIAG and e[3] == 12, timeout=15)[4]
        va = diag.get("vaapi") or {}
        res["diag_disabled"] = va.get("hw_decode_disabled_reason", "")
        res["diag_path"] = va.get("decode_path", "")
        res["diag_modifier"] = va.get("vpp_modifier", "")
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
    res["argb_create"] = re.findall(r"ARGB CreateSurfaces ([^\n]*)", log_text)
    res["rejected"] = re.findall(r"VPP output: LINEAR surfaces rejected \(([^)]*)\)", log_text)
    res["safe"] = re.findall(r"VPP output layout safe for X11 import \(modifier (0x[0-9a-f]+)\)", log_text)
    res["dri3_12"] = re.findall(r"VPP output layout DRI3 1\.2 \(modifier (0x[0-9a-f]+)\)", log_text)
    res["dri3_fallback"] = re.findall(r"DRI3 1\.2 [^\n]*latching LINEAR fallback", log_text)
    res["native"] = re.findall(r"VPP output layout native \(modifier (0x[0-9a-f]+)\)", log_text)
    res["disabled"] = re.findall(r"(?:ecef-vaapi|ecef): hw decode disabled: ([^\n]*)", log_text)
    p = res.get("play", {})
    res["played"] = p.get("t", 0) > 1 and p.get("frames", 0) > 0
    res["pixels_ok"] = bool((p.get("pixels") or {}).get("ok"))
    return res


def run_dri3_pixmap_test(display, tmp):
    """Compile and run tests/vaapi/dri3_pixmap_test.cpp on DISPLAY."""
    src = os.path.join(HERE, "dri3_pixmap_test.cpp")
    if not os.path.isfile(src) or not shutil.which("g++"):
        return False, "missing dri3_pixmap_test.cpp or g++ (no silent skip allowed)"
    bin_path = os.path.join(tmp, "dri3_pixmap_test")
    bld = subprocess.run(
        ["g++", "-O2", "-std=c++20", src, "-o", bin_path, "-lxcb", "-lxcb-dri3", "-lgbm"],
        capture_output=True, text=True,
    )
    if bld.returncode != 0:
        return False, f"compile failed: {bld.stderr.strip()}"
    env = dict(os.environ, DISPLAY=display)
    r = subprocess.run([bin_path], env=env, capture_output=True, text=True, timeout=30)
    out = (r.stdout + "\n" + r.stderr).strip()
    return r.returncode == 0, out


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
            dri3_ok, dri3_out = run_dri3_pixmap_test(args.display, tmp)
            # 1. Default DRI3 >= 1.2 path
            real = play_once(args, tmp, url, None, tag="dri3-12")
            if real.get("skip"):
                print("SKIP: " + real["skip"])
                return 77
            # 2. Forced DRI3 1.0 path (proves ADR-019 LINEAR/implicit fallback unchanged)
            dri3_10 = play_once(args, tmp, url, None, tag="dri3-10",
                                extra_env={"ECEF_VAAPI_TEST_FORCE_DRI3_10": "1"})
            # 3. Forced PixmapFromBuffers failure -> latches LINEAR/implicit fallback
            #    before frame 1; playback must continue with valid pixels (never black).
            fail_fb = play_once(args, tmp, url, None, tag="dri3-fail-fb",
                                extra_env={"ECEF_VAAPI_TEST_FAIL_DRI3_MODIFIER": "1"})
            # 4. Safety net: a driver that rejects LINEAR and exports an explicit
            #    tiled layout under implicit-layout-only must fall back to SW decode.
            fake = play_once(args, tmp, url, "0x0100000000000009", tag="fake-tile4",
                             extra_env={"ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY": "1"})
        srv.shutdown()

        print(("[PASS] " if dri3_ok else "[FAIL] ") +
              f"dri3-pixmap-from-buffers: {dri3_out.splitlines()[-1] if dri3_out else ''}")

        # 1. Default DRI3 1.2 run
        mods_seen = real["dri3_12"] + real["safe"]
        if real["dri3_12"]:
            verdict = f"DRI3-1.2({real['dri3_12'][0]})"
        elif any(re.fullmatch(r"0x0+", m) for m in real["safe"]):
            verdict = "LINEAR"
        elif real["disabled"]:
            verdict = "FALLBACK-SAFE(software)"
        elif real["safe"]:
            verdict = "FALLBACK-SAFE(implicit)"
        else:
            verdict = "GARBAGE"
        ok_real = (real["played"] and real["pixels_ok"]
                   and bool(mods_seen) and bool(real["diag_path"])
                   and not real["disabled"])
        print(("[PASS] " if ok_real else "[FAIL] ") +
              f"vaapi-vpp-output: {verdict} decoder=VaapiVideoDecoder processor={real['processor']} "
              f"import={real['import']} diag_path={real['diag_path']!r} diag_mod={real['diag_modifier']!r} "
              f"va_libs={real['va_libs']} pixels_ok={real['pixels_ok']} play={real['play']} "
              f"argb_create={real['argb_create'][:1]} rejected={real['rejected'][:1]} safe={mods_seen[:1]}")

        # 2. Forced DRI3 1.0 run
        ok_10 = (dri3_10["played"] and dri3_10["pixels_ok"]
                 and bool(dri3_10["safe"])
                 and dri3_10["diag_path"] in ("hw + LINEAR", "hw + implicit"))
        print(("[PASS] " if ok_10 else "[FAIL] ") +
              f"vaapi-forced-dri3-10: diag_path={dri3_10['diag_path']!r} "
              f"diag_mod={dri3_10['diag_modifier']!r} safe={dri3_10['safe'][:1]} "
              f"pixels_ok={dri3_10['pixels_ok']}")

        # 3. Forced PixmapFromBuffers failure -> latches LINEAR/implicit fallback with valid pixels
        ok_fb = (fail_fb["played"] and fail_fb["pixels_ok"]
                 and bool(fail_fb["dri3_fallback"])
                 and "dri3-modifier-import failed" in fail_fb["diag_path"])
        print(("[PASS] " if ok_fb else "[FAIL] ") +
              f"vaapi-dri3-modifier-failure-fallback: diag_path={fail_fb['diag_path']!r} "
              f"fallback={fail_fb['dri3_fallback'][:1]} pixels_ok={fail_fb['pixels_ok']}")

        # 4. Forced Tile4 SW fallback safety net
        diag_dis_ok = bool(re.search(
            r"hw decode disabled: non-linear modifier 0x0*100000000000009",
            fake["diag_disabled"], re.IGNORECASE))
        ok_fake = (fake["played"] and fake["pixels_ok"] and bool(fake["disabled"])
                   and diag_dis_ok and fake["diag_path"] == "sw-fallback")
        print(("[PASS] " if ok_fake else "[FAIL] ") +
              f"vaapi-unsafe-layout-falls-back: disabled={fake['disabled'][:1]} "
              f"diag={fake['diag_disabled']!r} diag_path={fake['diag_path']!r} "
              f"pixels_ok={fake['pixels_ok']} play={fake['play']}")
        return 0 if (dri3_ok and ok_real and ok_10 and ok_fb and ok_fake) else 1
    finally:
        if not args.keep:
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print("kept", tmp)


if __name__ == "__main__":
    sys.exit(main())
