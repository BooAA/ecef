#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# One-command Release Candidate pipeline:
#   freeze check -> make dist -> tarball sha256 verify -> release gate -> RC-EVIDENCE.md
#
# Never commits, tags, pushes, or publishes a GitHub release.
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
PROFILE="${RC_PROFILE:-release}"
STAGE_DIR=""
ALLOW_DIRTY=0
DRY_RUN=0
EXTRA_GATE_ARGS="${RC_GATE_ARGS:-}"

usage() {
    cat <<'EOF'
Usage: scripts/rc.sh [OPTIONS]

Run the local RC pipeline (freeze check -> tarball -> gate -> evidence report).
Never tags, pushes, or publishes.

Options:
  --version vX.Y.Z-rcN   RC version label (default: v<Makefile-version>-rc-<short-sha>)
  --profile PROFILE      release-gate.py profile (default: release; or RC_PROFILE)
  --stage-dir DIR        Staging directory outside repo (default: /tmp/ecef-rc-<version>)
  --allow-dirty          Skip clean-working-tree freeze check (testing only)
  --dry-run              Print planned RC steps and exit 0
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="${2:?missing value for --version}"; shift 2 ;;
        --profile) PROFILE="${2:?missing value for --profile}"; shift 2 ;;
        --stage-dir) STAGE_DIR="${2:?missing value for --stage-dir}"; shift 2 ;;
        --allow-dirty) ALLOW_DIRTY=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

cd "$PROJ_DIR"
HEAD_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [[ -z "$VERSION" ]]; then
    BASE_VER="$(awk -F'[:?]?=' '/^ECEF_VERSION[[:space:]]*[:?]?=/{gsub(/[[:space:]]/, "", $2); sub(/^v/, "", $2); print $2; exit}' Makefile)"
    VERSION="v${BASE_VER:-0.0.0}-rc-${HEAD_SHA}"
fi
STAGE_DIR="${STAGE_DIR:-/tmp/ecef-rc-${VERSION}}"
DIST_OUT="${STAGE_DIR}/ecef-${VERSION}-linux-x86_64"
TARBALL="${DIST_OUT}.tar.gz"
RELEASES_DIR="${RELEASE_DIR:-$HOME/.cache/ecef/release-gate}"
EVIDENCE_MD="${STAGE_DIR}/RC-EVIDENCE.md"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "=== ecef RC pipeline (dry-run) ==="
    echo "1. FREEZE: verify clean git tree at HEAD=${HEAD_SHA} (allow_dirty=${ALLOW_DIRTY})"
    echo "2. TARBALL: make dist DIST_VERSION=${VERSION} DIST_CHANNEL=release DIST_OUT=${DIST_OUT}"
    echo "3. VERIFY: sha256sum -c ${TARBALL}.sha256"
    echo "4. GATE: python3 tests/release-gate.py --profile ${PROFILE} --version ${VERSION} --dist-tarball ${TARBALL} --parallel-phases ${EXTRA_GATE_ARGS}"
    echo "5. EVIDENCE: ${EVIDENCE_MD} (from ${RELEASES_DIR}/${VERSION}/summary.json)"
    exit 0
fi

# 1. Freeze check
if [[ "$ALLOW_DIRTY" -eq 0 ]]; then
    if [[ -n "$(git status --porcelain)" ]]; then
        echo "ERROR: working tree is dirty; commit or stash changes before running 'make rc'." >&2
        git status -sb >&2
        exit 1
    fi
fi
bash scripts/check-public.sh --tree

# 2. Build tarball in staging directory outside the repo
mkdir -p "$STAGE_DIR"
echo "=== [rc] 1/4 Building release tarball (${VERSION}) ==="
make dist DIST_VERSION="$VERSION" DIST_CHANNEL=release DIST_OUT="$DIST_OUT"

# 3. Verify checksum
echo "=== [rc] 2/4 Verifying tarball SHA-256 ==="
(cd "$STAGE_DIR" && sha256sum -c "$(basename "$TARBALL").sha256")
TARBALL_SHA="$(awk '{print $1}' "${TARBALL}.sha256")"
TARBALL_BYTES="$(stat -c %s "$TARBALL")"

# 4. Run release gate against the frozen tarball
echo "=== [rc] 3/4 Running release gate (profile=${PROFILE}) ==="
# shellcheck disable=SC2086
python3 tests/release-gate.py \
    --profile "$PROFILE" \
    --version "$VERSION" \
    --dist-tarball "$TARBALL" \
    --parallel-phases \
    ${EXTRA_GATE_ARGS}

# 5. Generate RC evidence report
echo "=== [rc] 4/4 Writing RC evidence report -> ${EVIDENCE_MD} ==="
python3 - "$RELEASES_DIR/$VERSION/summary.json" "$EVIDENCE_MD" "$VERSION" "$HEAD_SHA" "$TARBALL" "$TARBALL_SHA" "$TARBALL_BYTES" <<'PYEOF'
import json
import sys
from pathlib import Path

summary_path, out_path, version, sha, tarball, tb_sha, tb_bytes = sys.argv[1:8]
doc = json.loads(Path(summary_path).read_text(encoding="utf-8"))
lines = [
    f"# RC Evidence Report — {version}",
    "",
    f"- **Commit:** `{sha}`",
    f"- **Profile:** `{doc.get('profile')}`",
    f"- **Overall Verdict:** **{doc.get('verdict')}**",
    f"- **Total Wall Time:** `{doc.get('duration_s', 0):.1f}s`",
    f"- **Tarball:** `{tarball}` (`{int(tb_bytes):,}` bytes)",
    f"- **SHA-256:** `{tb_sha}`",
    "",
    "## Phase Verdicts & Wall Times",
    "",
    "| Phase | Verdict | Wall Time (s) |",
    "|---|---|---:|",
]
for phase, pdata in doc.get("phases", {}).items():
    lines.append(f"| `{phase}` | **{pdata.get('verdict', '?')}** | {pdata.get('duration_s', 0):.1f} |")
wt = doc.get("wall_times") or {}
if wt.get("budget_s"):
    lines.extend([
        "",
        f"- **Wall Budget:** `{wt.get('total_s', 0):.1f}s` / `{wt.get('budget_s')}s` (`within_budget={wt.get('within_budget')}`)",
    ])
sp = doc.get("skip_policy") or {}
lines.extend([
    "",
    f"- **Skip Policy:** passed=`{sp.get('passed')}` (allowlisted={sp.get('allowlisted_count', 0)}, unallowlisted={sp.get('unallowlisted_count', 0)})",
    f"- **Gate Summary:** `{summary_path}`",
    "",
    "> Reminder: tagging, pushing, and publishing require explicit user approval.",
])
Path(out_path).write_text("\n".join(lines) + "\n", encoding="utf-8")
PYEOF

echo "RC pipeline complete: ${EVIDENCE_MD}"
