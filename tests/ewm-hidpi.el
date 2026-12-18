;;; ewm-hidpi.el --- 2x and 1.5x HiDPI tests for ecef under real EWM -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Executed inside live headless EWM (both `pgtk' and `pwayl') via
;; `tests/ewm-hidpi.sh'.  Verifies both 2x (`ecef-scale-factor = 2.0')
;; and 1.5x fractional scaling (`ecef-scale-factor = 1.5'), including
;; device-resolution rendering, click/hover CSS coords, <select> and
;; context-menu `x-popup-menu' coordinates, insert-mode input, fullscreen
;; pixels, and live compositor `:scale' transitions without double-scaling.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'ecef)

(declare-function ewm-configure-output "ext:ewm-frame" (name &rest args))
(declare-function ewm--frame-scale "ext:ewm-layout" (frame &optional monitors))
(declare-function ewm-headless-key "ext:ewm-core" (keycode pressed))
(declare-function ewm-headless-screenshot "ext:ewm-core" (path))

(defvar ecef-ewm-hd--result nil)
(defvar ecef-ewm-hd--fails 0)

(defun ecef-ewm-hd--report (name ok &optional detail)
  "Record PASS/FAIL line for check NAME with OK status and optional DETAIL."
  (let ((line (concat (if ok "PASS " "FAIL ") name
                      (if (and detail (not (string-empty-p detail)))
                          (concat " " detail)
                        "")
                      "\n")))
    (unless ok (cl-incf ecef-ewm-hd--fails))
    (when ecef-ewm-hd--result
      (write-region line nil ecef-ewm-hd--result t 'silent))))

(defun ecef-ewm-hd--wait (pred &optional timeout)
  "Pump Emacs events until PRED returns non-nil or TIMEOUT seconds elapse."
  (let ((deadline (+ (float-time) (or timeout 20.0)))
        (val nil))
    (while (and (not (setq val (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))
    val))

(defun ecef-ewm-hd--pump (secs)
  "Pump Emacs events and redisplay for SECS seconds."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.05)
      (redisplay)
      (sleep-for 0.02))))

(defun ecef-ewm-hd--eval-js (buf code &optional world)
  "Synchronously evaluate JS CODE in BUF (WORLD defaults to 0)."
  (let ((done nil) (val nil) (err nil))
    (with-current-buffer buf
      (ecef--eval-js ecef--id code
                    (lambda (v e) (setq val v err e done t))
                    (or world 0)))
    (ecef-ewm-hd--wait (lambda () done) 10.0)
    (if err (cons :js-error err) val)))

(defun ecef-ewm-hd--find-buf (vid)
  "Return the live `ewm-surface-mode' buffer paired to view VID, or nil."
  (let ((b (gethash vid ecef--views)))
    (and (buffer-live-p b)
         (with-current-buffer b
           (and (derived-mode-p 'ewm-surface-mode)
                (bound-and-true-p ecef-page-mode)))
         b)))

(defun ecef-ewm-hd--ppm-pixels (path points)
  "Sample (X . Y) pixels in P6 PPM PATH; return list of (R G B) or nil."
  (when (file-readable-p path)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (goto-char (point-min))
      (when (looking-at
             "P6[ \t\n\r]+\\([0-9]+\\)[ \t\n\r]+\\([0-9]+\\)[ \t\n\r]+\\([0-9]+\\)[ \t\n\r]")
        (let ((w (string-to-number (match-string 1)))
              (h (string-to-number (match-string 2)))
              (hdr-end (match-end 0)))
          (mapcar (lambda (pt)
                    (let* ((x (car pt))
                           (y (cdr pt))
                           (idx (+ hdr-end (* 3 (+ (* y w) x)))))
                      (when (and (<= 0 x) (< x w) (<= 0 y) (< y h)
                                 (<= (+ idx 3) (point-max)))
                        (list (char-after idx)
                              (char-after (+ idx 1))
                              (char-after (+ idx 2))))))
                  points))))))

(defun ecef-ewm-hd--tap-key (code)
  "Inject evdev key CODE press and release."
  (ewm-headless-key code t)
  (ewm-headless-key code nil))

(defun ecef-ewm-hd--tap-chord (mod code)
  "Inject evdev MOD + CODE chord."
  (ewm-headless-key mod t)
  (ewm-headless-key code t)
  (ewm-headless-key code nil)
  (ewm-headless-key mod nil))

(defun ecef-ewm-hd--run-cmdloop (steps)
  "Run STEPS sequentially inside `recursive-edit'.
Each step is (DELAY . FN) or (wait PRED TIMEOUT FN)."
  (let ((tag (make-symbol "ecef-ewm-hd-loop"))
        next poll)
    (setq poll
          (lambda (pred deadline fn rest)
            (if (or (funcall pred) (>= (float-time) deadline))
                (progn
                  (funcall fn)
                  (funcall next rest))
              (run-at-time 0.04 nil poll pred deadline fn rest))))
    (setq next
          (lambda (rem)
            (if (null rem)
                (throw tag t)
              (let ((step (car rem)))
                (if (eq (car step) 'wait)
                    (let ((pred (nth 1 step))
                          (timeout (nth 2 step))
                          (fn (nth 3 step)))
                      (funcall poll pred (+ (float-time) timeout) fn (cdr rem)))
                  (run-at-time (car step) nil
                               (lambda ()
                                 (funcall (cdr step))
                                 (funcall next (cdr rem)))))))))
    (catch tag
      (funcall next steps)
      (recursive-edit))))

(defun ecef-ewm-hd--verify-scale (out-dir base-url s tag)
  "Open view at scale S (TAG) and check DPR, pixels, coords, and menus.
Return the live paired buffer."
  (setq ecef-scale-factor s)
  (let* ((pfx (format "ewm-hidpi-%s" tag))
         (st (ecef-new (concat base-url "/hidpi.html")))
         (vid (buffer-local-value 'ecef--id st))
         (buf (ecef-ewm-hd--wait (lambda () (ecef-ewm-hd--find-buf vid)) 20.0))
         (ws (window-system (selected-frame))))
    (if (not (buffer-live-p buf))
        (progn
          (ecef-ewm-hd--report (concat pfx "-pair") nil "EWM surface did not pair")
          nil)
      (switch-to-buffer buf)
      (ecef-ewm-hd--wait
       (lambda () (equal (buffer-local-value 'ecef--title buf) "EWM HiDPI"))
       15.0)
      (ecef-ewm-hd--pump 0.6)

      ;; 1. DPR & CSS viewport
      (let* ((dpr (ecef-ewm-hd--eval-js buf "window.devicePixelRatio"))
             (iw (ecef-ewm-hd--eval-js buf "window.innerWidth"))
             (ih (ecef-ewm-hd--eval-js buf "window.innerHeight"))
             (we (window-inside-pixel-edges (get-buffer-window buf 'visible)))
             (pw (- (nth 2 we) (nth 0 we)))
             (ph (- (nth 3 we) (nth 1 we))))
        (ecef-ewm-hd--report (concat pfx "-dpr")
                            (and (numberp dpr) (< (abs (- dpr s)) 0.02))
                            (format "ws=%S dpr=%S want=%s" ws dpr s))
        (ecef-ewm-hd--report (concat pfx "-css-viewport")
                            (and (numberp iw) (numberp ih)
                                 (<= (abs (- iw (/ (float pw) s))) 2.0)
                                 (<= (abs (- ih (/ (float ph) s))) 2.0))
                            (format "we=%dx%d css=%Sx%S" pw ph iw ih)))

      ;; 2. Pixel rendering via ewm-headless-screenshot (red box + 1-CSS-px blue line)
      (let* ((ppm (expand-file-name (format "hidpi-%s.ppm" tag) out-dir))
             (_ (ewm-headless-screenshot ppm))
             (y (round (* 86 s)))
             (lx (round (* 240 s)))
             (pts (append (list (cons (round (* 180 s)) y)
                                (cons (- (round (* 140 s)) 3) y)
                                (cons (+ (round (* 220 s)) 3) y))
                          (cl-loop for dx from -2 to (+ (ceiling s) 2)
                                   collect (cons (+ lx dx) y))))
             (cols (ecef-ewm-hd--ppm-pixels ppm pts))
             (box (cl-subseq cols 0 3))
             (line (cl-subseq cols 3))
             (blue (cl-count-if (lambda (c)
                                  (and c (< (nth 0 c) 40) (< (nth 1 c) 40) (> (nth 2 c) 200)))
                                line)))
        (ecef-ewm-hd--report (concat pfx "-box-and-line-pixels")
                            (and (equal box '((255 0 0) (255 255 255) (255 255 255)))
                                 (>= blue (floor s))
                                 (<= blue (ceiling s)))
                            (format "box=%S blue=%d want=%d..%d line=%S"
                                    box blue (floor s) (ceiling s) line)))

      ;; 3. Click & hover CSS coordinates
      (with-current-buffer buf
        (ecef--send ecef--id ecef--cmd-click (list :x 180.0 :y 86.0))
        (ecef--send ecef--id ecef--cmd-pointer-move (list :x 70.0 :y 81.0)))
      (let* ((cl (ecef-ewm-hd--wait
                  (lambda () (ecef-ewm-hd--eval-js buf "window.__clicks[0] || null"))
                  4.0))
             (hv (ecef-ewm-hd--wait
                  (lambda () (ecef-ewm-hd--eval-js buf "window.__hovers[0] || null"))
                  4.0))
             (matched (ecef-ewm-hd--eval-js buf "Boolean(document.querySelector('#hoverbox:hover'))")))
        (ecef-ewm-hd--report (concat pfx "-click-hover-coords")
                            (and (listp cl) (<= (abs (- (nth 0 cl) 180)) 2)
                                 (<= (abs (- (nth 1 cl) 86)) 2)
                                 (equal (nth 2 cl) "box")
                                 (listp hv) (<= (abs (- (nth 0 hv) 70)) 2)
                                 (<= (abs (- (nth 1 hv) 81)) 2)
                                 (eq matched t))
                            (format "click=%S hover=%S matched=%S" cl hv matched)))

      ;; 4. <select> menu & popup coordinates
      (let* ((popup-pos nil)
             (we (window-inside-pixel-edges (get-buffer-window buf 'visible)))
             (want-x (+ (nth 0 we) (round (* 20 s))))
             (want-y (+ (nth 1 we) (round (* 44 s)))))
        (cl-letf (((symbol-function 'x-popup-menu)
                   (lambda (pos _menu)
                     (setq popup-pos (car pos))
                     1))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) "Banana")))
          (with-current-buffer buf
            (ecef--send ecef--id ecef--cmd-click (list :x 80.0 :y 30.0)))
          (ecef-ewm-hd--wait
           (lambda () (equal (ecef-ewm-hd--eval-js buf "document.getElementById('sel').value") "b"))
           6.0))
        (let ((val (ecef-ewm-hd--eval-js buf "document.getElementById('sel').value")))
          (ecef-ewm-hd--report (concat pfx "-select-popup-coords")
                              (and (equal val "b")
                                   (or (not (eq ws 'pwayl))
                                       (and (consp popup-pos)
                                            (<= (abs (- (car popup-pos) want-x)) 8)
                                            (<= (abs (- (cadr popup-pos) want-y)) 8))))
                              (format "ws=%S val=%S pos=%S want=(%d %d)"
                                      ws val popup-pos want-x want-y))))

      ;; 5. Right-click context menu & popup coordinates
      (let* ((ctx-pos nil)
             (ctx-items nil)
             (we (window-inside-pixel-edges (get-buffer-window buf 'visible)))
             (want-x (+ (nth 0 we) (round (* 230 s))))
             (want-y (+ (nth 1 we) (round (* 30 s)))))
        (cl-letf (((symbol-function 'x-popup-menu)
                   (lambda (pos menu)
                     (setq ctx-pos (car pos)
                           ctx-items (mapcar #'car (cdadr menu)))
                     nil))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt col &rest _)
                     (setq ctx-items (mapcar #'car col))
                     "")))
          (with-current-buffer buf
            (ecef--send ecef--id ecef--cmd-click (list :x 230.0 :y 30.0 :button 3)))
          (ecef-ewm-hd--wait (lambda () ctx-items) 6.0))
        (ecef-ewm-hd--report (concat pfx "-context-menu-coords")
                            (and (member "Copy link" ctx-items)
                                 (or (not (eq ws 'pwayl))
                                     (and (consp ctx-pos)
                                          (<= (abs (- (car ctx-pos) want-x)) 8)
                                          (<= (abs (- (cadr ctx-pos) want-y)) 8))))
                            (format "ws=%S pos=%S want=(%d %d) items=%S"
                                    ws ctx-pos want-x want-y ctx-items)))
      buf)))

(defun ecef-ewm-hd-run (out-dir result-file base-url)
  "Run 2x/1.5x HiDPI EWM checks on BASE-URL under OUT-DIR / RESULT-FILE."
  (setq ecef-ewm-hd--result result-file
        ecef-ewm-hd--fails 0
        ecef-embed-mode 'ewm
        ecef-popup-menus 'always)
  (let ((buf2 (ecef-ewm-hd--verify-scale out-dir base-url 2.0 "2x")))
    (when (buffer-live-p buf2)
      ;; Click <input> focuses #q at 2x -> `i' enters insert mode -> type -> C-g exits insert
      (with-current-buffer buf2
        (ecef--send ecef--id ecef--cmd-click (list :x 100.0 :y 176.0)))
      (let ((active-q (ecef-ewm-hd--wait
                       (lambda () (equal (ecef-ewm-hd--eval-js buf2 "document.activeElement && document.activeElement.id") "q"))
                       4.0))
            (entered-ins nil)
            (exited-ins nil))
        (ecef-ewm-hd--run-cmdloop
         (list (cons 0.05 (lambda () (ecef-ewm-hd--tap-key 23))) ; i
               (list 'wait
                     (lambda ()
                       (and (buffer-local-value 'ecef--ewm-insert buf2)
                            (eq (ecef-ewm-hd--eval-js buf2 "document.hasFocus()") t)))
                     4.0
                     (lambda ()
                       (setq entered-ins (and (buffer-local-value 'ecef--ewm-insert buf2) t))))
               (cons 0.05 (lambda ()
                            (ecef-ewm-hd--tap-key 35) ; h
                            (ecef-ewm-hd--tap-key 23))) ; i
               (cons 0.12 (lambda () (ecef-ewm-hd--tap-chord 29 34))) ; C-g
               (list 'wait
                     (lambda () (not (buffer-local-value 'ecef--ewm-insert buf2)))
                     4.0
                     (lambda ()
                       (setq exited-ins (not (buffer-local-value 'ecef--ewm-insert buf2)))))))
        (let ((val (ecef-ewm-hd--eval-js buf2 "document.getElementById('q').value")))
          (ecef-ewm-hd--report "ewm-hidpi-2x-input-insert-and-cg"
                              (and active-q entered-ins (equal val "hi") exited-ins)
                              (format "active=%S ins=%S val=%S exited=%S"
                                      active-q entered-ins val exited-ins))))

      ;; Fullscreen pixel check + Esc exit at 2x
      (with-current-buffer buf2
        (ecef--send ecef--id ecef--cmd-click (list :x 380.0 :y 30.0)))
      (let ((fs-on (ecef-ewm-hd--wait
                    (lambda () (eq (buffer-local-value 'ecef--fullscreen-state buf2) 'toplevel))
                    6.0)))
        (ecef-ewm-hd--pump 0.4)
        (let* ((fsppm (expand-file-name "hidpi-2x-fs.ppm" out-dir))
               (_ (ewm-headless-screenshot fsppm))
               (bot (car (ecef-ewm-hd--ppm-pixels fsppm '((640 . 1020)))))
               (ok-bot (and bot
                            (<= (abs (- (nth 0 bot) 16)) 8)
                            (<= (abs (- (nth 1 bot) 32)) 8)
                            (<= (abs (- (nth 2 bot) 48)) 8))))
          (ecef-ewm-hd--run-cmdloop
           (list (cons 0.05 (lambda () (ecef-ewm-hd--tap-key 1))) ; Esc
                 (list 'wait
                       (lambda () (null (buffer-local-value 'ecef--fullscreen-state buf2)))
                       5.0 #'ignore)))
          (let ((fs-off (null (buffer-local-value 'ecef--fullscreen-state buf2))))
            (ecef-ewm-hd--report "ewm-hidpi-2x-fullscreen-pixels-and-esc"
                                (and fs-on ok-bot fs-off)
                                (format "fs=%S bot=%S off=%S" fs-on bot fs-off)))))))

  ;; 1.5x fractional scaling (coords, pixels, <select> and context-menu popup coords)
  (let ((buf15 (ecef-ewm-hd--verify-scale out-dir base-url 1.5 "1.5x")))
    ;; Live compositor fractional scale transition (1.0 -> 1.5): no double-scaling (2.25)
    (when (buffer-live-p buf15)
      (ewm-configure-output "HEADLESS-1" :scale 1.5)
      (ecef-ewm-hd--pump 1.2)
      (let ((dpr15 (ecef-ewm-hd--eval-js buf15 "window.devicePixelRatio")))
        (ecef-ewm-hd--report "ewm-hidpi-live-compositor-scale15-no-double-scale"
                            (and (numberp dpr15) (< (abs (- dpr15 1.5)) 0.05))
                            (format "dpr=%S" dpr15)))
      (with-current-buffer buf15 (ecef-close)))
    ;; Auto scale (ecef-scale-factor = nil) on 1.5x compositor must render at DPR 1.5 (not GTK-rounded 2.0).
    (let* ((ecef-scale-factor nil)
           (st-auto (ecef-new (concat base-url "/scale.html")))
           (vid-auto (buffer-local-value 'ecef--id st-auto))
           (buf-auto (ecef-ewm-hd--wait
                      (lambda () (ecef-ewm-hd--find-buf vid-auto))
                      20.0)))
      (when (buffer-live-p buf-auto)
        (switch-to-buffer buf-auto)
        (ecef-ewm-hd--wait
         (lambda () (equal (buffer-local-value 'ecef--title buf-auto) "HiDPI Scale"))
         15.0)
        (ecef-ewm-hd--pump 0.6)
        (let ((dpr-auto (ecef-ewm-hd--eval-js buf-auto "window.devicePixelRatio")))
          (ecef-ewm-hd--report "ewm-hidpi-auto-scale-15"
                              (and (numberp dpr-auto) (< (abs (- dpr-auto 1.5)) 0.05))
                              (format "dpr=%S" dpr-auto)))
        (with-current-buffer buf-auto (ecef-close)))))

  ;; Live compositor 2.0 scale transition on 2.0x view: stays 2.0 (not 4.0)
  (ewm-configure-output "HEADLESS-1" :scale 1.0)
  (ecef-ewm-hd--wait
   (lambda ()
     (let* ((f (selected-frame))
            (mon (alist-get 'scale-factor (frame-monitor-attributes f)))
            (fsf (and (fboundp 'frame-scale-factor) (frame-scale-factor f))))
       (and (or (not (numberp mon)) (< (abs (- mon 1.0)) 0.05))
            (or (not (numberp fsf)) (< (abs (- fsf 1.0)) 0.05))
            (or (not (fboundp 'ewm--frame-scale))
                (< (abs (- (ewm--frame-scale f) 1.0)) 0.05)))))
   5.0)
  (ecef-ewm-hd--pump 0.4)
  (let ((buf2-live (ecef-ewm-hd--verify-scale out-dir base-url 2.0 "2x-live")))
    (when (buffer-live-p buf2-live)
      (ewm-configure-output "HEADLESS-1" :scale 2.0)
      (ecef-ewm-hd--pump 1.5)
      (let ((dpr-after (ecef-ewm-hd--eval-js buf2-live "window.devicePixelRatio"))
            (line-ppm (expand-file-name "hidpi-comp-scale2.ppm" out-dir)))
        (ewm-headless-screenshot line-ppm)
        (let* ((lcols (ecef-ewm-hd--ppm-pixels line-ppm
                                              '((478 . 172) (479 . 172) (480 . 172)
                                                (481 . 172) (482 . 172) (483 . 172))))
               (blue2 (cl-count-if (lambda (c)
                                     (and c (< (nth 0 c) 40) (< (nth 1 c) 40) (> (nth 2 c) 200)))
                                   lcols)))
          (ecef-ewm-hd--report "ewm-hidpi-live-compositor-scale2-no-double-scale"
                              (and (numberp dpr-after) (< (abs (- dpr-after 2.0)) 0.02)
                                   (= blue2 2))
                              (format "dpr_after=%S blue=%d line=%S" dpr-after blue2 lcols))))))
  (zerop ecef-ewm-hd--fails))

;;; ewm-hidpi.el ends here
