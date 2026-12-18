# Changelog

All notable changes to `ecef` are documented in this file.

**Engine upgrade policy:** Every CEF / Chromium version bump or patch-set update gets its own entry here recording the exact `CEF <x> / Chromium <y>, patch_set <z>` versions along with any security-relevant Chromium CVE/advisory notes.

---

## [1.0.0] — 2026-12-18

### Engine
- **CEF `158.0.7+g8900448+chromium-158.0.8127.108` / Chromium `158.0.8127.108`**, `patch_set 6b7e76adae4c194c`
- Built with `proprietary_codecs=true`, `ffmpeg_branding="Chrome"`, ThinLTO max optimization (`-Wl,--lto-O2`), VA-API hardware video decode (`AcceleratedVideoDecodeLinuxGL`), and Chromium's OS sandbox enabled by default (`Seccomp: 2` + user/PID namespaces on renderers and sandboxed utilities).
- Seven minimal patches in `scripts/patches/`: `cef-audible-state.patch`, `cef-autoplay-policy.patch`, `cef-native-browser-apis.patch`, `cef-x11-window-destroy-order.patch`, `cef-thinlto-optimize-max.patch`, `chromium-angle-glx-window-check.patch`, `chromium-x11-window-click-isolation.patch`.

### Highlights
- Out-of-process CEF 158 browser host (`ecef-host` + `ecef-helper`) paired with pure C11 dynamic module (`ecef-module.so`) and `ecef-page-mode` Lisp UI.
- Full support across all four platform targets: X11 embedded (no-toolkit/Lucid/GTK, including Xwayland), EWM + `pwayl`, EWM + PGTK, and EXWM.
- Chrome-matching hidden-tab policy (stop painting + background throttling, playing media/WebRTC/capture exempt, 5-minute freeze for silent idle views).
- Default `SpareRendererForSitePerProcess` enabled (`66.0 -> 45.0 ms` warm first paint for `+5.5 MB` PSS) and upstream `MemoryPurgeInBackground` (1–4 min).
- Opt-in Widevine L3 DRM support (`make fetch-widevine` / `make WIDEVINE=1` and per-user auto-detection; never bundled).
- Unified `Makefile` for both developer from-source builds (`BUILD-MANIFEST` parity verification) and relocatable prebuilt release tarballs (`make dist`).
