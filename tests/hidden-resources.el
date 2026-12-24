;;; hidden-resources.el --- Hidden/background-tab resource & freeze gate -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Audits hidden/background-tab resource usage across reparent (@xfwm4)
;; and EXWM (@exwm) modes:
;;   1. Visible baseline: visibilityState=visible, active rAF, timers, HTTP pings.
;;   2. Hidden unfrozen (before policy delay): visibilityState=hidden, rAF=0,
;;      timers and network requests throttled.
;;   3. Hidden frozen (after ECEF_FREEZE_DELAY_MS): freeze event fires, 0 timer/rAF
;;      wakeups, 0 network requests, near-0% ecef-host tree CPU and GPU process CPU.
;;   4. Resume on switch-back: visibilityState=visible, resume event fires, rAF &
;;      timers resume cleanly.
;;   5. Exemptions: audible tab and active WebRTC tab stay unfrozen while hidden
;;      past the policy delay, then freeze cleanly once audio/WebRTC stops.
;;   6. Never-shown background tab (reparent mode) starts hidden and freezes.

;;; Code:

(require 'ecef-test-lib)
(require 'json)

(defvar exwm--id)
(declare-function exwm-wm-mode "exwm" (&optional arg))
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-hr-dir
  (file-name-as-directory (expand-file-name "hidden-resources" ecef-test-out-dir)))
(make-directory ecef-test-hr-dir t)

;; 1. Local HTTP server that tracks /ping?tag=... counts on the wire.
(with-temp-file (expand-file-name "server.py" ecef-test-hr-dir)
  (insert "import http.server, json, os, sys, threading, urllib.parse
ROOT = sys.argv[1]
LOCK = threading.Lock()
COUNTS = {}

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        p = urllib.parse.urlparse(self.path)
        if p.path == '/ping':
            qs = urllib.parse.parse_qs(p.query)
            tag = (qs.get('tag') or ['default'])[0]
            with LOCK:
                COUNTS[tag] = COUNTS.get(tag, 0) + 1
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.send_header('Content-Length', '2')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(b'ok')
            return
        if p.path == '/counts':
            with LOCK:
                body = json.dumps(COUNTS).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(body)
            return
        super().do_GET()

class Server(http.server.ThreadingHTTPServer):
    allow_reuse_address = True

srv = Server(('127.0.0.1', 0), Handler)
print(f'PORT={srv.server_address[1]}', flush=True)
srv.serve_forever()
"))

;; 2. CPU sampler measuring total ecef-host tree CPU%, GPU process CPU%, renderer CPU%.
(with-temp-file (expand-file-name "cpu_probe.py" ecef-test-hr-dir)
  (insert "import os, sys, time
root = int(sys.argv[1])
dur = float(sys.argv[2])
clk = os.sysconf(os.sysconf_names['SC_CLK_TCK'])

def descendants(r):
    children = {}
    for ent in os.listdir('/proc'):
        if not ent.isdigit():
            continue
        p = int(ent)
        try:
            with open(f'/proc/{p}/stat') as f:
                s = f.read()
            rp = s.rfind(')')
            ppid = int(s[rp + 2:].split()[1])
            children.setdefault(ppid, []).append(p)
        except OSError:
            pass
    out, q = [], [r]
    while q:
        cur = q.pop()
        out.append(cur)
        q.extend(children.get(cur, ()))
    return out

def proc_role(p):
    try:
        with open(f'/proc/{p}/cmdline', 'rb') as f:
            cmd = f.read().replace(b'\\x00', b' ').decode('utf-8', 'replace')
        if '--type=gpu-process' in cmd:
            return 'gpu'
        if '--type=renderer' in cmd:
            return 'renderer'
    except OSError:
        pass
    return 'other'

def sample_ticks(pids):
    tot = gpu = ren = 0
    for p in pids:
        try:
            with open(f'/proc/{p}/stat') as f:
                s = f.read()
            rp = s.rfind(')')
            fields = s[rp + 2:].split()
            t = int(fields[11]) + int(fields[12])
            tot += t
            role = proc_role(p)
            if role == 'gpu':
                gpu += t
            elif role == 'renderer':
                ren += t
        except OSError:
            pass
    return tot, gpu, ren

pids0 = descendants(root)
a0, g0, r0 = sample_ticks(pids0)
t0 = time.monotonic()
time.sleep(dur)
dt = max(0.05, time.monotonic() - t0)
pids1 = descendants(root)
a1, g1, r1 = sample_ticks(pids1)
# Note: only count processes present in both snapshots or all positive deltas.
def pct(d):
    return max(0.0, 100.0 * d / (clk * dt))
print(f'{pct(a1 - a0):.2f} {pct(g1 - g0):.2f} {pct(r1 - r0):.2f} {len(pids1)}')
"))

;; 3. Test HTML pages.
(with-temp-file (expand-file-name "resource.html" ecef-test-hr-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HR Main</title>
<style>
  html,body{margin:0;padding:12px;font-family:sans-serif;}
  #box{width:64px;height:64px;background:#0a8;}
</style></head><body>
<div id='box'></div>
<script>
const qs = new URLSearchParams(location.search);
const TAG = qs.get('tag') || 'main';
window.__raf = 0;
window.__timers = 0;
window.__freezeCount = 0;
window.__resumeCount = 0;
window.__timersAtFreeze = 0;
window.__timersAtResume = 0;
window.__rafAtFreeze = 0;
window.__rafAtResume = 0;
window.__visLog = [document.visibilityState];

const box = document.getElementById('box');
function step() {
  window.__raf++;
  box.style.transform = 'translateX(' + (window.__raf % 80) + 'px)';
  requestAnimationFrame(step);
}
requestAnimationFrame(step);

setInterval(function() {
  window.__timers++;
  fetch('/ping?tag=' + encodeURIComponent(TAG) + '&n=' + window.__timers, {cache: 'no-store'}).catch(function(){});
}, 25);

document.addEventListener('visibilitychange', function() {
  window.__visLog.push(document.visibilityState);
});
document.addEventListener('freeze', function() {
  window.__freezeCount++;
  window.__timersAtFreeze = window.__timers;
  window.__rafAtFreeze = window.__raf;
});
document.addEventListener('resume', function() {
  window.__resumeCount++;
  window.__timersAtResume = window.__timers;
  window.__rafAtResume = window.__raf;
});
</script></body></html>"))

(with-temp-file (expand-file-name "audio.html" ecef-test-hr-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HR Audio</title>
<style>html,body{margin:0;padding:0;} button{display:block;width:200px;height:80px;}</style>
</head><body>
<button id='playbtn' onclick='window.startTone()'>Play</button>
<script>
window.__freezeCount = 0;
window.__timers = 0;
setInterval(function() { window.__timers++; }, 50);
document.addEventListener('freeze', function() { window.__freezeCount++; });
window.startTone = function() {
  if (window._ac) return;
  const ac = new (window.AudioContext || window.webkitAudioContext)();
  const osc = ac.createOscillator();
  const gain = ac.createGain();
  osc.frequency.value = 440;
  gain.gain.value = 0.25;
  osc.connect(gain);
  gain.connect(ac.destination);
  osc.start();
  window._ac = ac;
  window._osc = osc;
};
window.stopTone = function() {
  if (window._osc) { try { window._osc.stop(); } catch (e) {} window._osc = null; }
  if (window._ac) { try { window._ac.close(); } catch (e) {} window._ac = null; }
};
</script></body></html>"))

(with-temp-file (expand-file-name "webrtc.html" ecef-test-hr-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HR WebRTC</title></head>
<body><script>
window.__freezeCount = 0;
window.__rtcConnected = false;
document.addEventListener('freeze', function() { window.__freezeCount++; });
let pc1 = null, pc2 = null;
(async function() {
  pc1 = new RTCPeerConnection();
  pc2 = new RTCPeerConnection();
  const dc = pc1.createDataChannel('hr');
  dc.onopen = function() { window.__rtcConnected = true; };
  pc1.onicecandidate = function(e) { if (e.candidate) pc2.addIceCandidate(e.candidate); };
  pc2.onicecandidate = function(e) { if (e.candidate) pc1.addIceCandidate(e.candidate); };
  const off = await pc1.createOffer();
  await pc1.setLocalDescription(off);
  await pc2.setRemoteDescription(off);
  const ans = await pc2.createAnswer();
  await pc2.setLocalDescription(ans);
  await pc1.setRemoteDescription(ans);
})();
window.closeRtc = function() {
  if (pc1) { try { pc1.close(); } catch (e) {} pc1 = null; }
  if (pc2) { try { pc2.close(); } catch (e) {} pc2 = null; }
};
</script></body></html>"))

(call-process "ffmpeg" nil nil nil
              "-nostdin" "-y" "-loglevel" "error"
              "-f" "lavfi" "-i" "color=c=blue:s=160x120:r=30:d=12"
              "-f" "lavfi" "-i" "anullsrc=r=44100:cl=stereo"
              "-shortest" "-c:v" "libvpx" "-b:v" "200k" "-c:a" "libopus"
              (expand-file-name "clip.webm" ecef-test-hr-dir))

(with-temp-file (expand-file-name "muted-video.html" ecef-test-hr-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>HR Muted Video</title></head>
<body>
<video id='mv' src='/clip.webm' loop autoplay playsinline width='160' height='120'></video>
<script>
window.__freezeCount = 0;
document.addEventListener('freeze', function() { window.__freezeCount++; });
window.pauseVideo = function() {
  var v = document.getElementById('mv');
  if (v) v.pause();
};
</script></body></html>"))

(defun ecef-test-hr--get-count (port tag)
  "Fetch HTTP /ping count for TAG from server on PORT."
  ;; WHY: Emacs `url-retrieve-synchronously' runs `accept-process-output nil'
  ;; and races HTTP/1.0 EOF (`url.el' throws `'exception' -> nil when the
  ;; socket closes before the sentinel fires under parallel load), which
  ;; previously coerced silently to 0 (causing bogus negative rates).  Read
  ;; directly over a dedicated `make-network-process' socket (sub-ms, no
  ;; subprocess spawn, no `url-http' sentinel race) and signal on failure.
  (let* ((buf (generate-new-buffer " *hr-count*"))
         (proc (make-network-process
                :name "hr-count" :buffer buf
                :host "127.0.0.1" :service port
                :coding 'binary :noquery t :sentinel #'ignore))
         (deadline (+ (float-time) 5.0)))
    (unwind-protect
        (progn
          (process-send-string
           proc "GET /counts HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.05))
          (while (accept-process-output proc 0 1))
          (with-current-buffer buf
            (goto-char (point-min))
            (unless (re-search-forward "\r?\n\r?\n" nil t)
              (error "ecef-test-hr--get-count: missing headers (port=%d tag=%s raw=%S)"
                     port tag (buffer-string)))
            (let* ((body (buffer-substring-no-properties (point) (point-max)))
                   (tbl (json-parse-string body :object-type 'alist)))
              (or (alist-get (intern tag) tbl) 0))))
      (when (process-live-p proc) (delete-process proc))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(defun ecef-test-hr--paired-buf (vid)
  "Return the paired `exwm-mode' buffer for view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'exwm-mode)
                (bound-and-true-p ecef-page-mode)
                (integerp (bound-and-true-p exwm--id))))
         b)))

(defmacro ecef-test-hr--open (url title is-exwm)
  "Open URL and wait until TITLE loads; return buffer (EXWM-paired if IS-EXWM)."
  (let ((st (make-symbol "st"))
        (vid (make-symbol "vid"))
        (buf (make-symbol "buf")))
    `(let* ((,st (ecef-new ,url))
            (,vid (buffer-local-value 'ecef--id ,st))
            (,buf (if ,is-exwm
                      (ecef-test-await (ecef-test-hr--paired-buf ,vid) 20)
                    ,st)))
       (when (buffer-live-p ,buf)
         (ecef-test-await (equal (buffer-local-value 'ecef--title ,buf) ,title) 15)
         (switch-to-buffer ,buf)
         (redisplay t))
       ,buf)))

(ecef-test-deftest
  (let* ((is-exwm (equal (getenv "ECEF_TEST_EXWM") "1"))
         (real-host ecef-host-program)
         (fast-host (expand-file-name "fast-freeze-host.sh" ecef-test-hr-dir))
         (srv-out (expand-file-name "server.log" ecef-test-hr-dir))
         (srv-proc nil)
         (port nil))
    (when is-exwm
      (setq ecef-embed-mode 'toplevel))
    (with-temp-file fast-host
      (insert (format "#!/bin/sh\nexport ECEF_FREEZE_DELAY_MS=2000\nexec %s \"$@\"\n"
                      (shell-quote-argument real-host))))
    (set-file-modes fast-host #o755)
    (setq ecef-host-program fast-host)

    (setq srv-proc
          (start-process "hr-http" (generate-new-buffer " *hr-http*")
                         "python3" (expand-file-name "server.py" ecef-test-hr-dir)
                         ecef-test-hr-dir))
    (push (lambda () (when (process-live-p srv-proc) (delete-process srv-proc)))
          ecef-test--cleanup-fns)
    (setq port
          (ecef-test-await
           (when (buffer-live-p (process-buffer srv-proc))
             (with-current-buffer (process-buffer srv-proc)
               (goto-char (point-min))
               (when (re-search-forward "^PORT=\\([0-9]+\\)" nil t)
                 (string-to-number (match-string 1)))))
           8))
    (ignore srv-out)

    (if (not port)
        (ecef-test-report "hr-http-server" nil "HTTP server failed to start")
      (let* ((base (format "http://127.0.0.1:%d" port))
             (main-url (concat base "/resource.html?tag=main"))
             (bg-url (concat base "/resource.html?tag=bg"))
             (aud-url (concat base "/audio.html"))
             (rtc-url (concat base "/webrtc.html"))
             (mv-url (concat base "/muted-video.html"))
             (buf (ecef-test-hr--open main-url "HR Main" is-exwm))
             (vid (buffer-local-value 'ecef--id buf))
             (scratch (get-buffer-create "*scratch*")))
        (unless is-exwm
          (ecef-test-await-geom (buffer-local-value 'ecef--xid buf) (selected-window) 8))

        ;; 1. Visible baseline: visibilityState=visible, active rAF, timers, HTTP pings
        (let ((vis (ecef-test-js vid "document.visibilityState" 0))
              (r0 (ecef-test-js vid "window.__raf" 0))
              (t0-js (ecef-test-js vid "window.__timers" 0))
              (n0 (ecef-test-hr--get-count port "main"))
              (ts0 (float-time)))
          (ecef-test-sleep 0.75)
          (let* ((dt (max 0.1 (- (float-time) ts0)))
                 (r1 (ecef-test-js vid "window.__raf" 0))
                 (t1-js (ecef-test-js vid "window.__timers" 0))
                 (n1 (ecef-test-hr--get-count port "main"))
                 (fc (ecef-test-js vid "window.__freezeCount" 0))
                 (raf-hz (/ (- r1 r0) dt))
                 (tmr-hz (/ (- t1-js t0-js) dt))
                 (net-hz (/ (- n1 n0) dt)))
            (ecef-test-report "hr-visible-baseline"
                             (and (equal vis "visible")
                                  (>= raf-hz 15.0)
                                  (>= tmr-hz 15.0)
                                  (>= net-hz 10.0)
                                  (eql fc 0))
                             (format "vis=%S raf=%.1f/s tmr=%.1f/s net=%.1f/s fc=%S"
                                     vis raf-hz tmr-hz net-hz fc))))

        ;; 2. Hidden unfrozen (0.2s..1.3s < 2.0s freeze delay): hidden, rAF=0, timers & HTTP throttled
        (switch-to-buffer scratch)
        (redisplay t)
        (ecef-test-sleep 0.25)
        (let ((r0 (ecef-test-js vid "window.__raf" 0))
              (t0-js (ecef-test-js vid "window.__timers" 0))
              (n0 (ecef-test-hr--get-count port "main"))
              (ts0 (float-time)))
          (ecef-test-sleep 1.0)
          (let* ((dt (max 0.1 (- (float-time) ts0)))
                 (r1 (ecef-test-js vid "window.__raf" 0))
                 (t1-js (ecef-test-js vid "window.__timers" 0))
                 (n1 (ecef-test-hr--get-count port "main"))
                 (vis (ecef-test-js vid "document.visibilityState" 0))
                 (fc (ecef-test-js vid "window.__freezeCount" 0))
                 (raf-d (- r1 r0))
                 (tmr-hz (/ (- t1-js t0-js) dt))
                 (net-hz (/ (- n1 n0) dt)))
            (ecef-test-report "hr-hidden-unfrozen-throttled"
                             (and (equal vis "hidden")
                                  (eql raf-d 0)
                                  (<= tmr-hz 4.0)
                                  (<= net-hz 4.0)
                                  (eql fc 0))
                             (format "vis=%S raf_d=%d tmr=%.1f/s net=%.1f/s fc=%S"
                                     vis raf-d tmr-hz net-hz fc))))

        ;; 3. Past 2.0s freeze delay: 0 network requests, near-0% host tree + GPU CPU, frozen state
        (ecef-test-sleep 1.3) ;; total hidden > 2.55s > 2.0s freeze delay
        (let* ((host-pid (plist-get (ecef-module-stats) :host-pid))
               (n0 (ecef-test-hr--get-count port "main"))
               (probe (ecef-test-run-proc
                       "python3" (expand-file-name "cpu_probe.py" ecef-test-hr-dir)
                       (number-to-string host-pid) "1.5"))
               (n1 (ecef-test-hr--get-count port "main"))
               (parts (split-string (string-trim (cdr probe))))
               (cpu-tot (string-to-number (or (nth 0 parts) "999")))
               (cpu-gpu (string-to-number (or (nth 1 parts) "999")))
               (cpu-ren (string-to-number (or (nth 2 parts) "999")))
               (net-d (- n1 n0)))
          (ecef-test-report "hr-hidden-frozen-idle-resources"
                           (and (= (car probe) 0)
                                (= net-d 0)
                                (< cpu-tot 8.0)
                                (< cpu-gpu 3.0))
                           (format "net_d=%d total_cpu=%.2f%% gpu_cpu=%.2f%% ren_cpu=%.2f%%"
                                   net-d cpu-tot cpu-gpu cpu-ren)))

        ;; 4. Switch back -> verify freeze & resume fired, 0 ticks while frozen, and activity resumes
        (switch-to-buffer buf)
        (redisplay t)
        (ecef-test-sleep 0.2)
        (let ((fc (ecef-test-js vid "window.__freezeCount" 0))
              (rc (ecef-test-js vid "window.__resumeCount" 0))
              (vis (ecef-test-js vid "document.visibilityState" 0))
              (tf (ecef-test-js vid "window.__timersAtFreeze" 0))
              (tr (ecef-test-js vid "window.__timersAtResume" 0))
              (rf (ecef-test-js vid "window.__rafAtFreeze" 0))
              (rr (ecef-test-js vid "window.__rafAtResume" 0)))
          (ecef-test-sleep 0.45)
          (let ((t-after (ecef-test-js vid "window.__timers" 0))
                (r-after (ecef-test-js vid "window.__raf" 0)))
            (ecef-test-report "hr-frozen-and-resume-clean"
                             (and (integerp fc) (>= fc 1)
                                  (integerp rc) (>= rc 1)
                                  (equal vis "visible")
                                  (<= (- tr tf) 1)
                                  (= (- rr rf) 0)
                                  (> t-after (+ tr 3))
                                  (> r-after (+ rr 3)))
                             (format "fc=%S rc=%S vis=%S frozen_dt=%S frozen_dr=%S resumed_dt=%S"
                                     fc rc vis (- tr tf) (- rr rf) (- t-after tr)))))
        (with-current-buffer buf (ecef-close))

        ;; 5. Exemptions (Audible + WebRTC) & never-shown background tab tested concurrently
        (let* ((aud-buf (ecef-test-hr--open aud-url "HR Audio" is-exwm))
               (aud-vid (buffer-local-value 'ecef--id aud-buf)))
          (unless is-exwm
            (ecef-test-await-geom (buffer-local-value 'ecef--xid aud-buf) (selected-window) 8))
          (ecef-test-sleep 0.15)
          (ecef--send aud-vid ecef--cmd-click (list :x 60.0 :y 30.0))
          (let ((aud-on (ecef-test-await (buffer-local-value 'ecef--audible aud-buf) 8))
                (rtc-buf (ecef-test-hr--open rtc-url "HR WebRTC" is-exwm))
                (rtc-vid (and t nil))
                (mv-buf (ecef-test-hr--open mv-url "HR Muted Video" is-exwm))
                (mv-vid nil)
                (mv-t0 nil)
                (bg-buf nil)
                (bg-vid nil))
            (setq rtc-vid (buffer-local-value 'ecef--id rtc-buf)
                  mv-vid (buffer-local-value 'ecef--id mv-buf))
            (with-current-buffer mv-buf
              (unless ecef--muted
                (ecef-toggle-mute)))
            (ecef-test-await (eq (ecef-test-js rtc-vid "window.__rtcConnected" 0) t) 8)
            (ecef-test-await (let ((ct (ecef-test-js mv-vid "document.getElementById('mv').currentTime" 0)))
                               (and (numberp ct) (> ct 0.1)))
                             8)
            (setq mv-t0 (ecef-test-js mv-vid "document.getElementById('mv').currentTime" 0))
            (unless is-exwm
              ;; Open a reparent background tab without ever displaying it in a window.
              (setq bg-buf (save-window-excursion (ecef-new bg-url)))
              (setq bg-vid (buffer-local-value 'ecef--id bg-buf))
              (ecef-test-await (equal (buffer-local-value 'ecef--title bg-buf) "HR Main") 10))
            ;; Hide all buffers past the 2.0s freeze delay
            (switch-to-buffer scratch)
            (redisplay t)
            (ecef-test-sleep 2.6)
            ;; Verify audible, muted video & WebRTC stayed exempt (freezeCount = 0)
            (switch-to-buffer mv-buf)
            (redisplay t)
            (ecef-test-sleep 0.15)
            (let ((mv-fc (ecef-test-js mv-vid "window.__freezeCount" 0))
                  (mv-t1 (ecef-test-js mv-vid "document.getElementById('mv').currentTime" 0))
                  (mv-paused (ecef-test-js mv-vid "document.getElementById('mv').paused" 0)))
              (ecef-test-report "hr-muted-video-exempt-while-playing"
                               (and (eql mv-fc 0) (not mv-paused)
                                    (numberp mv-t0) (numberp mv-t1)
                                    (> mv-t1 (+ mv-t0 1.0)))
                               (format "fc=%S paused=%S ct=%.2f->%.2f" mv-fc mv-paused
                                       (or mv-t0 0.0) (or mv-t1 0.0))))
            (switch-to-buffer aud-buf)
            (redisplay t)
            (ecef-test-sleep 0.15)
            (let ((aud-fc (ecef-test-js aud-vid "window.__freezeCount" 0))
                  (aud-still (buffer-local-value 'ecef--audible aud-buf)))
              (ecef-test-report "hr-audible-exempt-while-playing"
                               (and aud-on aud-still (eql aud-fc 0))
                               (format "aud_on=%S still=%S fc=%S" aud-on aud-still aud-fc)))
            (switch-to-buffer rtc-buf)
            (redisplay t)
            (ecef-test-sleep 0.15)
            (let ((rtc-fc (ecef-test-js rtc-vid "window.__freezeCount" 0)))
              (ecef-test-report "hr-webrtc-exempt-while-active"
                               (eql rtc-fc 0)
                               (format "fc=%S" rtc-fc)))
            (when (buffer-live-p bg-buf)
              (switch-to-buffer bg-buf)
              (redisplay t)
              (ecef-test-sleep 0.15)
              (let ((bg-fc (ecef-test-js bg-vid "window.__freezeCount" 0))
                    (bg-vislog (ecef-test-js bg-vid "window.__visLog" 0)))
                (ecef-test-report "hr-background-never-shown-freezes"
                                 (and (integerp bg-fc) (>= bg-fc 1)
                                      (equal (car bg-vislog) "hidden"))
                                 (format "fc=%S visLog=%S" bg-fc bg-vislog)))
              (with-current-buffer bg-buf (ecef-close)))

            ;; Now stop audio, pause muted video & close WebRTC, hide past 2.0s, and verify all freeze!
            (ecef-test-js aud-vid "window.stopTone(); 1" 0)
            (ecef-test-js mv-vid "window.pauseVideo(); 1" 0)
            (ecef-test-js rtc-vid "window.closeRtc(); 1" 0)
            (ecef-test-await (not (buffer-local-value 'ecef--audible aud-buf)) 6)
            (switch-to-buffer scratch)
            (redisplay t)
            (ecef-test-sleep 2.6)
            (switch-to-buffer mv-buf)
            (redisplay t)
            (ecef-test-sleep 0.15)
            (let ((mv-fc2 (ecef-test-js mv-vid "window.__freezeCount" 0)))
              (ecef-test-report "hr-muted-video-freezes-after-pause"
                               (and (integerp mv-fc2) (>= mv-fc2 1))
                               (format "fc=%S" mv-fc2)))
            (switch-to-buffer aud-buf)
            (redisplay t)
            (ecef-test-sleep 0.15)
            (let ((aud-fc2 (ecef-test-js aud-vid "window.__freezeCount" 0)))
              (ecef-test-report "hr-audible-freezes-after-stop"
                               (and (integerp aud-fc2) (>= aud-fc2 1))
                               (format "fc=%S" aud-fc2)))
            (switch-to-buffer rtc-buf)
            (redisplay t)
            (ecef-test-sleep 0.15)
            (let ((rtc-fc2 (ecef-test-js rtc-vid "window.__freezeCount" 0)))
              (ecef-test-report "hr-webrtc-freezes-after-close"
                               (and (integerp rtc-fc2) (>= rtc-fc2 1))
                               (format "fc=%S" rtc-fc2)))
            (with-current-buffer mv-buf (ecef-close))
            (with-current-buffer aud-buf (ecef-close))
            (with-current-buffer rtc-buf (ecef-close))))))))

;;; hidden-resources.el ends here