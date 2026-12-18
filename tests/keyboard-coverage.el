;;; keyboard-coverage.el --- 100% keyboard-only web interaction coverage -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keyboard coverage and hint edge cases:
;; - links, buttons, text/checkbox/radio inputs, <select>
;; - ARIA menu, non-input [role=combobox], [role=button], <details>/<summary>
;; - cursor:pointer, open shadow DOM, same-origin iframe
;; - hover-only dropdown menu (g h -> f on revealed item) + CSS :hover dropdown
;; - dual scrollable panes (g s cycles active scroller; j/k/d/u scroll each)
;; - custom video controls (play/pause, mute, seek button + range slider)
;; - <dialog> (showModal()) and [aria-modal="true"] overlays without background leak
;; - opacity:0 phantom hint skipped
;; - styled <select> (opacity:0.01 inside cursor:pointer <span>) deduped & chosen
;; - contenteditable hint enters insert mode with caret at end of existing text
;; - ARIA datepicker td[role='gridcell'][tabindex='-1'] (and role=tab/option tabindex=-1)

;;; Code:

(require 'ecef-test-lib)
(require 'ecef-hints)

(defvar exwm--id)
(declare-function exwm-input-grab-keyboard "exwm-input")

(defvar ecef-test-kc-dir
  (file-name-as-directory (expand-file-name "kc" ecef-test-out-dir)))
(make-directory ecef-test-kc-dir t)

(with-temp-file (expand-file-name "dest.html" ecef-test-kc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>KC Dest</title></head>
<body><p>Destination reached</p></body></html>"))

(with-temp-file (expand-file-name "widgets.html" ecef-test-kc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>KC Widgets</title>
<style>
body { margin: 12px; font: 16px sans-serif; line-height: 2.2; }
.row { margin-bottom: 10px; display: flex; flex-wrap: wrap; gap: 18px; align-items: center; }
#cp { cursor: pointer; padding: 4px 10px; background: #ddd; border: 1px solid #999; }
#htrig { padding: 4px 10px; border: 1px solid #333; background: #eef; display: inline-block; }
#hmenu, #cblist, #amenu { display: none; padding: 6px; border: 1px solid #333; background: #fff; margin-top: 4px; }
</style></head><body>
<div class='row'>
  <a id='lnk' href='/dest.html'>DestLink</a>
  <button id='btn' onclick=\"window.log.push('btn')\">PlainBtn</button>
  <input id='txt' type='text' style='width:120px'>
  <input id='chk' type='checkbox'>
  <input id='rad1' type='radio' name='rg' value='r1' checked>
  <input id='rad2' type='radio' name='rg' value='r2'>
  <select id='sel' onchange=\"window.selVal=this.value\">
    <option value='alpha'>Alpha</option>
    <option value='beta'>Beta</option>
  </select>
</div>
<div class='row'>
  <span id='abtn' role='button' tabindex='0' onclick=\"window.log.push('abtn')\">AriaBtn</span>
  <div>
    <button id='cb' role='combobox' aria-expanded='false'
      onclick=\"this.setAttribute('aria-expanded','true');document.getElementById('cblist').style.display='block'\">Combo</button>
    <div id='cblist' role='listbox'>
      <div id='cbopt' role='option' onclick=\"window.cbVal='opt2';document.getElementById('cblist').style.display='none'\">OptionTwo</div>
    </div>
  </div>
  <div>
    <button id='mbtn' aria-haspopup='menu'
      onclick=\"document.getElementById('amenu').style.display='block'\">AriaMenu</button>
    <div id='amenu' role='menu'>
      <div id='mitem' role='menuitem' onclick=\"window.menuVal='m1';document.getElementById('amenu').style.display='none'\">MenuItem1</div>
    </div>
  </div>
  <details id='det'><summary id='sum'>DetailsSummary</summary><p>Inside details</p></details>
</div>
<div class='row'>
  <div id='cp' onclick=\"window.log.push('cp')\"><span>CursorPtr</span></div>
  <div id='shhost'></div>
  <iframe id='fr' srcdoc=\"<body style='margin:4px'><button id='frbtn' onclick='top.log.push(&quot;frbtn&quot;)'>FrameBtn</button></body>\"
    style='width:140px;height:44px;border:1px solid #000'></iframe>
  <div id='hwrap'>
    <span id='htrig' aria-haspopup='menu'>HoverMenu</span>
    <div id='hmenu'>
      <button id='hitem' onclick=\"window.hoverVal='picked'\">HoverItem</button>
    </div>
  </div>
</div>
<script>
window.log = [];
window.hoverEvents = [];
window.hoverTriggerClicked = false;
var sr = document.getElementById('shhost').attachShadow({mode: 'open'});
sr.innerHTML = \"<button id='shbtn' onclick=\\\"top.log.push('shbtn')\\\">ShadowBtn</button>\";
var hwrap = document.getElementById('hwrap');
var htrig = document.getElementById('htrig');
var hmenu = document.getElementById('hmenu');
['pointerover','mouseover','pointerenter','mouseenter','pointermove'].forEach(function (ev) {
  hwrap.addEventListener(ev, function () {
    window.hoverEvents.push(ev);
    hmenu.style.display = 'block';
  });
});
htrig.addEventListener('click', function () { window.hoverTriggerClicked = true; });
</script></body></html>"))

(with-temp-file (expand-file-name "panes.html" ecef-test-kc-dir)
  (insert "<!doctype html><html style='height:100%;overflow:hidden'>
<head><meta charset='utf-8'><title>KC Panes</title></head>
<body style='margin:0;height:100%;overflow:hidden;display:flex'>
  <div id='left-pane' style='width:220px;height:100%;overflow:auto;background:#eef'>
    <div style='height:3000px;padding:8px'>Left sidebar pane</div>
  </div>
  <div id='right-pane' style='flex:1;height:100%;overflow:auto;background:#fff'>
    <div style='height:4000px;padding:8px'>Main content pane</div>
  </div>
</body></html>"))

(with-temp-file (expand-file-name "media-dialog.html" ecef-test-kc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>KC Media Dialog</title>
<style>
body { margin: 16px; font: 16px sans-serif; }
.bar { display: flex; gap: 16px; align-items: center; margin-bottom: 16px; }
dialog { padding: 20px; border: 2px solid #333; }
#amodal { display: none; position: fixed; left: 200px; top: 120px; padding: 20px;
          background: #fff; border: 2px solid #06c; z-index: 1000; }
</style></head><body>
<div class='bar'>
  <video id='vid' width='120' height='60' style='background:#000'></video>
  <button id='vplay' onclick=\"window.vPlaying=!window.vPlaying\">PlayPause</button>
  <button id='vmute' onclick=\"var v=document.getElementById('vid');v.muted=!v.muted\">Mute</button>
  <button id='vff' onclick=\"window.vSeek=(window.vSeek||0)+10\">Seek10</button>
  <input id='vseek' type='range' min='0' max='100' value='20' style='width:140px'
    oninput=\"window.vRange=+this.value\">
</div>
<div class='bar'>
  <button id='bgbtn' onclick=\"window.bgClicked=true\">BackgroundBtn</button>
  <button id='open-dlg' onclick=\"document.getElementById('mdlg').showModal()\">OpenDialog</button>
  <button id='open-amodal' onclick=\"document.getElementById('amodal').style.display='block'\">OpenAriaModal</button>
</div>
<dialog id='mdlg'>
  <p>Modal Dialog</p>
  <button id='dlg-ok' onclick=\"window.dlgOk=true;document.getElementById('mdlg').close()\">ConfirmDialog</button>
</dialog>
<div id='amodal' role='dialog' aria-modal='true'>
  <p>ARIA Modal</p>
  <button id='amodal-ok' onclick=\"window.amodalOk=true;document.getElementById('amodal').style.display='none'\">ConfirmAria</button>
</div>
<script>window.vPlaying = false; window.vSeek = 0; window.vRange = 20;</script>
</body></html>"))

(with-temp-file (expand-file-name "a11y-extra.html" ecef-test-kc-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>KC A11y Extra</title>
<style>
body { margin: 16px; font: 16px sans-serif; }
.css-dd { position: relative; display: inline-block; padding: 6px 12px; background: #eef; border: 1px solid #333; margin-top: 12px; margin-bottom: 56px; }
.css-dd-menu { position: absolute; left: 0; top: 100%; display: none; padding: 6px; border: 1px solid #333; background: #fff; margin-top: 4px; z-index: 10; }
.css-dd:hover .css-dd-menu { display: block; }
table { border-collapse: collapse; margin-top: 12px; }
td { padding: 6px 10px; border: 1px solid #888; }
</style></head><body>
<div style='display:flex;gap:16px;align-items:center'>
  <span id='selwrap' style='display:inline-block;position:relative;width:140px;height:30px;cursor:pointer;border:1px solid #888'>
    <span style='pointer-events:none'>Sort</span>
    <select id='styledsel' onchange=\"window.styledVal=this.value\" style='position:absolute;inset:0;width:100%;height:100%;opacity:0.01'>
      <option value='alpha'>alpha</option>
      <option value='beta'>beta</option>
    </select>
  </span>
  <div id='ced' contenteditable='true' style='display:inline-block;min-width:140px;padding:4px;border:1px solid #000'>Texto inicial</div>
  <a id='ghost' href='#top' style='display:inline-block;width:100px;height:30px;opacity:0'>Back to Top</a>
</div>
<div id='cssdd' class='css-dd'><span>CSSHoverMenu</span>
  <div id='cssddmenu' class='css-dd-menu'>
    <button id='cssdditem' onclick=\"window.cssHoverPicked='yes'\">HoverItem</button>
  </div>
</div>
<div id='dp' role='dialog' aria-label='Date picker'>
  <table role='grid'><tbody><tr>
    <td id='day14' role='gridcell' tabindex='-1'>14</td>
    <td id='day15' role='gridcell' tabindex='0' aria-selected='true'>15</td>
    <td id='day16' role='gridcell' tabindex='-1'>16</td>
    <td id='day17' role='gridcell' tabindex='-1' aria-disabled='true'>17</td>
  </tr></tbody></table>
</div>
<div role='tablist'><span id='tab2' role='tab' tabindex='-1'>Tab2</span></div>
<div role='listbox'><span id='opt2' role='option' tabindex='-1'>Opt2</span></div>
<script>
document.getElementById('dp').addEventListener('click', function (e) {
  var td = e.target.closest('td[role=gridcell]');
  if (td && td.getAttribute('aria-disabled') !== 'true') window.pickedDay = td.textContent.trim();
});
document.getElementById('tab2').addEventListener('click', function () { window.pickedTab = 't2'; });
document.getElementById('opt2').addEventListener('click', function () { window.pickedOpt = 'o2'; });
</script></body></html>"))

(defconst ecef-test-kc-nhints-js
  "document.querySelectorAll('[ecefhint=hint]').length")

(iter-defun ecef-test-kc--label-for (id js-elem-expr)
  (ecef-test-js
   id
   (format "(function(){
     var el = %s;
     if (!el) return '';
     var r = el.getBoundingClientRect();
     var ox = 0, oy = 0;
     if (el.ownerDocument !== document) {
       var f = el.ownerDocument.defaultView && el.ownerDocument.defaultView.frameElement;
       if (f) { var fr = f.getBoundingClientRect(); ox = fr.left + f.clientLeft; oy = fr.top + f.clientTop; }
     }
     var tx = r.left + ox, ty = r.top + oy;
     var best = '', bd = 1e9;
     document.querySelectorAll('[ecefhint=hint]').forEach(function (l) {
       var lr = l.getBoundingClientRect();
       var d = Math.hypot(lr.left - tx, lr.top - ty);
       if (d < bd) { bd = d; best = l.textContent.trim().toLowerCase(); }
     });
     return best;
   })()" js-elem-expr)
   0))

(iter-defun ecef-test-kc--hint-elem (id trigger-keys js-elem-expr)
  (let ((p (apply #'ecef-test-start-proc "xdotool" "key" "--delay" "15" trigger-keys)))
    (ecef-test-await (not (process-live-p p)) 30))
  (ecef-test-await (let ((n (ecef-test-js id ecef-test-kc-nhints-js 1)))
                     (and (numberp n) (> n 0)))
                   5)
  (let ((lbl (iter-yield-from (ecef-test-kc--label-for id js-elem-expr))))
    (ecef-test-log "hint %S -> %S (label=%S)" trigger-keys js-elem-expr lbl)
    (when (and (stringp lbl) (> (length lbl) 0))
      (ecef-test-xdotool "type" "--delay" "15" "--" lbl))
    lbl))

(defmacro ecef-test-kc-hint (id js-elem-expr)
  `(iter-yield-from (ecef-test-kc--hint-elem ,id '("f") ,js-elem-expr)))

(defmacro ecef-test-kc-hover (id js-elem-expr)
  `(iter-yield-from (ecef-test-kc--hint-elem ,id '("g" "h") ,js-elem-expr)))

(iter-defun ecef-test-kc--leave-insert (buf)
  (if (and (fboundp 'ecef--toplevel-p) (ecef--toplevel-p))
      (with-current-buffer buf (exwm-input-grab-keyboard exwm--id))
    (ecef-test-xdotool "key" "--delay" "15" "Escape"))
  (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 4)
  (unless (and (fboundp 'ecef--toplevel-p) (ecef--toplevel-p))
    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))))

(iter-defun ecef-test-kc--nav (buf id url)
  (let ((t0 (float-time)))
    (with-current-buffer buf (ecef-open url))
    (ecef-test-await
     (ecef-test-find-event ecef--evt-load-state t0 id
                          (lambda (d) (equal (plist-get d :state) "succeeded")))
     10)))

(iter-defun ecef-test-kc--part1 (buf id)
  ;; Part 1: Basic HTML widgets
  (ecef-test-kc-hint id "document.getElementById('btn')")
  (ecef-test-report "kc-button"
                   (ecef-test-await (ecef-test-js id "window.log.includes('btn')" 0) 4))

  (ecef-test-kc-hint id "document.getElementById('txt')")
  (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
  (ecef-test-xdotool "type" "--delay" "15" "--" "hello")
  (ecef-test-report "kc-text-input"
                   (ecef-test-await (equal (ecef-test-js id "document.getElementById('txt').value" 0) "hello") 4)
                   (format "val=%S" (ecef-test-js id "document.getElementById('txt').value" 0)))
  (iter-yield-from (ecef-test-kc--leave-insert buf))

  (ecef-test-kc-hint id "document.getElementById('chk')")
  (ecef-test-report "kc-checkbox"
                   (and (ecef-test-await (ecef-test-js id "document.getElementById('chk').checked" 0) 4)
                        (not (buffer-local-value 'ecef--insert buf))))

  (ecef-test-kc-hint id "document.getElementById('rad2')")
  (ecef-test-report "kc-radio"
                   (ecef-test-await (ecef-test-js id "document.getElementById('rad2').checked" 0) 4))

  (ecef-test-kc-hint id "document.getElementById('sel')")
  (ecef-test-await (active-minibuffer-window) 4)
  (ecef-test-xdotool "type" "--delay" "15" "--" "Beta")
  (ecef-test-xdotool "key" "--delay" "15" "Return")
  (ecef-test-report "kc-select"
                   (ecef-test-await (equal (ecef-test-js id "window.selVal || ''" 0) "beta") 4)
                   (format "val=%S" (ecef-test-js id "window.selVal || ''" 0))))

(iter-defun ecef-test-kc--part2 (buf id dest-url)
  ;; Part 2: ARIA widgets, shadow DOM, iframe, hover-menu, link nav
  (ecef-test-kc-hint id "document.getElementById('abtn')")
  (ecef-test-report "kc-aria-button"
                   (ecef-test-await (ecef-test-js id "window.log.includes('abtn')" 0) 4))

  (ecef-test-kc-hint id "document.getElementById('cb')")
  (ecef-test-report "kc-aria-combobox-opens"
                   (and (ecef-test-await (equal (ecef-test-js id "document.getElementById('cb').getAttribute('aria-expanded')" 0) "true") 4)
                        (not (buffer-local-value 'ecef--insert buf))))
  (ecef-test-kc-hint id "document.getElementById('cbopt')")
  (ecef-test-report "kc-aria-combobox-option"
                   (ecef-test-await (equal (ecef-test-js id "window.cbVal || ''" 0) "opt2") 4))

  (ecef-test-kc-hint id "document.getElementById('mbtn')")
  (ecef-test-await (equal (ecef-test-js id "getComputedStyle(document.getElementById('amenu')).display" 0) "block") 4)
  (ecef-test-kc-hint id "document.getElementById('mitem')")
  (ecef-test-report "kc-aria-menu"
                   (ecef-test-await (equal (ecef-test-js id "window.menuVal || ''" 0) "m1") 4))

  (ecef-test-kc-hint id "document.getElementById('sum')")
  (ecef-test-report "kc-details-summary"
                   (ecef-test-await (ecef-test-js id "document.getElementById('det').open" 0) 4))

  (ecef-test-kc-hint id "document.getElementById('cp')")
  (ecef-test-report "kc-cursor-pointer"
                   (ecef-test-await (ecef-test-js id "window.log.includes('cp')" 0) 4))

  (ecef-test-kc-hint id "document.getElementById('shhost').shadowRoot.getElementById('shbtn')")
  (ecef-test-report "kc-shadow-dom"
                   (ecef-test-await (ecef-test-js id "window.log.includes('shbtn')" 0) 4))

  (ecef-test-kc-hint id "document.getElementById('fr').contentDocument.getElementById('frbtn')")
  (ecef-test-report "kc-iframe"
                   (ecef-test-await (ecef-test-js id "window.log.includes('frbtn')" 0) 4))

  (ecef-test-kc-hover id "document.getElementById('htrig')")
  (ecef-test-report "kc-hover-menu-opens"
                   (and (ecef-test-await (equal (ecef-test-js id "getComputedStyle(document.getElementById('hmenu')).display" 0) "block") 4)
                        (ecef-test-js id "['pointerover','mouseover','pointerenter','mouseenter','pointermove'].every(function(e){return window.hoverEvents.includes(e)})" 0)
                        (not (ecef-test-js id "window.hoverTriggerClicked" 0)))
                   (format "evs=%S clicked=%S"
                           (ecef-test-js id "window.hoverEvents" 0)
                           (ecef-test-js id "window.hoverTriggerClicked" 0)))
  (ecef-test-kc-hint id "document.getElementById('hitem')")
  (ecef-test-report "kc-hover-menu-item-click"
                   (ecef-test-await (equal (ecef-test-js id "window.hoverVal || ''" 0) "picked") 4))

  (ecef-test-kc-hint id "document.getElementById('lnk')")
  (ecef-test-report "kc-link-navigation"
                   (ecef-test-await (equal (buffer-local-value 'ecef--url buf) dest-url) 6)
                   (format "url=%S" (buffer-local-value 'ecef--url buf))))

(iter-defun ecef-test-kc--part3 (buf id panes-url)
  ;; Part 3: Dual scrollable panes (g s cycles active scroller)
  (iter-yield-from (ecef-test-kc--nav buf id panes-url))
  (ecef-test-await (ecef-test-js id "Boolean(document.getElementById('right-pane'))" 0) 5)
  (let ((ljs "document.getElementById('left-pane').scrollTop")
        (rjs "document.getElementById('right-pane').scrollTop"))
    (ecef-test-xdotool "key" "--delay" "15" "j")
    (ecef-test-report "kc-panes-initial-right"
                     (and (ecef-test-await (> (ecef-test-js id rjs 0) 40) 4)
                          (equal (ecef-test-js id ljs 0) 0))
                     (format "left=%S right=%S" (ecef-test-js id ljs 0) (ecef-test-js id rjs 0)))
    (ecef-test-xdotool "key" "--delay" "15" "g" "s")
    (ecef-test-sleep 0.05)
    (let ((r-before (ecef-test-js id rjs 0)))
      (ecef-test-xdotool "key" "--delay" "15" "j")
      (ecef-test-report "kc-panes-cycle-to-left"
                       (and (ecef-test-await (> (ecef-test-js id ljs 0) 40) 4)
                            (equal (ecef-test-js id rjs 0) r-before))
                       (format "left=%S right=%S (was %S)"
                               (ecef-test-js id ljs 0) (ecef-test-js id rjs 0) r-before)))
    (ecef-test-xdotool "key" "--delay" "15" "g" "s")
    (ecef-test-sleep 0.05)
    (let ((l-before (ecef-test-js id ljs 0))
          (r-before (ecef-test-js id rjs 0)))
      (ecef-test-xdotool "key" "--delay" "15" "d")
      (ecef-test-report "kc-panes-cycle-back-right"
                       (and (ecef-test-await (> (ecef-test-js id rjs 0) (+ r-before 100)) 4)
                            (equal (ecef-test-js id ljs 0) l-before))
                       (format "left=%S (was %S) right=%S (was %S)"
                               (ecef-test-js id ljs 0) l-before
                               (ecef-test-js id rjs 0) r-before)))))

(iter-defun ecef-test-kc--part4 (buf id media-url)
  ;; Part 4: Video controls & modal dialogs without background leak
  (iter-yield-from (ecef-test-kc--nav buf id media-url))
  (ecef-test-await (ecef-test-js id "Boolean(document.getElementById('vplay'))" 0) 5)
  (ecef-test-kc-hint id "document.getElementById('vplay')")
  (ecef-test-report "kc-video-play"
                   (ecef-test-await (ecef-test-js id "window.vPlaying" 0) 4))
  (ecef-test-kc-hint id "document.getElementById('vmute')")
  (ecef-test-report "kc-video-mute"
                   (ecef-test-await (ecef-test-js id "document.getElementById('vid').muted" 0) 4))
  (ecef-test-kc-hint id "document.getElementById('vff')")
  (ecef-test-report "kc-video-seek-btn"
                   (ecef-test-await (equal (ecef-test-js id "window.vSeek" 0) 10) 4))
  (ecef-test-kc-hint id "document.getElementById('vseek')")
  (ecef-test-await (equal (ecef-test-js id "document.activeElement.id" 0) "vseek") 4)
  (ecef-test-xdotool "key" "--delay" "15" "i")
  (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
  (ecef-test-xdotool "key" "--delay" "15" "Right" "Right")
  (ecef-test-report "kc-video-seek-slider"
                   (ecef-test-await (> (ecef-test-js id "+document.getElementById('vseek').value" 0) 20) 4)
                   (format "val=%S" (ecef-test-js id "document.getElementById('vseek').value" 0)))
  (iter-yield-from (ecef-test-kc--leave-insert buf))

  (ecef-test-kc-hint id "document.getElementById('open-dlg')")
  (ecef-test-await (ecef-test-js id "document.getElementById('mdlg').open" 0) 4)
  (ecef-test-xdotool "key" "--delay" "15" "f")
  (let ((n (ecef-test-await (let ((v (ecef-test-js id ecef-test-kc-nhints-js 1)))
                             (and (numberp v) (> v 0) v))
                           4)))
    (ecef-test-report "kc-dialog-modal-no-bg-leak" (equal n 1) (format "n=%S" n))
    (let ((lbl (iter-yield-from (ecef-test-kc--label-for id "document.getElementById('dlg-ok')"))))
      (when (and (stringp lbl) (> (length lbl) 0))
        (ecef-test-xdotool "type" "--delay" "15" "--" lbl))))
  (ecef-test-report "kc-dialog-modal-activate"
                   (and (ecef-test-await (ecef-test-js id "window.dlgOk" 0) 4)
                        (not (ecef-test-js id "document.getElementById('mdlg').open" 0))))

  (ecef-test-kc-hint id "document.getElementById('open-amodal')")
  (ecef-test-await (equal (ecef-test-js id "getComputedStyle(document.getElementById('amodal')).display" 0) "block") 4)
  (ecef-test-xdotool "key" "--delay" "15" "f")
  (let ((n (ecef-test-await (let ((v (ecef-test-js id ecef-test-kc-nhints-js 1)))
                             (and (numberp v) (> v 0) v))
                           4)))
    (ecef-test-report "kc-aria-modal-no-bg-leak" (equal n 1) (format "n=%S" n))
    (let ((lbl (iter-yield-from (ecef-test-kc--label-for id "document.getElementById('amodal-ok')"))))
      (when (and (stringp lbl) (> (length lbl) 0))
        (ecef-test-xdotool "type" "--delay" "15" "--" lbl))))
  (ecef-test-report "kc-aria-modal-activate"
                   (and (ecef-test-await (ecef-test-js id "window.amodalOk" 0) 4)
                        (equal (ecef-test-js id "getComputedStyle(document.getElementById('amodal')).display" 0) "none"))))

(iter-defun ecef-test-kc--part5 (buf id a11y-url)
  ;; Part 5: opacity:0, styled <select>, contenteditable caret, CSS :hover, ARIA datepicker
  (iter-yield-from (ecef-test-kc--nav buf id a11y-url))
  (ecef-test-await (ecef-test-js id "Boolean(document.getElementById('day14'))" 0) 5)
  (ecef-test-xdotool "key" "--delay" "15" "f")
  (let ((n (ecef-test-await (let ((v (ecef-test-js id ecef-test-kc-nhints-js 1)))
                             (and (numberp v) (> v 0) v))
                           4))
        (ghost-lbl (ecef-test-js id "(function(){
          var g=document.getElementById('ghost').getBoundingClientRect();
          var hit=false;
          document.querySelectorAll('[ecefhint=hint]').forEach(function(l){
            var r=l.getBoundingClientRect();
            if(Math.abs(r.left-g.left)<6 && Math.abs(r.top-g.top)<6) hit=true;
          });
          return hit;
        })()" 0)))
    (ecef-test-report "kc-opacity-zero-skipped"
                     (and (equal n 7) (not ghost-lbl))
                     (format "n=%S ghost-hint=%S" n ghost-lbl))
    (let ((slbl (iter-yield-from (ecef-test-kc--label-for id "document.getElementById('styledsel')"))))
      (when (and (stringp slbl) (> (length slbl) 0))
        (ecef-test-xdotool "type" "--delay" "15" "--" slbl)))
    (ecef-test-report "kc-styled-select-prompts"
                     (ecef-test-await (active-minibuffer-window) 4))
    (ecef-test-xdotool "type" "--delay" "15" "--" "beta")
    (ecef-test-xdotool "key" "--delay" "15" "Return")
    (ecef-test-report "kc-styled-select-chosen"
                     (ecef-test-await
                      (and (equal (ecef-test-js id "document.getElementById('styledsel').value" 0) "beta")
                           (equal (ecef-test-js id "window.styledVal || ''" 0) "beta"))
                      4)
                     (format "val=%S" (ecef-test-js id "document.getElementById('styledsel').value" 0))))

  (ecef-test-kc-hint id "document.getElementById('ced')")
  (ecef-test-report "kc-contenteditable-insert-mode"
                   (and (ecef-test-await (buffer-local-value 'ecef--insert buf) 4)
                        (ecef-test-await (equal (ecef-test-js id "document.activeElement.id" 0) "ced") 3))
                   (format "insert=%S active=%S" (buffer-local-value 'ecef--insert buf)
                           (ecef-test-js id "document.activeElement.id" 0)))
  (ecef-test-xdotool "type" "--delay" "15" "--" " end")
  (ecef-test-report "kc-contenteditable-caret-end"
                   (ecef-test-await
                    (equal (ecef-test-js id "document.getElementById('ced').textContent" 0)
                           "Texto inicial end")
                    4)
                   (format "text=%S" (ecef-test-js id "document.getElementById('ced').textContent" 0)))
  (iter-yield-from (ecef-test-kc--leave-insert buf))

  (ecef-test-report "kc-css-hover-initially-hidden"
                   (equal (ecef-test-js id "getComputedStyle(document.getElementById('cssddmenu')).display" 0) "none"))
  (ecef-test-kc-hover id "document.getElementById('cssdd')")
  (ecef-test-report "kc-css-hover-menu-opens"
                   (ecef-test-await
                    (and (equal (ecef-test-js id "getComputedStyle(document.getElementById('cssddmenu')).display" 0) "block")
                         (ecef-test-js id "document.getElementById('cssdd').matches(':hover')" 0))
                    4)
                   (format "disp=%S hover=%S"
                           (ecef-test-js id "getComputedStyle(document.getElementById('cssddmenu')).display" 0)
                           (ecef-test-js id "document.getElementById('cssdd').matches(':hover')" 0)))
  (ecef-test-kc-hint id "document.getElementById('cssdditem')")
  (ecef-test-report "kc-css-hover-item-clicked"
                   (ecef-test-await (equal (ecef-test-js id "window.cssHoverPicked || ''" 0) "yes") 4)
                   (format "picked=%S" (ecef-test-js id "window.cssHoverPicked || ''" 0)))

  (ecef-test-kc-hint id "document.getElementById('day14')")
  (ecef-test-report "kc-aria-gridcell-tabindex-neg1-click"
                   (ecef-test-await (equal (ecef-test-js id "window.pickedDay || ''" 0) "14") 4)
                   (format "pickedDay=%S" (ecef-test-js id "window.pickedDay || ''" 0)))
  (ecef-test-kc-hint id "document.getElementById('tab2')")
  (ecef-test-report "kc-aria-tab-tabindex-neg1-click"
                   (ecef-test-await (equal (ecef-test-js id "window.pickedTab || ''" 0) "t2") 4))
  (when (buffer-local-value 'ecef--insert buf)
    (iter-yield-from (ecef-test-kc--leave-insert buf)))
  (ecef-test-kc-hint id "document.getElementById('opt2')")
  (ecef-test-report "kc-aria-option-tabindex-neg1-click"
                   (ecef-test-await (equal (ecef-test-js id "window.pickedOpt || ''" 0) "o2") 4)))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-kc-dir))
         (base-url (format "http://127.0.0.1:%d" (cdr srv)))
         (widgets-url (concat base-url "/widgets.html"))
         (dest-url (concat base-url "/dest.html"))
         (panes-url (concat base-url "/panes.html"))
         (media-url (concat base-url "/media-dialog.html"))
         (a11y-url (concat base-url "/a11y-extra.html"))
         (buf (ecef-test-open widgets-url 25))
         (id (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
    (ecef-test-await (ecef-test-js id "Boolean(document.getElementById('htrig'))" 0) 6)
    (iter-yield-from (ecef-test-kc--part1 buf id))
    (iter-yield-from (ecef-test-kc--part2 buf id dest-url))
    (iter-yield-from (ecef-test-kc--part3 buf id panes-url))
    (iter-yield-from (ecef-test-kc--part4 buf id media-url))
    (iter-yield-from (ecef-test-kc--part5 buf id a11y-url))))

;;; keyboard-coverage.el ends here
