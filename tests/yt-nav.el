;;; yt-nav.el --- Click through YouTube related videos like a person  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run: ECEF_TEST_TIMEOUT=500 tests/run-test.sh yt-nav      (needs network)
;;
;; Opens a watch page, waits for playback, then ECEF_TEST_YTNAV_N times (default
;; 8) scrolls a related video into view and clicks its thumbnail with a
;; real X click (xdotool), and checks: URL has the new id, the player
;; loaded it (getVideoData), it plays (currentTime advances, not paused)
;; without any user action, no .ytp-error, no endless spinner.  Finally
;; reloads the page (`ecef-reload') and checks playback again.

(require 'ecef-test-lib)

(defvar yn-url (or (getenv "ECEF_TEST_YT_URL") "https://www.youtube.com/watch?v=arj7oStGLkU&hl=en&gl=US"))
(defvar yn-n (string-to-number (or (getenv "ECEF_TEST_YTNAV_N") "8")))
(defvar yn-expect (getenv "ECEF_TEST_AUTOPLAY_EXPECT"))
(defvar yn-id nil)
(defvar yn-buf nil)
(defvar yn-vxid nil)
(defvar yn-ox 0)
(defvar yn-oy 0)
(defvar yn-last-pos nil)
(defvar yn-seen nil "Video ids already visited.")

(defun yn-origin ()
  (let ((i (ecef-test-x-info yn-vxid)))
    (setq yn-ox (or (plist-get i :abs-x) 0)
          yn-oy (or (plist-get i :abs-y) 0))))

(defun yn-num (n) (number-to-string (round n)))

(defconst yn-hook-js
  "(function(){if(window.__yn)return 0;var L=window.__yn={ev:[],sabr:{},ump:0,psErr:[],t0:performance.now()};
function log(s){L.ev.push(((performance.now()-L.t0)/1000).toFixed(1)+' '+s);if(L.ev.length>300)L.ev.splice(0,100);}
L.log=log;
var op=HTMLMediaElement.prototype.play;HTMLMediaElement.prototype.play=function(){var r=op.apply(this,arguments);
if(r&&r.catch)r.catch(function(e){log('play-reject '+e.name+': '+e.message);L.psErr.push(e.name);});return r;};
function hookv(v){if(v.__yn)return;v.__yn=1;['play','playing','pause','waiting','stalled','emptied','abort','error','ended','loadstart','canplay','seeking'].forEach(function(n){v.addEventListener(n,function(){log(n+'@'+v.currentTime.toFixed(1)+' rs='+v.readyState+(n=='error'&&v.error?' code='+v.error.code+' '+v.error.message:''))})})}
setInterval(function(){[].forEach.call(document.querySelectorAll('video'),hookv)},300);
function rv(b,i){var x=b[i];if(x<128)return[x,1];if(x<192)return[(x&63)+64*b[i+1],2];if(x<224)return[(x&31)+32*(b[i+1]+256*b[i+2]),3];if(x<240)return[(x&15)+16*(b[i+1]+256*(b[i+2]+256*b[i+3])),4];return[b[i+1]+256*(b[i+2]+256*(b[i+3]+256*b[i+4])),5];}
function pv(b,i){var v=0,m=1,c=0;while(i<b.length){var x=b[i++];v+=(x&127)*m;m*=128;c++;if(x<128)break;}return[v,c];}
function ump(buf){try{var b=new Uint8Array(buf),i=0;L.ump++;while(i<b.length){var t=rv(b,i);i+=t[1];var s=rv(b,i);i+=s[1];
L.sabr[t[0]]=(L.sabr[t[0]]||0)+1;
if(t[0]==58){var st=null;if(b[i]==8)st=pv(b,i+1)[0];log('STREAM_PROTECTION_STATUS '+st);L.sps=st;}
if(t[0]==44||t[0]==17){log('ump-part '+t[0]+' len='+s[0]);}
i+=s[0];}}catch(e){log('ump-parse '+e)}}
var of=window.fetch;window.fetch=function(){var req=arguments[0];var u=String(req&&req.url||req);var p=of.apply(this,arguments);
if(/videoplayback/.test(u)){p.then(function(r){if(!r.ok)log('vp-http '+r.status);r.clone().arrayBuffer().then(ump,function(){})},function(e){log('vp-fetch-err '+e)});}
return p;};
var oo=XMLHttpRequest.prototype.open;XMLHttpRequest.prototype.open=function(m,u){this.__u=String(u);return oo.apply(this,arguments)};
var os=XMLHttpRequest.prototype.send;XMLHttpRequest.prototype.send=function(){var x=this;if(/videoplayback/.test(x.__u||'')){x.addEventListener('load',function(){if(x.status!=200)log('vp-xhr '+x.status);if(x.response instanceof ArrayBuffer)ump(x.response)})}return os.apply(this,arguments)};
document.addEventListener('visibilitychange',function(){log('vis:'+document.visibilityState)});
window.addEventListener('yt-navigate-start',function(){log('yt-navigate-start '+location.pathname+location.search)});
window.addEventListener('yt-navigate-finish',function(){log('yt-navigate-finish '+location.search)});
window.addEventListener('pagehide',function(){log('pagehide')});
window.addEventListener('beforeunload',function(){log('beforeunload')});
return 1})()")

(defconst yn-state-js
  "(function(){var p=document.getElementById('movie_player');var v=document.querySelector('#movie_player video')||document.querySelector('video');
var d=null;try{d=p&&p.getVideoData?p.getVideoData().video_id:null}catch(e){}
var ps=null;try{ps=p&&p.getPlayerState?p.getPlayerState():null}catch(e){}
var er=document.querySelector('.ytp-error');var erv=!!(er&&er.offsetParent);
var sp=document.querySelector('.ytp-spinner');var spv=!!(sp&&sp.offsetParent&&getComputedStyle(sp).display!='none');
var m=location.search.match(/[?&]v=([^&]+)/);
return {url:location.href,uid:m?m[1]:null,vid:d,ps:ps,ct:v?v.currentTime:null,paused:v?v.paused:null,rs:v?v.readyState:null,
ns:v?v.networkState:null,src:v?!!v.currentSrc:null,err:v&&v.error?v.error.code:0,yterr:erv,yterrtxt:erv?er.textContent.trim().slice(0,120):'',
spin:spv,ad:p?p.classList.contains('ad-showing'):null,sps:window.__yn?window.__yn.sps:null,hooked:!!window.__yn,
vis:document.visibilityState,focus:document.hasFocus()};})()")

(defconst yn-find-related-js
  "(function(seen){var sels=['ytd-watch-next-secondary-results-renderer yt-lockup-view-model a.yt-lockup-view-model__content-image',
'ytd-watch-next-secondary-results-renderer ytd-compact-video-renderer a#thumbnail','#related yt-lockup-view-model a[href*=\"/watch?v=\"]',
'#related a#thumbnail[href*=\"/watch?v=\"]','ytd-watch-flexy #secondary a[href*=\"/watch?v=\"]','#below a[href*=\"/watch?v=\"]'];
var cur=(location.search.match(/[?&]v=([^&]+)/)||[])[1];
for(var s=0;s<sels.length;s++){var els=document.querySelectorAll(sels[s]);
for(var i=0;i<els.length;i++){var a=els[i];var h=a.getAttribute('href')||'';var m=h.match(/[?&]v=([^&]+)/);if(!m)continue;
if(/[?&]list=/.test(h)||/shorts/.test(h))continue;if(m[1]==cur||seen.indexOf(m[1])>=0)continue;
var lk=a.closest('yt-lockup-view-model,ytd-compact-video-renderer');if(lk&&/LIVE|Mix/.test((lk.querySelector('badge-shape,.badge,yt-thumbnail-badge-view-model')||{}).textContent||''))continue;
var r=a.getBoundingClientRect();if(r.width<40||r.height<20)continue;
if(a.closest('#movie_player'))continue;
[].forEach.call(document.querySelectorAll('[data-yn-target]'),function(e){e.removeAttribute('data-yn-target')});
a.setAttribute('data-yn-target','1');a.scrollIntoView({block:'center'});return {id:m[1],sel:sels[s],i:i};}}return null;})(%s)")

(defun yn-rect-js (id)
  (format "(function(){var a=document.querySelector('a[data-yn-target][href*=\"v=%s\"]');if(!a)return null;var r=a.getBoundingClientRect();
var x=r.left+r.width/2,y=r.top+r.height/2;var t=document.elementFromPoint(x,y);return [r.left,r.top,r.width,r.height,!!(t&&(a.contains(t)||t.contains(a))),innerWidth,innerHeight];})()" id))

(iter-defun yn-click-rect (r)
  (let* ((rx (+ yn-ox (floor (+ (nth 0 r) (/ (nth 2 r) 2.0)))))
         (ry (+ yn-oy (floor (+ (nth 1 r) (/ (nth 3 r) 2.0)))))
         (from (or yn-last-pos (cons (- rx 60) (- ry 40)))))
    (dolist (f '(0.25 0.5 0.75 0.9))
      (ecef-test-run-proc "xdotool" "mousemove"
                         (yn-num (+ (car from) (* f (- rx (car from)))))
                         (yn-num (+ (cdr from) (* f (- ry (cdr from))))))
      (ecef-test-sleep 0.03))
    (ecef-test-run-proc "xdotool" "mousemove" (yn-num rx) (yn-num ry))
    (ecef-test-sleep 0.15)
    (ecef-test-run-proc "xdotool" "mousedown" "1")
    (ecef-test-sleep 0.06)
    (ecef-test-run-proc "xdotool" "mouseup" "1")
    (setq yn-last-pos (cons rx ry))
    (cons rx ry)))

(defun yn-st (st k) (and (listp st) (plist-get st k)))

(iter-defun yn-skip-ads (limit)
  (let ((deadline (+ (float-time) limit)) st (n 0))
    (while (and (< (float-time) deadline)
                (progn (setq st (ecef-test-js yn-id yn-state-js 0))
                       (and (consp st) (eq (yn-st st :ad) t))))
      (let ((r (ecef-test-js yn-id "(function(){var e=document.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-ad-skip-button-slot button');if(!e)return null;var r=e.getBoundingClientRect();if(r.width<=0)return null;return [r.left,r.top,r.width,r.height]})()" 0)))
        (when (consp r)
          (iter-yield-from (yn-click-rect r))
          (cl-incf n)))
      (ecef-test-sleep 1.0))
    n))

(iter-defun yn-wait-playing (want-id limit)
  "Wait until the player has WANT-ID loaded and playback advances."
  (let ((deadline (+ (float-time) limit)) st (prev nil) (adv 0) (ok nil) (ads 0) (t0 (float-time)))
    (while (and (not ok) (< (float-time) deadline))
      (ecef-test-js yn-id yn-hook-js 0)
      (setq st (ecef-test-js yn-id yn-state-js 0))
      (cond ((not (consp st)) nil)
            ((eq (yn-st st :ad) t)
             (cl-incf ads)
             (iter-yield-from (yn-skip-ads 2)))
            ((and (equal (yn-st st :vid) want-id) (equal (yn-st st :uid) want-id)
                  (numberp (yn-st st :ct)) prev (numberp (yn-st prev :ct))
                  (not (yn-st st :paused))
                  (equal (yn-st prev :vid) want-id))
             (setq adv (+ adv (max 0 (- (yn-st st :ct) (yn-st prev :ct)))))
             (when (> adv 1.5) (setq ok t))))
      (setq prev st)
      (unless ok (ecef-test-sleep 0.5)))
    (list ok st (format "%.1fs adv=%.1f ads-polls=%d" (- (float-time) t0) adv ads))))

(iter-defun yn-dump (tag)
  (ecef-test-log "[%s] media: %s" tag
                (ecef-test-js yn-id "(function(){var v=document.querySelector('#movie_player video')||document.querySelector('video');if(!v)return null;return JSON.stringify({muted:v.muted,vol:v.volume,autoplay:v.autoplay,paused:v.paused,rs:v.readyState,src:v.currentSrc,ua:navigator.userActivation?[navigator.userActivation.isActive,navigator.userActivation.hasBeenActive]:null})})()" 0))
  (let ((ev (ecef-test-js yn-id "JSON.stringify(window.__yn?window.__yn.ev.slice(-40):null)" 0))
        (sabr (ecef-test-js yn-id "JSON.stringify(window.__yn?{parts:window.__yn.sabr,ump:window.__yn.ump,sps:window.__yn.sps,psErr:window.__yn.psErr}:null)" 0)))
    (ecef-test-log "[%s] events: %s" tag ev)
    (ecef-test-log "[%s] sabr: %s" tag sabr)
    sabr))

(iter-defun yn-check-autoplay-rejections (tag)
  "Check `window.__yn.psErr' for `NotAllowedError' and drain it.
Non-autoplay rejections (e.g. `AbortError' when YouTube SPA navigation
swaps MediaSource mid-play()) are logged for diagnostics without failing."
  (let* ((res (ecef-test-js
               yn-id
               "(function(){if(!window.__yn)return null;var e=window.__yn.psErr.splice(0);var r=window.__yn.ev.filter(function(s){return s.indexOf('play-reject')>=0}).slice(-5);return {ok:true,errs:e,ev:r};})()"
               0))
         (ok (and (consp res) (eq (yn-st res :ok) t)))
         (errs (and ok (yn-st res :errs)))
         (not-allowed (if ok (cl-count "NotAllowedError" errs :test #'equal) -1))
         (other (and ok (cl-remove "NotAllowedError" errs :test #'equal))))
    (when other
      (ecef-test-log "INFO [%s] non-NotAllowedError play() rejections: %S ev=%S"
                    tag other (yn-st res :ev)))
    (ecef-test-report (format "yn-%s-no-autoplay-rejection" tag)
                     (and ok (= not-allowed 0))
                     (if other
                         (format "INFO: play() NotAllowedError=%d other=%S" not-allowed other)
                       (format "play() NotAllowedError count: %d" not-allowed)))))

(ecef-test-deftest
  (ecef-test-frame-setup)
  (ecef-test-focus-emacs-frame)
  (when yn-expect
    (setq ecef-autoplay (intern yn-expect))
    (setq yn-n 0))
  (when (and (not yn-expect) (bound-and-true-p ecef-hardware-video-decode))
    (ecef-test-enable-vaapi-logging))
  (let* ((buf (ecef-test-open "about:blank" 25)) st (start-id nil))
    (setq yn-buf buf yn-id (buffer-local-value 'ecef--id buf))
    (delete-other-windows)
    (ecef-test-sleep 0.5)
    (ecef--add-user-script yn-id yn-hook-js 0 "document_ready" nil)
    (let ((t1 (float-time)))
      (with-current-buffer yn-buf (ecef-open yn-url))
      (ecef-test-report "yn-page-loaded"
                       (not (null (ecef-test-await
                                   (ecef-test-find-event ecef--evt-load-state t1 yn-id
                                                        (lambda (d) (equal (plist-get d :state) "succeeded")))
                                   30)))
                       (format "%.1fs" (- (float-time) t1))))
    (setq yn-vxid (buffer-local-value 'ecef--xid yn-buf))
    (yn-origin)
    (ecef-test-js yn-id yn-hook-js 0)
    (setq start-id (and (string-match "[?&]v=\\([^&]+\\)" yn-url) (match-string 1 yn-url)))
    (push start-id yn-seen)
    (if yn-expect
        (let ((r (iter-yield-from (yn-wait-playing start-id 15)))
              (m (ecef-test-js yn-id "(function(){var v=document.querySelector('#movie_player video');return v?{muted:v.muted,paused:v.paused,ct:v.currentTime,rej:window.__yn?window.__yn.psErr.length:-1}:null})()" 0)))
          (ecef-test-report (format "yn-autoplay-option-%s" yn-expect)
                           (or (not (car r)) (eq (yn-st m :muted) t))
                           (format "playing=%S video=%S" (car r) m)))
      (let ((r (iter-yield-from (yn-wait-playing start-id 40))))
        (ecef-test-report "yn-initial-playback" (car r) (format "%s st=%S" (nth 2 r) (nth 1 r)))
        (iter-yield-from (yn-check-autoplay-rejections "initial"))
        (unless (car r) (iter-yield-from (yn-dump "initial")))))
    (dotimes (i yn-n)
      (let* ((tag (format "nav%d" (1+ i)))
             (cand (ecef-test-js yn-id (format yn-find-related-js (json-encode (vconcat yn-seen))) 0))
             (id (and (consp cand) (yn-st cand :id))))
        (if (not id)
            (progn (ecef-test-report (format "yn-%s-click" tag) nil (format "no related video found: %S" cand))
                   (ecef-test-screenshot tag))
          (push id yn-seen)
          (ecef-test-sleep 0.8)
          (let ((r (ecef-test-js yn-id (yn-rect-js id) 0))
                (url0 (yn-st (ecef-test-js yn-id yn-state-js 0) :url))
                navok res)
            (ecef-test-log "%s: clicking %s via %s rect=%S" tag id (yn-st cand :sel) r)
            (if (not (consp r))
                (ecef-test-report (format "yn-%s-click" tag) nil (format "no rect for %s" id))
              (iter-yield-from (yn-click-rect r))
              (setq navok (ecef-test-await (let ((s (ecef-test-js yn-id yn-state-js 0)))
                                            (and (consp s) (equal (yn-st s :uid) id)))
                                          8))
              (ecef-test-report (format "yn-%s-navigate" tag) navok
                               (format "%s -> want %s, now %s (hit-test=%S)" url0 id
                                       (yn-st (ecef-test-js yn-id yn-state-js 0) :url) (nth 4 r)))
              (setq res (iter-yield-from (yn-wait-playing id 30)))
              (iter-yield-from (yn-check-autoplay-rejections tag))
              (setq st (nth 1 res))
              (ecef-test-report (format "yn-%s-autoplay" tag) (car res)
                               (format "%s vid=%S ps=%S ct=%S paused=%S rs=%S ns=%S err=%S yterr=%S %S spin=%S sps=%S vis=%S focus=%S"
                                       (nth 2 res) (yn-st st :vid) (yn-st st :ps) (yn-st st :ct) (yn-st st :paused)
                                       (yn-st st :rs) (yn-st st :ns) (yn-st st :err) (yn-st st :yterr) (yn-st st :yterrtxt)
                                       (yn-st st :spin) (yn-st st :sps) (yn-st st :vis) (yn-st st :focus)))
              (unless (car res)
                (ecef-test-screenshot (concat tag "-stuck"))
                (iter-yield-from (yn-dump tag))))))))
    (unless yn-expect
      (let* ((cur (yn-st (ecef-test-js yn-id yn-state-js 0) :uid))
             (t1 (float-time)))
        (with-current-buffer yn-buf (ecef-reload))
        (ecef-test-report "yn-reload-loaded"
                         (not (null (ecef-test-await
                                     (ecef-test-find-event ecef--evt-load-state t1 yn-id
                                                          (lambda (d) (equal (plist-get d :state) "succeeded")))
                                     30)))
                         (format "%.1fs" (- (float-time) t1)))
        (let ((r (iter-yield-from (yn-wait-playing cur 40))))
          (ecef-test-report "yn-reload-playback" (car r) (format "%s st=%S" (nth 2 r) (nth 1 r)))
          (iter-yield-from (yn-check-autoplay-rejections "reload"))
          (unless (car r) (ecef-test-screenshot "reload-stuck") (iter-yield-from (yn-dump "reload"))))
        (let* ((_ (ecef-test-js
                   yn-id
                   "(function(){
                      window.__ynCodec = {done:false, codec:'', mime:'', pe:'unknown'};
                      var p = document.querySelector('#movie_player');
                      var v = document.querySelector('#movie_player video');
                      var raw = '';
                      try {
                        var s = p && p.getStatsForNerds ? p.getStatsForNerds() : null;
                        raw = (s && (s.codecs || s.mimeType)) ? String(s.codecs || s.mimeType) : '';
                      } catch (e) {}
                      var vc = raw.split('/')[0].trim();
                      if (vc.indexOf('(') >= 0) vc = vc.slice(0, vc.indexOf('(')).trim();
                      var container = (vc.indexOf('avc') === 0 || vc.indexOf('hev') === 0 || vc.indexOf('hvc') === 0)
                        ? 'video/mp4' : 'video/webm';
                      var mime = vc ? (container + '; codecs=\"' + vc + '\"') : '';
                      window.__ynCodec.codec = vc || 'unknown';
                      window.__ynCodec.mime = mime;
                      if (!mime || !navigator.mediaCapabilities || !navigator.mediaCapabilities.decodingInfo) {
                        window.__ynCodec.done = true;
                        return;
                      }
                      navigator.mediaCapabilities.decodingInfo({
                        type: 'media-source',
                        video: {
                          contentType: mime,
                          width: (v && v.videoWidth) || 1280,
                          height: (v && v.videoHeight) || 720,
                          bitrate: 2000000,
                          framerate: 30
                        }
                      }).then(function(info){
                        window.__ynCodec.pe = (info && info.powerEfficient) ? 'hw' : 'sw';
                        window.__ynCodec.done = true;
                      }).catch(function(){
                        window.__ynCodec.done = true;
                      });
                    })()"
                   0))
               (_ (ecef-test-await
                   (eq (ecef-test-js yn-id "window.__ynCodec && window.__ynCodec.done" 0) t)
                   5))
               (cinfo (ecef-test-js yn-id "window.__ynCodec" 0))
               (codec (and (consp cinfo) (plist-get cinfo :codec)))
               (pe (and (consp cinfo) (plist-get cinfo :pe))))
          (if (equal pe "sw")
              ;; GPU has no HW decoder for the served YouTube codec (e.g. VP9/AV1 on Polaris):
              ;; software decode is expected and must not report an unknown path on HW codecs.
              (let ((diag nil))
                (when ecef--host-ready
                  (ecef--request-diag (lambda (d) (setq diag d)) yn-id)
                  (ecef-test-await diag 10))
                (let* ((va (and (listp diag) (plist-get diag :vaapi)))
                       (path (and (listp va) (plist-get va :decode_path))))
                  (ecef-test-report
                   "yn-decode-path"
                   (or (null path)
                       (member path '("hw + LINEAR" "hw + implicit" "sw-fallback"))
                       (and (stringp path) (string-prefix-p "hw + 0x" path)))
                   (format "sw (no hw decoder for %s on this GPU, powerEfficient=false) decode_path=%S"
                           (or codec "unknown") path))))
            (iter-yield-from (ecef-test-check-hw-decode-path "yn-decode-path" yn-id))))))
    (iter-yield-from (yn-dump "final"))
    (ecef-test-run-proc "xdotool" "mousemove" "5" "5")))

;;; yt-nav.el ends here
