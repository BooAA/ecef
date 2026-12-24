;;; goldens.el --- Pixel golden visual-regression suite with SSIM for ecef -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; Run all scales: python3 tests/goldens.py --run
;; Update goldens: python3 tests/goldens.py --run --update-goldens
;; Single scale:   ECEF_SCALE=1 tests/run-test.sh goldens

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-golden-scale (or (getenv "ECEF_SCALE") "1"))
(defvar ecef-golden-scenarios (or (getenv "ECEF_GOLDEN_SCENARIOS") "all"))
(defvar ecef-golden--proj-dir
  (or (getenv "ECEF_TEST_PROJ")
      (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name)))))
(defvar ecef-golden-dir
  (file-name-as-directory (expand-file-name "tests/goldens" ecef-golden--proj-dir)))
(defvar ecef-golden-script
  (expand-file-name "tests/goldens.py" ecef-golden--proj-dir))

;; Set HiDPI scale BEFORE ecef-host is spawned.
(setq ecef-scale-factor (string-to-number ecef-golden-scale))

(defconst ecef-golden--hidpi-html
  "<!doctype html><html><head><meta charset='utf-8'><title>HIDPI</title><style>
*{box-sizing:border-box}
html,body{margin:0;padding:0;background:#f8f9fa;font-family:'DejaVu Sans',sans-serif;color:#1d3557}
#hdr{height:48px;background:linear-gradient(90deg,#1d3557,#457b9d);color:#fff;padding:12px 20px;font-size:20px;font-weight:700}
#box{position:absolute;left:40px;top:80px;width:160px;height:120px;background:#e63946;border:4px solid #1d3557;border-radius:10px}
#box2{position:absolute;left:230px;top:80px;width:160px;height:120px;background:#2a9d8f;border:2px solid #264653}
#line1{position:absolute;left:420px;top:80px;width:1px;height:120px;background:#0000ff}
#line2{position:absolute;left:440px;top:80px;width:2px;height:120px;background:#e76f51}
#dpr{position:absolute;left:40px;top:220px;padding:8px 14px;background:#264653;color:#f4a261;font-size:18px;font-family:'DejaVu Sans Mono',monospace;border-radius:6px}
#vec{position:absolute;left:470px;top:80px}
#txt{position:absolute;left:40px;top:280px;width:540px;font-size:16px;line-height:1.5}
</style></head><body>
<div id='hdr'>ECEF Visual Golden — HiDPI</div>
<div id='box'></div><div id='box2'></div><div id='line1'></div><div id='line2'></div>
<svg id='vec' width='120' height='120' viewBox='0 0 120 120'>
  <circle cx='60' cy='60' r='50' fill='#e9c46a' stroke='#264653' stroke-width='4'/>
  <polygon points='60,18 72,48 104,48 78,68 88,98 60,80 32,98 42,68 16,48 48,48' fill='#e76f51'/>
</svg>
<div id='dpr'>DPR=?</div>
<div id='txt'>Crisp subpixel text rendering check: The quick brown fox jumps over the lazy dog 0123456789.</div>
<script>function __updDpr(){document.getElementById('dpr').textContent='DPR='+window.devicePixelRatio;}__updDpr();window.addEventListener('resize',__updDpr);</script>
</body></html>")

(defconst ecef-golden--cjk-rtl-html
  "<!doctype html><html><head><meta charset='utf-8'><title>CJK-RTL</title><style>
html,body{margin:0;padding:24px;background:#ffffff;color:#111111}
h1{margin:0 0 16px 0;font-family:'DejaVu Sans',sans-serif;font-size:22px;color:#1d3557}
.card{margin:0 0 14px 0;padding:12px 16px;border:2px solid #cbd5e1;border-radius:6px;background:#f8fafc;font-size:20px;line-height:1.6}
.zh{font-family:'Noto Sans CJK SC','DejaVu Sans',sans-serif}
.ja{font-family:'Noto Sans CJK JP','DejaVu Sans',sans-serif}
.ko{font-family:'Noto Sans CJK KR','DejaVu Sans',sans-serif}
.ar{font-family:'Noto Naskh Arabic','DejaVu Sans',sans-serif;font-size:24px}
.he{font-family:'Noto Sans Hebrew','DejaVu Sans',sans-serif;font-size:22px}
</style></head><body>
<h1>CJK &amp; RTL Typography Golden</h1>
<div class='card zh' lang='zh-Hans'>中文排版测试：嵌入式浏览器硬件加速渲染 2026</div>
<div class='card ja' lang='ja'>日本語テキスト：ひらがな・カタカナ・漢字の表示確認</div>
<div class='card ko' lang='ko'>한국어 텍스트 렌더링 테스트: 가나다라마바사 12345</div>
<div class='card ar' dir='rtl' lang='ar'>مرحبا بالعالم — اختبار النص العربي من اليمين إلى اليسار (2026)</div>
<div class='card he' dir='rtl' lang='he'>שלום עולם — בדיקת טקסט עברי מימין לשמאל עם ECEF 123</div>
</body></html>")

(defconst ecef-golden--hints-html
  "<!doctype html><html><head><meta charset='utf-8'><title>HINTS</title><style>
html,body{margin:0;padding:30px;background:#ffffff;font-family:'DejaVu Sans',sans-serif;color:#111}
.grid{display:grid;grid-template-columns:repeat(3,220px);gap:28px;margin-top:24px}
a,button,input,select{font-family:'DejaVu Sans',sans-serif;font-size:16px;padding:10px 14px;border:2px solid #334155;border-radius:6px;background:#e2e8f0;color:#0f172a;text-decoration:none;display:inline-block}
a{background:#dbeafe;border-color:#1d4ed8}
button{background:#dcfce7;border-color:#15803d}
input{background:#ffffff;width:200px}
</style></head><body>
<h2 style='margin:0'>Link Hints Visual Golden</h2>
<div class='grid'>
  <a id='l1' href='#one'>First Link</a>
  <a id='l2' href='#two'>Second Link</a>
  <a id='l3' href='#three'>Third Link</a>
  <button id='b1' type='button'>Action Alpha</button>
  <button id='b2' type='button'>Action Beta</button>
  <input id='in1' type='text' value='Sample Input'>
</div>
</body></html>")

(defconst ecef-golden--split-a-html
  "<!doctype html><html><head><meta charset='utf-8'><title>SPLIT-A</title><style>
html,body{margin:0;height:100%;background:#fef2f2;font-family:'DejaVu Sans',sans-serif;color:#7f1d1d}
.ban{padding:18px;background:#dc2626;color:#fff;font-size:20px;font-weight:700}
.box{margin:24px;width:180px;height:100px;background:#f87171;border:4px solid #991b1b}
</style></head><body><div class='ban'>PANE ALPHA</div><div class='box'></div></body></html>")

(defconst ecef-golden--split-b-html
  "<!doctype html><html><head><meta charset='utf-8'><title>SPLIT-B</title><style>
html,body{margin:0;height:100%;background:#ecfdf5;font-family:'DejaVu Sans',sans-serif;color:#064e3b}
.ban{padding:18px;background:#059669;color:#fff;font-size:20px;font-weight:700}
.box{margin:24px;width:180px;height:100px;background:#34d399;border:4px solid #065f46}
</style></head><body><div class='ban'>PANE BETA</div><div class='box'></div></body></html>")

(iter-defun ecef-golden--wait-stable (id)
  "Yield until view ID's fonts are ready and two animation frames have painted."
  (ecef-test-js
   id
   "(function(){window.__ecefFontsDone=false;(document.fonts?document.fonts.ready:Promise.resolve()).then(function(){requestAnimationFrame(function(){requestAnimationFrame(function(){window.__ecefFontsDone=true;});});});return true;})()"
   0)
  (ecef-test-await (eq (ecef-test-js id "window.__ecefFontsDone" 0) t) 8)
  (ecef-test-sleep 0.15))

(defun ecef-golden--capture (xid out-path)
  "Capture X11 window XID to OUT-PATH via `import'."
  (call-process "import" nil nil nil "-window" (format "0x%x" xid) (concat "png:" out-path)))

(defun ecef-golden--compare (name actual-file &optional no-update)
  "Compare ACTUAL-FILE against tests/goldens/NAME.png and return (RC . OUT)."
  (let* ((golden (expand-file-name (concat name ".png") ecef-golden-dir))
         (diff (expand-file-name (concat name "-diff.png") ecef-test-out-dir))
         (args (append (list ecef-golden-script "compare"
                             "--golden" golden
                             "--actual" actual-file
                             "--diff" diff)
                       (when no-update (list "--no-update")))))
    (with-temp-buffer
      (let ((rc (apply #'call-process "python3" nil t nil args)))
        (cons rc (string-trim (buffer-string)))))))

(iter-defun ecef-golden--load-and-wait (buf id url)
  (let ((t0 (float-time)))
    (with-current-buffer buf (ecef-open url))
    (ecef-test-await
     (ecef-test-find-event ecef--evt-load-state t0 id
                          (lambda (d) (equal (plist-get d :state) "succeeded")))
     15))
  (iter-yield-from (ecef-golden--wait-stable id)))

(ecef-test-deftest
  (blink-cursor-mode -1)
  (setq resize-mini-windows nil)
  (message nil)
  (delete-other-windows)
  (let* ((dir (file-name-as-directory (expand-file-name "goldens-site" ecef-test-out-dir))))
    (make-directory dir t)
    (with-temp-file (expand-file-name "hidpi.html" dir) (insert ecef-golden--hidpi-html))
    (with-temp-file (expand-file-name "cjk-rtl.html" dir) (insert ecef-golden--cjk-rtl-html))
    (with-temp-file (expand-file-name "hints.html" dir) (insert ecef-golden--hints-html))
    (with-temp-file (expand-file-name "split-a.html" dir) (insert ecef-golden--split-a-html))
    (with-temp-file (expand-file-name "split-b.html" dir) (insert ecef-golden--split-b-html))

    (let* ((srv (ecef-test-http-start dir))
           (base (format "http://127.0.0.1:%d" (cdr srv)))
           (scale-str ecef-golden-scale)
           (scale-num (string-to-number scale-str))
           (buf (ecef-test-open (concat base "/hidpi.html") 25))
           (id (buffer-local-value 'ecef--id buf))
           (xid (buffer-local-value 'ecef--xid buf)))
      (ecef-test-await-geom xid (get-buffer-window buf) 10)
      (iter-yield-from (ecef-golden--wait-stable id))

      ;; 1. HiDPI golden (1x / 1.5x / 2x)
      (ecef-test-await
       (let ((d (ecef-test-js id "window.devicePixelRatio" 0)))
         (and (numberp d) (< (abs (- d scale-num)) 0.05)))
       5)
      (ecef-test-js id "if(typeof __updDpr==='function')__updDpr();true" 0)
      (iter-yield-from (ecef-golden--wait-stable id))
      (let* ((dpr (ecef-test-js id "window.devicePixelRatio" 0))
             (gname (format "hidpi-%sx" scale-str))
             (actual (expand-file-name (concat gname "-actual.png") ecef-test-out-dir)))
        (ecef-test-report (format "goldens-%s-dpr" gname)
                         (and (numberp dpr) (< (abs (- dpr scale-num)) 0.05))
                         (format "dpr=%S want=%s" dpr scale-str))
        (ecef-golden--capture xid actual)
        (let ((res (ecef-golden--compare gname actual)))
          (ecef-test-report (format "goldens-%s" gname)
                           (= (car res) 0)
                           (cdr res))))

      (when (equal ecef-golden-scenarios "all")
        ;; 1b. Injected rendering regression check (must FAIL SSIM and save diff PNG)
        (let ((actual (expand-file-name "hidpi-1x-injected-actual.png" ecef-test-out-dir))
              (diff (expand-file-name "hidpi-1x-diff.png" ecef-test-out-dir)))
          (ecef-test-js
           id
           "(function(){var b=document.getElementById('box');b.style.left='120px';b.style.top='130px';b.style.background='#00ff00';document.getElementById('hdr').textContent='INJECTED REGRESSION';return true;})()"
           0)
          (iter-yield-from (ecef-golden--wait-stable id))
          (ecef-golden--capture xid actual)
          (let* ((res (ecef-golden--compare "hidpi-1x" actual t))
                 (diff-ok (and (file-exists-p diff)
                               (> (file-attribute-size (file-attributes diff)) 100))))
            (ecef-test-report "goldens-injected-regression"
                             (and (/= (car res) 0) diff-ok)
                             (format "rc=%d diff-exists=%S %s" (car res) diff-ok (cdr res)))))

        ;; 2. CJK and RTL text rendering
        (iter-yield-from (ecef-golden--load-and-wait buf id (concat base "/cjk-rtl.html")))
        (let ((actual (expand-file-name "cjk-rtl-actual.png" ecef-test-out-dir)))
          (ecef-golden--capture xid actual)
          (let ((res (ecef-golden--compare "cjk-rtl" actual)))
            (ecef-test-report "goldens-cjk-rtl" (= (car res) 0) (cdr res))))

        ;; 3. Link-hint labels (`ecef-hints')
        (iter-yield-from (ecef-golden--load-and-wait buf id (concat base "/hints.html")))
        (with-current-buffer buf (ecef-hints))
        (ecef-test-await
         (let ((n (ecef-test-js id "document.querySelectorAll('.ecef-hint').length" 1)))
           (and (numberp n) (>= n 6)))
         8)
        (iter-yield-from (ecef-golden--wait-stable id))
        (let ((actual (expand-file-name "hints-actual.png" ecef-test-out-dir)))
          (ecef-golden--capture xid actual)
          (let ((res (ecef-golden--compare "hints" actual)))
            (ecef-test-report "goldens-hints" (= (car res) 0) (cdr res))))
        (when (fboundp 'ecef-hints-cancel) (ecef-hints-cancel))
        (ecef-test-sleep 0.1)

        ;; 4. Emacs window splits (C-x 3 horizontal and C-x 2 vertical)
        (iter-yield-from (ecef-golden--load-and-wait buf id (concat base "/split-a.html")))
        (let* ((w-right (split-window-right))
               (buf-b (progn
                        (select-window w-right)
                        (ecef-test-open (concat base "/split-b.html") 20)))
               (id-b (buffer-local-value 'ecef--id buf-b))
               (xid-b (buffer-local-value 'ecef--xid buf-b)))
          (ecef-test-await-geom xid (get-buffer-window buf) 10)
          (ecef-test-await-geom xid-b (get-buffer-window buf-b) 10)
          (iter-yield-from (ecef-golden--wait-stable id))
          (iter-yield-from (ecef-golden--wait-stable id-b))
          (let ((actual (expand-file-name "splits-h-actual.png" ecef-test-out-dir)))
            (ecef-golden--capture (ecef-test-frame-xid) actual)
            (let ((res (ecef-golden--compare "splits-h" actual)))
              (ecef-test-report "goldens-splits-h" (= (car res) 0) (cdr res))))
          ;; Vertical split (C-x 2)
          (select-window (get-buffer-window buf))
          (delete-other-windows)
          (let ((w-below (split-window-below)))
            (set-window-buffer w-below buf-b)
            (select-window w-below))
          (ecef-test-await-geom xid (get-buffer-window buf) 10)
          (ecef-test-await-geom xid-b (get-buffer-window buf-b) 10)
          (iter-yield-from (ecef-golden--wait-stable id))
          (iter-yield-from (ecef-golden--wait-stable id-b))
          (let ((actual (expand-file-name "splits-v-actual.png" ecef-test-out-dir)))
            (ecef-golden--capture (ecef-test-frame-xid) actual)
            (let ((res (ecef-golden--compare "splits-v" actual)))
              (ecef-test-report "goldens-splits-v" (= (car res) 0) (cdr res))))
          (select-window (get-buffer-window buf))
          (delete-other-windows)
          (let ((kill-buffer-query-functions nil))
            (when (buffer-live-p buf-b) (kill-buffer buf-b)))))

      (when (process-live-p (car srv))
        (delete-process (car srv))))))

;;; goldens.el ends here
