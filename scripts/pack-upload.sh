#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Package a relocatable Debian 13 x86_64 prebuilt bundle of ecef
# (ecef-host, ecef-helper, ecef-module.so, Lisp, and self-built CEF runtime).
#
# Builds ecef binaries inside a Debian 13 (trixie) bwrap rootfs for glibc/libstdc++
# portability, strips debug info from runtime binaries/libcef.so, audits GLIBC/
# GLIBCXX/ISA/RPATH/host-paths, verifies relocation inside /opt/relocated-ecef,
# and writes BUILD-MANIFEST, PREBUILT.md, and SHA256SUMS.
#
# Usage:
#   pack-upload.sh --cef-root DIR --out DIR [options]
#
# Options:
#   --src DIR            ecef source tree (default: parent of scripts/)
#   --cef-root DIR       path to cef_binary_*_linux64 distribution [required]
#   --cef-manifest FILE  optional CEF BUILD-MANIFEST to embed
#   --out DIR            output bundle directory [required]
#   --deb13-run FILE     path to Debian 13 bwrap run.sh (default: auto-detect)
#   --version VER        bundle version label (default: ${ECEF_VERSION:-v1.0.0})
#   --channel CH         bundle channel label (default: ${DIST_CHANNEL:-release})
#   --build-id ID        unique build id (default: UTC date + short hash)
#   --keep-debug-cef     do not strip debug info from bundled libcef.so
#   -h, --help           show this help
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ECEF_SRC="$(cd "$SCRIPT_DIR/.." && pwd -P)"
CEF_ROOT=""
CEF_MANIFEST=""
OUT_DIR=""
DEB13_RUN=""
VERSION="${ECEF_VERSION:-v1.0.0}"
CHANNEL="${DIST_CHANNEL:-release}"
BUILD_ID=""
STRIP_CEF=1

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '>> [pack-upload] %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --src)            ECEF_SRC="$2"; shift 2 ;;
        --cef-root)       CEF_ROOT="$2"; shift 2 ;;
        --cef-manifest)   CEF_MANIFEST="$2"; shift 2 ;;
        --out)            OUT_DIR="$2"; shift 2 ;;
        --deb13-run)      DEB13_RUN="$2"; shift 2 ;;
        --version)        VERSION="$2"; shift 2 ;;
        --channel)        CHANNEL="$2"; shift 2 ;;
        --build-id)       BUILD_ID="$2"; shift 2 ;;
        --keep-debug-cef) STRIP_CEF=0; shift ;;
        -h|--help)
            sed -n '2,24p' "$0"
            exit 0
            ;;
        *) die "unknown option: $1" ;;
    esac
done

[ -n "$CEF_ROOT" ] || die "--cef-root is required"
[ -n "$OUT_DIR" ] || die "--out is required"
[ -d "$ECEF_SRC/lisp" ] || die "ecef source tree not found: $ECEF_SRC"
[ -f "$CEF_ROOT/cmake/FindCEF.cmake" ] || die "invalid --cef-root (missing cmake/FindCEF.cmake): $CEF_ROOT"
[ -f "$CEF_ROOT/Release/libcef.so" ] || die "invalid --cef-root (missing Release/libcef.so): $CEF_ROOT"

if [ -z "$DEB13_RUN" ]; then
    DEB13_RUN="${ECEF_DEB13_RUN:-}"
fi
if [ -z "$DEB13_RUN" ]; then
    for cand in "/opt/deb13/run.sh" "${HOME:-}/.cache/ecef/deb13/run.sh"; do
        if [ -x "$cand" ]; then
            DEB13_RUN="$cand"
            break
        fi
    done
fi
[ -n "$DEB13_RUN" ] || die "--deb13-run (or ECEF_DEB13_RUN) is required"
[ -x "$DEB13_RUN" ] || die "deb13 run.sh not executable: $DEB13_RUN"
DEB13_ROOTFS="$(cd "$(dirname "$DEB13_RUN")" && pwd -P)/rootfs"
[ -d "$DEB13_ROOTFS/etc" ] || die "deb13 rootfs not found next to $DEB13_RUN"

CEF_ROOT="$(cd "$CEF_ROOT" && pwd -P)"
ECEF_SRC="$(cd "$ECEF_SRC" && pwd -P)"

if [ -z "$CEF_MANIFEST" ] && [ -f "$(dirname "$CEF_ROOT")/BUILD-MANIFEST" ]; then
    CEF_MANIFEST="$(dirname "$CEF_ROOT")/BUILD-MANIFEST"
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/ecef-pack-work-XXXXXX")"
trap 'rm -rf "$WORK_TMP"' EXIT

mkdir -p "$WORK_TMP/src" "$WORK_TMP/build" "$WORK_TMP/stage"

say "copying ecef sources into isolated work dir"
BUNDLE_DOCS="AGENTS.md CHANGELOG.md CMakeLists.txt COPYING Makefile README.md"
for item in $BUNDLE_DOCS doc docs host lisp module protocol scripts tests; do
    if [ -e "$ECEF_SRC/$item" ]; then
        cp -a "$ECEF_SRC/$item" "$WORK_TMP/src/$item"
    fi
done
find "$WORK_TMP/src" -maxdepth 4 \
    \( -name "*.elc" -o -name "*.orig" -o -name "*.rej" -o -name "__pycache__" -o -name "proto-fuzz" -o -name "flake-history.jsonl" \) \
    -exec rm -rf {} +

if [ -z "$BUILD_ID" ]; then
    SRC_HASH="$( (cd "$WORK_TMP/src" && find host module protocol lisp -type f | LC_ALL=C sort | xargs sha256sum) | sha256sum | cut -c1-8 )"
    BUILD_ID="$(date -u +%Y%m%d)-${SRC_HASH}"
fi
BUNDLE_NAME="ecef"
BUNDLE_TAG="${VERSION}+${BUILD_ID}"

ECEF_IS_GIT=0
ECEF_GIT_TAG="none"
ECEF_GIT_COMMIT=""
ECEF_GIT_DIRTY="false"
ECEF_SOURCE_SHA256=""
if command -v git >/dev/null 2>&1 && git -C "$ECEF_SRC" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ECEF_IS_GIT=1
    ECEF_GIT_COMMIT="$(git -C "$ECEF_SRC" rev-parse HEAD 2>/dev/null || echo "unknown")"
    ECEF_GIT_TAG="$(git -C "$ECEF_SRC" describe --tags --exact-match 2>/dev/null || echo "none")"
    if [ -n "$(git -C "$ECEF_SRC" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
        ECEF_GIT_DIRTY="true"
    fi
else
    ECEF_SOURCE_SHA256="$( (cd "$WORK_TMP/src" && find . -type f | sed 's|^\./||' | LC_ALL=C sort | xargs sha256sum) | sha256sum | awk '{print $1}' )"
fi

say "building ecef-host, ecef-helper, and ecef-module.so inside Debian 13 rootfs (${BUNDLE_TAG})"
BWRAP_CEF_MANIFEST_ARGS=()
if [ -n "$CEF_MANIFEST" ] && [ -f "$CEF_MANIFEST" ]; then
    BWRAP_CEF_MANIFEST_ARGS=(--ro-bind "$CEF_MANIFEST" /work/BUILD-MANIFEST)
fi
bwrap \
    --bind "$DEB13_ROOTFS" / \
    --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run \
    --ro-bind /etc/resolv.conf /etc/resolv.conf \
    --bind "$WORK_TMP/src" /work/src \
    --bind "$WORK_TMP/build" /work/build \
    --ro-bind "$CEF_ROOT" /work/cef \
    "${BWRAP_CEF_MANIFEST_ARGS[@]}" \
    --unshare-user --uid 0 --gid 0 --unshare-pid --die-with-parent \
    --setenv HOME /root \
    --setenv PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    --setenv LC_ALL C.UTF-8 \
    --setenv LANG C.UTF-8 \
    --setenv ECEF_BUILD_VERSION "${VERSION}" \
    /bin/bash -euo pipefail -c '
        cmake -S /work/src -B /work/build -G Ninja \
            -DCMAKE_BUILD_TYPE=Release \
            -DCEF_ROOT=/work/cef \
            -DECEF_VERSION="${ECEF_BUILD_VERSION}" \
            -DCMAKE_C_FLAGS="-march=x86-64 -msse3 -ffile-prefix-map=/work=." \
            -DCMAKE_CXX_FLAGS="-march=x86-64 -msse3 -ffile-prefix-map=/work=."
        cmake --build /work/build --parallel "$(nproc)"
        cat /etc/debian_version > /work/build/DEB13_VERSION
        g++ --version | head -n 1 > /work/build/GCC_VERSION
        ldd --version | head -n 1 > /work/build/GLIBC_VERSION
    '

DEB13_VER="$(cat "$WORK_TMP/build/DEB13_VERSION")"
GCC_VER="$(cat "$WORK_TMP/build/GCC_VERSION")"
GLIBC_VER="$(cat "$WORK_TMP/build/GLIBC_VERSION")"

say "staging relocatable bundle"
STAGE="$WORK_TMP/stage"
mkdir -p "$STAGE/build/host" "$STAGE/build/module"

for item in $BUNDLE_DOCS doc docs host lisp module protocol scripts tests; do
    if [ -e "$WORK_TMP/src/$item" ]; then
        cp -a "$WORK_TMP/src/$item" "$STAGE/$item"
    fi
done
[ -f "$STAGE/doc/ecef.info" ] || die "missing doc/ecef.info (run 'make info' before packaging)"
[ -f "$STAGE/doc/ecef-dev.info" ] || die "missing doc/ecef-dev.info (run 'make info' with pandoc before packaging)"
[ -f "$STAGE/doc/dir" ] || die "missing doc/dir (run 'make info' with install-info before packaging)"
chmod 755 "$STAGE/scripts/check-runtime.sh" "$STAGE/scripts/pack-upload.sh" "$STAGE/scripts/fetch-widevine.sh"

for b in ecef-host ecef-helper; do
    cp -p "$WORK_TMP/build/host/$b" "$STAGE/build/host/$b"
    strip --strip-unneeded "$STAGE/build/host/$b"
done
cp -p "$WORK_TMP/build/module/ecef-module.so" "$STAGE/build/module/ecef-module.so"
strip --strip-unneeded "$STAGE/build/module/ecef-module.so"

say "copying CEF runtime binaries and resources into build/host/"
# Omit libvk_swiftshader.so + vk_swiftshader_icd.json: ecef is GPU-only
# (--disable-software-rasterizer) and libcef.so has no DT_NEEDED on SwiftShader.
for f in libcef.so libvulkan.so.1 v8_context_snapshot.bin chrome-sandbox; do
    cp -p "$CEF_ROOT/Release/$f" "$STAGE/build/host/$f"
done
for f in chrome_100_percent.pak chrome_200_percent.pak icudtl.dat resources.pak; do
    cp -p "$CEF_ROOT/Resources/$f" "$STAGE/build/host/$f"
done
cp -a "$CEF_ROOT/Resources/locales" "$STAGE/build/host/locales"

if [ "$STRIP_CEF" -eq 1 ]; then
    say "stripping unneeded symbols and debug info from bundled CEF binaries"
    for f in libcef.so libvulkan.so.1 chrome-sandbox; do
        strip --strip-unneeded "$STAGE/build/host/$f"
    done
fi

CEF_VER_LINE="$(grep -m1 '^CEF Version:' "$CEF_ROOT/README.txt" 2>/dev/null | sed 's/^CEF Version:[[:space:]]*//' || basename "$CEF_ROOT")"
CR_VER_LINE="$(grep -m1 '^Chromium Version:' "$CEF_ROOT/README.txt" 2>/dev/null | sed 's/^Chromium Version:[[:space:]]*//' || echo "unknown")"
CEF_PATCH_ID="unpatched"
if [ -n "$CEF_MANIFEST" ] && [ -f "$CEF_MANIFEST" ]; then
    _psha="$(awk '/^patch_set_sha256_16:/ {print substr($2,1,8); exit}' "$CEF_MANIFEST" || true)"
    [ -n "$_psha" ] && CEF_PATCH_ID="p${_psha}"
fi

BUNDLE_CHANNEL="${CHANNEL}"
case "$VERSION" in
    *dev*|*rc*)
        PREBUILT_TITLE="# ecef Prebuilt Dev Snapshot (${BUNDLE_TAG})"
        PREBUILT_STATUS="- **Pre-release snapshot (${BUNDLE_TAG})**: built against self-built CEF \`${CEF_PATCH_ID}\` with 7 minimal CEF/Chromium patches (see \`scripts/patches/\` and [docs/patches.md](docs/patches.md))."
        ;;
    *)
        PREBUILT_TITLE="# ecef ${VERSION} Prebuilt Bundle (${BUNDLE_TAG})"
        PREBUILT_STATUS="- **Release \`${VERSION}\`**: built against self-built CEF \`${CEF_PATCH_ID}\` with 7 minimal CEF/Chromium patches (see \`scripts/patches/\` and [docs/patches.md](docs/patches.md))."
        ;;
esac

say "writing PREBUILT.md"
cat > "$STAGE/PREBUILT.md" <<EOF
${PREBUILT_TITLE}

This is a **prebuilt bundle** (\`${BUNDLE_TAG}\`, channel: \`${BUNDLE_CHANNEL}\`) of \`ecef\`
(Emacs + self-built CEF \`${CEF_VER_LINE}\`, Chromium \`${CR_VER_LINE}\`) built
for **Debian 13 (trixie) x86_64**.

It includes a self-contained CEF runtime with VA-API hardware video decode and
**proprietary codecs** (H.264, HEVC, AAC) enabled. See \`BUILD-MANIFEST\` for
the exact source revisions, patch hashes, and GN arguments needed to reproduce
this build from source.

See [docs/compatibility.md](docs/compatibility.md) for the full platform/Web API compatibility matrix and
[docs/performance.md](docs/performance.md) for benchmark and verification results.

## Quick Start — X11 Emacs (and Wayland via Xwayland / EXWM)

1. **Copy this folder anywhere** on a Debian 13 (or newer) x86_64 Linux machine
   (symlinked paths are supported; no compilation required).

2. **Check system runtime libraries** (non-CEF system libraries):
   \`\`\`sh
   make check       # runs scripts/check-runtime.sh, verifies SHA256SUMS, and checks ecef-host
   \`\`\`
   If any system libraries are missing, run the printed \`sudo apt install ...\` command.
   Other convenience targets in this bundle's unified \`Makefile\`:
   - \`make\` — verifies the prebuilt matches \`scripts/patches/\` & CEF pin, prints the Emacs \`load-path\` snippet, and exits 0 without compiling
   - \`make help\` — lists all available targets
   - \`make version\` — prints \`ecef\`, CEF, Chromium, \`patch_set\`, and \`build_id\`
   - \`make clean-prebuilt\` — removes \`build/\` and \`BUILD-MANIFEST\` so a subsequent \`make\` rebuilds from source at this release's pinned CEF version
   - \`make fetch-widevine\` — download Google's proprietary Widevine CDM (L3) for local use

3. **Add \`ecef\` to your Emacs configuration** (GNU Emacs \`master\` / 32.0.50 with \`--with-modules\`;
   no-toolkit X11 recommended, Lucid/GTK X11 and EXWM also supported):
   \`\`\`elisp
   (add-to-list 'load-path "/path/to/ecef/lisp")
   (require 'ecef)
   \`\`\`

4. **Launch a browser buffer**:
   \`M-x ecef\` (or \`M-x ecef-browse-url\`)

## Quick Start — EWM (Wayland \`pwayl\` or PGTK Emacs)

1. Verify system libraries with \`sh scripts/check-runtime.sh\`.
2. Inside an EWM Wayland compositor session (\`ewm-mode\` active), load \`ecef\`
   with the same \`load-path\` + \`(require 'ecef)\`.
3. With \`ecef-embed-mode\` set to \`'auto\` (the default) or \`'ewm\`, \`ecef\`
   automatically launches \`ecef-host --wayland\` (\`wayland_app_id = "org.gnu.emacs.ecef"\`)
   and lets EWM manage native Wayland top-level CEF Views directly.

## Hardware Video Decode (VA-API)

VA-API hardware decode is enabled by default (\`ecef-hardware-video-decode\`
\`'auto\`). Run \`M-x ecef-video-selftest\` or \`M-x ecef-bug-report\` to inspect
active GL/VA-API status. Set \`(setq ecef-hardware-video-decode nil)\` to force
software decode if needed.

## Included Patches & Scope (${BUNDLE_TAG})

${PREBUILT_STATUS}
- **Included features**: native browser-side WebRTC/Notifications/PointerLock
  (\`CEF_HAS_NATIVE_BROWSER_APIS\`, zero main-world WebIDL monkeypatches), Chrome-like
  hidden-media freeze exemption (\`OnAudioStateChanged\` + \`OnMediaPlayingChanged\`),
  cursor-flicker & smooth-scroll/idle-CPU fixes, \`ecef-hardware-video-decode\`
  software-decode escape hatch, X11 click-isolation, visibility & \`GLXServerIDRes\`
  cleanup fixes, and extension-process cut.
- **Standalone PGTK Emacs without EWM**: out of scope (use X11 Emacs via
  Xwayland, or EWM with \`pwayl\`/PGTK Emacs).

## Sandbox (\`chrome-sandbox\` without SUID)

\`ecef-host\` enforces Chromium's sandbox by default using **unprivileged user
namespaces + seccomp-bpf** — no \`sudo\` or setuid-root \`chrome-sandbox\` is
required on standard Linux kernels (including Debian 13).

If your kernel or AppArmor profile disables unprivileged user namespaces
(e.g. Ubuntu 24.04+):
- **Recommended**: enable the bundled SUID helper once:
  \`\`\`sh
  sudo chown root:root build/host/chrome-sandbox && sudo chmod 4755 build/host/chrome-sandbox
  \`\`\`
- **Unsafe opt-out (testing only)**: pass \`--allow-no-sandbox\` via
  \`ecef-host-args\` or set \`ECEF_ALLOW_NO_SANDBOX=1\`. \`ecef-host\` refuses to
  run unsandboxed unless explicitly opted out.

## Widevine (DRM, Optional)

Public \`ecef\` bundles never include Google's proprietary Widevine CDM. To
enable Widevine L3 playback (for educational platforms and standard Widevine L3
streams), run from this extracted directory (no compiler or root required):

\`\`\`sh
make fetch-widevine
\`\`\`

This downloads the official Google Chrome Linux package directly from Google
onto your machine and extracts only \`WidevineCdm\` into
\`\${XDG_DATA_HOME:-~/.local/share}/ecef/WidevineCdm\`, which \`ecef\` detects
automatically. See \`README.md\` for terms, L3-only caveats, and removal
(\`make fetch-widevine WIDEVINE_ARGS=--remove\`).
EOF

say "running portability audit (GLIBC <= 2.41, GLIBCXX <= 3.4.33, no AVX-512, \$ORIGIN RPATHs, no host paths)"
AUDIT_OUT="$WORK_TMP/audit.txt"
python3 - "$STAGE" <<'PY' | tee "$AUDIT_OUT"
import os, re, subprocess, sys

stage = sys.argv[1]
MAX_GLIBC = (2, 41)
MAX_GLIBCXX = (3, 4, 33)

def vkey(v):
    return tuple(int(x) for x in v.split("."))

elfs = []
for sub in ("build/host", "build/module"):
    d = os.path.join(stage, sub)
    for fn in sorted(os.listdir(d)):
        fp = os.path.join(d, fn)
        if not os.path.isfile(fp) or os.path.islink(fp):
            continue
        with open(fp, "rb") as f:
            if f.read(4) == b"\x7fELF":
                elfs.append((os.path.relpath(fp, stage), fp))

assert elfs, "no ELF files found in staged bundle"

bad_glibc = []
bad_glibcxx = []
bad_rpath = []
bad_avx512 = []
bad_hostpath = []
glibc_report = {}
glibcxx_report = {}

zmm_re = re.compile(r"%zmm\d+|\{%k[0-7]\}|\{z\}")
home_bytes = os.environ.get("HOME", "").encode()
host_patterns = [rb"/work/(src|build|cef)"]
if home_bytes and home_bytes not in (b"/", b"/root"):
    host_patterns.append(re.escape(home_bytes))
host_re = re.compile(b"|".join(host_patterns))

for rel, fp in elfs:
    out = subprocess.check_output(["readelf", "-V", "-d", fp], text=True)
    glibcs = re.findall(r"Name:\s+GLIBC_([0-9.]+)", out)
    glibcxxs = re.findall(r"Name:\s+GLIBCXX_([0-9.]+)", out)
    if glibcs:
        mg = max(glibcs, key=vkey)
        glibc_report[rel] = mg
        if vkey(mg) > MAX_GLIBC:
            bad_glibc.append((rel, mg))
    if glibcxxs:
        mgx = max(glibcxxs, key=vkey)
        glibcxx_report[rel] = mgx
        if vkey(mgx) > MAX_GLIBCXX:
            bad_glibcxx.append((rel, mgx))
    for line in out.splitlines():
        if "RPATH" in line or "RUNPATH" in line:
            if "$ORIGIN" not in line or any(p in line for p in ("/work/", "/usr/", "/home/", "/tmp/")):
                bad_rpath.append((rel, line.strip()))
    # ISA scan on all non-libcef ELFs (libcef.so is verified separately: -msse3 + CPUID-dispatched kernels)
    if os.path.basename(fp) != "libcef.so":
        dis = subprocess.check_output(["objdump", "-d", fp], text=True)
        hits = len(zmm_re.findall(dis))
        if hits:
            bad_avx512.append((rel, hits))
    # Host path strings check on our compiled binaries
    if os.path.basename(fp) in ("ecef-host", "ecef-helper", "ecef-module.so", "libcef.so"):
        raw = subprocess.check_output(["strings", fp])
        m = host_re.search(raw)
        if m:
            bad_hostpath.append((rel, m.group(0).decode(errors="replace")))

# Optional local denylist scan ($ECEF_PUBLIC_DENYLIST: one regex per line,
# '#' comments, '!' allowlist regexes).
denylist_path = os.environ.get("ECEF_PUBLIC_DENYLIST", "")
deny_rules = []
allow_rules = []
if denylist_path and os.path.isfile(denylist_path):
    with open(denylist_path, "r", encoding="utf-8") as dfh:
        for raw_line in dfh:
            pat = raw_line.rstrip("\r\n")
            if not pat.strip() or pat.lstrip().startswith("#"):
                continue
            if pat.startswith("!"):
                allow_rules.append(re.compile(pat[1:]))
            else:
                deny_rules.append((pat, re.compile(pat)))

home_text_re = re.compile(r"/(?:home|Users)/(?!(?:user|you|alice|bob|example)/)[a-zA-Z0-9._-]+/")

# Check text files for leaked host paths or optional denylist matches
for root, dirs, files in os.walk(stage):
    dirs[:] = [d for d in dirs if d != "build"]
    for fn in files:
        fp = os.path.join(root, fn)
        if os.path.islink(fp):
            continue
        with open(fp, "rb") as f:
            data = f.read()
        if b"\x00" in data[:4096]:
            continue
        rel_txt = os.path.relpath(fp, stage)
        text = data.decode("utf-8", errors="replace")
        for lineno, line in enumerate(text.splitlines(), 1):
            if home_text_re.search(line):
                bad_hostpath.append((f"{rel_txt}:{lineno}", "host-home-path"))
            if deny_rules:
                allow_spans = None
                for pat, rx in deny_rules:
                    for m in rx.finditer(line):
                        m_start, m_end = m.span()
                        if allow_rules:
                            if allow_spans is None:
                                allow_spans = [
                                    am.span()
                                    for arx in allow_rules
                                    for am in arx.finditer(line)
                                ]
                            if any(a_s < m_end and m_start < a_e for a_s, a_e in allow_spans):
                                continue
                        bad_hostpath.append((f"{rel_txt}:{lineno}", f"denylist:{pat}"))
                        break

# Verify Widevine proprietary binary is NEVER bundled in the tarball.
for root, _, files in os.walk(stage):
    for fn in files:
        if fn == "libwidevinecdm.so":
            bad_hostpath.append((os.path.relpath(os.path.join(root, fn), stage), "forbidden:libwidevinecdm.so"))

print(f"elf_count: {len(elfs)}")
print(f"max_glibc: {glibc_report}")
print(f"max_glibcxx: {glibcxx_report}")
assert not bad_glibc, f"GLIBC > 2.41: {bad_glibc}"
assert not bad_glibcxx, f"GLIBCXX > 3.4.33: {bad_glibcxx}"
assert not bad_rpath, f"Non-$ORIGIN RPATH/RUNPATH: {bad_rpath}"
assert not bad_avx512, f"AVX-512 instructions found: {bad_avx512}"
assert not bad_hostpath, f"Host paths / confidential strings found: {bad_hostpath}"
print("portability_audit: PASS")
PY

say "writing BUILD-MANIFEST"
BUILD_DATE="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
{
    echo "bundle_name: ${BUNDLE_NAME}"
    echo "bundle_channel: ${BUNDLE_CHANNEL}"
    echo "bundle_version: ${BUNDLE_TAG}"
    echo "build_date_utc: ${BUILD_DATE}"
    if [ "$ECEF_IS_GIT" -eq 1 ]; then
        echo "ecef_git_tag: ${ECEF_GIT_TAG}"
        echo "ecef_git_commit: ${ECEF_GIT_COMMIT}"
        echo "ecef_git_dirty: ${ECEF_GIT_DIRTY}"
    else
        echo "ecef_source_sha256: ${ECEF_SOURCE_SHA256}"
    fi
    echo "cef_version: ${CEF_VER_LINE}"
    echo "chromium_version: ${CR_VER_LINE}"
    echo "deb13_rootfs_version: Debian ${DEB13_VER}"
    echo "deb13_compiler: ${GCC_VER}"
    echo "deb13_glibc: ${GLIBC_VER}"
    echo "ecef_compile_isa_flags: -march=x86-64 -msse3"
    echo "libcef_stripped_debug: ${STRIP_CEF}"
    echo "widevine_cdm_bundled: false"
    echo "audit_summary:"
    sed 's/^/  /' "$AUDIT_OUT"
    if [ -n "$CEF_MANIFEST" ] && [ -f "$CEF_MANIFEST" ]; then
        echo ""
        echo "# --- Embedded CEF BUILD-MANIFEST ---"
        grep -vE '^host_cpu_(vendor|model):' "$CEF_MANIFEST"
    fi
} > "$STAGE/BUILD-MANIFEST"

say "verifying relocated bundle at /opt/relocated-ecef inside Debian 13 bwrap"
bwrap \
    --bind "$DEB13_ROOTFS" / \
    --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run \
    --ro-bind "$STAGE" /opt/relocated-ecef \
    --ro-bind "$WORK_TMP/build" /opt/relocated-build \
    --unshare-user --uid 0 --gid 0 --unshare-pid --die-with-parent \
    --setenv HOME /root \
    --setenv PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    --setenv LC_ALL C.UTF-8 \
    --setenv LANG C.UTF-8 \
    /bin/bash -euo pipefail -c '
        cd /tmp
        sh /opt/relocated-ecef/scripts/check-runtime.sh
        env -u CEF_ROOT -u MAKEFLAGS make -C /opt/relocated-ecef
        env -u CEF_ROOT -u MAKEFLAGS make -C /opt/relocated-ecef help >/dev/null
        env -u CEF_ROOT -u MAKEFLAGS make -C /opt/relocated-ecef version
        /opt/relocated-ecef/build/host/ecef-host --version
        /opt/relocated-build/host/ecef-chromium-flags-test
        /opt/relocated-build/host/ecef-keys-test
        /opt/relocated-build/host/ecef-widevine-test
        emacs --batch -Q -L /opt/relocated-ecef/lisp --eval "(require '\''ecef)" --eval "(princ \"LISP_LOAD_OK\n\")"
    '

say "writing SHA256SUMS"
(
    cd "$STAGE"
    find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | xargs sha256sum > SHA256SUMS
)

OUT_PARENT="$(dirname "$OUT_DIR")"
mkdir -p "$OUT_PARENT"
FINAL_TMP="${OUT_DIR}.staging.$$"
rm -rf "$FINAL_TMP"
mv "$STAGE" "$FINAL_TMP"
rm -rf "$OUT_DIR"
mv "$FINAL_TMP" "$OUT_DIR"

say "bundle ready at $OUT_DIR ($(du -sh "$OUT_DIR" | cut -f1))"
