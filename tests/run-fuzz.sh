#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build and run ecef fuzzers (proto, wayland-wire, ipc) with seed corpus replay.
#
# Usage:
#   tests/run-fuzz.sh [--replay] [--short-time N] [--time N] [--target NAME]
#
# Options:
#   --replay         Replay seed corpus + short mutation pass (default mode)
#   --short-time N   Mutation seconds per target in --replay mode (default: 5; 0 = replay only)
#   --time N         Run each target for N seconds (overrides --replay)
#   --target NAME    One of: all (default), proto, wayland-wire, ipc
#   -h, --help       Show this help
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJ="$(cd "$TEST_DIR/.." && pwd -P)"
BUILD_DIR="${ECEF_FUZZ_BUILD_DIR:-$PROJ/build/fuzz}"
CORPUS_ROOT="$TEST_DIR/fuzz-corpus"

MODE="replay"
SHORT_TIME=5
FUZZ_TIME=0
TARGET="all"

die() { printf 'error: %s\n' "$*" >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --replay)     MODE="replay"; shift ;;
        --short-time) SHORT_TIME="$2"; shift 2 ;;
        --time)       MODE="time"; FUZZ_TIME="$2"; shift 2 ;;
        --target)     TARGET="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown option: $1" ;;
    esac
done

case "$TARGET" in
    all|proto|wayland-wire|ipc) ;;
    *) die "invalid --target '$TARGET' (expected: all, proto, wayland-wire, ipc)" ;;
esac

mkdir -p "$BUILD_DIR"

CLANG="${CLANG:-$(command -v clang 2>/dev/null || true)}"
CLANGXX="${CLANGXX:-$(command -v clang++ 2>/dev/null || true)}"
CC="${CC:-$(command -v gcc 2>/dev/null || command -v cc 2>/dev/null || true)}"
CXX="${CXX:-$(command -v g++ 2>/dev/null || command -v c++ 2>/dev/null || true)}"

CLANG_GCC_FLAG=""
if [ -n "$CLANG" ]; then
    if ! "$CLANG" -print-file-name=libstdc++.so 2>/dev/null | grep -q '/'; then
        _gcc_lib="$(ls -1d /usr/lib/gcc/*/*/libstdc++.so 2>/dev/null | sort | tail -n 1 || true)"
        if [ -n "$_gcc_lib" ]; then
            CLANG_GCC_FLAG="--gcc-install-dir=$(dirname "$_gcc_lib")"
        fi
    fi
fi

# Verify whether clang/clang++ actually support -fsanitize=fuzzer on this host.
USE_LIBFUZZER=0
if [ -n "$CLANG" ] && [ -n "$CLANGXX" ]; then
    _probe_src="$BUILD_DIR/.fuzzer_probe.cc"
    _probe_bin="$BUILD_DIR/.fuzzer_probe"
    cat > "$_probe_src" <<'EOF'
#include <cstddef>
#include <cstdint>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t *, size_t) { return 0; }
EOF
    if "$CLANGXX" ${CLANG_GCC_FLAG:+$CLANG_GCC_FLAG} -std=c++20 -fsanitize=fuzzer,address,undefined \
        "$_probe_src" -o "$_probe_bin" >/dev/null 2>&1; then
        USE_LIBFUZZER=1
    fi
    rm -f "$_probe_src" "$_probe_bin"
fi

# Locate CEF headers for host/keys.h, or generate a minimal local stub in $BUILD_DIR.
find_cef_include() {
    local cand=""
    if [ -n "${CEF_ROOT:-}" ] && [ -f "$CEF_ROOT/include/internal/cef_types_wrappers.h" ]; then
        printf '%s\n' "$CEF_ROOT"
        return 0
    fi
    if [ -f "$PROJ/build/CMakeCache.txt" ]; then
        cand="$(awk -F= '/^CEF_ROOT:PATH=/{print $2; exit}' "$PROJ/build/CMakeCache.txt" || true)"
        if [ -n "$cand" ] && [ -f "$cand/include/internal/cef_types_wrappers.h" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    fi
    cand="$(ls -1d "$PROJ/../deps/cef/selfbuilt"/*/cef_binary_*_linux64 2>/dev/null | sort | tail -n 1 || true)"
    if [ -n "$cand" ] && [ -f "$cand/include/internal/cef_types_wrappers.h" ]; then
        printf '%s\n' "$cand"
        return 0
    fi
    local stub="$BUILD_DIR/stub_inc"
    mkdir -p "$stub/include/internal"
    cat > "$stub/include/internal/cef_types_wrappers.h" <<'EOF'
#pragma once
#include <cstdint>
enum {
    EVENTFLAG_SHIFT_DOWN   = 1 << 1,
    EVENTFLAG_CONTROL_DOWN = 1 << 2,
    EVENTFLAG_ALT_DOWN     = 1 << 3,
    EVENTFLAG_COMMAND_DOWN = 1 << 7,
};
enum cef_key_event_type_t {
    KEYEVENT_RAWKEYDOWN = 0,
    KEYEVENT_KEYDOWN    = 1,
    KEYEVENT_KEYUP      = 2,
    KEYEVENT_CHAR       = 3,
};
struct CefKeyEvent {
    cef_key_event_type_t type;
    uint32_t modifiers;
    int windows_key_code;
};
EOF
    printf '%s\n' "$stub"
}

CEF_INC="$(find_cef_include)"

build_proto() {
    local out="$BUILD_DIR/proto-fuzz"
    if [ "$USE_LIBFUZZER" -eq 1 ]; then
        "$CLANG" ${CLANG_GCC_FLAG:+$CLANG_GCC_FLAG} -std=gnu11 -Wall -Wextra -O1 -g \
            -fsanitize=fuzzer,address,undefined -fno-omit-frame-pointer \
            -DECEF_LIBFUZZER -I"$PROJ/protocol" \
            -o "$out" "$TEST_DIR/proto-fuzz.c"
    else
        "$CC" -std=gnu11 -Wall -Wextra -O1 -g \
            -fsanitize=address,undefined -fno-omit-frame-pointer \
            -I"$PROJ/protocol" \
            -o "$out" "$TEST_DIR/proto-fuzz.c"
    fi
}

build_wayland_wire() {
    local out="$BUILD_DIR/wayland-wire-fuzz"
    if [ "$USE_LIBFUZZER" -eq 1 ]; then
        "$CLANGXX" ${CLANG_GCC_FLAG:+$CLANG_GCC_FLAG} -std=c++20 -Wall -Wextra -O1 -g \
            -fsanitize=fuzzer,address,undefined -fno-omit-frame-pointer \
            -DECEF_LIBFUZZER -I"$PROJ/host" \
            -o "$out" "$TEST_DIR/wayland-wire-fuzz.cpp" "$PROJ/host/wayland_clipboard.cpp" -pthread
    else
        "$CXX" -std=c++20 -Wall -Wextra -O1 -g \
            -fsanitize=address,undefined -fno-omit-frame-pointer \
            -I"$PROJ/host" \
            -o "$out" "$TEST_DIR/wayland-wire-fuzz.cpp" "$PROJ/host/wayland_clipboard.cpp" -pthread
    fi
}

build_ipc() {
    local out="$BUILD_DIR/ipc-fuzz"
    if [ "$USE_LIBFUZZER" -eq 1 ]; then
        "$CLANGXX" ${CLANG_GCC_FLAG:+$CLANG_GCC_FLAG} -std=c++20 -Wall -Wextra -O1 -g \
            -fsanitize=fuzzer,address,undefined -fno-omit-frame-pointer \
            -DECEF_LIBFUZZER -I"$PROJ/host" -I"$PROJ/protocol" -isystem "$CEF_INC" \
            -o "$out" "$TEST_DIR/ipc-fuzz.cpp" "$PROJ/host/keys.cpp" \
            "$PROJ/host/media_sniffer.cpp" "$PROJ/host/hls_parser.cpp"
    else
        "$CXX" -std=c++20 -Wall -Wextra -O1 -g \
            -fsanitize=address,undefined -fno-omit-frame-pointer \
            -I"$PROJ/host" -I"$PROJ/protocol" -isystem "$CEF_INC" \
            -o "$out" "$TEST_DIR/ipc-fuzz.cpp" "$PROJ/host/keys.cpp" \
            "$PROJ/host/media_sniffer.cpp" "$PROJ/host/hls_parser.cpp"
    fi
}

export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=1:quarantine_size_mb=64:abort_on_error=1}"
export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}"

run_target() {
    local name="$1"
    local bin="$BUILD_DIR/${name}-fuzz"
    local corpus="$CORPUS_ROOT/$name"
    local work_corpus="$BUILD_DIR/work-corpus-$name"
    local art_dir="$BUILD_DIR/artifacts/$name"

    [ -d "$corpus" ] || die "corpus directory missing: $corpus"
    rm -rf "$work_corpus"
    mkdir -p "$work_corpus" "$art_dir"
    cp -a "$corpus"/. "$work_corpus"/

    echo ">> [fuzz] building $name (libFuzzer=$USE_LIBFUZZER)"
    case "$name" in
        proto)        build_proto ;;
        wayland-wire) build_wayland_wire ;;
        ipc)          build_ipc ;;
    esac

    if [ "$MODE" = "replay" ]; then
        echo ">> [fuzz] $name: replaying seed corpus ($corpus)"
        if [ "$USE_LIBFUZZER" -eq 1 ]; then
            "$bin" -runs=0 -rss_limit_mb=4096 "$corpus"
        elif [ "$name" = "proto" ]; then
            "$bin" -runs=100
        else
            "$bin" -runs=0 "$corpus"
        fi
        if [ "$SHORT_TIME" -gt 0 ] 2>/dev/null; then
            echo ">> [fuzz] $name: short mutation pass (${SHORT_TIME}s)"
            if [ "$USE_LIBFUZZER" -eq 1 ]; then
                "$bin" -max_total_time="$SHORT_TIME" -rss_limit_mb=4096 \
                    -artifact_prefix="$art_dir/" "$work_corpus"
            else
                "$bin" -max_total_time="$SHORT_TIME" "$work_corpus"
            fi
        fi
    else
        echo ">> [fuzz] $name: fuzzing for ${FUZZ_TIME}s"
        if [ "$USE_LIBFUZZER" -eq 1 ]; then
            "$bin" -max_total_time="$FUZZ_TIME" -rss_limit_mb=4096 \
                -artifact_prefix="$art_dir/" "$work_corpus"
        else
            "$bin" -max_total_time="$FUZZ_TIME" "$work_corpus"
        fi
    fi
}

TARGETS=()
if [ "$TARGET" = "all" ]; then
    TARGETS=(proto wayland-wire ipc)
else
    TARGETS=("$TARGET")
fi

for t in "${TARGETS[@]}"; do
    run_target "$t"
done

echo ">> [fuzz] PASS (${TARGETS[*]})"
