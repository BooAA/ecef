;;; camera.el --- Camera tests via v4l2loopback /dev/video10 (YUYV + MJPEG) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-cam-dir
  (file-name-as-directory (expand-file-name "camera" ecef-test-out-dir)))
(make-directory ecef-test-cam-dir t)

(with-temp-file (expand-file-name "cam.html" ecef-test-cam-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Camera Test</title></head>
<body style='margin:0'>
<script>
async function countFrames(track, ms) {
  const v = document.createElement('video');
  v.muted = true; v.playsInline = true;
  v.srcObject = new MediaStream([track]);
  await v.play();
  let n = 0, w = 0, h = 0;
  const cb = (now, meta) => { n++; w = meta.width; h = meta.height; v.requestVideoFrameCallback(cb); };
  v.requestVideoFrameCallback(cb);
  await new Promise(r => setTimeout(r, ms));
  v.pause(); v.srcObject = null;
  return {frames: n, fps: +(n * 1000 / ms).toFixed(1), w: w, h: h};
}

async function getDevId() {
  let d = await navigator.mediaDevices.enumerateDevices();
  if (!d.some(x => x.kind === 'videoinput' && x.label)) {
    const s = await navigator.mediaDevices.getUserMedia({video: true});
    s.getTracks().forEach(t => t.stop());
    d = await navigator.mediaDevices.enumerateDevices();
  }
  const m = d.find(x => x.kind === 'videoinput');
  return m ? m.deviceId : undefined;
}

window.runSingle = async function(w, h) {
  window.__cam = null;
  try {
    const id = await getDevId();
    const t0 = performance.now();
    const s = await navigator.mediaDevices.getUserMedia({
      video: {deviceId: id ? {exact: id} : undefined, width: w, height: h}
    });
    const gumMs = Math.round(performance.now() - t0);
    const tr = s.getVideoTracks()[0];
    const f = await countFrames(tr, 1500);
    tr.stop();
    window.__cam = {ok: true, gumMs: gumMs, ...f};
  } catch (e) {
    window.__cam = {ok: false, err: e.name + ': ' + e.message};
  }
};

window.runConcurrent = async function() {
  // Meet case: two concurrent gUM on same device at different sizes (360p + 720p)
  window.__cam = null;
  try {
    const id = await getDevId();
    const c = id ? {exact: id} : undefined;
    const t0 = performance.now();
    const [s1, s2] = await Promise.all([
      navigator.mediaDevices.getUserMedia({video: {deviceId: c, width: 640, height: 360}}),
      navigator.mediaDevices.getUserMedia({video: {deviceId: c, width: 1280, height: 720}})
    ]);
    const gumMs = Math.round(performance.now() - t0);
    const [f1, f2] = await Promise.all([
      countFrames(s1.getVideoTracks()[0], 1500),
      countFrames(s2.getVideoTracks()[0], 1500)
    ]);
    s1.getTracks().forEach(t => t.stop());
    s2.getTracks().forEach(t => t.stop());
    window.__cam = {ok: true, gumMs: gumMs, a: f1, b: f2};
  } catch (e) {
    window.__cam = {ok: false, err: e.name + ': ' + e.message};
  }
};

window.runSequential = async function() {
  // Second gUM at different size while first is still live
  window.__cam = null;
  try {
    const id = await getDevId();
    const c = id ? {exact: id} : undefined;
    const s1 = await navigator.mediaDevices.getUserMedia({video: {deviceId: c, width: 640, height: 360}});
    const t0 = performance.now();
    const s2 = await navigator.mediaDevices.getUserMedia({video: {deviceId: c, width: 1280, height: 720}});
    const secondMs = Math.round(performance.now() - t0);
    const [f1, f2] = await Promise.all([
      countFrames(s1.getVideoTracks()[0], 1500),
      countFrames(s2.getVideoTracks()[0], 1500)
    ]);
    s1.getTracks().forEach(t => t.stop());
    s2.getTracks().forEach(t => t.stop());
    window.__cam = {ok: true, secondMs: secondMs, a: f1, b: f2};
  } catch (e) {
    window.__cam = {ok: false, err: e.name + ': ' + e.message};
  }
};

window.runRestart = async function() {
  window.__cam = null;
  const rounds = [];
  try {
    const id = await getDevId();
    const c = id ? {exact: id} : undefined;
    for (let i = 0; i < 3; i++) {
      const s = await navigator.mediaDevices.getUserMedia({video: {deviceId: c, width: 1280, height: 720}});
      const f = await countFrames(s.getVideoTracks()[0], 1000);
      s.getTracks().forEach(t => t.stop());
      rounds.push(f.frames);
    }
    window.__cam = {ok: true, rounds: rounds};
  } catch (e) {
    window.__cam = {ok: false, err: e.name + ': ' + e.message, rounds: rounds};
  }
};
</script></body></html>"))

(defun ecef-test--start-v4l2-feed (pix codec)
  "Start ffmpeg feeding /dev/video10 with PIX and CODEC."
  (let ((p (ecef-test-start-proc
            "ffmpeg" "-nostdin" "-loglevel" "error" "-re"
            "-f" "lavfi" "-i" "testsrc2=size=1280x720:rate=30"
            "-pix_fmt" pix "-c:v" codec "-f" "v4l2" "/dev/video10")))
    (push (lambda () (when (process-live-p p) (delete-process p)))
          ecef-test--cleanup-fns)
    p))

(defun ecef-test--stop-proc-clean (p)
  (when (and p (process-live-p p))
    (signal-process p 'SIGTERM)
    (let ((dl (+ (float-time) 3.0)))
      (while (and (process-live-p p) (< (float-time) dl))
        (accept-process-output p 0.05)))
    (when (process-live-p p)
      (delete-process p))))

(ecef-test-deftest
  (if (not (and (file-exists-p "/dev/video10") (file-writable-p "/dev/video10")
                (executable-find "ffmpeg")))
      (ecef-test-skip "camera-v4l2" "/dev/video10 or ffmpeg unavailable")
    (let* ((srv (ecef-test-http-start ecef-test-cam-dir))
           (url (format "http://127.0.0.1:%d/cam.html" (cdr srv)))
           (buf (ecef-test-open url 25))
           (vid (buffer-local-value 'ecef--id buf))
           (feed nil))

      (setq ecef-permission-memory nil)
      ;; Auto-grant camera permission via y-or-n-p override (persists across generator yields)
      (advice-add 'y-or-n-p :override (lambda (_p) t))
      (progn

        ;; Phase 1: YUYV feed
        (setq feed (ecef-test--start-v4l2-feed "yuyv422" "rawvideo"))
        (ecef-test-sleep 2.0)

        ;; 1. Single 720p
        (ecef-test-js vid "window.runSingle(1280, 720); 1" 0)
        (let ((r (ecef-test-await (ecef-test-js vid "window.__cam" 0) 20)))
          (ecef-test-report "cam-yuyv-single-720p"
                           (and (listp r) (eq (plist-get r :ok) t)
                                (>= (or (plist-get r :frames) 0) 15))
                           (format "res=%S" r)))

        ;; 2. Two concurrent different sizes (640x360 + 1280x720 = Meet case)
        (ecef-test-js vid "window.runConcurrent(); 1" 0)
        (let ((r (ecef-test-await (ecef-test-js vid "window.__cam" 0) 25)))
          (let ((fa (and (listp r) (plist-get (plist-get r :a) :frames)))
                (fb (and (listp r) (plist-get (plist-get r :b) :frames))))
            (ecef-test-report "cam-yuyv-concurrent-meet"
                             (and (listp r) (eq (plist-get r :ok) t)
                                  (>= (or fa 0) 15) (>= (or fb 0) 15))
                             (format "res=%S" r))))

        ;; 3. Sequential second gUM while first is live
        (ecef-test-js vid "window.runSequential(); 1" 0)
        (let ((r (ecef-test-await (ecef-test-js vid "window.__cam" 0) 25)))
          (let ((fa (and (listp r) (plist-get (plist-get r :a) :frames)))
                (fb (and (listp r) (plist-get (plist-get r :b) :frames)))
                (ms (and (listp r) (plist-get r :secondMs))))
            (ecef-test-report "cam-yuyv-sequential-while-live"
                             (and (listp r) (eq (plist-get r :ok) t)
                                  (>= (or fa 0) 15) (>= (or fb 0) 15)
                                  (< (or ms 99999) 5000))
                             (format "res=%S" r))))

        ;; 4. Stop/restart x3
        (ecef-test-js vid "window.runRestart(); 1" 0)
        (let ((r (ecef-test-await (ecef-test-js vid "window.__cam" 0) 30)))
          (let ((rounds (and (listp r) (plist-get r :rounds))))
            (ecef-test-report "cam-yuyv-stop-restart-3x"
                             (and (listp r) (eq (plist-get r :ok) t)
                                  (= (length rounds) 3)
                                  (cl-every (lambda (n) (>= n 10)) rounds))
                             (format "res=%S" r))))

        (ecef-test--stop-proc-clean feed)
        (ecef-test-sleep 0.6)

        ;; Phase 2: MJPEG feed
        (setq feed (ecef-test--start-v4l2-feed "yuvj420p" "mjpeg"))
        (ecef-test-sleep 2.0)

        (ecef-test-js vid "window.runConcurrent(); 1" 0)
        (let ((r (ecef-test-await (ecef-test-js vid "window.__cam" 0) 25)))
          (let ((fa (and (listp r) (plist-get (plist-get r :a) :frames)))
                (fb (and (listp r) (plist-get (plist-get r :b) :frames))))
            (ecef-test-report "cam-mjpeg-concurrent"
                             (and (listp r) (eq (plist-get r :ok) t)
                                  (>= (or fa 0) 15) (>= (or fb 0) 15))
                             (format "res=%S" r))))

        (ecef-test--stop-proc-clean feed)))))
