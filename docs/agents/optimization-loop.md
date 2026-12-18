# Optimization Loop Procedure

Terse operational protocol for measuring, prototyping, validating, and merging performance or resource optimizations in `ecef`.

---

## 1. Measurement Protocol (Mandatory)

1. **Lock:** Run all measurements via `scripts/perf-run.sh` (`flock "${ECEF_PERF_LOCK:-/tmp/ecef-perf.lock}"`). Never start local builds or GPU tests while the lock is held.
2. **Quiet gate:** Verify host `cpu_busy < 15%` from `/proc/stat` over 10 s and 0 concurrent test/build processes. `loadavg` alone is invalid. Record `cpu_busy` and `loadavg` with every result. Numbers taken under load are informational only.
3. **Efficiency metrics:**
   - **CPU%:** Process-tree `/proc` `utime + stime` (100% = 1 core).
   - **GPU%:** Linux DRM `fdinfo` engine busy percentage (`bench/bench-power.py`).
   - **Never** use power-in-watts / RAPL as a metric.
4. **Memory metrics:** Gate on quiet-machine total **PSS** (`pss_total_mb`) and per-view renderer **PSS** (`pss_web_per_view_mb`, filtered to `ecef-helper --type=renderer`). Never gate on summed RSS (double-counts `libcef.so` `Shared_Clean`).
5. **Interleaved A/B:** Always run `A, B, A, B, ...` in one quiet session:
   - `bench/bench.py`: >= 5 interleaved pairs.
   - `bench/bench-std.py` (Speedometer 3.1 / MotionMark / JetStream 3): 5–7 interleaved pairs.
   - `bench/bench-chrome.py` / `bench/bench-power.py`: >= 3 runs per config.
   - Evaluate medians + Mann-Whitney U (`p < 0.05` and delta > 5% noise floor).
6. **Fontconfig cache hygiene:** Preserve `$XDG_CACHE_HOME/fontconfig` across runs while keeping `cef-profile` fresh per run so cold-startup measurements reflect steady-state launches 2+ rather than the one-time ~1 s `cache-12` scan.

---

## 2. Iteration Procedure

1. **Profile baseline (quiet):** Capture baseline `bench.py`, `bench-std.py`, `bench-power.py`, and `--trace-startup` / `smaps_rollup` under `ECEF_PERF_LOCK`.
2. **Hypothesize & rank:** Identify top bottlenecks by measured cost (CPU%, GPU%, latency ms, PSS MB). Check [docs/DECISIONS.md](../DECISIONS.md) first — do not re-test already-rejected ideas without new evidence.
3. **Implement on a separate branch:** One hypothesis per branch. Add unit/E2E regression tests and inline `WHY` comments.
4. **Verify correctness:** Run `make lint`, `make test`, and relevant GPU E2E suites (plus sanitizers if C/C++ touched).
5. **Quiet interleaved A/B:** Compare branch vs `main` under `ECEF_PERF_LOCK`.
6. **Merge or reject:**
   - **Merge** only if: full gate stays green AND interleaved A/B shows a statistically clear win (or a clear code simplification with zero regression).
   - **Reject** otherwise: drop the branch and record the hypothesis, exact A/B numbers, and root cause in [docs/DECISIONS.md](../DECISIONS.md).
7. **Stopping rule:** Stop iterating when remaining candidates fall within measurement noise or fail cost/complexity trade-offs.

---

## 3. Active Optimization Baseline (Do Not Regress)

Key optimizations already shipped in `ecef`:
- **Out-of-process GPU/Network/Zygote** (`ecef-helper`) + official PGO CEF 158 + VA-API (`AcceleratedVideoDecodeLinuxGL`, zero-copy `NV12` on Wayland).
- **Default `SpareRendererForSitePerProcess`:** `-31.8%` warm first paint (`66.0 -> 45.0 ms`) for `+5.45 MB` PSS and `0.00%` idle CPU.
- **Upstream `MemoryPurgeInBackground` (1–4 min)** + 5-min CDP freeze + 500 ms debounced `malloc_trim(0)` on view close.
- **`--disable-component-extensions-with-background-pages`:** avoids idle extension renderer at startup while keeping PDFium lazy.
- **IPC fast paths:** dedicated `epoll` thread (`kMaxBatchFrames = 256`), priority `PING`/`PONG` lane, essential reserve (256 KiB), lazy `CefWriteJSON` in `Ipc::sendCoalescedDict`, `memcpy`+`memchr` NUL sanitization in `ecef-module.c`, `ecef_buf_maybe_shrink` (256 KiB idle cap).
- **Host/Lisp fast paths:** lock-free atomic UA bypass in `OnBeforeResourceLoad`, 50 ms throttled + hidden-deferred top-level title updates, cached `X11Embed` outer-window event masks, cached `ecef--mode-line` (11-slot vector), cached insert-mode clipboard sync, amortized O(1) `ecef--log-event`, lazy world-1 script injection.

## 4. Known Rejected Approaches (Summary — Full Evidence in `docs/DECISIONS.md`)

- `mallopt(M_ARENA_MAX)` / `MALLOC_ARENA_MAX`: noise-level PSS delta (`-0.36` to `-0.84 MiB`), contention risk.
- PartitionAlloc-Everywhere (`use_partition_alloc_as_malloc=true`, even with 293-symbol version script + `-Wl,-Bsymbolic-functions`): regressed MotionMark `-5.9%`, JetStream `-4.4%`, Speedometer `-3.4%`, cold startup `+5.3%`, warm first paint `+20.2%`, 720p video CPU `+8.8%` for only `-2.1 MB` PSS; root cause is `PA_CONFIG_THREAD_LOCAL_TLS() == 0` on Linux `x86_64`.
- Aggressive 10–15 s `MemoryPurgeInBackground`: cache thrashing on short buffer switches.
- Eager `ecef-host` spawn at `(require 'ecef)`: permanent ~351 MB PSS in non-browser Emacs sessions for <= 55 ms overlap.
- `--disable-smooth-scrolling`: degraded scroll feel with zero cadence gain.
