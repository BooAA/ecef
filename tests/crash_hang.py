#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Crash and hang detection helper for ecef test runs.

Subcommands:
  dump-stacks --out DIR --name NAME --pids PID [PID ...]
      Capture gdb (or eu-stack fallback) backtraces of live ecef/Emacs
      processes BEFORE they are killed on a test timeout.

  scan-crashes --out DIR --name NAME --start EPOCH [--pids PID ...]
               [--result FILE] [--stderr FILE] [--host-log FILE]
               [--allow-renderer-kill]
      Scan for silent crashes across Emacs, ecef-host, and ecef-helper
      (renderer, GPU, utility, zygote) via:
        1. Crashpad / Breakpad minidumps (*.dmp) under $OUT (and XDG dirs).
        2. Local core files and systemd coredumpctl (for Emacs, ecef-host,
           AND ecef-helper).
        3. Log scan of stderr and host.log for fatal signals, CHECK/FATAL
           failures, GPU process crashes, and unexpected renderer crashes.
      Appends `FAIL harness-...` lines to --result (and prints them) when
      crashes are detected.  Exits 0 if clean, 1 if any crash was found.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

# Process comm prefixes we capture backtraces for on timeout.
ECEF_COMM_PREFIXES = (
    "emacs",
    "ecef-host",
    "ecef-helper",
    "dummy-host",
)

# Fatal crash signatures that ALWAYS fail a test (even if the test intentionally
# SIGKILLs a host or renderer process for recovery testing).
ALWAYS_FATAL_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    (
        "fatal-signal",
        re.compile(
            r"Received signal (?:4|5|6|7|8|11)\b"
            r"|Segmentation fault"
            r"|Aborted \(core dumped\)"
            r"|Trace/breakpoint trap"
            r"|Bus error",
        ),
    ),
    (
        "chromium-fatal",
        re.compile(
            r"Check failed:"
            r"|\]FATAL:"
            r"|Fatal error\b",
        ),
    ),
    (
        "gpu-process-crash",
        re.compile(
            r"GPU process exited unexpectedly"
            r"|gpu process crashed"
            r"|The GPU process has crashed"
            r"|Utility process .* crashed",
            re.IGNORECASE,
        ),
    ),
]

# Renderer termination signatures: fail unless the test explicitly opts in
# (e.g. lifecycle.el / js-world.el which intentionally SIGKILL a renderer).
RENDERER_CRASH_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    (
        "renderer-terminated",
        re.compile(
            r"OnRenderProcessTerminated\b"
            r"|TS_PROCESS_CRASHED"
            r"|TS_ABNORMAL_TERMINATION"
            r"|TS_PROCESS_OOM"
            r"|render(?:er)? process (?:crashed|terminated unexpectedly)",
            re.IGNORECASE,
        ),
    ),
]


def _read_comm(pid: int) -> str:
    try:
        return Path(f"/proc/{pid}/comm").read_text(errors="replace").strip()
    except OSError:
        return ""


def _read_cmdline(pid: int) -> str:
    try:
        raw = Path(f"/proc/{pid}/cmdline").read_bytes()
        return raw.replace(b"\x00", b" ").decode("utf-8", errors="replace").strip()
    except OSError:
        return ""


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _is_ecef_process(comm: str, cmdline: str) -> bool:
    low_comm = comm.lower()
    if any(low_comm.startswith(p) for p in ECEF_COMM_PREFIXES):
        return True
    low_cmd = cmdline.lower()
    return any(tok in low_cmd for tok in ("ecef-host", "ecef-helper", "dummy-host"))


def _classify_process(comm: str, cmdline: str) -> str:
    m = re.search(r"--type=([a-zA-Z0-9_-]+)", cmdline)
    if m:
        return f"ecef-helper-{m.group(1)}"
    clean = re.sub(r"[^a-zA-Z0-9._-]+", "_", comm or "proc")
    return clean[:40] or "proc"


def _proc_diag_summary(pid: int) -> str:
    """Fallback /proc thread/wchan summary when ptrace is restricted."""
    lines: list[str] = []
    task_dir = Path(f"/proc/{pid}/task")
    if task_dir.is_dir():
        for tid_dir in sorted(task_dir.iterdir(), key=lambda p: p.name):
            if not tid_dir.name.isdigit():
                continue
            try:
                tcomm = (tid_dir / "comm").read_text(errors="replace").strip()
            except OSError:
                tcomm = "?"
            try:
                wchan = (tid_dir / "wchan").read_text(errors="replace").strip()
            except OSError:
                wchan = "?"
            lines.append(f"  TID {tid_dir.name} ({tcomm}) wchan={wchan}")
    return "\n".join(lines)


def _capture_live_stack(pid: int, out_file: Path, per_pid_timeout: float) -> bool:
    """Capture stack trace of a live PID via gdb, falling back to eu-stack."""
    comm = _read_comm(pid)
    cmdline = _read_cmdline(pid)
    header = f"# pid={pid} comm={comm} cmdline={cmdline}\n"

    tools: list[tuple[str, list[str]]] = []
    if shutil.which("gdb"):
        tools.append(
            (
                "gdb",
                [
                    "gdb",
                    "-nx",
                    "-batch",
                    "-ex",
                    "set pagination off",
                    "-ex",
                    "thread apply all bt",
                    "-p",
                    str(pid),
                ],
            )
        )
    if shutil.which("eu-stack"):
        tools.append(("eu-stack", ["eu-stack", "-p", str(pid)]))

    if not tools:
        diag = _proc_diag_summary(pid)
        out_file.write_text(header + "# neither gdb nor eu-stack is installed\n" + diag + "\n")
        return False

    last_err = ""
    for tool_name, cmd in tools:
        try:
            proc = subprocess.run(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=per_pid_timeout,
                check=False,
            )
            output = proc.stdout or ""
            # Require actual stack frames; gdb exits 0 even when ptrace is denied.
            if "#0 " in output or "TID " in output:
                out_file.write_text(f"{header}# tool={tool_name} rc={proc.returncode}\n{output}")
                return True
            last_err = f"{tool_name} rc={proc.returncode}: {output.strip()[:400]}"
        except subprocess.TimeoutExpired as exc:
            partial = ""
            if exc.stdout:
                partial = exc.stdout if isinstance(exc.stdout, str) else exc.stdout.decode("utf-8", errors="replace")
            last_err = f"{tool_name} timed out after {per_pid_timeout}s"
            if "#0 " in partial or "TID " in partial:
                out_file.write_text(f"{header}# tool={tool_name} TIMEOUT\n{partial}")
                return True
        except OSError as exc:
            last_err = f"{tool_name} error: {exc}"

    diag = _proc_diag_summary(pid)
    out_file.write_text(
        f"{header}# live stack capture failed: {last_err}\n"
        f"# /proc thread summary:\n{diag}\n"
    )
    return False


def cmd_dump_stacks(args: argparse.Namespace) -> int:
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    seen: set[int] = set()
    dumped: list[Path] = []
    for raw in args.pids:
        for tok in raw.split():
            if not tok.isdigit():
                continue
            pid = int(tok)
            if pid <= 1 or pid == os.getpid() or pid in seen:
                continue
            seen.add(pid)
            if not _pid_alive(pid):
                continue
            comm = _read_comm(pid)
            cmdline = _read_cmdline(pid)
            if not args.all_pids and not _is_ecef_process(comm, cmdline):
                continue
            role = _classify_process(comm, cmdline)
            out_file = out_dir / f"{args.name}-hang-{role}-{pid}.txt"
            ok = _capture_live_stack(pid, out_file, args.timeout)
            dumped.append(out_file)
            status = "ok" if ok else "failed"
            print(f"[crash-hang] hang stack ({status}): {out_file}", file=sys.stderr)

    return 0


def _try_symbolize_minidump(dmp: Path, out_txt: Path) -> None:
    """Best-effort minidump summary via minidump_stackwalk if installed."""
    sw = shutil.which("minidump_stackwalk")
    if not sw:
        return
    try:
        proc = subprocess.run(
            [sw, str(dmp)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=15,
            check=False,
        )
        if proc.stdout and proc.stdout.strip():
            out_txt.write_text(proc.stdout)
    except (OSError, subprocess.TimeoutExpired):
        pass


def _find_minidumps(search_dirs: list[Path]) -> list[Path]:
    found: list[Path] = []
    seen: set[Path] = set()
    for d in search_dirs:
        if not d.is_dir():
            continue
        for p in d.rglob("*.dmp"):
            if not p.is_file():
                continue
            try:
                rp = p.resolve()
            except OSError:
                rp = p
            if rp not in seen:
                seen.add(rp)
                found.append(p)
    return sorted(found)


def _scan_log_file(
    log_path: Path,
    allow_renderer_kill: bool,
) -> list[tuple[str, str]]:
    """Return list of (category, matched_line) crash findings in log_path."""
    findings: list[tuple[str, str]] = []
    if not log_path.is_file():
        return findings
    try:
        text = log_path.read_text(errors="replace")
    except OSError:
        return findings

    patterns = list(ALWAYS_FATAL_PATTERNS)
    if not allow_renderer_kill:
        patterns.extend(RENDERER_CRASH_PATTERNS)

    seen_cats: set[str] = set()
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        for cat, pat in patterns:
            if cat in seen_cats:
                continue
            if pat.search(stripped):
                seen_cats.add(cat)
                findings.append((cat, stripped[:200]))
    return findings


def _capture_core_bt(exe: str, core: Path, out_bt: Path) -> bool:
    if not shutil.which("gdb") or not core.is_file():
        return False
    cmd = ["gdb", "-nx", "-batch", "-ex", "bt", "-ex", "thread apply all bt"]
    if exe and os.path.isfile(exe) and os.access(exe, os.X_OK):
        cmd.extend([exe, str(core)])
    else:
        cmd.extend(["-c", str(core)])
    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=20,
            check=False,
        )
        if proc.stdout and proc.stdout.strip():
            out_bt.write_text(proc.stdout)
            return True
    except (OSError, subprocess.TimeoutExpired):
        pass
    return False


def cmd_scan_crashes(args: argparse.Namespace) -> int:
    out_dir = Path(args.out)
    result_path = Path(args.result) if args.result else None

    existing_result = ""
    if result_path and result_path.is_file():
        try:
            existing_result = result_path.read_text(errors="replace")
        except OSError:
            existing_result = ""

    failures: list[str] = []

    # 1. Minidump scan (*.dmp under $OUT and any extra dump dirs).
    search_dirs = [out_dir]
    for extra in args.dump_dir or []:
        if extra:
            search_dirs.append(Path(extra))
    for dmp in _find_minidumps(search_dirs):
        sym_txt = out_dir / f"{args.name}-minidump-{dmp.stem}.txt"
        _try_symbolize_minidump(dmp, sym_txt)
        extra_note = f" stack={sym_txt}" if sym_txt.is_file() else ""
        failures.append(f"FAIL harness-minidump file={dmp}{extra_note}")

    # 2. Check coredumpctl for any crashed PID (Emacs, ecef-host, OR ecef-helper).
    pid_set: set[int] = set()
    for raw in args.pids or []:
        for tok in raw.split():
            if tok.isdigit():
                pid_set.add(int(tok))

    if pid_set and shutil.which("coredumpctl") and args.start > 0:
        try:
            proc = subprocess.run(
                [
                    "coredumpctl",
                    "list",
                    f"--since=@{args.start}",
                    "--no-legend",
                    "--no-pager",
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=10,
                check=False,
            )
            crashed_pids: list[tuple[int, str]] = []
            for line in (proc.stdout or "").splitlines():
                parts = line.split()
                for idx, tok in enumerate(parts):
                    if re.match(r"^SIG[A-Z0-9]+$", tok) and idx >= 3 and parts[idx - 3].isdigit():
                        cpid = int(parts[idx - 3])
                        if cpid in pid_set:
                            crashed_pids.append((cpid, tok))
                        break
            for cpid, sig_name in crashed_pids:
                bt_path = out_dir / f"{args.name}-backtrace-{cpid}.txt"
                if f"pid={cpid} " in existing_result:
                    continue
                exe = ""
                try:
                    info = subprocess.run(
                        ["coredumpctl", "info", str(cpid), "--no-pager"],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL,
                        text=True,
                        timeout=5,
                        check=False,
                    )
                    m = re.search(r"^\s*Executable:\s*(.+)$", info.stdout or "", re.MULTILINE)
                    if m:
                        exe = m.group(1).strip()
                except (OSError, subprocess.TimeoutExpired):
                    pass
                tmp_core = out_dir / f"{args.name}-core-{cpid}"
                try:
                    dump = subprocess.run(
                        ["coredumpctl", "dump", str(cpid), "-o", str(tmp_core)],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        timeout=15,
                        check=False,
                    )
                    if dump.returncode == 0:
                        _capture_core_bt(exe, tmp_core, bt_path)
                except (OSError, subprocess.TimeoutExpired):
                    pass
                finally:
                    tmp_core.unlink(missing_ok=True)
                bt_note = f" backtrace={bt_path}" if bt_path.is_file() else ""
                failures.append(
                    f"FAIL harness-crash pid={cpid} sig={sig_name} exe={exe or 'unknown'}{bt_note}"
                )
        except (OSError, subprocess.TimeoutExpired):
            pass

    # 3. Log scan of stderr and host.log for silent subprocess crashes.
    log_files: list[Path] = []
    if args.stderr:
        log_files.append(Path(args.stderr))
    for hl in args.host_log or []:
        if hl:
            log_files.append(Path(hl))

    seen_log_keys: set[tuple[str, str]] = set()
    for lf in log_files:
        for cat, snippet in _scan_log_file(lf, args.allow_renderer_kill):
            key = (cat, str(lf))
            if key in seen_log_keys:
                continue
            seen_log_keys.add(key)
            failures.append(f"FAIL harness-subprocess-crash {cat}: {snippet} (see {lf})")

    if failures:
        if result_path:
            with result_path.open("a", encoding="utf-8") as fh:
                for line in failures:
                    if line not in existing_result:
                        fh.write(line + "\n")
        for line in failures:
            print(line, file=sys.stderr)
        return 1

    return 0


def cmd_exec_ptraceable(args: argparse.Namespace) -> int:
    """Opt into PR_SET_PTRACER_ANY (for yama/ptrace_scope=1) and exec the target."""
    try:
        import ctypes

        libc = ctypes.CDLL("libc.so.6")
        PR_SET_PTRACER = 0x59616D61
        PR_SET_PTRACER_ANY = ctypes.c_ulong(-1).value
        libc.prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0)
    except Exception:
        pass
    cmd = args.command
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        print("exec-ptraceable: missing command", file=sys.stderr)
        return 2
    os.execvp(cmd[0], cmd)
    return 127


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Crash & hang detector for ecef tests")
    sub = p.add_subparsers(dest="cmd", required=True)

    ep = sub.add_parser("exec-ptraceable", help="Set PR_SET_PTRACER_ANY and exec command")
    ep.add_argument("command", nargs=argparse.REMAINDER, help="Command to exec")
    ep.set_defaults(func=cmd_exec_ptraceable)

    ds = sub.add_parser("dump-stacks", help="Dump live backtraces before killing hung processes")
    ds.add_argument("--out", required=True, help="Output directory")
    ds.add_argument("--name", required=True, help="Test name prefix")
    ds.add_argument("--pids", nargs="+", required=True, help="Candidate PIDs (space-separated)")
    ds.add_argument("--timeout", type=float, default=5.0, help="Per-PID gdb/eu-stack timeout (s)")
    ds.add_argument(
        "--all-pids",
        action="store_true",
        help="Capture stacks for all listed PIDs regardless of comm name (for self-tests)",
    )
    ds.set_defaults(func=cmd_dump_stacks)

    sc = sub.add_parser("scan-crashes", help="Scan minidumps, core dumps, and logs for crashes")
    sc.add_argument("--out", required=True, help="Test output directory")
    sc.add_argument("--name", required=True, help="Test name prefix")
    sc.add_argument("--start", type=int, default=0, help="Test start epoch seconds")
    sc.add_argument("--pids", nargs="*", default=[], help="Tracked PIDs")
    sc.add_argument("--result", default="", help="Path to NAME.result file to append FAIL lines")
    sc.add_argument("--stderr", default="", help="Path to NAME.stderr")
    sc.add_argument("--host-log", action="append", default=[], help="Path to host.log (repeatable)")
    sc.add_argument("--dump-dir", action="append", default=[], help="Extra dir to scan for *.dmp")
    sc.add_argument(
        "--allow-renderer-kill",
        action="store_true",
        help="Allow expected renderer SIGKILL termination messages (still fails on SIGSEGV/minidump/FATAL)",
    )
    sc.set_defaults(func=cmd_scan_crashes)

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
