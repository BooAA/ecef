;;; gpu.el --- Hardware acceleration evidence collector for ecef  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: tests/run-test.sh gpu
;; Knobs: ECEF_TEST_GPU_SITES="youtube,bilibili" (default both), ECEF_TEST_BILIBILI_URL,
;;        ECEF_TEST_GPU_LOCAL_URL.
;;
;; Collects (MODE is "default"):
;;  - ecef--request-diag (GL, DRM, X11, Chromium, VA-API) + chrome://gpu text -> gpu/gpu-MODE.txt
;;  - X window tree of the Emacs frame -> gpu/gpu-MODE-xtree.txt
;;  - %CPU of Emacs and each ecef-host / ecef-helper during 10s of video playback
;;  - codec info (Stats for Nerds / MediaCapabilities / MediaSource)
;;  - graphics/codec libraries mapped into ecef-host / ecef-helper (/proc/PID/maps)
;;  - VA-API hardware decode check when host lists VAEntrypointVLD profiles.

(require 'ecef-test-lib)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-gpu-dir
  (file-name-as-directory (expand-file-name "gpu" ecef-test-out-dir)))
(make-directory ecef-test-gpu-dir t)

(defvar ecef-test-gpu-mode "default"
  "Label of the output files.")

;;;; Process accounting (/proc via process-attributes)

(defun ecef-test-gpu-descendants (pid)
  "Return PID and all its descendants via ppid from `process-attributes'."
  (let* ((all (mapcar (lambda (p) (cons p (alist-get 'ppid (process-attributes p))))
                      (list-system-processes)))
         (res (list pid))
         (frontier (list pid)))
    (while frontier
      (let ((parent (pop frontier)))
        (dolist (c all)
          (when (and (eql (cdr c) parent) (not (memq (car c) res)))
            (push (car c) res)
            (push (car c) frontier)))))
    (nreverse res)))

(defun ecef-test-gpu-cpu-snapshot ()
  "Return alist (PID COMM CPU-SECONDS) for Emacs and all descendants."
  (delq nil
        (mapcar (lambda (p)
                  (let ((a (process-attributes p)))
                    (when a
                      (list p (alist-get 'comm a)
                            (+ (float-time (or (alist-get 'utime a) 0))
                               (float-time (or (alist-get 'stime a) 0)))))))
                (ecef-test-gpu-descendants (emacs-pid)))))

(defun ecef-test-gpu-cpu-delta (s0 s1 secs)
  "Return list of (PID COMM PCPU) between snapshots S0 and S1 over SECS."
  (sort (delq nil
              (mapcar (lambda (e1)
                        (let ((e0 (assq (car e1) s0)))
                          (list (car e1) (nth 1 e1)
                                (/ (* 100.0 (- (nth 2 e1) (if e0 (nth 2 e0) 0)))
                                   (max 0.001 secs)))))
                      s1))
        (lambda (a b) (> (nth 2 a) (nth 2 b)))))

(defun ecef-test-gpu-cpu-summary (delta)
  "Return plist :emacs :browser :other :total :detail from DELTA."
  (let ((emacs 0.0) (br 0.0) (other 0.0) detail)
    (dolist (d delta)
      (let ((pc (nth 2 d)) (comm (or (nth 1 d) "")))
        (cond ((eql (car d) (emacs-pid)) (setq emacs (+ emacs pc)))
              ((string-match-p "ecef-host\\|ecef-helper\\|chrome" comm) (setq br (+ br pc)))
              (t (setq other (+ other pc))))
        (when (> pc 0.5)
          (push (format "%s(%d)=%.0f%%" comm (car d) pc) detail))))
    (list :emacs emacs :browser br :other other :total (+ emacs br other)
          :detail (string-join (nreverse detail) " "))))

(defun ecef-test-gpu-pids-named (re)
  "Return descendant PIDs whose comm matches RE."
  (cl-remove-if-not (lambda (p) (string-match-p re (or (alist-get 'comm (process-attributes p)) "")))
                    (ecef-test-gpu-descendants (emacs-pid))))

(defvar ecef-test-gpu-lib-re
  "lib\\(va\\|va-x11\\|va-drm\\|drm\\|EGL\\|GLX\\|gbm\\|dav1d\\|avcodec\\|vpx\\|aom\\|openh264\\|Qt6WebEngine\\)\\(-[0-9.]+\\)?\\.so\\|[a-z0-9_]+_dri\\.so\\|[a-z0-9_]+_drv_video\\.so\\|libgallium[^/ ]*\\.so\\|libLLVM[^/ ]*\\.so")

(defun ecef-test-gpu-mapped-libs (pid)
  "Return sorted unique basenames of graphics/codec libs mapped in PID."
  (let ((f (format "/proc/%d/maps" pid)) res)
    (when (file-readable-p f)
      (with-temp-buffer
        (ignore-errors (insert-file-contents f))
        (goto-char (point-min))
        (while (re-search-forward "/\\([^/\n]+\\)$" nil t)
          (let ((b (match-string 1)))
            (when (and (string-match-p ecef-test-gpu-lib-re b) (not (member b res)))
              (push b res))))))
    (sort res #'string<)))

(defun ecef-test-gpu-va-profiles ()
  "Return VA profiles with VAEntrypointVLD from `vainfo', or nil."
  (let ((out (ignore-errors (ecef-test-call "vainfo" "--display" "drm"))) res)
    (when out
      (with-temp-buffer
        (insert out)
        (goto-char (point-min))
        (while (re-search-forward "^[ \t]*\\(VAProfile[A-Za-z0-9]+\\)[ \t]*:[ \t]*VAEntrypointVLD" nil t)
          (push (match-string 1) res))))
    res))

;;;; Video helpers

(defun ecef-test-gpu--bilibili-url ()
  "Resolve a playable Bilibili embed player URL."
  (or (getenv "ECEF_TEST_BILIBILI_URL")
      (let* ((json (ignore-errors
                     (ecef-test-call "curl" "-s" "-m" "10" "-A" "Mozilla/5.0"
                                    "https://api.bilibili.com/x/web-interface/popular?ps=1")))
             (bvid (and json (string-match "\"bvid\":\"\\(BV[0-9A-Za-z]+\\)\"" json)
                        (match-string 1 json))))
        (concat "https://player.bilibili.com/player.html?autoplay=1&bvid="
                (or bvid "BV1GJ411x7h7")))))

(defconst ecef-test-gpu-walk-js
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
  return walk(document.body);
})()")

(defconst ecef-test-gpu-probe-js
  "(() => { const vs = Array.from(document.querySelectorAll('video')); const v = vs.find(x => x.videoWidth > 0) || vs[0]; return v ? {ct: v.currentTime, paused: v.paused, rs: v.readyState, vw: v.videoWidth, vh: v.videoHeight, tot: (v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality().totalVideoFrames : -1), drop: (v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality().droppedVideoFrames : -1)} : null })()")

(defconst ecef-test-gpu-play-js
  "(() => { const v = Array.from(document.querySelectorAll('video')).find(x => x.videoWidth > 0) || document.querySelector('video'); if (!v) return 'no-video'; v.muted = true; if (v.paused) { const p = v.play(); if (p && p.catch) p.catch(e => {}); return 'play-called'; } return 'playing'; })()")

(defconst ecef-test-gpu-consent-js
  "(() => { const re = /^(accept all|accept|i agree|agree|同意|接受|全部接受|知道了|reject all)$/i; const els = Array.from(document.querySelectorAll('button, tp-yt-paper-button, a[role=button], div[role=button]')); const hit = els.find(e => re.test((e.innerText || e.textContent || '').trim())); if (hit) { hit.click(); return 'clicked'; } return null; })()")

(defconst ecef-test-gpu-codec-js
  "(() => { try { const p = document.getElementById('movie_player'); if (p && p.getStatsForNerds) { const s = p.getStatsForNerds(); return 'yt: ' + s.codecs + ' ' + (s.resolution||'') + ' ' + (s.video_id_and_cpn||'').split(' ')[0]; } } catch (e) {} try { const c = []; const m = ['video/mp4; codecs=\"avc1.640028\"','video/webm; codecs=\"vp09.00.10.08\"','video/mp4; codecs=\"av01.0.05M.08\"','video/mp4; codecs=\"hev1.1.6.L93.B0\"']; for (const t of m) c.push(t.replace(/video\\/|codecs=|\"/g,'') + '=' + (window.MediaSource ? MediaSource.isTypeSupported(t) : '?')); return 'mse: ' + c.join(' '); } catch (e) { return String(e); } })()")

(defun ecef-test-gpu--num (v) (if (numberp v) v -1))

(defun ecef-test-gpu--last-nav-time ()
  "Return timestamp of the newest URL change event, or 0."
  (let ((ev (ecef-test-find-event ecef--evt-url)))
    (if ev (car ev) 0)))

(iter-defun ecef-test-gpu-start-video (id deadline)
  "Wait for a <video> with videoWidth>0 in ID and ensure it is playing."
  (let (probe)
    (while (and (< (float-time) deadline)
                (not (and (consp (setq probe (ecef-test-js id ecef-test-gpu-probe-js 0 5)))
                          (> (ecef-test-gpu--num (plist-get probe :vw)) 0)
                          (not (plist-get probe :paused)))))
      (ecef-test-js id ecef-test-gpu-consent-js 0 5)
      (when (consp probe)
        (ecef-test-js id ecef-test-gpu-play-js 0 5))
      (ecef-test-sleep 1.0))
    probe))

(defun ecef-test-gpu-key-lines (text)
  "Extract summary key lines from chrome://gpu TEXT."
  (let ((lines (split-string text "\n" t "[ \t\r]+"))
        (keys '("Canvas:" "Compositing:" "Video Decode:" "WebGL:" "WebGL2:"
                "GL_RENDERER" "GL_VENDOR" "GL_VERSION" "Display type"))
        keep)
    (while lines
      (let ((l (pop lines)))
        (when (cl-some (lambda (k) (string-prefix-p k l)) keys)
          (let ((val (if (and (string-suffix-p ":" l) lines) (pop lines) "")))
            (push (truncate-string-to-width (if (string-empty-p val) l (concat l " " val)) 100)
                  keep)))))
    (nreverse keep)))

;;;; Test

(ecef-test-deftest
  (ecef-test-frame-setup)
  (ecef-test-log "gpu: mode=%s LIBGL_ALWAYS_SOFTWARE=%S"
                ecef-test-gpu-mode (getenv "LIBGL_ALWAYS_SOFTWARE"))
  ;; 1. chrome://gpu + host diagnostics
  (let* ((buf (ecef-test-open "chrome://gpu" 25))
         (vid (buffer-local-value 'ecef--id buf))
         (diag nil)
         (diag-done nil)
         (gpu-hw-decode nil)
         text)
    (ecef--request-diag (lambda (d) (setq diag d diag-done t)))
    (ecef-test-await diag-done 10)
    (ecef-test-report "gpu-env" (and diag ecef--host-ready)
                     (format "mode=%s stats=%S diag-x11=%S diag-gl=%S"
                             ecef-test-gpu-mode (ignore-errors (ecef-module-stats))
                             (plist-get diag :x11) (plist-get diag :gl)))
    (ecef-test-await
     (let ((t-val (ecef-test-js vid ecef-test-gpu-walk-js 0 10)))
       (when (and (stringp t-val) (> (length t-val) 200))
         (setq text t-val)))
     15)
    (if (not (and (stringp text) (> (length text) 50)))
        (ecef-test-report "gpu-page" nil (format "chrome://gpu text=%S title=%S"
                                                text (buffer-local-value 'ecef--title buf)))
      (let ((f (expand-file-name (format "gpu-%s.txt" ecef-test-gpu-mode) ecef-test-gpu-dir)))
        (with-temp-file f (insert text))
        (setq gpu-hw-decode (not (null (string-match-p "Video Decode:[ \t\r\n]*Hardware accelerated" text))))
        (ecef-test-report "gpu-page" t (format "%d chars -> %s" (length text) f))
        (let ((kl (ecef-test-gpu-key-lines text)))
          (dolist (l kl) (ecef-test-log "gpu-line: %s" l))
          (ecef-test-report "gpu-summary" t (string-join (seq-take kl 25) " | ")))))
    (ecef-test-screenshot (format "%s-page" ecef-test-gpu-mode))
    ;; Window tree while this view is shown.
    (let* ((fxid (ecef-test-frame-xid))
           (oxid (ecef-test-frame-outer-xid))
           (tree (ecef-test-call "xwininfo" "-tree" "-id" (format "0x%x" oxid)))
           (kids (ecef-test-new-child-windows nil))
           (edges (window-inside-pixel-edges (get-buffer-window buf)))
           (f (expand-file-name (format "gpu-%s-xtree.txt" ecef-test-gpu-mode) ecef-test-gpu-dir)))
      (with-temp-file f (insert tree))
      (ecef-test-report "gpu-xtree" (= 1 (length kids))
                       (format "frame outer=0x%x inner=0x%x; foreign children: %S; edges=%S; tree->%s"
                               oxid fxid
                               (mapcar (lambda (c) (format "0x%x %dx%d+%d+%d"
                                                           (nth 0 c) (nth 1 c) (nth 2 c) (nth 3 c) (nth 4 c)))
                                       kids)
                               edges f)))
    (kill-buffer buf)

    ;; 2. Live video playback: CPU + codec + mapped libraries + VA-API evidence
    (let* ((want (split-string (or (getenv "ECEF_TEST_GPU_SITES") "youtube,bilibili") "[, ]+" t))
           (sites (delq nil (list (and (member "youtube" want)
                                       '("youtube" . "https://www.youtube.com/watch?v=aqz-KE-bpKQ"))
                                  (and (member "bilibili" want)
                                       (cons "bilibili" (ecef-test-gpu--bilibili-url)))
                                  (and (member "local" want) (getenv "ECEF_TEST_GPU_LOCAL_URL")
                                       (cons "local" (getenv "ECEF_TEST_GPU_LOCAL_URL"))))))
           (budget (/ (max 40 (- ecef-test-timeout 35 (- (float-time) ecef-test-start-time)))
                      (max 1 (length sites)))))
      (dolist (site sites)
        (let* ((name (car site))
               (deadline (+ (float-time) budget))
               (vbuf (ecef-test-open (cdr site) 25))
               (vid (buffer-local-value 'ecef--id vbuf))
               probe)
          (setq probe (iter-yield-from (ecef-test-gpu-start-video vid (- deadline 18))))
          (ecef-test-log "%s start probe %S" name probe)
          (if (not (and (consp probe) (not (plist-get probe :paused))
                        (> (ecef-test-gpu--num (plist-get probe :vw)) 0)))
              (ecef-test-gpu--report-fail name probe)
            (let (p0 s0 t0 s1 secs p1 (tries 0))
              (while (progn
                       (ecef-test-sleep 2.0)
                       (ecef-test-js vid ecef-test-gpu-play-js 0 5)
                       (setq p0 (ecef-test-js vid ecef-test-gpu-probe-js 0 5)
                             s0 (ecef-test-gpu-cpu-snapshot)
                             t0 (float-time))
                       (ecef-test-sleep 10.0)
                       (setq s1 (ecef-test-gpu-cpu-snapshot)
                             secs (- (float-time) t0)
                             p1 (ecef-test-js vid ecef-test-gpu-probe-js 0 5))
                       (and (< (cl-incf tries) 2)
                            (> (ecef-test-gpu--last-nav-time) (- t0 2.0))
                            (> (- deadline (float-time)) 18)))
                (ecef-test-log "%s navigated during measurement; restarting" name)
                (ecef-test-await (>= (- (float-time) (ecef-test-gpu--last-nav-time)) 2.0) 5)
                (setq probe (iter-yield-from (ecef-test-gpu-start-video vid (- deadline 14)))))
              (let ((sum (ecef-test-gpu-cpu-summary (ecef-test-gpu-cpu-delta s0 s1 secs))))
                (ecef-test-report (format "gpu-%s-playing" name)
                                 (and (consp p1)
                                      (> (- (ecef-test-gpu--num (plist-get p1 :ct))
                                            (ecef-test-gpu--num (plist-get p0 :ct)))
                                         5))
                                 (format "media %.1f->%.1f over %.1fs, %sx%s, frames +%s dropped +%s"
                                         (ecef-test-gpu--num (plist-get p0 :ct))
                                         (ecef-test-gpu--num (plist-get p1 :ct))
                                         secs
                                         (plist-get p1 :vw) (plist-get p1 :vh)
                                         (- (ecef-test-gpu--num (plist-get p1 :tot))
                                            (ecef-test-gpu--num (plist-get p0 :tot)))
                                         (- (ecef-test-gpu--num (plist-get p1 :drop))
                                            (ecef-test-gpu--num (plist-get p0 :drop)))))
                (ecef-test-report (format "gpu-%s-cpu" name) t
                                 (format "mode=%s emacs=%.1f%% browser=%.1f%% other=%.1f%% total=%.1f%% (of 1 core; %d cores) [%s]"
                                         ecef-test-gpu-mode (plist-get sum :emacs) (plist-get sum :browser)
                                         (plist-get sum :other) (plist-get sum :total)
                                         (num-processors) (plist-get sum :detail)))
                (ecef-test-report (format "gpu-%s-emacs-idle" name) (< (plist-get sum :emacs) 15)
                                 (format "emacs process %.1f%% CPU during playback"
                                         (plist-get sum :emacs)))))
            (ecef-test-report (format "gpu-%s-codec" name) t
                             (format "%s" (ecef-test-js vid ecef-test-gpu-codec-js 0 5)))
            (let ((mapped-va nil))
              (dolist (pid (ecef-test-gpu-pids-named "ecef-host\\|ecef-helper"))
                (let* ((libs (ecef-test-gpu-mapped-libs pid))
                       (comm (or (alist-get 'comm (process-attributes pid)) "proc")))
                  (when (cl-some (lambda (l) (string-match-p "libva\\|_drv_video" l)) libs)
                    (setq mapped-va t))
                  (with-temp-file (expand-file-name
                                   (format "gpu-%s-%s-%s-%d.maps" ecef-test-gpu-mode name comm pid)
                                   ecef-test-gpu-dir)
                    (insert (string-join libs "\n")))))
              (let ((va (ecef-test-gpu-va-profiles)))
                (ecef-test-report (format "gpu-%s-decoder" name)
                                 (or (null va) gpu-hw-decode mapped-va)
                                 (format "gpu_hw_decode=%S mapped_va=%S va_profiles=%S"
                                         gpu-hw-decode mapped-va va))))
            (ecef-test-screenshot (format "%s-%s" ecef-test-gpu-mode name)))
          (kill-buffer vbuf)
          (ecef-test-sleep 1.0))))))

(defun ecef-test-gpu--report-fail (name probe)
  "Report playback start failure for SITE NAME with PROBE."
  (ecef-test-report (format "gpu-%s-playing" name) nil (format "probe=%S" probe)))

;;; gpu.el ends here
