#!/usr/bin/env bash
# tests/env/test-emacs.sh: build, adopt and check the pinned test environment.
#
# The release gate runs ecef against five Emacs / window-manager variants.
# This script builds each of them at the versions pinned in
# tests/env/versions.mk, so every developer tests against exactly what the
# gate was green on:
#
#   notk   no-toolkit X11 Emacs (platform tier 1)      $EMACS_DIR/notk/bin/emacs
#   pwayl  pwayl Emacs + private Skia (tier 2)         $EMACS_DIR/pwayl/bin/emacs
#   pgtk   PGTK Emacs (tier 3)                         $EMACS_DIR/pgtk/bin/emacs
#   ewm    EWM Lisp + libewm_core.so (tiers 2 and 3)   $ELPA_DIR/ewm/src
#   exwm   EXWM + xelb from GNU ELPA (tier 4)          $ELPA_DIR/{exwm,xelb}-*
#
# Usage:
#   test-emacs.sh build [VARIANT...]     build missing/stale variants (default: all)
#   test-emacs.sh check [--require] [VARIANT...]
#                                        report status; --require exits 1 if any
#                                        variant is missing or does not match pins
#   test-emacs.sh env                    print shell exports pointing the tests at
#                                        the configured dirs
#   test-emacs.sh deps                   install Debian/Ubuntu build packages (sudo)
#   test-emacs.sh --help
#
# Environment (all optional):
#   ECEF_EWM_EMACS_DIR  Emacs variants dir (default ${XDG_CACHE_HOME:-~/.cache}/ecef-test-emacs)
#   ECEF_TEST_ELPA      EWM/EXWM dir       (default ${XDG_CACHE_HOME:-~/.cache}/ecef-test-elpa)
#   JOBS                parallel build jobs (default: nproc)
#   SKIA_PREFIX         self-built Skia prefix (skips Debian .deb download for pwayl)
#   TEST_EMACS_FORCE=1  rebuild even when an existing build matches the pins
#
# Idempotent: a variant is skipped when its existing build matches the pins.
# "Matches" is checked from the artifact itself (the Emacs binary reports its
# commit and configure options; EWM is checked by commit + patch-set hash;
# EXWM by installed version + signature record), so builds made before this
# script existed are adopted instead of rebuilt. Every build or adoption
# writes a BUILD-MANIFEST next to the artifact. Nothing outside the two dirs
# is modified (no sudo, ~/.rustup, ~/.cargo or ~/.emacs.d), except by `deps`.
set -euo pipefail

ENV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$ENV_DIR/../.." && pwd -P)"
VERSIONS="$ENV_DIR/versions.mk"
PATCH_DIR="$ENV_DIR/patches"
CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
EMACS_DIR="${ECEF_EWM_EMACS_DIR:-$CACHE_HOME/ecef-test-emacs}"
ELPA_DIR="${ECEF_TEST_ELPA:-$CACHE_HOME/ecef-test-elpa}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
ALL_VARIANTS=(notk pwayl pgtk ewm exwm)

ts()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
say()  { printf '[%s] >> [test-emacs] %s\n' "$(ts)" "$*" >&2; }
die()  { printf 'error: [test-emacs] %s\n' "$*" >&2; exit 1; }

# --- Pins ------------------------------------------------------------------
# versions.mk is plain `NAME := value` lines shared with the Makefile.
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  name="${line%%:=*}"; val="${line#*:=}"
  name="${name//[[:space:]]/}"
  val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
  [[ "$name" =~ ^[A-Z0-9_]+$ ]] || die "bad line in $VERSIONS: $line"
  printf -v "$name" '%s' "$val"
done < "$VERSIONS"

# --- Helpers ---------------------------------------------------------------
os_id() { (. /etc/os-release 2>/dev/null && echo "${ID:-unknown}-${VERSION_ID:-${VERSION_CODENAME:-}}") || echo unknown; }

glibc_version() {
  local v
  v="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '/^glibc / {print $2; exit}')"
  [ -n "$v" ] || v="$(ldd --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+$' || true)"
  echo "${v:-unknown}"
}

# Returns 0 if system glibc >= $1 (major.minor), 1 otherwise (unknown passes through).
glibc_at_least() {
  local min="$1" v
  v="$(glibc_version)"
  [ "$v" != unknown ] || return 0
  awk -v v="$v" -v m="$min" 'BEGIN {
    split(v, a, "."); split(m, b, ".");
    exit !((a[1]+0 > b[1]+0) || (a[1]+0 == b[1]+0 && a[2]+0 >= b[2]+0))
  }'
}

find_skia_pc() {
  local root="$1" c
  for c in \
    "$root/lib/pkgconfig/skia.pc" \
    "$root/lib/x86_64-linux-gnu/pkgconfig/skia.pc" \
    "$root/usr/lib/x86_64-linux-gnu/pkgconfig/skia.pc"; do
    [ -f "$c" ] && { echo "$c"; return 0; }
  done
  return 1
}

skia_libdir_from_pc() {
  local pc="$1" dir lib
  dir="$(dirname "$pc")"
  lib="$(PKG_CONFIG_PATH="$dir" pkg-config --variable=libdir skia 2>/dev/null || true)"
  [ -n "$lib" ] || lib="$(dirname "$dir")"
  echo "$lib"
}

# Hash of the EWM patch set: sha256 over each patch's diff body (from the
# first "diff --git" line, so editing the WHY header does not force a
# rebuild), in sorted order, then sha256 of that list (single patch: the
# body's own sha256).
ewm_patches() { find "$PATCH_DIR" -maxdepth 1 -name 'ewm-*.patch' 2>/dev/null | LC_ALL=C sort; }
ewm_patch_sha() {
  local p list=()
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    list+=("$(sed -n '/^diff --git/,$p' "$p" | sha256sum | cut -d' ' -f1)")
  done < <(ewm_patches)
  case "${#list[@]}" in
    0) echo none ;;
    1) echo "${list[0]}" ;;
    *) printf '%s\n' "${list[@]}" | sha256sum | cut -d' ' -f1 ;;
  esac
}

# Fetch REPO at exactly COMMIT into DIR (shallow). Falls back to a deeper
# fetch of BRANCH when the server refuses fetch-by-SHA.
fetch_git() {
  local url="$1" commit="$2" dir="$3" branch="${4:-}"
  if [ -d "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" = "$commit" ]; then
    git -C "$dir" reset -q --hard "$commit"
    return 0
  fi
  rm -rf "$dir"; mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "$url"
  if ! git -C "$dir" fetch -q --depth 1 origin "$commit"; then
    [ -n "$branch" ] || die "cannot fetch $commit from $url"
    say "fetch-by-SHA refused; fetching $branch history"
    git -C "$dir" fetch -q --depth 500 origin "$branch"
  fi
  git -C "$dir" -c advice.detachedHead=false checkout -q "$commit" \
    || die "commit $commit not found in $url"
  [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ] || die "checkout of $commit failed"
}

fetch_file() {  # DEST SHA256 URL...
  local dest="$1" sha="$2" got url; shift 2
  if [ -f "$dest" ] && [ "$(sha256sum "$dest" | cut -d' ' -f1)" = "$sha" ]; then return 0; fi
  mkdir -p "$(dirname "$dest")"
  for url in "$@"; do
    say "downloading $url"
    # WHY: --speed-limit/--speed-time abort a stalled server after 20 s so
    # the next URL (mirror) is tried instead of hanging.
    if curl -fsSL --retry 1 --connect-timeout 20 --speed-limit 1024 --speed-time 20 \
        -o "$dest.part" "$url"; then
      got="$(sha256sum "$dest.part" | cut -d' ' -f1)"
      if [ "$got" = "$sha" ]; then mv "$dest.part" "$dest"; return 0; fi
      say "SHA-256 mismatch for $url: got $got, pinned $sha"
    fi
    rm -f "$dest.part"
  done
  die "could not download $(basename "$dest") with SHA-256 $sha from: $*"
}

fetch_unpinned() {  # DEST URL...   (for detached signatures: verified by gpg, not by hash)
  local dest="$1" url; shift
  [ -s "$dest" ] && return 0
  for url in "$@"; do
    curl -fsSL --retry 1 --connect-timeout 20 --speed-limit 1 --speed-time 20 -o "$dest" "$url" && [ -s "$dest" ] && return 0
  done
  rm -f "$dest"; die "could not download $(basename "$dest") from: $*"
}

urlenc() { printf '%s' "$1" | sed 's/~/%7E/g; s/+/%2B/g'; }

# Print "repo-version<TAB>configure-options<TAB>features" for an Emacs binary.
emacs_info() {
  "$1" -Q --batch --eval '(princ (format "%s\t%s\t%s" emacs-repository-version system-configuration-options system-configuration-features))' 2>/dev/null
}

# Strip machine-specific configure arguments (install prefix, rpath) before
# comparing against the pinned flags.
norm_opts() { sed -E "s/--prefix=[^ ]+ ?//; s/'LDFLAGS=[^']+' ?//; s/LDFLAGS=[^ ]+ ?//; s/  +/ /g; s/^ //; s/ $//" <<<"$1"; }

expected_opts() {
  case "$1" in
    notk)  echo "$NOTK_CONFIGURE" ;;
    pgtk)  echo "$PGTK_CONFIGURE" ;;
    pwayl) echo "$PWAYL_CONFIGURE CXX=$PWAYL_CXX 'CXXFLAGS=$PWAYL_CXXFLAGS'" ;;
  esac
}
expected_commit() { case "$1" in pwayl) echo "$PWAYL_COMMIT" ;; *) echo "$EMACS_COMMIT" ;; esac; }
expected_feature() { case "$1" in notk) echo X11 ;; pgtk) echo PGTK ;; pwayl) echo PWAYL ;; esac; }

# status_<variant> prints one line "OK|MISSING|STALE <detail>".
status_emacs() {
  local v="$1" bin="${2:-$EMACS_DIR/$1/bin/emacs}" info commit opts feats want
  [ -x "$bin" ] || { echo "MISSING $bin not found"; return; }
  info="$(emacs_info "$bin")" || { echo "STALE $bin does not run"; return; }
  IFS=$'\t' read -r commit opts feats <<<"$info"
  [ "$commit" = "$(expected_commit "$v")" ] || { echo "STALE $bin is commit ${commit:-?}, pinned $(expected_commit "$v")"; return; }
  want="$(expected_opts "$v")"
  [ "$(norm_opts "$opts")" = "$want" ] || { echo "STALE $bin configure options '$(norm_opts "$opts")' != pinned '$want'"; return; }
  [[ " $feats " == *" MODULES "* && " $feats " == *" $(expected_feature "$v") "* ]] \
    || { echo "STALE $bin lacks MODULES/$(expected_feature "$v")"; return; }
  if [ "$v" = pwayl ]; then
    local pc=""
    if [ -n "${SKIA_PREFIX:-}" ]; then
      pc="$(find_skia_pc "$SKIA_PREFIX" || true)"
      [ -n "$pc" ] && grep -q '^Name: skia$' "$pc" 2>/dev/null \
        || { echo "STALE skia.pc not found in SKIA_PREFIX=$SKIA_PREFIX"; return; }
    else
      pc="$EMACS_DIR/skia/usr/lib/x86_64-linux-gnu/pkgconfig/skia.pc"
      if ! grep -q "^Version: $SKIA_PC_VERSION\$" "$pc" 2>/dev/null; then
        local rec_prefix
        rec_prefix="$(awk -F': ' '/^skia_prefix: / {print $2; exit}' "$EMACS_DIR/pwayl/BUILD-MANIFEST" 2>/dev/null || true)"
        pc=""
        [ -n "$rec_prefix" ] && pc="$(find_skia_pc "$rec_prefix" || true)"
        [ -n "$pc" ] && grep -q '^Name: skia$' "$pc" 2>/dev/null \
          || { echo "STALE Skia $SKIA_PC_VERSION not found in $EMACS_DIR/skia"; return; }
      fi
    fi
  fi
  echo "OK $bin ($commit)$(feature_diff "$v" "$feats")"
}

# Prints " [WARN features differ from the gate: -X +Y; run 'make deps']" or nothing.
feature_diff() {
  local v="$1" have=" $2 " want f miss="" extra=""
  case "$v" in notk) want="$NOTK_FEATURES" ;; pgtk) want="$PGTK_FEATURES" ;; pwayl) want="$PWAYL_FEATURES" ;; esac
  for f in $want; do [[ "$have" == *" $f "* ]] || miss="$miss -$f"; done
  for f in $2; do [[ " $want " == *" $f "* ]] || extra="$extra +$f"; done
  [ -z "$miss$extra" ] || echo " [WARN features differ from the gate:$miss$extra; run 'make deps' and TEST_EMACS_FORCE=1]"
}
# Tier 1 Emacs: an explicit ECEF_TEST_EMACS wins, then the pinned build in
# EMACS_DIR, then a sibling ../build-notk checkout build (the layout the
# tests have always defaulted to). The first one that exists is checked.
notk_bin() {
  if [ -n "${ECEF_TEST_EMACS:-}" ]; then echo "$ECEF_TEST_EMACS"; return 0; fi
  local c
  for c in "$EMACS_DIR/notk/bin/emacs" "$ROOT_DIR/../build-notk/src/emacs"; do
    [ -x "$c" ] && { echo "$c"; return 0; }
  done
  echo "$EMACS_DIR/notk/bin/emacs"
}
status_notk()  { status_emacs notk "$(notk_bin)"; }
# Path actually used by tests when pinned notk is absent/stale (for check banner).
effective_notk_bin() {
  local b
  b="$(notk_bin)"
  if [ -x "$b" ]; then
    echo "$b"
  elif [ -n "${ECEF_TEST_EMACS:-}" ]; then
    echo "$ECEF_TEST_EMACS"
  else
    command -v emacs 2>/dev/null || echo "emacs on PATH (not found)"
  fi
}
status_pgtk()  { status_emacs pgtk; }
status_pwayl() { status_emacs pwayl; }

status_ewm() {
  local src="$ELPA_DIR/ewm/src" so stamp feats="${EWM_CARGO_FEATURES:-none}"
  so="$src/compositor/target/$EWM_CARGO_PROFILE/libewm_core.so"
  stamp="$ELPA_DIR/ewm/.built-$EWM_COMMIT-$(ewm_patch_sha)-${feats//,/+}"
  [ -f "$so" ] && [ -d "$src/lisp" ] || { echo "MISSING $so not found"; return; }
  [ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" = "$EWM_COMMIT" ] || { echo "STALE $src is not at $EWM_COMMIT"; return; }
  [ -f "$stamp" ] || { echo "STALE no build stamp for $EWM_COMMIT + current patch set (features: $feats)"; return; }
  echo "OK $so ($EWM_COMMIT, patches $(ewm_patch_sha | cut -c1-12), features $feats)"
}

status_exwm() {
  local p v d
  for p in xelb exwm; do
    if [ "$p" = xelb ]; then v="$XELB_VERSION"; else v="$EXWM_VERSION"; fi
    d="$ELPA_DIR/$p-$v"
    [ -f "$d/$p-autoloads.el" ] || { echo "MISSING $d not installed"; return; }
    grep -q '^Good signature' "$d.signed" 2>/dev/null || { echo "STALE $d has no GNU ELPA signature record"; return; }
  done
  # Other installed versions would shadow or mix with the pinned ones.
  for d in "$ELPA_DIR"/xelb-* "$ELPA_DIR"/exwm-*; do
    [ -d "$d" ] || continue
    case "$(basename "$d")" in "xelb-$XELB_VERSION"|"exwm-$EXWM_VERSION") ;; *) echo "STALE unexpected extra package $d"; return ;; esac
  done
  echo "OK xelb-$XELB_VERSION exwm-$EXWM_VERSION in $ELPA_DIR"
}

write_manifest() {  # FILE VARIANT KEY=VALUE...
  local f="$1" v="$2"; shift 2
  {
    echo "variant: $v"
    echo "recipe: $TEST_ENV_RECIPE"
    echo "built_at: $(ts)"
    echo "host_os: $(os_id)"
    echo "host_arch: $(uname -m)"
    local kv; for kv in "$@"; do echo "${kv%%=*}: ${kv#*=}"; done
  } > "$f.tmp"
  mv "$f.tmp" "$f"
}

manifest_emacs() {  # VARIANT ACTION SECONDS [EXTRA...]
  local v="$1" action="$2" secs="$3"; shift 3
  local bin="$EMACS_DIR/$v/bin/emacs" commit opts feats
  IFS=$'\t' read -r commit opts feats <<<"$(emacs_info "$bin")"
  write_manifest "$EMACS_DIR/$v/BUILD-MANIFEST" "$v" \
    "action=$action" "build_seconds=$secs" \
    "emacs_version=$("$bin" --version | head -n1)" \
    "repository_version=$commit" "configure_options=$opts" "features=$feats" \
    "cc=$(cc --version 2>/dev/null | head -n1)" "$@"
}

# --- Builders --------------------------------------------------------------
need_cmds() {
  local c miss=()
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || miss+=("$c"); done
  [ "${#miss[@]}" -eq 0 ] || die "missing tools: ${miss[*]} (run 'make deps')"
}

need_deb_extractor() {
  command -v dpkg-deb >/dev/null 2>&1 || need_cmds ar tar
}

extract_deb() {  # DEB DEST_DIR
  local deb="$1" dest="$2"
  if command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb -x "$deb" "$dest"
    return
  fi
  need_cmds ar tar
  local data comp=()
  data="$(ar t "$deb" | grep -E '^data\.tar(\.[^.]+)?$' | head -n1 || true)"
  [ -n "$data" ] || die "no data.tar.* member found in $deb"
  case "$data" in
    data.tar)     comp=() ;;
    data.tar.gz)  comp=(-z) ;;
    data.tar.xz)  comp=(-J) ;;
    data.tar.bz2) comp=(-j) ;;
    data.tar.zst) comp=(--zstd) ;;
    *)
      local tmp
      tmp="$(mktemp -d)"
      ar p "$deb" "$data" > "$tmp/$data" || { rm -rf "$tmp"; return 1; }
      tar -xf "$tmp/$data" -C "$dest" || { rm -rf "$tmp"; return 1; }
      rm -rf "$tmp"
      return
      ;;
  esac
  ar p "$deb" "$data" | tar -x "${comp[@]}" -C "$dest"
}

build_upstream_emacs() {  # notk|pgtk
  local v="$1" src="$EMACS_DIR/src/emacs" bld="$EMACS_DIR/build/$1" prefix="$EMACS_DIR/$1"
  local log="$EMACS_DIR/logs/$v.log" flags
  need_cmds git make gcc autoconf automake makeinfo pkg-config
  say "$v: fetching GNU Emacs $EMACS_COMMIT"
  fetch_git "$EMACS_GIT" "$EMACS_COMMIT" "$src"
  [ -x "$src/configure" ] || (cd "$src" && ./autogen.sh) >>"$log" 2>&1 || die "$v: autogen.sh failed (see $log)"
  if [ "$v" = notk ]; then flags="$NOTK_CONFIGURE"; else flags="$PGTK_CONFIGURE"; fi
  rm -rf "$bld" "$prefix"; mkdir -p "$bld"
  say "$v: configure $flags"
  # shellcheck disable=SC2086  # flags are a word list from versions.mk
  (cd "$bld" && "$src/configure" --prefix="$prefix" $flags) >>"$log" 2>&1 \
    || die "$v: configure failed (see $log; missing -dev packages? run 'make deps')"
  say "$v: make -j$JOBS"
  make -C "$bld" -j"$JOBS" >>"$log" 2>&1 || die "$v: build failed (see $log)"
  make -C "$bld" install >>"$log" 2>&1 || die "$v: install failed (see $log)"
}

install_skia() {
  local dl="$EMACS_DIR/downloads" sk="$EMACS_DIR/skia" lib pc
  lib="$sk/usr/lib/x86_64-linux-gnu"; pc="$lib/pkgconfig/skia.pc"
  if grep -q "^Version: $SKIA_PC_VERSION\$" "$pc" 2>/dev/null && grep -q "^prefix=$sk/usr\$" "$pc"; then
    return 0
  fi
  need_cmds curl
  need_deb_extractor
  fetch_file "$dl/$SKIA_LIB_DEB" "$SKIA_LIB_DEB_SHA256" "$SKIA_SNAPSHOT_URL/$(urlenc "$SKIA_LIB_DEB")"
  fetch_file "$dl/$SKIA_DEV_DEB" "$SKIA_DEV_DEB_SHA256" "$SKIA_SNAPSHOT_URL/$(urlenc "$SKIA_DEV_DEB")"
  rm -rf "$sk"; mkdir -p "$sk"
  extract_deb "$dl/$SKIA_LIB_DEB" "$sk"
  extract_deb "$dl/$SKIA_DEV_DEB" "$sk"
  # WHY: Debian's skia.pc points at /usr; relocate it to the private prefix.
  # Debian's headers include each other as "skia/core/...", which only
  # resolves through /usr/include in a system install, hence the extra -I.
  sed -i "s|^prefix=/usr\$|prefix=$sk/usr|" "$pc"
  sed -i 's|^Cflags:.*|Cflags: -I${includedir}/skia -I${includedir}|' "$pc"
  echo "$SKIA_DEB_VERSION" > "$sk/DEB-VERSION"
}

build_pwayl() {
  local src="$EMACS_DIR/src/pwayl" prefix="$EMACS_DIR/pwayl" log="$EMACS_DIR/logs/pwayl.log"
  local pc="" pc_dir lib
  if [ -n "${SKIA_PREFIX:-}" ]; then
    pc="$(find_skia_pc "$SKIA_PREFIX" || true)"
    [ -n "$pc" ] || die "pwayl: skia.pc not found under SKIA_PREFIX=$SKIA_PREFIX (see docs/testing.md, section 'Building the pwayl test Emacs')"
    pc_dir="$(dirname "$pc")"
    lib="$(skia_libdir_from_pc "$pc")"
    [ -e "$lib/libskia.so" ] || die "pwayl: libskia.so not found in $lib (from $pc)"
    need_cmds git make gcc g++ autoconf automake makeinfo pkg-config wayland-scanner
    say "pwayl: using Skia from SKIA_PREFIX=$SKIA_PREFIX ($lib)"
  else
    if ! glibc_at_least 2.43; then
      die "pwayl: Debian's prebuilt libskia146 requires glibc >= 2.43 (this system has $(glibc_version)); build Skia from source and set SKIA_PREFIX=/path/to/prefix (see docs/testing.md, section 'Building the pwayl test Emacs')"
    fi
    pc_dir="$EMACS_DIR/skia/usr/lib/x86_64-linux-gnu/pkgconfig"
    lib="$EMACS_DIR/skia/usr/lib/x86_64-linux-gnu"
    need_cmds git make gcc g++ autoconf automake makeinfo pkg-config wayland-scanner
    say "pwayl: installing Skia $SKIA_DEB_VERSION"
    install_skia
  fi
  say "pwayl: fetching $PWAYL_BRANCH at $PWAYL_COMMIT"
  fetch_git "$PWAYL_GIT" "$PWAYL_COMMIT" "$src" "$PWAYL_BRANCH"
  git -C "$src" clean -qfdx
  (cd "$src" && ./autogen.sh) >>"$log" 2>&1 || die "pwayl: autogen.sh failed (see $log)"
  rm -rf "$prefix"
  say "pwayl: configure $PWAYL_CONFIGURE"
  # WHY: built in the source tree like upstream's instructions; the rpath
  # lets the installed binary find the private libskia without LD_LIBRARY_PATH.
  # shellcheck disable=SC2086
  (cd "$src" && PKG_CONFIG_PATH="$pc_dir${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" ./configure --prefix="$prefix" $PWAYL_CONFIGURE \
      "LDFLAGS=-Wl,-rpath,$lib${LDFLAGS:+ $LDFLAGS}" "CXX=$PWAYL_CXX" "CXXFLAGS=$PWAYL_CXXFLAGS") >>"$log" 2>&1 \
    || die "pwayl: configure failed (see $log; needs xkbcommon >= 1.10, wayland-protocols >= 1.45, wayland-client >= 1.24)"
  say "pwayl: make -j$JOBS"
  make -C "$src" -j"$JOBS" >>"$log" 2>&1 || die "pwayl: build failed (see $log)"
  make -C "$src" install >>"$log" 2>&1 || die "pwayl: install failed (see $log)"
}

build_ewm() {
  local base="$ELPA_DIR/ewm" src="$ELPA_DIR/ewm/src" deps="$ELPA_DIR/ewm/deps"
  local log="$EMACS_DIR/logs/ewm.log" p feats="${EWM_CARGO_FEATURES:-none}"
  local -a cargo_args=(build --lib --locked -j"$JOBS")
  [ "$EWM_CARGO_PROFILE" = debug ] || cargo_args+=(--profile "$EWM_CARGO_PROFILE")
  [ -z "${EWM_CARGO_FEATURES:-}" ] || cargo_args+=(--features "$EWM_CARGO_FEATURES")
  need_cmds git curl pkg-config cc
  mkdir -p "$base" "$deps"
  say "ewm: fetching $EWM_COMMIT"
  fetch_git "$EWM_GIT" "$EWM_COMMIT" "$src"
  git -C "$src" clean -qfd -e compositor/target   # keep cargo's cache across rebuilds
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    say "ewm: applying $(basename "$p")"
    git -C "$src" apply "$p" >>"$log" 2>&1 || die "ewm: $(basename "$p") does not apply to $EWM_COMMIT"
  done < <(ewm_patches)

  # C libraries: use the system ones when installed (`make deps`); else unpack
  # the distro's -dev packages into a private sysroot (no root needed).
  local -a req_pcs=(libseat libinput libdisplay-info)
  local -a req_debs=(libseat-dev libseat1 libinput-dev libdisplay-info-dev)
  if [[ ",${EWM_CARGO_FEATURES:-}," == *,screencast,* ]]; then
    req_pcs+=(libpipewire-0.3 libspa-0.2)
    req_debs+=(libpipewire-0.3-dev libspa-0.2-dev)
  fi
  local extra_pc="" extra_lib="" need="" sysroot_miss=0
  local sysroot="$deps/sysroot" pc_dir="$deps/sysroot/usr/lib/x86_64-linux-gnu/pkgconfig" pc
  for p in "${req_pcs[@]}"; do
    if ! pkg-config --exists "$p" 2>/dev/null; then
      need="$need $p"
      [ -f "$pc_dir/$p.pc" ] || sysroot_miss=1
    fi
  done
  if [ -n "$need" ]; then
    if [ "$sysroot_miss" = 1 ]; then
      command -v apt-get >/dev/null 2>&1 || die "ewm: missing C libraries:$need (install their -dev packages)"
      say "ewm: missing$need; unpacking -dev packages into $sysroot (or run 'make deps')"
      need_deb_extractor
      mkdir -p "$deps/debs" "$sysroot"
      (cd "$deps/debs" && apt-get download "${req_debs[@]}") >>"$log" 2>&1 \
        || die "ewm: apt-get download failed; run 'make deps'"
      for p in "$deps/debs"/*.deb; do extract_deb "$p" "$sysroot"; done
      for pc in "$pc_dir"/*.pc; do
        [ -f "$pc" ] || continue
        sed -i "s|^prefix=/usr\$|prefix=$sysroot/usr|" "$pc"
      done
      # WHY: only the -dev packages are unpacked here; point their unversioned
      # .so names at the runtime libraries already installed system-wide.
      [ -e /usr/lib/x86_64-linux-gnu/libdisplay-info.so.3 ] && \
        ln -sf /usr/lib/x86_64-linux-gnu/libdisplay-info.so.3 "$sysroot/usr/lib/x86_64-linux-gnu/libdisplay-info.so"
      [ -e /usr/lib/x86_64-linux-gnu/libinput.so.10 ] && \
        ln -sf /usr/lib/x86_64-linux-gnu/libinput.so.10 "$sysroot/usr/lib/x86_64-linux-gnu/libinput.so"
      [ -e /usr/lib/x86_64-linux-gnu/libpipewire-0.3.so.0 ] && \
        ln -sf /usr/lib/x86_64-linux-gnu/libpipewire-0.3.so.0 "$sysroot/usr/lib/x86_64-linux-gnu/libpipewire-0.3.so"
      [ ! -e /usr/lib/x86_64-linux-gnu/libgbm.so ] && [ -e /usr/lib/x86_64-linux-gnu/libgbm.so.1 ] && \
        ln -sf /usr/lib/x86_64-linux-gnu/libgbm.so.1 "$sysroot/usr/lib/x86_64-linux-gnu/libgbm.so"
    fi
    extra_pc="$pc_dir"
    extra_lib="$sysroot/usr/lib/x86_64-linux-gnu"
  fi

  # Private rustup toolchain at the pinned version (never touches ~/.rustup or ~/.cargo).
  local rust_bin="" tc
  for tc in "$deps"/rustup/toolchains/*/bin; do
    [ -x "$tc/rustc" ] && "$tc/rustc" --version 2>/dev/null | grep -q "^rustc $RUST_TOOLCHAIN " && { rust_bin="$tc"; break; }
  done
  if [ -z "$rust_bin" ]; then
    local rustup="$deps/cargo/bin/rustup"
    if [ ! -x "$rustup" ]; then
      local init="$deps/rustup-init" url="https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init" want
      say "ewm: installing rustup + Rust $RUST_TOOLCHAIN into $deps"
      curl -fsSL --retry 3 -o "$init" "$url" || die "ewm: rustup-init download failed"
      want="$(curl -fsSL --retry 3 "$url.sha256" | cut -d' ' -f1)"
      [ "$(sha256sum "$init" | cut -d' ' -f1)" = "$want" ] || die "ewm: rustup-init checksum mismatch"
      chmod +x "$init"
      RUSTUP_HOME="$deps/rustup" CARGO_HOME="$deps/cargo" "$init" -y --no-modify-path \
        --profile minimal --default-toolchain "$RUST_TOOLCHAIN" >>"$log" 2>&1 || die "ewm: rustup-init failed (see $log)"
    else
      RUSTUP_HOME="$deps/rustup" CARGO_HOME="$deps/cargo" "$rustup" toolchain install "$RUST_TOOLCHAIN" \
        --profile minimal --no-self-update >>"$log" 2>&1 || die "ewm: rust $RUST_TOOLCHAIN install failed (see $log)"
    fi
    rust_bin="$(echo "$deps"/rustup/toolchains/"$RUST_TOOLCHAIN"-*/bin)"
    [ -x "$rust_bin/rustc" ] || die "ewm: Rust $RUST_TOOLCHAIN not found after install"
  fi

  say "ewm: cargo ${cargo_args[*]} (Rust $RUST_TOOLCHAIN)"
  (
    export PATH="$rust_bin:$PATH" RUSTUP_HOME="$deps/rustup" CARGO_HOME="$deps/cargo"
    export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
    if [ -n "$extra_pc" ]; then
      export PKG_CONFIG_PATH="$extra_pc${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
      export RUSTFLAGS="-L native=$extra_lib -C link-arg=-Wl,-rpath,$extra_lib"
    fi
    cd "$src/compositor" && cargo "${cargo_args[@]}"
  ) >>"$log" 2>&1 || die "ewm: cargo build failed (see $log)"
  [ -f "$src/compositor/target/$EWM_CARGO_PROFILE/libewm_core.so" ] || die "ewm: libewm_core.so not produced"
  touch "$base/.built-$EWM_COMMIT-$(ewm_patch_sha)-${feats//,/+}"
}

manifest_ewm() {  # ACTION SECONDS
  local base="$ELPA_DIR/ewm" so rustc=""
  so="$base/src/compositor/target/$EWM_CARGO_PROFILE/libewm_core.so"
  local tc; for tc in "$base"/deps/rustup/toolchains/*/bin/rustc; do
    [ -x "$tc" ] && rustc="$("$tc" --version)" && "$tc" --version | grep -q "^rustc $RUST_TOOLCHAIN " && break
  done
  write_manifest "$base/BUILD-MANIFEST" ewm "action=$1" "build_seconds=$2" \
    "git=$EWM_GIT" "commit=$EWM_COMMIT" "cargo_profile=$EWM_CARGO_PROFILE" \
    "cargo_features=${EWM_CARGO_FEATURES:-none}" \
    "rustc=${rustc:-system}" \
    "patches=$(ewm_patches | xargs -r -n1 basename | tr '\n' ' ')" \
    "patch_set_sha256=$(ewm_patch_sha)" \
    "libewm_core_sha256=$(sha256sum "$so" | cut -d' ' -f1)"
}

build_exwm() {
  local dl="$ELPA_DIR/downloads" emacs log="$EMACS_DIR/logs/exwm.log"
  emacs="$(notk_bin)"
  need_cmds curl gpg
  [ -x "$emacs" ] || die "exwm: needs the pinned no-toolkit Emacs first (make test-emacs-notk)"
  local p
  fetch_file "$dl/xelb-$XELB_VERSION.tar" "$XELB_TAR_SHA256" \
    "$ELPA_URL/xelb-$XELB_VERSION.tar" "$ELPA_MIRROR_URL/xelb-$XELB_VERSION.tar"
  fetch_file "$dl/exwm-$EXWM_VERSION.tar" "$EXWM_TAR_SHA256" \
    "$ELPA_URL/exwm-$EXWM_VERSION.tar" "$ELPA_MIRROR_URL/exwm-$EXWM_VERSION.tar"
  for p in "xelb-$XELB_VERSION" "exwm-$EXWM_VERSION"; do
    fetch_unpinned "$dl/$p.tar.sig" "$ELPA_URL/$p.tar.sig" "$ELPA_MIRROR_URL/$p.tar.sig"
  done
  rm -rf "$ELPA_DIR"/xelb-* "$ELPA_DIR"/exwm-*
  mkdir -p "$ELPA_DIR"
  # 1. OpenPGP check against the GNU ELPA keyring shipped with the pinned
  #    Emacs (etc/package-keyring.gpg), in a private GnuPG home.
  local gh="$ELPA_DIR/gnupg" keyring status keyid uid when
  keyring="$("$emacs" -Q --batch --eval '(princ (expand-file-name "package-keyring.gpg" data-directory))')"
  [ -f "$keyring" ] || die "exwm: $keyring not found"
  mkdir -p "$gh"; chmod 700 "$gh"
  gpg --batch --quiet --homedir "$gh" --import "$keyring" >>"$log" 2>&1 || die "exwm: keyring import failed (see $log)"
  for p in "xelb-$XELB_VERSION" "exwm-$EXWM_VERSION"; do
    status="$(gpg --batch --homedir "$gh" --status-fd 1 --verify "$dl/$p.tar.sig" "$dl/$p.tar" 2>>"$log")" \
      || die "exwm: BAD or missing GNU ELPA signature on $p.tar (see $log)"
    keyid="$(awk '$2=="GOODSIG"{print $3; exit}' <<<"$status")"
    uid="$(awk '$2=="GOODSIG"{$1=$2=$3=""; sub(/^ +/,""); print; exit}' <<<"$status")"
    when="$(awk '$2=="VALIDSIG"{print $5; exit}' <<<"$status")"
    [ -n "$keyid" ] || die "exwm: no good signature on $p.tar"
    # Same wording as the NAME-VERSION.signed record `package-install' writes.
    printf 'Good signature from %s %s (trust undefined) created at %s\n' \
      "${keyid: -16}" "$uid" "$(date -u -d "@$when" +%Y-%m-%dT%H:%M:%SZ)" > "$dl/$p.signed"
    say "exwm: $p.tar: good signature from ${keyid: -16} $uid"
  done
  # 2. Install the verified tarballs with package.el (byte-compiles with the
  #    pinned Emacs and writes autoloads), then keep the signature records.
  ECEF_ELPA="$ELPA_DIR" ECEF_DL="$dl" ECEF_PKGS="xelb-$XELB_VERSION exwm-$EXWM_VERSION" \
  "$emacs" -Q --batch --eval '
(progn
  (require (quote package))
  (setq package-user-dir (getenv "ECEF_ELPA") package-archives nil)
  (package-initialize)
  (dolist (p (split-string (getenv "ECEF_PKGS")))
    (package-install-file (expand-file-name (concat p ".tar") (getenv "ECEF_DL")))))' >>"$log" 2>&1 \
    || die "exwm: package install failed (see $log)"
  for p in "xelb-$XELB_VERSION" "exwm-$EXWM_VERSION"; do cp "$dl/$p.signed" "$ELPA_DIR/$p.signed"; done
  gpgconf --homedir "$gh" --kill gpg-agent >/dev/null 2>&1 || true
}

manifest_exwm() {  # ACTION SECONDS
  write_manifest "$ELPA_DIR/BUILD-MANIFEST.exwm" exwm "action=$1" "build_seconds=$2" \
    "xelb=$XELB_VERSION" "xelb_tar_sha256=$XELB_TAR_SHA256" \
    "exwm=$EXWM_VERSION" "exwm_tar_sha256=$EXWM_TAR_SHA256" \
    "signature=$(head -n1 "$ELPA_DIR/exwm-$EXWM_VERSION.signed" 2>/dev/null)" \
    "byte_compiled_with=$("$(notk_bin)" --version 2>/dev/null | head -n1)"
}

ensure_variant() {
  local v="$1" st t0 secs
  st="$(status_"$v")"
  if [ "$v" = notk ] && [ "$(notk_bin)" != "$EMACS_DIR/notk/bin/emacs" ]; then
    if [ "${st%% *}" = OK ]; then say "notk: using $(notk_bin) (matches pins)"; return 0; fi
    [ -z "${ECEF_TEST_EMACS:-}" ] || die "notk: ECEF_TEST_EMACS=$ECEF_TEST_EMACS does not match the pins (${st#* }); unset it to build the pinned Emacs"
  fi
  if [ "${st%% *}" = OK ] && [ "${TEST_EMACS_FORCE:-0}" != 1 ]; then
    local mf; case "$v" in ewm) mf="$ELPA_DIR/ewm/BUILD-MANIFEST" ;; exwm) mf="$ELPA_DIR/BUILD-MANIFEST.exwm" ;; *) mf="$EMACS_DIR/$v/BUILD-MANIFEST" ;; esac
    if [ ! -f "$mf" ]; then
      case "$v" in ewm) manifest_ewm adopted 0 ;; exwm) manifest_exwm adopted 0 ;; *) manifest_emacs "$v" adopted 0 ;; esac
      say "$v: existing build matches pins; adopted (manifest written)"
    else
      say "$v: up to date (${st#OK })"
    fi
    return 0
  fi
  say "$v: ${st%% *} (${st#* }); building"
  mkdir -p "$EMACS_DIR/logs"
  : > "$EMACS_DIR/logs/$v.log"
  t0="$(date +%s)"
  case "$v" in
    notk|pgtk) build_upstream_emacs "$v" ;;
    pwayl)     build_pwayl ;;
    ewm)       build_ewm ;;
    exwm)      build_exwm ;;
  esac
  secs=$(( $(date +%s) - t0 ))
  st="$(status_"$v")"
  [ "${st%% *}" = OK ] || die "$v: built but does not match pins: ${st#* }"
  case "$v" in
    ewm)   manifest_ewm built "$secs" ;;
    exwm)  manifest_exwm built "$secs" ;;
    pwayl)
      if [ -n "${SKIA_PREFIX:-}" ]; then
        manifest_emacs pwayl built "$secs" "git=$PWAYL_GIT" "branch=$PWAYL_BRANCH" "skia_prefix=$SKIA_PREFIX"
      else
        manifest_emacs pwayl built "$secs" "git=$PWAYL_GIT" "branch=$PWAYL_BRANCH" "skia_deb=$SKIA_DEB_VERSION"
      fi
      ;;
    *)     manifest_emacs "$v" built "$secs" "git=$EMACS_GIT" ;;
  esac
  say "$v: built in ${secs}s"
}

tier_of() { case "$1" in notk) echo "tier 1 (no-toolkit X11)" ;; pwayl) echo "tier 2 (pwayl + EWM)" ;; pgtk) echo "tier 3 (PGTK + EWM)" ;; ewm) echo "tiers 2-3 (EWM)" ;; exwm) echo "tier 4 (EXWM)" ;; esac; }

cmd_check() {
  local require=0 bad=() v st
  local -a vs=()
  for v in "$@"; do case "$v" in --require) require=1 ;; *) vs+=("$v") ;; esac; done
  [ "${#vs[@]}" -gt 0 ] || vs=("${ALL_VARIANTS[@]}")
  for v in "${vs[@]}"; do
    st="$(status_"$v")"
    printf '  %-6s %-8s %s\n' "$v" "${st%% *}" "${st#* }"
    [ "${st%% *}" = OK ] || bad+=("$v")
  done
  [ "${#bad[@]}" -eq 0 ] && return 0
  {
    echo
    echo "################################################################################"
    echo "#  TEST ENVIRONMENT INCOMPLETE: ${bad[*]}"
    for v in "${bad[@]}"; do
      if [ "$v" = notk ]; then
        echo "#    notk -> $(tier_of notk) suites run against an UNPINNED Emacs ($(effective_notk_bin))"
      else
        echo "#    $v -> $(tier_of "$v") suites will be SKIPPED"
      fi
    done
    echo "#  Run:  make test-emacs      (or: make test-emacs-${bad[0]})"
    echo "#  Dirs: ECEF_EWM_EMACS_DIR=$EMACS_DIR"
    echo "#        ECEF_TEST_ELPA=$ELPA_DIR"
    if [ "$require" = 1 ]; then
      echo "#  The release gate requires every variant; refusing to continue."
    fi
    echo "################################################################################"
  } >&2
  [ "$require" = 1 ] && return 1
  return 0
}

cmd_env() {
  printf 'export ECEF_EWM_EMACS_DIR=%q\n' "$EMACS_DIR"
  printf 'export ECEF_TEST_ELPA=%q\n' "$ELPA_DIR"
  printf 'export ECEF_EWM_CACHE=%q\n' "$ELPA_DIR/ewm"
  [ -x "$EMACS_DIR/notk/bin/emacs" ] && printf 'export ECEF_TEST_EMACS=%q\n' "$EMACS_DIR/notk/bin/emacs"
  [ -x "$EMACS_DIR/pgtk/bin/emacs" ] && printf 'export ECEF_TEST_EMACS_PGTK=%q\n' "$EMACS_DIR/pgtk/bin/emacs"
  [ -x "$EMACS_DIR/pwayl/bin/emacs" ] && printf 'export ECEF_TEST_EMACS_PWAYL=%q\n' "$EMACS_DIR/pwayl/bin/emacs"
  return 0
}

# Debian/Ubuntu package names for everything the five variants need.
DEPS_PKGS=(
  # toolchain + fetch
  build-essential git curl ca-certificates autoconf automake texinfo pkg-config
  gnupg dpkg-dev
  # GNU Emacs (all variants)
  libgnutls28-dev libncurses-dev libxml2-dev libgmp-dev zlib1g-dev
  libtree-sitter-dev libsqlite3-dev libharfbuzz-dev libfreetype-dev libfontconfig-dev
  libotf-dev libm17n-dev liblcms2-dev libacl1-dev libsystemd-dev libdbus-1-dev
  libgif-dev libjpeg-dev libpng-dev libtiff-dev libwebp-dev librsvg2-dev libxpm-dev
  libseccomp-dev libgpm-dev
  # no-toolkit X11
  libx11-dev libxext-dev libxrandr-dev libxinerama-dev libxi-dev libxfixes-dev
  libxrender-dev libcairo2-dev libxcb1-dev libx11-xcb-dev
  # PGTK
  libgtk-3-dev
  # pwayl (Skia itself is unpacked privately from pinned Debian packages)
  libwayland-dev wayland-protocols libxkbcommon-dev libepoxy-dev libegl-dev libgbm-dev
  libdrm-dev g++
  # EWM compositor (Rust toolchain is installed privately at the pinned version)
  libseat-dev libinput-dev libdisplay-info-dev libudev-dev libpixman-1-dev
  libpipewire-0.3-dev libspa-0.2-dev libclang-dev
)

cmd_deps() {
  command -v apt-get >/dev/null 2>&1 || die "'make deps' supports Debian/Ubuntu; install the equivalents of: ${DEPS_PKGS[*]}"
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then command -v sudo >/dev/null 2>&1 || die "sudo is required"; sudo=sudo; fi
  say "installing test-environment build packages via apt-get"
  $sudo apt-get install -y "${DEPS_PKGS[@]}"
}

main() {
  local cmd="${1:-build}"; [ $# -gt 0 ] && shift
  case "$cmd" in
    build)
      local -a vs=("$@"); [ "${#vs[@]}" -gt 0 ] || vs=("${ALL_VARIANTS[@]}")
      local v
      for v in "${vs[@]}"; do
        case " ${ALL_VARIANTS[*]} " in *" $v "*) ;; *) die "unknown variant: $v (${ALL_VARIANTS[*]})" ;; esac
      done
      say "Emacs dir: $EMACS_DIR"; say "ELPA dir:  $ELPA_DIR"
      for v in "${vs[@]}"; do ensure_variant "$v"; done
      cmd_check "${vs[@]}"
      ;;
    check) cmd_check "$@" ;;
    env)   cmd_env ;;
    deps)  cmd_deps ;;
    -h|--help|help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
    *) die "unknown command: $cmd (build, check, env, deps)" ;;
  esac
}

main "$@"
