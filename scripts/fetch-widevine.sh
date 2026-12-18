#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Download and install the proprietary Google Widevine CDM (L3) for ecef
# directly from Google's official Linux Chrome APT repository into a per-user
# XDG data directory (no root required).
#
# Requires only POSIX sh plus curl or wget, tar, and ar (or dpkg-deb / bsdtar).
# ecef never bundles or redistributes the Widevine CDM.

set -eu

REPO_BASE="https://dl.google.com/linux/chrome/deb"
DEFAULT_DEST="${XDG_DATA_HOME:-$HOME/.local/share}/ecef/WidevineCdm"
DEST="${ECEF_WIDEVINE_DEST:-$DEFAULT_DEST}"

ACTION="install"
ASSUME_YES=0
FORCE=0
FROM_DEB=""
EXPECTED_SHA256=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Download and install the Google Widevine CDM (Linux L3) directly from Google's
official Chrome Linux repository into a per-user directory so ecef detects it
automatically. No root privileges or build tools are required.

Options:
  --yes, -y            Accept the proprietary software notice without prompting
  --update             Check for a newer Chrome/CDM release and update if needed
  --force              Re-download and reinstall even if already installed
  --remove             Remove the installed Widevine CDM directory
  --status             Show whether the Widevine CDM is installed and its version
  --dest DIR           Install directory (default: ${DEFAULT_DEST})
  --from-deb FILE      Extract WidevineCdm from a local Chrome .deb (offline/test)
  --sha256 HEX         Verify FILE against this SHA-256 when using --from-deb
  -h, --help           Show this help message

Environment:
  XDG_DATA_HOME        Base directory for default install path
  ECEF_WIDEVINE_DEST   Overrides the default install directory
EOF
}

die() {
    printf 'fetch-widevine: error: %s\n' "$*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --yes|-y)
            ASSUME_YES=1
            shift
            ;;
        --update)
            ACTION="update"
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --remove)
            ACTION="remove"
            shift
            ;;
        --status)
            ACTION="status"
            shift
            ;;
        --dest)
            [ $# -ge 2 ] || { printf 'fetch-widevine: error: --dest requires an argument\n' >&2; exit 2; }
            DEST="$2"
            shift 2
            ;;
        --dest=*)
            DEST="${1#--dest=}"
            shift
            ;;
        --from-deb)
            [ $# -ge 2 ] || { printf 'fetch-widevine: error: --from-deb requires an argument\n' >&2; exit 2; }
            FROM_DEB="$2"
            shift 2
            ;;
        --from-deb=*)
            FROM_DEB="${1#--from-deb=}"
            shift
            ;;
        --sha256)
            [ $# -ge 2 ] || { printf 'fetch-widevine: error: --sha256 requires an argument\n' >&2; exit 2; }
            EXPECTED_SHA256="$2"
            shift 2
            ;;
        --sha256=*)
            EXPECTED_SHA256="${1#--sha256=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'fetch-widevine: error: unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

[ -n "$DEST" ] || die "destination directory must not be empty"

UNAME_M="$(uname -m)"
case "$UNAME_M" in
    x86_64|amd64)
        DEB_ARCH="amd64"
        CDM_ARCH="linux_x64"
        ;;
    aarch64|arm64)
        DEB_ARCH="arm64"
        CDM_ARCH="linux_arm64"
        ;;
    *)
        die "unsupported CPU architecture: ${UNAME_M} (expected x86_64 or aarch64)"
        ;;
esac

CDM_SO_REL="_platform_specific/${CDM_ARCH}/libwidevinecdm.so"

# Extract a top-level string value for a JSON key (e.g. "version").
json_get_string() {
    _file="$1"
    _key="$2"
    [ -f "$_file" ] || return 1
    awk -v key="\"${_key}\"" '
        {
            line = $0
            idx = index(line, key)
            if (idx == 0) next
            # Ensure key is not a suffix of another key (e.g. manifest_version).
            if (idx > 1) {
                prev = substr(line, idx - 1, 1)
                if (prev ~ /[A-Za-z0-9_-]/) next
            }
            rest = substr(line, idx + length(key))
            sub(/^[[:space:]]*:[[:space:]]*/, "", rest)
            if (substr(rest, 1, 1) != "\"") next
            rest = substr(rest, 2)
            q = index(rest, "\"")
            if (q > 1) {
                print substr(rest, 1, q - 1)
                found = 1
                exit 0
            }
        }
        END { if (!found) exit 1 }
    ' "$_file"
}

csv_contains() {
    _csv="$1"
    _needle="$2"
    printf '%s\n' "$_csv" | awk -v n="$_needle" -F',' '
        {
            for (i = 1; i <= NF; i++) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
                if ($i == n) { ok = 1; exit 0 }
            }
        }
        END { exit(ok ? 0 : 1) }
    '
}

read_manifest_version() {
    json_get_string "$1" "version"
}

validate_cdm_dir() {
    _dir="$1"
    _manifest="${_dir}/manifest.json"
    _cdm_so="${_dir}/${CDM_SO_REL}"

    [ -d "$_dir" ] || return 1
    [ -f "$_manifest" ] || return 1
    [ -f "$_cdm_so" ] && [ -s "$_cdm_so" ] || return 1

    _ver="$(json_get_string "$_manifest" "version" 2>/dev/null || true)"
    [ -n "$_ver" ] || { printf 'fetch-widevine: manifest.json missing version\n' >&2; return 1; }

    # Chromium 158 requires CDM module v4, interface v10 (or v11), and host v10+.
    _mod="$(json_get_string "$_manifest" "x-cdm-module-versions" 2>/dev/null || true)"
    _iface="$(json_get_string "$_manifest" "x-cdm-interface-versions" 2>/dev/null || true)"
    _host="$(json_get_string "$_manifest" "x-cdm-host-versions" 2>/dev/null || true)"

    if ! csv_contains "$_mod" "4"; then
        printf 'fetch-widevine: incompatible x-cdm-module-versions: %s\n' "$_mod" >&2
        return 1
    fi
    if ! csv_contains "$_iface" "10" && ! csv_contains "$_iface" "11"; then
        printf 'fetch-widevine: incompatible x-cdm-interface-versions: %s\n' "$_iface" >&2
        return 1
    fi
    if [ -z "$_host" ]; then
        printf 'fetch-widevine: manifest.json missing x-cdm-host-versions\n' >&2
        return 1
    fi
    return 0
}

read_meta_field() {
    _meta="${1}/.ecef-widevine-meta"
    _key="$2"
    [ -f "$_meta" ] || return 1
    awk -F'=' -v k="$_key" '$1 == k { print substr($0, length(k) + 2); exit }' "$_meta"
}

if [ "$ACTION" = "status" ]; then
    if validate_cdm_dir "$DEST" 2>/dev/null; then
        _ver="$(read_manifest_version "${DEST}/manifest.json" || printf 'unknown')"
        _chrome_ver="$(read_meta_field "$DEST" "chrome_version" || true)"
        printf 'Widevine CDM: installed\n'
        printf '  Path: %s\n' "$DEST"
        printf '  CDM version: %s\n' "$_ver"
        if [ -n "$_chrome_ver" ]; then
            printf '  Chrome package version: %s\n' "$_chrome_ver"
        fi
    else
        printf 'Widevine CDM: not installed (expected path: %s)\n' "$DEST"
    fi
    exit 0
fi

if [ "$ACTION" = "remove" ]; then
    if [ ! -e "$DEST" ]; then
        printf 'Widevine CDM is not installed at %s (nothing to remove).\n' "$DEST"
        exit 0
    fi
    case "$DEST" in
        /|"$HOME"|"$HOME/"|.)
            die "refusing to remove unsafe path: $DEST"
            ;;
    esac
    rm -rf -- "$DEST"
    printf 'Removed Widevine CDM from %s\n' "$DEST"
    exit 0
fi

# Idempotency check for plain install (without --update or --force).
if [ "$ACTION" = "install" ] && [ "$FORCE" -eq 0 ]; then
    if validate_cdm_dir "$DEST" 2>/dev/null; then
        _ver="$(read_manifest_version "${DEST}/manifest.json" || printf 'unknown')"
        printf 'Widevine CDM is already installed at %s (version %s).\n' "$DEST" "$_ver"
        printf 'Run with --update to check for a newer version, --force to reinstall, or --remove to uninstall.\n'
        exit 0
    fi
fi

print_notice() {
    cat <<EOF
========================================================================
Widevine CDM Proprietary Software Notice
========================================================================
The Widevine Content Decryption Module (CDM) is proprietary software
owned by Google LLC and subject to Google's Chrome Terms of Service:
  https://www.google.com/chrome/terms/

ecef does NOT bundle or redistribute the Widevine CDM. This script
downloads Google Chrome's official Linux package directly from Google:
  ${REPO_BASE}/
and extracts only the WidevineCdm files into your user directory:
  ${DEST}

Note: On desktop Linux, Widevine supports L3 (software decryption) only.
You can remove it at any time with:
  $(basename "$0") --remove
========================================================================
EOF
}

confirm_notice() {
    print_notice
    if [ "$ASSUME_YES" -eq 1 ]; then
        return 0
    fi
    if [ ! -t 0 ]; then
        die "non-interactive stdin; pass --yes to confirm the Widevine CDM notice"
    fi
    _reply=""
    printf 'Download and install the Widevine CDM from Google? [y/N] '
    IFS= read -r _reply || true
    case "$_reply" in
        y|Y|yes|YES)
            return 0
            ;;
        *)
            printf 'Aborted.\n' >&2
            exit 1
            ;;
    esac
}

https_download() {
    _url="$1"
    _out="$2"
    _progress="${3:-0}"
    case "$_url" in
        https://*) ;;
        *) die "refusing non-HTTPS URL: $_url" ;;
    esac
    if command -v curl >/dev/null 2>&1; then
        if [ "$_progress" = "1" ] && [ -t 2 ]; then
            curl --proto '=https' --tlsv1.2 -fL --progress-bar "$_url" -o "$_out"
        else
            curl --proto '=https' --tlsv1.2 -fsSL "$_url" -o "$_out"
        fi
    elif command -v wget >/dev/null 2>&1; then
        if [ "$_progress" = "1" ] && [ -t 2 ]; then
            wget --https-only --secure-protocol=TLSv1_2 --show-progress -q -O "$_out" "$_url"
        else
            wget --https-only --secure-protocol=TLSv1_2 -q -O "$_out" "$_url"
        fi
    else
        die "curl or wget is required to download from Google"
    fi
}

compute_sha256() {
    _file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$_file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$_file" | awk '{print $1}'
    else
        die "sha256sum (or shasum) is required for integrity verification"
    fi
}

verify_sha256() {
    _file="$1"
    _expected="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
    _actual="$(compute_sha256 "$_file" | tr '[:upper:]' '[:lower:]')"
    if [ "$_actual" != "$_expected" ]; then
        die "SHA-256 mismatch for $(basename "$_file"): expected ${_expected}, got ${_actual}"
    fi
}

extract_tar_widevine() {
    _tar_file="$1"
    _stage_dir="$2"
    _deb_label="$3"
    _target_prefix=""
    _strip_n=4
    if tar -tf "$_tar_file" 2>/dev/null | grep -q '^\./opt/google/chrome/WidevineCdm/manifest\.json$'; then
        _target_prefix="./opt/google/chrome/WidevineCdm"
        _strip_n=5
    elif tar -tf "$_tar_file" 2>/dev/null | grep -q '^opt/google/chrome/WidevineCdm/manifest\.json$'; then
        _target_prefix="opt/google/chrome/WidevineCdm"
        _strip_n=4
    else
        die "WidevineCdm/manifest.json not found inside ${_deb_label}"
    fi
    tar -xf "$_tar_file" -C "$_stage_dir" --strip-components="$_strip_n" "$_target_prefix"
}

extract_widevine_from_deb() {
    _deb="$1"
    _stage_dir="$2"
    _work_dir="$3"

    mkdir -p "$_stage_dir"

    if command -v dpkg-deb >/dev/null 2>&1; then
        _fsys_tar="${_work_dir}/fsys.tar"
        dpkg-deb --fsys-tarfile "$_deb" > "$_fsys_tar"
        extract_tar_widevine "$_fsys_tar" "$_stage_dir" "$_deb"
        rm -f "$_fsys_tar"
    elif command -v ar >/dev/null 2>&1; then
        _ar_dir="${_work_dir}/ar"
        mkdir -p "$_ar_dir"
        (cd "$_ar_dir" && ar x "$_deb")
        _data_tar=""
        for _cand in "${_ar_dir}"/data.tar.*; do
            if [ -f "$_cand" ]; then
                _data_tar="$_cand"
                break
            fi
        done
        [ -n "$_data_tar" ] || die "data.tar.* member not found in ${_deb}"
        extract_tar_widevine "$_data_tar" "$_stage_dir" "$_deb"
    elif command -v bsdtar >/dev/null 2>&1; then
        _ar_dir="${_work_dir}/ar"
        mkdir -p "$_ar_dir"
        bsdtar -xf "$_deb" -C "$_ar_dir"
        _data_tar=""
        for _cand in "${_ar_dir}"/data.tar.*; do
            if [ -f "$_cand" ]; then
                _data_tar="$_cand"
                break
            fi
        done
        [ -n "$_data_tar" ] || die "data.tar.* member not found in ${_deb}"
        extract_tar_widevine "$_data_tar" "$_stage_dir" "$_deb"
    else
        die "need dpkg-deb, ar+tar, or bsdtar to extract .deb packages"
    fi
}

confirm_notice

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ecef-fetch-widevine.XXXXXX")"
cleanup() {
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

DEB_FILE=""
CHROME_VER="local"
DEB_SHA256=""

if [ -n "$FROM_DEB" ]; then
    [ -f "$FROM_DEB" ] || die "file not found: $FROM_DEB"
    DEB_FILE="$(cd "$(dirname "$FROM_DEB")" && pwd)/$(basename "$FROM_DEB")"
    if [ -n "$EXPECTED_SHA256" ]; then
        printf 'Verifying SHA-256 of %s...\n' "$(basename "$DEB_FILE")"
        verify_sha256 "$DEB_FILE" "$EXPECTED_SHA256"
        DEB_SHA256="$EXPECTED_SHA256"
    else
        DEB_SHA256="$(compute_sha256 "$DEB_FILE")"
    fi
else
    INRELEASE="${TMP_DIR}/InRelease"
    PACKAGES="${TMP_DIR}/Packages"

    printf 'Fetching Google Chrome Linux APT metadata (%s)...\n' "$DEB_ARCH"
    https_download "${REPO_BASE}/dists/stable/InRelease" "$INRELEASE" 0
    https_download "${REPO_BASE}/dists/stable/main/binary-${DEB_ARCH}/Packages" "$PACKAGES" 0

    # Verify Packages SHA-256 against InRelease.
    PKG_REL="main/binary-${DEB_ARCH}/Packages"
    PKG_EXPECTED_SHA256="$(awk -v target="$PKG_REL" '
        /^SHA256:/ { in_sha=1; next }
        /^[^[:space:]]/ { in_sha=0 }
        in_sha && $3 == target { print $1; exit }
    ' "$INRELEASE")"
    [ -n "$PKG_EXPECTED_SHA256" ] || die "could not find SHA-256 for ${PKG_REL} in InRelease"
    verify_sha256 "$PACKAGES" "$PKG_EXPECTED_SHA256"

    # Parse google-chrome-stable stanza from Packages.
    PKG_INFO="$(awk '
        /^Package: google-chrome-stable$/ { in_pkg=1; next }
        /^Package: / { in_pkg=0 }
        in_pkg && /^Version: /  { ver=$2 }
        in_pkg && /^Filename: / { file=$2 }
        in_pkg && /^Size: /     { size=$2 }
        in_pkg && /^SHA256: /   { sha=$2 }
        END {
            if (ver != "" && file != "" && size != "" && sha != "")
                printf "%s %s %s %s\n", ver, file, size, sha
        }
    ' "$PACKAGES")"
    [ -n "$PKG_INFO" ] || die "google-chrome-stable entry not found in Packages for ${DEB_ARCH}"

    set -- $PKG_INFO
    CHROME_VER="$1"
    DEB_REL_PATH="$2"
    DEB_SIZE="$3"
    DEB_SHA256="$4"

    if [ "$ACTION" = "update" ] && [ "$FORCE" -eq 0 ]; then
        if validate_cdm_dir "$DEST" 2>/dev/null; then
            _installed_chrome="$(read_meta_field "$DEST" "chrome_version" || true)"
            if [ -n "$_installed_chrome" ] && [ "$_installed_chrome" = "$CHROME_VER" ]; then
                _cdm_ver="$(read_manifest_version "${DEST}/manifest.json" || printf 'unknown')"
                printf 'Widevine CDM is already up to date (CDM %s, Chrome %s).\n' "$_cdm_ver" "$CHROME_VER"
                exit 0
            fi
        fi
    fi

    DEB_URL="${REPO_BASE}/${DEB_REL_PATH}"
    DEB_FILE="${TMP_DIR}/google-chrome-stable_${DEB_ARCH}.deb"
    printf 'Downloading Google Chrome %s (%s MB) from %s...\n' \
        "$CHROME_VER" "$(( (DEB_SIZE + 524288) / 1048576 ))" "$REPO_BASE"
    https_download "$DEB_URL" "$DEB_FILE" 1

    _actual_size="$(wc -c < "$DEB_FILE" | tr -d '[:space:]')"
    if [ "$_actual_size" != "$DEB_SIZE" ]; then
        die "size mismatch for downloaded .deb: expected ${DEB_SIZE} bytes, got ${_actual_size}"
    fi
    printf 'Verifying SHA-256...\n'
    verify_sha256 "$DEB_FILE" "$DEB_SHA256"
fi

STAGE_DIR="${TMP_DIR}/WidevineCdm"
printf 'Extracting WidevineCdm (%s)...\n' "$CDM_ARCH"
extract_widevine_from_deb "$DEB_FILE" "$STAGE_DIR" "$TMP_DIR"

if ! validate_cdm_dir "$STAGE_DIR"; then
    die "extracted WidevineCdm failed layout/manifest validation"
fi

CDM_VER="$(read_manifest_version "${STAGE_DIR}/manifest.json" || printf 'unknown')"
cat > "${STAGE_DIR}/.ecef-widevine-meta" <<EOF
chrome_version=${CHROME_VER}
cdm_version=${CDM_VER}
arch=${CDM_ARCH}
deb_sha256=${DEB_SHA256}
installed_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# Atomic install into DEST.
DEST_PARENT="$(dirname "$DEST")"
mkdir -p "$DEST_PARENT"
DEST_STAGE="${DEST_PARENT}/.WidevineCdm.staging.$$"
DEST_OLD="${DEST_PARENT}/.WidevineCdm.old.$$"
rm -rf -- "$DEST_STAGE" "$DEST_OLD"
cp -R "$STAGE_DIR" "$DEST_STAGE"

if [ -e "$DEST" ]; then
    mv -- "$DEST" "$DEST_OLD"
fi
if ! mv -- "$DEST_STAGE" "$DEST"; then
    if [ -e "$DEST_OLD" ]; then
        mv -- "$DEST_OLD" "$DEST" || true
    fi
    rm -rf -- "$DEST_STAGE"
    die "failed to move staged WidevineCdm into ${DEST}"
fi
rm -rf -- "$DEST_OLD"

printf 'Installed Widevine CDM %s to %s\n' "$CDM_VER" "$DEST"
printf 'Restart ecef-host (M-x ecef-stop) if Emacs is already running.\n'
