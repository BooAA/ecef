;;; ecef-caret.el --- Qutebrowser-style caret and visual mode for ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ecef contributors
;; Version: 0.2.0
;; Package-Requires: ((emacs "32.0.50") (ecef "1.0.0"))
;; Keywords: hypermedia, web

;; This file is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation; either version 3, or (at your
;; option) any later version.
;;
;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; For a full copy of the GNU General Public License
;; see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Qutebrowser-style keyboard-only caret and visual text selection for
;; `ecef'.  `ecef-caret-mode' (bound to v in `ecef-page-mode-map') uses a
;; transient keymap, working identically in reparent, EXWM top-level,
;; and EWM Wayland modes.

;;; Code:

(require 'ecef)

(defvar ecef-caret--state nil
  "Plist describing the active caret session, or nil.")

(defvar ecef-caret--session 0
  "Monotonically increasing caret session counter.")

(defconst ecef-caret--js
  "(function () {
  'use strict';
  if (window.__ecefCaret) return;
  var curWin = window, curDoc = document, active = false, mode = 'caret', el = null, anchorLine = null;
  var curTa = null, taAnchor = 0, taFocus = 0, taLineStart = 0, taLineEnd = 0;
  var SKIP = /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|TEXTAREA|OPTION)$/;
  function isReadonlyTa(node, win) {
    if (!node || node.tagName !== 'TEXTAREA') return false;
    if (!(node.readOnly || node.getAttribute('aria-readonly') === 'true')) return false;
    if (!node.value || !node.value.length) return false;
    var cs = win.getComputedStyle(node), r = node.getBoundingClientRect();
    return cs.display !== 'none' && cs.visibility !== 'hidden' && cs.opacity !== '0' &&
      r.width > 0 && r.height > 0 && r.bottom > 0 && r.top < win.innerHeight && r.right > 0 && r.left < win.innerWidth;
  }
  function findReadonlyTa(win, doc) {
    if (isReadonlyTa(doc.activeElement, win)) return doc.activeElement;
    var tas = doc.querySelectorAll('textarea'), cx = win.innerWidth / 2, cy = win.innerHeight / 2;
    var best = null, bestD = Infinity;
    for (var i = 0; i < tas.length; i++) {
      if (!isReadonlyTa(tas[i], win)) continue;
      var r = tas[i].getBoundingClientRect();
      var dx = Math.max(r.left - cx, 0, cx - r.right), dy = Math.max(r.top - cy, 0, cy - r.bottom);
      if (dx * dx + dy * dy < bestD) { bestD = dx * dx + dy * dy; best = tas[i]; }
    }
    return best;
  }
  function taLineBounds(val, idx) {
    var s = idx > 0 ? val.lastIndexOf('\\n', idx - 1) : -1;
    s = s < 0 ? 0 : s + 1;
    var e = val.indexOf('\\n', idx);
    if (e < 0) e = val.length;
    return [s, e];
  }
  function taStep(val, idx, dir, gran) {
    var fwd = dir === 'forward', len = val.length;
    if (gran === 'character') return Math.max(0, Math.min(len, idx + (fwd ? 1 : -1)));
    if (gran === 'lineboundary') { var lb = taLineBounds(val, idx); return fwd ? lb[1] : lb[0]; }
    if (gran === 'word') {
      var i = idx;
      if (fwd) {
        while (i < len && /\\s/.test(val[i])) i++;
        if (i < len && /\\w/.test(val[i])) { while (i < len && /\\w/.test(val[i])) i++; }
        else if (i < len) { while (i < len && !/\\s/.test(val[i]) && !/\\w/.test(val[i])) i++; }
      } else {
        while (i > 0 && /\\s/.test(val[i - 1])) i--;
        if (i > 0 && /\\w/.test(val[i - 1])) { while (i > 0 && /\\w/.test(val[i - 1])) i--; }
        else if (i > 0) { while (i > 0 && !/\\s/.test(val[i - 1]) && !/\\w/.test(val[i - 1])) i--; }
      }
      return i;
    }
    if (gran === 'line') {
      var cur = taLineBounds(val, idx), col = idx - cur[0];
      if (fwd) {
        if (cur[1] >= len) return len;
        var nxt = taLineBounds(val, cur[1] + 1);
        return Math.min(nxt[0] + col, nxt[1]);
      }
      if (cur[0] <= 0) return 0;
      var prv = taLineBounds(val, cur[0] - 1);
      return Math.min(prv[0] + col, prv[1]);
    }
    return idx;
  }
  function taSync() {
    if (!curTa) return;
    var s = Math.min(taAnchor, taFocus), e = Math.max(taAnchor, taFocus);
    try {
      curTa.focus({preventScroll: true});
      curTa.setSelectionRange(s, e, taFocus >= taAnchor ? 'forward' : 'backward');
    } catch (err) {}
  }
  function taRect() {
    if (!curTa) return null;
    var r = curTa.getBoundingClientRect(), cs = curWin.getComputedStyle(curTa);
    var fs = parseFloat(cs.fontSize) || 14;
    var lh = parseFloat(cs.lineHeight) || Math.round(fs * 1.4);
    var pl = parseFloat(cs.paddingLeft) || 0, pt = parseFloat(cs.paddingTop) || 0;
    var pre = curTa.value.slice(0, taFocus), nl = pre.lastIndexOf('\\n');
    var row = (pre.match(/\\n/g) || []).length;
    var col = nl < 0 ? pre.length : pre.length - nl - 1;
    var left = r.left + curTa.clientLeft + pl + col * (fs * 0.6) - curTa.scrollLeft;
    var top = r.top + curTa.clientTop + pt + row * lh - curTa.scrollTop;
    left = Math.max(r.left, Math.min(r.right - 2, left));
    top = Math.max(r.top, Math.min(r.bottom - lh, top));
    return {left: left, top: top, bottom: top + lh, height: lh};
  }
  function firstVisible(win, doc) {
    var root = doc.body || doc.documentElement; if (!root) return null;
    var w = doc.createTreeWalker(root, 4), cx = win.innerWidth / 2, cy = win.innerHeight / 2;
    var n, first = null, best = null, bestD = Infinity, rg = doc.createRange();
    while ((n = w.nextNode())) {
      var off = n.data.search(/\\S/), p = n.parentElement, cs = p && win.getComputedStyle(p);
      if (off < 0 || !p || SKIP.test(p.tagName) || cs.visibility === 'hidden' || cs.display === 'none' || cs.opacity === '0' || !p.getClientRects().length) continue;
      if (!first) first = [n, off];
      try { rg.setStart(n, off); rg.setEnd(n, Math.min(off + 1, n.data.length)); } catch (e) { continue; }
      var r = rg.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0 || r.bottom <= 0 || r.top >= win.innerHeight || r.right <= 0 || r.left >= win.innerWidth) continue;
      var dx = Math.max(r.left - cx, 0, cx - r.right), dy = Math.max(r.top - cy, 0, cy - r.bottom);
      if (dx * dx + dy * dy < bestD) { bestD = dx * dx + dy * dy; best = [n, off]; }
    }
    return best || first;
  }
  function findFrame(win, doc, needSel) {
    var fs = doc.querySelectorAll('iframe,frame');
    for (var i = 0; i < fs.length; i++) {
      var f = fs[i], cs = win.getComputedStyle(f), r = f.getBoundingClientRect();
      if (cs.display === 'none' || cs.visibility === 'hidden' || r.width <= 0 || r.height <= 0) continue;
      var src = f.getAttribute('src');
      if (src && !/^about:(blank|srcdoc)$/i.test(src)) {
        try {
          var u = new URL(src, location.href);
          if (u.protocol !== location.protocol || (location.origin !== 'null' && u.origin !== location.origin)) continue;
        } catch (e) { continue; }
      }
      var fw = null, fd = null;
      try { fw = f.contentWindow; fd = f.contentDocument; } catch (e) { continue; }
      if (!fw || !fd) continue;
      if (needSel) {
        var s = fw.getSelection();
        if (s && s.rangeCount > 0 && !s.isCollapsed) return {win: fw, doc: fd};
      } else {
        var pos = firstVisible(fw, fd);
        if (pos) return {win: fw, doc: fd, pos: pos};
      }
      var sub = findFrame(fw, fd, needSel);
      if (sub) return sub;
    }
    return null;
  }
  function frameOffset(w) {
    var ox = 0, oy = 0;
    while (w && w !== window) {
      var fe = w.frameElement; if (!fe) break;
      var r = fe.getBoundingClientRect(), cs = w.parent.getComputedStyle(fe);
      ox += r.left + fe.clientLeft + (parseFloat(cs.paddingLeft) || 0);
      oy += r.top + fe.clientTop + (parseFloat(cs.paddingTop) || 0);
      w = w.parent;
    }
    return [ox, oy];
  }
  function focusRect(sel, win, doc) {
    if (!sel || !sel.rangeCount || !sel.focusNode) return null;
    var fn = sel.focusNode, fo = sel.focusOffset, rg = doc.createRange();
    try { rg.setStart(fn, fo); rg.collapse(true);
      for (var rs = rg.getClientRects(), i = 0; i < rs.length; i++) if (rs[i].height > 0) return rs[i]; } catch (e) {}
    if (fn.nodeType === 3 && fn.data.length > 0) {
      try { var fwd = fo < fn.data.length; rg.setStart(fn, fwd ? fo : fo - 1); rg.setEnd(fn, fwd ? fo + 1 : fo);
        var r = rg.getBoundingClientRect();
        if (r.height > 0) return {left: fwd ? r.left : r.right, top: r.top, bottom: r.bottom, height: r.height}; } catch (e) {}
    }
    var pe = fn.nodeType === 1 ? fn : fn.parentElement, pr = pe && pe.getBoundingClientRect();
    return pr && pr.height > 0 ? {left: pr.left, top: pr.top, bottom: pr.bottom, height: Math.min(pr.height, 24)} : null;
  }
  function updateCaret() {
    if (!active) return;
    var r = curTa ? taRect() : focusRect(curWin.getSelection(), curWin, curDoc); if (!r) { if (el) el.style.display = 'none'; return; }
    var off = frameOffset(curWin);
    if (!el || !el.isConnected) {
      el = document.createElement('div'); el.setAttribute('data-ecef-caret', '1');
      el.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483647;width:2px;box-shadow:0 0 2px rgba(0,0,0,0.65);border-radius:1px;';
      (document.documentElement || document.body).appendChild(el);
    }
    Object.assign(el.style, {display: 'block', left: Math.max(0, Math.round(r.left + off[0])) + 'px', top: Math.round(r.top + off[1]) + 'px',
      height: Math.max(14, Math.round(r.height)) + 'px', background: mode === 'caret' ? '#e53935' : '#1e88e5'});
  }
  function scrollIntoView() {
    if (curTa) return;
    var sel = curWin.getSelection(), r = focusRect(sel, curWin, curDoc); if (!r) return;
    var pad = Math.min(60, Math.round(curWin.innerHeight * 0.15));
    var dy = r.top < pad ? r.top - pad : r.bottom > curWin.innerHeight - pad ? r.bottom - (curWin.innerHeight - pad) : 0;
    var dx = r.left < 16 ? r.left - 16 : r.left > curWin.innerWidth - 16 ? r.left - (curWin.innerWidth - 16) : 0;
    if (!dx && !dy) return;
    for (var pe = sel.focusNode && (sel.focusNode.nodeType === 1 ? sel.focusNode : sel.focusNode.parentElement);
         pe && pe !== curDoc.body && pe !== curDoc.documentElement; pe = pe.parentElement) {
      var cs = curWin.getComputedStyle(pe);
      if (dy && /(auto|scroll|overlay)/.test(cs.overflowY) && pe.scrollHeight > pe.clientHeight) { pe.scrollTop += dy; dy = 0; }
      if (dx && /(auto|scroll|overlay)/.test(cs.overflowX) && pe.scrollWidth > pe.clientWidth) { pe.scrollLeft += dx; dx = 0; }
    }
    if (dx || dy) curWin.scrollBy(dx, dy);
  }
  function captureLine(sel, n, o) {
    sel.collapse(n, o); sel.modify('move', 'backward', 'lineboundary');
    var sn = sel.anchorNode, so = sel.anchorOffset; sel.modify('extend', 'forward', 'lineboundary');
    return {sn: sn, so: so, en: sel.focusNode, eo: sel.focusOffset};
  }
  function cmpPoint(n1, o1, n2, o2) {
    var r1 = curDoc.createRange(), r2 = curDoc.createRange();
    r1.setStart(n1, o1); r1.collapse(true); r2.setStart(n2, o2); r2.collapse(true);
    return r1.compareBoundaryPoints((curWin.Range || Range).START_TO_START, r2);
  }
  function detachListeners() {
    removeEventListener('scroll', updateCaret, true); removeEventListener('resize', updateCaret, true);
    if (curWin && curWin !== window) {
      try { curWin.removeEventListener('scroll', updateCaret, true); curWin.removeEventListener('resize', updateCaret, true); } catch (e) {}
    }
  }
  function start() {
    detachListeners();
    curWin = window; curDoc = document; anchorLine = null; curTa = null;
    if (isReadonlyTa(curDoc.activeElement, curWin)) {
      curTa = curDoc.activeElement;
      taAnchor = curTa.selectionStart || 0;
      taFocus = curTa.selectionEnd || 0;
      mode = taAnchor !== taFocus ? 'visual' : 'caret';
      taSync();
    } else {
      var sel = curWin.getSelection();
      if (sel.rangeCount > 0 && !sel.isCollapsed) { mode = 'visual'; } else {
        var fSel = findFrame(window, document, true);
        if (fSel) { curWin = fSel.win; curDoc = fSel.doc; mode = 'visual'; } else {
          mode = 'caret';
          var r = sel.rangeCount > 0 && sel.focusNode ? focusRect(sel, curWin, curDoc) : null;
          if (!(r && r.bottom > 0 && r.top < curWin.innerHeight && r.left >= 0 && r.left < curWin.innerWidth)) {
            var pos = firstVisible(curWin, curDoc);
            if (!pos) {
              var fPos = findFrame(window, document, false);
              if (fPos) {
                curWin = fPos.win; curDoc = fPos.doc; sel = curWin.getSelection(); pos = fPos.pos;
              } else {
                var roTa = findReadonlyTa(curWin, curDoc);
                if (!roTa) return {ok: false};
                curTa = roTa; taAnchor = 0; taFocus = 0; taSync();
              }
            }
            if (!curTa && pos) sel.collapse(pos[0], pos[1]);
          }
        }
      }
    }
    active = true;
    addEventListener('scroll', updateCaret, true); addEventListener('resize', updateCaret, true);
    if (curWin !== window) {
      try { curWin.addEventListener('scroll', updateCaret, true); curWin.addEventListener('resize', updateCaret, true); } catch (e) {}
    }
    scrollIntoView(); updateCaret(); return {ok: true, mode: mode};
  }
  function move(dir, gran) {
    if (!active) return false;
    if (curTa) {
      taFocus = taStep(curTa.value, taFocus, dir, gran);
      if (mode === 'caret') { taAnchor = taFocus; }
      else if (mode === 'line') {
        var lb = taLineBounds(curTa.value, taFocus);
        if (taFocus >= taLineStart) { taAnchor = taLineStart; taFocus = lb[1]; }
        else { taAnchor = taLineEnd; taFocus = lb[0]; }
      }
      taSync(); updateCaret(); return true;
    }
    var sel = curWin.getSelection(); if (!sel || !sel.rangeCount) return false;
    if (mode === 'line' && anchorLine) {
      sel.modify('extend', dir, gran);
      var fn = sel.focusNode, fo = sel.focusOffset, fwd = cmpPoint(fn, fo, anchorLine.sn, anchorLine.so) >= 0;
      sel.setBaseAndExtent(fwd ? anchorLine.sn : anchorLine.en, fwd ? anchorLine.so : anchorLine.eo, fn, fo);
      sel.modify('extend', fwd ? 'forward' : 'backward', 'lineboundary');
    } else { sel.modify(mode === 'caret' ? 'move' : 'extend', dir, gran); }
    scrollIntoView(); updateCaret(); return true;
  }
  function toggle(target) {
    if (!active) return mode;
    if (curTa) {
      if (target === 'line' && mode !== 'line') {
        mode = 'line';
        var lb = taLineBounds(curTa.value, taFocus);
        taLineStart = lb[0]; taLineEnd = lb[1]; taAnchor = lb[0]; taFocus = lb[1];
      } else if (target === 'visual' && mode === 'caret') {
        mode = 'visual'; taAnchor = taFocus;
      } else {
        mode = 'caret'; taAnchor = taFocus;
      }
      taSync(); updateCaret(); return mode;
    }
    var sel = curWin.getSelection();
    if (target === 'line' && mode !== 'line') {
      mode = 'line'; if (sel && sel.rangeCount && sel.focusNode) anchorLine = captureLine(sel, sel.focusNode, sel.focusOffset);
    } else if (target === 'visual' && mode === 'caret') { anchorLine = null; mode = 'visual'; }
    else { anchorLine = null; mode = 'caret'; if (sel && sel.rangeCount && sel.focusNode) sel.collapse(sel.focusNode, sel.focusOffset); }
    scrollIntoView(); updateCaret(); return mode;
  }
  function swap() {
    if (!active) return false;
    if (curTa) {
      if (taAnchor === taFocus) return false;
      var tmp = taAnchor; taAnchor = taFocus; taFocus = tmp;
      if (mode === 'line') { var lb = taLineBounds(curTa.value, taAnchor); taLineStart = lb[0]; taLineEnd = lb[1]; }
      taSync(); updateCaret(); return true;
    }
    var sel = curWin.getSelection(); if (!sel || !sel.rangeCount || sel.isCollapsed) return false;
    sel.setBaseAndExtent(sel.focusNode, sel.focusOffset, sel.anchorNode, sel.anchorOffset);
    if (mode === 'line') {
      var curAn = sel.anchorNode, curAo = sel.anchorOffset, curFn = sel.focusNode, curFo = sel.focusOffset;
      anchorLine = captureLine(sel, curAn, curAo); sel.setBaseAndExtent(curAn, curAo, curFn, curFo);
    }
    scrollIntoView(); updateCaret(); return true;
  }
  function stop(clearSel) {
    active = false; mode = 'caret'; anchorLine = null;
    detachListeners();
    if (el) { el.remove(); el = null; }
    if (curTa) {
      if (clearSel) { try { curTa.setSelectionRange(taFocus, taFocus); } catch (e) {} }
      curTa = null;
    } else if (clearSel) {
      try { var sel = curWin.getSelection(); if (sel) sel.removeAllRanges(); } catch (e) {}
    }
    curWin = window; curDoc = document;
    return true;
  }
  function yank() {
    if (curTa) {
      var s = Math.min(taAnchor, taFocus), e = Math.max(taAnchor, taFocus);
      var txt = curTa.value.slice(s, e);
      stop(true);
      return txt;
    }
    var sel = curWin.getSelection(), t = sel ? sel.toString() : ''; if (!t && sel && sel.rangeCount > 0) { try { t = sel.getRangeAt(0).toString(); } catch (e) {} } stop(true); return t;
  }
  window.__ecefCaret = Object.freeze({start: start, move: move, toggle: toggle, swap: swap, stop: stop, yank: yank});
})();
"
  "JavaScript implementing caret and visual selection mode (`window.__ecefCaret').")

(defun ecef-caret--set-mode (buf mode)
  "Update caret lighter and echo prompt in BUF for MODE (or clear if nil)."
  (when (and ecef-caret--state mode)
    (plist-put ecef-caret--state :mode mode))
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq ecef--caret-lighter
            (pcase mode
              ('caret " [caret]")
              ('visual " [visual]")
              ('line " [visual-line]")
              (_ nil)))
      (force-mode-line-update)))
  (let ((message-log-max nil))
    (if mode
        (message "%s (h/j/k/l w/b/e 0/$ v/V o y C-g)"
                 (pcase mode
                   ('visual "VISUAL")
                   ('line "VISUAL LINE")
                   (_ "CARET")))
      (message nil))))

(defun ecef-caret--finish ()
  "Clear caret state, mode-line lighter, and transient keymap."
  (let ((st ecef-caret--state))
    (setq ecef-caret--state nil)
    (when st
      (ecef-caret--set-mode (plist-get st :buffer) nil)
      (when (functionp (plist-get st :exit))
        (funcall (plist-get st :exit)))
      (ecef--ewm-sync-intercept-keys))
    st))

(defun ecef-caret--on-exit ()
  "Exit hook for the caret transient keymap: remove overlay if still active."
  (let ((st (ecef-caret--finish)))
    (when (and st (buffer-live-p (plist-get st :buffer)))
      (ecef--eval-js (plist-get st :id)
                    "typeof __ecefCaret !== 'undefined' && __ecefCaret.stop(true);"))))

(defun ecef-caret-cancel-for-buffer (buffer)
  "Cancel any active caret session belonging to BUFFER."
  (when (and ecef-caret--state
             (eq (plist-get ecef-caret--state :buffer) buffer))
    (ecef-caret--finish)))

(defun ecef-caret--keep-p ()
  "Return non-nil while the command about to run stays in caret mode."
  (and ecef-caret--state
       (eq (plist-get ecef-caret--state :buffer) (current-buffer))
       (symbolp this-command)
       (not (eq this-command 'ecef-caret-exit))
       (string-prefix-p "ecef-caret-" (symbol-name this-command))))

(defun ecef-caret--queue (op)
  "Queue OP while `__ecefCaret.start()' is still in flight."
  (plist-put ecef-caret--state :pending
             (cons op (plist-get ecef-caret--state :pending))))

(defun ecef-caret--js-call (expr &optional next-mode)
  "Run JS EXPR in the active caret view; optionally switch to NEXT-MODE."
  (when ecef-caret--state
    (if (plist-get ecef-caret--state :starting)
        (ecef-caret--queue (cons 'js expr))
      (ecef--eval-js (plist-get ecef-caret--state :id) expr)
      (ecef-caret--set-mode (plist-get ecef-caret--state :buffer)
                           (or next-mode (plist-get ecef-caret--state :mode))))))

(defun ecef-caret--toggle (target)
  "Toggle caret selection mode TARGET (`visual' or `line')."
  (when ecef-caret--state
    (if (plist-get ecef-caret--state :starting)
        (ecef-caret--queue (cons 'toggle target))
      (let ((cur (plist-get ecef-caret--state :mode)))
        (ecef-caret--js-call
         (format "__ecefCaret.toggle('%s');" target)
         (cond
          ((and (eq target 'line) (not (eq cur 'line))) 'line)
          ((and (eq target 'visual) (eq cur 'caret)) 'visual)
          (t 'caret)))))))

(defun ecef-caret--yank-callback (val _err)
  "Store selected text VAL into `kill-ring'."
  (let ((text (cond
               ((stringp val) val)
               ((and (consp val) (stringp (car val))) (car val))
               (t "")))
        (message-log-max nil)
        (print-escape-newlines t))
    (if (not (string-empty-p text))
        (progn
          (kill-new text)
          (message "Yanked %S" text))
      (message "Nothing selected"))))

(defun ecef-caret-yank ()
  "Yank the selected text into `kill-ring' and exit caret mode."
  (interactive)
  (if (and ecef-caret--state (plist-get ecef-caret--state :starting))
      (ecef-caret--queue '(yank))
    (let ((st (ecef-caret--finish)))
      (when (and st (buffer-live-p (plist-get st :buffer)))
        (ecef--eval-js (plist-get st :id)
                      "__ecefCaret.yank();"
                      #'ecef-caret--yank-callback)))))

(defvar ecef-caret-mode-map (make-sparse-keymap)
  "Transient keymap active during `ecef-caret-mode'.")

(defmacro ecef-caret--defkey (name keys doc &rest body)
  "Define interactive command NAME with DOC and BODY, binding KEYS."
  `(progn
     (defun ,name () ,doc (interactive) ,@body)
     (dolist (k ',keys)
       (define-key ecef-caret-mode-map (if (stringp k) (kbd k) k) #',name))))

(ecef-caret--defkey ecef-caret-left ("h" "C-b" "<left>")
  "Move caret left."
  (ecef-caret--js-call "__ecefCaret.move('backward','character');"))
(ecef-caret--defkey ecef-caret-right ("l" "C-f" "<right>")
  "Move caret right."
  (ecef-caret--js-call "__ecefCaret.move('forward','character');"))
(ecef-caret--defkey ecef-caret-down ("j" "C-n" "<down>")
  "Move caret down."
  (ecef-caret--js-call "__ecefCaret.move('forward','line');"))
(ecef-caret--defkey ecef-caret-up ("k" "C-p" "<up>")
  "Move caret up."
  (ecef-caret--js-call "__ecefCaret.move('backward','line');"))
(ecef-caret--defkey ecef-caret-word-forward ("w" "e" "M-f" "C-<right>")
  "Move caret forward a word."
  (ecef-caret--js-call "__ecefCaret.move('forward','word');"))
(ecef-caret--defkey ecef-caret-word-backward ("b" "M-b" "C-<left>")
  "Move caret backward a word."
  (ecef-caret--js-call "__ecefCaret.move('backward','word');"))
(ecef-caret--defkey ecef-caret-line-start ("0" "C-a" "<home>")
  "Move caret to line start."
  (ecef-caret--js-call "__ecefCaret.move('backward','lineboundary');"))
(ecef-caret--defkey ecef-caret-line-end ("$" "C-e" "<end>")
  "Move caret to line end."
  (ecef-caret--js-call "__ecefCaret.move('forward','lineboundary');"))
(ecef-caret--defkey ecef-caret-toggle-visual ("v" "SPC")
  "Toggle visual selection."
  (ecef-caret--toggle 'visual))
(ecef-caret--defkey ecef-caret-toggle-line ("V")
  "Toggle line selection."
  (ecef-caret--toggle 'line))
(ecef-caret--defkey ecef-caret-swap ("o")
  "Swap selection anchor and focus."
  (ecef-caret--js-call "__ecefCaret.swap();"))
(ecef-caret--defkey ecef-caret-exit ("C-g" "<escape>" "q")
  "Exit caret mode cleanly."
  (ecef-caret--on-exit))

(dolist (k '("y" "M-w" [remap kill-ring-save]))
  (define-key ecef-caret-mode-map (if (stringp k) (kbd k) k) #'ecef-caret-yank))

(defun ecef-caret--start-callback (val _err)
  "Handle `JS_RESULT' VAL when starting caret mode."
  (let* ((v (if (stringp val)
                (ignore-errors
                  (json-parse-string val :object-type 'plist
                                     :null-object nil :false-object nil))
              val))
         (st ecef-caret--state))
    (when (and st (consp v)
               (eq (plist-get st :buffer) (current-buffer))
               (eql (plist-get v :s) (plist-get st :session)))
      (let ((pending (nreverse (plist-get st :pending))))
        (plist-put st :starting nil)
        (plist-put st :pending nil)
        (if (plist-get v :ok)
            (progn
              (ecef-caret--set-mode (current-buffer)
                                   (intern (or (plist-get v :mode) "caret")))
              (dolist (op pending)
                (when ecef-caret--state
                  (pcase op
                    (`(toggle . ,target) (ecef-caret--toggle target))
                    (`(js . ,expr) (ecef-caret--js-call expr))
                    ('(yank) (ecef-caret-yank))))))
          (ecef-caret--finish)
          (let ((message-log-max nil))
            (message "No selectable text on this page")))))))

;;;###autoload
(defun ecef-caret-mode (&optional view-id)
  "Enter qutebrowser-style caret and visual mode in VIEW-ID.
Starts in visual mode if the page already has a selection; otherwise
places a collapsed caret near the viewport center."
  (interactive)
  (let ((id (or view-id ecef--id)))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when ecef-caret--state
      (ecef-caret--on-exit))
    (when (and (eq id ecef--id) ecef--insert)
      (ecef--set-buffer-focus (current-buffer) nil))
    (let* ((session (setq ecef-caret--session (1+ ecef-caret--session)))
           (code (concat "if (typeof __ecefCaret === 'undefined') {\n"
                         ecef-caret--js "\n}\n"
                         (format "(function(){var r=__ecefCaret.start();r.s=%d;return r;})();"
                                 session))))
      (setq ecef-caret--state
            (list :buffer (current-buffer)
                  :id id
                  :mode 'caret
                  :session session
                  :starting t
                  :pending nil
                  :map ecef-caret-mode-map
                  :exit (set-transient-map ecef-caret-mode-map
                                           #'ecef-caret--keep-p
                                           #'ecef-caret--on-exit)))
      (ecef--ewm-sync-intercept-keys)
      (ecef-caret--set-mode (current-buffer) 'caret)
      (ecef--eval-js id code #'ecef-caret--start-callback))))

(provide 'ecef-caret)
;;; ecef-caret.el ends here
