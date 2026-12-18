/* hints.js --- Vimium-style link hints for ecef-hints.el
 *
 * Copyright (C) 2020 Akira Kyle
 * Copyright (C) 2026 ecef contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

var __ecefHints = Object.freeze((function () {
  'use strict';
  // Link hints (Vimium style) for ecef-hints.el.
  //
  // Each hint is {elem, label, text}: the target element, its label (a
  // fixed-position element in the top document, so that elements which
  // cannot have visible children, and elements of same-origin frames,
  // get one too) and the label text.  Candidates are looked for in the
  // document, open shadow roots and same-origin frames; only elements
  // that are visible in the viewport (and not covered by something
  // else) get a hint.
  var hints = [], hintBox = null, cleaned = false, sizeCache = null;
  var mode = 'click', session = null;
  var chosen = null;   // <select> waiting for ecef-hints's choice
  var hovered = null;  // last element hovered by hover-hint mode
  var host = null;     // top-layer container when a modal <dialog> is open

  var CLICKABLE = [
    'a[href]', 'area[href]', 'button', 'input:not([type=hidden])', 'select',
    'textarea', 'summary', 'label', 'video[controls]', 'audio[controls]',
    '[onclick]', '[onmousedown]', '[contenteditable]:not([contenteditable=false])',
    '[role=button]', '[role=link]', '[role=checkbox]', '[role=radio]', '[role=tab]',
    '[role=menuitem]', '[role=menuitemcheckbox]', '[role=menuitemradio]',
    '[role=option]', '[role=switch]', '[role=treeitem]', '[role=combobox]',
    '[role=gridcell][tabindex]', '[role=gridcell][aria-selected]',
    '[role=textbox]', '[role=searchbox]', '[role=slider]', '[role=spinbutton]'
  ].join(',');
  var HOVERABLE = '[onmouseover],[onmouseenter],[onpointerover],[onpointerenter],[aria-haspopup]';
  var WEAK = "[tabindex]:not([tabindex='-1']), [jsaction]";
  var BASE_SEL = CLICKABLE + ',' + WEAK + ',iframe,frame,[style*=cursor i]';
  var HOVER_SEL = BASE_SEL + ',' + HOVERABLE;
  var LINKS = 'a[href], area[href]';
  var NATIVE = /^(SELECT|INPUT|TEXTAREA|BUTTON|A)$/;
  var ARIA_FOCUS_INPUT = /^(textbox|searchbox|slider|spinbutton)$/;
  var ARIA_CLICK_INPUT = /^(combobox|listbox|menu|tab)$/;
  var PRUNE = /^(HEAD|SCRIPT|STYLE|META|LINK|TITLE|NOSCRIPT|TEMPLATE)$/, SKIP = /^(HTML|BODY|BR|OPTION)$/;
  var BOX_CSS = 'position:fixed!important;top:0!important;left:0!important;width:0!important;' +
    'height:0!important;z-index:2147483647!important;pointer-events:none!important;contain:layout style!important';
  var HINT_CSS = 'position:fixed!important;z-index:2147483647!important;display:block!important;' +
    'margin:0!important;width:auto!important;height:auto!important;transform:none!important;' +
    'pointer-events:none!important;white-space:nowrap!important;' +
    'background:#fff785 linear-gradient(to bottom,#fff785 0%,#ffc542 100%)!important;' +
    'color:#302505!important;border:1px solid #c38a22!important;border-radius:3px!important;' +
    'box-shadow:0 3px 7px 0 rgba(0,0,0,0.3)!important;' +
    'font:bold 12px/1.3 "DejaVu Sans Mono",monospace!important;letter-spacing:0!important;' +
    'text-transform:uppercase!important;padding:0 3px!important;opacity:1!important;visibility:visible!important;';

  function up(e) {
    return e.parentElement || (e.parentNode && e.parentNode.host) || null;
  }

  function style(e) {
    return (e.ownerDocument.defaultView || window).getComputedStyle(e);
  }

  // Split a selector list on top-level commas (outside quotes, (), []).
  function splitSel(sel) {
    var parts = [], d = 0, q = '', st = 0;
    for (var i = 0; i <= sel.length; i++) {
      var ch = sel.charAt(i);
      if (q) { if (ch === '\\') i++; else if (ch === q) q = ''; }
      else if (ch === '"' || ch === "'") q = ch;
      else if (ch === '(' || ch === '[') d++;
      else if (ch === ')' || ch === ']') d--;
      else if ((ch === ',' && d === 0) || i === sel.length) {
        var p = sel.slice(st, i).trim();
        if (p) parts.push(p);
        st = i + 1;
      }
    }
    return parts;
  }

  // Keep comma-separated selector parts without a '::' pseudo-element.
  function keepNonPseudo(sel) {
    if (sel.indexOf('::') === -1) return sel;
    return splitSel(sel).filter(function (p) { return p.indexOf('::') === -1; }).join(',');
  }

  // Extract the hover target selector from a CSS :hover dropdown/reveal rule
  // (e.g. '.dropdown:hover > .menu' -> '.dropdown'), or null.
  function hoverTargetOf(part) {
    var m = /:hover(?![a-zA-Z0-9_-])/i.exec(part);
    if (!m) return null;
    var d = 0, q = '', comb = -1;
    for (var i = m.index + 6; i < part.length; i++) {
      var ch = part.charAt(i);
      if (q) { if (ch === '\\') i++; else if (ch === q) q = ''; }
      else if (ch === '"' || ch === "'") q = ch;
      else if (ch === '(' || ch === '[') d++;
      else if (ch === ')' || ch === ']') d--;
      else if (d === 0 && /[\s>+~]/.test(ch)) { comb = i; break; }
    }
    if (comb < 0 || !/[\S]/.test(part.slice(comb).replace(/[>+~]/g, ''))) return null;
    var head = part.slice(0, comb).replace(/:hover(?![a-zA-Z0-9_-])/ig, '').trim();
    if (!head || head.indexOf('::') !== -1 || /^(\*|html|body)$/i.test(head)) return null;
    return head;
  }

  // Collect selectors for CSS :hover dropdown/menu triggers in ROOT's stylesheets.
  function hoverSel(root) {
    var sels = [], uniq = new Set(), seen = new Set();
    function scanSheet(sh) {
      if (!sh || sh.disabled || seen.has(sh)) return;
      seen.add(sh);
      if (sh.cssRules) scan(sh.cssRules);
    }
    function scan(rules) {
      for (var i = 0, r; (r = rules[i]); i++) {
        if (r.selectorText && /:hover/i.test(r.selectorText)) {
          splitSel(r.selectorText).forEach(function (part) {
            var t = hoverTargetOf(part);
            if (t && !uniq.has(t)) {
              uniq.add(t);
              try { if (root.querySelector(t)) sels.push(t); } catch (x) { }
            }
          });
        }
        if (r.styleSheet) scanSheet(r.styleSheet);
        if (r.cssRules) scan(r.cssRules);
      }
    }
    var sheets = [].concat(Array.from(root.styleSheets || []), root.adoptedStyleSheets || []);
    for (var i = 0; i < sheets.length; i++) {
      try { scanSheet(sheets[i]); } catch (x) { }
    }
    return sels.join(',');
  }

  // Collect selectors declaring cursor:pointer (or var(...)) in ROOT's
  // stylesheets, or null if a cross-origin stylesheet cannot be read.
  function pointerSel(root) {
    var sels = [], seen = new Set();
    function scanSheet(sh) {
      if (!sh || sh.disabled || seen.has(sh)) return;
      seen.add(sh);
      if (sh.cssRules) scan(sh.cssRules);
    }
    function scan(rules) {
      for (var i = 0, r; (r = rules[i]); i++) {
        var c = r.style && r.style.cursor;
        if (c && (c === 'pointer' || /var\s*\(|pointer/i.test(c)) && r.selectorText) {
          var k = keepNonPseudo(r.selectorText);
          if (k) sels.push(k);
        }
        if (r.styleSheet) scanSheet(r.styleSheet);
        if (r.cssRules) scan(r.cssRules);
      }
    }
    var sheets = [].concat(Array.from(root.styleSheets || []), root.adoptedStyleSheets || []);
    for (var i = 0; i < sheets.length; i++) {
      try { scanSheet(sheets[i]); } catch (x) { return null; }
    }
    return sels.join(',');
  }

  function findShadows(root, out) {
    for (var e = root.firstElementChild; e; e = e.nextElementSibling) {
      if (PRUNE.test(e.tagName)) continue;
      if (e.shadowRoot) out.push(e);
      if (e.firstElementChild) findShadows(e, out);
    }
  }

  function clipRect(r, vw, vh) {
    var l = Math.max(r.left, 0), t = Math.max(r.top, 0), rr = Math.min(r.right, vw), b = Math.min(r.bottom, vh);
    return (rr - l >= 3 && b - t >= 3) ? {l: l, t: t, r: rr, b: b} : null;
  }

  // The first client rectangle of E that is visible in a VW x VH
  // viewport, clipped to it, or null.
  function rectOf(e, vw, vh, deep) {
    var rs = e.getClientRects();
    for (var i = 0; i < rs.length; i++) {
      var cr = clipRect(rs[i], vw, vh);
      if (cr) return cr;
    }
    // An inline link around a block (e.g. an image) has no box itself.
    if (deep)
      for (var c = e.firstElementChild; c; c = c.nextElementSibling) {
        var r = rectOf(c, vw, vh, false);
        if (r) return r;
      }
    return null;
  }

  // Is E (or a part of it) what is shown at a point of its rectangle RC?
  function hitSelf(e, h) {
    return h && (h === e || e.contains(h) || (h.tagName === 'LABEL' && h.control === e) || (e.tagName === 'LABEL' && e.control === h));
  }

  function hitPoint(e, rc) {
    var root = e.getRootNode();
    if (!root.elementFromPoint) root = e.ownerDocument;
    var pts = [
      [(rc.l + rc.r) / 2, (rc.t + rc.b) / 2],
      [rc.l + 2, rc.t + 2],
      [rc.r - 2, rc.b - 2],
      [rc.l + 2, rc.b - 2],
      [rc.r - 2, rc.t + 2]
    ];
    for (var i = 0; i < pts.length; i++)
      if (hitSelf(e, root.elementFromPoint(pts[i][0], pts[i][1]))) return pts[i];
    return null;
  }

  function disabled(e) {
    return e.disabled === true || e.getAttribute('aria-disabled') === 'true';
  }

  // Active modal <dialog> or visible [aria-modal="true"] container, or null.
  // Scoping collection to it prevents inert background targets from leaking
  // through ::backdrop or an overlay.
  function modalRoot(doc, vw, vh) {
    var ds;
    try { ds = doc.querySelectorAll('dialog:modal'); } catch (x) { ds = []; }
    for (var i = ds.length - 1; i >= 0; i--)
      if (rectOf(ds[i], vw, vh, false)) return ds[i];
    var ms = doc.querySelectorAll('[aria-modal="true"]');
    var varea = vw * vh;
    for (var j = ms.length - 1; j >= 0; j--) {
      var m = ms[j], st = style(m);
      if (st.display === 'none' || st.visibility === 'hidden') continue;
      var mr = rectOf(m, vw, vh, false);
      if (!mr) continue;
      var role = (m.getAttribute('role') || '').toLowerCase();
      var isDlg = role === 'dialog' || role === 'alertdialog';
      var area = (mr.r - mr.l) * (mr.b - mr.t);
      var hasFixed = st.position === 'fixed';
      if (!hasFixed) {
        for (var p = m.parentElement; p && p !== doc.body; p = p.parentElement) {
          if (style(p).position === 'fixed') { hasFixed = true; break; }
        }
      }
      if (isDlg && (hasFixed || (varea > 0 && area >= varea * 0.25)))
        return m;
    }
    return null;
  }

  function check(e, vw, vh, varea, ox, oy, clip, out, hoverExtra) {
    var tag = e.tagName;
    if (SKIP.test(tag)) return;
    if (tag === 'IFRAME' || tag === 'FRAME') { frame(e, ox, oy, clip, out); return; }
    var b = e.getBoundingClientRect();
    if (b.width === 0 && b.height === 0) { if (tag !== 'A') return; }
    else if (b.right <= 0 || b.left >= vw || b.bottom <= 0 || b.top >= vh) return;
    var kind = (tag === 'BUTTON' || (tag === 'A' && e.hasAttribute('href')) || e.matches(CLICKABLE) ||
      (mode === 'hover' && (e.matches(HOVERABLE) || (hoverExtra && e.matches(hoverExtra))))) ? 1
      : e.matches(WEAK) ? 2 : 3;
    var s = null;
    if (kind === 3) {
      // Only the outermost element showing a pointer cursor.
      s = style(e);
      if (s.cursor !== 'pointer') return;
      var p = up(e);
      if (p && p.nodeType === 1 && style(p).cursor === 'pointer') return;
    }
    if (disabled(e)) return;
    s = s || style(e);
    if (s.visibility === 'hidden' || s.visibility === 'collapse') return;
    if (s.opacity === '0' && tag !== 'SELECT' && tag !== 'INPUT') return;
    var rc = (tag === 'A' || tag === 'SPAN' || tag === 'LABEL') ? rectOf(e, vw, vh, tag === 'A') : clipRect(b, vw, vh);
    if (!rc) return;
    var g = {l: Math.max(rc.l + ox, clip.l), t: Math.max(rc.t + oy, clip.t), r: Math.min(rc.r + ox, clip.r), b: Math.min(rc.b + oy, clip.b)};
    if (g.r - g.l < 3 || g.b - g.t < 3) return;
    if (kind > 1 && (rc.r - rc.l) * (rc.b - rc.t) > varea / 2) return;
    var hp = hitPoint(e, rc);
    if (!hp) return;
    var pt = [
      Math.max(g.l, Math.min(hp[0] + ox, g.r)),
      Math.max(g.t, Math.min(hp[1] + oy, g.b))
    ];
    out.push({elem: e, rect: g, pt: pt, kind: kind});
  }

  // Fallback walk when cross-origin stylesheets hide cursor:pointer rules.
  function walkAll(node, vw, vh, varea, ox, oy, clip, out, hoverExtra) {
    for (var e = node.firstElementChild; e; e = e.nextElementSibling) {
      if (PRUNE.test(e.tagName)) continue;
      var b = e.getBoundingClientRect();
      if (b.width === 0 && b.height === 0 && (e.firstElementChild || e.shadowRoot) &&
          style(e).display === 'none') continue;
      check(e, vw, vh, varea, ox, oy, clip, out, hoverExtra);
      if (e.shadowRoot) collectRoot(e.shadowRoot, vw, vh, varea, ox, oy, clip, out);
      if (e.firstElementChild) walkAll(e, vw, vh, varea, ox, oy, clip, out, hoverExtra);
    }
  }

  // Collect candidates from a Document or ShadowRoot in document order.
  function collectRoot(root, vw, vh, varea, ox, oy, clip, out, scope) {
    var q = scope || root.documentElement || root, ps = pointerSel(root), nodes = null;
    var hs = mode === 'hover' ? hoverSel(root) : '';
    var base = mode === 'hover' ? HOVER_SEL : BASE_SEL;
    if (ps !== null) {
      var full = base + (ps ? ',' + ps : '') + (hs ? ',' + hs : '');
      try { nodes = q.querySelectorAll(full); } catch (x) { }
    }
    if (!nodes) { walkAll(q, vw, vh, varea, ox, oy, clip, out, hs); return; }
    var shadows = [];
    findShadows(q, shadows);
    for (var i = 0, si = 0; i < nodes.length; i++) {
      var e = nodes[i];
      while (si < shadows.length && shadows[si] !== e && (shadows[si].compareDocumentPosition(e) & 4))
        collectRoot(shadows[si++].shadowRoot, vw, vh, varea, ox, oy, clip, out);
      check(e, vw, vh, varea, ox, oy, clip, out, hs);
      if (si < shadows.length && shadows[si] === e)
        collectRoot(shadows[si++].shadowRoot, vw, vh, varea, ox, oy, clip, out);
    }
    while (si < shadows.length)
      collectRoot(shadows[si++].shadowRoot, vw, vh, varea, ox, oy, clip, out);
  }

  // Collect the candidates of document DOC (window WIN), whose viewport
  // is at OX, OY in the top viewport and clipped to CLIP there.
  function collect(doc, win, ox, oy, clip, out) {
    if (!doc.documentElement) return;
    var vw = win.innerWidth, vh = win.innerHeight;
    collectRoot(doc, vw, vh, vw * vh, ox, oy, clip, out, modalRoot(doc, vw, vh));
  }

  function sameOriginFrame(f) {
    var src = f.getAttribute('src');
    if (!src || /^about:(blank|srcdoc)$/i.test(src)) return true;
    try {
      var u = new URL(src, location.href);
      if (u.protocol !== location.protocol) return false;
      if (location.origin !== 'null' && u.origin !== location.origin) return false;
    } catch (x) { return false; }
    return true;
  }

  function frame(f, ox, oy, clip, out) {
    if (!sameOriginFrame(f)) return;
    var doc = null;
    try { doc = f.contentDocument; } catch (x) { }
    if (!doc || !f.contentWindow) return;
    var r = f.getBoundingClientRect(), s = style(f);
    var fx = ox + r.left + f.clientLeft + (parseFloat(s.paddingLeft) || 0);
    var fy = oy + r.top + f.clientTop + (parseFloat(s.paddingTop) || 0);
    var c = {l: Math.max(clip.l, fx), t: Math.max(clip.t, fy),
             r: Math.min(clip.r, fx + f.contentWindow.innerWidth),
             b: Math.min(clip.b, fy + f.contentWindow.innerHeight)};
    if (c.r - c.l < 3 || c.b - c.t < 3) return;
    collect(doc, f.contentWindow, fx, fy, c, out);
  }

  function same(a, b) {
    return Math.abs(a.l - b.l) < 4 && Math.abs(a.t - b.t) < 4 &&
      Math.abs(a.r - b.r) < 4 && Math.abs(a.b - b.b) < 4;
  }

  function better(c, ac) {
    return c.kind < ac.kind ||
      (NATIVE.test(c.elem.tagName) && !NATIVE.test(ac.elem.tagName));
  }

  // Drop candidates that duplicate another one.
  function dedupe(list) {
    var by = new Map(), drop = new Set();
    list.forEach(function (c) { by.set(c.elem, c); });
    list.forEach(function (c) {
      var e = c.elem;
      if (e.tagName === 'LABEL' && (!e.control || by.has(e.control))) {
        drop.add(c);
        return;
      }
      for (var a = up(e); a; a = up(a)) {
        var ac = by.get(a);
        if (ac && same(ac.rect, c.rect) && better(c, ac)) drop.add(ac);
      }
    });
    return list.filter(function (c) {
      if (drop.has(c)) return false;
      for (var a = up(c.elem); a; a = up(a)) {
        var ac = by.get(a);
        if (ac && !drop.has(ac)) return c.kind === 1 && !same(ac.rect, c.rect);
      }
      return true;
    });
  }

  function labels(n, keys) {
    var N = keys.length, len = 1, cap = N, out = [];
    while (cap < n) { len++; cap *= N; }
    for (var i = 0; i < n; i++) {
      var s = '', v = i;
      for (var j = 0; j < len; j++) {
        s = keys.charAt(v % N) + s;
        v = Math.floor(v / N);
      }
      out.push(s);
    }
    return out;
  }

  function render(h, typed) {
    var l = h.label;
    l.textContent = '';
    if (typed) {
      var s = document.createElement('span');
      s.setAttribute('ecefhinttyped', '');
      s.style.cssText = 'color:#d4ac3a!important;opacity:0.6!important;';
      s.textContent = typed;
      l.appendChild(s);
    }
    l.appendChild(document.createTextNode(h.text.substring(typed.length)));
  }

  // Place labels at their elements, moving them so none overlap.
  // All labels share equal length and monospace font, so at most one
  // layout read in an isolated container suffices (0 per-hint reflows).
  function place(list, texts) {
    var vw = document.documentElement.clientWidth || innerWidth, vh = document.documentElement.clientHeight || innerHeight;
    var parent = hintHost(), len = texts[0].length;
    hintBox = document.createElement('div');
    hintBox.setAttribute('data-ecef-hint-box', '');
    hintBox.style.cssText = BOX_CSS;
    if (!sizeCache || sizeCache.len !== len) {
      var smp = document.createElement('div');
      smp.setAttribute('ecefhint', 'hint');
      smp.style.cssText = HINT_CSS;
      smp.textContent = 'W'.repeat(len);
      hintBox.appendChild(smp);
      parent.appendChild(hintBox);
      var sb = smp.getBoundingClientRect();
      smp.remove();
      sizeCache = {len: len, w: sb.width, h: sb.height};
    }
    var w = sizeCache.w, ht = sizeCache.h, rowH = Math.max(ht, 1), rows = Object.create(null);
    var tpl = document.createElement('div'), frag = document.createDocumentFragment();
    tpl.setAttribute('ecefhint', 'hint');
    tpl.style.cssText = HINT_CSS;
    for (var k = 0; k < list.length; k++) {
      var c = list[k], x = Math.max(0, Math.min(c.rect.l, vw - w)), y = Math.max(0, Math.min(c.rect.t, vh - ht));
      for (var tries = 0; tries < 30; tries++) {
        var hit = null;
        for (var r = Math.floor(y / rowH), r1 = Math.floor((y + ht) / rowH); r <= r1 && !hit; r++)
          for (var i = 0, bkt = rows[r]; bkt && i < bkt.length; i++)
            if (x < bkt[i].x + w && bkt[i].x < x + w && y < bkt[i].y + ht && bkt[i].y < y + ht) { hit = bkt[i]; break; }
        if (!hit) break;
        x = hit.x + w + 1;
        if (x + w > vw) { x = Math.max(0, Math.min(c.rect.l, vw - w)); y = hit.y + ht + 1; }
      }
      var pt = {x: x, y: y};
      for (var br = Math.floor(y / rowH), br1 = Math.floor((y + ht) / rowH); br <= br1; br++)
        (rows[br] || (rows[br] = [])).push(pt);
      var label = tpl.cloneNode(false);
      label.style.setProperty('left', x + 'px', 'important');
      label.style.setProperty('top', y + 'px', 'important');
      label.textContent = texts[k];
      frag.appendChild(label);
      hints.push({elem: c.elem, rect: c.rect, pt: c.pt, label: label, text: texts[k]});
    }
    hintBox.appendChild(frag);
    if (!hintBox.isConnected) parent.appendChild(hintBox);
  }

  // Container for hint labels: normally documentElement, or a manual popover
  // in the top layer when a modal <dialog> is open so labels render above it.
  function hintHost() {
    if (host && host.isConnected) return host;
    var modal = null;
    try {
      var ds = document.querySelectorAll('dialog:modal');
      if (ds.length) modal = ds[ds.length - 1];
    } catch (x) { }
    if (!modal) return document.documentElement;
    var c = document.createElement('div');
    c.setAttribute('ecefhint', 'container');
    c.style.cssText = 'position:fixed!important;inset:0!important;margin:0!important;padding:0!important;border:0!important;' +
      'width:100%!important;height:100%!important;background:transparent!important;overflow:visible!important;pointer-events:none!important';
    if (typeof c.showPopover === 'function') {
      c.setAttribute('popover', 'manual');
      document.documentElement.appendChild(c);
      try { c.showPopover(); host = c; return host; } catch (x) { c.remove(); }
    }
    host = modal;
    return host;
  }

  function clear() {
    if (hintBox) { hintBox.remove(); hintBox = null; }
    hints = [];
    if (host && host.getAttribute && host.getAttribute('ecefhint') === 'container') {
      try { if (host.hidePopover) host.hidePopover(); } catch (x) { }
      host.remove();
    }
    host = null;
    if (!cleaned) {
      cleaned = true;
      document.querySelectorAll('[data-ecef-hint-box],[ecefhint]').forEach(function (l) { l.remove(); });
    }
    return 0;
  }

  function editable(e) {
    var t = e.tagName;
    if (t === 'SELECT') return true;
    if (t === 'TEXTAREA') return !e.readOnly;
    if (t === 'INPUT')
      return !e.readOnly &&
        !/^(button|submit|reset|image|checkbox|radio|file|range|color)$/i.test(e.type);
    var role = e.getAttribute('role') || '';
    return e.isContentEditable || ARIA_FOCUS_INPUT.test(role);
  }

  function centerOf(e) {
    var r = e.getBoundingClientRect();
    return [r.left + r.width / 2, r.top + r.height / 2];
  }

  function fire(e, type, pt, buttons, bubbles) {
    var win = e.ownerDocument.defaultView || window, x = pt[0], y = pt[1];
    var init = {bubbles: bubbles !== false, cancelable: true, composed: true, view: win,
                clientX: x, clientY: y, screenX: x, screenY: y, button: 0, buttons: buttons, detail: 1};
    var isPtr = type.indexOf('pointer') === 0;
    if (isPtr && !win.PointerEvent) return true;
    if (isPtr) Object.assign(init, {pointerId: 1, pointerType: 'mouse', isPrimary: true});
    return e.dispatchEvent(new (isPtr ? win.PointerEvent : win.MouseEvent)(type, init));
  }

  // Hover E without clicking so hover-only menus and tooltips can open.
  function hover(e) {
    if (hovered && hovered !== e && hovered.isConnected) {
      var pp = centerOf(hovered);
      fire(hovered, 'pointerout', pp, 0);
      fire(hovered, 'mouseout', pp, 0);
      for (var a = hovered; a && !a.contains(e); a = up(a)) {
        fire(a, 'pointerleave', pp, 0, false);
        fire(a, 'mouseleave', pp, 0, false);
      }
    }
    var pt = centerOf(e), chain = [];
    fire(e, 'pointerover', pt, 0);
    fire(e, 'mouseover', pt, 0);
    for (var b = e; b; b = up(b)) {
      if (hovered && hovered.isConnected && b.contains(hovered)) break;
      chain.push(b);
    }
    for (var i = chain.length - 1; i >= 0; i--) {
      fire(chain[i], 'pointerenter', pt, 0, false);
      fire(chain[i], 'mouseenter', pt, 0, false);
    }
    fire(e, 'pointermove', pt, 0);
    hovered = e;
  }

  function result(o) {
    o.s = session;
    return o;
  }

  function clickCoords(e, rect, pt) {
    if (pt) return pt;
    if (rect) return [(rect.l + rect.r) / 2, (rect.t + rect.b) / 2];
    return centerOf(e);
  }

  function activate(e, rect, pt) {
    var doc = e.ownerDocument;
    var href = e.matches(LINKS) ? e.href : '';
    if (mode === 'hover') {
      hover(e);
      var hp = clickCoords(e, rect, pt);
      return result({n: 0, done: 'hover', x: hp[0], y: hp[1]});
    }
    if (mode === 'copy') return result({n: 0, done: 'copy', href: href});
    if (mode === 'new' && href) return result({n: 0, done: 'new', href: href});
    if (e.tagName === 'SELECT' && !e.multiple && !e.disabled) {
      chosen = e;
      e.focus();
      var opts = [].map.call(e.options, function (o) {
        return {label: (o.label || o.text || '').trim(), disabled: o.disabled};
      });
      return result({n: 0, done: 'select', options: opts, selected: e.selectedIndex});
    }
    if (editable(e)) {
      e.focus();
      if (typeof e.value === 'string') {
        try { var l = e.value.length; e.setSelectionRange(l, l); } catch (x) { }
      } else if (e.isContentEditable) {
        try {
          var sel = (doc.defaultView || window).getSelection();
          if (sel) {
            var r = doc.createRange();
            r.selectNodeContents(e);
            r.collapse(false);
            sel.removeAllRanges();
            sel.addRange(r);
          }
        } catch (x) { }
      }
      return result({n: 0, done: 'input'});
    }
    var cp = clickCoords(e, rect, pt);
    var role = e.getAttribute('role') || '';
    var ariaWidget = ARIA_CLICK_INPUT.test(role) && !(role === 'combobox' && e.tagName === 'BUTTON');
    return result({n: 0, done: ariaWidget ? 'input' : 'click', x: cp[0], y: cp[1]});
  }

  return {
    // Show hints made of the characters of HINTKEYS; MODE is 'click'
    // (default), 'hover', 'new' or 'copy' (links only).  Return {n: number of
    // hints, s: SESSION}.
    init: function (hintKeys, newMode, newSession) {
      clear();
      mode = newMode || 'click';
      session = newSession;
      var N = hintKeys.length;
      var none = result({n: 0});
      if (N < 2) return none;
      var list = [];
      var top = {l: 0, t: 0, r: innerWidth, b: innerHeight};
      collect(document, window, 0, 0, top, list);
      list = dedupe(list);
      if (mode === 'new' || mode === 'copy')
        list = list.filter(function (c) { return c.elem.matches(LINKS); });
      if (list.length === 0) return none;
      place(list, labels(list.length, hintKeys));
      return result({n: hints.length});
    },
    // Show only the hints starting with TYPED.  Return {n: number of
    // hints left}; when TYPED is a whole label, its element is clicked,
    // focused or returned: {n: 0, done: 'click', 'input', 'new' or
    // 'copy', href: link}.  {n: 0, done: 'nomatch'} if no label starts
    // with TYPED (the hints are removed).
    update: function (typed, newSession) {
      session = newSession;
      var matching = hints.filter(function (h) { return h.text.startsWith(typed); });
      if (matching.length === 0) {
        clear();
        return result({n: 0, done: 'nomatch'});
      }
      var exact = matching.find(function (h) { return h.text === typed; });
      if (exact) {
        clear();
        return activate(exact.elem, exact.rect, exact.pt);
      }
      var root = hintBox || hintHost();
      hints.forEach(function (h) {
        if (h.text.startsWith(typed)) {
          render(h, typed);
          if (!h.label.isConnected) root.appendChild(h.label);
        } else {
          h.label.remove();
        }
      });
      return result({n: matching.length});
    },
    // Select option INDEX of the <select> returned by update().
    choose: function (index) {
      var e = chosen;
      chosen = null;
      if (!e || !e.isConnected || index < 0 || index >= e.options.length) return false;
      if (e.selectedIndex !== index) {
        e.selectedIndex = index;
        e.dispatchEvent(new Event('input', {bubbles: true, composed: true}));
        e.dispatchEvent(new Event('change', {bubbles: true}));
      }
      return true;
    },
    // Remove all hints.
    clear: clear,
  };
})());

// Local Variables:
// js-indent-level: 2
// End:
