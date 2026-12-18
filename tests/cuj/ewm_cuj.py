#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Headless EWM black-box CUJ runner for both PGTK and pwayl Emacs.

Runs Wayland-applicable black-box CUJs on real headless EWM (`libewm_core.so`):
  - mouse, keys, hints (f/F/yf/gh), scroll (j/k/d/u/l/h/gg/G), IME (text-input-v3),
  - find & zoom, video pixels (PPM screenshot + video_pixels.verify_image),
  - audio (PipeWire null-sink monitor 440Hz + mute),
  - fullscreen (Esc & C-g), popups (OAuth window.close) & tab switching,
  - notifications & permissions revoke.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
import urllib.parse
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
ECEF_ROOT = HERE.parent.parent
ROOT_DIR = ECEF_ROOT.parent

def _find_cached_emacs(variant: str) -> Path:
    base = Path(os.environ.get("ECEF_EWM_EMACS_DIR") or (Path.home() / ".cache" / "ecef-test-emacs"))
    return base / variant / "bin" / "emacs"


DEFAULT_PGTK_EMACS = _find_cached_emacs("pgtk")
DEFAULT_PWAYL_EMACS = _find_cached_emacs("pwayl")


def _find_ewm_cache() -> Path | None:
    cands = [
        os.environ.get("ECEF_EWM_CACHE", ""),
        str(Path.home() / ".cache" / "ecef-test-elpa" / "ewm"),
    ]
    for c in cands:
        if c:
            p = Path(c)
            if (p / "src" / "compositor" / "target" / "debug" / "libewm_core.so").is_file():
                return p
    return None


def _find_emacs(variant: str, override: str = "") -> tuple[str, str]:
    """Return (ws_type, binary_path) for variant ('pgtk' or 'pwayl')."""
    cands = [override] if override else []
    if variant == "pgtk":
        cands += [os.environ.get("ECEF_TEST_EMACS_PGTK", ""), str(DEFAULT_PGTK_EMACS)]
    else:
        cands += [os.environ.get("ECEF_TEST_EMACS_PWAYL", ""), str(DEFAULT_PWAYL_EMACS)]
    for c in cands:
        if c and Path(c).is_file() and os.access(c, os.X_OK):
            feat = subprocess.run(
                [c, "-Q", "--batch", "--eval", "(princ system-configuration-features)"],
                capture_output=True, text=True,
            ).stdout
            if "MODULES" in feat:
                if variant == "pwayl" and "PWAYL" in feat:
                    return ("pwayl", c)
                if variant == "pgtk" and "PGTK" in feat:
                    return ("pgtk", c)
    return ("", "")


# Linux evdev keycodes for ewm-headless-key
KEY_MAP = {
    "esc": 1, "1": 2, "2": 3, "3": 4, "4": 5, "5": 6, "6": 7, "7": 8, "8": 9, "9": 10, "0": 11,
    "-": 12, "=": 13, "bs": 14, "tab": 15,
    "q": 16, "w": 17, "e": 18, "r": 19, "t": 20, "y": 21, "u": 22, "i": 23, "o": 24, "p": 25,
    "ret": 28, "ctrl": 29,
    "a": 30, "s": 31, "d": 32, "f": 33, "g": 34, "h": 35, "j": 36, "k": 37, "l": 38,
    "shift": 42,
    "z": 44, "x": 45, "c": 46, "v": 47, "b": 48, "n": 49, "m": 50,
    ";": 39, ".": 52, "/": 53, "alt": 56, "spc": 57,
}


def _video10_busy() -> str:
    """Return non-empty owner PIDs string if /dev/video10 is currently held open (fuser)."""
    if not os.path.exists("/dev/video10"):
        return "missing"
    for _ in range(15):
        r = subprocess.run(["fuser", "/dev/video10"], capture_output=True, text=True)
        pids = r.stdout.strip()
        if r.returncode != 0 or not pids:
            return ""
        time.sleep(0.2)
    r = subprocess.run(["fuser", "/dev/video10"], capture_output=True, text=True)
    return r.stdout.strip()


def _elisp_send_keys(seq: list[tuple[int, int]]) -> tuple[str, float]:
    """Return (elisp, total_secs) injecting (mod, keycode) pairs via ewm-headless-key."""
    forms = []
    t = 0.05
    for mod, kc in seq:
        if mod:
            forms.append(f"(run-at-time {t:.2f} nil (lambda () (ewm-headless-key {mod} t)))")
            t += 0.02
        forms.append(f"(run-at-time {t:.2f} nil (lambda () (ewm-headless-key {kc} t)))")
        t += 0.03
        forms.append(f"(run-at-time {t:.2f} nil (lambda () (ewm-headless-key {kc} nil)))")
        if mod:
            t += 0.02
            forms.append(f"(run-at-time {t:.2f} nil (lambda () (ewm-headless-key {mod} nil)))")
        t += 0.07
    return "(progn " + " ".join(forms) + " t)", t + 0.15


def _keys_for_text(text: str) -> list[tuple[int, int]]:
    out: list[tuple[int, int]] = []
    for ch in text:
        if ch == " ":
            out.append((0, KEY_MAP["spc"]))
        elif "A" <= ch <= "Z":
            out.append((KEY_MAP["shift"], KEY_MAP[ch.lower()]))
        elif ch == "+":
            out.append((KEY_MAP["shift"], KEY_MAP["="]))
        elif ch == "_":
            out.append((KEY_MAP["shift"], KEY_MAP["-"]))
        elif ch == ":":
            out.append((KEY_MAP["shift"], KEY_MAP[";"]))
        elif ch in KEY_MAP:
            out.append((0, KEY_MAP[ch]))
    return out


class EwmSession:
    def __init__(self, engine: str, variant: str, work_dir: Path, extra_env: dict, emacs_override: str = ""):
        self.engine = engine
        self.variant = variant
        self.work_dir = work_dir / f"ewm-{variant}"
        self.work_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(self.work_dir, 0o700)
        self.extra_env = extra_env
        self.emacs_override = emacs_override
        self.proc = None
        self.emacsclient = "emacsclient"
        self.sock_path = ""
        self.env = os.environ.copy()

    def start(self, search_tmpl: str = "") -> str | None:
        ws, em = _find_emacs(self.variant, self.emacs_override)
        if not em:
            return f"SKIP EWM-{self.variant} Emacs binary not found"
        ewm_cache = _find_ewm_cache()
        if not ewm_cache:
            return "SKIP EWM libewm_core.so not found"
        ewm_src = ewm_cache / "src"
        so = ewm_src / "compositor" / "target" / "debug" / "libewm_core.so"

        ec_cand = Path(em).parent / "emacsclient"
        self.emacsclient = str(ec_cand) if ec_cand.is_file() else (shutil.which("emacsclient") or "emacsclient")

        sock = f"cuj-ewm-{self.engine}-{self.variant}-{os.getpid()}"
        self.sock_path = str(self.work_dir / "emacs" / sock)

        self.env = os.environ.copy()
        self.env.pop("DISPLAY", None)
        self.env.pop("WAYLAND_DISPLAY", None)
        self.env.pop("XDG_SESSION_TYPE", None)
        self.env.pop("QT_IM_MODULE", None)
        self.env.pop("XMODIFIERS", None)
        self.env.pop("GTK_IM_MODULE", None)
        self.env.setdefault("PULSE_SERVER", f"unix:/run/user/{os.getuid()}/pulse/native")
        self.env.setdefault("PIPEWIRE_RUNTIME_DIR", f"/run/user/{os.getuid()}")
        self.env["XDG_RUNTIME_DIR"] = str(self.work_dir)
        home_dir = self.work_dir / "home"
        home_dir.mkdir(parents=True, exist_ok=True)
        self.env["HOME"] = str(home_dir)
        self.env["XDG_DATA_HOME"] = str(self.work_dir / "data")
        self.env["XDG_CACHE_HOME"] = str(self.work_dir / "cache")
        self.env["XDG_CONFIG_HOME"] = str(self.work_dir / "config")
        self.env["XDG_STATE_HOME"] = str(self.work_dir / "state")
        for sub in ("data", "cache", "config", "state"):
            (self.work_dir / sub).mkdir(parents=True, exist_ok=True)
        self.env["EWM_BACKEND"] = "headless"
        self.env["EWM_HEADLESS_EXIT"] = "1"
        self.env["EWM_MODULE_PATH"] = str(so)
        self.env["CUJ_ECEF_ROOT"] = str(ECEF_ROOT)
        self.env["ECEF_BACKEND"] = "wayland"
        self.env.update(self.extra_env)

        adapter = HERE / "adapters" / f"{self.engine}_adapter.el"
        log_path = self.work_dir / f"{self.engine}-{self.variant}.log"
        self.proc = subprocess.Popen(
            [em, "-Q", f"--fg-daemon={sock}",
             "-L", str(ewm_src / "lisp"), "-l", "ewm", "-l", str(adapter),
             "-f", "ewm-start-module"],
            env=self.env, stdout=open(log_path, "wb"), stderr=subprocess.STDOUT,
            start_new_session=True,
        )

        for _ in range(100):
            if self.proc.poll() is not None:
                break
            try:
                out = self.ec("(and (bound-and-true-p ewm-mode) "
                              "(seq-some (lambda (f) (memq (frame-live-p f) '(pgtk pwayl))) (frame-list)) t)", 3.0)
                if out == "t":
                    self.ec("(when-let* ((f (seq-find (lambda (x) (memq (frame-live-p x) '(pgtk pwayl))) (frame-list)))) (select-frame f))")
                    if search_tmpl:
                        self.ec(f"(cuj-adapter-set-search-url {json.dumps(search_tmpl)})")
                    return None
            except Exception:
                pass
            time.sleep(0.2)
        return f"EWM-{ws} did not become ready (see {log_path})"

    def ec(self, expr: str, timeout: float = 15.0) -> str:
        r = subprocess.run(
            [self.emacsclient, "-s", self.sock_path, "--eval", expr],
            env=self.env, capture_output=True, text=True, timeout=timeout,
        )
        return r.stdout.strip()

    def eval_el(self, expr: str, timeout: float = 15.0) -> str:
        raw = self.ec(f"(format \"%s\" {expr})", timeout=timeout)
        if raw.startswith('"') and raw.endswith('"'):
            try:
                return json.loads(raw)
            except Exception:
                return raw[1:-1]
        return raw

    def state(self) -> dict:
        raw = self.ec("(cuj-adapter-state)")
        try:
            s = json.loads(raw)
            return json.loads(s) if isinstance(s, str) else s
        except Exception:
            return {}

    def js(self, code: str, world: int = 0, timeout: float = 8.0, title_substr: str = ""):
        wrapped = (
            f"encodeURIComponent(JSON.stringify((function(){{ var __r = ({code}); "
            f"return __r === undefined ? null : __r; }})()))"
        )
        self.ec(f"(cuj-adapter-eval-js-start {json.dumps(wrapped)} {world} {json.dumps(title_substr)})")
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            raw = self.ec("(cuj-adapter-eval-js-poll)")
            try:
                s = json.loads(raw)
                obj = json.loads(s) if isinstance(s, str) else s
                if obj.get("done"):
                    res = obj.get("res")
                    if isinstance(res, str):
                        res = urllib.parse.unquote(res)
                        try:
                            val = json.loads(res)
                            if isinstance(val, str) and (
                                (val.startswith('"') and val.endswith('"'))
                                or val.startswith("[")
                                or val.startswith("{")
                                or val in ("true", "false", "null")
                                or val.replace(".", "", 1).lstrip("-").isdigit()
                            ):
                                try:
                                    return json.loads(val)
                                except Exception:
                                    return val
                            return val
                        except Exception:
                            return res
                    return res
            except Exception:
                pass
            time.sleep(0.05)
        return None

    def open_url(self, url: str, wait_title: str = "", new_buf: bool = False, timeout: float = 20.0) -> bool:
        st0 = self.state()
        if not new_buf and st0.get("buf_count", 0) >= 1:
            self.js("(window.__cujOld = 1)", timeout=2.0)
        self.ec(f"(cuj-adapter-open {json.dumps(url)} {'t' if new_buf else 'nil'})")
        is_local = url.startswith("http://127.0.0.1")
        commit_js = (
            f"!window.__cujOld && ({'location.href.includes(' + json.dumps(url) + ')' if is_local else 'true'}) "
            "&& document.readyState === 'complete'"
        )
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            st = self.state()
            matched = False
            if wait_title:
                matched = (wait_title in st.get("title", "") or wait_title in st.get("buf_name", "")) and (
                    url.startswith("about:") or url in st.get("url", "")
                )
            else:
                matched = bool(st.get("url", "") and (url.split("?")[0] in st.get("url", "") or st.get("title", "")))
            if matched and self.js(commit_js, timeout=2.0) is True:
                # Wait for 2 requestAnimationFrame ticks so Blink/Viz commits a
                # compositor frame + HitTestData before synthetic clicks run
                # (prevents cuj12 mic=idle missed click right after readyState).
                self.js(
                    "(function(){ window.__cujRafDone = false; "
                    "requestAnimationFrame(function(){ requestAnimationFrame(function(){ window.__cujRafDone = true; }); }); "
                    "return true; })()",
                    timeout=2.0,
                )
                raf_deadline = min(deadline, time.monotonic() + 2.0)
                while time.monotonic() < raf_deadline:
                    if self.js("Boolean(window.__cujRafDone)", timeout=1.0) is True:
                        break
                    time.sleep(0.05)
                return True
            time.sleep(0.12)
        return False

    def send_keys(self, seq: list[tuple[int, int]]) -> None:
        expr, wait_s = _elisp_send_keys(seq)
        self.ec(expr, timeout=15.0)
        time.sleep(wait_s)

    def send_text(self, text: str) -> None:
        self.send_keys(_keys_for_text(text))

    def click_selector(self, selector: str, title_substr: str = "") -> bool:
        """Click element via engine click command at DOM center."""
        rect = self.js(
            f"(function(){{ var e = document.querySelector({json.dumps(selector)}); "
            f"if (!e) return null; var r = e.getBoundingClientRect(); "
            f"return [Math.round(r.left + r.width/2), Math.round(r.top + r.height/2)]; }})()",
            title_substr=title_substr,
        )
        if not rect:
            return False
        if self.engine == "ecef":
            self.ec(
                f"(cuj-adapter-click-at {float(rect[0])} {float(rect[1])} {json.dumps(title_substr)})"
            )
            return True
        self.js(f"(function(){{ var e=document.querySelector({json.dumps(selector)}); if(e) e.click(); return 1; }})()",
                title_substr=title_substr)
        return True

    def screenshot_png(self, png_path: Path) -> tuple[int, int]:
        ppm_path = png_path.with_suffix(".ppm")
        self.ec(f"(when (fboundp 'ewm-headless-screenshot) (ewm-headless-screenshot {json.dumps(str(ppm_path))}))")
        if not ppm_path.exists():
            return (0, 0)
        im = Image.open(ppm_path).convert("RGB")
        im.save(png_path)
        return im.size

    def stop(self) -> None:
        if self.proc:
            try:
                self.ec("(kill-emacs)", timeout=3.0)
            except Exception:
                pass
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except Exception:
                self.proc.kill()


def run_ewm_suite(engine: str, variant: str, base: str, work_dir: Path,
                  audio, video_pixels_mod, record_audio_fn, emacs_override: str = "") -> list[dict]:
    results: list[dict] = []
    label = f"{engine}/ewm-{variant}/scale1"

    def rec(name: str, ok: bool, detail: str, dur: float):
        status = "SKIP" if detail.startswith("SKIP ") else ("PASS" if ok else "FAIL")
        print(f"[{status}] {label} {name:<24} ({dur:4.1f}s) {detail}", flush=True)
        results.append({
            "cuj": name, "engine": engine, "wm": f"ewm-{variant}",
            "hidpi": 1, "status": status, "dur": round(dur, 2), "detail": detail,
        })

    audio_env = audio.start() if hasattr(audio, "start") else {}
    sess = EwmSession(engine, variant, work_dir, audio_env, emacs_override)
    err = sess.start(search_tmpl=f"{base}/search.html?q=%s")
    if err:
        rec("ewm_startup", True, err if err.startswith("SKIP ") else f"FAIL {err}", 0.0)
        if not err.startswith("SKIP "):
            results[-1]["status"] = "FAIL"
        return results

    try:
        # 1. open_and_nav (open URL, search via o, link click, H back, L fwd, r reload)
        t0 = time.monotonic()
        ok1 = sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        nonce1 = sess.js("window.__nonce")
        # Open search via real 'o' key (poll minibuffer_active, matching other minibuffer CUJs)
        sess.send_keys([(0, KEY_MAP["o"])])
        for attempt in range(2):
            mb_ok = False
            for _ in range(12):
                if sess.state().get("minibuffer_active"):
                    mb_ok = True
                    break
                time.sleep(0.05)
            if mb_ok:
                break
            if attempt == 0:
                sess.send_keys([(0, KEY_MAP["o"])])
        sess.send_text("cujsearch")
        sess.send_keys([(0, KEY_MAP["ret"])])
        ok_search = False
        for _ in range(30):
            if "CUJ Search" in sess.state().get("title", ""):
                ok_search = (sess.js("window.__searchQuery") == "cujsearch")
                break
            time.sleep(0.15)
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        clicked = sess.click_selector("#link2")
        ok2 = False
        for _ in range(30):
            if "Page Two" in sess.state().get("title", ""):
                ok2 = True
                break
            time.sleep(0.15)
        sess.send_keys([(KEY_MAP["shift"], KEY_MAP["h"])])
        ok_back = any("Page One" in sess.state().get("title", "") or not time.sleep(0.15) for _ in range(25))
        sess.send_keys([(KEY_MAP["shift"], KEY_MAP["l"])])
        ok_fwd = any("Page Two" in sess.state().get("title", "") or not time.sleep(0.15) for _ in range(25))
        sess.send_keys([(KEY_MAP["shift"], KEY_MAP["h"])])
        for _ in range(25):
            if "Page One" in sess.state().get("title", ""):
                break
            time.sleep(0.15)
        sess.send_keys([(0, KEY_MAP["r"])])
        ok_reload = False
        for _ in range(30):
            time.sleep(0.15)
            n2 = sess.js("window.__nonce")
            if n2 and n2 != nonce1:
                ok_reload = True
                break
        rec("open_and_nav", ok1 and ok_search and clicked and ok2 and ok_back and ok_fwd and ok_reload,
            f"url={ok1} search={ok_search} click={clicked} p2={ok2} back={ok_back} fwd={ok_fwd} reload={ok_reload}",
            time.monotonic() - t0)

        # 2. mouse_menus_dropdowns
        t0 = time.monotonic()
        sess.open_url(f"{base}/menus.html", wait_title="CUJ Menus")
        sess.click_selector("#menu-btn")
        time.sleep(0.25)
        opened = sess.js("window.__menuOpen") is True
        sess.click_selector("#menu-item")
        time.sleep(0.25)
        clicks = sess.js("window.__itemClicked")
        blurs = sess.js("window.__blurs")
        rec("mouse_menus_dropdowns", opened and clicks == 1 and blurs == 0,
            f"open={opened} clicks={clicks} blurs={blurs}", time.monotonic() - t0)

        # 3. hints (f, F, y f, g h) via real evdev keys
        t0 = time.monotonic()
        def _hint_lbl(sel: str) -> str:
            js_code = f"""(function(){{
              const el = document.querySelector({json.dumps(sel)});
              if (!el) return '';
              const r = el.getBoundingClientRect();
              let best = '', bd = 1e9;
              for (const h of document.querySelectorAll('[data-ecef-hint-box] > div, div[style*="2147483647"] > div')) {{
                const hr = h.getBoundingClientRect();
                const d = Math.hypot(hr.left - r.left, hr.top - r.top);
                if (d < bd) {{ bd = d; best = (h.textContent || '').trim().toLowerCase(); }}
              }}
              return best;
            }})()"""
            for w in (0, 1):
                v = sess.js(js_code, world=w)
                if isinstance(v, str) and v:
                    return v
            return ""

        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.send_keys([(0, KEY_MAP["f"])])
        time.sleep(0.35)
        lbl1 = _hint_lbl("#link2")
        f_ok = False
        if lbl1:
            sess.send_text(lbl1)
            f_ok = any("Page Two" in sess.state().get("title", "") or not time.sleep(0.15) for _ in range(25))
        n0 = sess.state().get("buf_count", 1)
        sess.send_keys([(KEY_MAP["shift"], KEY_MAP["f"])])
        time.sleep(0.35)
        lbl2 = _hint_lbl("#back1")
        nb_ok = False
        if lbl2:
            sess.send_text(lbl2)
            nb_ok = any(sess.state().get("buf_count", 0) > n0 or not time.sleep(0.15) for _ in range(25))
            sess.send_keys([(0, KEY_MAP["x"])])
            time.sleep(0.2)
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.ec("(setq kill-ring nil)")
        sess.send_keys([(0, KEY_MAP["y"]), (0, KEY_MAP["f"])])
        time.sleep(0.35)
        lbl3 = _hint_lbl("#link2")
        yf_ok = False
        if lbl3:
            sess.send_text(lbl3)
            yf_ok = any("page2.html" in sess.state().get("kill_head", "") or not time.sleep(0.15) for _ in range(20))
        sess.open_url(f"{base}/menus.html", wait_title="CUJ Menus")
        sess.send_keys([(0, KEY_MAP["g"]), (0, KEY_MAP["h"])])
        time.sleep(0.35)
        lbl4 = _hint_lbl("#hover-btn")
        gh_ok = False
        if lbl4:
            sess.send_text(lbl4)
            gh_ok = any(sess.js("window.__hovered") is True or not time.sleep(0.15) for _ in range(20))
        rec("hints", f_ok and nb_ok and yf_ok and gh_ok,
            f"follow={f_ok}({lbl1}) newbuf={nb_ok}({lbl2}) copy={yf_ok}({lbl3}) hover={gh_ok}({lbl4})",
            time.monotonic() - t0)

        # 4. keyboard_scroll_inner
        t0 = time.monotonic()
        sess.open_url(f"{base}/scroll.html", wait_title="CUJ Scroll")
        sess.send_keys([(0, KEY_MAP["j"]), (0, KEY_MAP["j"]), (0, KEY_MAP["j"])])
        y1 = sess.js("document.getElementById('main').scrollTop") or 0
        sess.send_keys([(0, KEY_MAP["d"])])
        yd = sess.js("document.getElementById('main').scrollTop") or 0
        sess.send_keys([(0, KEY_MAP["u"])])
        yu = sess.js("document.getElementById('main').scrollTop") or 0
        sess.send_keys([(0, KEY_MAP["l"]), (0, KEY_MAP["l"])])
        x1 = sess.js("document.getElementById('main').scrollLeft") or 0
        sess.send_keys([(0, KEY_MAP["h"])])
        x2 = sess.js("document.getElementById('main').scrollLeft") or 0
        rec("keyboard_scroll_inner", (y1 > 0) and (yd > y1) and (yu < yd) and (x1 > 0) and (x2 < x1),
            f"y={y1}/d={yd}/u={yu} x={x1}->{x2}", time.monotonic() - t0)

        # 5. keys & EWM text-input-v3 IME
        t0 = time.monotonic()
        sess.open_url(f"{base}/page1.html", wait_title="CUJ Page One")
        sess.js("(function(){var i=document.getElementById('txt-in'); i.focus(); return 1;})()")
        sess.send_keys([(0, KEY_MAP["i"])])
        time.sleep(0.2)
        sess.send_text("ewm")
        time.sleep(0.2)
        v_ins = sess.js("document.getElementById('txt-in').value") or ""
        # EWM text-input-v3 preedit + commit
        im_ok = False
        ti_active = False
        for _ in range(20):
            if sess.ec("(and (bound-and-true-p ewm-text-input--client-active) t)") == "t":
                ti_active = True
                break
            time.sleep(0.15)
        if ti_active and sess.ec("(fboundp 'ewm-im-commit)") == "t":
            sess.ec('(let ((b (cuj-adapter-active-buf))) '
                    '(when b (let ((sid (buffer-local-value \'ewm-surface-id b))) '
                    '(when sid (ewm-im-preedit "zh" sid)))))')
            time.sleep(0.2)
            sess.ec('(let ((b (cuj-adapter-active-buf))) '
                    '(when b (let ((sid (buffer-local-value \'ewm-surface-id b))) '
                    '(when sid (ewm-im-commit "中文" sid)))))')
            time.sleep(0.35)
            v_ime = sess.js("document.getElementById('txt-in').value") or ""
            im_ok = ("中文" in v_ime)
        else:
            v_ime = v_ins
        sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["g"])])
        time.sleep(0.2)
        ins_after = sess.state().get("insert")
        sess.send_text("qqq")
        time.sleep(0.15)
        v_after = sess.js("document.getElementById('txt-in').value") or ""
        sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["g"])])
        rec("keys_and_ime", (v_ins == "ewm") and im_ok and (not ins_after) and (v_after == v_ime),
            f"v_ins={v_ins!r} ti={ti_active} ime={v_ime!r} ins_after={ins_after} v_after={v_after!r}", time.monotonic() - t0)

        # 6. find_and_zoom
        t0 = time.monotonic()
        sess.send_keys([(0, KEY_MAP["/"])])
        for attempt in range(2):
            mb_ok = False
            for _ in range(12):
                if sess.state().get("minibuffer_active"):
                    mb_ok = True
                    break
                time.sleep(0.05)
            if mb_ok:
                break
            if attempt == 0:
                sess.send_keys([(0, KEY_MAP["/"])])
        sess.send_text("needle")
        time.sleep(0.25)
        sess.send_keys([(0, KEY_MAP["ret"])])
        for _ in range(15):
            if not sess.state().get("minibuffer_active"):
                break
            time.sleep(0.05)
        time.sleep(0.15)
        sess.send_keys([(0, KEY_MAP["n"])])
        time.sleep(0.2)
        echo_n = sess.state().get("echo", "")
        sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["g"])])
        w0 = sess.js("window.innerWidth") or 0
        sess.send_keys([(0, KEY_MAP["z"]), (0, KEY_MAP["i"]), (0, KEY_MAP["z"]), (0, KEY_MAP["i"])])
        w1 = sess.js("window.innerWidth") or 0
        sess.send_keys([(0, KEY_MAP["="])])
        w2 = sess.js("window.innerWidth") or 0
        rec("find_and_zoom", ("2/2" in echo_n or "1/2" in echo_n or "needle" in echo_n) and (w0 > 0) and (w1 < w0) and (abs(w2 - w0) <= 5),
            f"echo={echo_n!r} innerWidth={w0}->{w1}->{w2}", time.monotonic() - t0)

        # 7. video_pixels_local (composited PPM screenshot via ewm-headless-screenshot)
        t0 = time.monotonic()
        sess.open_url(f"{base}/video.html", wait_title="CUJ Video")
        time.sleep(0.9)
        ct = sess.js("document.getElementById('v').currentTime") or 0
        p1 = sess.work_dir / "v1.png"
        p2 = sess.work_dir / "v2.png"
        sz = sess.screenshot_png(p1)
        time.sleep(0.35)
        sess.screenshot_png(p2)
        vr = sess.state().get("view_rect", [0, 0, sz[0], sz[1]])
        # view_rect in EWM has frame native-edges + inside-pixel-edges; clamp inside screenshot
        crop = (max(0, min(sz[0] - 64, int(vr[0]))), max(0, min(sz[1] - 36, int(vr[1]))),
                max(64, min(sz[0] - max(0, int(vr[0])), int(vr[2]))),
                max(36, min(sz[1] - max(0, int(vr[1])), int(vr[3])))) if sz[0] > 64 else None
        r1 = video_pixels_mod.verify_image(str(p1), rect=crop) if p1.exists() else {"ok": False}
        r2 = video_pixels_mod.verify_image(str(p2), rect=crop) if p2.exists() else {"ok": False}
        bc1, bc2 = r1.get("barcode"), r2.get("barcode")
        rec("video_pixels_local", (ct > 0.2) and bool(r1.get("ok")) and bool(r2.get("ok")) and (bc1 != bc2),
            f"ct={ct:.2f} sz={sz} bc={bc1}->{bc2} fail={r1.get('failures')}", time.monotonic() - t0)

        # 8. audio_audible_mute
        t0 = time.monotonic()
        sess.open_url(f"{base}/audio.html", wait_title="CUJ Audio")
        sess.click_selector("#play-tone")
        time.sleep(0.4)
        mon = f"{audio.out_sink}.monitor" if getattr(audio, "modules", None) else "auto_null.monitor"
        rms1, m440_1 = record_audio_fn(mon, 0.7)
        if sess.state().get("mute_supported"):
            sess.ec("(cuj-adapter-toggle-mute)")
            time.sleep(0.3)
            ml_muted = "[MUTE]" in sess.state().get("mode_line", "")
            rms2, _ = record_audio_fn(mon, 0.7)
            sess.ec("(cuj-adapter-toggle-mute)")
            rec("audio_audible_mute", rms1 > 0.02 and m440_1 > 0.02 and rms2 < rms1 * 0.25 and ml_muted,
                f"unmuted=({rms1},{m440_1}) muted=({rms2},ml={ml_muted})", time.monotonic() - t0)
        else:
            rec("audio_audible_mute", rms1 > 0.02 and m440_1 > 0.02,
                f"audible=({rms1},{m440_1}) mute=unsupported({engine})", time.monotonic() - t0)

        # 9. fullscreen_esc_cg
        t0 = time.monotonic()
        sess.open_url(f"{base}/fullscreen.html", wait_title="CUJ Fullscreen")
        sess.click_selector("#fs")
        time.sleep(0.5)
        fs1 = sess.state().get("fullscreen")
        fsp = sess.work_dir / "fs.png"
        fsz = sess.screenshot_png(fsp)
        bot_rgb = Image.open(fsp).convert("RGB").getpixel((fsz[0] // 2, fsz[1] - 10)) if fsp.exists() and fsz[1] > 20 else (0, 0, 0)
        sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["g"])])
        time.sleep(0.4)
        after_cg = sess.state().get("fullscreen")
        sess.click_selector("#fs")
        time.sleep(0.5)
        fs2 = sess.state().get("fullscreen")
        sess.send_keys([(0, KEY_MAP["esc"])])
        time.sleep(0.4)
        after_esc = sess.state().get("fullscreen")
        rec("fullscreen_esc_cg", (fs1 is True) and (after_cg is False) and (fs2 is True) and (after_esc is False),
            f"fs1={fs1} bot={bot_rgb} after_cg={after_cg} fs2={fs2} after_esc={after_esc}", time.monotonic() - t0)

        # 10. permissions_and_notifications
        t0 = time.monotonic()
        sess.ec("(cuj-adapter-clear-permissions)")
        sess.ec("(setq cuj--yn-answer nil cuj--yn-count 0 cuj--notifications nil)")
        sess.open_url(f"{base}/media.html", wait_title="CUJ Media")
        sess.click_selector("#btn-ntf")
        time.sleep(0.5)
        c1 = sess.state().get("yn_count", 0)
        sess.ec("(cuj-adapter-clear-permissions)")
        sess.ec("(setq cuj--yn-answer t)")
        sess.open_url(f"{base}/media.html?r=2", wait_title="CUJ Media")
        sess.click_selector("#btn-ntf")
        time.sleep(0.6)
        st_n = sess.state()
        c2 = st_n.get("yn_count", 0)
        nc = st_n.get("notif_count", 0)
        ntf = sess.js("window.__ntf")
        rec("permissions_notifications", (c1 >= 1 and c2 > c1 and ntf == "granted" and nc >= 1),
            f"prompts={c1}->{c2} ntf={ntf} notifs={nc}", time.monotonic() - t0)

        # 11. popups & tab_buffer_switch (composited PPM red/blue check)
        t0 = time.monotonic()
        sess.open_url(f"{base}/oauth.html", wait_title="CUJ OAuth")
        n0 = sess.state().get("buf_count", 1)
        sess.click_selector("#oauth-btn")
        pop_ok = any(sess.state().get("buf_count", 0) > n0 or not time.sleep(0.15) for _ in range(30))
        time.sleep(0.3)
        sess.click_selector("#auth-ok", title_substr="OAuth Popup")
        closed = any(sess.state().get("buf_count", 0) <= n0 or not time.sleep(0.15) for _ in range(30))
        time.sleep(0.25)
        tok = sess.js("window.__oauthToken", title_substr="CUJ OAuth")
        sess.open_url(f"{base}/tab-red.html", wait_title="Tab Red")
        pr = sess.work_dir / "red.png"
        szr = (0, 0)
        rgb_r = (0, 0, 0)
        for _ in range(10):
            szr = sess.screenshot_png(pr)
            if pr.exists() and szr[0] > 0:
                rgb_r = Image.open(pr).convert("RGB").getpixel((szr[0] // 2, szr[1] // 2))
                if rgb_r[0] > 150:
                    break
            time.sleep(0.15)
        sess.open_url(f"{base}/tab-blue.html", wait_title="Tab Blue", new_buf=True)
        pb = sess.work_dir / "blue.png"
        rgb_b = (0, 0, 0)
        for _ in range(10):
            szb = sess.screenshot_png(pb)
            if pb.exists() and szb[0] > 0:
                rgb_b = Image.open(pb).convert("RGB").getpixel((szb[0] // 2, szb[1] // 2))
                if rgb_b[2] > 150:
                    break
            time.sleep(0.15)
        sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["x"]), (0, KEY_MAP["b"])])
        for _ in range(15):
            if sess.state().get("minibuffer_active"):
                break
            time.sleep(0.1)
        sess.send_keys([(0, KEY_MAP["ret"])])
        for _ in range(20):
            if "Tab Red" in sess.state().get("title", ""):
                break
            time.sleep(0.15)
        pback = sess.work_dir / "back.png"
        rgb_back = (0, 0, 0)
        for _ in range(8):
            time.sleep(0.25)
            sz_bk = sess.screenshot_png(pback)
            if pback.exists() and sz_bk[0] > 0:
                rgb_back = Image.open(pback).convert("RGB").getpixel((sz_bk[0] // 2, sz_bk[1] // 2))
                if rgb_back[0] > 150:
                    break
        ok_pt = pop_ok and closed and (tok == "oauth-ok-777") and (rgb_r[0] > 150) and (rgb_b[2] > 150) and (rgb_back[0] > 150)
        rec("popups_and_tabs", ok_pt,
            f"popup={pop_ok}/{closed}/{tok!r} red={rgb_r} blue={rgb_b} back={rgb_back}", time.monotonic() - t0)

        # 12. pickers_select_date (driven via real EWM minibuffer + ewm-headless-key)
        t0 = time.monotonic()
        sess.ec("(setq cuj--completing-answer nil cuj--read-string-answer nil)")
        sess.open_url(f"{base}/forms.html", wait_title="CUJ Forms")
        sess.click_selector("#sel")
        mb_sel = any(sess.state().get("minibuffer_active") is True or not time.sleep(0.1) for _ in range(25))
        if mb_sel:
            sess.send_text("Beta")
            sess.send_keys([(0, KEY_MAP["ret"])])
            time.sleep(0.4)
        sel_val = sess.js("document.getElementById('sel').value")
        sess.click_selector("#dt")
        mb_dt = any(sess.state().get("minibuffer_active") is True or not time.sleep(0.1) for _ in range(20))
        if mb_dt:
            sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["a"]), (KEY_MAP["ctrl"], KEY_MAP["k"])])
            sess.send_text("2026-12-25")
            sess.send_keys([(0, KEY_MAP["ret"])])
            time.sleep(0.4)
        dt_val = sess.js("document.getElementById('dt').value")
        rec("pickers_select_date", (sel_val == "beta") and (dt_val == "2026-12-25"),
            f"select={sel_val!r} date={dt_val!r} mb=({mb_sel},{mb_dt})", time.monotonic() - t0)

        # 13. file_upload_download (driven via real EWM minibuffer + ewm-headless-key)
        t0 = time.monotonic()
        dl_dir = sess.work_dir / "downloads"
        dl_dir.mkdir(parents=True, exist_ok=True)
        sess.ec(f"(setq cuj--file-answer nil) (cuj-adapter-set-download-dir {json.dumps(str(dl_dir))})")
        up_file = sess.work_dir / "upload-me.txt"
        up_file.write_text("upload-payload\n")
        sess.open_url(f"{base}/forms.html?t=files", wait_title="CUJ Forms")
        sess.click_selector("#up")
        mb_up = any(sess.state().get("minibuffer_active") is True or not time.sleep(0.1) for _ in range(20))
        if mb_up:
            sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["a"]), (KEY_MAP["ctrl"], KEY_MAP["k"])])
            sess.send_text(str(up_file))
            sess.send_keys([(0, KEY_MAP["ret"])])
            time.sleep(0.5)
        fname = sess.js("(function(){var f=document.getElementById('up').files; return f && f[0] ? f[0].name : '';})()")
        dl_target = dl_dir / "cuj-download.txt"
        if dl_target.exists():
            dl_target.unlink()
        sess.click_selector("#dl")
        mb_dl = any(sess.state().get("minibuffer_active") is True or not time.sleep(0.1) for _ in range(25))
        if mb_dl:
            sess.send_keys([(KEY_MAP["ctrl"], KEY_MAP["a"]), (KEY_MAP["ctrl"], KEY_MAP["k"])])
            sess.send_text(str(dl_target))
            sess.send_keys([(0, KEY_MAP["ret"])])
        dl_ok = False
        for _ in range(40):
            if dl_target.exists() and "ecef-cuj-download-payload-ok" in dl_target.read_text(errors="replace"):
                dl_ok = True
                break
            time.sleep(0.15)
        rec("file_upload_download", (fname == "upload-me.txt") and dl_ok,
            f"upload={fname!r} dl_ok={dl_ok} mb=({mb_up},{mb_dl})", time.monotonic() - t0)

        # 14. mic_tone_analyser (isolated Pulse remap source)
        t0 = time.monotonic()
        if hasattr(audio, "start_mic_tone"):
            audio.start_mic_tone()
        try:
            sess.ec("(cuj-adapter-clear-permissions)")
            sess.ec("(setq cuj--yn-answer t)")
            sess.open_url(f"{base}/media.html?t=mic", wait_title="CUJ Media")
            sess.click_selector("#btn-mic")
            for _ in range(35):
                st_m = sess.js("window.__mic")
                if st_m and st_m not in ("pending", "idle"):
                    break
                time.sleep(0.15)
            st_mic = sess.js("window.__mic")
            peak = sess.js("window.__micPeak") or 0
            m440 = sess.js("window.__mic440") or 0
            rec("mic_tone_analyser", (st_mic == "ok") and (peak >= 5) and (m440 >= 100),
                f"mic={st_mic} peak={peak} bin440={m440}", time.monotonic() - t0)
        finally:
            if hasattr(audio, "stop_mic_tone"):
                audio.stop_mic_tone()

        # 15. camera_v4l2_pixels (fuser /dev/video10 guard + composited PPM pixel check)
        t0 = time.monotonic()
        busy = _video10_busy()
        if busy:
            rec("camera_v4l2_pixels", True, f"SKIP /dev/video10 unavailable ({busy})", time.monotonic() - t0)
        else:
            ff = subprocess.Popen(
                ["ffmpeg", "-nostdin", "-loglevel", "error", "-re",
                 "-f", "lavfi", "-i", "color=c=0xdc14dc:s=1280x720:r=30",
                 "-pix_fmt", "yuyv422", "-c:v", "rawvideo", "-f", "v4l2", "/dev/video10"],
                start_new_session=True,
            )
            try:
                time.sleep(1.2)
                sess.ec("(cuj-adapter-clear-permissions)")
                sess.ec("(setq cuj--yn-answer t)")
                sess.open_url(f"{base}/media.html?t=cam", wait_title="CUJ Media")
                sess.click_selector("#btn-cam")
                for _ in range(40):
                    if (sess.js("window.__camFrames") or 0) >= 5:
                        break
                    time.sleep(0.15)
                st_cam = sess.js("window.__cam")
                frames = sess.js("window.__camFrames") or 0
                camp = sess.work_dir / "cam.png"
                csz = sess.screenshot_png(camp)
                vr = sess.state().get("view_rect", [0, 0, csz[0], csz[1]])
                cx = max(0, min(csz[0] - 1, int(vr[0]) + int(vr[2]) // 2)) if csz[0] > 0 else 0
                cy = max(0, min(csz[1] - 1, int(vr[1]) + int(vr[3]) // 2)) if csz[1] > 0 else 0
                rgb = Image.open(camp).convert("RGB").getpixel((cx, cy)) if camp.exists() and csz[0] > 0 else (0, 0, 0)
                pix_ok = rgb[0] > 140 and rgb[1] < 90 and rgb[2] > 140
                rec("camera_v4l2_pixels", (st_cam == "ok") and (frames >= 5) and pix_ok,
                    f"cam={st_cam} frames={frames} center_rgb={rgb}", time.monotonic() - t0)
            finally:
                ff.terminate()
                try:
                    ff.wait(timeout=3)
                except Exception:
                    ff.kill()
                time.sleep(0.3)

    finally:
        sess.stop()
        if hasattr(audio, "stop"):
            audio.stop()
    return results
