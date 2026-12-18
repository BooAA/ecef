;;; video.el --- Local video playback and VA-API decode test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-vid-dir
  (file-name-as-directory (expand-file-name "video" ecef-test-out-dir)))
(make-directory ecef-test-vid-dir t)

(defun ecef-test-vid--timeout (secs)
  "Scale SECS timeout under sanitizer builds (`ECEF_TEST_SAN')."
  (if (let ((san (getenv "ECEF_TEST_SAN")))
        (and san (not (string-empty-p san))))
      (* secs 2.5)
    secs))

(defun ecef-test-vid--write-page (file src codec)
  "Write a minimal video test page FILE playing SRC with optional CODEC probe."
  (with-temp-file file
    (insert "<!doctype html><html><head><meta charset='utf-8'><title>Video Test</title></head>
<body style='margin:0'>
<video id='v' src='" src "' autoplay muted playsinline loop width='640' height='360'></video>
<script>
window.__v = {frames: 0, w: 0, h: 0, t: 0, maxT: 0, err: null, caps: null};
const v = document.getElementById('v');
v.addEventListener('error', () => { window.__v.err = v.error ? v.error.code : 'unknown'; });
v.addEventListener('canplay', () => { if (v.paused) v.play().catch(() => {}); });
function onFrame() {
  window.__v.frames++;
  window.__v.w = v.videoWidth;
  window.__v.h = v.videoHeight;
  window.__v.t = v.currentTime;
  if (v.currentTime > window.__v.maxT) window.__v.maxT = v.currentTime;
  v.requestVideoFrameCallback(onFrame);
}
v.requestVideoFrameCallback(onFrame);
"
            (if codec
                (concat
                 "if (navigator.mediaCapabilities) {
  navigator.mediaCapabilities.decodingInfo({
    type: 'file',
    video: { contentType: '" codec "', width: 640, height: 360, bitrate: 1000000, framerate: 30 }
  }).then(r => { window.__v.caps = {supported: !!r.supported, smooth: !!r.smooth, powerEfficient: !!r.powerEfficient}; })
    .catch(() => { window.__v.caps = {supported: false, smooth: false, powerEfficient: false}; });
}\n")
              "")
            "</script></body></html>")))

(ecef-test-vid--write-page (expand-file-name "video.html" ecef-test-vid-dir) "/clip.webm" nil)
(ecef-test-vid--write-page (expand-file-name "video-h264.html" ecef-test-vid-dir)
                          "/clip.mp4"
                          "video/mp4; codecs=\"avc1.64001f\"")

(defconst ecef-test-vid--gpu-probe-js
  "(() => {
  function walk(node) {
    let out = '';
    if (!node) return out;
    if (node.nodeType === 3) return node.textContent;
    if (node.shadowRoot) out += walk(node.shadowRoot);
    for (const c of (node.childNodes || []))
      out += walk(c) + (c.nodeType === 1 ? '\\n' : '');
    return out;
  }
  const t = walk(document.body);
  const m = t.match(/Video Decode:\\s*\\n+([^\\n]+)/);
  return {
    ready: /Video Acceleration Information/i.test(t),
    videoDecode: m ? m[1].trim() : null,
    hasH264: /Decode h264/i.test(t)
  };
})()")

(ecef-test-deftest
  (if (not (executable-find "ffmpeg"))
      (ecef-test-skip "video-playback" "ffmpeg not installed")
    (let* ((clip (expand-file-name "clip.webm" ecef-test-vid-dir))
           (gen (ecef-test-run-proc
                 "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                 "-f" "lavfi" "-i" "testsrc2=size=640x360:rate=30:duration=8"
                 "-c:v" "libvpx" "-b:v" "500k" clip)))
      (ecef-test-report "video-generate-clip" (and (eql (car gen) 0) (file-exists-p clip))
                       (format "rc=%S" (car gen)))
      (when (file-exists-p clip)
        (let* ((srv (ecef-test-http-start ecef-test-vid-dir))
               (url (format "http://127.0.0.1:%d/video.html" (cdr srv)))
               (buf (ecef-test-open url (ecef-test-vid--timeout 30)))
               (vid (buffer-local-value 'ecef--id buf)))
          (let ((ok (ecef-test-await
                     (let ((st (ecef-test-js vid "window.__v" 0)))
                       (and (listp st)
                            (or (plist-get st :err)
                                (and (>= (or (plist-get st :frames) 0) 20)
                                     (> (or (plist-get st :maxT) 0) 0.3)))
                            st))
                     (ecef-test-vid--timeout 25))))
            (let ((st (or ok (ecef-test-js vid "window.__v" 0))))
              (ecef-test-report "video-plays-frames"
                               (and (listp st) (null (plist-get st :err))
                                    (>= (or (plist-get st :frames) 0) 20)
                                    (eql (plist-get st :w) 640)
                                    (eql (plist-get st :h) 360)
                                    (> (or (plist-get st :maxT) 0) 0.3))
                               (format "state=%S" st))))
          ;; Hermetic VA-API hardware decode verification (skip only if host
          ;; lacks DRM VA-API H.264 VLD or ffmpeg lacks libx264).
          (let* ((has-vaapi
                  (and (executable-find "vainfo")
                       (file-exists-p "/dev/dri/renderD128")
                       (let ((va (ecef-test-run-proc
                                  "vainfo" "--display" "drm"
                                  "--device" "/dev/dri/renderD128")))
                         (and (eql (car va) 0)
                              (stringp (cdr va))
                              (string-match-p
                               "VAProfileH264[^\n]*VAEntrypointVLD"
                               (cdr va)))))))
            (if (not has-vaapi)
                (ecef-test-skip "video-vaapi-decode"
                               "hardware VA-API H.264 VLD not available on host")
              (let* ((h264 (expand-file-name "clip.mp4" ecef-test-vid-dir))
                     (hgen (ecef-test-run-proc
                            "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                            "-f" "lavfi" "-i" "testsrc2=size=640x360:rate=30:duration=8"
                            "-c:v" "libx264" "-pix_fmt" "yuv420p" "-profile:v" "high"
                            "-movflags" "+faststart" h264)))
                (if (not (and (eql (car hgen) 0) (file-exists-p h264)))
                    (ecef-test-skip "video-vaapi-decode"
                                   (format "ffmpeg libx264 unavailable (rc=%S)" (car hgen)))
                  ;; 1. Verify Chromium GPU process initialized VA-API H.264 decode.
                  (let* ((gbuf (ecef-test-open "chrome://gpu" (ecef-test-vid--timeout 25)))
                         (gvid (buffer-local-value 'ecef--id gbuf))
                         (ginfo (ecef-test-await
                                 (let ((g (ecef-test-js gvid ecef-test-vid--gpu-probe-js 0)))
                                   (and (listp g) (plist-get g :ready) g))
                                 (ecef-test-vid--timeout 20))))
                    (let ((g (or ginfo (ecef-test-js gvid ecef-test-vid--gpu-probe-js 0))))
                      (ecef-test-report
                       "video-vaapi-gpu-profile"
                       (and (listp g)
                            (stringp (plist-get g :videoDecode))
                            (string-match-p "Hardware accelerated" (plist-get g :videoDecode))
                            (eq (plist-get g :hasH264) t))
                       (format "gpu=%S" g))))
                  ;; 2. Verify H.264 clip plays with powerEfficient hardware decoding.
                  (let* ((hurl (format "http://127.0.0.1:%d/video-h264.html" (cdr srv)))
                         (hbuf (ecef-test-open hurl (ecef-test-vid--timeout 30)))
                         (hvid (buffer-local-value 'ecef--id hbuf))
                         (hok (ecef-test-await
                               (let ((st (ecef-test-js hvid "window.__v" 0)))
                                 (and (listp st)
                                      (or (plist-get st :err)
                                          (and (>= (or (plist-get st :frames) 0) 20)
                                               (> (or (plist-get st :maxT) 0) 0.3)
                                               (plist-get st :caps)))
                                      st))
                               (ecef-test-vid--timeout 25))))
                    (let* ((st (or hok (ecef-test-js hvid "window.__v" 0)))
                           (caps (and (listp st) (plist-get st :caps))))
                      (ecef-test-report
                       "video-vaapi-decode"
                       (and (listp st) (null (plist-get st :err))
                            (>= (or (plist-get st :frames) 0) 20)
                            (eql (plist-get st :w) 640)
                            (eql (plist-get st :h) 360)
                            (> (or (plist-get st :maxT) 0) 0.3)
                            (listp caps)
                            (eq (plist-get caps :supported) t)
                            (eq (plist-get caps :powerEfficient) t))
                       (format "state=%S" st)))))))))))))
