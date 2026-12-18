;;; hints.el --- Link hints tests (links, inputs, iframes, many links, copy, new-buf) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)

(defvar ecef-test-hints-dir
  (file-name-as-directory (expand-file-name "hints" ecef-test-out-dir)))
(make-directory ecef-test-hints-dir t)

(with-temp-file (expand-file-name "iframe.html" ecef-test-hints-dir)
  (insert "<!doctype html><html><body style='margin:4px'>
<a id='iflink' href='#if-hit' onclick='parent.__iframeHit = true; return false;'>Iframe Target</a>
</body></html>"))

(with-temp-file (expand-file-name "dest.html" ecef-test-hints-dir)
  (insert "<!doctype html><html><head><title>Hint Dest</title></head><body><h1>Reached</h1></body></html>"))

(with-temp-file (expand-file-name "index.html" ecef-test-hints-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Hints Test</title>
<style>a.m{display:inline-block;margin:2px 4px;font-size:12px}
#hoverbtn{display:inline-block;padding:4px 8px;background:#ccc}
#hoverbtn:hover{background:#0a0}</style></head>
<body style='margin:8px'>
<div>
  <a id='mainlink' href='/dest.html'>Main Dest</a>
  <button id='fsbtn' type='button'>Go Fullscreen</button>
  <button id='hoverbtn' type='button'>Hover Target</button>
  <input id='txt' type='text' style='width:140px'>
  <iframe id='fr' src='/iframe.html' width='180' height='40' style='border:1px solid #999'></iframe>
</div>
<div id='many'></div>
<script>
window.__iframeHit = false;
window.__manyHit = null;
window.__fsResult = null;
window.__hoverEvents = { enter: 0, over: 0 };
document.getElementById('hoverbtn').addEventListener('mouseenter', function() {
  window.__hoverEvents.enter++;
});
document.getElementById('hoverbtn').addEventListener('mouseover', function() {
  window.__hoverEvents.over++;
});
document.getElementById('fsbtn').addEventListener('click', function(e) {
  const info = {
    trusted: !!e.isTrusted,
    hasBeenActive: !!(navigator.userActivation && navigator.userActivation.hasBeenActive),
    isActive: !!(navigator.userActivation && navigator.userActivation.isActive),
    fsOk: false,
    fsErr: null
  };
  document.documentElement.requestFullscreen().then(function() {
    info.fsOk = true;
    window.__fsResult = info;
  }).catch(function(err) {
    info.fsErr = String(err);
    window.__fsResult = info;
  });
});
const box = document.getElementById('many');
for (let i = 0; i < 65; i++) {
  const a = document.createElement('a');
  a.className = 'm';
  a.id = 'm' + i;
  a.href = '#m' + i;
  a.textContent = 'L' + i;
  a.addEventListener('click', function(e) { e.preventDefault(); window.__manyHit = i; });
  box.appendChild(a);
}
</script></body></html>"))

(defun ecef-test--find-hint-label-js (selector &optional in-iframe)
  "Return world-1 JS that finds the displayed hint label text for SELECTOR."
  (if in-iframe
      (format "(function(){
        const fr = document.getElementById('fr');
        const el = fr.contentDocument.querySelector(%S);
        const r = el.getBoundingClientRect(), frr = fr.getBoundingClientRect();
        const tx = frr.left + r.left, ty = frr.top + r.top;
        let best = null, bd = 1e9;
        for (const h of document.querySelectorAll('div[style*=\"2147483647\"] > div')) {
          const hr = h.getBoundingClientRect();
          const d = Math.hypot(hr.left - tx, hr.top - ty);
          if (d < bd) { bd = d; best = h.textContent.trim().toLowerCase(); }
        }
        return best;
      })()" selector)
    (format "(function(){
      const el = document.querySelector(%S);
      const r = el.getBoundingClientRect();
      let best = null, bd = 1e9;
      for (const h of document.querySelectorAll('div[style*=\"2147483647\"] > div')) {
        const hr = h.getBoundingClientRect();
        const d = Math.hypot(hr.left - r.left, hr.top - r.top);
        if (d < bd) { bd = d; best = h.textContent.trim().toLowerCase(); }
      }
      return best;
    })()" selector)))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-hints-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))

    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
    (ecef-test-sleep 0.2)

    ;; 0. hints.js must not be eagerly injected before first invocation
    (let ((before-hints (ecef-test-js vid "typeof window.__ecefHints" 1)))
      (ecef-test-report "hints-not-eagerly-injected" (equal before-hints "undefined")
                       (format "typeof=%S" before-hints)))

    ;; 1. Start hints, verify many labels (>= 60) with multi-char labels, cancel with C-g
    (with-current-buffer buf (ecef-hints))
    (let ((count (ecef-test-await
                  (let ((n (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length")))
                    (and (numberp n) (> n 50) n))
                  6)))
      (ecef-test-report "hints-many-links-rendered" (and (numberp count) (>= count 60))
                       (format "count=%S" count))
      (let ((max-len (ecef-test-js vid "Math.max(...Array.from(document.querySelectorAll('div[style*=\"2147483647\"] > div')).map(e => e.textContent.trim().length))")))
        (ecef-test-report "hints-multichar-labels" (and (numberp max-len) (>= max-len 2))
                         (format "max-len=%S" max-len)))
      (ecef-hints-cancel)
      (ecef-test-sleep 0.2)
      (let ((after-cancel (ecef-test-js vid "document.querySelectorAll('div[style*=\"2147483647\"] > div').length")))
        (ecef-test-report "hints-cancel-clears" (eql after-cancel 0)
                         (format "remaining=%S" after-cancel))))

    ;; 2. Activate a multi-char link among 65 links (with backspace test)
    (with-current-buffer buf (ecef-hints))
    (let ((lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#m50")) 6)))
      (if (and (stringp lbl) (>= (length lbl) 2))
          (progn
            ;; Type first char, backspace, then full label
            (ecef-test-xdotool "type" "--delay" "40" (substring lbl 0 1))
            (ecef-test-sleep 0.1)
            (ecef-test-xdotool "key" "BackSpace")
            (ecef-test-sleep 0.1)
            (ecef-test-xdotool "type" "--delay" "40" lbl)
            (let ((hit (ecef-test-await (ecef-test-js vid "window.__manyHit" 0) 6)))
              (ecef-test-report "hints-multichar-and-backspace" (eql hit 50)
                               (format "lbl=%S hit=%S" lbl hit))))
        (ecef-hints-cancel)
        (ecef-test-report "hints-multichar-and-backspace" nil (format "bad label=%S" lbl))))

    ;; 3. Activate link inside same-origin iframe
    (with-current-buffer buf (ecef-hints))
    (let ((if-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#iflink" t)) 6)))
      (if (and (stringp if-lbl) (> (length if-lbl) 0))
          (progn
            (ecef-test-xdotool "type" "--delay" "40" if-lbl)
            (let ((hit (ecef-test-await (ecef-test-js vid "window.__iframeHit" 0) 6)))
              (ecef-test-report "hints-iframe-link" (eq hit t)
                               (format "lbl=%S hit=%S" if-lbl hit))))
        (ecef-hints-cancel)
        (ecef-test-report "hints-iframe-link" nil (format "bad label=%S" if-lbl))))

    ;; 4. Activate text input -> enters insert mode
    (with-current-buffer buf (ecef-hints))
    (let ((in-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#txt")) 6)))
      (if (and (stringp in-lbl) (> (length in-lbl) 0))
          (progn
            (ecef-test-xdotool "type" "--delay" "40" in-lbl)
            (let ((ins (ecef-test-await (buffer-local-value 'ecef--insert buf) 6)))
              (ecef-test-report "hints-input-enters-insert" ins
                               (format "lbl=%S insert=%S active=%S"
                                       in-lbl ins (ecef-test-js vid "document.activeElement.id")))
              (ecef--set-buffer-focus buf nil)
              (ecef-test-sleep 0.15)))
        (ecef-hints-cancel)
        (ecef-test-report "hints-input-enters-insert" nil (format "bad label=%S" in-lbl))))

    ;; 5. Copy link URL via ecef-hints-copy-link
    (setq kill-ring nil)
    (with-current-buffer buf (ecef-hints-copy-link))
    (let ((cp-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#mainlink")) 6)))
      (if (and (stringp cp-lbl) (> (length cp-lbl) 0))
          (progn
            (ecef-test-xdotool "type" "--delay" "40" cp-lbl)
            (let ((copied (ecef-test-await (car kill-ring) 6)))
              (ecef-test-report "hints-copy-link"
                               (and (stringp copied) (string-suffix-p "/dest.html" copied))
                               (format "lbl=%S copied=%S" cp-lbl copied))))
        (ecef-hints-cancel)
        (ecef-test-report "hints-copy-link" nil (format "bad label=%S" cp-lbl))))

    ;; 6. Clicking a button via hints grants trusted UserActivation & allows requestFullscreen()
    (with-current-buffer buf (ecef-hints))
    (let ((fs-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#fsbtn")) 6)))
      (if (and (stringp fs-lbl) (> (length fs-lbl) 0))
          (progn
            (ecef-test-xdotool "type" "--delay" "40" fs-lbl)
            (let ((res (ecef-test-await (ecef-test-js vid "window.__fsResult" 0) 6)))
              (ecef-test-report "hints-click-user-activation"
                               (and (consp res)
                                    (eq (plist-get res :trusted) t)
                                    (eq (plist-get res :hasBeenActive) t))
                               (format "lbl=%S res=%S" fs-lbl res))
              (ecef-test-report "hints-click-fullscreen"
                               (and (consp res) (eq (plist-get res :fsOk) t))
                               (format "lbl=%S res=%S" fs-lbl res))
              (ecef-test-js vid "if (document.fullscreenElement) document.exitFullscreen().catch(()=>{}); 1" 0)
              (ecef-test-await (null (ecef-test-js vid "document.fullscreenElement ? 1 : null" 0)) 4)))
        (ecef-hints-cancel)
        (ecef-test-report "hints-click-user-activation" nil (format "bad label=%S" fs-lbl))
        (ecef-test-report "hints-click-fullscreen" nil (format "bad label=%S" fs-lbl))))

    ;; 6b. Hovering an element via ecef-hints-hover (g h) sends ECEF_CMD_POINTER_MOVE
    ;;     and triggers mouseenter, mouseover, and CSS :hover.
    (with-current-buffer buf (ecef-hints-hover))
    (let ((hv-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#hoverbtn")) 6)))
      (if (and (stringp hv-lbl) (> (length hv-lbl) 0))
          (progn
            (ecef-test-xdotool "type" "--delay" "40" hv-lbl)
            (let ((hv (ecef-test-await
                       (let ((r (ecef-test-js
                                 vid
                                 "({enter: window.__hoverEvents.enter, over: window.__hoverEvents.over, css: document.getElementById('hoverbtn').matches(':hover')})"
                                 0)))
                         (and (consp r)
                              (> (or (plist-get r :enter) 0) 0)
                              (eq (plist-get r :css) t)
                              r))
                       6)))
              (ecef-test-report "hints-hover-pointer-move"
                               (and (consp hv)
                                    (> (or (plist-get hv :enter) 0) 0)
                                    (> (or (plist-get hv :over) 0) 0)
                                    (eq (plist-get hv :css) t))
                               (format "lbl=%S hv=%S" hv-lbl hv))))
        (ecef-hints-cancel)
        (ecef-test-report "hints-hover-pointer-move" nil (format "bad label=%S" hv-lbl))))

    ;; 7. Following a link via hints + ecef-back (H) returns to the previous page
    (with-current-buffer buf (ecef-hints))
    (let ((lk-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#mainlink")) 6)))
      (if (and (stringp lk-lbl) (> (length lk-lbl) 0))
          (progn
            (ecef-test-xdotool "type" "--delay" "40" lk-lbl)
            (let ((nav-ok (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Hint Dest") 8)))
              (ecef-test-report "hints-follow-link-navigates" nav-ok
                               (format "lbl=%S title=%S url=%S"
                                       lk-lbl
                                       (buffer-local-value 'ecef--title buf)
                                       (buffer-local-value 'ecef--url buf)))
              (ecef-test-report "hints-follow-link-stays-normal"
                               (not (buffer-local-value 'ecef--insert buf))
                               (format "insert=%S" (buffer-local-value 'ecef--insert buf)))
              (with-current-buffer buf (ecef-back))
              (let ((back-ok (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "Hints Test") 8)))
                (ecef-test-report "hints-follow-link-then-back" back-ok
                                 (format "title=%S url=%S"
                                         (buffer-local-value 'ecef--title buf)
                                         (buffer-local-value 'ecef--url buf))))))
        (ecef-hints-cancel)
        (ecef-test-report "hints-follow-link-navigates" nil (format "bad label=%S" lk-lbl))
        (ecef-test-report "hints-follow-link-stays-normal" nil (format "bad label=%S" lk-lbl))
        (ecef-test-report "hints-follow-link-then-back" nil (format "bad label=%S" lk-lbl))))

    ;; 8. Open link in new buffer via ecef-hints-new-buffer (switches away from buf)
    (let ((n-before (hash-table-count ecef--views)))
      (with-current-buffer buf (ecef-hints-new-buffer))
      (let ((nb-lbl (ecef-test-await (ecef-test-js vid (ecef-test--find-hint-label-js "#mainlink")) 6)))
        (if (and (stringp nb-lbl) (> (length nb-lbl) 0))
            (progn
              (ecef-test-xdotool "type" "--delay" "40" nb-lbl)
              (let ((opened (ecef-test-await (> (hash-table-count ecef--views) n-before) 8)))
                (ecef-test-report "hints-new-buffer" opened
                                 (format "lbl=%S views=%d" nb-lbl (hash-table-count ecef--views)))))
          (ecef-hints-cancel)
          (ecef-test-report "hints-new-buffer" nil (format "bad label=%S" nb-lbl)))))))
