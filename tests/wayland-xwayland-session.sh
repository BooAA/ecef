#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Isolated real Wayland-session (headless gnome-shell/mutter/weston + Xwayland
# with WAYLAND_DISPLAY and XDG_SESSION_TYPE=wayland set) test-suite runner.
#
# Builds on tests/screencast/session.sh: private session/system D-Bus,
# PipeWire + WirePlumber, xdg-desktop-portal with dialog-less fake_screencast.py,
# headless Wayland compositor, and rootful Xwayland on a private display.
# Never touches :0, :20, ambient $DISPLAY, or uses pkill -f / killall.
#
# Usage:
#   tests/wayland-xwayland-session.sh [OPTIONS] [SUITE...]
#
# Default suites: video-pixels hwdec-mse screen-share-source cuj5 ime
set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
ROOT_DIR="$(dirname "$PROJ")"
SC_DIR="$TEST_DIR/screencast"

DEFAULT_SUITES=(video-pixels hwdec-mse screen-share-source cuj5 ime)

usage() {
  cat <<'EOF'
Usage: tests/wayland-xwayland-session.sh [OPTIONS] [SUITE...]

Run ecef test suites inside a private headless Wayland + Xwayland session with
WAYLAND_DISPLAY and XDG_SESSION_TYPE=wayland exported.

Options:
  --display :NNN        Xwayland display (must be in allowed ranges; never :0/:20/$DISPLAY)
  --compositor MODE     auto | gnome-shell | mutter | weston (default: auto)
  --emacs PATH          Emacs binary path
  --out DIR             Output directory (default: $ECEF_TEST_OUT_DIR or /tmp/ecef-wl-session-$$)
  --flake-history PATH  Append per-suite JSONL summary records to PATH
  --geometry WxH        Virtual monitor + Xwayland geometry (default: 1280x1024)
  --dry-run             Print resolved session plan and exit 0
  -h, --help            Show this help message

Default suites: video-pixels hwdec-mse screen-share-source cuj5 ime
EOF
}

DISP="${ECEF_TEST_DISPLAY:-}"
COMP_MODE="${ECEF_WAYLAND_COMPOSITOR:-auto}"
EMACS="${ECEF_TEST_EMACS:-${EMACS:-}}"
OUT="${ECEF_TEST_OUT_DIR:-}"
FLAKE_HISTORY="${ECEF_TEST_FLAKE_HISTORY:-}"
GEOM="1280x1024"
DRY_RUN=0
SUITES=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    --display)
      [ "$#" -ge 2 ] || { echo "ERROR: --display requires an argument" >&2; exit 2; }
      DISP="$2"; shift 2 ;;
    --display=*)
      DISP="${1#*=}"; shift ;;
    --compositor)
      [ "$#" -ge 2 ] || { echo "ERROR: --compositor requires an argument" >&2; exit 2; }
      COMP_MODE="$2"; shift 2 ;;
    --compositor=*)
      COMP_MODE="${1#*=}"; shift ;;
    --emacs)
      [ "$#" -ge 2 ] || { echo "ERROR: --emacs requires an argument" >&2; exit 2; }
      EMACS="$2"; shift 2 ;;
    --emacs=*)
      EMACS="${1#*=}"; shift ;;
    --out)
      [ "$#" -ge 2 ] || { echo "ERROR: --out requires an argument" >&2; exit 2; }
      OUT="$2"; shift 2 ;;
    --out=*)
      OUT="${1#*=}"; shift ;;
    --flake-history)
      [ "$#" -ge 2 ] || { echo "ERROR: --flake-history requires an argument" >&2; exit 2; }
      FLAKE_HISTORY="$2"; shift 2 ;;
    --flake-history=*)
      FLAKE_HISTORY="${1#*=}"; shift ;;
    --geometry)
      [ "$#" -ge 2 ] || { echo "ERROR: --geometry requires an argument" >&2; exit 2; }
      GEOM="$2"; shift 2 ;;
    --geometry=*)
      GEOM="${1#*=}"; shift ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; SUITES+=("$@"); break ;;
    -*)
      echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      SUITES+=("$1"); shift ;;
  esac
done

if [ "${#SUITES[@]}" -eq 0 ]; then
  SUITES=("${DEFAULT_SUITES[@]}")
fi

if [ -z "$EMACS" ]; then
  NOTK_CACHE="${ECEF_EWM_EMACS_DIR:-$HOME/.cache/ecef-test-emacs}/notk/bin/emacs"
  CAND="$ROOT_DIR/build-notk/src/emacs"
  if [ -x "$NOTK_CACHE" ]; then
    EMACS="$NOTK_CACHE"
  elif [ -x "$CAND" ]; then
    EMACS="$CAND"
  else
    EMACS="$(command -v emacs 2>/dev/null || echo "$CAND")"
  fi
fi

validate_display() {
  local d="$1"
  local num="${d#:}"
  num="${num%%.*}"
  if ! [[ "$d" =~ ^:[0-9]+(\.[0-9]+)?$ ]] || [ "$num" -eq 0 ] || [ "$num" -eq 20 ]; then
    echo "ERROR: refusing protected/invalid display '$d'" >&2
    return 1
  fi
  local cur="${DISPLAY:-}"
  local cur_norm="${cur%%.*}"
  if [ -n "$cur_norm" ] && [ ":$num" = "$cur_norm" ]; then
    echo "ERROR: refusing ambient display '$d'" >&2
    return 1
  fi
  if (( (num >= 61 && num <= 63) ||
        (num >= 120 && num <= 145) ||
        (num >= 150 && num <= 169) ||
        (num >= 170 && num <= 174) ||
        (num >= 183 && num <= 189) ||
        (num >= 190 && num <= 199) )); then
    printf ':%s' "$num"
    return 0
  fi
  echo "ERROR: display '$d' outside allowed ranges" >&2
  return 1
}

pick_free_display() {
  local n cur_norm=""
  [ -n "${DISPLAY:-}" ] && cur_norm="${DISPLAY%%.*}"
  for n in $(seq 190 199); do
    [ ":$n" = "$cur_norm" ] && continue
    if [ ! -e "/tmp/.X${n}-lock" ] && [ ! -S "/tmp/.X11-unix/X${n}" ]; then
      printf ':%d' "$n"
      return 0
    fi
  done
  echo "ERROR: no free display in :190-:199" >&2
  return 1
}

if [ -n "$DISP" ]; then
  DISP="$(validate_display "$DISP")" || exit 2
else
  DISP="$(pick_free_display)" || exit 2
fi

select_compositor() {
  case "$COMP_MODE" in
    auto)
      if command -v gnome-shell >/dev/null 2>&1; then echo "gnome-shell"; return 0; fi
      if command -v mutter >/dev/null 2>&1; then echo "mutter"; return 0; fi
      if command -v weston >/dev/null 2>&1; then echo "weston"; return 0; fi
      echo "none"
      ;;
    gnome-shell|mutter|weston)
      if command -v "$COMP_MODE" >/dev/null 2>&1; then echo "$COMP_MODE"; else echo "missing:$COMP_MODE"; fi
      ;;
    *)
      echo "invalid:$COMP_MODE"
      ;;
  esac
}

COMPOSITOR="$(select_compositor)"
OUT="${OUT:-/tmp/ecef-wl-session-$$}"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "COMPOSITOR=$COMPOSITOR"
  echo "DISPLAY=$DISP"
  echo "GEOMETRY=$GEOM"
  echo "EMACS=$EMACS"
  echo "OUT=$OUT"
  echo "SUITES=${SUITES[*]}"
  exit 0
fi

mkdir -p "$OUT"

record_skip_and_exit() {
  local reason="$1"
  echo "SKIP wayland-session $reason"
  for s in "${SUITES[@]}"; do
    local sdir="$OUT/$s"
    mkdir -p "$sdir"
    local rname="$s"
    [ "$s" = "cuj5" ] && rname="video"
    printf 'SKIP %s %s\n' "$s" "$reason" > "$sdir/$rname.result"
    printf 'SKIP %s %s\n' "$s" "$reason" > "$sdir/$s.log"
    if [ -n "$FLAKE_HISTORY" ]; then
      python3 - "$FLAKE_HISTORY" "$s" "$reason" <<'PY'
import datetime, json, sys
from pathlib import Path
p = Path(sys.argv[1])
p.parent.mkdir(parents=True, exist_ok=True)
rec = {
    "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "suite": f"{sys.argv[2]}@wayland-xwayland",
    "live_net": False,
    "status": "SKIP",
    "attempts": 1,
    "passes": 0,
    "fails": 0,
    "quarantined": 0,
    "flaky_checks": 0,
    "dur": 0.0,
    "skip_reason": sys.argv[3],
    "skip_lines": [f"SKIP {sys.argv[2]} {sys.argv[3]}"],
    "retry_fail_lines": [],
    "quarantined_lines": [],
}
with open(p, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(rec) + "\n")
PY
    fi
  done
  exit 0
}

case "$COMPOSITOR" in
  none)
    record_skip_and_exit "no headless Wayland compositor found (need gnome-shell, mutter, or weston)" ;;
  missing:*)
    record_skip_and_exit "requested Wayland compositor not installed: ${COMPOSITOR#missing:}" ;;
  invalid:*)
    echo "ERROR: invalid --compositor mode: ${COMPOSITOR#invalid:}" >&2; exit 2 ;;
esac

for tool in Xwayland xdpyinfo dbus-daemon; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    record_skip_and_exit "$tool not installed"
  fi
done

if [ ! -e /dev/dri/renderD128 ] && ! ls /dev/dri/renderD* >/dev/null 2>&1; then
  record_skip_and_exit "no /dev/dri/renderD* GPU render node"
fi

D="$OUT/session"
if [ "${#OUT}" -gt 80 ]; then
  RUN_DIR="/tmp/ecef-wl-$$"
  SHORT_RUN_DIR="$RUN_DIR"
else
  RUN_DIR="$D/run"
  SHORT_RUN_DIR=""
fi
mkdir -p "$D"/{home,data,config,cache,state,services,portals} "$RUN_DIR"
chmod 700 "$RUN_DIR"
: > "$D/pids"

cleanup() {
  if [ -f "$D/pids" ]; then
    for p in $(tac "$D/pids" 2>/dev/null || true); do
      kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
    done
    sleep 0.4
    for p in $(tac "$D/pids" 2>/dev/null || true); do
      kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true
    done
  fi
  for f in "$D"/*.pid; do
    [ -f "$f" ] || continue
    p="$(cat "$f" 2>/dev/null || true)"
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true
  done
  if [ -n "${SHORT_RUN_DIR:-}" ] && [ -d "$SHORT_RUN_DIR" ]; then
    rm -rf "$SHORT_RUN_DIR"
  fi
}
trap cleanup EXIT INT TERM

WL="ecef-wl-$$"
XDP="${XDP:-/usr/libexec/xdg-desktop-portal}"

cat > "$D/bus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=$RUN_DIR/bus</listen>
  <servicedir>$D/services</servicedir>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

cat > "$D/sysbus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <listen>unix:path=$RUN_DIR/sysbus</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

svc() {
  cat > "$D/services/$1.service" <<EOF
[D-BUS Service]
Name=$1
Exec=/bin/sh -c 'echo \$\$ > $D/$3.pid; exec $2 >> $D/$3.log 2>&1'
EOF
}

if [ -f "$SC_DIR/fake_screencast.py" ] && [ -x "$XDP" ]; then
  mkdir -p "$D/config/xdg-desktop-portal"
  printf '[preferred]\ndefault=fakescreencast\norg.freedesktop.impl.portal.ScreenCast=fakescreencast\n' \
    > "$D/config/xdg-desktop-portal/gnome-portals.conf"
  printf '[portal]\nDBusName=org.freedesktop.impl.portal.desktop.fakescreencast\nInterfaces=org.freedesktop.impl.portal.ScreenCast\nUseIn=gnome\n' \
    > "$D/portals/fakescreencast.portal"
  svc org.freedesktop.impl.portal.desktop.fakescreencast "python3 $SC_DIR/fake_screencast.py" fakescreencast
  svc org.freedesktop.portal.Desktop "env XDG_DESKTOP_PORTAL_DIR=$D/portals $XDP -v" xdp
  [ -x /usr/libexec/xdg-permission-store ] && svc org.freedesktop.impl.portal.PermissionStore "/usr/libexec/xdg-permission-store" permstore
  [ -x /usr/libexec/dconf-service ] && svc ca.desrt.dconf "/usr/libexec/dconf-service" dconf
fi

eval "$(python3 "$TEST_DIR/test_isolation.py" scrub-shell --no-audio)"
export HOME="$D/home"
export XDG_RUNTIME_DIR="$RUN_DIR"
export XDG_DATA_HOME="$D/data"
export XDG_CONFIG_HOME="$D/config"
export XDG_CACHE_HOME="$D/cache"
export XDG_STATE_HOME="$D/state"
export GSETTINGS_BACKEND=memory
export XDG_CURRENT_DESKTOP=GNOME
export XDG_SESSION_TYPE=wayland
export WAYLAND_DISPLAY="$WL"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$RUN_DIR/bus"
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$RUN_DIR/sysbus"
export PIPEWIRE_RUNTIME_DIR="$RUN_DIR"
export PIPEWIRE_REMOTE="pipewire-0"
export NO_AT_BRIDGE=1 GTK_A11Y=none GNOME_ACCESSIBILITY=0

setsid dbus-daemon --config-file="$D/sysbus.conf" --nofork --nopidfile >"$D/sysbus.log" 2>&1 &
echo $! >> "$D/pids"
for _ in $(seq 50); do [ -S "$RUN_DIR/sysbus" ] && break; sleep 0.1; done

setsid dbus-daemon --config-file="$D/bus.conf" --nofork --nopidfile >"$D/bus.log" 2>&1 &
echo $! >> "$D/pids"
for _ in $(seq 50); do [ -S "$RUN_DIR/bus" ] && break; sleep 0.1; done

if command -v pipewire >/dev/null 2>&1; then
  setsid pipewire > "$D/pipewire.log" 2>&1 &
  echo $! >> "$D/pids"
  for _ in $(seq 50); do [ -S "$RUN_DIR/pipewire-0" ] && break; sleep 0.1; done
fi
if command -v wireplumber >/dev/null 2>&1; then
  setsid wireplumber > "$D/wireplumber.log" 2>&1 &
  echo $! >> "$D/pids"
fi

W_PX="${GEOM%x*}"
H_PX="${GEOM#*x}"
case "$COMPOSITOR" in
  gnome-shell)
    setsid gnome-shell --headless --wayland --no-x11 --virtual-monitor "$GEOM" --wayland-display "$WL" \
      > "$D/compositor.log" 2>&1 & COMP_PID=$! ;;
  mutter)
    setsid mutter --headless --wayland --no-x11 --virtual-monitor "$GEOM" --wayland-display "$WL" \
      > "$D/compositor.log" 2>&1 & COMP_PID=$! ;;
  weston)
    setsid weston --backend=headless-backend.so --width="$W_PX" --height="$H_PX" --socket="$WL" \
      > "$D/compositor.log" 2>&1 & COMP_PID=$! ;;
esac
echo "$COMP_PID" >> "$D/pids"

for _ in $(seq 300); do
  [ -S "$RUN_DIR/$WL" ] && break
  kill -0 "$COMP_PID" 2>/dev/null || break
  sleep 0.1
done
if [ ! -S "$RUN_DIR/$WL" ]; then
  echo "FAIL harness-wayland $COMPOSITOR failed to create Wayland socket $WL" >&2
  tail -n 30 "$D/compositor.log" >&2 || true
  exit 1
fi

setsid Xwayland "$DISP" -geometry "$GEOM" -dpi 100 -nolisten tcp -noreset \
  > "$D/xw.log" 2>&1 & XW_PID=$!
echo "$XW_PID" >> "$D/pids"
for _ in $(seq 150); do
  DISPLAY="$DISP" xdpyinfo >/dev/null 2>&1 && break
  kill -0 "$XW_PID" 2>/dev/null || break
  sleep 0.1
done
if ! DISPLAY="$DISP" xdpyinfo >/dev/null 2>&1; then
  echo "FAIL harness-wayland Xwayland failed on $DISP" >&2
  tail -n 30 "$D/xw.log" >&2 || true
  exit 1
fi

if [ "$COMPOSITOR" = "gnome-shell" ] || [ "$COMPOSITOR" = "mutter" ]; then
  if [ -x "$XDP" ]; then
    python3 - <<'PY' || true
import sys, time
import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib
conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
try:
    conn.call_sync('org.gnome.Mutter.ScreenCast', '/org/gnome/Mutter/ScreenCast',
                   'org.freedesktop.DBus.Properties', 'GetAll',
                   GLib.Variant('(s)', ('org.gnome.Mutter.ScreenCast',)),
                   None, Gio.DBusCallFlags.NONE, 15000, None)
    conn.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus',
                   'org.freedesktop.DBus', 'StartServiceByName',
                   GLib.Variant('(su)', ('org.freedesktop.portal.Desktop', 0)),
                   None, Gio.DBusCallFlags.NONE, 30000, None)
except GLib.Error as e:
    print(f"portal activation warning: {e}", file=sys.stderr)
PY
  fi
fi

export DISPLAY="$DISP"
export ECEF_TEST_DISPLAY="$DISP"
export ECEF_TEST_EMACS="$EMACS"
export ECEF_TEST_KEEP_WAYLAND=1
export XDG_SESSION_TYPE=wayland
export WAYLAND_DISPLAY="$WL"

echo "[wayland-xwayland-session] compositor=$COMPOSITOR wayland=$WL display=$DISP suites=${SUITES[*]}"

ALL_OK=1
for s in "${SUITES[@]}"; do
  SDIR="$OUT/$s"
  mkdir -p "$SDIR"
  SLOG="$SDIR/$s.log"
  T0=$(date +%s)
  RNAME="$s"
  RC=0
  (
    export ECEF_TEST_OUT_DIR="$SDIR"
    export ECEF_TEST_DISPLAY="$DISP"
    export ECEF_TEST_EMACS="$EMACS"
    export ECEF_TEST_KEEP_WAYLAND=1
    export WAYLAND_DISPLAY="$WL"
    export XDG_SESSION_TYPE=wayland
    case "$s" in
      video-pixels)
        export ECEF_VIDEO_PIXELS_QUICK="${ECEF_VIDEO_PIXELS_QUICK:-1}"
        exec env -u DISPLAY "$TEST_DIR/run-test.sh" video-pixels
        ;;
      hwdec-mse)
        exec env -u DISPLAY "$TEST_DIR/run-test.sh" hwdec-mse
        ;;
      screen-share-source)
        export ECEF_TEST_WM="${ECEF_TEST_WM:-xfwm4}"
        exec env -u DISPLAY "$TEST_DIR/run-test.sh" screen-share-source
        ;;
      cuj5)
        exec env -u DISPLAY "$TEST_DIR/run-test.sh" video
        ;;
      ime)
        exec env -u DISPLAY "$TEST_DIR/ime-run.sh" ime
        ;;
      *)
        exec env -u DISPLAY "$TEST_DIR/run-test.sh" "$s"
        ;;
    esac
  ) > "$SLOG" 2>&1 || RC=$?
  [ "$s" = "cuj5" ] && RNAME="video"
  DUR=$(( $(date +%s) - T0 ))

  RFILE="$SDIR/$RNAME.result"
  PASS_CNT=0; FAIL_CNT=0; SKIP_CNT=0
  if [ -f "$RFILE" ]; then
    PASS_CNT="$(grep -c '^PASS ' "$RFILE" || true)"
    FAIL_CNT="$(grep -c '^FAIL ' "$RFILE" || true)"
    SKIP_CNT="$(grep -c '^SKIP ' "$RFILE" || true)"
  fi
  if [ "$RC" -ne 0 ] || [ "$FAIL_CNT" -gt 0 ] || { [ "$PASS_CNT" -eq 0 ] && [ "$SKIP_CNT" -eq 0 ]; }; then
    STATUS="FAIL"
    ALL_OK=0
  elif [ "$PASS_CNT" -eq 0 ] && [ "$SKIP_CNT" -gt 0 ]; then
    STATUS="SKIP"
  else
    STATUS="PASS"
  fi
  echo "  [$STATUS] $s@wayland-xwayland (${PASS_CNT} pass, ${FAIL_CNT} fail, ${SKIP_CNT} skip, ${DUR}s)"

  if [ -n "$FLAKE_HISTORY" ]; then
    python3 - "$FLAKE_HISTORY" "$s" "$STATUS" "$PASS_CNT" "$FAIL_CNT" "$DUR" "$RFILE" <<'PY'
import datetime, json, sys
from pathlib import Path
fh = Path(sys.argv[1])
suite, status, passes, fails, dur, rfile = (
    sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), float(sys.argv[6]), Path(sys.argv[7])
)
skip_lines = []
if rfile.is_file():
    skip_lines = [l for l in rfile.read_text(errors="replace").splitlines() if l.startswith("SKIP ")]
rec = {
    "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "suite": f"{suite}@wayland-xwayland",
    "live_net": False,
    "status": status,
    "attempts": 1,
    "passes": passes,
    "fails": fails,
    "quarantined": 0,
    "flaky_checks": 0,
    "dur": dur,
    "skip_reason": skip_lines[0][5:].strip() if (status == "SKIP" and skip_lines) else "",
    "skip_lines": skip_lines,
    "retry_fail_lines": [],
    "quarantined_lines": [],
}
fh.parent.mkdir(parents=True, exist_ok=True)
with open(fh, "a", encoding="utf-8") as f:
    f.write(json.dumps(rec) + "\n")
PY
  fi
done

[ "$ALL_OK" -eq 1 ] && exit 0 || exit 1
