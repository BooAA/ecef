# Performance

`ecef` is benchmarked side-by-side against Google Chrome on a quiet machine, measuring efficiency by process-tree CPU% and GPU% and memory by proportional set size (PSS) so shared Chromium libraries are not double-counted.

## How we measure

Browser benchmarks are easy to skew with background compiles, thermal noise, or misleading memory counters. `ecef` follows four rules for every benchmark number we trust:

1. **Quiet-machine lock:** All benchmarks run through `scripts/perf-run.sh` with host `cpu_busy < 15%` (measured directly from `/proc/stat`, not `loadavg` alone) and zero concurrent test or build processes. Numbers taken under load are treated as informational only.
2. **Interleaved A/B runs:** Comparing two builds or `ecef` against Chrome always interleaves runs (`A, B, A, B, ...`, at least 5 pairs for latency/memory and 5–7 pairs for throughput suites) and checks both medians and Mann-Whitney U significance.
3. **CPU% and GPU%, not watts:** Efficiency is judged by process-tree CPU% (`/proc` `utime + stime`, where 100% = 1 core) and GPU% (Linux DRM `fdinfo` engine busy percentage). Wall/RAPL watt meters are not used because they are noisy and platform-dependent.
4. **PSS instead of RSS for memory:** Multi-process Chromium maps `libcef.so` (~274 MiB `PT_LOAD`) read-only into `ecef-host` and every `ecef-helper` child (zygote, GPU, utility, renderers). Summing RSS double-counts identical `Shared_Clean` pages across processes. Memory is gated on quiet-machine total **PSS** (`pss_total_mb`) and per-view renderer **PSS** (`pss_web_per_view_mb` filtered to `ecef-helper --type=renderer`).

## Reference hardware

The numbers below were collected back-to-back in one quiet `performance` gate session (`cpu_busy_10s = 2.91%`, 0 concurrent test processes) on:

- CPU: AMD Threadripper PRO 3945WX (12C / 24T)
- GPU: AMD Radeon PRO WX 3200 (`radeonsi` Polaris 12 ACO, Mesa 26.1.6)
- OS: Debian testing, Linux `x86_64`, no-toolkit X11 Emacs
- Engine: self-built CEF `158.0.7+g8900448+chromium-158.0.8127.108` (`patch_set 6b7e76adae4c194c`, 7 patches incl. `cef-thinlto-optimize-max.patch`, proprietary codecs + VA-API)

## Standard browser benchmarks (`bench-std.py`)

5 quiet runs, medians, reparent mode (higher is better):

| Suite | `ecef` (CEF 158) | Google Chrome 159 | `ecef` vs Chrome |
|---|---:|---:|---:|
| Speedometer 3.1 (runs/min) | 20.45 | 22.91 | -10.7% (89.3%) |
| MotionMark 1.3.2 (score) | 3476.8 | 3657.8 | -4.9% (95.1%) |
| JetStream 3.0 (score) | 632.57 | 627.71 | +0.8% |

Enabling Chrome's `thinlto_optimize_max` (`-Wl,--lto-O2`) on `libcef.so` (ADR-014) lifted Speedometer 3.1 by +19.8%, MotionMark 1.3.2 by +31.8%, and JetStream 3.0 by +2.6%, while cutting scroll/animation/720p-video CPU by 10–16% and 1-view/5-view PSS by ~9–10 MB.

## Latency, cadence, CPU, and memory (`bench.py` and `bench-chrome.py`)

### Single-view latency, CPU, and cadence (`bench.py`, 5 runs, medians)

| Metric | `ecef` | Chrome 159 | Notes |
|---|---:|---:|---|
| Cold startup, warm fontconfig (ms) | 593.1 | 1953.6 | -69.6% vs Chrome (Alloy runtime; first-ever launch on empty `fontconfig` adds ~1 s). |
| Warm first paint (`bench-chrome.py`, ms, SLO <= 150) | 40.9 | 42.5 | -3.8% vs Chrome (spare renderer + ThinLTO; `bench.py` single-view probe measures 36.44 ms). |
| Page load wall, 400-card DOM (ms) | 46.8 | 50.9 | -8.1% vs Chrome. |
| Key -> `keydown` p95 (ms, SLO <= 8) | 1.40 | 1.40 | Same as Chrome. |
| Key -> present p95 (ms) | 2.23 | 2.08 | Direct Aura/Ozone/Viz compositing. |
| Scroll -> present p95 (ms, SLO <= 34) | 1.96 | 1.83 | Direct Aura/Ozone/Viz compositing. |
| Scroll rAF p95 (ms, SLO <= 18.33) | 16.80 | 16.80 | 60 Hz cadence, 0 dropped frames (0.0%). |
| Hover -> present p95 (ms, SLO <= 34) | 15.70 | 18.62 | -15.7% vs Chrome; 0.0% dropped frames. |
| Video -> present p95 (ms) | 10.96 | 15.63 | -29.9% vs Chrome. |
| Video dropped frames (%, SLO <= 5) | 0.00% | 4.39% | Local 1080p60 H.264/VP9. |
| Scroll / Anim / 720p / 1080p60 H.264 CPU (%) | 6.42 / 3.98 / 11.15 / 8.16 | 7.42 / 4.38 / 11.35 / 8.36 | Lower CPU across all four workloads. |
| Idle CPU (`bench.py` / `bench-chrome.py`, %) | 1.99 / 1.16 | 18.31 | Chrome runs background sync/metrics/update services omitted in Alloy mode. |
| Emacs main-loop max stall (ms, SLO <= 5) | 0.03 | — | Out-of-process engine keeps Emacs unblocked. |
| Browser-only PSS (5 views vs Chrome 1 view, MiB) | 362.0 (379.6 MB) | 379.4 (397.8 MB) | Measured via `smaps_rollup`. |
| PSS per extra tab (`bench-chrome.py`, MiB) | 12.85 | 14.33 | -10.3% vs Chrome. |

### Multi-tab scorecard (`bench-chrome.py`, 3 runs, medians)

| Metric | Target | `ecef` Reparent | `ecef` EXWM | Chrome 159 |
|---|---|---:|---:|---:|
| Key -> `keydown` p95 | <= 8 ms; <= Chrome | 1.40 ms | 1.40 ms | 1.40 ms |
| Key -> `keydown` e2e p95 | reference | 3.93 ms | 3.91 ms | 4.02 ms |
| Scroll long frames (> 34 ms) | 0 | 0 | 0 | 0 |
| Idle CPU, 5 tabs (all procs) | <= 0.5%; <= Chrome | 0.17% | 0.17% | 12.56% |
| 1080p60 video CPU (all procs) | <= Chrome | 10.25% | 10.25% | 9.75% |
| PSS per extra page (1 -> 5 tabs) | <= 1.1x Chrome | 14.17 MiB | 13.25 MiB | 14.25 MiB |
| Total PSS (1 -> 5 tabs) | reference | 423.9 -> 480.6 MiB | 430.2 -> 483.2 MiB | 468.4 -> 525.5 MiB |

With persisted `fontconfig` `cache-12` (launches 2+), browser-only PSS in `bench.py` settles at 351.1 MB (1 view) and 389.7 MB (5 views), roughly 45 MiB below Chrome 159 at 5 tabs.

## GPU utilization and VA-API efficiency (`bench-power.py`)

3 runs at 3840x2160, medians:

| Workload | `ecef` GPU% (VA-API) | `ecef` CPU% (VA-API) | `ecef` CPU% (SW decode) | VA-API CPU reduction |
|---|---:|---:|---:|---:|
| `scroll-1080p` (60 fps) | 3.9% | 9.5% | — | — |
| `scroll-4k` (60 fps) | 14.4% | 8.3% | — | — |
| `video-1080p` (60 fps) | 4.4% | 10.7% | 40.4% | 3.8x lower |
| `video-4k` (60 fps) | 17.6% | 13.1% | 101.2% | 7.7x lower |

Direct Aura/Ozone/Viz compositing keeps 1080p GPU utilization around 4% and 4K GPU utilization under 18%. Enabling VA-API hardware decode cuts video CPU usage by 3.8x at 1080p and 7.7x at 4K compared to software decode.

## Trade-offs and known gaps

- **First-launch cold startup:** On a completely empty `~/.cache/fontconfig`, Chromium's bundled `fontconfig` spends ~1 s indexing system fonts (total cold startup ~1.63 s, similar to Chrome's 1.88 s). On launches 2+, cold startup is 574–645 ms.
- **Speedometer 3.1 / MotionMark vs Chrome 159:** `ecef` beats Chrome 159 on JetStream 3.0 (+0.8%), warm first paint (`40.9 ms` vs `42.5 ms`), cold startup (3.3x faster), all four active CPU workloads, and memory, while trailing Chrome by 10.7% on Speedometer 3.1 and 4.9% on MotionMark due to `libcef.so`'s shared-library PIC/TLS boundary (further TLS tuning is deferred to v1.1; see ADR-014).
- **Live YouTube ABR variability & Xwayland pacing (tracked for v1.1):** Local quiet 1080p60 H.264/VP9 drops 0.0% of frames (vs Chrome 4.39%) and `video-pixels` passes cleanly. On headless `GpuX+xfwm4` live YouTube, standalone Chrome 159 drops 3.65% median (4.32% max), and `ecef`'s rAF sits at 57.0–57.9 Hz vs Chrome's 59.5 Hz (~1 pp higher live-video drops, 0 glitches > 34 ms, 0.5% CPU); Xwayland pacing is tracked for v1.1 investigation.
