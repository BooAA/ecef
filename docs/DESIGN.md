# ecef Reference Manual

This manual documents how `ecef` works internally, why it is designed the way it is, and how to build, test, and measure it (also available inside Emacs via `C-h i m ecef-dev`). For installation and everyday use, see [README.md](../README.md) (or inside Emacs, `C-h i m ecef`). For coding-agent procedures, see [AGENTS.md](../AGENTS.md). For definitions of Emacs, display, and Chromium terms, see [glossary.md](glossary.md).

## Start here (read in order)

1. [how-it-works.md](how-it-works.md) — The five constraints behind `ecef`, how the processes fit together, and walkthroughs of opening a page, pressing a key, and watching video.
2. [architecture.md](architecture.md) — The Emacs dynamic module (`ecef-module.so`), `ecef-host` and `ecef-helper`, the Unix-socket IPC protocol, JavaScript worlds, and the Linux OS sandbox.
3. [embedding-and-rendering.md](embedding-and-rendering.md) — How Chromium draws directly into X11 child windows, EXWM top-level windows, and EWM Wayland surfaces, plus GPU-only enforcement, VA-API decode, and HiDPI scaling.
4. [input-and-focus.md](input-and-focus.md) — Normal vs. insert mode, XCB event filtering on X11, key interception and Escape precedence, and IME/XIM handling.
5. [lifecycle-and-resources.md](lifecycle-and-resources.md) — How hidden buffers match Chrome's background policy, the 10-condition freeze guard, memory reclamation, the spare renderer, and the watchdog.

## Reference

- [building.md](building.md) — Pinned CEF/Chromium build, GN flags, unified `Makefile`, `BUILD-MANIFEST` verification, reproducibility, and relocatable release packaging.
- [testing.md](testing.md) — Unit tests, protocol fuzzing, private GPU X11 and EWM Wayland harnesses, Tier-1/Tier-2 suites, sanitizers, and the four-phase release gate.
- [performance.md](performance.md) — Quiet-machine measurement rules (CPU%, GPU%, interleaved A/B, PSS vs. RSS), verified benchmark numbers against Google Chrome, and trade-offs.
- [patches.md](patches.md) — Each of the seven patches in `scripts/patches/`: root cause, rejected workarounds, Chrome comparison, verification, and drop conditions.
- [compatibility.md](compatibility.md) — Platform matrix, Web API coverage, media/DRM support, and explicit scope boundaries.
- [DECISIONS.md](DECISIONS.md) — Architecture decision records covering accepted designs and rejected approaches with evidence.
- [glossary.md](glossary.md) — Short definitions of Emacs, X11/Wayland, and Chromium terms.
