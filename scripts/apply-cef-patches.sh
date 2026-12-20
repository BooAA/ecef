#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Idempotently apply ecef CEF patches to a CEF source tree and regenerate
# CEF C API / libcef_dll wrappers via tools/translator.sh when headers change.
#
# Usage:
#   apply-cef-patches.sh --cef-src DIR [--chromium-src DIR] [--patches-dir DIR] [--manifest-out FILE]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CEF_SRC=""
CHROMIUM_SRC=""
PATCHES_DIR="${SCRIPT_DIR}/patches"
MANIFEST_OUT=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '>> [apply-cef-patches] %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --cef-src)       CEF_SRC="$2"; shift 2 ;;
        --chromium-src)  CHROMIUM_SRC="$2"; shift 2 ;;
        --patches-dir)   PATCHES_DIR="$2"; shift 2 ;;
        --manifest-out)  MANIFEST_OUT="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,8p' "$0"
            exit 0
            ;;
        *) die "unknown option: $1" ;;
    esac
done

[ -n "$CEF_SRC" ] || die "--cef-src is required"
[ -d "$CEF_SRC/include" ] || die "invalid --cef-src (missing include/): $CEF_SRC"
[ -d "$PATCHES_DIR" ] || die "patches dir not found: $PATCHES_DIR"
if [ -z "$CHROMIUM_SRC" ] && [ -d "$(dirname "$CEF_SRC")/ui" ]; then
    CHROMIUM_SRC="$(cd "$(dirname "$CEF_SRC")" && pwd -P)"
fi

mapfile -t PATCHES < <(find "$PATCHES_DIR" -maxdepth 1 -type f -name '*.patch' | LC_ALL=C sort)

if [ "${#PATCHES[@]}" -eq 0 ]; then
    say "no patches found in $PATCHES_DIR"
    PATCH_SET_SHA="none"
else
    PATCH_SET_SHA="$(sha256sum "${PATCHES[@]}" | awk '{print $1}' | sha256sum | cut -c1-16)"
fi

if [ -d "$CEF_SRC/.git" ]; then
    say "resetting tracked files in $CEF_SRC to clean upstream base"
    git -C "$CEF_SRC" checkout -- .
fi

if [ -n "$CHROMIUM_SRC" ] && [ -d "$CHROMIUM_SRC/.git" ]; then
    # First cleanly reverse-unapply any already-applied chromium-* patches (in
    # reverse order) so even files shared with CEF's own patches (such as
    # ozone_platform_x11.cc) return to their clean CEF-patched state.
    for ((i=${#PATCHES[@]}-1; i>=0; i--)); do
        p="${PATCHES[$i]}"
        bn="$(basename "$p")"
        [[ "$bn" == chromium-* ]] || continue
        if patch -d "$CHROMIUM_SRC" -p1 --reverse --no-backup-if-mismatch --dry-run < "$p" >/dev/null 2>&1; then
            patch -d "$CHROMIUM_SRC" -p1 --reverse --no-backup-if-mismatch < "$p" >/dev/null
        fi
    done
    # Pre-pass: reset every non-CEF-patched Chromium file touched by our
    # patches ONCE before applying, so multiple chromium-* patches touching the
    # same file (e.g. Patch #9 + Patch #10 on vaapi_video_decoder.cc) layer
    # cleanly instead of wiping earlier patches.
    declare -A RESET_SEEN=()
    for p in "${PATCHES[@]}"; do
        bn="$(basename "$p")"
        [[ "$bn" == chromium-* ]] || continue
        while IFS= read -r target_rel; do
            [ -n "$target_rel" ] || continue
            [ -n "${RESET_SEEN[$target_rel]+x}" ] && continue
            RESET_SEEN["$target_rel"]=1
            if ! grep -rqF "$target_rel" "$CEF_SRC/patch/patches/" 2>/dev/null; then
                git -C "$CHROMIUM_SRC" checkout -- "$target_rel" 2>/dev/null || true
            fi
        done < <(awk '/^\+\+\+ b\// { sub(/^b\//, "", $2); print $2 }' "$p")
    done
fi

NEED_TRANSLATOR=0
for p in "${PATCHES[@]}"; do
    bn="$(basename "$p")"
    TARGET_DIR="$CEF_SRC"
    if [[ "$bn" == chromium-* ]]; then
        [ -n "$CHROMIUM_SRC" ] || die "--chromium-src is required to apply $bn"
        TARGET_DIR="$CHROMIUM_SRC"
    fi
    say "applying $bn -> $TARGET_DIR"
    if [[ "$bn" == chromium-* ]] && ! patch -d "$TARGET_DIR" -p1 --forward --no-backup-if-mismatch --dry-run < "$p" >/dev/null 2>&1; then
        if patch -d "$TARGET_DIR" -p1 --reverse --no-backup-if-mismatch --dry-run < "$p" >/dev/null 2>&1; then
            say "$bn already applied cleanly in $TARGET_DIR; skipping"
            continue
        fi
    fi
    patch -d "$TARGET_DIR" -p1 --forward --no-backup-if-mismatch --dry-run < "$p" >/dev/null
    patch -d "$TARGET_DIR" -p1 --forward --no-backup-if-mismatch < "$p"
    if [ "$TARGET_DIR" = "$CEF_SRC" ] && grep -qE '^\+\+\+ b/include/' "$p"; then
        NEED_TRANSLATOR=1
    fi
done

if [ "$NEED_TRANSLATOR" -eq 1 ]; then
    say "header patch detected; running CEF tools/translator.sh and version_manager.py"
    (cd "$CEF_SRC/tools" && bash ./translator.sh && python3 version_manager.py -c --force-update)
fi

if [ -n "$MANIFEST_OUT" ]; then
    {
        echo "patch_set_sha256_16: ${PATCH_SET_SHA}"
        echo "patches:"
        for p in "${PATCHES[@]}"; do
            bn="$(basename "$p")"
            h="$(sha256sum "$p" | awk '{print $1}')"
            echo "  - ${bn} sha256=${h}"
        done
    } > "$MANIFEST_OUT"
fi

say "done (patch_set_sha256_16=${PATCH_SET_SHA}, count=${#PATCHES[@]}, translator=${NEED_TRANSLATOR})"
