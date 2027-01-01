#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Fetch, patch, build, verify, and install the self-built CEF Linux x64 release
# distribution matching ecef's release configuration (CEF branch 8195,
# Chromium 160.0.8195.19, official + PGO + VA-API + proprietary codecs +
# scripts/patches/).
#
# Stamped stages in --work allow safe resumption after interruption.
#
# Usage:
#   build-cef.sh [options]
#
# Options:
#   --work DIR        working directory for checkout & build (default: ${XDG_CACHE_HOME:-~/.cache}/ecef/cef-build)
#   --args FILE       pinned GN args file (default: scripts/cef-args.gn)
#   --out DIR         install root (default: ../deps/cef/selfbuilt)
#   --deps            install system build dependencies via sudo apt-get (explicit only)
#   --check-deps      verify required build tools/headers exist (no sudo; hints 'make deps')
#   --ensure          if a matching self-built CEF already exists in --out, exit 0 immediately
#   --stop-after-gn   dry run: stop after checkout, gclient_hook, patches, and gn gen
#   --dcheck          also build a dcheck_always_on=true variant (functional testing only)
#   -h, --help        show this help
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ECEF_SRC="$(cd "$SCRIPT_DIR/.." && pwd -P)"

CEF_BRANCH="8195"
CEF_COMMIT="2ac1e63c992fa2987abb5eb247cd9a2c794cd526"
AUTOMATE_URL="https://bitbucket.org/chromiumembedded/cef/raw/${CEF_COMMIT}/tools/automate/automate-git.py"

WORK_DIR="${CEF_WORK:-${XDG_CACHE_HOME:-${HOME}/.cache}/ecef/cef-build}"
ARGS_GN="${SCRIPT_DIR}/cef-args.gn"
OUT_ROOT="$(cd "$ECEF_SRC/.." && pwd -P)/deps/cef/selfbuilt"
INSTALL_DEPS=0
CHECK_DEPS=0
ENSURE_ONLY=0
STOP_AFTER_GN=0
BUILD_DCHECK=0
GN_OUT_DIR="${GN_OUT_DIR:-out/Release_GN_x64}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
ts()  { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
say() { printf '[%s] >> [build-cef] %s\n' "$(ts)" "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --work)          WORK_DIR="$2"; shift 2 ;;
        --args)          ARGS_GN="$2"; shift 2 ;;
        --out)           OUT_ROOT="$2"; shift 2 ;;
        --deps)          INSTALL_DEPS=1; shift ;;
        --check-deps)    CHECK_DEPS=1; shift ;;
        --ensure)        ENSURE_ONLY=1; shift ;;
        --stop-after-gn) STOP_AFTER_GN=1; shift ;;
        --dcheck)        BUILD_DCHECK=1; shift ;;
        -h|--help)
            sed -n '2,22p' "$0"
            exit 0
            ;;
        *) die "unknown option: $1" ;;
    esac
done

if [ "$CHECK_DEPS" -eq 1 ]; then
    missing=()
    for cmd in cmake ninja g++ git python3 curl patch tar bzip2 pkg-config; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("cmd:$cmd")
    done
    for hdr in /usr/include/X11/Xlib.h /usr/include/X11/Xlib-xcb.h /usr/include/xcb/xcb.h /usr/include/xcb/xinput.h; do
        [ -f "$hdr" ] || missing+=("header:$hdr")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        printf 'error: missing build dependencies: %s\n' "${missing[*]}" >&2
        printf "hint: run 'make deps' (requires sudo) to install required Debian/Ubuntu build packages.\n" >&2
        exit 1
    fi
    exit 0
fi

if [ "$INSTALL_DEPS" -eq 1 ]; then
    command -v apt-get >/dev/null 2>&1 || die "'make deps' supports Debian/Ubuntu (apt-get not found); install build tools and X11/CEF dev libraries via your distro package manager"
    SUDO=""
    if [ "$(id -u)" -ne 0 ]; then
        command -v sudo >/dev/null 2>&1 || die "sudo is required to install build packages"
        SUDO="sudo"
    fi
    APT_PKGS=(
        build-essential cmake ninja-build pkg-config git curl patch bzip2 tar xz-utils python3
        libx11-dev libx11-xcb-dev libxcb1-dev libxcb-shape0-dev libxcb-xfixes0-dev libxcb-xinput-dev libxi-dev
        libnss3-dev libatk1.0-dev libatk-bridge2.0-dev libcups2-dev libdrm-dev libgbm-dev
        libpango1.0-dev libasound2-dev libwayland-dev libxkbcommon-dev libva-dev bubblewrap texinfo pandoc
    )
    say "installing Debian/Ubuntu build dependencies via apt-get"
    $SUDO apt-get update
    $SUDO apt-get install -y "${APT_PKGS[@]}"
    CR_DEPS="${WORK_DIR}/code/chromium/src/build/install-build-deps.sh"
    if [ -f "$CR_DEPS" ]; then
        say "running Chromium install-build-deps.sh ($CR_DEPS)"
        $SUDO bash "$CR_DEPS" --no-prompt --no-arm --no-chromeos-fonts --no-nacl
    else
        say "Chromium checkout not yet present at $WORK_DIR/code/chromium/src; core ecef/CEF build deps installed"
    fi
    exit 0
fi

[ -f "$ARGS_GN" ] || die "GN args file not found: $ARGS_GN"
[ -x "${SCRIPT_DIR}/apply-cef-patches.sh" ] || [ -f "${SCRIPT_DIR}/apply-cef-patches.sh" ] \
    || die "apply-cef-patches.sh not found in $SCRIPT_DIR"

# Compute expected patch_set_sha256_16 identically to apply-cef-patches.sh.
mapfile -t _PATCHES < <(find "${SCRIPT_DIR}/patches" -maxdepth 1 -type f -name '*.patch' | LC_ALL=C sort)
if [ "${#_PATCHES[@]}" -eq 0 ]; then
    EXPECTED_PATCH_SHA="none"
else
    EXPECTED_PATCH_SHA="$(sha256sum "${_PATCHES[@]}" | awk '{print $1}' | sha256sum | cut -c1-16)"
fi

if [ "$ENSURE_ONLY" -eq 1 ]; then
    for _root in "$OUT_ROOT" "$(cd "$ECEF_SRC/.." && pwd -P)/ecef-deps/selfbuilt"; do
        [ -d "$_root" ] || continue
        for _cand in "$_root"/*/cef_binary_*_linux64; do
            [ -f "$_cand/cmake/FindCEF.cmake" ] || continue
            _m="$(dirname "$_cand")/BUILD-MANIFEST"
            [ -f "$_m" ] || continue
            _psha="$(awk '/^patch_set_sha256_16:/ {print $2; exit}' "$_m" || true)"
            if [ "$_psha" = "$EXPECTED_PATCH_SHA" ] \
                && grep -qE '^[[:space:]]*proprietary_codecs=true[[:space:]]*$' "$_m" \
                && grep -qE '^[[:space:]]*ffmpeg_branding="Chrome"[[:space:]]*$' "$_m"; then
                _bid="$(awk '/^build_id:/ {print $2; exit}' "$_m" || true)"
                say "matching self-built CEF found (${_bid:-unknown}, patch_set=${EXPECTED_PATCH_SHA}): $_cand"
                exit 0
            fi
        done
    done
    say "no matching self-built CEF found in ${OUT_ROOT} (need patch_set=${EXPECTED_PATCH_SHA}); starting from-source build"
fi

mkdir -p "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"
ARGS_GN="$(cd "$(dirname "$ARGS_GN")" && pwd -P)/$(basename "$ARGS_GN")"

DL="$WORK_DIR/code"
SRC="$DL/chromium/src"
DEPOT="$WORK_DIR/depot_tools"
AUTOMATE="$WORK_DIR/automate-git.py"
LOG="$WORK_DIR/build-cef.log"
mkdir -p "$DL"

export PATH="$DEPOT:$PATH"
export CHROME_HEADLESS=1
export GN_DEFINES='is_official_build=true use_sysroot=true symbol_level=1 is_cfi=false proprietary_codecs=true ffmpeg_branding="Chrome" use_vaapi=true'
export GN_OUT_CONFIGS="Release_GN_x64"
export CEF_ARCHIVE_FORMAT="tar.bz2"

COMMON_ARGS=(
    --download-dir="$DL"
    --depot-tools-dir="$DEPOT"
    --branch="$CEF_BRANCH"
    --checkout="$CEF_COMMIT"
    --no-chromium-history
    --x64-build
    --with-pgo-profiles
    --no-debug-build
    --minimal-distrib
    --build-target=cefsimple
    --build-log-file
    --no-distrib-docs
)

stamp() {
    ts > "$WORK_DIR/$1"
    say "=== $1 ==="
}

if [ "$STOP_AFTER_GN" -eq 0 ]; then
    exec > >(tee -a "$LOG") 2>&1
fi

say "START CEF ${CEF_BRANCH}@${CEF_COMMIT:0:7} (work=${WORK_DIR}, args=${ARGS_GN}, out=${OUT_ROOT})"

# --- Bootstrap depot_tools & automate-git.py ---
if [ ! -d "$DEPOT/.git" ]; then
    say "cloning depot_tools -> $DEPOT"
    git clone https://chromium.googlesource.com/chromium/tools/depot_tools.git "$DEPOT"
fi

if [ ! -f "$AUTOMATE" ]; then
    say "fetching automate-git.py (${CEF_COMMIT:0:7})"
    curl -fsSL "$AUTOMATE_URL" -o "$AUTOMATE"
    chmod +x "$AUTOMATE"
fi

# --- Stage 1: Checkout ---
if [ ! -f "$WORK_DIR/STAGE1_CHECKOUT_DONE" ]; then
    say "STAGE 1: checkout CEF + Chromium"
    python3 "$AUTOMATE" "${COMMON_ARGS[@]}" --no-build --no-distrib
    stamp STAGE1_CHECKOUT_DONE
fi

# --- Stage 1a: CEF gclient_hook (CEF's own Chromium patches + GN setup) ---
if [ ! -f "$WORK_DIR/STAGE1A_HOOK_DONE" ]; then
    say "STAGE 1a: CEF gclient_hook.py"
    (cd "$SRC/cef" && python3 tools/gclient_hook.py)
    stamp STAGE1A_HOOK_DONE
fi

# --- Stage 1b: Apply ecef patches (re-runs automatically when scripts/patches/ changes) ---
APPLIED_PATCH_SHA=""
if [ -f "$WORK_DIR/PATCH-MANIFEST" ]; then
    APPLIED_PATCH_SHA="$(awk '/^patch_set_sha256_16:/ {print $2; exit}' "$WORK_DIR/PATCH-MANIFEST" || true)"
fi

if [ ! -f "$WORK_DIR/STAGE1B_PATCHED" ] || [ "$APPLIED_PATCH_SHA" != "$EXPECTED_PATCH_SHA" ]; then
    say "STAGE 1b: apply ecef patches (expected=${EXPECTED_PATCH_SHA}, applied=${APPLIED_PATCH_SHA:-none})"
    bash "${SCRIPT_DIR}/apply-cef-patches.sh" \
        --cef-src "$SRC/cef" \
        --chromium-src "$SRC" \
        --patches-dir "${SCRIPT_DIR}/patches" \
        --manifest-out "$WORK_DIR/PATCH-MANIFEST"
    cat "$WORK_DIR/PATCH-MANIFEST"
    stamp STAGE1B_PATCHED
fi

PATCH_SHA8="$(awk '/^patch_set_sha256_16:/ {print substr($2,1,8); exit}' "$WORK_DIR/PATCH-MANIFEST")"

# --- Stage 2a: gn gen ---
cd "$SRC"
REL_OUT="${GN_OUT_DIR}"
mkdir -p "$REL_OUT"
if [ -f "$REL_OUT/args.gn" ] && ! diff -u <(awk NF "$ARGS_GN" | sort) <(awk NF "$REL_OUT/args.gn" | sort); then
    say "existing $REL_OUT/args.gn differs from pinned $ARGS_GN; updating to pinned args"
fi
cp "$ARGS_GN" "$REL_OUT/args.gn"

say "STAGE 2a: gn gen $REL_OUT"
gn gen "$REL_OUT"

if [ "$STOP_AFTER_GN" -eq 1 ]; then
    say "=== --stop-after-gn: resulting $REL_OUT/args.gn ==="
    cat "$REL_OUT/args.gn"
    say "=== resolved key GN args ==="
    for k in proprietary_codecs ffmpeg_branding enable_widevine use_vaapi chrome_pgo_phase use_thin_lto is_official_build; do
        val="$(gn args "$REL_OUT" --list="$k" --short 2>/dev/null || true)"
        printf '  %s\n' "${val:-$k (unavailable)}"
    done
    say "dry run complete (patch_set_sha8=${PATCH_SHA8})"
    exit 0
fi

# --- Stage 2b: autoninja build ---
say "STAGE 2b: autoninja -C $REL_OUT cefsimple chrome_sandbox"
autoninja -C "$REL_OUT" cefsimple chrome_sandbox
stamp STAGE2_RELEASE_BUILD_DONE

if [ "$BUILD_DCHECK" -eq 1 ]; then
    DC_OUT="out/Release_GN_x64_dcheck"
    mkdir -p "$DC_OUT"
    {
        cat "$ARGS_GN"
        echo "dcheck_always_on=true"
    } | sort -u > "$DC_OUT/args.gn"
    say "STAGE 2b (dcheck): gn gen + autoninja -C $DC_OUT"
    gn gen "$DC_OUT"
    autoninja -C "$DC_OUT" cefsimple chrome_sandbox
    stamp STAGE2_DCHECK_BUILD_DONE
fi

# --- Stage 3: make_distrib + portability audit + BUILD-MANIFEST + install ---
verify_and_manifest() {
    local VARIANT="$1" ID="$2" EXP="$3" DIST_DIR="$4" OUT_DIR="$5" VER="$6"
    local DIST_REL="${DIST_DIR}/Release"
    local CR_VER
    CR_VER="$(grep -m1 '^Chromium Version:' "$DIST_DIR/README.txt" 2>/dev/null | sed 's/^Chromium Version:[[:space:]]*//' || echo "unknown")"

    local AUDIT
    AUDIT="$(python3 - "$DIST_REL" <<'PY'
import os, re, subprocess, sys
d = sys.argv[1]
def vkey(v): return tuple(int(x) for x in v.split("."))
mg, mgx, rp = {}, {}, {}
for fn in sorted(os.listdir(d)):
    fp = os.path.join(d, fn)
    if not os.path.isfile(fp) or os.path.islink(fp):
        continue
    with open(fp, "rb") as f:
        if f.read(4) != b"\x7fELF":
            continue
    out = subprocess.check_output(["readelf", "-V", "-d", fp], text=True)
    gs = re.findall(r"Name:\s+GLIBC_([0-9.]+)", out)
    gxs = re.findall(r"Name:\s+GLIBCXX_([0-9.]+)", out)
    if gs:
        m = max(gs, key=vkey)
        assert vkey(m) <= (2, 41), f"{fn} GLIBC {m}"
        mg[fn] = m
    if gxs:
        m = max(gxs, key=vkey)
        assert vkey(m) <= (3, 4, 33), f"{fn} GLIBCXX {m}"
        mgx[fn] = m
    for line in out.splitlines():
        if "RPATH" in line or "RUNPATH" in line:
            assert "$ORIGIN" in line and "/usr/" not in line and "/home/" not in line, f"bad rpath {fn}: {line}"
            rp.setdefault(fn, []).append(line.strip())
    if fn != "libcef.so":
        dis = subprocess.check_output(["objdump", "-d", fp], text=True)
        hits = len(re.findall(r"%zmm\d+|\{%k[0-7]\}|\{z\}", dis))
        assert hits == 0, f"{fn} has {hits} AVX-512"
print(f"glibc_max: {mg}")
print(f"glibcxx_max: {mgx}")
print(f"rpath_runpath: {rp}")
PY
)"
    local HOST_HITS=0
    if [ -n "${HOME:-}" ] && [ "$HOME" != "/" ] && [ "$HOME" != "/root" ]; then
        HOST_HITS="$(strings "$DIST_REL/libcef.so" | grep -cF "$HOME" || true)"
    fi
    local UNSTRIP PGO_PROF ISA_FLAGS CLANG_VER CEF_SHA CR_SHA BUILD_DATE
    UNSTRIP="$(stat -c%s "$DIST_REL/libcef.so")"
    PGO_PROF="$(grep -oE 'chrome-linux-[^ ]+\.profdata' "$OUT_DIR/obj/cef/libcef.ninja" 2>/dev/null | head -n 1 || echo "none")"
    ISA_FLAGS="$(grep -oE -- '-m(arch|tune|avx|sse)[^ ]*' "$OUT_DIR/obj/cef/libcef_static.ninja" 2>/dev/null | sort -u | tr '\n' ' ' || true)"
    CLANG_VER="$("$SRC/third_party/llvm-build/Release+Asserts/bin/clang" --version | head -n 1)"
    CEF_SHA="$(git -C "$DL/cef" rev-parse HEAD 2>/dev/null || git -C "$SRC/cef" rev-parse HEAD)"
    CR_SHA="$(git -C "$SRC" rev-parse HEAD)"
    BUILD_DATE="$(ts)"

    cat > "$EXP/BUILD-MANIFEST" <<MANIFEST
build_id: ${ID}
variant: ${VARIANT}
build_date_utc: ${BUILD_DATE}
cef_version: ${VER}
cef_branch: ${CEF_BRANCH}
cef_commit: ${CEF_SHA}
chromium_version: ${CR_VER}
chromium_commit: ${CR_SHA}
target_platform: linux64 (x86_64)
toolchain_clang: ${CLANG_VER}
sysroot: chromium/src/build/linux/debian_bullseye_amd64-sysroot (use_sysroot=true)
pgo_profile: ${PGO_PROF}
isa_compiler_flags: ${ISA_FLAGS}(no -march=native, no global AVX/AVX2/AVX-512)

$(cat "$WORK_DIR/PATCH-MANIFEST")

verification:
$(printf '%s\n' "$AUDIT" | sed 's/^/  /')
  host_path_strings_in_libcef: ${HOST_HITS}
  libcef_unstripped_bytes: ${UNSTRIP}

gn_args:
$(sed 's/^/  /' "$OUT_DIR/args.gn")
MANIFEST

    (cd "$EXP" && sha256sum *.tar.bz2 args.gn BUILD-MANIFEST > SHA256SUMS)
}

say "STAGE 3: make_distrib (standard + minimal)"
REL_BD="$WORK_DIR/distrib_release"
rm -rf "$REL_BD"
mkdir -p "$REL_BD"
(cd "$SRC/cef/tools" && python3 make_distrib.py --output-dir="$REL_BD" --allow-partial --ninja-build --x64-build --no-docs)
(cd "$SRC/cef/tools" && python3 make_distrib.py --output-dir="$REL_BD" --allow-partial --ninja-build --x64-build --minimal --no-docs)

REL_DIST_DIR="$(find "$REL_BD" -maxdepth 1 -type d -name 'cef_binary_*_linux64' | head -n 1)"
[ -n "$REL_DIST_DIR" ] || die "make_distrib did not produce cef_binary_*_linux64 in $REL_BD"
REL_DIST_BN="$(basename "$REL_DIST_DIR")"
VER="${REL_DIST_BN#cef_binary_}"
VER="${VER%_linux64}"

DATE_TAG="$(date -u +%Y%m%d)"
REL_ARGS_HASH="$(sha256sum "$SRC/$REL_OUT/args.gn" | cut -c1-8)"
REL_ID="${DATE_TAG}-${REL_ARGS_HASH}-p${PATCH_SHA8}"
REL_INSTALL="${OUT_ROOT}/${VER}-${REL_ID}"

mkdir -p "$OUT_ROOT"
rm -rf "${REL_INSTALL}.staging.$$"
mkdir -p "${REL_INSTALL}.staging.$$"
cp -a "$REL_DIST_DIR" "${REL_INSTALL}.staging.$$/${REL_DIST_BN}"
cp -p "$REL_BD/cef_binary_${VER}_linux64.tar.bz2" "${REL_INSTALL}.staging.$$/"
cp -p "$REL_BD/cef_binary_${VER}_linux64_minimal.tar.bz2" "${REL_INSTALL}.staging.$$/"
cp -p "$SRC/$REL_OUT/args.gn" "${REL_INSTALL}.staging.$$/args.gn"

verify_and_manifest \
    "release (official+PGO+proprietary_codecs+vaapi+ecef-patches)" \
    "$REL_ID" \
    "${REL_INSTALL}.staging.$$" \
    "${REL_INSTALL}.staging.$$/${REL_DIST_BN}" \
    "$SRC/$REL_OUT" \
    "$VER"

rm -rf "$REL_INSTALL"
mv "${REL_INSTALL}.staging.$$" "$REL_INSTALL"
stamp STAGE3_DISTRIB_VERIFY_DONE

say "installed self-built CEF at ${REL_INSTALL}/${REL_DIST_BN}"
