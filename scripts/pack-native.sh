#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Derive the binary-only native bundle from a `make dist` bundle directory.
#
# The native bundle is what Lisp-package installs (package-vc, use-package
# :vc, ELPA) download on first use.  It holds the bundle directory's
# build/ tree unchanged (byte-identical binaries), plus
#   build/BUILD-MANIFEST  copy of the bundle's manifest, bundle_name: ecef-native
#   build/SHA256SUMS      checksums of every file under build/ (paths relative to build/)
# Its only top-level entry is build/, so unpacking it into a package
# directory yields the same relative paths as the full release tarball.
#
# Usage:
#   pack-native.sh BUNDLE_DIR OUT_TARBALL
# Writes OUT_TARBALL and OUT_TARBALL.sha256.
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ $# -eq 2 ] || die "usage: pack-native.sh BUNDLE_DIR OUT_TARBALL"
SRC="$(cd "$1" && pwd -P)"
OUT="$2"
case "$OUT" in *.tar.gz) ;; *) die "OUT_TARBALL must end in .tar.gz: $OUT" ;; esac

[ -f "$SRC/BUILD-MANIFEST" ] || die "missing $SRC/BUILD-MANIFEST (not a make dist bundle)"
[ -f "$SRC/build/module/ecef-module.so" ] || die "missing $SRC/build/module/ecef-module.so"
[ -x "$SRC/build/host/ecef-host" ] || die "missing $SRC/build/host/ecef-host"
[ ! -e "$SRC/build/BUILD-MANIFEST" ] || die "$SRC/build/BUILD-MANIFEST already exists"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/ecef-pack-native-XXXXXX")"
trap 'rm -rf "$STAGE" "$OUT.tmp"' EXIT

cp -a "$SRC/build" "$STAGE/build"
sed 's/^bundle_name: ecef$/bundle_name: ecef-native/' "$SRC/BUILD-MANIFEST" > "$STAGE/build/BUILD-MANIFEST"
grep -qx 'bundle_name: ecef-native' "$STAGE/build/BUILD-MANIFEST" \
    || die "BUILD-MANIFEST has no 'bundle_name: ecef' line"

(cd "$STAGE/build" \
    && find . -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort \
    | xargs -d '\n' sha256sum > SHA256SUMS)

# WHY deterministic tar flags: packing the same bundle directory twice
# gives the same tarball, so the SHA-256 pinned in the Lisp can be
# re-derived and checked from the release inputs.
mtime="$(stat -c %Y "$SRC/BUILD-MANIFEST")"
mkdir -p "$(dirname "$OUT")"
tar -C "$STAGE" --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$mtime" -cf - build | gzip -n -9 > "$OUT.tmp"
mv "$OUT.tmp" "$OUT"
(cd "$(dirname "$OUT")" && sha256sum "$(basename "$OUT")" > "$(basename "$OUT").sha256")

size="$(stat -c %s "$OUT")"
unpacked="$(du -sb "$STAGE/build" | cut -f1)"
printf 'native bundle ready: %s (+ .sha256)\n' "$OUT"
printf '  sha256        %s\n' "$(cut -d' ' -f1 "$OUT.sha256")"
printf '  size          %s\n' "$size"
printf '  unpacked-size %s\n' "$unpacked"
