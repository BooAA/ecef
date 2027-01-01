#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Automatic CPU-only task sharding and cached incremental builds across remote build hosts.

Usage:
  ECEF_REMOTE_HOSTS="host1 host2 host3 host4" python3 scripts/remote-shard.py \\
      --tasks lint,ctest,asan-build,tsan-build,fuzz-proto,fuzz-wayland,fuzz-ipc,ihd-contract

When ECEF_REMOTE_HOSTS (or --hosts) is empty, tasks run locally.
Remote workspaces keep build/, build-asan/, and build-tsan/ across runs so
incremental CMake/Ninja builds only recompile modified translation units.

Each remote task runs detached (tmux session `ecef-shard-<task>-...', or
setsid without tmux) with its log and exit status in
<remote-dir>/jobs/<name>/, so it survives ssh disconnects; this script
polls the job, streams its log, and removes the job directory when done.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

PROJ_DIR = Path(__file__).resolve().parent.parent

# Estimated relative weights (seconds) for greedy longest-processing-time sharding.
TASK_WEIGHTS: dict[str, int] = {
    "fuzz-proto": 600,
    "fuzz-wayland": 600,
    "fuzz-ipc": 600,
    "dist": 120,
    "ceftests-build": 120,
    "tsan-build": 100,
    "asan-build": 95,
    "lint": 80,
    "ctest": 30,
    "fuzz-replay": 25,
    "ihd-contract": 5,
}

DEFAULT_TASKS = (
    "lint",
    "ctest",
    "fuzz-replay",
    "ihd-contract",
)

ALL_TASKS = tuple(TASK_WEIGHTS.keys())

RSYNC_EXCLUDES = (
    ".git/",
    "build/",
    "build-*/",
    "deps/",
    "*.elc",
    "__pycache__/",
    ".pytest_cache/",
)


def parse_hosts(raw: str) -> list[str]:
    """Parse space- or comma-separated SSH host aliases, preserving order and uniqueness."""
    seen: set[str] = set()
    out: list[str] = []
    for tok in re.split(r"[\s,]+", raw.strip()):
        if tok and tok not in seen:
            seen.add(tok)
            out.append(tok)
    return out


def parse_tasks(raw: str) -> list[str]:
    """Parse comma- or space-separated task names and validate against ALL_TASKS."""
    tasks: list[str] = []
    seen: set[str] = set()
    for tok in re.split(r"[\s,]+", raw.strip()):
        if not tok:
            continue
        if tok not in TASK_WEIGHTS:
            raise ValueError(f"unknown task {tok!r}; valid tasks: {', '.join(ALL_TASKS)}")
        if tok not in seen:
            seen.add(tok)
            tasks.append(tok)
    return tasks


def assign_tasks(tasks: list[str], hosts: list[str], weights: dict[str, int] | None = None) -> dict[str, list[str]]:
    """Assign tasks across hosts using greedy longest-processing-time (LPT) balancing."""
    if not hosts:
        return {"local": list(tasks)}
    wmap = weights or TASK_WEIGHTS
    ordered = sorted(tasks, key=lambda t: (-wmap.get(t, 30), t))
    buckets: dict[str, list[str]] = {h: [] for h in hosts}
    loads: dict[str, int] = {h: 0 for h in hosts}
    for task in ordered:
        target = min(hosts, key=lambda h: (loads[h], len(buckets[h]), hosts.index(h)))
        buckets[target].append(task)
        loads[target] += wmap.get(task, 30)
    return buckets


# Tasks that compile ecef against CEF and therefore need CEF_ROOT remotely.
CEF_TASKS = frozenset({"ctest", "asan-build", "tsan-build", "ceftests-build", "dist"})


def task_command(task: str, *, fuzz_time: int = 60, cef_root: str = "", dist_out: str = "", remote: bool = False) -> str:
    """Return the shell command to execute `task` inside the repo root."""
    cef_env = f"CEF_ROOT={shlex.quote(cef_root)} " if cef_root else ""
    if task == "lint":
        if remote:
            # Remote synced trees exclude .git/ (and local .git/info/public-denylist),
            # so run check-public.sh --dir instead of --tree remotely and run
            # check-public.sh --tree locally in main().
            return "make lint CHECK_PUBLIC_ARGS='--dir .'"
        return "make lint"
    if task == "ctest":
        # Exclude desktop-portal D-Bus test on headless build hosts without a session bus.
        return f"{cef_env}make && ctest --test-dir build --output-on-failure -j4 -E ecef-desktop-portal-test"
    if task == "asan-build":
        return (
            f"{cef_env}cmake -S . -B build-asan -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo "
            "-DECEF_SANITIZE=address,undefined && cmake --build build-asan && "
            "ctest --test-dir build-asan --output-on-failure -j4 -E 'ecef-desktop-portal-test|ecef-install-test'"
        )
    if task == "tsan-build":
        return (
            f"{cef_env}cmake -S . -B build-tsan -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo "
            "-DECEF_SANITIZE=thread && cmake --build build-tsan && "
            "ctest --test-dir build-tsan --output-on-failure -j4 -E 'ecef-desktop-portal-test|ecef-install-test'"
        )
    if task == "fuzz-proto":
        return f"bash tests/run-fuzz.sh --target proto --time {int(fuzz_time)}"
    if task == "fuzz-wayland":
        return f"bash tests/run-fuzz.sh --target wayland-wire --time {int(fuzz_time)}"
    if task == "fuzz-ipc":
        return f"bash tests/run-fuzz.sh --target ipc --time {int(fuzz_time)}"
    if task == "fuzz-replay":
        return "bash tests/run-fuzz.sh --replay --short-time 5"
    if task == "ihd-contract":
        return "python3 tests/vaapi/ihd_contract_test.py"
    if task == "ceftests-build":
        return f"{cef_env}bash scripts/run-ceftests.sh --build-only"
    if task == "dist":
        out_arg = f" DIST_OUT={shlex.quote(dist_out)}" if dist_out else ""
        return f"{cef_env}make dist{out_arg}"
    raise ValueError(f"unsupported task: {task!r}")


def probe_host(host: str, timeout: int = 8) -> tuple[str, int | None]:
    """Return (host, nproc) if reachable via BatchMode SSH, else (host, None)."""
    try:
        r = subprocess.run(
            ["ssh", "-o", "BatchMode=yes", "-o", f"ConnectTimeout={timeout}", host, "nproc"],
            capture_output=True, text=True, timeout=timeout + 4, stdin=subprocess.DEVNULL,
        )
        if r.returncode == 0 and r.stdout.strip().isdigit():
            return host, int(r.stdout.strip())
    except (subprocess.SubprocessError, OSError):
        pass
    return host, None


def _remote_shell_path(path: str) -> str:
    """Quote a remote path for bash while allowing leading '~/' home expansion."""
    if path == "~":
        return '"$HOME"'
    if path.startswith("~/"):
        return '"$HOME"/' + shlex.quote(path[2:])
    return shlex.quote(path)


def _rsync_remote_path(path: str) -> str:
    """Return PATH for an rsync `host:PATH' destination.

    WHY: rsync >= 3.2.4 protects remote arguments from the shell, so a
    leading `~/' is not expanded and creates a directory literally named
    `~'.  Relative rsync paths are resolved against the remote home."""
    if path == "~":
        return "."
    if path.startswith("~/"):
        return path[2:]
    return path


def sync_source_to_host(host: str, src_dir: Path, remote_dir: str, timeout: int = 60) -> tuple[int, float, str]:
    """Rsync source tree into `<remote_dir>/src` while preserving cached build dirs."""
    t0 = time.monotonic()
    remote_src = f"{remote_dir.rstrip('/')}/src"
    try:
        mk = subprocess.run(
            ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host, f"mkdir -p {_remote_shell_path(remote_src)}"],
            capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL,
        )
        if mk.returncode != 0:
            return mk.returncode, round(time.monotonic() - t0, 2), mk.stderr.strip()
        cmd = ["rsync", "-az", "--delete", f"--timeout={timeout}", "-e", "ssh -o BatchMode=yes -o ConnectTimeout=8"]
        # Plain excludes come first: they also protect the cached remote
        # build dirs from --delete.
        for pat in RSYNC_EXCLUDES:
            cmd.extend(["--exclude", pat])
        # WHY: never ship git-ignored local files (flake history, bench
        # results with local paths); remote `make lint' scans the copy with
        # check-public --dir and would flag them.  The `s' (sender-side)
        # modifier hides them without protecting them, so --delete also
        # removes stale ignored files on the host (e.g. a generated
        # doc/ecef-dev.texi that no longer matches docs/).
        cmd.append("--filter=dir-merge,s- .gitignore")
        cmd.extend([f"{src_dir}/", f"{host}:{_rsync_remote_path(remote_src)}/"])
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 30, stdin=subprocess.DEVNULL)
        return r.returncode, round(time.monotonic() - t0, 2), r.stderr.strip()
    except (subprocess.SubprocessError, OSError) as exc:
        return 1, round(time.monotonic() - t0, 2), str(exc)


SSH_OPTS = ("-o", "BatchMode=yes", "-o", "ConnectTimeout=8")

# rc reported for a remote job whose host stayed unreachable for too long.
RC_HOST_LOST = 255


def remote_job_script(remote_src: str, job_dir: str, cmd_str: str) -> str:
    """Return the bash script that runs one task detached on a build host.

    The script writes all output to JOB/log and the exit status to JOB/rc;
    rc is renamed into place only after the log is complete."""
    job = _remote_shell_path(job_dir)
    return (
        "#!/bin/bash\n"
        f"cd {_remote_shell_path(remote_src)} > {job}/log 2>&1 || {{ echo 1 > {job}/rc.tmp; mv {job}/rc.tmp {job}/rc; exit 1; }}\n"
        f"nice -n10 ionice -c3 bash -lc {shlex.quote(cmd_str)} >> {job}/log 2>&1 < /dev/null\n"
        f"echo $? > {job}/rc.tmp && mv {job}/rc.tmp {job}/rc\n"
    )


def remote_launch_command(job_dir: str, session: str, detach: str = "auto") -> str:
    """Return the remote shell command that stores run.sh (read from stdin) and starts it detached.

    WHY: a task run in a foreground ssh dies with the connection (a network
    blip or sleeping laptop kills a 10-minute sanitizer build).  The job
    runs in a tmux session (attachable for debugging) or, without tmux, in
    a new session via setsid, so it survives the ssh disconnect."""
    job = _remote_shell_path(job_dir)
    run = f"bash {job}/run.sh"
    tmux = f"tmux new-session -d -s {shlex.quote(session)} {shlex.quote(run)}"
    setsid = f"setsid -f {run} < /dev/null > /dev/null 2>&1"
    if detach == "tmux":
        start = tmux
    elif detach == "setsid":
        start = setsid
    else:
        start = f"if command -v tmux > /dev/null 2>&1; then {tmux}; else {setsid}; fi"
    return f"set -e; rm -rf {job}; mkdir -p {job}; cat > {job}/run.sh; {start}"


def remote_poll_command(job_dir: str, offset: int) -> str:
    """Return a remote command printing the rc line (empty while running), then log bytes after OFFSET."""
    job = _remote_shell_path(job_dir)
    # rc is read before the log; the log is complete once rc exists.
    return f"printf '%s\\n' \"$(cat {job}/rc 2>/dev/null)\"; tail -c +{int(offset) + 1} {job}/log 2>/dev/null; true"


def run_remote_detached(
    host: str,
    cmd_str: str,
    remote_dir: str,
    job_name: str,
    log_file,
    *,
    detach: str = "auto",
    poll_max_s: float = 15.0,
    lost_after_s: float = 900.0,
) -> int:
    """Run CMD_STR detached on HOST, stream its log into LOG_FILE, and return its exit status.

    The job survives ssh disconnects; polling retries until the host has been
    unreachable for LOST_AFTER_S seconds (e.g. a reboot), then returns
    RC_HOST_LOST and leaves the remote job directory in place."""
    base = remote_dir.rstrip("/")
    job_dir = f"{base}/jobs/{job_name}"
    script = remote_job_script(f"{base}/src", job_dir, cmd_str)
    try:
        start = subprocess.run(
            ["ssh", *SSH_OPTS, host, remote_launch_command(job_dir, job_name, detach)],
            input=script.encode("utf-8"), capture_output=True, timeout=60,
        )
    except (subprocess.SubprocessError, OSError) as exc:
        log_file.write(f"[remote-shard] failed to start job on {host}: {exc}\n".encode("utf-8"))
        return RC_HOST_LOST
    if start.returncode != 0:
        log_file.write(f"[remote-shard] failed to start job on {host} (rc={start.returncode}):\n".encode("utf-8"))
        log_file.write(start.stdout + start.stderr)
        return start.returncode

    offset = 0
    delay = min(1.0, poll_max_s)
    unreachable_since: float | None = None
    while True:
        time.sleep(delay)
        delay = min(poll_max_s, delay * 2)
        try:
            r = subprocess.run(["ssh", *SSH_OPTS, host, remote_poll_command(job_dir, offset)],
                               capture_output=True, timeout=60, stdin=subprocess.DEVNULL)
            ok = r.returncode == 0
        except (subprocess.SubprocessError, OSError):
            ok = False
        if not ok:
            now = time.monotonic()
            unreachable_since = unreachable_since or now
            if now - unreachable_since >= lost_after_s:
                log_file.write(f"\n[remote-shard] lost {host} for {lost_after_s:.0f}s; job may still be "
                               f"running in {job_dir}\n".encode("utf-8"))
                return RC_HOST_LOST
            continue
        unreachable_since = None
        rc_line, _, chunk = r.stdout.partition(b"\n")
        if chunk:
            log_file.write(chunk)
            log_file.flush()
            offset += len(chunk)
        if rc_line.strip():
            # WHY: the job's status and log are already collected; a failed
            # cleanup must not turn a finished task into a crash.
            try:
                subprocess.run(["ssh", *SSH_OPTS, host, f"rm -rf {_remote_shell_path(job_dir)}"],
                               capture_output=True, timeout=60, stdin=subprocess.DEVNULL)
            except (subprocess.SubprocessError, OSError) as exc:
                log_file.write(f"\n[remote-shard] could not remove {job_dir} on {host}: {exc}\n".encode("utf-8"))
            try:
                return int(rc_line.strip())
            except ValueError:
                return 1


def run_task_on_host(
    host: str,
    task: str,
    cmd_str: str,
    remote_dir: str,
    log_path: Path,
) -> dict:
    """Execute one task either locally or detached on a remote build host."""
    log_path.parent.mkdir(parents=True, exist_ok=True)
    t0 = time.monotonic()
    with open(log_path, "wb") as lf:
        lf.write(f"# host={host} task={task}\n# cmd={cmd_str}\n\n".encode("utf-8"))
        lf.flush()
        if host == "local":
            full_cmd = ["bash", "-lc", f"cd {shlex.quote(str(PROJ_DIR))} && {cmd_str}"]
            rc = subprocess.run(full_cmd, stdout=lf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
        else:
            job_name = f"ecef-shard-{task}-{os.getpid()}-{int(time.time())}"
            rc = run_remote_detached(host, cmd_str, remote_dir, job_name, lf)
    dur = round(time.monotonic() - t0, 2)
    return {
        "task": task,
        "host": host,
        "rc": rc,
        "status": "PASS" if rc == 0 else "FAIL",
        "duration_s": dur,
        "log": str(log_path),
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Shard CPU-only build/test/fuzz tasks across remote build hosts with cached incremental builds"
    )
    ap.add_argument(
        "--hosts",
        default=os.environ.get("ECEF_REMOTE_HOSTS", ""),
        help="Space- or comma-separated SSH host aliases (env: ECEF_REMOTE_HOSTS; empty = local)",
    )
    ap.add_argument(
        "--remote-dir",
        default=os.environ.get("ECEF_REMOTE_WORKDIR", "~/.cache/ecef/remote-work"),
        help="Persistent remote workspace directory for cached incremental builds",
    )
    ap.add_argument(
        "--cef-root",
        default=os.environ.get("ECEF_REMOTE_CEF_ROOT", ""),
        help="Optional CEF_ROOT path on remote build hosts",
    )
    ap.add_argument(
        "--tasks",
        default=",".join(DEFAULT_TASKS),
        help=f"Comma-separated CPU tasks ({', '.join(ALL_TASKS)})",
    )
    ap.add_argument("--fuzz-time", type=int, default=60, help="Per-target fuzz time in seconds (default: 60)")
    ap.add_argument("--out-dir", default="", help="Directory for task logs (default: /tmp/ecef-remote-shard-<pid>)")
    ap.add_argument("--json-out", default="", help="Optional path to write JSON timing/verdict summary")
    ap.add_argument("--dry-run", action="store_true", help="Print host/task assignment plan and exit 0")
    args = ap.parse_args(argv)

    try:
        tasks = parse_tasks(args.tasks)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    if not tasks:
        print("No tasks requested.", file=sys.stderr)
        return 2

    req_hosts = parse_hosts(args.hosts)
    out_dir = Path(args.out_dir) if args.out_dir else Path(f"/tmp/ecef-remote-shard-{os.getpid()}")

    if args.dry_run:
        plan = assign_tasks(tasks, req_hosts)
        summary = {
            "dry_run": True,
            "hosts": req_hosts or ["local"],
            "remote_dir": args.remote_dir,
            "plan": {
                h: [
                    {"task": t, "cmd": task_command(t, fuzz_time=args.fuzz_time, cef_root=args.cef_root)}
                    for t in tlist
                ]
                for h, tlist in plan.items()
                if tlist
            },
        }
        print(json.dumps(summary, indent=2))
        return 0

    # WHY: without CEF_ROOT, `make' on a build host falls back to
    # build-cef.sh --ensure, which silently starts a full Chromium checkout
    # (tens of GB) in the remote home directory.  Fail fast instead.
    needs_cef = [t for t in tasks if t in CEF_TASKS]
    if req_hosts and needs_cef and not args.cef_root:
        print(f"ERROR: tasks {', '.join(needs_cef)} need a CEF binary distribution on the "
              "build hosts; pass --cef-root (env: ECEF_REMOTE_CEF_ROOT)", file=sys.stderr)
        return 2

    t_all = time.monotonic()
    active_hosts: list[str] = []
    host_cores: dict[str, int] = {}
    if req_hosts:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(req_hosts)) as ex:
            for host, nproc in ex.map(probe_host, req_hosts):
                if nproc is not None:
                    active_hosts.append(host)
                    host_cores[host] = nproc
                else:
                    print(f"[remote-shard] warning: host {host} unreachable; skipping", file=sys.stderr, flush=True)
        if not active_hosts:
            print("[remote-shard] warning: no remote hosts reachable; falling back to local execution",
                  file=sys.stderr, flush=True)

    plan = assign_tasks(tasks, active_hosts)
    used_hosts = [h for h, tlist in plan.items() if tlist]

    # Sync source delta to each active remote host in parallel (preserving cached build dirs).
    sync_times: dict[str, float] = {}
    if active_hosts:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(used_hosts)) as ex:
            futs = {
                ex.submit(sync_source_to_host, h, PROJ_DIR, args.remote_dir): h
                for h in used_hosts if h != "local"
            }
            for fut, h in futs.items():
                rc_s, dur_s, err_s = fut.result()
                sync_times[h] = dur_s
                if rc_s != 0:
                    print(f"[remote-shard] ERROR: rsync to {h} failed (rc={rc_s}): {err_s}",
                          file=sys.stderr, flush=True)
                    return 1

    # Execute tasks per host in parallel (each host runs its assigned queue sequentially).
    def _run_host_queue(host: str, host_tasks: list[str]) -> list[dict]:
        out: list[dict] = []
        for t in host_tasks:
            cmd = task_command(t, fuzz_time=args.fuzz_time, cef_root=args.cef_root, remote=(host != "local"))
            print(f"  [remote-shard] {host:<12} start {t}", flush=True)
            res = run_task_on_host(host, t, cmd, args.remote_dir, out_dir / f"{t}.log")
            if t == "lint" and host != "local" and res["rc"] == 0:
                # Run git-tree confidentiality scan locally where .git/ and
                # .git/info/public-denylist live.
                cp = subprocess.run(
                    ["bash", str(PROJ_DIR / "scripts" / "check-public.sh"), "--tree"],
                    cwd=str(PROJ_DIR), capture_output=True, text=True, stdin=subprocess.DEVNULL,
                )
                if cp.returncode != 0:
                    res["rc"] = cp.returncode
                    res["status"] = "FAIL"
            print(f"  [remote-shard] {host:<12} {res['status']:<4}  {t} ({res['duration_s']:.1f}s)", flush=True)
            out.append(res)
        return out

    results: list[dict] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(used_hosts))) as ex:
        futs = [ex.submit(_run_host_queue, h, plan[h]) for h in used_hosts]
        for fut in futs:
            results.extend(fut.result())

    total_wall = round(time.monotonic() - t_all, 2)
    verdict = "PASS" if all(r["rc"] == 0 for r in results) else "FAIL"
    summary = {
        "verdict": verdict,
        "total_wall_s": total_wall,
        "hosts": used_hosts,
        "host_cores": host_cores,
        "sync_times_s": sync_times,
        "tasks": results,
    }
    if args.json_out:
        Path(args.json_out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.json_out).write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"[remote-shard] {verdict} ({len(results)} tasks across {len(used_hosts)} host(s) in {total_wall:.1f}s)")
    return 0 if verdict == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
