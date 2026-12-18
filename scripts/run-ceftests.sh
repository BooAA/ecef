#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build (cached) and run selected upstream CEF ceftests in Alloy windowed mode,
# mapped to ecef's 6 CEF/Chromium patches and core Alloy handlers.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJ=$(cd -- "$SCRIPT_DIR/.." && pwd)

# Default gtest filter mapped to ecef's 6 CEF/Chromium patches and core Alloy
# windowed (non-OSR) paths.
#
# Patch mapping:
#   - cef-audible-state.patch:
#       AudioOutputTest.*:DisplayTest.*
#   - cef-autoplay-policy.patch:
#       BrowserSettingsTest.*:PreferenceTest.*
#   - cef-native-browser-apis.patch:
#       PermissionPromptTest.*:MediaAccessTest.*:LifeSpanTest.*
#   - cef-x11-window-destroy-order.patch + chromium-angle-glx-window-check.patch:
#       OwnedWidgetShutdownTest.*:BrowserReuseTest.*
#   - chromium-x11-window-click-isolation.patch:
#       MouseGestureInputTest.*:KeyboardInputTest.*:ImeInputTest.*:WheelInputTest.*
#   - Core Alloy handlers:
#       DialogTest.*:JSDialogTest.*:DownloadTest.*:FindHandlerTest.*:DevToolsMessageTest.*
DEFAULT_INCLUDE_PATTERNS=(
    # cef-audible-state.patch
    "AudioOutputTest.*"
    "DisplayTest.*"
    # cef-autoplay-policy.patch
    "BrowserSettingsTest.*"
    "PreferenceTest.*"
    # cef-native-browser-apis.patch
    "PermissionPromptTest.*"
    "MediaAccessTest.*"
    "LifeSpanTest.*"
    # cef-x11-window-destroy-order.patch + chromium-angle-glx-window-check.patch
    "OwnedWidgetShutdownTest.*"
    "BrowserReuseTest.*"
    # chromium-x11-window-click-isolation.patch
    "MouseGestureInputTest.*"
    "KeyboardInputTest.*"
    "ImeInputTest.*"
    "WheelInputTest.*"
    # Core Alloy handlers
    "DialogTest.*"
    "JSDialogTest.*"
    "DownloadTest.*"
    "FindHandlerTest.*"
    "DevToolsMessageTest.*"
)

# Exclusions (each with a WHY comment):
DEFAULT_EXCLUDE_PATTERNS=(
    # WHY: ecef uses windowed GPU rendering only, never off-screen rendering (OSR).
    "*OSR*"
    "*Osr*"
    # WHY: ecef runs exclusively in Alloy style (--use-alloy-style), not Chrome runtime.
    "*ChromeRuntime*"
    # WHY: Print preview UI is disabled in our minimal Alloy build.
    "*PrintPreview*"
)

join_by() {
    local IFS="$1"
    shift
    echo "$*"
}

build_default_filter() {
    local inc exc
    inc=$(join_by ':' "${DEFAULT_INCLUDE_PATTERNS[@]}")
    exc=$(join_by ':' "${DEFAULT_EXCLUDE_PATTERNS[@]}")
    printf '%s-%s' "$inc" "$exc"
}

usage() {
    cat <<'EOF'
Usage: scripts/run-ceftests.sh [OPTIONS]

Build (cached) and run selected CEF ceftests mapped to ecef's 6 patches and
core Alloy windowed handlers on a private GPU X display.

Options:
  --list            Print the gtest filter and matching test count, then exit.
  --build-only      Configure and build ceftests, then exit.
  --dry-run         Validate arguments and print resolved configuration/command.
  --filter FILTER   Override the gtest filter string.
  --display :NNN    Explicit X display to use (must be in allowed test range).
  --out DIR         Directory for gtest XML and log output.
  -h, --help        Show this help message.

Environment:
  CEF_ROOT                  Path to cef_binary_*_linux64 directory.
  ECEF_CEFTESTS_BUILD_DIR   Build directory (default: $PROJ/build/ceftests).
  ECEF_CEFTESTS_JOBS        Ninja parallelism (default: 4).
  ECEF_TEST_DISPLAY         X display to use when --display is not passed.
EOF
}

resolve_cef_root() {
    local cand=""

    # 1. Explicit CEF_ROOT env var.
    if [[ -n "${CEF_ROOT:-}" ]]; then
        if [[ -f "$CEF_ROOT/tests/ceftests/CMakeLists.txt" ]]; then
            cd -- "$CEF_ROOT" && pwd
            return 0
        fi
        echo "ERROR: CEF_ROOT=$CEF_ROOT does not contain tests/ceftests/CMakeLists.txt" >&2
        return 1
    fi

    # 2. Existing build/CMakeCache.txt.
    if [[ -f "$PROJ/build/CMakeCache.txt" ]]; then
        cand=$(sed -n 's/^CEF_ROOT:[^=]*=//p' "$PROJ/build/CMakeCache.txt" | head -n1 || true)
        if [[ -n "$cand" && -f "$cand/tests/ceftests/CMakeLists.txt" ]]; then
            cd -- "$cand" && pwd
            return 0
        fi
    fi

    # 3. Latest ../deps/cef/selfbuilt/*/cef_binary_*_linux64.
    local parent_dir
    parent_dir=$(cd -- "$PROJ/.." && pwd)
    cand=$(ls -dt "$parent_dir"/deps/cef/selfbuilt/*/cef_binary_*_linux64 2>/dev/null | head -n1 || true)
    if [[ -n "$cand" && -f "$cand/tests/ceftests/CMakeLists.txt" ]]; then
        cd -- "$cand" && pwd
        return 0
    fi

    echo "ERROR: Could not locate CEF_ROOT (checked env CEF_ROOT, build/CMakeCache.txt, ../deps/cef/selfbuilt/*/cef_binary_*_linux64)" >&2
    return 1
}

validate_display() {
    local disp="$1"
    if [[ ! "$disp" =~ ^:([0-9]+)(\.[0-9]+)?$ ]]; then
        echo "ERROR: invalid display '$disp' (expected :N)" >&2
        return 1
    fi
    local num="${BASH_REMATCH[1]}"
    local norm=":$num"

    # Strip optional screen suffix from ambient $DISPLAY for comparison.
    local cur_disp="${DISPLAY:-}"
    local cur_norm=""
    if [[ "$cur_disp" =~ ^:([0-9]+)(\.[0-9]+)?$ ]]; then
        cur_norm=":${BASH_REMATCH[1]}"
    fi

    if (( num == 0 || num == 20 )) || [[ -n "$cur_norm" && "$norm" == "$cur_norm" ]]; then
        echo "ERROR: refusing to use protected display '$disp' (never :0, :20, or \$DISPLAY)" >&2
        return 1
    fi

    # Allowed ranges match tests/gpu_x.py ALLOWED_DISPLAY_RANGES.
    if (( (num >= 61 && num <= 63) ||
          (num >= 120 && num <= 145) ||
          (num >= 150 && num <= 169) ||
          (num >= 170 && num <= 174) ||
          (num >= 183 && num <= 189) ||
          (num >= 190 && num <= 199) )); then
        printf '%s' "$norm"
        return 0
    fi

    echo "ERROR: display '$disp' outside allowed ranges (:61-:63, :120-:145, :150-:169, :170-:174, :183-:189, :190-:199)" >&2
    return 1
}

pick_free_display() {
    local n
    # Prefer :196-:199 so we never collide with parallel suites on :190-:193.
    for n in 196 197 198 199; do
        if [[ ! -S "/tmp/.X11-unix/X$n" && ! -e "/tmp/.X$n-lock" ]]; then
            printf ':%d' "$n"
            return 0
        fi
    done
    echo "ERROR: no free display available in :196-:199; pass --display :NNN explicitly" >&2
    return 1
}

# Parse CLI arguments.
MODE="run"
DRY_RUN=0
CUSTOM_FILTER=""
DISPLAY_ARG=""
OUT_DIR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --list)
            MODE="list"
            shift
            ;;
        --build-only)
            MODE="build-only"
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --filter)
            [[ $# -ge 2 ]] || { echo "ERROR: --filter requires an argument" >&2; exit 2; }
            CUSTOM_FILTER="$2"
            shift 2
            ;;
        --filter=*)
            CUSTOM_FILTER="${1#*=}"
            shift
            ;;
        --display)
            [[ $# -ge 2 ]] || { echo "ERROR: --display requires an argument" >&2; exit 2; }
            DISPLAY_ARG="$2"
            shift 2
            ;;
        --display=*)
            DISPLAY_ARG="${1#*=}"
            shift
            ;;
        --out)
            [[ $# -ge 2 ]] || { echo "ERROR: --out requires an argument" >&2; exit 2; }
            OUT_DIR="$2"
            shift 2
            ;;
        --out=*)
            OUT_DIR="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

FILTER="${CUSTOM_FILTER:-$(build_default_filter)}"
BUILD_DIR="${ECEF_CEFTESTS_BUILD_DIR:-$PROJ/build/ceftests}"
OUT_DIR="${OUT_DIR:-$BUILD_DIR/out}"
JOBS="${ECEF_CEFTESTS_JOBS:-4}"
CEFTESTS_BIN="$BUILD_DIR/tests/ceftests/Release/ceftests"

# Validate display early (so --dry-run and invalid display checks work without building).
SELECTED_DISP=""
if [[ -n "$DISPLAY_ARG" ]]; then
    SELECTED_DISP=$(validate_display "$DISPLAY_ARG")
elif [[ -n "${ECEF_TEST_DISPLAY:-}" ]]; then
    SELECTED_DISP=$(validate_display "$ECEF_TEST_DISPLAY")
elif [[ "$MODE" == "run" || "$DRY_RUN" -eq 1 ]]; then
    SELECTED_DISP=$(pick_free_display)
    SELECTED_DISP=$(validate_display "$SELECTED_DISP")
fi

RESOLVED_CEF_ROOT=$(resolve_cef_root)

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "CEF_ROOT=$RESOLVED_CEF_ROOT"
    echo "BUILD_DIR=$BUILD_DIR"
    echo "CEFTESTS_BIN=$CEFTESTS_BIN"
    echo "DISPLAY=$SELECTED_DISP"
    echo "OUT_DIR=$OUT_DIR"
    echo "FILTER=$FILTER"
    echo "CMD=$CEFTESTS_BIN --use-alloy-style --password-store=basic --gtest_filter=\"$FILTER\" --gtest_output=\"xml:$OUT_DIR/ceftests.xml\""
    exit 0
fi

build_ceftests() {
    local stamp_file="$BUILD_DIR/.cef-root"
    local cached_root=""
    if [[ -f "$stamp_file" ]]; then
        cached_root=$(cat "$stamp_file")
    fi

    if [[ -x "$CEFTESTS_BIN" && "$cached_root" == "$RESOLVED_CEF_ROOT" ]]; then
        echo "[ceftests] Using cached build at $CEFTESTS_BIN"
        return 0
    fi

    # If CEF_ROOT changed, wipe CMakeCache so CMake reconfigures cleanly.
    if [[ -n "$cached_root" && "$cached_root" != "$RESOLVED_CEF_ROOT" ]]; then
        echo "[ceftests] CEF_ROOT changed ($cached_root -> $RESOLVED_CEF_ROOT); reconfiguring"
        rm -rf "$BUILD_DIR/CMakeCache.txt" "$BUILD_DIR/CMakeFiles" "$stamp_file"
    fi

    mkdir -p "$BUILD_DIR"
    local nice_prefix=()
    if command -v nice >/dev/null 2>&1; then
        nice_prefix+=(nice -n19)
    fi
    if command -v ionice >/dev/null 2>&1; then
        nice_prefix+=(ionice -c3)
    fi

    local t0 t1
    t0=$(date +%s)
    echo "[ceftests] Configuring CMake (Release, Ninja) from $RESOLVED_CEF_ROOT -> $BUILD_DIR"
    # WHY: GCC 13+ enables -Wself-move under -Wall, which fails with -Werror on
    # upstream CEF's ref_counted_unittest.cc (intentionally testing var = std::move(var)).
    "${nice_prefix[@]}" cmake -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCEF_CXX_COMPILER_FLAGS_RELEASE=-Wno-self-move \
        -S "$RESOLVED_CEF_ROOT" \
        -B "$BUILD_DIR"

    echo "[ceftests] Building ceftests (-j$JOBS)..."
    "${nice_prefix[@]}" ninja -C "$BUILD_DIR" -j "$JOBS" ceftests

    if [[ ! -x "$CEFTESTS_BIN" ]]; then
        echo "ERROR: expected ceftests binary at $CEFTESTS_BIN after build" >&2
        return 1
    fi

    printf '%s\n' "$RESOLVED_CEF_ROOT" > "$stamp_file"
    t1=$(date +%s)
    echo "[ceftests] Build completed in $((t1 - t0))s"
}

build_ceftests

if [[ "$MODE" == "build-only" ]]; then
    exit 0
fi

if [[ "$MODE" == "list" ]]; then
    echo "FILTER=$FILTER"
    list_out=$("$CEFTESTS_BIN" --use-alloy-style --gtest_filter="$FILTER" --gtest_list_tests)
    count=$(printf '%s\n' "$list_out" | awk '/^  [^ ]/ { c++ } END { print c+0 }')
    echo "MATCHING_TESTS=$count"
    printf '%s\n' "$list_out"
    exit 0
fi

# Start or reuse private GPU X display.
GPU_X_PID=""
GPU_X_LOG=""

cleanup() {
    if [[ -n "$GPU_X_PID" ]]; then
        kill -TERM "$GPU_X_PID" 2>/dev/null || true
        wait "$GPU_X_PID" 2>/dev/null || true
        GPU_X_PID=""
    fi
    if [[ -n "$GPU_X_LOG" && -f "$GPU_X_LOG" ]]; then
        rm -f "$GPU_X_LOG"
    fi
}
trap cleanup EXIT INT TERM

if [[ -n "${ECEF_TEST_DISPLAY:-}" && -z "$DISPLAY_ARG" ]] && python3 "$PROJ/tests/gpu_x.py" check "$SELECTED_DISP" >/dev/null 2>&1; then
    echo "[ceftests] Reusing existing GPU X display $SELECTED_DISP"
else
    GPU_X_LOG=$(mktemp /tmp/ecef-ceftests-gpux.XXXXXX.log)
    echo "[ceftests] Starting private GPU X display $SELECTED_DISP"
    python3 "$PROJ/tests/gpu_x.py" serve "$SELECTED_DISP" >"$GPU_X_LOG" 2>&1 &
    GPU_X_PID=$!

    ready=0
    for _ in $(seq 1 300); do
        if grep -q '^READY$' "$GPU_X_LOG" 2>/dev/null; then
            ready=1
            break
        fi
        if ! kill -0 "$GPU_X_PID" 2>/dev/null; then
            echo "ERROR: gpu_x.py exited before READY:" >&2
            cat "$GPU_X_LOG" >&2
            exit 1
        fi
        sleep 0.2
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "ERROR: timed out waiting for gpu_x.py READY on $SELECTED_DISP:" >&2
        cat "$GPU_X_LOG" >&2
        exit 1
    fi
fi

mkdir -p "$OUT_DIR"
XML_OUT="$OUT_DIR/ceftests.xml"
LOG_OUT="$OUT_DIR/ceftests.log"
rm -f "$XML_OUT" "$LOG_OUT"

echo "[ceftests] Running on DISPLAY=$SELECTED_DISP -> $OUT_DIR"
t_run0=$(date +%s)

# WHY: Pass --password-store=basic (matching host/chromium_flags.h) so
# Chromium 160's OSCrypt / SecretPortalKeyProvider does not probe
# org.freedesktop.portal.Secret over the session D-Bus during browser/profile
# startup, which otherwise stalls past ceftests' 10 s TestHandler timeout.
set +e
env -u WAYLAND_DISPLAY DISPLAY="$SELECTED_DISP" \
    "$CEFTESTS_BIN" \
    --use-alloy-style \
    --password-store=basic \
    --gtest_filter="$FILTER" \
    --gtest_output="xml:$XML_OUT" \
    2>&1 | tee "$LOG_OUT"
rc=${PIPESTATUS[0]}
set -e

t_run1=$(date +%s)
echo "[ceftests] Finished in $((t_run1 - t_run0))s (exit=$rc)"

if [[ "$rc" -ne 0 ]]; then
    echo "ERROR: ceftests exited with code $rc (see $LOG_OUT)" >&2
    exit "$rc"
fi

if [[ ! -f "$XML_OUT" ]]; then
    echo "ERROR: expected gtest XML output at $XML_OUT" >&2
    exit 1
fi

# Verify 0 failures, 0 errors, and >0 tests executed in the XML report.
python3 - "$XML_OUT" <<'PY'
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
root = tree.getroot()
tests = int(root.attrib.get("tests", "0"))
failures = int(root.attrib.get("failures", "0"))
errors = int(root.attrib.get("errors", "0"))
disabled = int(root.attrib.get("disabled", "0"))
print(f"[ceftests] XML summary: tests={tests} failures={failures} errors={errors} disabled={disabled}")
if tests <= 0 or failures != 0 or errors != 0:
    sys.exit(1)
PY
