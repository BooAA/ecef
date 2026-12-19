#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Fetch and verify pinned Debian intel-media-va-driver (iHD), libigdgmm12, and
# libva-dev headers into tests/env/cache/<IHD_CACHE_DIR>/ without root.
#
# WHY: tests/vaapi/ihd_contract_test.py runs against unmodified upstream Intel
# iHD_drv_video.so + libigdgmm.so.12 using a mock-i915 ioctl harness so CI and
# headless build hosts can catch Intel tiling regressions without an Intel GPU.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
VERSIONS="$ROOT_DIR/tests/env/versions.mk"

FORCE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    -h|--help)
      cat <<'EOF'
Usage: tests/vaapi/fetch-ihd-debs.sh [--force]

Downloads pinned intel-media-va-driver, libigdgmm12, and libva-dev .debs from
snapshot.debian.org, verifies their SHA-256 hashes from tests/env/versions.mk,
and extracts iHD_drv_video.so, libigdgmm.so.12*, and VA-API headers into
tests/env/cache/<IHD_CACHE_DIR>/ without root.
EOF
      exit 0
      ;;
    *)
      printf 'error: [fetch-ihd-debs] unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

say() { printf '[fetch-ihd-debs] %s\n' "$*" >&2; }
die() { printf 'error: [fetch-ihd-debs] %s\n' "$*" >&2; exit 1; }

# Parse plain `NAME := value` assignments from tests/env/versions.mk.
[ -f "$VERSIONS" ] || die "missing $VERSIONS"
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  name="${line%%:=*}"; val="${line#*:=}"
  name="${name//[[:space:]]/}"
  val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
  [[ "$name" =~ ^[A-Z0-9_]+$ ]] || die "bad line in $VERSIONS: $line"
  printf -v "$name" '%s' "$val"
done < "$VERSIONS"

for var in IHD_SNAPSHOT_URL IHD_CACHE_DIR \
           IHD_DRIVER_VERSION IHD_DRIVER_PATH IHD_DRIVER_DEB IHD_DRIVER_SHA256 \
           IHD_GMM_VERSION IHD_GMM_PATH IHD_GMM_DEB IHD_GMM_SHA256 \
           IHD_LIBVA_DEV_VERSION IHD_LIBVA_DEV_PATH IHD_LIBVA_DEV_DEB IHD_LIBVA_DEV_SHA256; do
  [ -n "${!var:-}" ] || die "missing $var in $VERSIONS"
done

CACHE_DIR="$ROOT_DIR/tests/env/cache/$IHD_CACHE_DIR"
DEB_DIR="$CACHE_DIR/.debs"
MANIFEST="$CACHE_DIR/MANIFEST"

manifest_matches() {
  [ -f "$MANIFEST" ] || return 1
  [ -f "$CACHE_DIR/iHD_drv_video.so" ] || return 1
  [ -e "$CACHE_DIR/libigdgmm.so.12" ] || return 1
  [ -f "$CACHE_DIR/include/va/va.h" ] || return 1
  grep -qx "driver=${IHD_DRIVER_VERSION} sha256=${IHD_DRIVER_SHA256}" "$MANIFEST" &&
    grep -qx "gmm=${IHD_GMM_VERSION} sha256=${IHD_GMM_SHA256}" "$MANIFEST" &&
    grep -qx "libva_dev=${IHD_LIBVA_DEV_VERSION} sha256=${IHD_LIBVA_DEV_SHA256}" "$MANIFEST"
}

if [ "$FORCE" -eq 0 ] && manifest_matches; then
  say "cached iHD ${IHD_DRIVER_VERSION} already verified in $CACHE_DIR"
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "missing required tool: curl"
command -v sha256sum >/dev/null 2>&1 || die "missing required tool: sha256sum"
if ! command -v dpkg-deb >/dev/null 2>&1; then
  command -v ar >/dev/null 2>&1 && command -v tar >/dev/null 2>&1 \
    || die "missing dpkg-deb (or ar + tar) to extract .deb packages"
fi

urlenc() { printf '%s' "$1" | sed 's/~/%7E/g; s/+/%2B/g'; }

fetch_deb() {
  local rel_path="$1" deb_name="$2" expected_sha="$3"
  local dest="$DEB_DIR/$deb_name"
  local url="$IHD_SNAPSHOT_URL/$rel_path/$(urlenc "$deb_name")"
  mkdir -p "$DEB_DIR"
  if [ -f "$dest" ]; then
    local have
    have="$(sha256sum "$dest" | cut -d' ' -f1)"
    if [ "$have" = "$expected_sha" ]; then
      return 0
    fi
    say "removing stale/corrupt $deb_name (got $have, expected $expected_sha)"
    rm -f "$dest"
  fi
  say "downloading $url"
  curl -fsSL --retry 2 --connect-timeout 20 --speed-limit 1024 --speed-time 20 \
    -o "$dest.part" "$url" || { rm -f "$dest.part"; die "download failed: $url"; }
  local got
  got="$(sha256sum "$dest.part" | cut -d' ' -f1)"
  if [ "$got" != "$expected_sha" ]; then
    rm -f "$dest.part"
    die "SHA-256 mismatch for $deb_name: got $got, pinned $expected_sha"
  fi
  mv "$dest.part" "$dest"
}

extract_deb() {
  local deb="$1" dest="$2"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$deb" "$dest"
    return 0
  fi
  local data comp=()
  data="$(ar t "$deb" | grep -E '^data\.tar(\.[^.]+)?$' | head -n1 || true)"
  [ -n "$data" ] || die "no data.tar.* member in $deb"
  case "$data" in
    data.tar)     comp=() ;;
    data.tar.gz)  comp=(-z) ;;
    data.tar.xz)  comp=(-J) ;;
    data.tar.bz2) comp=(-j) ;;
    data.tar.zst) comp=(--zstd) ;;
    *)
      local tmp_tar
      tmp_tar="$(mktemp -d)"
      ar p "$deb" "$data" > "$tmp_tar/$data" || { rm -rf "$tmp_tar"; return 1; }
      tar -xf "$tmp_tar/$data" -C "$dest" || { rm -rf "$tmp_tar"; return 1; }
      rm -rf "$tmp_tar"
      return 0
      ;;
  esac
  ar p "$deb" "$data" | tar -x "${comp[@]}" -C "$dest"
}

fetch_deb "$IHD_DRIVER_PATH" "$IHD_DRIVER_DEB" "$IHD_DRIVER_SHA256"
fetch_deb "$IHD_GMM_PATH" "$IHD_GMM_DEB" "$IHD_GMM_SHA256"
fetch_deb "$IHD_LIBVA_DEV_PATH" "$IHD_LIBVA_DEV_DEB" "$IHD_LIBVA_DEV_SHA256"

STAGE_DIR="$(mktemp -d "${CACHE_DIR}.stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

extract_deb "$DEB_DIR/$IHD_DRIVER_DEB" "$STAGE_DIR/root"
extract_deb "$DEB_DIR/$IHD_GMM_DEB" "$STAGE_DIR/root"
extract_deb "$DEB_DIR/$IHD_LIBVA_DEV_DEB" "$STAGE_DIR/root"

DRV_SRC="$STAGE_DIR/root/usr/lib/x86_64-linux-gnu/dri/iHD_drv_video.so"
[ -f "$DRV_SRC" ] || die "iHD_drv_video.so missing from $IHD_DRIVER_DEB"

GMM_DIR="$STAGE_DIR/root/usr/lib/x86_64-linux-gnu"
compgen -G "$GMM_DIR/libigdgmm.so.12*" >/dev/null || die "libigdgmm.so.12* missing from $IHD_GMM_DEB"

VA_INC_SRC="$STAGE_DIR/root/usr/include/va"
[ -f "$VA_INC_SRC/va.h" ] || die "va/va.h missing from $IHD_LIBVA_DEV_DEB"

mkdir -p "$CACHE_DIR/include"
cp -a "$DRV_SRC" "$CACHE_DIR/iHD_drv_video.so"
cp -a "$GMM_DIR"/libigdgmm.so.12* "$CACHE_DIR/"
rm -rf "$CACHE_DIR/include/va"
cp -a "$VA_INC_SRC" "$CACHE_DIR/include/va"

cat > "$MANIFEST.tmp" <<EOF
driver=${IHD_DRIVER_VERSION} sha256=${IHD_DRIVER_SHA256}
gmm=${IHD_GMM_VERSION} sha256=${IHD_GMM_SHA256}
libva_dev=${IHD_LIBVA_DEV_VERSION} sha256=${IHD_LIBVA_DEV_SHA256}
EOF
mv "$MANIFEST.tmp" "$MANIFEST"

say "extracted iHD ${IHD_DRIVER_VERSION} + libigdgmm12 ${IHD_GMM_VERSION} to $CACHE_DIR"
