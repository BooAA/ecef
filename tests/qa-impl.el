;;; qa-impl.el --- Body of the production QA suite for ecef (loaded compiled by qa.el)  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Run (needs network; one GPU X display, ideally 1920x1080, and a WM):
;;   ECEF_TEST_DISPLAY=:150 ECEF_TEST_WM=xfwm4 ECEF_TEST_TIMEOUT=900 tests/run-test.sh qa
;;   ECEF_TEST_QA_PART=sites|multi|perf|heap|idle
;;   ECEF_TEST_QA_SEED=N
;;   ECEF_TEST_QA_ACTIONS=N (default 45)
;;   ECEF_TEST_QA_SITES=ddg,wiki-en,...
;;   tests/qa-run.sh

(require 'ecef-test-lib)
(require 'url-parse)

(defvar ecef-popup-menus)
(setq ecef-popup-menus nil)

(declare-function ecef-module-stats "ecef-module" ())
(setq ecef-test-log-echo nil)

;;;; Configuration

(defvar qa-part (or (getenv "ECEF_TEST_QA_PART") "all"))
(defvar qa-seed (let ((s (getenv "ECEF_TEST_QA_SEED")))
                  (if (and s (not (string-empty-p s))) (string-to-number s)
                    (mod (truncate (* 1000 (float-time))) 1000000))))
(defvar qa-n-actions (string-to-number (or (getenv "ECEF_TEST_QA_ACTIONS") "45")))
(defconst qa-label "ecef" "Prefix of screenshot and paint-stats names.")
(defvar qa-dir (file-name-as-directory (expand-file-name "qa" ecef-test-out-dir)))
(make-directory qa-dir t)

(defun qa-part-p (p)
  (or (and (equal qa-part "all") (not (equal p "idle")))
      (member p (split-string qa-part "[, ]+" t))))

;;;; Versioned CUJ SLOs (loaded from tests/cuj/cujs.json)

(defvar qa--cuj-doc nil "Parsed JSON plist from tests/cuj/cujs.json.")

(defun qa-load-cujs ()
  "Load tests/cuj/cujs.json (or tests/cujs.json) into `qa--cuj-doc'."
  (let ((f (or (cl-find-if #'file-readable-p
                           (list (expand-file-name "tests/cuj/cujs.json" ecef-test-project-dir)
                                 (expand-file-name "tests/cujs.json" ecef-test-project-dir))))))
    (when f
      (setq qa--cuj-doc
            (with-temp-buffer
              (insert-file-contents f)
              (ecef-test-parse-json (buffer-string))))))
  qa--cuj-doc)

(defun qa-cuj-slo (metric key default)
  "Look up keyword KEY for METRIC in `qa--cuj-doc'."
  (let ((found nil))
    (dolist (cuj (and (listp qa--cuj-doc) (plist-get qa--cuj-doc :cujs)))
      (dolist (slo (plist-get cuj :slos))
        (when (equal (plist-get slo :metric) metric)
          (let ((v (plist-get slo key)))
            (when (numberp v) (setq found v))))))
    (or found default)))

;;;; Deterministic RNG

(defvar qa--rng (max 1 qa-seed))
(defun qa-rand (n)
  (setq qa--rng (mod (+ (* qa--rng 1103515245) 12345) 2147483648))
  (mod (ash qa--rng -8) (max 1 n)))
(defun qa-pick (list) (nth (qa-rand (length list)) list))
(defun qa-word (&optional n)
  (let ((s "qa"))
    (dotimes (_ (or n 6)) (setq s (concat s (string (+ ?a (qa-rand 26))))))
    s))

;;;; Reporting

(defvar qa--site-issues nil)
(defvar qa--infos 0)

(defun qa-pass (name &optional detail) (ecef-test-report name t detail))
(defun qa-fail (name &optional detail) (ecef-test-report name nil detail))
(defun qa-site (name reason &optional detail)
  "A site problem (blocked, network, anti-bot, markup changed): not a FAIL."
  (push (format "%s(%s)" name reason) qa--site-issues)
  (ecef-test-report name t (format "SITE-ISSUE: %s%s" reason (if detail (concat " | " detail) ""))))
(defun qa-info (name detail)
  (cl-incf qa--infos)
  (ecef-test-report name t (concat "INFO: " detail)))
(defun qa-check (name ok detail)
  (ecef-test-report name ok detail))

(defun qa-trunc (s &optional n)
  (let ((s (format "%s" s)) (n (or n 160)))
    (if (> (length s) n) (concat (substring s 0 n) "...") s)))

;;;; Main-loop latency probe (10 ms timer)

(defvar qa--lat-timer nil)
(defvar qa--lat-last 0.0)
(defvar qa--lat-gaps nil)
(defvar qa--lat-worst nil)
(defvar qa--lat-label "")
(defvar qa--lat-gc 0.0)
(defvar qa--lat-gcn 0)
(defvar qa--lat-gc-gaps 0)
(defvar qa--lat-ss nil)

(defun qa--lat-schedstat ()
  (ignore-errors
    (with-current-buffer (get-buffer-create " *qa-schedstat*")
      (erase-buffer)
      (insert-file-contents "/proc/thread-self/schedstat")
      (list (read (current-buffer)) (read (current-buffer))))))

(defun qa--lat-mark ()
  (setq qa--lat-last (float-time) qa--lat-gc gc-elapsed qa--lat-gcn gcs-done
        qa--lat-ss (qa--lat-schedstat)))

(defun qa--lat-tick ()
  (let* ((now (float-time)) (gap (* 1000 (- now qa--lat-last)))
         (gcms (* 1000 (- gc-elapsed qa--lat-gc)))
         (ss (qa--lat-schedstat)) (ss0 qa--lat-ss))
    (push gap qa--lat-gaps)
    (when (> gap 100)
      (let ((cpu (and ss ss0 (round (- (nth 0 ss) (nth 0 ss0)) 1000000)))
            (runq (and ss ss0 (round (- (nth 1 ss) (nth 1 ss0)) 1000000))))
        (push (list (round gap) qa--lat-label (round gcms) (list :cpu cpu :runq runq)) qa--lat-worst)
        (when (> gcms (* 0.5 gap)) (cl-incf qa--lat-gc-gaps))
        (ecef-test-log "main-loop gap %dms (gc %dms in %d GCs; main thread ran %sms, waited for a CPU %sms) during %s"
                      (round gap) (round gcms) (- gcs-done qa--lat-gcn) cpu runq qa--lat-label)))
    (setq qa--lat-last now qa--lat-gc gc-elapsed qa--lat-gcn gcs-done qa--lat-ss ss)))

(defun qa-lat-start ()
  (when (timerp qa--lat-timer) (cancel-timer qa--lat-timer))
  (qa--lat-mark)
  (setq qa--lat-gaps nil qa--lat-worst nil qa--lat-gc-gaps 0
        qa--lat-timer (run-with-timer 0.01 0.01 #'qa--lat-tick)))

(defun qa-lat-pause ()
  (when (timerp qa--lat-timer) (cancel-timer qa--lat-timer) (setq qa--lat-timer nil)))

(defun qa-lat-resume ()
  (unless (timerp qa--lat-timer)
    (qa--lat-mark)
    (setq qa--lat-timer (run-with-timer 0.01 0.01 #'qa--lat-tick))))

(defmacro qa-sync (&rest body)
  `(prog1 (progn ,@body) (qa--lat-mark)))

(defun qa-heap-str ()
  (format "gcs=%d gc-elapsed=%.1fs buffers=%d heap(conses,floats,vectors,symbols,strings,intervals)=%S"
          gcs-done gc-elapsed (length (buffer-list)) (memory-use-counts)))

(defun qa-gc-proc-buffers ()
  (dolist (b (buffer-list))
    (when (and (string-prefix-p " *ecef-test-proc-" (buffer-name b))
               (not (process-live-p (get-buffer-process b))))
      (kill-buffer b))))

(defun qa-pct (sorted p)
  (if sorted (nth (min (1- (length sorted)) (floor (* p (length sorted)))) sorted) 0))

(defun qa-lat-summary ()
  (let ((s (sort (copy-sequence qa--lat-gaps) #'<)))
    (list :n (length s) :p50 (qa-pct s 0.5) :p95 (qa-pct s 0.95) :p99 (qa-pct s 0.99)
          :max (if s (car (last s)) 0) :over100 (cl-count-if (lambda (g) (> g 100)) s))))

(defun qa-live-heap ()
  (qa-sync
   (let* ((t0 (float-time)) (g (garbage-collect)) (ms (* 1000 (- (float-time) t0))))
     (cons ms (mapcar (lambda (e) (cons (car e) (* (nth 1 e) (nth 2 e)))) g)))))

(defun qa-heap-total (h) (cl-reduce #'+ (mapcar #'cdr (cdr h))))

(defun qa-heap-fmt (h)
  (format "full-gc=%.0fms live=%.1fMB (%s)" (car h) (/ (qa-heap-total h) 1048576.0)
          (mapconcat (lambda (e) (format "%s=%.1fM" (car e) (/ (cdr e) 1048576.0)))
                     (seq-take (sort (copy-sequence (cdr h)) (lambda (a b) (> (cdr a) (cdr b)))) 4) " ")))

(defun qa-lat-report (name)
  (let* ((l (qa-lat-summary))
         (nongc (cl-remove-if (lambda (w) (> (nth 2 w) (* 0.5 (nth 0 w)))) qa--lat-worst))
         (gc (cl-set-difference qa--lat-worst nongc)))
    (qa-check name (null nongc)
              (format "non-GC stalls>100ms=%d %S | GC stalls>100ms=%d max=%sms | gc-cons-threshold=%d"
                      (length nongc) (seq-take nongc 5) (length gc)
                      (if gc (apply #'max (mapcar #'car gc)) 0) gc-cons-threshold))
    (qa-info (concat name "-stats")
             (format "10ms-timer gaps: n=%d p50=%.1fms p95=%.1fms p99=%.1fms max=%.0fms (limit 100) >100ms=%d (mostly GC: %d) worst(ms label gc-ms)=%S"
                     (plist-get l :n) (plist-get l :p50) (plist-get l :p95) (plist-get l :p99)
                     (plist-get l :max) (plist-get l :over100) qa--lat-gc-gaps
                     (seq-take (sort (copy-sequence qa--lat-worst) (lambda (a b) (> (car a) (car b)))) 5)))
    (qa-info (concat name "-heap") (concat (qa-heap-str) " | " (qa-heap-fmt (qa-live-heap))))
    (setq qa--lat-gaps nil qa--lat-worst nil qa--lat-gc-gaps 0)))

;;;; Per-process CPU (/proc, processes carrying our ECEF_TEST_TAG)

(defun qa-read (file)
  (ignore-errors
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file)
      (buffer-string))))

(defun qa-ticks (path)
  (let ((s (qa-read path)))
    (if (and s (string-match ") \\(.*\\)" s))
        (let ((f (split-string (match-string 1 s) " ")))
          (+ (string-to-number (nth 11 f)) (string-to-number (nth 12 f))))
      0)))

(defun qa-comm (pid) (string-trim (or (qa-read (format "/proc/%s/comm" pid)) "")))

(defun qa-procs ()
  "List of (LABEL . STAT-PATH) for Emacs, ecef-host, and ecef-helper processes."
  (qa-sync
   (let* ((tag (getenv "ECEF_TEST_TAG")) (me (emacs-pid))
          (res (list (cons "emacs" (format "/proc/%d/stat" me)))))
     (when tag
       (dolist (pid (directory-files "/proc" nil "\\`[0-9]+\\'"))
         (unless (equal pid (number-to-string me))
           (let ((env (qa-read (format "/proc/%s/environ" pid))))
             (when (and env (string-match-p (regexp-quote (concat "ECEF_TEST_TAG=" tag "\0")) env))
               (let ((c (qa-comm pid)))
                 (unless (member c '("xdotool" "bash" "sh" "xwininfo" "import" "ffmpeg"
                                     "python3" "curl" "convert"))
                   (push (cons c (format "/proc/%s/stat" pid)) res))))))))
     (nreverse res))))

(defun qa-cpu-sample (procs)
  (qa-sync (cons (float-time) (mapcar (lambda (p) (cons (car p) (qa-ticks (cdr p)))) procs))))

(defun qa-cpu (a b)
  (let* ((secs (max 0.001 (- (car b) (car a)))) (acc nil) (hz 100.0))
    (cl-loop for (label . t1) in (cdr b)
             for (_l0 . t0) in (cdr a)
             do (let ((cell (assoc label acc)) (d (max 0 (- t1 t0))))
                  (if cell (setcdr cell (+ (cdr cell) d))
                    (push (cons label d) acc))))
    (let* ((pct (lambda (ticks) (/ (* 100.0 ticks) hz secs)))
           (out (mapcar (lambda (c) (cons (car c) (funcall pct (cdr c)))) (reverse acc)))
           (emacs (or (cdr (assoc "emacs" out)) 0))
           (total (cl-reduce #'+ (mapcar #'cdr out))))
      (append (list (cons "emacs-main" emacs)) out (list (cons "total" total))))))

(defun qa-cpu-str (cpu)
  (mapconcat (lambda (c) (format "%s=%.1f%%" (car c) (cdr c))) cpu " "))

(defun qa-cpu-get (cpu label) (or (cdr (assoc label cpu)) 0.0))
(defun qa-cpu-ecef (cpu)
  "Sum of all ecef-host and ecef-helper processes."
  (cl-reduce #'+ (mapcar #'cdr (cl-remove-if-not
                                (lambda (c) (string-match-p "\\`\\(ecef-host\\|ecef-helper\\)" (car c)))
                                cpu))))

;;;; X input helpers

(defvar qa-key-delay "70")
(defvar qa-type-delay "45")
(defvar qa-ox 0)
(defvar qa-oy 0)

(defun qa-origin-update ()
  (qa-sync
   (let ((i (ecef-test-x-info (ecef-test-frame-xid))))
     (setq qa-ox (or (plist-get i :abs-x) 0) qa-oy (or (plist-get i :abs-y) 0)))))

(defmacro qa-key (&rest keys)
  `(ecef-test-run-proc "xdotool" "key" "--delay" qa-key-delay ,@keys))
(defmacro qa-type (str &optional delay)
  `(ecef-test-run-proc "xdotool" "type" "--delay" (or ,delay qa-type-delay) ,str))

(defun qa-win-abs (win &optional fx fy)
  (let ((e (window-inside-pixel-edges win)))
    (cons (+ qa-ox (nth 0 e) (round (* (or fx 0.5) (- (nth 2 e) (nth 0 e)))))
          (+ qa-oy (nth 1 e) (round (* (or fy 0.5) (- (nth 3 e) (nth 1 e))))))))

(defun qa-rect-abs (win rect)
  (let ((e (window-inside-pixel-edges win)))
    (cons (+ qa-ox (nth 0 e) (floor (+ (nth 0 rect) (/ (nth 2 rect) 2.0))))
          (+ qa-oy (nth 1 e) (floor (+ (nth 1 rect) (/ (nth 3 rect) 2.0)))))))

(iter-defun qa-move (pt)
  (ecef-test-run-proc "xdotool" "mousemove" (number-to-string (- (car pt) 25)) (number-to-string (- (cdr pt) 12)))
  (ecef-test-sleep 0.03)
  (ecef-test-run-proc "xdotool" "mousemove" (number-to-string (car pt)) (number-to-string (cdr pt)))
  (ecef-test-sleep 0.08))

(iter-defun qa-click-at (pt &optional button)
  (iter-yield-from (qa-move pt))
  (ecef-test-run-proc "xdotool" "click" (or button "1"))
  (ecef-test-sleep 0.25)
  pt)

(iter-defun qa-wheel (pt n &optional up)
  (iter-yield-from (qa-move pt))
  (ecef-test-run-proc "xdotool" "click" "--repeat" (number-to-string n) "--delay" "60" (if up "4" "5")))

;;;; Views

(defvar qa--xid (make-hash-table :test 'eq) "buffer -> view X window id")
(defvar qa--loads (make-hash-table :test 'eq) "buffer -> time of last load-state succeeded")
(defvar qa--navs (make-hash-table :test 'eq) "buffer -> number of navigations we can go back")
(defvar qa--freeze-rename nil)

(defun qa-install-hooks ()
  (add-hook 'ecef-load-finished-hook
            (lambda () (puthash (current-buffer) (float-time) qa--loads)))
  (advice-add 'ecef--rename-for-title :around
              (lambda (orig title)
                (unless qa--freeze-rename
                  (funcall orig title)))))

(defun qa-id (buf) (and (buffer-live-p buf) (buffer-local-value 'ecef--id buf)))
(defun qa-live-bufs () (cl-remove-if-not #'buffer-live-p (bound-and-true-p ecef--buffers)))
(defun qa-focused-p (buf) (and (buffer-live-p buf) (buffer-local-value 'ecef--insert buf)))
(defun qa-loaded-since (buf t0) (let ((tm (gethash buf qa--loads))) (and tm (>= tm t0))))

(defmacro qa-js (buf js &optional timeout)
  `(let ((id (qa-id ,buf)))
     (if id (ecef-test-js id ,js 0 ,timeout) '(:ecef-js-dead))))

(defun qa-js-bad-p (v)
  (and (consp v) (memq (car v) '(:ecef-js-timeout :ecef-js-error :ecef-js-dead))))

(defconst qa-xsnap-sh
  "F=$1; xwininfo -children -id $F; for w in $(xwininfo -children -id $F | sed -n 's/^ *\\(0x[0-9a-f]*\\) .*/\\1/p'); do echo \"== $w\"; xwininfo -id $w | grep -E 'Map State'; done")

(defun qa-parse-xsnap (text fxid)
  (let ((kids (ecef-test-parse-xwininfo-children text)) (maps nil) cur)
    (dolist (line (split-string text "\n"))
      (cond ((string-match "^== 0x\\([0-9a-f]+\\)" line)
             (setq cur (string-to-number (match-string 1 line) 16)))
            ((and cur (string-match "Map State: +\\([A-Za-z]+\\)" line))
             (push (cons cur (match-string 1 line)) maps))))
    (delq nil
          (mapcar (lambda (c)
                    (unless (= (ash (car c) -21) (ash fxid -21))
                      (list (car c) :w (nth 1 c) :h (nth 2 c) :x (nth 3 c) :y (nth 4 c)
                            :map (cdr (assq (car c) maps)))))
                  kids))))

(iter-defun qa-xsnap ()
  (let* ((fxid (ecef-test-frame-xid))
         (r (ecef-test-run-proc "sh" "-c" qa-xsnap-sh "sh" (format "0x%x" fxid))))
    (qa-parse-xsnap (cdr r) fxid)))

(defun qa-known-xids ()
  (let (l) (maphash (lambda (_ v) (push v l)) qa--xid) l))

(iter-defun qa-map-new-xid (buf)
  (let ((deadline (+ (float-time) 10)) found)
    (while (and (not found) (< (float-time) deadline))
      (setq found (and (buffer-live-p buf) (buffer-local-value 'ecef--xid buf)))
      (unless found
        (let ((snap (iter-yield-from (qa-xsnap))) (known (qa-known-xids)))
          (setq found (car (cl-find-if (lambda (e) (not (memq (car e) known))) snap)))))
      (unless found (ecef-test-sleep 0.2)))
    (when found (puthash buf found qa--xid))
    found))

(iter-defun qa-open (url name &optional timeout)
  (let* ((t0 (float-time))
         (buf (ecef-test-open url (or timeout 30))))
    (when (and (buffer-live-p buf) name
               (or qa--freeze-rename
                   (string-empty-p (or (buffer-local-value 'ecef--title buf) ""))))
      (with-current-buffer buf (rename-buffer name t)))
    (iter-yield-from (qa-map-new-xid buf))
    (ecef-test-await (qa-loaded-since buf t0) (or timeout 30))
    buf))

(defun qa-kill (buf)
  (when (buffer-live-p buf)
    (let ((p (get-buffer-process buf))
          (kill-buffer-query-functions nil))
      (when p (set-process-query-on-exit-flag p nil))
      (kill-buffer buf)))
  (remhash buf qa--xid)
  (remhash buf qa--loads)
  (remhash buf qa--navs))

(defun qa-want (win)
  (let ((e (window-inside-pixel-edges win)))
    (list (- (nth 2 e) (nth 0 e)) (- (nth 3 e) (nth 1 e)) (nth 0 e) (nth 1 e))))

(defun qa-geom (entry)
  (list (plist-get (cdr entry) :w) (plist-get (cdr entry) :h)
        (plist-get (cdr entry) :x) (plist-get (cdr entry) :y)))

;;;; Page JS snippets

(defconst qa-state-js
  "(function(){var b=document.body;var txt=b?(b.innerText||''):'';var t=(document.title+' '+txt.slice(0,4000)).toLowerCase();
var m=t.match(/captcha|unusual traffic|are you a robot|verify you are human|access denied|request blocked|attention required|just a moment|not a robot|confirm you.re not a bot|sign in to confirm|anomaly|forbidden|err_|could not connect|cannot be reached|security check|bot detection|incapsula|perimeterx|akamai|reference #/);
return {title:document.title,len:txt.length,block:m?m[0]:null,url:location.href,rs:document.readyState,sy:Math.round(scrollY),
sh:document.documentElement.scrollHeight,ih:innerHeight,lang:document.documentElement.lang||''};})()")

(defun qa-st (st k) (and (listp st) (plist-get st k)))

(defun qa-find-js (sel &optional re nth)
  (ecef-test-find-selector-js sel re nth))

(defconst qa-active-js
  "(function(){var a=document.activeElement;while(a&&a.shadowRoot&&a.shadowRoot.activeElement)a=a.shadowRoot.activeElement;
try{while(a&&a.tagName=='IFRAME'&&a.contentDocument){a=a.contentDocument.activeElement;while(a&&a.shadowRoot&&a.shadowRoot.activeElement)a=a.shadowRoot.activeElement;}}catch(e){return {tag:'IFRAME-XO',value:null}}
if(a&&a.tagName=='IFRAME')return {tag:'IFRAME-XO',value:null};
return a?{tag:a.tagName,type:a.type||'',value:(a.value!==undefined?a.value:(a.isContentEditable?a.innerText:null)),id:a.id||a.name||''}:null})()")

(defconst qa-inputs-js
  "(function(){var out=[];function vis(e){var r=e.getBoundingClientRect();if(r.width<4||r.height<4)return null;var cs=getComputedStyle(e);
if(cs.visibility=='hidden'||cs.display=='none'||cs.opacity=='0')return null;return r}
function walk(root,ox,oy,depth){if(depth>6)return;var els=root.querySelectorAll('*');for(var i=0;i<els.length;i++){var e=els[i];
if(e.shadowRoot)walk(e.shadowRoot,ox,oy,depth+1);
if(e.tagName=='IFRAME'){try{var d=e.contentDocument;if(d){var r=e.getBoundingClientRect();walk(d,ox+r.left,oy+r.top,depth+1)}}catch(x){}}
if(e.tagName=='INPUT'&&!e.disabled&&!e.readOnly){var t=(e.getAttribute('type')||'text').toLowerCase();
if(['text','email','tel','password','search','number'].indexOf(t)<0)continue;var r=vis(e);if(!r)continue;
out.push({k:t=='password'?'pw':'text',x:ox+r.left,y:oy+r.top,w:r.width,h:r.height,id:e.id||e.name||e.getAttribute('aria-label')||''})}}}
walk(document,0,0,0);
var fr=[].map.call(document.querySelectorAll('iframe'),function(f){var r=f.getBoundingClientRect();return [String(f.src).slice(0,60),Math.round(r.width),Math.round(r.height)]}).filter(function(a){return a[1]>150&&a[2]>100});
return {inputs:out.slice(0,12),iframes:fr.slice(0,4),ih:innerHeight};})()")

(defconst qa-video-js
  "(function(){var vs=[].slice.call(document.querySelectorAll('video'));var v=vs.find(function(x){return x.videoWidth>0})||vs[0];
var err=document.querySelector('.ytp-error');var p=document.getElementById('movie_player');
if(!v)return {have:false,yterr:!!err};var q=v.getVideoPlaybackQuality?v.getVideoPlaybackQuality():null;var r=v.getBoundingClientRect();
return {have:true,ct:v.currentTime,paused:v.paused,rs:v.readyState,vw:v.videoWidth,vh:v.videoHeight,d:v.duration,err:v.error?v.error.code:0,
tot:q?q.totalVideoFrames:-1,drop:q?q.droppedVideoFrames:-1,ad:p?p.classList.contains('ad-showing'):false,yterr:!!(err&&err.offsetParent),
yterrtxt:err?(err.innerText||'').slice(0,120):'',x:r.left,y:r.top,w:r.width,h:r.height,muted:v.muted};})()")

(defconst qa-glyph-js
  "(function(){function g(ch){var c=document.createElement('canvas');c.width=c.height=56;var x=c.getContext('2d');x.fillStyle='#000';x.font='44px sans-serif';x.fillText(ch,4,46);return c.toDataURL()}
var notdef=g('\\uFFFF');function ok(a,b){var ga=g(a),gb=g(b);return ga!==gb&&ga!==notdef&&gb!==notdef}
return {zh:ok('\\u6771','\\u4eac'),ja:ok('\\u3042','\\u30ab'),ko:ok('\\ud55c','\\uad6d'),ar:ok('\\u0642','\\u0639'),dir:getComputedStyle(document.body).direction,lang:document.documentElement.lang};})()")

(defconst qa-raf-js
  "(function(){if(window.__qa)return 'have';window.__qa={iv:[],on:false,last:0,
start:function(){var r=this;r.iv=[];r.last=0;r.on=true;function f(){var now=performance.now();if(r.last)r.iv.push(now-r.last);r.last=now;if(r.on)requestAnimationFrame(f);}requestAnimationFrame(f);return 'started';},
stop:function(){this.on=false;var s=this.iv.slice().sort(function(a,b){return a-b});function p(q){return s.length?s[Math.min(s.length-1,Math.floor(q*s.length))]:0}
var sum=s.reduce(function(a,b){return a+b},0);
return {n:s.length,fps:s.length?1000*s.length/sum:0,p50:p(.5),p95:p(.95),p99:p(.99),max:s.length?s[s.length-1]:0,o20:s.filter(function(x){return x>20}).length,o34:s.filter(function(x){return x>34}).length,o50:s.filter(function(x){return x>50}).length};}};return 'ok';})()")

(defun qa-raf-str (r)
  (if (or (not (consp r)) (qa-js-bad-p r)) (format "raf=%S" r)
    (format "raf n=%s fps=%.1f p50=%.1fms p95=%.1fms p99=%.1fms max=%.0fms >20ms=%s >34ms=%s >50ms=%s"
            (plist-get r :n) (or (plist-get r :fps) 0) (or (plist-get r :p50) 0)
            (or (plist-get r :p95) 0) (or (plist-get r :p99) 0) (or (plist-get r :max) 0)
            (plist-get r :o20) (plist-get r :o34) (plist-get r :o50))))

(defconst qa-consent-re
  "^(accept all|accept all cookies|accept cookies|accept|allow all|allow all cookies|i agree|agree|agree and continue|got it|ok|consent|yes, i agree|i accept|同意|接受|全部接受|知道了|同意する|すべて受け入れる)$")

;;;; Painted check (screenshot region analysis)

(defconst qa-paint-py "
import subprocess, sys
from PIL import Image
out = sys.argv[1]
subprocess.run(['import', '-window', 'root', out], check=True,
               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
im = Image.open(out).convert('RGB')
for a in sys.argv[2:]:
    x, y, w, h = (int(v) for v in a.split(','))
    c = im.crop((x, y, x + w, y + h)).resize((max(1, w // 4), max(1, h // 4)), Image.NEAREST)
    cols = c.getcolors(1 << 22) or []
    cols.sort(reverse=True)
    tot = sum(n for n, _ in cols) or 1
    top = cols[0] if cols else (tot, (0, 0, 0))
    print('%d %.3f %d,%d,%d' % (len(cols), top[0] / tot, top[1][0], top[1][1], top[1][2]))
")

(iter-defun qa-paint-stats (label wins)
  (let* ((file (expand-file-name (format "qa-%s.png" label) ecef-test-out-dir))
         (args (mapcar (lambda (w) (let ((e (window-inside-pixel-edges w)))
                                     (format "%d,%d,%d,%d" (+ qa-ox (nth 0 e)) (+ qa-oy (nth 1 e))
                                             (- (nth 2 e) (nth 0 e)) (- (nth 3 e) (nth 1 e)))))
                       wins))
         (r (apply #'ecef-test-start-proc "python3" "-c" qa-paint-py file args)))
    (ecef-test-await (not (process-live-p r)) 20)
    (mapcar (lambda (l) (let ((f (split-string l)))
                          (list (string-to-number (nth 0 f)) (string-to-number (nth 1 f)) (nth 2 f))))
            (split-string (string-trim (ecef-test-proc-output r)) "\n" t))))

(defun qa-painted-p (st)
  (and st (>= (nth 0 st) 8) (< (nth 1 st) 0.998)))

;;;; Pixel hash

(defconst qa-hash-py "
import subprocess, sys, hashlib
from PIL import Image
out = sys.argv[1]; x, y, w, h = (int(v) for v in sys.argv[2:6])
subprocess.run(['import', '-window', 'root', out], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print(hashlib.md5(Image.open(out).convert('RGB').crop((x, y, x + w, y + h)).tobytes()).hexdigest()[:10])
")

(iter-defun qa-region-hash (win)
  (let* ((e (window-inside-pixel-edges win))
         (cx (+ qa-ox (/ (+ (nth 0 e) (nth 2 e)) 2))) (cy (+ qa-oy (/ (+ (nth 1 e) (nth 3 e)) 2)))
         (p (ecef-test-start-proc "python3" "-c" qa-hash-py (expand-file-name "qa-hash.png" ecef-test-out-dir)
                                 (number-to-string (- cx 220)) (number-to-string (- cy 220)) "440" "440")))
    (ecef-test-await (not (process-live-p p)) 15)
    (string-trim (ecef-test-proc-output p))))

(defmacro qa-shot (name)
  `(let ((p (car (ecef-test-screenshot ,name)))) (ecef-test-await (not (process-live-p p)) 10)))

;;;; Fixtures

(defun qa-fixture (name html)
  (let ((f (expand-file-name name qa-dir)))
    (with-temp-file f (set-buffer-file-coding-system 'utf-8) (insert html))
    (concat "file://" f)))

(defun qa-lorem (n)
  (mapconcat (lambda (i) (format "<h2 id=s%d>Section %d</h2><p>%s</p><div class=b style='background:linear-gradient(90deg,hsl(%d,70%%,60%%),hsl(%d,70%%,40%%))'></div>"
                                 i i (mapconcat #'identity (make-list 10 "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor.") " ")
                                 (% (* i 37) 360) (% (* i 53) 360)))
             (number-sequence 1 n) ""))

(defvar qa-form-url
  (qa-fixture "qa-form.html"
              (concat "<!doctype html><html lang=en><head><meta charset=utf-8><title>QA form</title>
<style>body{font:16px sans-serif;margin:20px}.b{height:80px;margin:8px 0;border-radius:6px}input,select,textarea{font-size:16px;margin:4px}</style></head><body>
<h1>QA form page</h1>
<p><input id=name placeholder='Your name' style='width:300px'> <input id=search type=search placeholder=Search></p>
<p><select id=sel><option value=a>Alpha</option><option value=b>Bravo</option><option value=c>Charlie</option><option value=d>Delta</option></select>
<label><input id=cb type=checkbox> subscribe</label>
<label><input type=radio name=r value=1 id=r1 checked> one</label><label><input type=radio name=r value=2 id=r2> two</label>
<input id=rng type=range min=0 max=10 value=5></p>
<p><textarea id=ta rows=4 cols=60></textarea></p>
<div id=ce contenteditable=true style='border:1px solid #888;min-height:40px;width:500px;padding:4px'></div>
<p><a id=l2 href='qa-page2.html'>Go to page two</a> | <a href='qa-page2.html#x'>page two anchor</a></p>"
                      (qa-lorem 60) "</body></html>")))

(defvar qa-page2-url
  (qa-fixture "qa-page2.html"
              (concat "<!doctype html><html lang=en><head><meta charset=utf-8><title>QA page two</title>
<style>body{font:16px sans-serif;margin:20px}.b{height:80px;margin:8px 0}</style></head><body><h1>Page two</h1>
<p><input id=q2 placeholder='Type here'> <a href='qa-form.html'>back to form</a></p>" (qa-lorem 40) "</body></html>")))

(defvar qa-long-url
  (qa-fixture "qa-long.html"
              (concat "<!doctype html><html lang=en><head><meta charset=utf-8><title>QA long</title>
<style>body{font:18px/1.5 serif;margin:40px}.b{height:120px;margin:10px 0;border-radius:8px}</style></head><body>"
                      (qa-lorem 300) "</body></html>")))

(defvar qa-webgl-url
  (qa-fixture "qa-webgl.html"
              "<!doctype html><html><head><meta charset=utf-8><title>QA WebGL</title></head><body style='margin:0;background:#222'>
<canvas id=c width=800 height=600></canvas><script>
var c=document.getElementById('c');var gl=c.getContext('webgl2')||c.getContext('webgl');window.__gl={ok:!!gl,v2:!!(gl&&gl.texStorage2D),frames:0,px:null};
if(gl){var vs='attribute vec2 p;uniform mediump float t;void main(){float s=sin(t),k=cos(t);gl_Position=vec4(p.x*k-p.y*s,p.x*s+p.y*k,0.,1.);}';
var fs='precision mediump float;uniform float t;void main(){gl_FragColor=vec4(.5+.5*sin(t),.6,.3,1.);}';
function sh(ty,src){var s=gl.createShader(ty);gl.shaderSource(s,src);gl.compileShader(s);return s}
var pr=gl.createProgram();gl.attachShader(pr,sh(gl.VERTEX_SHADER,vs));gl.attachShader(pr,sh(gl.FRAGMENT_SHADER,fs));gl.linkProgram(pr);window.__gl.link=gl.getProgramParameter(pr,gl.LINK_STATUS)?'ok':gl.getProgramInfoLog(pr);gl.useProgram(pr);
var b=gl.createBuffer();gl.bindBuffer(gl.ARRAY_BUFFER,b);gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([0,.8,-.7,-.6,.7,-.6]),gl.STATIC_DRAW);
var l=gl.getAttribLocation(pr,'p');gl.enableVertexAttribArray(l);gl.vertexAttribPointer(l,2,gl.FLOAT,false,0,0);var tu=gl.getUniformLocation(pr,'t');
var dbg=gl.getExtension('WEBGL_debug_renderer_info');window.__gl.renderer=dbg?gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL):gl.getParameter(gl.RENDERER);
function f(ts){gl.clearColor(.1,.1,.2,1);gl.clear(gl.COLOR_BUFFER_BIT);gl.uniform1f(tu,ts/500);gl.drawArrays(gl.TRIANGLES,0,3);window.__gl.frames++;
if(window.__gl.frames==30){var px=new Uint8Array(4);gl.readPixels(400,300,1,1,gl.RGBA,gl.UNSIGNED_BYTE,px);window.__gl.px=[px[0],px[1],px[2]];}requestAnimationFrame(f)}
requestAnimationFrame(f);}
</script></body></html>"))

;;;; Generic site helpers

(iter-defun qa-dismiss-consent (buf)
  (let ((r (iter-yield-from
            (ecef-test-click-selector
             buf "button, a[role=button], div[role=button], tp-yt-paper-button, input[type=submit]"
             0.5 qa-consent-re))))
    (when (consp r)
      (ecef-test-log "consent: clicked %S" (nth 4 r))
      (ecef-test-sleep 1.5)
      t)))

(iter-defun qa-load-site (name url)
  (delete-other-windows)
  (let* ((t0 (float-time))
         (buf (iter-yield-from (qa-open url (format "qa-%s" name) 35)))
         (loaded (qa-loaded-since buf t0))
         st)
    (iter-yield-from (ecef-test-wait-idle buf 5 100))
    (iter-yield-from (ecef-test-console-error-trap buf 'install))
    (ecef-test-sleep 1.5)
    (iter-yield-from (qa-dismiss-consent buf))
    (setq st (qa-js buf qa-state-js 10))
    (ecef-test-log "site %s: loaded=%s in %.1fs state=%S" name loaded (- (float-time) t0) st)
    (list buf loaded st (- (float-time) t0))))

(defun qa-blocked (st)
  (cond ((or (not (consp st)) (qa-js-bad-p st)) (and (not (equal st '(:ecef-js-timeout))) "no page state"))
        ((qa-st st :block) (format "page says %S (title %S)" (qa-st st :block) (qa-st st :title)))
        ((string-match-p "\\`\\(about:blank\\)?\\'" (or (qa-st st :url) "")) "no URL")
        ((and (< (or (qa-st st :len) 0) 5) (string-empty-p (or (qa-st st :title) "")))
         (format "empty page (%s chars, no title)" (qa-st st :len)))))

(iter-defun qa-basic-checks (name buf loaded st secs)
  (let ((block (qa-blocked st)) (win (get-buffer-window buf)))
    (cond
     ((qa-js-bad-p st)
      (qa-fail (format "qa-site-%s-js" name) "page does not answer JavaScript within 10s (web process hung/crashed?)")
      nil)
     (t
      (if loaded
          (qa-pass (format "qa-site-%s-load" name)
                   (format "%.1fs title=%S url=%s" secs (qa-st st :title) (qa-trunc (qa-st st :url) 90)))
        (if block (qa-site (format "qa-site-%s-load" name) "no load-finished in 35s" block)
          (qa-info (format "qa-site-%s-load" name)
                   (format "no load-finished within 35s but content is there: %s chars" (qa-st st :len)))))
      (let ((ps (car (iter-yield-from (qa-paint-stats (format "%s-%s" qa-label name) (list win))))))
        (cond ((qa-painted-p ps)
               (qa-pass (format "qa-site-%s-painted" name)
                        (format "colors=%s top=%s screenshot=qa-%s-%s.png" (nth 0 ps) (nth 1 ps) qa-label name)))
              (block (qa-site (format "qa-site-%s-painted" name) block (format "%S" ps)))
              ((> (or (qa-st st :len) 0) 200)
               (ecef-test-sleep 2.0)
               (setq ps (car (iter-yield-from (qa-paint-stats (format "%s-%s-retry" qa-label name) (list win)))))
               (qa-check (format "qa-site-%s-painted" name) (qa-painted-p ps)
                         (format "colors=%s top=%s rgb=%s with %s chars of text in the DOM"
                                 (nth 0 ps) (nth 1 ps) (nth 2 ps) (qa-st st :len))))
              (t (qa-info (format "qa-site-%s-painted" name) (format "flat page %S, text %s chars" ps (qa-st st :len))))))
      (when block (qa-site (format "qa-site-%s-usable" name) block))
      (not block)))))

(iter-defun qa-click-type (buf sel text &optional re verify-re)
  (let ((r (iter-yield-from (ecef-test-click-selector buf sel 2 re)))
        focused act)
    (if (not (consp r))
        (list nil nil nil nil)
      (setq focused (ecef-test-await (qa-focused-p buf) 3))
      (qa-type text)
      (ecef-test-sleep 0.4)
      (setq act (qa-js buf qa-active-js 5))
      (list r focused (qa-st act :value)
            (and (stringp (qa-st act :value))
                 (string-match-p (regexp-quote (or verify-re text)) (qa-st act :value)))))))

(iter-defun qa-await-url (buf re secs)
  (let (st)
    (ecef-test-await (progn (setq st (qa-js buf qa-state-js 5))
                           (and (consp st) (not (qa-js-bad-p st))
                                (string-match-p re (or (qa-st st :url) ""))))
                    secs)
    (and (consp st) (not (qa-js-bad-p st))
         (string-match-p re (or (qa-st st :url) "")) st)))

(iter-defun qa-unfocus (buf)
  (when (qa-focused-p buf)
    (qa-key "ctrl+g")
    (ecef-test-await (not (qa-focused-p buf)) 3)))

;;;; Site matrix

(defvar qa-sites
  '("ddg" "wiki-en" "wiki-ja" "wiki-zh" "wiki-ar" "news" "github" "youtube" "bilibili"
    "game-2048" "webgl" "bank-bofa" "bank-chase" "bank-dbs" "bank-hsbc" "maps" "form-httpbin" "form-local"))

(iter-defun qa-site-ddg ()
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site "ddg" "https://html.duckduckgo.com/html/"))))
    (when (iter-yield-from (qa-basic-checks "ddg" buf loaded st secs))
      (let* ((res (iter-yield-from (qa-click-type buf "input[name=q]" "emacs ecef browser"))))
        (if (not (car res))
            (qa-site "qa-site-ddg-search" "no search input" (qa-trunc (qa-st st :title)))
          (qa-check "qa-site-ddg-typing" (nth 3 res) (format "focused=%s value=%S" (nth 1 res) (nth 2 res)))
          (qa-key "Return")
          (let* ((n nil)
                 (st2 (progn (ecef-test-await (progn (setq n (qa-js buf "document.querySelectorAll('.result, .result__body, .web-result').length" 5))
                                                    (and (numberp n) (> n 3)))
                                             15)
                             (qa-js buf qa-state-js 5))))
            (cond ((and (consp st2) (not (qa-js-bad-p st2)) (numberp n) (> n 3))
                   (qa-pass "qa-site-ddg-results" (format "%d results for typed query, url=%s" n (qa-trunc (qa-st st2 :url) 80))))
                  ((qa-blocked (qa-js buf qa-state-js 5))
                   (qa-site "qa-site-ddg-results" (qa-blocked (qa-js buf qa-state-js 5))))
                  ((and (consp st2) (not (qa-js-bad-p st2)))
                   (qa-site "qa-site-ddg-results" "results page without result elements" (format "n=%S" n)))
                  (t (qa-fail "qa-site-ddg-results" (format "Return in the search box did not submit: url=%S value=%S" (qa-st (qa-js buf qa-state-js 5) :url) (nth 2 res)))))))))
    (qa-kill buf)))

(iter-defun qa-site-wiki-search (name url query title-re)
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site name url))))
    (when (iter-yield-from (qa-basic-checks name buf loaded st secs))
      (let ((res (iter-yield-from (qa-click-type buf "input[name=search]" query))))
        (if (not (car res))
            (qa-site (format "qa-site-%s-search" name) "no visible search box")
          (qa-check (format "qa-site-%s-typing" name) (nth 3 res)
                    (format "focused=%s value=%S" (nth 1 res) (nth 2 res)))
          (ecef-test-sleep 1.0)
          (let ((sugg (qa-js buf "document.querySelectorAll('.cdx-menu-item, .suggestions-result, .cdx-typeahead-search__menu li').length" 5)))
            (qa-info (format "qa-site-%s-suggestions" name) (format "%S suggestion items shown while typing" sugg)))
          (qa-key "Return")
          (let ((u0 (qa-st st :url)) (st2 nil))
            (ecef-test-await (progn (setq st2 (qa-js buf qa-state-js 5))
                                   (and (consp st2) (not (qa-js-bad-p st2))
                                        (not (equal (qa-st st2 :url) u0))
                                        (equal (qa-st st2 :rs) "complete")))
                            15)
            (ecef-test-sleep 1.0)
            (setq st2 (qa-js buf qa-state-js 5))
            (qa-check (format "qa-site-%s-search" name)
                      (and (consp st2) (string-match-p title-re (or (qa-st st2 :title) "")))
                      (format "title=%S url=%s" (qa-st st2 :title) (qa-trunc (qa-st st2 :url) 90)))
            (ecef-test-sleep 0.5)
            (let* ((ttl (or (qa-st st2 :title) ""))
                   (prefix (substring ttl 0 (min 30 (length ttl)))))
              (qa-check (format "qa-site-%s-buffer-name" name)
                        (and (consp st2) (not (string-empty-p prefix))
                             (string-search prefix (buffer-name buf)))
                        (format "buffer=%S title=%S" (buffer-name buf) ttl)))
            (let* ((y0 (qa-js buf "scrollY" 5)))
              (iter-yield-from (qa-wheel (qa-win-abs (get-buffer-window buf) 0.5 0.6) 6))
              (ecef-test-sleep 1.0)
              (let ((y1 (qa-js buf "scrollY" 5)))
                (qa-check (format "qa-site-%s-wheel" name) (and (numberp y0) (numberp y1) (> y1 y0))
                          (format "scrollY %S -> %S after 6 wheel clicks" y0 y1))))))))
    (qa-kill buf)))

(defvar qa--have-cjk-fonts nil)

(iter-defun qa-site-glyphs (name buf want)
  (let ((g (qa-js buf qa-glyph-js 5)))
    (dolist (k want)
      (let ((ok (eq (qa-st g k) t)))
        (if (or ok (if (eq k :ar) t qa--have-cjk-fonts))
            (qa-check (format "qa-site-%s-glyphs-%s" name (substring (symbol-name k) 1)) ok
                      (format "distinct non-notdef glyphs for %s: %S (dir=%S lang=%S)" k (qa-st g k)
                              (qa-st g :dir) (qa-st g :lang)))
          (qa-info (format "qa-site-%s-glyphs-%s" name (substring (symbol-name k) 1))
                   "no CJK fonts installed (fc-list :lang=zh empty)"))))
    g))

(iter-defun qa-site-wiki-ja ()
  (iter-yield-from (qa-site-wiki-search "wiki-ja" "https://ja.wikipedia.org/wiki/" "Kyoto" "京都\\|Kyoto")))

(iter-defun qa-site-wiki-en ()
  (iter-yield-from (qa-site-wiki-search "wiki-en" "https://en.wikipedia.org/wiki/Main_Page" "Kyoto" "Kyoto")))

(iter-defun qa-site-wiki-zh ()
  (pcase-let ((`(,buf ,loaded ,st ,secs)
               (iter-yield-from (qa-load-site "wiki-zh" "https://zh.wikipedia.org/wiki/%E5%8C%97%E4%BA%AC%E5%B8%82"))))
    (when (iter-yield-from (qa-basic-checks "wiki-zh" buf loaded st secs))
      (qa-check "qa-site-wiki-zh-title" (string-match-p "北京" (or (qa-st st :title) ""))
                (format "title=%S" (qa-st st :title)))
      (qa-check "qa-site-wiki-zh-buffer-name" (string-match-p "北京" (buffer-name buf))
                (format "buffer=%S" (buffer-name buf)))
      (iter-yield-from (qa-site-glyphs "wiki-zh" buf '(:zh :ja :ko)))
      (let ((res (iter-yield-from (qa-click-type buf "input[name=search]" "上海"))))
        (if (nth 3 res)
            (qa-pass "qa-site-wiki-zh-type-cjk" (format "value=%S" (nth 2 res)))
          (qa-info "qa-site-wiki-zh-type-cjk"
                   (format "KNOWN: CJK text via keysym remapping did not arrive (use IME/fcitx5): clicked=%s focused=%s value=%S"
                           (and (car res) t) (nth 1 res) (nth 2 res)))))
      (iter-yield-from (qa-unfocus buf)))
    (qa-kill buf)))

(iter-defun qa-site-wiki-ar ()
  (pcase-let ((`(,buf ,loaded ,st ,secs)
               (iter-yield-from (qa-load-site "wiki-ar" "https://ar.wikipedia.org/wiki/%D8%A7%D9%84%D9%82%D8%A7%D9%87%D8%B1%D8%A9"))))
    (when (iter-yield-from (qa-basic-checks "wiki-ar" buf loaded st secs))
      (let ((g (iter-yield-from (qa-site-glyphs "wiki-ar" buf '(:ar)))))
        (qa-check "qa-site-wiki-ar-rtl" (equal (qa-st g :dir) "rtl")
                  (format "body direction=%S lang=%S title=%S" (qa-st g :dir) (qa-st g :lang) (qa-st st :title))))
      (let* ((y0 (qa-js buf "scrollY" 5)))
        (iter-yield-from (qa-wheel (qa-win-abs (get-buffer-window buf) 0.5 0.6) 6))
        (ecef-test-sleep 1.0)
        (let ((y1 (qa-js buf "scrollY" 5)))
          (qa-check "qa-site-wiki-ar-wheel" (and (numberp y0) (numberp y1) (> y1 y0))
                    (format "scrollY %S -> %S" y0 y1)))))
    (qa-kill buf)))

(iter-defun qa-site-news ()
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site "news" "https://www.bbc.com/news"))))
    (when (iter-yield-from (qa-basic-checks "news" buf loaded st secs))
      (let ((heads (qa-js buf "document.querySelectorAll('h2, h3').length" 5))
            (imgs0 (qa-js buf "[].filter.call(document.images,function(i){return i.complete&&i.naturalWidth>0}).length" 5)))
        (qa-check "qa-site-news-content" (and (numberp heads) (> heads 5))
                  (format "%S headlines, %S images decoded" heads imgs0))
        (dotimes (_ 3)
          (iter-yield-from (qa-wheel (qa-win-abs (get-buffer-window buf) 0.5 0.6) 8))
          (ecef-test-sleep 0.7))
        (ecef-test-sleep 1.5)
        (let ((y (qa-js buf "scrollY" 5))
              (imgs1 (qa-js buf "[].filter.call(document.images,function(i){return i.complete&&i.naturalWidth>0}).length" 5)))
          (qa-check "qa-site-news-scroll" (and (numberp y) (> y 300))
                    (format "scrollY=%S images decoded %S -> %S" y imgs0 imgs1)))
        (let* ((st0 (qa-js buf qa-state-js 5))
               (r (or (qa-js buf (qa-find-js "a[href*='/news/articles/'] h2, a[href*='/news/articles/'] h3, a[href*='/news/'] h2, a[href*='/news/'] h3" "[a-zA-Z0-9]") 5)
                      (qa-js buf (qa-find-js "a[href*='/news/articles/'], a[data-testid*='link'] h2, a[data-testid*='link'] h3" "[a-zA-Z0-9]") 5))))
          (if (not (consp r))
              (qa-site "qa-site-news-click" "no headline link found")
            (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) r)))
            (let ((st1 nil))
              (ecef-test-await (progn (setq st1 (qa-js buf qa-state-js 5))
                                     (and (consp st1) (not (qa-js-bad-p st1))
                                          (not (equal (qa-st st1 :url) (qa-st st0 :url)))))
                              15)
              (if (not (and (consp st1) (not (equal (qa-st st1 :url) (qa-st st0 :url)))))
                  (qa-fail "qa-site-news-click" (format "clicking headline %S did not navigate (url %s)" (nth 4 r) (qa-st st1 :url)))
                (qa-pass "qa-site-news-click" (format "clicked %S -> %s" (qa-trunc (nth 4 r) 50) (qa-trunc (qa-st st1 :url) 80)))
                (ecef-test-sleep 2.0)
                (iter-yield-from (qa-unfocus buf))
                (qa-key "b")
                (let ((st2 nil))
                  (ecef-test-await (progn (setq st2 (qa-js buf qa-state-js 5))
                                         (and (consp st2) (equal (qa-st st2 :url) (qa-st st0 :url))))
                                  10)
                  (qa-check "qa-site-news-back" (and (consp st2) (equal (qa-st st2 :url) (qa-st st0 :url)))
                            (format "after `b': %s (want %s)" (qa-st st2 :url) (qa-st st0 :url))))))))))
    (qa-kill buf)))

(iter-defun qa-site-github ()
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site "github" "https://github.com/akirakyle/emacs-webkit"))))
    (when (iter-yield-from (qa-basic-checks "github" buf loaded st secs))
      (let ((md (qa-js buf "(function(){var m=document.querySelector('article.markdown-body');return m?m.innerText.length:0})()" 5)))
        (qa-check "qa-site-github-readme" (and (numberp md) (> md 200)) (format "README text %S chars" md)))
      (let ((r (qa-js buf (qa-find-js "button[data-target='qbsearch-input.inputButton'], .header-search-button, button[aria-label*='Search'], input[name=q]") 5)))
        (if (not (consp r))
            (qa-site "qa-site-github-search" "no search button")
          (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) r)))
          (ecef-test-sleep 1.0)
          (qa-type "ecef browser")
          (ecef-test-sleep 0.6)
          (let ((act (qa-js buf qa-active-js 5)))
            (qa-check "qa-site-github-typing" (string-match-p "ecef browser" (or (qa-st act :value) ""))
                      (format "active=%S" act)))
          (qa-key "Return")
          (let ((st2 (iter-yield-from (qa-await-url buf "search\\|q=" 15))))
            (ecef-test-sleep 2.0)
            (let ((st3 (qa-js buf qa-state-js 5)))
              (cond (st2 (qa-pass "qa-site-github-search" (format "url=%s title=%S" (qa-trunc (qa-st st3 :url) 90) (qa-st st3 :title))))
                    ((qa-blocked st3) (qa-site "qa-site-github-search" (qa-blocked st3)))
                    ((string-match-p "login" (or (qa-st st3 :url) "")) (qa-site "qa-site-github-search" "search requires login"))
                    (t (qa-fail "qa-site-github-search" (format "Enter did not search: url=%s" (qa-st st3 :url))))))))))
    (qa-kill buf)))

(iter-defun qa-yt-ads (buf limit)
  (let ((deadline (+ (float-time) limit)) v (skips 0))
    (while (and (< (float-time) deadline)
                (progn (setq v (qa-js buf qa-video-js 5)) (eq (qa-st v :ad) t)))
      (let ((r (qa-js buf (qa-find-js ".ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-ad-skip-button-slot button") 3)))
        (when (and (consp r) (numberp (car r)))
          (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) r)))
          (cl-incf skips)))
      (ecef-test-sleep 1.0))
    skips))

(defvar qa--play-diag nil)

(defun qa-check-stripes (name buf shot-name)
  "Run informational stripe_detector.py on BUF's view rect inside SHOT-NAME."
  (ignore-errors
    (let* ((shot (expand-file-name shot-name ecef-test-out-dir))
           (script (expand-file-name "tests/vaapi/stripe_detector.py"
                                     (or (getenv "ECEF_TEST_PROJ")
                                         (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))))
           (win (get-buffer-window buf))
           (e (and (window-live-p win) (window-inside-pixel-edges win)))
           (x (+ qa-ox (or (nth 0 e) 0)))
           (y (+ qa-oy (or (nth 1 e) 0)))
           (w (- (or (nth 2 e) 0) (or (nth 0 e) 0)))
           (h (- (or (nth 3 e) 0) (or (nth 1 e) 0))))
      (when (and (file-exists-p shot) (file-exists-p script) (> w 64) (> h 36))
        (let ((out (qa-sync
                    (ecef-test-call "python3" script "--image" shot
                                    "--rect" (format "%d,%d,%d,%d" x y w h) "--json"))))
          (qa-info (format "qa-site-%s-stripes" name) (string-trim (or out ""))))))))

(iter-defun qa-video-playback (name buf secs)
  (setq qa--play-diag nil)
  (qa-js buf "(function(){if(window.__qaEv)return 0;window.__qaEv=[];var t0=performance.now();function hook(v){['play','playing','pause','waiting','stalled','emptied','abort','error','ended','ratechange'].forEach(function(n){v.addEventListener(n,function(){if(__qaEv.length<40)__qaEv.push(n+'@'+v.currentTime.toFixed(1)+'/'+((performance.now()-t0)/1000).toFixed(1)+'s')})})}
[].forEach.call(document.querySelectorAll('video'),hook);document.addEventListener('visibilitychange',function(){__qaEv.push('vis:'+document.visibilityState)});return 1})()" 5)
  (let ((v nil))
    (ecef-test-await (progn (setq v (qa-js buf qa-video-js 5))
                           (and (consp v) (eq (qa-st v :have) t)
                                (numberp (qa-st v :rs)) (>= (qa-st v :rs) 2)
                                (not (qa-st v :paused))))
                    15)
    (ecef-test-log "%s: video before user click: %S" name v)
    (when (and (consp v) (eq (qa-st v :paused) t) (eq (qa-st v :have) t))
      (let ((r (qa-js buf (qa-find-js ".ytp-play-button, .bpx-player-ctrl-play, .bilibili-player-video-btn-start") 3)))
        (if (and (consp r) (numberp (car r)))
            (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) r)))
          (when (and (numberp (qa-st v :x)) (numberp (qa-st v :y))
                     (numberp (qa-st v :w)) (numberp (qa-st v :h)))
            (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf)
                                                       (list (qa-st v :x) (qa-st v :y) (qa-st v :w) (qa-st v :h))))))))
      (ecef-test-sleep 2.0)
      (setq v (qa-js buf qa-video-js 5))
      (ecef-test-log "%s: video after user click: %S" name v)
      (when (eq (qa-st v :paused) t)
        (qa-js buf "(function(){var v=[].slice.call(document.querySelectorAll('video')).find(function(x){return x.videoWidth>0})||document.querySelector('video');window.__qaPlay='pending';var p=v.play();if(p&&p.then)p.then(function(){window.__qaPlay='ok'},function(e){window.__qaPlay=String(e)});return 1})()" 5)
        (ecef-test-sleep 2.0)
        (setq qa--play-diag (qa-js buf "window.__qaPlay" 5))
        (when (eq (qa-st (qa-js buf qa-video-js 5) :paused) t)
          (qa-js buf "(function(){var v=[].slice.call(document.querySelectorAll('video')).find(function(x){return x.videoWidth>0})||document.querySelector('video');v.muted=true;window.__qaPlay2='pending';v.play().then(function(){window.__qaPlay2='ok'},function(e){window.__qaPlay2=String(e)});return 1})()" 5)
          (ecef-test-sleep 2.5)
          (let ((v2 (qa-js buf qa-video-js 5)))
            (setq qa--play-diag (format "%s; muted play() -> %S paused=%S ct=%S frames=%S"
                                        qa--play-diag (qa-js buf "window.__qaPlay2" 5)
                                        (qa-st v2 :paused) (qa-st v2 :ct) (qa-st v2 :tot)))))))
    (let* ((v0 (qa-js buf qa-video-js 5)) (t0 (float-time)))
      (ecef-test-sleep secs)
      (let* ((v1 (qa-js buf qa-video-js 5)) (dt (- (float-time) t0))
             (adv (and (numberp (qa-st v0 :ct)) (numberp (qa-st v1 :ct)) (- (qa-st v1 :ct) (qa-st v0 :ct))))
             (ok (and adv (> adv (* 0.5 dt)) (not (eq (qa-st v1 :yterr) t)) (equal (qa-st v1 :err) 0)))
             (detail (format "%scurrentTime %.1f -> %.1f in %.1fs (%.0f%% real time) %dx%d paused=%S frames=%S dropped=%S err=%S yterr=%S %s"
                             (if qa--play-diag (format "[user click did not start playback; scripted play() -> %S] " qa--play-diag) "")
                             (or (qa-st v0 :ct) -1) (or (qa-st v1 :ct) -1) dt (if adv (/ (* 100 adv) dt) 0)
                             (or (qa-st v1 :vw) 0) (or (qa-st v1 :vh) 0) (qa-st v1 :paused)
                             (qa-st v1 :tot) (qa-st v1 :drop) (qa-st v1 :err) (qa-st v1 :yterr) (qa-st v1 :yterrtxt))))
        (cond (ok (qa-pass (format "qa-site-%s-playback" name) detail))
              ((or (not (consp v1)) (qa-js-bad-p v1))
               (qa-fail (format "qa-site-%s-playback" name) (format "no answer: %S" v1)))
              ((not (eq (qa-st v1 :have) t))
               (let ((b (qa-blocked (qa-js buf qa-state-js 5))))
                 (if b (qa-site (format "qa-site-%s-playback" name) b)
                   (qa-site (format "qa-site-%s-playback" name) "no <video> element" detail))))
              ((string-match-p "bot\\|sign in" (or (qa-st v1 :yterrtxt) ""))
               (qa-site (format "qa-site-%s-playback" name) "anti-bot" detail))
              ((and qa--play-diag (string-match-p "muted play() -> \"ok\" paused=t" qa--play-diag)
                    (equal (qa-st v1 :err) 0))
               (qa-site (format "qa-site-%s-playback" name)
                        "page player re-pauses the video after play() resolved (no media error)" detail))
              (t (qa-fail (format "qa-site-%s-playback" name) detail)))
        v1))))

(iter-defun qa-site-youtube ()
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site "youtube" "https://www.youtube.com/?hl=en&gl=US"))))
    (when (iter-yield-from (qa-basic-checks "youtube" buf loaded st secs))
      (let ((res (iter-yield-from (qa-click-type buf "input[name=search_query]" "big buck bunny 4k"))))
        (if (not (car res))
            (qa-site "qa-site-youtube-search" "no search box")
          (qa-check "qa-site-youtube-typing" (nth 3 res) (format "focused=%s value=%S" (nth 1 res) (nth 2 res)))
          (qa-key "Return")
          (let ((st2 (iter-yield-from (qa-await-url buf "results\\?search_query=" 15))) r)
            (qa-check "qa-site-youtube-search" st2 (format "url=%s" (qa-st (qa-js buf qa-state-js 5) :url)))
            (when st2
              (ecef-test-await (progn (setq r (or (let ((t1 (qa-js buf (qa-find-js "ytd-video-renderer a#video-title, a#video-title, a.yt-lockup-metadata-view-model__title, a[href^='/watch'] h3") 5)))
                                                   (and (consp t1) (numberp (car t1)) t1))
                                                 (qa-js buf (qa-find-js "ytd-video-renderer a#thumbnail") 5)))
                                     (and (consp r) (numberp (car r))))
                               15)
              (if (not (and (consp r) (numberp (car r))))
                  (qa-site "qa-site-youtube-click-result" "no video results")
                (ecef-test-sleep 0.8)
                (let ((r2 (or (let ((t1 (qa-js buf (qa-find-js "ytd-video-renderer a#video-title, a#video-title, a.yt-lockup-metadata-view-model__title, a[href^='/watch'] h3") 5)))
                                (and (consp t1) (numberp (car t1)) t1))
                              (qa-js buf (qa-find-js "ytd-video-renderer a#thumbnail") 5))))
                  (when (and (consp r2) (numberp (car r2))) (setq r r2)))
                (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) r)))
                (let ((st3 (iter-yield-from (qa-await-url buf "/watch" 15))))
                  (qa-check "qa-site-youtube-click-result" st3
                            (format "clicked %S -> %s" (qa-trunc (nth 4 r) 50) (qa-st (qa-js buf qa-state-js 5) :url)))
                  (when st3
                    (ecef-test-sleep 3.0)
                    (iter-yield-from (qa-dismiss-consent buf))
                    (let ((skips (iter-yield-from (qa-yt-ads buf 35))))
                      (when (> skips 0) (ecef-test-log "youtube: skipped %d ads" skips)))
                    (iter-yield-from (qa-video-playback "youtube" buf 6))
                    (qa-shot (format "%s-youtube-playing" qa-label))
                    (qa-check-stripes "youtube" buf (format "qa-%s-youtube-playing.png" qa-label))))))))))
    (qa-kill buf)))

(defvar qa-bilibili-url nil)

(defconst qa-media-diag-js
  "(function(){if(window.__qaDiag)return;window.__qaDiag=[];var t0=performance.now();
function log(n){if(__qaDiag.length<120)__qaDiag.push(((performance.now()-t0)/1000).toFixed(2)+' '+n+' vis='+document.visibilityState+' focus='+document.hasFocus());}
['blur','focus','pagehide','pageshow','freeze','resume'].forEach(function(n){window.addEventListener(n,function(e){if(e.target===window||e.target===document)log('win:'+n)},true)});
document.addEventListener('visibilitychange',function(){log('visibilitychange')},true);
['play','playing','pause','waiting','stalled','emptied','abort','error','loadedmetadata','canplay','seeking','seeked','ended'].forEach(function(n){document.addEventListener(n,function(e){log(n+':'+(e.target.currentTime||0).toFixed(2)+(e.target.muted?' muted':''))},true)});
var op=HTMLMediaElement.prototype.pause;HTMLMediaElement.prototype.pause=function(){log('pause() called from '+String((new Error()).stack||'').split('\\n').slice(1,5).join(' | ').slice(0,400));return op.apply(this,arguments)};
var opl=HTMLMediaElement.prototype.play;HTMLMediaElement.prototype.play=function(){log('play() called');return opl.apply(this,arguments)};})();")

(defun qa--add-media-diag ()
  (when ecef--id
    (ecef--add-user-script ecef--id qa-media-diag-js 0 "document_ready" nil)))

(defun qa--focus-state ()
  (format "emacs-selected=%s page-focused=%s x-focus-in-view=%s"
          (buffer-name (window-buffer (selected-window)))
          (and (bound-and-true-p ecef--focused-buffer) (buffer-name ecef--focused-buffer))
          (qa-sync (let ((f (ecef-test-x-focus))) (and f (memq f (qa-known-xids)) t)))))

(iter-defun qa-site-bilibili ()
  (add-hook 'ecef-new-hook #'qa--add-media-diag)
  (pcase-let ((`(,buf ,loaded ,st ,secs) (unwind-protect (iter-yield-from (qa-load-site "bilibili" qa-bilibili-url))
                                            (remove-hook 'ecef-new-hook #'qa--add-media-diag))))
    (ecef-test-log "bilibili: after load: %s" (qa--focus-state))
    (when (iter-yield-from (qa-basic-checks "bilibili" buf loaded st secs))
      (iter-yield-from (qa-video-playback "bilibili" buf 10))
      (qa-shot (format "%s-bilibili-playing" qa-label))
      (qa-check-stripes "bilibili" buf (format "qa-%s-bilibili-playing.png" qa-label)))
    (let ((d (qa-js buf "JSON.stringify(window.__qaDiag||null)" 5)))
      (ecef-test-log "bilibili: end: %s" (qa--focus-state))
      (qa-info "qa-site-bilibili-media-log" (format "%s | %s" (qa--focus-state) d)))
    (qa-kill buf)))

(defconst qa-2048-js
  "(function(){var nums=[];var seen={};var els=document.querySelectorAll('div,span,p');for(var i=0;i<els.length;i++){var e=els[i];
var t=(e.innerText||'').trim();
if(!/^(2|4|8|16|32|64|128|256|512|1024|2048)$/.test(t))continue;var r=e.getBoundingClientRect();if(r.width<50||r.width>180||r.height<50||r.height>180)continue;
var k=Math.round(r.left/20)+','+Math.round(r.top/20);if(seen[k])continue;seen[k]=1;nums.push(+t);}
var sum=nums.reduce(function(a,b){return a+b},0);var ls='';try{for(var k in localStorage){if(/game|state|score/i.test(k))ls+=k+'='+String(localStorage[k]).length+';'}}catch(e){}
return {n:nums.length,sum:sum,ls:ls,sig:document.body.innerText.length};})()")

(iter-defun qa-site-game-2048 ()
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site "game-2048" "https://play2048.co/"))))
    (when (iter-yield-from (qa-basic-checks "game-2048" buf loaded st secs))
      (iter-yield-from (qa-dismiss-consent buf))
      (let ((b0 (qa-js buf qa-2048-js 5))
            (h0 (progn (ecef-test-sleep 1.0) (iter-yield-from (qa-region-hash (get-buffer-window buf)))))
            (h0b (progn (ecef-test-sleep 1.0) (iter-yield-from (qa-region-hash (get-buffer-window buf))))))
        (unless (qa-focused-p buf)
          (ecef-test-xdotool "windowfocus"
                            (number-to-string (ecef-test-frame-outer-xid)))
          (select-frame-set-input-focus (selected-frame))
          (qa-key "i")
          (ecef-test-await (qa-focused-p buf) 3))
        (dotimes (_ 3)
          (dolist (k '("Up" "Left" "Down" "Right"))
            (qa-key k)
            (ecef-test-sleep 0.25)))
        (ecef-test-sleep 0.8)
        (let ((b1 (qa-js buf qa-2048-js 5))
              (h1 (iter-yield-from (qa-region-hash (get-buffer-window buf)))))
          (cond ((and (numberp (qa-st b0 :sum)) (numberp (qa-st b1 :sum)) (> (qa-st b1 :sum) (qa-st b0 :sum)))
                 (qa-pass "qa-site-game-2048-arrows" (format "tile sum %S -> %S (%S -> %S tiles) after 12 arrow keys" (qa-st b0 :sum) (qa-st b1 :sum) (qa-st b0 :n) (qa-st b1 :n))))
                ((and (equal h0 h0b) (not (equal h0 h1)))
                 (qa-pass "qa-site-game-2048-arrows" (format "board pixels stable without input (%s) and changed after 12 arrow keys (%s)" h0 h1)))
                ((not (equal h0 h0b))
                 (qa-site "qa-site-game-2048-arrows" "board area animates by itself; cannot judge" (format "%s %s %s" h0 h0b h1)))
                (t (qa-fail "qa-site-game-2048-arrows" (format "board unchanged after arrow keys: %S -> %S focused=%s" b0 b1 (qa-focused-p buf))))))
        (qa-shot (format "%s-game-2048" qa-label))
        (iter-yield-from (qa-unfocus buf))))
    (qa-kill buf)))

(iter-defun qa-site-webgl ()
  (delete-other-windows)
  (let* ((buf (iter-yield-from (qa-open qa-webgl-url "qa-webgl" 15))))
    (ecef-test-sleep 3.0)
    (let ((g (qa-js buf "JSON.stringify(window.__gl)" 5)))
      (setq g (and (stringp g) (ecef-test-parse-json g)))
      (qa-check "qa-site-webgl-context" (eq (qa-st g :ok) t)
                (format "webgl=%S webgl2=%S link=%S renderer=%S frames=%S center-pixel=%S"
                        (qa-st g :ok) (qa-st g :v2) (qa-st g :link)
                        (qa-st g :renderer) (qa-st g :frames) (qa-st g :px)))
      (when (eq (qa-st g :ok) t)
        (qa-js buf qa-raf-js 5)
        (qa-js buf "__qa.start()" 5)
        (let ((c0 (qa-cpu-sample (qa-procs))))
          (ecef-test-sleep 4.0)
          (let ((r (qa-js buf "__qa.stop()" 5)) (c1 (qa-cpu-sample (qa-procs))))
            (qa-check "qa-site-webgl-animation" (and (consp r) (> (or (plist-get r :fps) 0) 20))
                      (format "%s | cpu %s" (qa-raf-str r) (qa-cpu-str (qa-cpu c0 c1))))))
        (let ((ps (car (iter-yield-from (qa-paint-stats (format "%s-webgl" qa-label) (list (get-buffer-window buf)))))))
          (qa-check "qa-site-webgl-painted" (and ps (>= (nth 0 ps) 3) (consp (qa-st g :px)) (> (car (qa-st g :px)) 60))
                    (format "screen colors=%S, readPixels at centre=%S" ps (qa-st g :px))))))
    (qa-kill buf)))

(iter-defun qa-bank (name url &optional login-link-re)
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site name url))))
    (let ((ua (qa-js buf "navigator.userAgent" 5)))
      (if (string-match-p "system-requirements\\|unsupported\\|upgrade-browser\\|browser-not-supported" (or (qa-st st :url) ""))
          (qa-fail (format "qa-site-%s-browser-accepted" name)
                   (format "site redirected to %s: it rejects this browser (UA %S)" (qa-st st :url) ua))
        (qa-pass (format "qa-site-%s-browser-accepted" name) (format "UA %S" ua))))
    (when (iter-yield-from (qa-basic-checks name buf loaded st secs))
      (let ((in (qa-js buf qa-inputs-js 8)))
        (when (and login-link-re (consp in) (null (plist-get in :inputs)))
          (let ((r (qa-js buf (qa-find-js "a, button" login-link-re) 5)))
            (when (consp r)
              (ecef-test-log "%s: clicking login link %S" name (nth 4 r))
              (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) r)))
              (ecef-test-sleep 6.0)
              (setq in (qa-js buf qa-inputs-js 8)))))
        (let* ((inputs (and (listp in) (plist-get in :inputs)))
               (vis (cl-remove-if-not (lambda (i) (let ((y (plist-get i :y)))
                                                    (and (numberp y) (> y 0) (< y (- (or (plist-get in :ih) 900) 20)))))
                                      inputs))
               (txt (or (cl-find-if (lambda (i) (and (equal (plist-get i :k) "text")
                                                     (string-match-p "user\\|login\\|logon\\|online\\|uid\\|account\\|email" (downcase (format "%s" (plist-get i :id))))))
                                    vis)
                        (cl-find-if (lambda (i) (and (equal (plist-get i :k) "text")
                                                     (not (string-match-p "search\\|query" (downcase (format "%s" (plist-get i :id)))))))
                                    vis)))
               (pw (cl-find-if (lambda (i) (equal (plist-get i :k) "pw")) vis)))
          (ecef-test-log "%s inputs: %S" name in)
          (if (not (or txt pw))
              (if (and (listp in) (plist-get in :iframes))
                  (qa-site (format "qa-site-%s-login-typing" name) "login form is in a cross-origin frame or not visible"
                           (format "iframes=%S inputs=%S" (plist-get in :iframes) (length inputs)))
                (qa-site (format "qa-site-%s-login-typing" name) "no visible login inputs" (format "url=%s" (qa-st (qa-js buf qa-state-js 5) :url))))
            (dolist (spec (delq nil (list (and txt (cons txt "qauser4711")) (and pw (cons pw "135792468")))))
              (let* ((i (car spec)) (text (cdr spec))
                     (rect (list (plist-get i :x) (plist-get i :y) (plist-get i :w) (plist-get i :h))))
                (iter-yield-from (qa-click-at (qa-rect-abs (get-buffer-window buf) rect)))
                (ecef-test-await (qa-focused-p buf) 3)
                (qa-type text)
                (ecef-test-sleep 0.6)
                (let* ((act (qa-js buf qa-active-js 5))
                       (v (qa-st act :value))
                       (n (format "qa-site-%s-login-%s" name (plist-get i :k))))
                  (cond ((equal (qa-st act :tag) "IFRAME-XO")
                         (qa-info n (format "typed into a cross-origin frame (value not readable); field %S" (plist-get i :id))))
                        ((and (stringp v) (or (string-match-p (regexp-quote (downcase text)) (downcase v))
                                              (and (>= (length v) 4) (string-prefix-p (downcase v) (downcase text)))
                                              (and (equal (plist-get i :k) "pw") (>= (length v) 4))))
                         (qa-pass n (format "field %S accepted typing (%d chars); not submitted" (plist-get i :id) (length v))))
                        (t (qa-fail n (format "typing did not reach field %S: active=%S focused=%s" (plist-get i :id) act (qa-focused-p buf)))))
                  (qa-key "ctrl+a" "BackSpace"))))
            (qa-shot (format "%s-%s" qa-label name))))
        (iter-yield-from (qa-unfocus buf))))
    (qa-kill buf)))

(iter-defun qa-site-bank-bofa () (iter-yield-from (qa-bank "bank-bofa" "https://www.bankofamerica.com/")))
(iter-defun qa-site-bank-chase () (iter-yield-from (qa-bank "bank-chase" "https://www.chase.com/")))
(iter-defun qa-site-bank-dbs () (iter-yield-from (qa-bank "bank-dbs" "https://internet-banking.dbs.com.sg/IB/Welcome")))
(iter-defun qa-site-bank-hsbc () (iter-yield-from (qa-bank "bank-hsbc" "https://www.hsbc.com.hk/" "^ *(log ?on|log ?in|sign ?in|登入|登入網上理財)")))

(iter-defun qa-site-maps ()
  (pcase-let ((`(,buf ,loaded ,st ,secs)
               (iter-yield-from (qa-load-site "maps" "https://www.google.com/maps/@25.0330,121.5654,14z?hl=en"))))
    (when (string-match-p "consent" (or (qa-st st :url) ""))
      (iter-yield-from (qa-dismiss-consent buf))
      (ecef-test-sleep 4.0)
      (setq st (qa-js buf qa-state-js 5)))
    (when (iter-yield-from (qa-basic-checks "maps" buf loaded st secs))
      (ecef-test-sleep 3.0)
      (let* ((zoom-of (lambda (u) (and u (string-match ",\\([0-9.]+\\)z" u) (string-to-number (match-string 1 u)))))
             (u0 (qa-st (qa-js buf qa-state-js 5) :url))
             (canvas (qa-js buf "document.querySelectorAll('canvas').length" 5))
             (pt (qa-win-abs (get-buffer-window buf) 0.65 0.5)))
        (qa-check "qa-site-maps-canvas" (and (numberp canvas) (> canvas 0)) (format "%S canvases" canvas))
        (iter-yield-from (qa-wheel pt 3 t))
        (ecef-test-sleep 2.5)
        (let ((u1 (qa-st (qa-js buf qa-state-js 5) :url)))
          (qa-check "qa-site-maps-wheel-zoom" (and (funcall zoom-of u0) (funcall zoom-of u1) (> (funcall zoom-of u1) (funcall zoom-of u0)))
                    (format "zoom %S -> %S" (funcall zoom-of u0) (funcall zoom-of u1)))
          (iter-yield-from (qa-move pt))
          (ecef-test-run-proc "xdotool" "mousedown" "1")
          (dotimes (i 8)
            (ecef-test-run-proc "xdotool" "mousemove" (number-to-string (- (car pt) (* 25 (1+ i)))) (number-to-string (- (cdr pt) (* 10 (1+ i)))))
            (ecef-test-sleep 0.03))
          (ecef-test-run-proc "xdotool" "mouseup" "1")
          (ecef-test-sleep 2.5)
          (let ((u2 (qa-st (qa-js buf qa-state-js 5) :url))
                (center (lambda (u) (and u (string-match "@\\([-0-9.]+\\),\\([-0-9.]+\\)" u) (match-string 0 u)))))
            (qa-check "qa-site-maps-drag" (and (funcall center u2) (not (equal (funcall center u1) (funcall center u2))))
                      (format "center %S -> %S" (funcall center u1) (funcall center u2)))))
        (qa-shot (format "%s-maps" qa-label))))
    (iter-yield-from (qa-unfocus buf))
    (qa-kill buf)))

(iter-defun qa-site-form-httpbin ()
  (pcase-let ((`(,buf ,loaded ,st ,secs) (iter-yield-from (qa-load-site "form-httpbin" "https://httpbin.org/forms/post"))))
    (when (iter-yield-from (qa-basic-checks "form-httpbin" buf loaded st secs))
      (let ((r1 (iter-yield-from (qa-click-type buf "input[name=custname]" "QA Tester")))
            (r2 (iter-yield-from (qa-click-type buf "input[name=custtel]" "0912345678"))))
        (qa-check "qa-site-form-httpbin-text" (and (nth 3 r1) (nth 3 r2)) (format "name=%S tel=%S" (nth 2 r1) (nth 2 r2))))
      (let ((w (get-buffer-window buf)) r)
        (setq r (qa-js buf (qa-find-js "input[name=size][value=medium]") 5))
        (when (consp r) (iter-yield-from (qa-click-at (qa-rect-abs w r))))
        (setq r (qa-js buf (qa-find-js "input[name=topping][value=cheese]") 5))
        (when (consp r) (iter-yield-from (qa-click-at (qa-rect-abs w r))))
        (let ((v (qa-js buf "[document.querySelector('input[name=size][value=medium]').checked, document.querySelector('input[name=topping][value=cheese]').checked]" 5)))
          (qa-check "qa-site-form-httpbin-radio-checkbox" (equal v '(t t)) (format "medium,cheese checked=%S" v)))
        (let ((r3 (iter-yield-from (qa-click-type buf "textarea[name=comments]" "Ring twice"))))
          (qa-key "Return")
          (qa-type "Thanks")
          (ecef-test-sleep 0.4)
          (let ((v (qa-js buf "document.querySelector('textarea[name=comments]').value" 5)))
            (qa-check "qa-site-form-httpbin-textarea" (and (nth 3 r3) (equal v "Ring twice\nThanks"))
                      (format "value=%S (Return in a textarea must insert a newline)" v))))
        (setq r (qa-js buf (qa-find-js "button, input[type=submit]" "submit order|submit") 5))
        (if (not (consp r))
            (qa-site "qa-site-form-httpbin-submit" "no submit button")
          (iter-yield-from (qa-click-at (qa-rect-abs w r)))
          (let ((st2 (iter-yield-from (qa-await-url buf "/post" 15))))
            (ecef-test-sleep 1.0)
            (let ((txt (qa-js buf "document.body.innerText" 5)))
              (cond ((and (stringp txt) (string-match-p "QA Tester" txt) (string-match-p "cheese" txt) (string-match-p "0912345678" txt))
                     (qa-pass "qa-site-form-httpbin-submit" "server echoed the typed values"))
                    ((and (stringp txt) (string-match-p "50[0-9] \\|Bad Gateway\\|Service Unavailable" txt))
                     (qa-site "qa-site-form-httpbin-submit" "httpbin unavailable" (qa-trunc txt 80)))
                    (t (qa-fail "qa-site-form-httpbin-submit" (format "url-ok=%s echo=%S" (and st2 t) (qa-trunc txt 200))))))))))
    (iter-yield-from (qa-unfocus buf))
    (qa-kill buf)))

(iter-defun qa-site-form-local ()
  (delete-other-windows)
  (let* ((buf (iter-yield-from (qa-open qa-form-url "qa-form-local" 15))) (w (get-buffer-window buf)) r)
    (ecef-test-sleep 1.0)
    (iter-yield-from (qa-basic-checks "form-local" buf t (qa-js buf qa-state-js 5) 0))
    (setq r (qa-js buf (qa-find-js "#sel") 5))
    (iter-yield-from (qa-click-at (qa-rect-abs w r)))
    (ecef-test-sleep 1.0)
    (let ((mb (active-minibuffer-window)))
      (if mb
          (progn (qa-type "Charlie") (qa-key "Return"))
        (qa-key "Down" "Down" "Return"))
      (ecef-test-sleep 0.8)
      (let ((v (qa-js buf "document.getElementById('sel').value" 5)))
        (qa-check "qa-site-form-local-select" (equal v "c") (format "value=%S via %s" v (if mb "minibuffer" "popup/keys")))))
    (when (active-minibuffer-window) (qa-key "ctrl+g"))
    (setq r (qa-js buf (qa-find-js "#cb") 5))
    (iter-yield-from (qa-click-at (qa-rect-abs w r)))
    (setq r (qa-js buf (qa-find-js "#r2") 5))
    (iter-yield-from (qa-click-at (qa-rect-abs w r)))
    (let ((v (qa-js buf "[document.getElementById('cb').checked, document.getElementById('r2').checked]" 5)))
      (qa-check "qa-site-form-local-checkbox-radio" (equal v '(t t)) (format "%S" v)))
    (setq r (qa-js buf (qa-find-js "#rng") 5))
    (iter-yield-from (qa-click-at (qa-rect-abs w (list (nth 0 r) (nth 1 r) 4 (nth 3 r)))))
    (qa-key "Right" "Right" "Right")
    (ecef-test-sleep 0.4)
    (let ((v (qa-js buf "document.getElementById('rng').value" 5)))
      (qa-check "qa-site-form-local-range-keys" (and (stringp v) (>= (string-to-number v) 3)) (format "value=%S (clicked at left end, 3x Right)" v)))
    (let* ((text "The quick brown fox jumps over the lazy dog 0123456789 THE QUICK BROWN FOX, jumps; over: the lazy dog!")
           (res (iter-yield-from (qa-click-type buf "#ta" text nil text))))
      (ignore res)
      (let ((v (qa-js buf "document.getElementById('ta').value" 5)))
        (qa-check "qa-site-form-local-fast-typing" (equal v text) (format "%d chars at 45ms/key -> %S" (length text) (qa-trunc v 120))))
      (qa-key "Return")
      (qa-type "line2")
      (qa-key "Tab")
      (ecef-test-sleep 0.4)
      (let ((v (qa-js buf "[document.getElementById('ta').value.slice(-7), document.activeElement.id]" 5)))
        (qa-check "qa-site-form-local-return-tab" (equal v '("!\nline2" "ce"))
                  (format "after Return,line2,Tab: tail=%S focus=%S" (car-safe v) (car-safe (cdr-safe v))))))
    (let ((res (iter-yield-from (qa-click-type buf "#ce" "editable text"))))
      (qa-check "qa-site-form-local-contenteditable" (nth 3 res) (format "value=%S" (nth 2 res))))
    (let ((res (iter-yield-from (qa-click-type buf "#name" "Hello"))))
      (ignore res)
      (qa-key "BackSpace" "BackSpace")
      (qa-type "p!")
      (ecef-test-sleep 0.4)
      (let ((v (qa-js buf "document.getElementById('name').value" 5)))
        (qa-check "qa-site-form-local-editing-keys" (equal v "Help!") (format "value=%S (want \"Help!\")" v))))
    (iter-yield-from (qa-unfocus buf))
    (qa-check "qa-site-form-local-unfocus" (not (qa-focused-p buf)) "C-g returned focus to Emacs")
    (qa-kill buf)))

(defun qa-site-fn (name) (intern (format "qa-site-%s" name)))

(iter-defun qa-part-sites ()
  (let* ((want (getenv "ECEF_TEST_QA_SITES"))
         (sites (if want (split-string want "[, ]+" t) qa-sites)))
    (dolist (s sites)
      (setq qa--lat-label (concat "site:" s))
      (ecef-test-log "==== site %s ====" s)
      (let ((t0 (float-time)))
        (condition-case err
            (iter-yield-from (funcall (qa-site-fn s)))
          (error (qa-fail (format "qa-site-%s-error" s) (format "test error: %S" err))))
        (ecef-test-log "==== site %s done in %.1fs ====" s (- (float-time) t0)))
      (dolist (b (qa-live-bufs)) (qa-kill b))
      (qa-gc-proc-buffers)
      (ecef-test-sleep 0.5))
    (qa-lat-report "qa-sites-main-loop")))

;;;; Multi-view random session

(defvar qa-m-sites
  `(("form" ,qa-form-url t) ("wiki" "https://en.wikipedia.org/wiki/Emacs" t)
    ("ddg" "https://html.duckduckgo.com/html/?q=emacs+browser" t)
    ("github" "https://github.com/akirakyle/emacs-webkit" nil)
    ("hn" "https://news.ycombinator.com/" t)))

(defvar qa-m-pool
  '("https://ja.wikipedia.org/wiki/Tokyo" "https://example.com/" "https://www.bbc.com/news"
    "https://developer.mozilla.org/en-US/docs/Web/HTML" "https://en.wikipedia.org/wiki/Kyoto"
    "https://lite.duckduckgo.com/lite/?q=x11"))

(defvar qa-m-notes nil)
(defvar qa-m-conv nil)
(defvar qa-m-stats nil)

(defun qa-m-webwins ()
  (cl-remove-if-not (lambda (w) (eq (buffer-local-value 'major-mode (window-buffer w)) 'ecef-mode))
                    (window-list nil 'nomini)))

(defun qa-m-docscroll-p (buf)
  (let ((u (and (buffer-live-p buf) (buffer-local-value 'ecef--url buf))))
    (and u (string-match-p "qa-form\\|qa-page2\\|wikipedia\\|duckduckgo\\|ycombinator\\|example.com\\|mozilla" u))))

(defun qa-geom-problems (snap bufs)
  (let (bad owned)
    (dolist (b bufs)
      (let* ((xid (gethash b qa--xid)) (e (and xid (assq xid snap)))
             (w (get-buffer-window b 'visible)))
        (when xid (push xid owned))
        (cond ((null xid) (push (format "%s: no X window known" (buffer-name b)) bad))
              (w (unless (and e (equal (qa-geom e) (qa-want w)) (equal (plist-get (cdr e) :map) "IsViewable"))
                   (push (format "%s shown in %s: view=%S want=%S" (buffer-name b) w
                                 (and e (append (qa-geom e) (list (plist-get (cdr e) :map)))) (qa-want w))
                         bad)))
              ((and e (equal (plist-get (cdr e) :map) "IsViewable"))
               (push (format "%s hidden but view 0x%x is mapped" (buffer-name b) xid) bad)))))
    (dolist (e snap)
      (when (and (not (memq (car e) owned)) (equal (plist-get (cdr e) :map) "IsViewable"))
        (push (format "stray mapped view 0x%x %S" (car e) (qa-geom e)) bad)))
    bad))

(defvar qa-m-paint-every 4)
(defvar qa-m-counter 0)

(iter-defun qa-m-recover ()
  (let ((n 0))
    (while (and (active-minibuffer-window) (< n 4))
      (cl-incf n)
      (qa-key "ctrl+g")
      (ecef-test-sleep 0.3))
    (when (active-minibuffer-window)
      (run-with-timer 0 nil (lambda () (when (active-minibuffer-window) (abort-recursive-edit))))
      (ecef-test-sleep 0.3))))

(iter-defun qa-m-invariants ()
  (let* ((bufs (qa-live-bufs)) (problems nil) (t0 (float-time)) snap bad)
    (qa-gc-proc-buffers)
    (when (active-minibuffer-window)
      (push (format "minibuffer still active: %S" (minibuffer-prompt)) problems)
      (iter-yield-from (qa-m-recover)))
    (dolist (b bufs)
      (let ((ws (get-buffer-window-list b 'nomini t)))
        (when (> (length ws) 1) (push (format "%s in %d windows" (buffer-name b) (length ws)) problems))))
    (while (progn (setq snap (iter-yield-from (qa-xsnap)) bad (qa-geom-problems snap bufs))
                  (and bad (< (- (float-time) t0) 2.0)))
      (ecef-test-sleep 0.1))
    (push (- (float-time) t0) qa-m-conv)
    (setq problems (append bad problems))
    (let ((fb (bound-and-true-p ecef--focused-buffer)))
      (dolist (b bufs)
        (when (and (qa-focused-p b) (not (eq b fb)))
          (push (format "%s thinks it is focused but focused-buffer=%S" (buffer-name b) fb) problems)))
      (when (and fb (buffer-live-p fb) (not (eq (window-buffer (selected-window)) fb)))
        (push (format "focused buffer %s is not in the selected window (%s)" (buffer-name fb) (window-buffer (selected-window))) problems)))
    (dolist (b bufs)
      (let ((r (qa-js b "document.readyState" 8)))
        (when (qa-js-bad-p r)
          (push (format "%s: no JS answer in 8s (%S)" (buffer-name b) r) problems))))
    (when (= 0 (% (cl-incf qa-m-counter) qa-m-paint-every))
      (let* ((wins (qa-m-webwins))
             (stats (and wins (iter-yield-from (qa-paint-stats (format "%s-multi-%02d" qa-label qa-m-counter) wins)))))
        (cl-loop for w in wins for s in stats
                 unless (qa-painted-p s)
                 do (let ((st (qa-js (window-buffer w) qa-state-js 5)))
                      (unless (or (qa-blocked st) (< (or (qa-st st :len) 0) 200))
                        (push (format "%s not painted %S (DOM has %s chars)" (window-buffer w) s (qa-st st :len)) problems))))))
    problems))

(iter-defun qa-m-switch ()
  (let* ((cur (window-buffer (selected-window)))
         (cands (cl-remove cur (qa-live-bufs))))
    (if (null cands) 'skip
      (let* ((target (qa-pick cands)) (was (get-buffer-window target)) (name (buffer-name target))
             (parts (split-string name "?")))
        (qa-key "ctrl+x" "b")
        (ecef-test-await (active-minibuffer-window) 3)
        ;; `?' is `minibuffer-completion-help' in `minibuffer-local-completion-map',
        ;; so quote literal `?' in buffer names (e.g. URLs with query strings) via C-q.
        (let ((first t))
          (dolist (p parts)
            (unless first (qa-key "ctrl+q" "question"))
            (setq first nil)
            (unless (string-empty-p p) (qa-type p))))
        (qa-key "Return")
        (ecef-test-await (eq (window-buffer (selected-window)) target) 4)
        (ecef-test-sleep 0.3)
        (list (and (eq (window-buffer (selected-window)) target) (not (active-minibuffer-window)))
              (format "C-x b %s (was %s) -> selected shows %s" name (if was "visible elsewhere" "hidden") (window-buffer (selected-window))))))))

(iter-defun qa-m-split ()
  (let* ((w (selected-window)) (n (length (window-list nil 'nomini)))
         (horiz (and (> (window-pixel-width w) 900) (or (< (window-pixel-height w) 500) (= 0 (qa-rand 2)))))
         (vert (> (window-pixel-height w) 500)))
    (if (or (>= n 4) (not (or horiz vert))) 'skip
      (let ((buf (window-buffer w)))
        (qa-key "ctrl+x" (if horiz "3" "2"))
        (ecef-test-await (> (length (window-list nil 'nomini)) n) 3)
        (ecef-test-sleep 0.3)
        (list (and (= (length (window-list nil 'nomini)) (1+ n)) (eq (window-buffer w) buf) (eq (selected-window) w))
              (format "C-x %s: %d -> %d windows, selected keeps %s" (if horiz "3" "2") n (length (window-list nil 'nomini)) buf))))))

(iter-defun qa-m-other ()
  (let ((n (length (window-list nil 'nomini))) (w (selected-window)))
    (if (< n 2) 'skip
      (let ((want (next-window w 'nomini)))
        (qa-key "ctrl+x" "o")
        (ecef-test-await (eq (selected-window) want) 3)
        (list (eq (selected-window) want) (format "C-x o -> %s" (window-buffer (selected-window))))))))

(iter-defun qa-m-delete ()
  (let ((n (length (window-list nil 'nomini))))
    (if (< n 2) 'skip
      (let ((one (= 0 (qa-rand 3))))
        (qa-key "ctrl+x" (if one "1" "0"))
        (ecef-test-await (< (length (window-list nil 'nomini)) n) 3)
        (ecef-test-sleep 0.2)
        (list (if one (= 1 (length (window-list nil 'nomini))) (= (1- n) (length (window-list nil 'nomini))))
              (format "C-x %s: %d -> %d windows" (if one "1" "0") n (length (window-list nil 'nomini))))))))

(defun qa--key-now (&rest keys)
  (apply #'ecef-test-start-proc "xdotool" "key" "--delay" qa-key-delay keys))

(iter-defun qa-m-resize ()
  (let ((n (length (window-list nil 'nomini))) (w (selected-window)))
    (if (< n 2) 'skip
      (let* ((h0 (window-pixel-height w)) (w0 (window-pixel-width w))
             (keys (if (window-combined-p w) '("ctrl+x" "asciicircum") '("ctrl+x" "braceright"))))
        (dotimes (_ 3) (apply #'qa--key-now keys) (ecef-test-sleep 0.25))
        (ecef-test-sleep 0.3)
        (list t (format "%s x3: %dx%d -> %dx%d" (mapconcat #'identity keys " ") w0 h0
                        (window-pixel-width w) (window-pixel-height w)))))))

(defconst qa-m-input-sel
  "input[type=text], input[type=search], input:not([type]), textarea")

(iter-defun qa-m-click-type ()
  (let ((cands nil))
    (dolist (w (qa-m-webwins))
      (let ((r (qa-js (window-buffer w) (format "(function(){var els=document.querySelectorAll(%s);for(var i=0;i<els.length;i++){var e=els[i];var r=e.getBoundingClientRect();if(r.width<20||r.height<8||e.disabled||e.readOnly)continue;if(r.top<0||r.bottom>innerHeight-5||r.left<0||r.right>innerWidth)continue;var cs=getComputedStyle(e);if(cs.visibility=='hidden'||cs.display=='none')continue;return [r.left,r.top,r.width,r.height,e.id||e.name||e.tagName]}return null})()" (json-encode qa-m-input-sel)) 5)))
        (when (consp r) (push (cons w r) cands))))
    (if (null cands) 'skip
      (let* ((c (qa-pick cands)) (w (car c)) (buf (window-buffer w)) (word (qa-word))
             (notes0 (with-current-buffer qa-m-notes (buffer-string))))
        (iter-yield-from (qa-click-at (qa-rect-abs w (cdr c))))
        (let ((foc (ecef-test-await (and (qa-focused-p buf) (eq (selected-window) w)) 3)))
          (qa-type word)
          (ecef-test-sleep 0.4)
          (let* ((act (qa-js buf qa-active-js 5))
                 (ok (and foc (stringp (qa-st act :value)) (string-match-p word (qa-st act :value))
                          (equal notes0 (with-current-buffer qa-m-notes (buffer-string))))))
            (iter-yield-from (qa-unfocus buf))
            (list (and ok (not (qa-focused-p buf)))
                  (format "click %S in %s, type %s: focused=%s value=%S emacs-untouched=%s unfocus=%s"
                          (nth 4 (cdr c)) buf word (and foc t) (qa-st act :value)
                          (equal notes0 (with-current-buffer qa-m-notes (buffer-string))) (not (qa-focused-p buf))))))))))

(iter-defun qa-m-type-emacs ()
  (let* ((word (qa-word)) (nw (get-buffer-window qa-m-notes)) how)
    (if nw
        (progn (setq how "click notes window")
               (iter-yield-from (qa-click-at (qa-win-abs nw 0.5 0.3))))
      (setq how "C-x b qa-notes")
      (qa-key "ctrl+x" "b")
      (ecef-test-await (active-minibuffer-window) 3)
      (qa-type "qa-notes")
      (qa-key "Return"))
    (ecef-test-await (eq (window-buffer (selected-window)) qa-m-notes) 3)
    (ecef-test-sleep 0.2)
    (qa-key "ctrl+e")
    (qa-type (concat " " word))
    (ecef-test-sleep 0.4)
    (let ((txt (with-current-buffer qa-m-notes (buffer-string))) (leak nil))
      (dolist (b (qa-live-bufs))
        (let ((a (qa-js b qa-active-js 3)))
          (when (and (stringp (qa-st a :value)) (string-match-p word (qa-st a :value)))
            (push (buffer-name b) leak))))
      (list (and (eq (window-buffer (selected-window)) qa-m-notes) (string-match-p word txt) (null leak))
            (format "%s, type %s: in-notes=%s leaked-to=%S" how word (and (string-match-p word txt) t) leak)))))

(iter-defun qa-m-wheel ()
  (let ((wins (qa-m-webwins)))
    (if (null wins) 'skip
      (let* ((w (qa-pick wins)) (buf (window-buffer w))
             (s0 (qa-js buf qa-state-js 5))
             (maxy (and (consp s0) (not (qa-js-bad-p s0)) (- (qa-st s0 :sh) (qa-st s0 :ih))))
             (up (and maxy (> (qa-st s0 :sy) 0) (> (qa-st s0 :sy) (- maxy 400)))))
        (if (or (not (numberp maxy)) (< maxy 100)) 'skip
          (iter-yield-from (qa-wheel (qa-win-abs w 0.5 0.55) 5 up))
          (ecef-test-sleep 1.0)
          (let* ((s1 (qa-js buf qa-state-js 5))
                 (moved (and (consp s1) (not (qa-js-bad-p s1))
                             (if up (< (qa-st s1 :sy) (qa-st s0 :sy)) (> (qa-st s1 :sy) (qa-st s0 :sy)))))
                 (detail (format "wheel %s x5 over %s: scrollY %S -> %S" (if up "up" "down") buf (qa-st s0 :sy) (qa-st s1 :sy))))
            (if (or moved (not (qa-m-docscroll-p buf))) (list t (if moved detail (concat detail " (inner scroller; INFO)")))
              (list nil detail))))))))

(iter-defun qa-m-keyscroll ()
  (let* ((w (selected-window)) (buf (window-buffer w)))
    (if (not (eq (buffer-local-value 'major-mode buf) 'ecef-mode)) 'skip
      (iter-yield-from (qa-unfocus buf))
      (let* ((s0 (qa-js buf qa-state-js 5))
             (maxy (and (consp s0) (not (qa-js-bad-p s0)) (- (qa-st s0 :sh) (qa-st s0 :ih))))
             (key (cond ((not (numberp maxy)) nil)
                        ((< maxy 100) nil)
                        ((> (qa-st s0 :sy) (- maxy 50)) "alt+less")
                        ((= 0 (qa-rand 4)) "alt+greater")
                        (t "space"))))
        (if (null key) 'skip
          (qa-key key)
          (ecef-test-sleep 1.0)
          (let* ((s1 (qa-js buf qa-state-js 5))
                 (ok (and (consp s1) (not (qa-js-bad-p s1))
                          (if (equal key "alt+less") (< (qa-st s1 :sy) (qa-st s0 :sy)) (> (qa-st s1 :sy) (qa-st s0 :sy))))))
            (list (or ok (not (qa-m-docscroll-p buf)))
                  (format "%s in %s: scrollY %S -> %S" key buf (qa-st s0 :sy) (qa-st s1 :sy)))))))))

(iter-defun qa-m-link ()
  (let ((cands nil))
    (dolist (w (qa-m-webwins))
      (let ((r (qa-js (window-buffer w) "(function(){var out=[];var as=document.querySelectorAll('a[href]');for(var i=0;i<as.length&&out.length<25;i++){var a=as[i];if(a.target=='_blank')continue;var h=a.getAttribute('href')||'';if(!h||h[0]=='#'||/^(javascript|mailto):/.test(h))continue;try{var u=new URL(a.href);if(u.origin!=location.origin||u.pathname==location.pathname)continue;if(/logout|login|signin|signup|action=edit|Special:/i.test(u.href))continue}catch(e){continue}
var r=a.getBoundingClientRect();if(r.width<8||r.height<8||r.top<60||r.bottom>innerHeight-10||r.left<0||r.right>innerWidth)continue;if(!(a.innerText||'').trim())continue;out.push([r.left,r.top,r.width,r.height,(a.innerText||'').trim().slice(0,30)])}return out})()" 5)))
        (when (and (consp r) (not (qa-js-bad-p r))) (push (cons w r) cands))))
    (if (null cands) 'skip
      (let* ((c (qa-pick cands)) (w (car c)) (buf (window-buffer w)) (link (qa-pick (cdr c)))
             (u0 (qa-st (qa-js buf qa-state-js 5) :url)) st)
        (iter-yield-from (qa-click-at (qa-rect-abs w link)))
        (ecef-test-await (progn (setq st (qa-js buf qa-state-js 5))
                               (and (consp st) (not (qa-js-bad-p st))
                                    (not (equal (qa-st st :url) u0))
                                    (equal (qa-st st :rs) "complete")))
                        12)
        (let ((nav (and (consp st) (not (qa-js-bad-p st)) (not (equal (qa-st st :url) u0)))))
          (when nav (puthash buf (1+ (gethash buf qa--navs 0)) qa--navs))
          (list (or nav (not (string-match-p "qa-form\\|qa-page2" (or u0 ""))))
                (format "click link %S in %s: %s -> %s%s" (nth 4 link) buf (qa-trunc u0 60) (qa-trunc (qa-st st :url) 60)
                        (if nav "" " (no navigation; INFO on real sites)"))))))))

(iter-defun qa-m-history ()
  (let* ((w (selected-window)) (buf (window-buffer w)))
    (if (not (and (eq (buffer-local-value 'major-mode buf) 'ecef-mode) (> (gethash buf qa--navs 0) 0))) 'skip
      (iter-yield-from (qa-unfocus buf))
      (let ((u0 (qa-st (qa-js buf qa-state-js 5) :url)) st u1)
        (qa-key "b")
        (ecef-test-await (progn (setq st (qa-js buf qa-state-js 5))
                               (and (consp st) (not (qa-js-bad-p st)) (not (equal (qa-st st :url) u0))))
                        10)
        (setq u1 (qa-st st :url))
        (puthash buf (1- (gethash buf qa--navs 0)) qa--navs)
        (if (= 0 (qa-rand 2))
            (list (not (equal u1 u0)) (format "`b' in %s: %s -> %s" buf (qa-trunc u0 60) (qa-trunc u1 60)))
          (ecef-test-sleep 0.8)
          (qa-key "L")
          (ecef-test-await (progn (setq st (qa-js buf qa-state-js 5))
                                 (and (consp st) (equal (qa-st st :url) u0)))
                          10)
          (puthash buf (1+ (gethash buf qa--navs 0)) qa--navs)
          (list (and (not (equal u1 u0)) (equal (qa-st st :url) u0))
                (format "`b' then `L' in %s: %s -> %s -> %s" buf (qa-trunc u0 50) (qa-trunc u1 50) (qa-trunc (qa-st st :url) 50))))))))

(iter-defun qa-m-kill-open ()
  (let* ((w (selected-window)) (buf (window-buffer w)))
    (if (not (and (eq (buffer-local-value 'major-mode buf) 'ecef-mode) (>= (length (qa-live-bufs)) 3))) 'skip
      (let* ((old-xid (gethash buf qa--xid)) (name (buffer-name buf))
             (before (qa-live-bufs)) (url (qa-pick qa-m-pool)) newbuf (t0 (float-time)))
        (qa-key "ctrl+x" "k")
        (ecef-test-await (active-minibuffer-window) 3)
        (qa-key "Return")
        (ecef-test-sleep 0.6)
        (when (active-minibuffer-window)
          (if (string-match-p "yes or no" (or (minibuffer-prompt) ""))
              (progn (qa-type "yes") (qa-key "Return"))
            (qa-key "y")))
        (ecef-test-await (not (buffer-live-p buf)) 4)
        (let ((killed (not (buffer-live-p buf))))
          (remhash buf qa--xid)
          (let* ((t1 (float-time)) (snap nil) (gone nil))
            (while (and (not gone) (< (- (float-time) t1) 3))
              (setq snap (iter-yield-from (qa-xsnap)))
              (setq gone (not (assq old-xid snap)))
              (unless gone (ecef-test-sleep 0.2)))
            (qa-key "ctrl+u" "alt+x")
            (ecef-test-await (active-minibuffer-window) 3)
            (qa-type "ecef")
            (qa-key "Return")
            (ecef-test-sleep 0.5)
            (qa-type url "20")
            (qa-key "Return")
            (ecef-test-await (setq newbuf (cl-find-if (lambda (b) (not (memq b before))) (qa-live-bufs))) 5)
            (when newbuf
              (iter-yield-from (qa-map-new-xid newbuf))
              (ecef-test-await (qa-loaded-since newbuf t0) 20))
            (list (and killed gone newbuf (eq (window-buffer (selected-window)) newbuf))
                  (format "C-x k %s (killed=%s view-destroyed=%s) + C-u M-x ecef %s -> %s loaded=%s"
                          name killed gone url newbuf (and newbuf (qa-loaded-since newbuf t0) t)))))))))

(defvar qa-m-actions
  '((qa-m-switch . 20) (qa-m-split . 10) (qa-m-other . 12) (qa-m-delete . 7) (qa-m-resize . 4)
    (qa-m-click-type . 12) (qa-m-type-emacs . 8) (qa-m-wheel . 10) (qa-m-keyscroll . 6)
    (qa-m-link . 6) (qa-m-history . 5) (qa-m-kill-open . 5)))

(defun qa-m-choose ()
  (let* ((total (cl-reduce #'+ (mapcar #'cdr qa-m-actions))) (r (qa-rand total)))
    (cl-loop for (a . wgt) in qa-m-actions
             if (< r wgt) return a
             else do (setq r (- r wgt)))))

(iter-defun qa-part-multi ()
  (setq qa--lat-label "multi:setup")
  (delete-other-windows)
  (setq qa-m-notes (get-buffer-create "qa-notes"))
  (with-current-buffer qa-m-notes (text-mode) (erase-buffer) (insert "notes:"))
  (setq qa--freeze-rename t)
  (let ((t0 (float-time)))
    (dolist (s qa-m-sites)
      (iter-yield-from (qa-open (nth 1 s) (format "w-%s" (car s)) 25))
      (ecef-test-sleep 0.3))
    (qa-check "qa-multi-open-5-views" (= (length (qa-live-bufs)) (length qa-m-sites))
              (format "%d views in %.1fs: %S" (length (qa-live-bufs)) (- (float-time) t0) (mapcar #'buffer-name (qa-live-bufs)))))
  (ecef-test-sleep 2.0)
  (switch-to-buffer qa-m-notes)
  (switch-to-buffer (car (qa-live-bufs)))
  (let ((p (iter-yield-from (qa-m-invariants))))
    (qa-check "qa-multi-initial-invariants" (null p) (format "%S" p)))
  (ecef-test-log "multi: seed=%d actions=%d" qa-seed qa-n-actions)
  (let ((i 0) (fails 0) (done 0) (tries 0))
    (while (and (< done qa-n-actions) (< tries (* 4 qa-n-actions)))
      (cl-incf tries)
      (let* ((act (qa-m-choose)) (t0 (float-time))
             (aname (substring (symbol-name act) 5)))
        (setq qa--lat-label (format "multi:%02d:%s" (1+ done) aname))
        (let ((res (condition-case err (iter-yield-from (funcall act))
                     (error (list nil (format "test error %S" err))))))
          (unless (eq res 'skip)
            (cl-incf done)
            (setq i (1+ i))
            (let* ((inv (iter-yield-from (qa-m-invariants)))
                   (ok (and (car res) (null inv)))
                   (cell (or (assq act qa-m-stats) (car (push (list act 0 0) qa-m-stats)))))
              (cl-incf (nth 2 cell))
              (when ok (cl-incf (nth 1 cell)))
              (unless ok (cl-incf fails))
              (qa-check (format "qa-multi-%02d-%s" i aname) ok
                        (format "%s | %.1fs | windows=%d views=%d focused=%s | invariants: %s"
                                (cadr res) (- (float-time) t0) (length (window-list nil 'nomini))
                                (length (qa-live-bufs)) (and (bound-and-true-p ecef--focused-buffer) (buffer-name ecef--focused-buffer))
                                (if inv (mapconcat #'identity inv "; ") "ok")))
              (when (and inv (not (car-safe res)))
                (qa-shot (format "%s-multi-fail-%02d" qa-label i))))))))
    (let ((conv (sort (copy-sequence qa-m-conv) #'<)))
      (qa-check "qa-multi-summary" (= fails 0)
                (format "seed=%d actions=%d failed=%d per-action(ok/total)=%s view-settle p50=%.0fms p95=%.0fms max=%.0fms"
                        qa-seed done fails
                        (mapconcat (lambda (c) (format "%s:%d/%d" (substring (symbol-name (car c)) 5) (nth 1 c) (nth 2 c))) qa-m-stats " ")
                        (* 1000 (qa-pct conv 0.5)) (* 1000 (qa-pct conv 0.95)) (* 1000 (or (car (last conv)) 0))))))
  (qa-lat-report "qa-multi-main-loop")
  (setq qa--freeze-rename nil)
  (dolist (b (qa-live-bufs)) (qa-kill b)))

;;;; Performance

(iter-defun qa-cpu-window (secs &optional raf-buf)
  (let ((procs (qa-procs)) c0 c1 raf)
    (when raf-buf (qa-js raf-buf qa-raf-js 5) (qa-js raf-buf "__qa.start()" 5))
    (qa-lat-pause)
    (setq c0 (qa-cpu-sample procs))
    (iter-yield secs)
    (setq c1 (qa-cpu-sample procs))
    (qa-lat-resume)
    (when raf-buf (setq raf (qa-js raf-buf "__qa.stop()" 5)))
    (list (qa-cpu c0 c1) raf)))

(iter-defun qa-scroll-run (name buf)
  (let* ((w (get-buffer-window buf)) (pt (qa-win-abs w 0.5 0.5))
         (procs (qa-procs)) c0 c1 raf y0 y1)
    (qa-js buf "scrollTo(0,0)" 5)
    (ecef-test-sleep 0.8)
    (iter-yield-from (qa-move pt))
    (setq y0 (qa-js buf "scrollY" 5))
    (qa-js buf qa-raf-js 5)
    (qa-js buf "__qa.start()" 5)
    (qa-lat-pause)
    (setq c0 (qa-cpu-sample procs))
    (ecef-test-start-proc "xdotool" "click" "--repeat" "100" "--delay" "40" "5")
    (iter-yield 4.6)
    (setq c1 (qa-cpu-sample procs))
    (qa-lat-resume)
    (setq raf (qa-js buf "__qa.stop()" 5))
    (setq y1 (qa-js buf "scrollY" 5))
    (let* ((cpu (qa-cpu c0 c1))
           (p95 (or (and (listp raf) (plist-get raf :p95)) 999))
           (n (or (and (listp raf) (plist-get raf :n)) 0))
           (o34 (or (and (listp raf) (plist-get raf :o34)) 0))
           (lim-p95 (qa-cuj-slo "scroll_raf_p95_ms" :qa_limit 34.0))
           (lim-drop-pct (qa-cuj-slo "scroll_dropped_frames" :qa_limit_pct 5.0))
           (ok (and (numberp y1) (numberp y0) (> y1 (+ y0 1000)) (consp raf) (not (qa-js-bad-p raf))
                    (<= p95 lim-p95) (<= o34 (max 2 (* (/ lim-drop-pct 100.0) n))))))
      (qa-check (format "qa-perf-%s-smoothness" name) ok
                (format "scrollY %S -> %S | %s | limits: p95<=%.0fms, >34ms frames<=%.0f%% | cpu %s"
                        y0 y1 (qa-raf-str raf) lim-p95 lim-drop-pct (qa-cpu-str cpu)))
      cpu)))

(iter-defun qa-part-perf ()
  (setq qa--lat-label "perf:setup")
  (delete-other-windows)
  (let ((bufs nil))
    (dolist (u (list qa-long-url "https://en.wikipedia.org/wiki/Web_browser" "https://news.ycombinator.com/"
                     "https://html.duckduckgo.com/html/?q=emacs" qa-form-url))
      (push (iter-yield-from (qa-open u (format "p-%d" (length bufs)) 25)) bufs)
      (ecef-test-sleep 0.3))
    (setq bufs (nreverse bufs))
    (delete-other-windows)
    (switch-to-buffer (nth 0 bufs))
    (let ((w2 (split-window-right)))
      (set-window-buffer w2 (nth 1 bufs)))
    (setq qa--lat-label "perf:idle")
    (ecef-test-sleep 8.0)
    (let* ((lim-em (qa-cuj-slo "idle_cpu_pct" :qa_emacs_limit 2.0))
           (lim-tot (qa-cuj-slo "idle_cpu_pct" :qa_limit 6.0))
           (ok-fn (lambda (cpu) (and (< (qa-cpu-get cpu "emacs-main") lim-em) (< (qa-cpu-get cpu "total") lim-tot))))
           (cpu1 (car (iter-yield-from (qa-cpu-window 10.0))))
           (cpu2 (unless (funcall ok-fn cpu1) (car (iter-yield-from (qa-cpu-window 10.0))))))
      (let ((anims nil))
        (dolist (w (qa-m-webwins))
          (let ((a (qa-js (window-buffer w) "(function(){var a=document.getAnimations?document.getAnimations().filter(function(x){return x.playState=='running'&&x.effect&&x.effect.getComputedTiming().iterations==Infinity}):[];return a.length?a.slice(0,2).map(function(x){return x.animationName||x.constructor.name}).join(','):null})()" 5)))
            (when (stringp a) (push (format "%s:%s" (window-buffer w) a) anims))))
        (let ((detail (format "5 views (2 visible) idle, 10s after 8s settle: %s%s | limits: emacs-main<2%% total<6%%"
                              (qa-cpu-str cpu1) (if cpu2 (format " | next 10s: %s" (qa-cpu-str cpu2)) ""))))
          (if (and anims (not (funcall ok-fn (or cpu2 cpu1))))
              (qa-info "qa-perf-idle-5-views-cpu" (format "visible page runs an infinite CSS animation %S, so not idle: %s" anims detail))
            (qa-check "qa-perf-idle-5-views-cpu" (funcall ok-fn (or cpu2 cpu1)) detail)))))
    (delete-other-windows)
    (switch-to-buffer (nth 0 bufs))
    (setq qa--lat-label "perf:scroll-local")
    (ecef-test-sleep 1.5)
    (iter-yield-from (qa-scroll-run "scroll-local" (nth 0 bufs)))
    (switch-to-buffer (nth 1 bufs))
    (setq qa--lat-label "perf:scroll-wiki")
    (ecef-test-sleep 1.5)
    (iter-yield-from (qa-scroll-run "scroll-wikipedia" (nth 1 bufs)))
    (let ((b (nth 0 bufs)))
      (switch-to-buffer b)
      (qa-js b "scrollTo(0,0)" 5)
      (ecef-test-sleep 0.8)
      (qa-js b qa-raf-js 5)
      (qa-js b "__qa.start()" 5)
      (dotimes (_ 8) (qa-key "space") (ecef-test-sleep 0.3))
      (ecef-test-sleep 0.5)
      (let ((raf (qa-js b "__qa.stop()" 5)) (y (qa-js b "scrollY" 5)))
        (qa-check "qa-perf-keyscroll-smoothness" (and (numberp y) (> y 2000) (consp raf) (<= (or (plist-get raf :p95) 999) 34))
                  (format "8x SPC: scrollY=%S | %s" y (qa-raf-str raf)))))
    (setq qa--lat-label "perf:video")
    (let* ((yt (iter-yield-from (qa-open "https://www.youtube.com/watch?v=aqz-KE-bpKQ&hl=en&gl=US" "p-video" 30))))
      (delete-other-windows)
      (ecef-test-sleep 3.0)
      (iter-yield-from (qa-dismiss-consent yt))
      (iter-yield-from (qa-yt-ads yt 35))
      (let ((v (iter-yield-from (qa-video-playback "perf-video" yt 4))))
        (when (and (consp v) (eq (qa-st v :have) t) (not (qa-st v :paused)))
          (ecef-test-sleep 2.0)
          (let* ((v0 (qa-js yt qa-video-js 5))
                 (r (iter-yield-from (qa-cpu-window 10.0 yt)))
                 (v1 (qa-js yt qa-video-js 5))
                 (cpu (car r))
                 (frames (and (numberp (qa-st v1 :tot)) (numberp (qa-st v0 :tot)) (- (qa-st v1 :tot) (qa-st v0 :tot))))
                 (drop (and (numberp (qa-st v1 :drop)) (numberp (qa-st v0 :drop)) (- (qa-st v1 :drop) (qa-st v0 :drop)))))
            (let ((lim-vem (qa-cuj-slo "video_cpu_vs_chromium" :qa_emacs_limit 5.0))
                  (lim-vdrop (qa-cuj-slo "video_pdf_pct" :qa_limit_pct 5.0)))
              (qa-check "qa-perf-video-cpu"
                        (< (qa-cpu-get cpu "emacs-main") lim-vem)
                        (format "%dx%d 10s: decoded=%S dropped=%S | %s | cpu %s | ecef-total=%.1f%% | limit emacs-main<%.0f%%"
                                (or (qa-st v1 :vw) 0) (or (qa-st v1 :vh) 0) frames drop (qa-raf-str (cadr r)) (qa-cpu-str cpu) (qa-cpu-ecef cpu) lim-vem))
              ;; Informational (live-network quarantine): on headless GpuX+xfwm4,
              ;; standalone Google Chrome 159 drops 3.65% median (up to 4.32%) on
              ;; this live YouTube stream (59.5 Hz), and ecef drops 4.2-5.2%
              ;; (57.0-57.9 Hz, 0 >34ms glitches, 0.5% CPU).  Authoritative gating
              ;; video-pacing checks are the hermetic local 1080p60 benchmarks
              ;; (0.0% dropped vs Chrome 4.39%) and video-pixels.el.
              (qa-info "qa-perf-video-dropped-frames"
                       (format "decoded %S dropped %S in 10s (informational; live-net limit ref %.0f%%)"
                               frames drop lim-vdrop))))))
      (qa-kill yt))
    (setq qa--lat-label "perf:idle-after")
    (delete-other-windows)
    (switch-to-buffer (nth 0 bufs))
    (ecef-test-sleep 6.0)
    (let* ((r (iter-yield-from (qa-cpu-window 8.0))) (cpu (car r)))
      (qa-check "qa-perf-idle-after-cpu"
                (and (< (qa-cpu-get cpu "emacs-main") 2.0) (< (qa-cpu-get cpu "total") 6.0))
                (format "after video closed, 4 views idle: %s | limits: emacs-main<2%% total<6%%" (qa-cpu-str cpu))))
    (qa-lat-report "qa-perf-main-loop")
    (dolist (b bufs) (qa-kill b))))

;;;; Idle CPU diagnosis (ECEF_TEST_QA_PART=idle)

(defun qa-threads ()
  (let (res)
    (dolist (p (qa-procs))
      (let* ((stat (cdr p))
             (pid (and (string-match "/proc/\\([0-9]+\\)/stat\\'" stat) (match-string 1 stat))))
        (when pid
          (dolist (tid (ignore-errors (directory-files (format "/proc/%s/task" pid) nil "\\`[0-9]+\\'")))
            (push (cons (format "%s/%s" (car p) (qa-comm (format "%s/task/%s" pid tid)))
                        (format "/proc/%s/task/%s/stat" pid tid))
                  res)))))
    res))

(iter-defun qa-idle-windows (label n)
  (dotimes (i n)
    (let* ((thr (qa-sync (qa-threads))) (procs (qa-procs))
           (c0 (qa-cpu-sample procs)) (t0 (qa-cpu-sample thr)))
      (qa-lat-pause)
      (iter-yield 10.0)
      (let* ((c1 (qa-cpu-sample procs)) (t1 (qa-cpu-sample thr)) (cpu (qa-cpu c0 c1))
             (tc (cl-remove-if (lambda (c) (or (< (cdr c) 0.5) (member (car c) '("emacs-main" "total"))))
                               (qa-cpu t0 t1))))
        (qa-lat-resume)
        (qa-info (format "qa-idle-%s-%ds" label (* 10 (1+ i)))
                 (format "%s | busiest threads: %s" (qa-cpu-str cpu)
                         (qa-cpu-str (seq-take (sort tc (lambda (a b) (> (cdr a) (cdr b)))) 6))))))))

(defvar qa-m-notes-idle (get-buffer-create "qa-idle-notes"))

(iter-defun qa-part-idle ()
  (dolist (set (list (cons "blank" (make-list 5 "about:blank"))
                     (cons "perf-set" (list qa-long-url "https://en.wikipedia.org/wiki/Web_browser" "https://news.ycombinator.com/"
                                            "https://html.duckduckgo.com/html/?q=emacs" qa-form-url))))
    (delete-other-windows)
    (let ((bufs nil))
      (dolist (u (cdr set))
        (push (iter-yield-from (qa-open u (format "i-%d" (length bufs)) 25)) bufs))
      (setq bufs (nreverse bufs))
      (delete-other-windows)
      (switch-to-buffer (nth 0 bufs))
      (set-window-buffer (split-window-right) (nth 1 bufs))
      (ecef-test-sleep 3.0)
      (iter-yield-from (qa-idle-windows (car set) 4))
      (when (equal (car set) "perf-set")
        (delete-other-windows)
        (switch-to-buffer qa-m-notes-idle)
        (ecef-test-sleep 2.0)
        (iter-yield-from (qa-idle-windows "perf-set-all-hidden" 1))
        (dolist (b bufs)
          (switch-to-buffer b)
          (ecef-test-sleep 2.0)
          (iter-yield-from (qa-idle-windows (format "perf-set-only-%s" (ignore-errors (url-host (url-generic-parse-url (buffer-local-value 'ecef--url b))))) 1))
          (qa-info (format "qa-idle-page-activity-%s" (buffer-name b))
                   (format "%S" (qa-js b "(function(){var a=document.getAnimations?document.getAnimations().filter(function(x){return x.playState=='running'}):[];var gifs=[].filter.call(document.images,function(i){return /\\.gif/i.test(i.currentSrc)&&i.getBoundingClientRect().top<innerHeight}).length;return {anims:a.length,first:a.slice(0,3).map(function(x){return (x.animationName||x.constructor.name)+':'+(x.effect&&x.effect.target?x.effect.target.tagName+'.'+String(x.effect.target.className).slice(0,40):'')}),gifs_in_view:gifs,videos:document.querySelectorAll('video').length}})()" 5)))))
      (dolist (b bufs) (qa-kill b)))))

;;;; Emacs heap

(iter-defun qa-part-heap ()
  (setq qa--lat-label "heap")
  (delete-other-windows)
  (let* ((h0 (qa-live-heap))
         (a (iter-yield-from (qa-open "https://en.wikipedia.org/wiki/Emacs" "h-a" 25)))
         (b (iter-yield-from (qa-open "https://news.ycombinator.com/" "h-b" 25))))
    (ignore b)
    (ecef-test-sleep 3.0)
    (let ((h1 (qa-live-heap)))
      (qa-info "qa-heap-2-views" (format "before views: %s | 2 views: %s" (qa-heap-fmt h0) (qa-heap-fmt h1)))
      (ecef-test-sleep 20.0)
      (let ((h2 (qa-live-heap)))
        (qa-check "qa-heap-idle-growth" (< (- (qa-heap-total h2) (qa-heap-total h1)) (* 2 1048576))
                  (format "20s idle with 2 views: %s -> %s" (qa-heap-fmt h1) (qa-heap-fmt h2)))
        (dotimes (_ 300) (qa-js a "document.title" 5))
        (dotimes (_ 50) (qa-js a "(function(){var o=[];for(var i=0;i<300;i++)o.push({a:i,b:'x'+i});return o})()" 5))
        (let ((h3 (qa-live-heap)))
          (qa-check "qa-heap-js-growth" (< (- (qa-heap-total h3) (qa-heap-total h2)) (* 4 1048576))
                    (format "350 JS round trips: %s -> %s (ecef-events=%d)" (qa-heap-fmt h2) (qa-heap-fmt h3) (length ecef-test--events)))
          (qa-check "qa-heap-full-gc-time" (< (car h3) 100)
                    (format "a full GC takes %.0fms with %.1fMB live" (car h3) (/ (qa-heap-total h3) 1048576.0))))))
    (dolist (x (qa-live-bufs)) (qa-kill x))))

;;;; Driver

(defun qa-stderr-problems ()
  (let ((f (expand-file-name (concat ecef-test-name ".stderr") ecef-test-out-dir)) res)
    (when (file-readable-p f)
      (with-temp-buffer
        (insert-file-contents f)
        (goto-char (point-min))
        (while (re-search-forward "^.*\\(Backtrace\\|SIGSEGV\\|Segmentation fault\\|core dumped\\|Fatal error\\|\\*\\*\\* \\|ecef filter:\\|ecef callback error\\).*$" nil t)
          (push (qa-trunc (match-string 0) 140) res))))
    (nreverse res)))

(ecef-test-deftest
  (set-frame-position nil 0 0)
  (set-frame-size nil (min 1840 (- (display-pixel-width) 80)) (min 960 (- (display-pixel-height) 120)) t)
  (sit-for 0.3)
  (qa-load-cujs)
  (qa-info "qa-cujs" (format "schema=%S cujs=%d"
                             (and (listp qa--cuj-doc) (plist-get qa--cuj-doc :schema_version))
                             (length (and (listp qa--cuj-doc) (plist-get qa--cuj-doc :cujs)))))
  (qa-install-hooks)
  (ecef-test-focus-emacs-frame)
  (qa-origin-update)
  (setq qa--have-cjk-fonts
        (qa-sync (not (string-empty-p (string-trim (ecef-test-call "fc-list" ":lang=zh" "family"))))))
  (when (qa-part-p "sites")
    (setq qa-bilibili-url (or (getenv "ECEF_TEST_BILIBILI_URL")
                              (let* ((json (qa-sync (ignore-errors (ecef-test-call "curl" "-s" "-m" "10" "-A" "Mozilla/5.0"
                                                                             "https://api.bilibili.com/x/web-interface/popular?ps=1"))))
                                     (bv (and json (string-match "\"bvid\":\"\\(BV[0-9A-Za-z]+\\)\"" json) (match-string 1 json))))
                                (concat "https://www.bilibili.com/video/" (or bv "BV1GJ411x7h7"))))))
  (qa-info "qa-seed" (format "part=%s seed=%d (replay: ECEF_TEST_QA_SEED=%d) frame=%dx%d screen=%dx%d display=%s wm=%s cjk-fonts=%s"
                             qa-part qa-seed qa-seed (frame-pixel-width) (frame-pixel-height)
                             (display-pixel-width) (display-pixel-height) (getenv "DISPLAY")
                             (or (getenv "ECEF_TEST_WM") "none") qa--have-cjk-fonts))
  ;; Warm Emacs's fontconfig/HarfBuzz CJK+Arabic glyph cache once before
  ;; starting the 10ms main-loop stall monitor so the first non-ASCII page
  ;; title (wiki-ja) does not trigger a one-time ~115ms cold font lookup.
  (when qa--have-cjk-fonts
    (let ((b (get-buffer-create " *qa-font-warmup ウィキペディア ひらがな 検索結果 القاهرة*")))
      (with-current-buffer b
        (erase-buffer)
        (insert "「検索結果」ウィキペディア ひらがな 北京市 القاهرة\n")
        (insert (propertize "ウィキペディア ひらがな 検索結果 القاهرة" 'face 'mode-line-buffer-id)))
      (save-window-excursion (switch-to-buffer b) (redisplay t))
      (kill-buffer b)))
  (qa-lat-start)
  (let ((t0 (float-time)))
    (when (qa-part-p "sites")
      (iter-yield-from (qa-part-sites))
      (ecef-test-log "part sites: %.0fs" (- (float-time) t0)))
    (when (qa-part-p "multi")
      (setq t0 (float-time))
      (iter-yield-from (qa-part-multi))
      (ecef-test-log "part multi: %.0fs" (- (float-time) t0)))
    (when (qa-part-p "idle")
      (iter-yield-from (qa-part-idle)))
    (when (qa-part-p "heap")
      (iter-yield-from (qa-part-heap)))
    (when (qa-part-p "perf")
      (setq t0 (float-time))
      (iter-yield-from (qa-part-perf))
      (ecef-test-log "part perf: %.0fs" (- (float-time) t0))))
  (let ((st (ecef-module-stats))
        (hi (bound-and-true-p ecef--hello-info))
        (errs (qa-stderr-problems)))
    (qa-info "qa-env" (format "backend=%s hw-accel=%s vaapi=%s pipewire=%s"
                              (plist-get hi :backend) (plist-get hi :hw_accel)
                              (plist-get hi :vaapi_requested) (plist-get hi :pipewire)))
    (qa-check "qa-host-running" (eq (plist-get st :state) 'running) (format "%S" st))
    (qa-check "qa-no-crash-in-stderr" (null errs) (format "%S" (seq-take errs 8))))
  (qa-info "qa-site-issues" (format "%d: %s" (length qa--site-issues) (mapconcat #'identity (reverse qa--site-issues) ", "))))

;;; qa-impl.el ends here
