;;; hwdec-mse.el --- YouTube-style MSE VP9 playback and MediaCapabilities test -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; MSE VP9 + MediaCapabilities hardware decode checks:
;; - Queries navigator.mediaCapabilities.decodingInfo + MediaSource.isTypeSupported
;;   for H.264, HEVC, VP9, AV1.
;; - Plays a local ffmpeg-generated VP9 WebM clip through a MediaSource
;;   SourceBuffer (`video/webm; codecs="vp9"') over HTTP (hwdec-mse-vp9).

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-hw-dir
  (file-name-as-directory (expand-file-name "hwdec-mse" ecef-test-out-dir)))
(make-directory ecef-test-hw-dir t)

(with-temp-file (expand-file-name "mse.html" ecef-test-hw-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>MSE VP9</title></head>
<body style='margin:0'><video id='v' muted autoplay playsinline width='640' height='360'></video></body></html>"))

(defconst ecef-test-hw-caps-js
  "(() => {
  window.__caps = null;
  const t = {
    avc1: 'video/mp4; codecs=\"avc1.640028\"',
    hevc: 'video/mp4; codecs=\"hvc1.1.6.L93.B0\"',
    vp9: 'video/webm; codecs=\"vp09.00.10.08\"',
    av1: 'video/mp4; codecs=\"av01.0.05M.08\"'
  };
  Promise.all(Object.entries(t).map(([k, c]) =>
    navigator.mediaCapabilities.decodingInfo({
      type: 'media-source',
      video: {contentType: c, width: 1280, height: 720, bitrate: 2e6, framerate: 30}
    }).then(r => [k, !!r.supported, !!r.powerEfficient, MediaSource.isTypeSupported(c)])
      .catch(() => [k, false, false, MediaSource.isTypeSupported(c)])))
  .then(r => { window.__caps = r; }, e => { window.__caps = String(e); });
  return 1;
})()")

(defconst ecef-test-hw-mse-js
  "(() => {
  window.__mse = 'start';
  const ms = new MediaSource();
  const v = document.getElementById('v');
  v.src = URL.createObjectURL(ms);
  ms.addEventListener('sourceopen', async () => {
    try {
      const sb = ms.addSourceBuffer('video/webm; codecs=\"vp9\"');
      sb.addEventListener('updateend', () => {
        if (ms.readyState === 'open') ms.endOfStream();
        v.play().catch(() => {});
        window.__mse = 'appended';
      });
      const buf = await (await fetch('/vp9.webm')).arrayBuffer();
      sb.appendBuffer(buf);
    } catch (e) {
      window.__mse = 'error: ' + e;
    }
  });
  return 1;
})()")

(when (bound-and-true-p ecef-hardware-video-decode)
  (ecef-test-enable-vaapi-logging))

(ecef-test-deftest
  (if (not (executable-find "ffmpeg"))
      (ecef-test-skip "hwdec-mse-vp9" "ffmpeg not installed")
    (let* ((webm (expand-file-name "vp9.webm" ecef-test-hw-dir))
           (gen (ecef-test-run-proc
                 "ffmpeg" "-nostdin" "-y" "-loglevel" "error"
                 "-f" "lavfi" "-i" "testsrc2=size=640x360:rate=30:duration=4"
                 "-c:v" "libvpx-vp9" "-b:v" "400k" "-pix_fmt" "yuv420p"
                 "-dash" "1" webm)))
      (ecef-test-report "hwdec-mse-setup"
                       (and (eql (car gen) 0) (file-exists-p webm))
                       (format "rc=%S" (car gen)))
      (when (file-exists-p webm)
        (let* ((srv (ecef-test-http-start ecef-test-hw-dir))
               (url (format "http://127.0.0.1:%d/mse.html" (cdr srv)))
               (buf (ecef-test-open url 25))
               (vid (buffer-local-value 'ecef--id buf))
               caps)
          (ecef-test-js vid ecef-test-hw-caps-js 0)
          (setq caps (ecef-test-await (ecef-test-js vid "window.__caps" 0) 10))
          (let ((avc1 (assoc "avc1" caps))
                (vp9 (assoc "vp9" caps)))
            (ecef-test-report
             "hwdec-mse-caps"
             (and (consp caps) (listp avc1) (listp vp9)
                  (eq (nth 1 vp9) t)
                  (eq (nth 3 vp9) t))
             (format "[codec supported powerEfficient isTypeSupported]=%S" caps))

            (ecef-test-js vid ecef-test-hw-mse-js 0)
            (let ((playing
                   (ecef-test-await
                    (let ((st (ecef-test-js vid "(() => { const v = document.getElementById('v'); return v ? [v.currentTime, v.videoWidth, v.videoHeight, v.error ? v.error.code : null] : null; })()" 0)))
                      (and (listp st)
                           (numberp (nth 0 st))
                           (> (nth 0 st) 1.0)
                           (eql (nth 1 st) 640)
                           (eql (nth 2 st) 360)
                           (null (nth 3 st))
                           st))
                    20)))
              (ecef-test-report
               "hwdec-mse-vp9"
               (not (null playing))
               (format "state=%S probe=%S" (ecef-test-js vid "window.__mse" 0) playing))
              (if (eq (nth 2 vp9) t)
                  (iter-yield-from
                   (ecef-test-check-hw-decode-path "hwdec-mse-decode-path" vid))
                (ecef-test-report
                 "hwdec-mse-decode-path"
                 t
                 "sw (no hw decoder for vp9 on this GPU, powerEfficient=nil)")))))))))

;;; hwdec-mse.el ends here
