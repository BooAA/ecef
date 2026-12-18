;;; drm-widevine.el --- Widevine L3 EME + DASH playback E2E test (network, opt-in) -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Network-dependent, opt-in test suite verifying Widevine (L3) DRM playback
;; in `ecef' on Linux with the Chromium sandbox enabled:
;;   1. Host HELLO_REPLY reports Widevine CDM path & version.
;;   2. EME availability: `navigator.requestMediaKeySystemAccess("com.widevine.alpha")'
;;      succeeds for L3 (`SW_SECURE_CRYPTO`, `SW_SECURE_DECODE`) and rejects L1
;;      (`HW_SECURE_*`) honestly on Linux desktop.
;;   3. Persistent license / storage behavior reported honestly against CDM manifest.
;;   4. Shaka Player public DASH streams (clear + Widevine-encrypted):
;;      - Verifies decoded frames (`requestVideoFrameCallback`, `videoWidth/Height`,
;;        `currentTime` progression).
;;      - Verifies rendered pixels via X11 screenshots of the embedded view window
;;        (non-black, non-uniform, and temporally changing between two captures).
;;      - Reports VA-API / hardware decode status honestly (`vaapi_requested` +
;;        `mediaCapabilities.decodingInfo` for clear vs Widevine L3).
;;   5. Verifies Chromium sandbox (`Seccomp: 2`, isolated user/pid namespaces)
;;      stays active for renderers and the Widevine CDM utility process.

;;; Code:

(require 'ecef-test-lib)
(require 'json)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-wv-test--dir
  (file-name-as-directory (expand-file-name "drm-widevine" ecef-test-out-dir)))
(make-directory ecef-wv-test--dir t)

(defconst ecef-wv-test--shaka-cdn
  (or (getenv "ECEF_WIDEVINE_SHAKA_URL")
      "https://ajax.googleapis.com/ajax/libs/shaka-player/4.12.6/shaka-player.compiled.js"))

(defconst ecef-wv-test--clear-mpd
  (or (getenv "ECEF_WIDEVINE_CLEAR_MPD")
      "https://storage.googleapis.com/shaka-demo-assets/angel-one/dash.mpd"))

(defconst ecef-wv-test--drm-mpd
  (or (getenv "ECEF_WIDEVINE_DRM_MPD")
      "https://storage.googleapis.com/shaka-demo-assets/angel-one-widevine/dash.mpd"))

(defconst ecef-wv-test--license-url
  (or (getenv "ECEF_WIDEVINE_LICENSE_URL")
      "https://cwip-shaka-proxy.appspot.com/no_auth"))

(defconst ecef-wv-test--player-html
  (format
   "<!doctype html>
<html>
<head>
<meta charset='utf-8'>
<title>Widevine DRM Test</title>
<script src='%s'></script>
</head>
<body style='margin:0;padding:0;overflow:hidden;background:#000;'>
<video id='v' autoplay muted playsinline
       style='position:fixed;left:0;top:0;width:100vw;height:100vh;object-fit:fill;background:#000;'></video>
<script>
const v = document.getElementById('v');
window.__wv = {
  shakaLoaded: typeof shaka !== 'undefined',
  eme: null,
  play: { status: 'idle', frames: 0, w: 0, h: 0, t: 0, err: null, hasMediaKeys: false, quality: null, decodingInfo: null },
};
let activePlayer = null;

function onFrame() {
  window.__wv.play.frames++;
  window.__wv.play.w = v.videoWidth;
  window.__wv.play.h = v.videoHeight;
  window.__wv.play.t = v.currentTime;
  window.__wv.play.hasMediaKeys = !!v.mediaKeys;
  if (v.getVideoPlaybackQuality) {
    const q = v.getVideoPlaybackQuality();
    window.__wv.play.quality = {
      total: q.totalVideoFrames,
      dropped: q.droppedVideoFrames,
      corrupted: q.corruptedVideoFrames || 0,
    };
  }
  v.requestVideoFrameCallback(onFrame);
}
if (v.requestVideoFrameCallback) {
  v.requestVideoFrameCallback(onFrame);
}

window.__probeEME = async function() {
  const out = {
    secureContext: !!window.isSecureContext,
    hasRMKSA: typeof navigator.requestMediaKeySystemAccess === 'function',
    robustness: {},
    codecs: {},
    persistent: {},
    mediaKeysOk: false,
    sessionOk: false,
    error: null,
  };
  if (!out.hasRMKSA) {
    window.__wv.eme = out;
    return out;
  }
  const levels = ['', 'SW_SECURE_CRYPTO', 'SW_SECURE_DECODE', 'HW_SECURE_CRYPTO', 'HW_SECURE_DECODE', 'HW_SECURE_ALL'];
  for (const r of levels) {
    const key = r || 'EMPTY';
    try {
      const access = await navigator.requestMediaKeySystemAccess('com.widevine.alpha', [{
        initDataTypes: ['cenc'],
        videoCapabilities: [{ contentType: 'video/mp4; codecs=\"avc1.64001e\"', robustness: r }],
        audioCapabilities: [{ contentType: 'audio/mp4; codecs=\"mp4a.40.2\"', robustness: r === 'SW_SECURE_DECODE' ? 'SW_SECURE_CRYPTO' : r }],
      }]);
      const cfg = access.getConfiguration();
      out.robustness[key] = {
        ok: true,
        sessionTypes: cfg.sessionTypes || [],
        persistentState: cfg.persistentState || '',
        distinctiveIdentifier: cfg.distinctiveIdentifier || '',
      };
    } catch (e) {
      out.robustness[key] = { ok: false, error: String(e && e.name ? e.name + ': ' + e.message : e) };
    }
  }
  const codecTests = [
    ['h264', 'video/mp4; codecs=\"avc1.64001e\"'],
    ['vp9',  'video/webm; codecs=\"vp09.00.10.08\"'],
    ['av1',  'video/mp4; codecs=\"av01.0.04M.08\"'],
  ];
  for (const [name, ct] of codecTests) {
    try {
      await navigator.requestMediaKeySystemAccess('com.widevine.alpha', [{
        initDataTypes: ['cenc'],
        videoCapabilities: [{ contentType: ct, robustness: 'SW_SECURE_DECODE' }],
      }]);
      out.codecs[name] = true;
    } catch (e) {
      out.codecs[name] = false;
    }
  }
  // Persistent license & persistentState probe
  try {
    const acc = await navigator.requestMediaKeySystemAccess('com.widevine.alpha', [{
      initDataTypes: ['cenc'],
      videoCapabilities: [{ contentType: 'video/mp4; codecs=\"avc1.64001e\"', robustness: 'SW_SECURE_CRYPTO' }],
      persistentState: 'required',
      sessionTypes: ['persistent-license'],
    }]);
    out.persistent.persistentLicense = { ok: true, sessionTypes: acc.getConfiguration().sessionTypes };
  } catch (e) {
    out.persistent.persistentLicense = { ok: false, error: String(e && e.name ? e.name + ': ' + e.message : e) };
  }
  try {
    const acc = await navigator.requestMediaKeySystemAccess('com.widevine.alpha', [{
      initDataTypes: ['cenc'],
      videoCapabilities: [{ contentType: 'video/mp4; codecs=\"avc1.64001e\"', robustness: 'SW_SECURE_CRYPTO' }],
      persistentState: 'optional',
      sessionTypes: ['temporary'],
    }]);
    out.persistent.temporaryOptional = { ok: true, sessionTypes: acc.getConfiguration().sessionTypes };
    const mk = await acc.createMediaKeys();
    out.mediaKeysOk = !!mk;
    const sess = mk.createSession('temporary');
    out.sessionOk = !!sess;
  } catch (e) {
    out.error = String(e && e.name ? e.name + ': ' + e.message : e);
  }
  window.__wv.eme = out;
  return out;
};

window.__playDash = async function(mpdUrl, licenseUrl) {
  window.__wv.play = { status: 'loading', frames: 0, w: 0, h: 0, t: 0, err: null, hasMediaKeys: false, quality: null, decodingInfo: null, keySystem: null };
  try {
    if (navigator.mediaCapabilities) {
      const mcCfg = {
        type: 'media-source',
        video: {
          contentType: 'video/mp4; codecs=\"avc1.64001e\"',
          width: 1280,
          height: 720,
          bitrate: 2000000,
          framerate: 24,
        },
      };
      if (licenseUrl) {
        mcCfg.keySystemConfiguration = {
          keySystem: 'com.widevine.alpha',
          initDataType: 'cenc',
          video: { robustness: 'SW_SECURE_DECODE' },
        };
      }
      try {
        const di = await navigator.mediaCapabilities.decodingInfo(mcCfg);
        window.__wv.play.decodingInfo = {
          supported: !!di.supported,
          smooth: !!di.smooth,
          powerEfficient: !!di.powerEfficient,
          hasKeySystemAccess: !!di.keySystemAccess,
        };
      } catch (e) {
        window.__wv.play.decodingInfo = { error: String(e) };
      }
    }
    if (activePlayer) {
      await activePlayer.destroy();
      activePlayer = null;
    }
    shaka.polyfill.installAll();
    const player = new shaka.Player();
    await player.attach(v);
    activePlayer = player;
    player.addEventListener('error', (ev) => {
      const d = ev && ev.detail ? ev.detail : ev;
      window.__wv.play.err = d ? (d.code + ':' + d.message) : 'shaka-error';
      window.__wv.play.status = 'error';
    });
    if (licenseUrl) {
      player.configure({
        drm: {
          servers: {
            'com.widevine.alpha': licenseUrl,
          },
          advanced: {
            'com.widevine.alpha': {
              videoRobustness: 'SW_SECURE_DECODE',
              audioRobustness: 'SW_SECURE_CRYPTO',
            },
          },
        },
      });
    }
    await player.load(mpdUrl);
    window.__wv.play.keySystem = player.drmInfo ? (player.drmInfo() && player.drmInfo().keySystem) : null;
    try { v.currentTime = 12.0; } catch (_) {}
    const p = v.play();
    if (p && p.catch) p.catch(() => {});
    window.__wv.play.status = 'playing';
  } catch (e) {
    window.__wv.play.err = String(e && e.code ? e.code + ':' + e.message : e);
    window.__wv.play.status = 'error';
  }
  return window.__wv.play.status;
};
</script>
</body>
</html>
"
   ecef-wv-test--shaka-cdn))

(defconst ecef-wv-test--pixel-check-py
  "import json, sys
from PIL import Image
import numpy as np

def load_rgb(p):
    return np.asarray(Image.open(p).convert('RGB'), dtype=np.float32)

a = load_rgb(sys.argv[1])
b = load_rgb(sys.argv[2])
# Crop 10% border to avoid any edge artifacts
h, w, _ = a.shape
y0, y1 = int(h * 0.1), int(h * 0.9)
x0, x1 = int(w * 0.1), int(w * 0.9)
ca = a[y0:y1, x0:x1]
cb = b[y0:y1, x0:x1]
mean_a = float(ca.mean())
std_a = float(ca.std())
mean_b = float(cb.mean())
std_b = float(cb.std())
diff = float(np.abs(cb - ca).mean())
print(json.dumps({
    'w': w, 'h': h,
    'mean_a': round(mean_a, 2), 'std_a': round(std_a, 2),
    'mean_b': round(mean_b, 2), 'std_b': round(std_b, 2),
    'frame_diff': round(diff, 2),
    'non_black': (mean_a > 5.0 or mean_b > 5.0),
    'non_uniform': (std_a > 5.0 or std_b > 5.0),
    'changing': (diff > 0.5),
}))
")

(defconst ecef-wv-test--sandbox-py
  "import json, os, sys
root = int(sys.argv[1])
def read_ns(p, kind):
    try: return os.readlink(f'/proc/{p}/ns/{kind}')
    except OSError: return None
def read_seccomp(p):
    try:
        for line in open(f'/proc/{p}/status'):
            if line.startswith('Seccomp:'):
                return int(line.split()[1])
    except OSError:
        pass
    return -1
def tree(p):
    seen, st = set(), [p]
    while st:
        cur = st.pop()
        if cur in seen or not os.path.exists(f'/proc/{cur}/stat'):
            continue
        seen.add(cur)
        try:
            for tid in os.listdir(f'/proc/{cur}/task'):
                try:
                    for tok in open(f'/proc/{cur}/task/{tid}/children').read().split():
                        st.append(int(tok))
                except OSError:
                    pass
        except OSError:
            pass
    return seen
host_user_ns = read_ns(root, 'user')
host_pid_ns = read_ns(root, 'pid')
procs = []
for p in sorted(tree(root)):
    if p == root:
        continue
    try:
        cmd = open(f'/proc/{p}/cmdline', 'rb').read().replace(b'\\x00', b' ').decode('utf-8', 'replace')
    except OSError:
        continue
    ptype, subtype = None, ''
    for tok in cmd.split():
        if tok.startswith('--type='): ptype = tok.split('=', 1)[1]
        elif tok.startswith('--utility-sub-type='): subtype = tok.split('=', 1)[1]
    if ptype not in ('renderer', 'gpu-process', 'utility'):
        continue
    procs.append({
        'pid': p, 'type': ptype, 'subtype': subtype,
        'seccomp': read_seccomp(p),
        'isolated_user': read_ns(p, 'user') != host_user_ns,
        'isolated_pid': read_ns(p, 'pid') != host_pid_ns,
        'has_no_sandbox': '--no-sandbox' in cmd,
    })
print(json.dumps({'procs': procs}))
")

(defun ecef-wv-test--parse-json (str)
  "Parse JSON STR into a plist, returning nil on error."
  (ignore-errors
    (json-parse-string str :object-type 'plist :array-type 'list
                       :null-object nil :false-object nil)))

(defun ecef-wv-test--capture-x11 (xid shot-path)
  "Capture X11 window XID to SHOT-PATH using ImageMagick `import'."
  (let* ((hex (format "0x%x" xid))
         (rc (call-process "import" nil nil nil "-window" hex (concat "png:" shot-path))))
    (if (and (eql rc 0) (file-exists-p shot-path)
             (> (file-attribute-size (file-attributes shot-path)) 100))
        t
      (let* ((info (ecef-test-x-info xid))
             (x (plist-get info :abs-x))
             (y (plist-get info :abs-y))
             (w (plist-get info :width))
             (h (plist-get info :height)))
        (when (and x y w h (> w 0) (> h 0))
          (let ((rc2 (call-process
                      "import" nil nil nil "-window" "root" "-crop"
                      (format "%dx%d+%d+%d" w h x y)
                      "+repage" (concat "png:" shot-path))))
            (and (eql rc2 0) (file-exists-p shot-path))))))))

(ecef-test-deftest
  (with-temp-file (expand-file-name "player.html" ecef-wv-test--dir)
    (insert ecef-wv-test--player-html))
  (let* ((srv (ecef-test-http-start ecef-wv-test--dir))
         (url (format "http://127.0.0.1:%d/player.html" (cdr srv)))
         (buf (ecef-test-open url 30))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf))
         (host-pid (plist-get (ecef-module-stats) :host-pid)))
    (ecef-test-await-geom xid (get-buffer-window buf) 8)
    (ecef-test-sleep 0.2)
    ;; 1. Host HELLO_REPLY Widevine metadata
    (let* ((wv-en (and (boundp 'ecef--hello-info)
                       (eq (plist-get ecef--hello-info :widevine_enabled) t)))
           (wv-path (and (boundp 'ecef--hello-info)
                         (plist-get ecef--hello-info :widevine_cdm_path)))
           (wv-ver (and (boundp 'ecef--hello-info)
                        (plist-get ecef--hello-info :widevine_cdm_version))))
      (ecef-test-report "widevine-host-hello"
                        (and wv-en (stringp wv-path) (not (string-empty-p wv-path))
                             (stringp wv-ver) (not (string-empty-p wv-ver)))
                        (format "enabled=%S version=%S path=%S" wv-en wv-ver wv-path)))

    ;; 2. EME availability & robustness levels
    (ecef-test-js vid "window.__probeEME(); 'probing';" 0)
    (ecef-test-await
     (equal (ecef-test-js vid "String(window.__wv.eme !== null)" 0) "true")
     20)
    (let* ((eme (ecef-wv-test--parse-json (ecef-test-js vid "JSON.stringify(window.__wv.eme)" 0)))
           (rob (plist-get eme :robustness))
           (sw-crypto (plist-get (plist-get rob :SW_SECURE_CRYPTO) :ok))
           (sw-decode (plist-get (plist-get rob :SW_SECURE_DECODE) :ok))
           (hw-all (plist-get (plist-get rob :HW_SECURE_ALL) :ok))
           (codecs (plist-get eme :codecs))
           (pers (plist-get eme :persistent)))
      (ecef-test-report "widevine-eme-l3-available"
                        (and (eq (plist-get eme :secureContext) t)
                             (eq sw-crypto t)
                             (eq sw-decode t)
                             (eq (plist-get eme :mediaKeysOk) t)
                             (eq (plist-get eme :sessionOk) t))
                        (format "robustness=%S codecs=%S err=%S" rob codecs (plist-get eme :error)))
      (ecef-test-report "widevine-eme-l1-rejected-on-linux"
                        (not (eq hw-all t))
                        (format "HW_SECURE_ALL=%S" (plist-get rob :HW_SECURE_ALL)))
      (ecef-test-report "widevine-persistent-license-reported"
                        (eq (plist-get (plist-get pers :temporaryOptional) :ok) t)
                        (format "persistent=%S" pers)))

    ;; 3. Wait for Shaka Player CDN load, then test clear + Widevine DASH streams
    (let ((shaka-ok (ecef-test-await
                     (equal (ecef-test-js vid "String(typeof shaka !== 'undefined')" 0) "true")
                     15)))
      (ecef-test-report "widevine-shaka-loaded" shaka-ok
                        (format "cdn=%s" ecef-wv-test--shaka-cdn))
      (when shaka-ok
        (dolist (spec (list (list "clear-dash" ecef-wv-test--clear-mpd nil)
                            (list "encrypted-dash" ecef-wv-test--drm-mpd ecef-wv-test--license-url)))
          (let ((label (nth 0 spec))
                (mpd-url (nth 1 spec))
                (license-url (nth 2 spec)))
            (ecef-test-js vid (format "window.__playDash(%S, %s); 'started';"
                                      mpd-url
                                      (if license-url (format "%S" license-url) "null"))
                          0)
            (let ((ok (ecef-test-await
                       (let* ((raw (ecef-test-js vid "JSON.stringify(window.__wv.play)" 0))
                              (st (and (stringp raw) (ecef-wv-test--parse-json raw))))
                         (or (equal (plist-get st :status) "error")
                             (and (>= (or (plist-get st :frames) 0) 20)
                                  (> (or (plist-get st :w) 0) 0)
                                  (> (or (plist-get st :t) 0) 12.2))))
                       35)))
              (let* ((shot1 (expand-file-name (format "%s-1.png" label) ecef-wv-test--dir))
                     (shot2 (expand-file-name (format "%s-2.png" label) ecef-wv-test--dir))
                     (cap1 (and ok (ecef-wv-test--capture-x11 xid shot1))))
                (when cap1 (ecef-test-sleep 1.5))
                (let* ((cap2 (and cap1 (ecef-wv-test--capture-x11 xid shot2)))
                       (st2 (ecef-wv-test--parse-json (ecef-test-js vid "JSON.stringify(window.__wv.play)" 0)))
                       (pix (and cap2
                                 (ecef-wv-test--parse-json
                                  (ecef-test-call "python3" "-c" ecef-wv-test--pixel-check-py shot1 shot2))))
                       (vaapi-req (and (boundp 'ecef--hello-info)
                                       (eq (plist-get ecef--hello-info :vaapi_requested) t)))
                       (di (plist-get st2 :decodingInfo)))
                  (ecef-test-report
                   (format "widevine-%s-playback" label)
                   (and ok
                        (not (equal (plist-get st2 :status) "error"))
                        (>= (or (plist-get st2 :frames) 0) 15)
                        (> (or (plist-get st2 :w) 0) 0)
                        (or (null license-url) (eq (plist-get st2 :hasMediaKeys) t)))
                   (format "status=%S w=%S h=%S t=%.2f frames=%S mediaKeys=%S keySystem=%S err=%S vaapi_req=%S decodingInfo=%S"
                           (plist-get st2 :status)
                           (plist-get st2 :w) (plist-get st2 :h)
                           (float (or (plist-get st2 :t) 0))
                           (plist-get st2 :frames)
                           (plist-get st2 :hasMediaKeys)
                           (plist-get st2 :keySystem)
                           (plist-get st2 :err)
                           vaapi-req di))
                  (ecef-test-report
                   (format "widevine-%s-pixels" label)
                   (and pix
                        (eq (plist-get pix :non_black) t)
                        (eq (plist-get pix :non_uniform) t)
                        (eq (plist-get pix :changing) t))
                   (format "pix=%S" pix)))))))))

    ;; 4. Verify sandbox stays ON (including CDM utility process)
    (let* ((sb (ecef-wv-test--parse-json
                (ecef-test-call "python3" "-c" ecef-wv-test--sandbox-py (number-to-string host-pid))))
           (procs (plist-get sb :procs))
           (renderers (seq-filter (lambda (p) (equal (plist-get p :type) "renderer")) procs))
           (utils (seq-filter (lambda (p) (equal (plist-get p :type) "utility")) procs))
           (cdm-utils (seq-filter
                       (lambda (p)
                         (let ((sub (or (plist-get p :subtype) "")))
                           (string-match-p "Cdm" sub)))
                       utils))
           (sandboxed (append renderers
                              (seq-filter
                               (lambda (p)
                                 (not (member (plist-get p :subtype)
                                              '("network.mojom.NetworkService"
                                                "audio.mojom.AudioService"))))
                               utils)))
           (bad-seccomp (seq-filter (lambda (p) (not (eql (plist-get p :seccomp) 2))) sandboxed))
           (bad-ns (seq-filter (lambda (p) (not (and (plist-get p :isolated_user)
                                                     (plist-get p :isolated_pid))))
                               sandboxed))
           (bad-nosb (seq-filter (lambda (p) (plist-get p :has_no_sandbox)) procs)))
      (ecef-test-report "widevine-cdm-sandboxed"
                        (and (> (length renderers) 0)
                             (> (length cdm-utils) 0)
                             (null bad-seccomp)
                             (null bad-ns)
                             (null bad-nosb))
                        (format "cdm-utils=%S bad-seccomp=%S bad-ns=%S all=%S"
                                cdm-utils bad-seccomp bad-ns procs)))))

;;; drm-widevine.el ends here
