#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Public-hygiene scanner for staged diffs, commit messages, tracked trees, and
# commit ranges. Enforces generic hygiene rules plus an optional local denylist
# from "$(git rev-parse --git-dir)/info/public-denylist" or $ECEF_PUBLIC_DENYLIST.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/check-public.sh <mode> [arg]

Modes:
  --staged               Scan staged filenames and added diff lines
  --commit-msg <file>    Scan commit message file (ignoring # comments)
  --tree [rev]           Scan tracked files in working tree or <rev>
  --dir <path>           Scan all non-binary files under directory <path>
  --range <rev1..rev2>   Scan commit messages and diffs in <rev1..rev2>
  -h, --help             Show this help message
EOF
}

if [ "$#" -lt 1 ]; then
    usage >&2
    exit 2
fi

MODE="$1"
shift

case "$MODE" in
-h|--help)
    usage
    exit 0
    ;;
--staged)
    if [ "$#" -ne 0 ]; then
        echo "check-public: --staged takes no extra arguments" >&2
        exit 2
    fi
    ARG=""
    ;;
--commit-msg)
    if [ "$#" -ne 1 ]; then
        echo "check-public: --commit-msg requires <file>" >&2
        exit 2
    fi
    ARG="$1"
    ;;
--tree)
    if [ "$#" -gt 1 ]; then
        echo "check-public: --tree takes at most one [rev] argument" >&2
        exit 2
    fi
    ARG="${1:-}"
    ;;
--dir)
    if [ "$#" -ne 1 ]; then
        echo "check-public: --dir requires <path>" >&2
        exit 2
    fi
    ARG="$1"
    ;;
--range)
    if [ "$#" -ne 1 ]; then
        echo "check-public: --range requires <rev1..rev2>" >&2
        exit 2
    fi
    ARG="$1"
    ;;
*)
    echo "check-public: unknown mode: $MODE" >&2
    usage >&2
    exit 2
    ;;
esac

DENYLIST_PATH=""
if [ -n "${ECEF_PUBLIC_DENYLIST:-}" ]; then
    if [ ! -r "$ECEF_PUBLIC_DENYLIST" ]; then
        echo "check-public: ECEF_PUBLIC_DENYLIST not readable: $ECEF_PUBLIC_DENYLIST" >&2
        exit 2
    fi
    DENYLIST_PATH="$ECEF_PUBLIC_DENYLIST"
else
    GIT_DIR="$(git rev-parse --git-dir 2>/dev/null || true)"
    GIT_COMMON_DIR="$(git rev-parse --git-common-dir 2>/dev/null || true)"
    if [ -n "$GIT_DIR" ] && [ -f "$GIT_DIR/info/public-denylist" ]; then
        DENYLIST_PATH="$GIT_DIR/info/public-denylist"
    elif [ -n "$GIT_COMMON_DIR" ] && [ -f "$GIT_COMMON_DIR/info/public-denylist" ]; then
        DENYLIST_PATH="$GIT_COMMON_DIR/info/public-denylist"
    fi
fi

exec python3 - "$MODE" "$ARG" "$DENYLIST_PATH" <<'PY'
import os
import re
import subprocess
import sys

mode = sys.argv[1]
arg = sys.argv[2]
denylist_path = sys.argv[3]

# Generic built-in public hygiene rules (safe to publish).
BUILTIN_RULES = [
    ("home-path", re.compile(r"/(?:home|Users)/[a-zA-Z0-9._-]+/"), "all"),
    ("private-key", re.compile(r"-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY-----"), "all"),
    ("phase-jargon", re.compile(r"\bP[1-4]\b"), "msg-or-docs"),
]

deny_rules = []
allow_rules = [
    # Generic documentation / test-fixture placeholder home paths.
    re.compile(r"/(?:home|Users)/(?:user|you|alice|bob|example)/"),
    # Issue severity wording (e.g. "P0/P1" or "P0 and actionable P1"), not phase codes.
    re.compile(r"\bP0\b.{0,20}\bP1\b"),
]

if denylist_path:
    with open(denylist_path, "r", encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\r\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if line.startswith("!"):
                pat = line[1:]
                try:
                    allow_rules.append(re.compile(pat))
                except re.error as exc:
                    sys.stderr.write(
                        f"check-public: invalid allowlist regex at {denylist_path}:{lineno}: {exc}\n"
                    )
                    sys.exit(2)
            else:
                scope = "all"
                pat = line
                if line.startswith("msg:"):
                    scope = "msg-or-docs"
                    pat = line[4:]
                try:
                    deny_rules.append((f"denylist:{pat}", re.compile(pat), scope))
                except re.error as exc:
                    sys.stderr.write(
                        f"check-public: invalid denylist regex at {denylist_path}:{lineno}: {exc}\n"
                    )
                    sys.exit(2)

# Deduplicate if the local denylist also includes a built-in regex; broader
# scope ("all") wins over narrower scope ("msg-or-docs").
merged_rules = {}
for rule_name, rx, scope in BUILTIN_RULES + deny_rules:
    key = rx.pattern
    if key not in merged_rules or scope == "all":
        merged_rules[key] = (rule_name, rx, scope)
ALL_RULES = list(merged_rules.values())
HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")
SCISSORS_LINE = "# ------------------------ >8 ------------------------"


def is_binary(data: bytes) -> bool:
    return b"\x00" in data[:8192]


def format_snippet(text: str, start: int, end: int, limit: int = 160) -> str:
    s = text.strip()
    if len(s) <= limit:
        return s
    # Center snippet around the matched span when a line is very long (e.g. minified JS).
    lead_ws = len(text) - len(text.lstrip())
    rel_start = max(0, start - lead_ws)
    rel_end = max(rel_start, end - lead_ws)
    half = max(20, (limit - (rel_end - rel_start)) // 2)
    win_start = max(0, rel_start - half)
    win_end = min(len(s), win_start + limit)
    prefix = "..." if win_start > 0 else ""
    suffix = "..." if win_end < len(s) else ""
    return f"{prefix}{s[win_start:win_end]}{suffix}"


def scope_matches(scope: str, file_path: str, is_commit_msg: bool) -> bool:
    if scope == "all":
        return True
    if scope == "msg-or-docs":
        if is_commit_msg:
            return True
        norm = file_path.replace("\\", "/")
        base = os.path.basename(norm).lower()
        return (
            norm.startswith("docs/")
            or norm.startswith("doc/")
            or base.startswith("readme")
            or base == "agents.md"
        )
    return False


def scan_line(label: str, file_path: str, lineno: int, text: str,
              is_commit_msg: bool, hits: list) -> None:
    allow_spans = None
    for rule_name, rx, scope in ALL_RULES:
        if not scope_matches(scope, file_path, is_commit_msg):
            continue
        for m in rx.finditer(text):
            m_start, m_end = m.span()
            if allow_rules:
                if allow_spans is None:
                    allow_spans = [
                        am.span()
                        for arx in allow_rules
                        for am in arx.finditer(text)
                    ]
                if any(a_start < m_end and m_start < a_end for a_start, a_end in allow_spans):
                    continue
            snippet = format_snippet(text, m_start, m_end)
            hits.append(f"{label}:{lineno}: [{rule_name}] {snippet}")
            break


def scan_text(label: str, file_path: str, text: str, is_commit_msg: bool, hits: list) -> None:
    for lineno, line in enumerate(text.splitlines(), 1):
        scan_line(label, file_path, lineno, line, is_commit_msg, hits)


def scan_diff(diff_text: str, prefix: str, hits: list) -> None:
    cur_file = None
    in_hunk = False
    lineno = 0
    rem_minus = 0
    rem_plus = 0

    for line in diff_text.splitlines():
        if not in_hunk:
            if line.startswith("diff --git "):
                cur_file = None
                continue
            if line.startswith("+++ b/"):
                cur_file = line[6:]
                continue
            if line.startswith("+++ /dev/null"):
                cur_file = None
                continue
            m = HUNK_RE.match(line)
            if m:
                lineno = int(m.group(1))
                rem_plus = int(m.group(2)) if m.group(2) is not None else 1
                # Count old lines from @@ -a[,b]
                m_old = re.match(r"^@@ -\d+(?:,(\d+))? ", line)
                rem_minus = int(m_old.group(1)) if (m_old and m_old.group(1) is not None) else 1
                in_hunk = (rem_minus > 0 or rem_plus > 0)
            continue

        # Inside a unified diff hunk (-U0)
        if line.startswith("+") and rem_plus > 0:
            if cur_file is not None:
                label = f"{prefix}{cur_file}"
                scan_line(label, cur_file, lineno, line[1:], False, hits)
            lineno += 1
            rem_plus -= 1
        elif line.startswith("-") and rem_minus > 0:
            rem_minus -= 1
        elif line.startswith("\\ "):
            # "\ No newline at end of file"
            pass
        elif line.startswith(" ") and rem_minus > 0 and rem_plus > 0:
            lineno += 1
            rem_minus -= 1
            rem_plus -= 1
        else:
            # Unexpected boundary; fall back to header mode and reprocess line
            in_hunk = False
            if line.startswith("diff --git "):
                cur_file = None
            elif line.startswith("+++ b/"):
                cur_file = line[6:]
            elif line.startswith("@@ "):
                m = HUNK_RE.match(line)
                if m:
                    lineno = int(m.group(1))
                    rem_plus = int(m.group(2)) if m.group(2) is not None else 1
                    m_old = re.match(r"^@@ -\d+(?:,(\d+))? ", line)
                    rem_minus = int(m_old.group(1)) if (m_old and m_old.group(1) is not None) else 1
                    in_hunk = (rem_minus > 0 or rem_plus > 0)
            continue

        if rem_minus == 0 and rem_plus == 0:
            in_hunk = False


def git_bytes(args: list) -> bytes:
    return subprocess.check_output(["git", "-c", "core.quotePath=false"] + args)


def git_text(args: list) -> str:
    return git_bytes(args).decode("utf-8", errors="replace")


hits = []

if mode == "--staged":
    staged_names = git_bytes(
        ["diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z"]
    ).split(b"\0")
    for raw_name in staged_names:
        if not raw_name:
            continue
        fname = raw_name.decode("utf-8", errors="replace")
        scan_line(fname, fname, 0, fname, False, hits)
    diff_out = git_text(["diff", "--cached", "--no-color", "--no-ext-diff", "-U0"])
    scan_diff(diff_out, "", hits)

elif mode == "--commit-msg":
    with open(arg, "r", encoding="utf-8", errors="replace") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\r\n")
            if line == SCISSORS_LINE:
                break
            if line.lstrip().startswith("#"):
                continue
            scan_line(arg, arg, lineno, line, True, hits)

elif mode == "--tree":
    if not arg:
        tracked = git_bytes(["ls-files", "-z"]).split(b"\0")
        for raw_name in tracked:
            if not raw_name:
                continue
            fname = raw_name.decode("utf-8", errors="replace")
            scan_line(fname, fname, 0, fname, False, hits)
            if os.path.islink(fname):
                target = os.readlink(fname)
                scan_line(fname, fname, 1, target, False, hits)
                continue
            if not os.path.isfile(fname):
                continue
            with open(fname, "rb") as fh:
                data = fh.read()
            if is_binary(data):
                continue
            scan_text(fname, fname, data.decode("utf-8", errors="replace"), False, hits)
    else:
        tree_raw = git_bytes(["ls-tree", "-r", "-z", arg]).split(b"\0")
        blobs = []
        for entry in tree_raw:
            if not entry:
                continue
            meta, fname_b = entry.split(b"\t", 1)
            _, obj_type, sha = meta.decode("ascii").split(" ")
            fname = fname_b.decode("utf-8", errors="replace")
            scan_line(fname, fname, 0, fname, False, hits)
            if obj_type == "blob":
                blobs.append((sha, fname))
        if blobs:
            proc = subprocess.Popen(
                ["git", "cat-file", "--batch"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
            )
            assert proc.stdin is not None and proc.stdout is not None
            batch_in = "\n".join(sha for sha, _ in blobs).encode("ascii") + b"\n"
            proc.stdin.write(batch_in)
            proc.stdin.close()
            for _, fname in blobs:
                header = proc.stdout.readline()
                if not header:
                    break
                parts = header.decode("ascii").strip().split()
                if len(parts) < 3 or parts[1] != "blob":
                    continue
                size = int(parts[2])
                data = proc.stdout.read(size)
                proc.stdout.read(1)  # trailing newline
                if is_binary(data):
                    continue
                scan_text(fname, fname, data.decode("utf-8", errors="replace"), False, hits)
            rc = proc.wait()
            if rc != 0:
                sys.stderr.write(f"check-public: git cat-file --batch failed ({rc})\n")
                sys.exit(2)

elif mode == "--dir":
    root_dir = os.path.abspath(arg)
    if not os.path.isdir(root_dir):
        sys.stderr.write(f"check-public: directory not found: {arg}\n")
        sys.exit(2)
    for cur_root, dirs, files in os.walk(root_dir):
        dirs[:] = sorted(d for d in dirs if d not in (".git", "build"))
        for fn in sorted(files):
            fp = os.path.join(cur_root, fn)
            if os.path.islink(fp) or not os.path.isfile(fp):
                continue
            rel = os.path.relpath(fp, root_dir)
            scan_line(rel, rel, 0, rel, False, hits)
            with open(fp, "rb") as fh:
                data = fh.read()
            if is_binary(data):
                continue
            scan_text(rel, rel, data.decode("utf-8", errors="replace"), False, hits)

elif mode == "--range":
    revs = git_text(["rev-list", "--reverse", arg]).splitlines()
    for sha in revs:
        short = sha[:7]
        msg = git_text(["log", "-1", "--format=%B", sha])
        scan_text(f"{short}:commit-msg", "commit-msg", msg, True, hits)
        names = git_bytes(
            ["diff-tree", "--root", "--no-commit-id", "--name-only", "--diff-filter=ACMR", "-r", "-z", sha]
        ).split(b"\0")
        for raw_name in names:
            if not raw_name:
                continue
            fname = raw_name.decode("utf-8", errors="replace")
            scan_line(f"{short}:{fname}", fname, 0, fname, False, hits)
        diff_out = git_text(["show", "--format=", "--no-color", "--no-ext-diff", "-U0", sha])
        scan_diff(diff_out, f"{short}:", hits)

if hits:
    for h in hits:
        print(h)
    sys.exit(1)

sys.exit(0)
PY
