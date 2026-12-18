#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Check runtime shared-library dependencies of the prebuilt ecef bundle on
# Debian 13 (trixie) x86_64 and print one `sudo apt install ...` command for
# any missing system runtime packages.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)

soname_to_pkg() {
    case "$1" in
    libX11.so.6) echo "libx11-6" ;;
    libX11-xcb.so.1) echo "libx11-xcb1" ;;
    libXau.so.6) echo "libxau6" ;;
    libXcomposite.so.1) echo "libxcomposite1" ;;
    libXdamage.so.1) echo "libxdamage1" ;;
    libXdmcp.so.6) echo "libxdmcp6" ;;
    libXext.so.6) echo "libxext6" ;;
    libXfixes.so.3) echo "libxfixes3" ;;
    libXrandr.so.2) echo "libxrandr2" ;;
    libXrender.so.1) echo "libxrender1" ;;
    libasound.so.2) echo "libasound2t64" ;;
    libatk-1.0.so.0) echo "libatk1.0-0t64" ;;
    libatk-bridge-2.0.so.0) echo "libatk-bridge2.0-0t64" ;;
    libatspi.so.0) echo "libatspi2.0-0t64" ;;
    libc.so.6|libdl.so.2|libm.so.6|libpthread.so.0|libresolv.so.2) echo "libc6" ;;
    libcairo.so.2) echo "libcairo2" ;;
    libcups.so.2) echo "libcups2t64" ;;
    libdbus-1.so.3) echo "libdbus-1-3" ;;
    libdrm.so.2) echo "libdrm2" ;;
    libexpat.so.1) echo "libexpat1" ;;
    libffi.so.8) echo "libffi8" ;;
    libfontconfig.so.1) echo "libfontconfig1" ;;
    libfreetype.so.6) echo "libfreetype6" ;;
    libgbm.so.1) echo "libgbm1" ;;
    libgcc_s.so.1) echo "libgcc-s1" ;;
    libgio-2.0.so.0|libglib-2.0.so.0|libgmodule-2.0.so.0|libgobject-2.0.so.0) echo "libglib2.0-0t64" ;;
    libharfbuzz.so.0) echo "libharfbuzz0b" ;;
    libnspr4.so|libplc4.so|libplds4.so) echo "libnspr4" ;;
    libnss3.so|libnssutil3.so|libsmime3.so) echo "libnss3" ;;
    libpango-1.0.so.0|libpangocairo-1.0.so.0) echo "libpango-1.0-0" ;;
    libpcre2-8.so.0) echo "libpcre2-8-0" ;;
    libpixman-1.so.0) echo "libpixman-1-0" ;;
    libpng16.so.16) echo "libpng16-16t64" ;;
    libstdc++.so.6) echo "libstdc++6" ;;
    libudev.so.1) echo "libudev1" ;;
    libva.so.2) echo "libva2" ;;
    libva-drm.so.2) echo "libva-drm2" ;;
    libwayland-client.so.0) echo "libwayland-client0" ;;
    libwayland-server.so.0) echo "libwayland-server0" ;;
    libxcb.so.1) echo "libxcb1" ;;
    libxkbcommon.so.0) echo "libxkbcommon0" ;;
    libz.so.1) echo "zlib1g" ;;
    *) echo "" ;;
    esac
}

TARGETS=""
for f in \
    "$ROOT/build/host/ecef-host" \
    "$ROOT/build/host/ecef-helper" \
    "$ROOT/build/host/libcef.so" \
    "$ROOT/build/host/libvk_swiftshader.so" \
    "$ROOT/build/host/libvulkan.so.1" \
    "$ROOT/build/module/ecef-module.so"; do
    if [ -e "$f" ]; then
        TARGETS="$TARGETS
$f"
    fi
done

if [ -z "$TARGETS" ]; then
    echo "error: no prebuilt binaries found under $ROOT" >&2
    exit 1
fi

MISSING_SOS=""
BAD_CEF=""
IFS='
'
for bin in $TARGETS; do
    [ -n "$bin" ] || continue
    out=$(ldd "$bin" 2>&1 || true)
    miss=$(printf '%s\n' "$out" | awk '/=> not found/ { print $1 }')
    if [ -n "$miss" ]; then
        MISSING_SOS="$MISSING_SOS
$miss"
    fi
    if [ "$bin" = "$ROOT/build/host/ecef-host" ] || [ "$bin" = "$ROOT/build/host/ecef-helper" ]; then
        cef_line=$(printf '%s\n' "$out" | grep 'libcef\.so' || true)
        case "$cef_line" in
            *"$ROOT/build/host/libcef.so"*) ;;
            *) BAD_CEF="$BAD_CEF
$bin: $cef_line" ;;
        esac
    fi
done
unset IFS

if [ -n "$BAD_CEF" ]; then
    echo "ERROR: libcef.so did not resolve to the bundled copy:$BAD_CEF" >&2
    exit 1
fi

MISSING_SOS=$(printf '%s\n' "$MISSING_SOS" | awk 'NF' | sort -u)
if [ -z "$MISSING_SOS" ]; then
    echo "OK: all runtime libraries for ecef-host, ecef-helper, libcef.so, and ecef-module.so are present."
    exit 0
fi

PKGS=""
UNKNOWN=""
for so in $MISSING_SOS; do
    pkg=$(soname_to_pkg "$so")
    if [ -n "$pkg" ]; then
        PKGS="$PKGS
$pkg"
    else
        UNKNOWN="$UNKNOWN $so"
    fi
done

echo "Missing shared libraries:"
printf '  %s\n' $MISSING_SOS
PKGS=$(printf '%s\n' "$PKGS" | awk 'NF' | sort -u | tr '\n' ' ')
if [ -n "$PKGS" ]; then
    echo ""
    echo "Install missing Debian 13 runtime packages with:"
    echo "  sudo apt install $PKGS"
fi
if [ -n "$UNKNOWN" ]; then
    echo ""
    echo "Unmapped libraries (search with apt-file search):$UNKNOWN"
fi
exit 1
