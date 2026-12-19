# Performance

`ecef` is benchmarked side-by-side against Google Chrome on a quiet machine, measuring efficiency by process-tree CPU% and GPU% and memory by proportional set size (PSS) so shared Chromium libraries are not double-counted.

## How we measure

Browser benchmarks are easy to skew with background compiles, thermal noise, or misleading memory counters. `ecef` follows four rules for every benchmark number we trust:

1. **Quiet-machine lock:** All benchmarks run through `scripts/perf-run.sh` with host `cpu_busy < 15%` (measured directly from `/proc/stat`, not `loadavg` alone) and zero concurrent test or build processes. Numbers taken under load are treated as informational only.
2. **Interleaved A/B runs:** Comparing two builds or `ecef` against Chrome always interleaves runs (`A, B, A, B, ...`, at least 5 pairs for latency/memory and 5–7 pairs for throughput suites) and checks both medians and Mann-Whitney U significance.
3. **CPU% and GPU%, not watts:** Efficiency is judged by process-tree CPU% (`/proc` `utime + stime`, where 100% = 1 core) and GPU% (Linux DRM `fdinfo` engine busy percentage). Wall/RAPL watt meters are not used because they are noisy and platform-dependent.
4. **PSS instead of RSS for memory:** Multi-process Chromium maps `libcef.so` read-only into `ecef-host` and every `ecef-helper` child (zygote, GPU, utility, renderers). Summing RSS double-counts identical `Shared_Clean` pages across processes. Memory is gated on quiet-machine total **PSS** (`pss_total_mb`) and per-view renderer **PSS** (`pss_web_per_view_mb` filtered to `ecef-helper --type=renderer`).

## Reference hardware

The numbers below were collected in quiet `v1.1.0` benchmark sessions (`cpu_busy_10s < 3%`, 0 concurrent test processes) on:

- CPU: AMD Threadripper PRO 3945WX (12C / 24T)
- GPU: AMD Radeon PRO WX 3200 (`radeonsi` Polaris 12 ACO, Mesa 26.1.6)
- OS: Debian testing, Linux `x86_64`, X11 Emacs
- Engine: self-built CEF `160.1.0+g2ac1e63+chromium-160.0.8195.19` / Chromium `160.0.8195.19` (`patch_set 908181726b996f81`, 9 patches incl. `cef-thinlto-optimize-max.patch` and `chromium-vaapi-linear-x11-import.patch`, proprietary codecs + VA-API)

## Standard browser benchmarks (`bench-std.py`)

7 quiet runs, medians (higher is better):

| Suite | `ecef` reparent (CEF 160) | `ecef` EXWM (CEF 160) | Google Chrome 159 | Reparent vs Chrome |
|---|---:|---:|---:|---:|
| Speedometer 3.1 (runs/min) | 21.22 | 20.94 | 22.98 | 92.3% (-7.7%) |
| MotionMark 1.3.2 (score) | 3860.6 | 3960.7 | 3612.9 | 106.9% (+6.9%) |
| JetStream 3.0 (score) | 649.0 | 647.4 | 614.5 | 105.6% (+5.6%) |

EXWM top-level mode tracks X11 reparent mode closely across all three suites (-1.3% Speedometer 3.1, +2.6% MotionMark 1.3.2, -0.2% JetStream 3.0). Enabling Chrome's `thinlto_optimize_max` (`-Wl,--lto-O2`) on `libcef.so` (ADR-014) together with the CEF 160 upgrade keeps `ecef` ahead of Chrome 159 on MotionMark 1.3.2 (+6.9%) and JetStream 3.0 (+5.6%), while Speedometer 3.1 sits at 92.3% of Chrome.

## Stripped `v1.0.0` vs `v1.1.0` A/B comparison (`bench.py`)

7 counterbalanced ABBA pairs (`v1.0.0` CEF 158 vs `v1.1.0` CEF 160, both stripped release tarballs extracted symmetrically to `/tmp` `tmpfs`, warm fontconfig, `cpu_busy_10s = 0.74%–0.84%`):

| Metric | `v1.0.0` (CEF 158) | `v1.1.0` (CEF 160) | Delta | MWU `p` |
|---|---:|---:|---:|---:|
| Total PSS, 5 views (`pss_total_mb`, MB) | 410.30 | 406.90 | -3.40 (-0.83%) | 0.0041 |
| Host-tree PSS (`pss_host_mb`, MB) | 256.95 | 252.91 | -4.04 (-1.57%) | 0.0111 |
| Cold startup, warm fontconfig (`startup_ms`, ms) | 620.0 | 598.7 | -21.3 (-3.44%) | 0.4557 |
| Warm first paint (`first_paint_ms`, ms) | 43.63 | 36.60 | -7.03 (-16.11%) | 0.3829 |
| Key-to-present p95 (`key_present_p95_ms`, ms) | 2.19 | 2.08 | -0.11 (-5.02%) | 0.2669 |
| Idle CPU (`idle_cpu_pct`, %) | 1.79% | 1.79% | +0.00 pp | 1.0000 |
| Scroll CPU (`scroll_cpu_pct`, %) | 6.65% | 6.65% | +0.00 pp | 0.8322 |
| Scroll rAF p95 (`scroll_raf_p95_ms`, ms) | 16.80 | 16.80 | +0.00 | 1.0000 |
| 720p video CPU (`video_cpu_pct`, %) | 11.14% | 11.14% | +0.00 pp | 0.9347 |
| 1080p60 H.264 video CPU (`video_h264_cpu_pct`, %) | 8.16% | 7.96% | -0.20 pp (-2.45%) | 0.2902 |
| Video dropped frames (`video_pdf_pct`, %) | 0.00% | 0.00% | +0.00 pp | 1.0000 |

With both bundles extracted symmetrically to the same filesystem (`tmpfs`), `v1.1.0` trims 5-view total PSS by `-3.40 MB` (`-0.83%`, `p = 0.0041`) and host-tree PSS by `-4.04 MB` (`-1.57%`, `p = 0.0111`), with idle, scroll, and video CPU unchanged.

## Latency, cadence, CPU, and memory (`bench.py`)

Single-view latency, cadence, and CPU medians for `ecef v1.1.0` alongside the Chrome 159 reference on the same hardware:

| Metric | `ecef` v1.1.0 | Chrome 159 | Notes |
|---|---:|---:|---|
| Cold startup, warm fontconfig (ms) | 591.2 | 1953.6 | Alloy runtime; first-ever launch on empty `fontconfig` adds ~1 s. |
| Warm first paint (ms, SLO <= 150) | 44.1 | 42.5 | Spare renderer + ThinLTO. |
| Page load wall, 400-card DOM (ms) | 41.7 | 50.9 | Local static benchmark fixture. |
| Key -> `keydown` p95 (ms, SLO <= 8) | 1.40 | 1.40 | Matches Chrome. |
| Key -> present p95 (ms) | 2.29 | 2.08 | Direct Aura/Ozone/Viz compositing. |
| Scroll -> present p95 (ms, SLO <= 34) | 1.95 | 1.83 | Direct Aura/Ozone/Viz compositing. |
| Scroll rAF p95 (ms, SLO <= 18.33) | 16.80 | 16.80 | 60 Hz cadence, 0 dropped frames (0.0%). |
| Hover -> present p95 (ms, SLO <= 34) | 15.59 | 18.62 | 0.0% dropped frames. |
| Video -> present p95 (ms) | 11.14 | 15.63 | Local 1080p60 H.264/VP9. |
| Video dropped frames (%, SLO <= 5) | 0.00% | 4.39% | Local 1080p60 H.264/VP9. |
| Scroll / Anim / 720p / 1080p60 H.264 CPU (%) | 6.42 / 3.98 / 11.34 / 7.96 | 7.42 / 4.38 / 11.35 / 8.36 | Quiet medians across all four workloads. |
| Idle CPU (`bench.py`, %) | 1.79% | 18.30% | Chrome runs background sync/metrics/update services omitted in Alloy mode. |
| Emacs main-loop max stall (ms, SLO <= 5) | 0.03 | — | Out-of-process engine keeps Emacs unblocked. |
| Browser-only PSS, 5 views (stripped, MB) | 373.0 | 397.8 | Measured via `smaps_rollup` (`340.7 MB` at 1 view). |

## GPU utilization and VA-API efficiency (`bench-power.py`)

3 quiet runs per mode at 1080p and 3840x2160, medians:

| Workload | `ecef` GPU% (VA-API) | `ecef` CPU% (VA-API) | `ecef` CPU% (SW decode) | VA-API CPU reduction |
|---|---:|---:|---:|---:|
| `scroll-1080p` (60 fps) | 18.3% | 7.1% | — | — |
| `scroll-4k` (60 fps) | 22.5% | 6.1% | — | — |
| `video-1080p` (60 fps) | 18.9% | 8.9% | 38.6% | 4.3x lower |
| `video-4k` (60 fps) | 39.2% | 11.5% | 100.7% | 8.8x lower |

Direct Aura/Ozone/Viz compositing sustains 60 fps at 4K with 0 dropped frames. Enabling VA-API hardware decode reduces browser CPU usage by 4.3x at 1080p and 8.8x at 4K compared to software decode (`11.5%` vs `100.7%`).

## Measured characteristics

- **First-launch cold startup:** On a completely empty `~/.cache/fontconfig`, Chromium's bundled `fontconfig` spends ~1 s indexing system fonts (total cold startup ~1.6 s). On launches 2+, cold startup is ~591 ms.
- **Speedometer 3.1 vs Chrome 159:** `ecef` leads Chrome 159 on MotionMark 1.3.2 (107.2%), JetStream 3.0 (103.7%), cold startup, idle CPU, and memory, and runs Speedometer 3.1 at 92.2% of Chrome (`21.15` vs `22.94`) due to `libcef.so`'s shared-library PIC/TLS boundary compared to Chrome's monolithic executable (see ADR-014).
- **Local vs live-stream video cadence:** Local quiet 1080p60 H.264/VP9 and 4K60 VA-API playback drop 0.00% of frames. Live adaptive-bitrate streams over the network reflect network and ABR switching variability on both `ecef` and Chrome.
