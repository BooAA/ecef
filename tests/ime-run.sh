#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run an end-to-end IME test (default: ime) with a private fcitx5 + chewing
# input method server on the test display.
#
#   tests/ime-run.sh [NAME]            # NAME defaults to ime
#
# Everything is private: fcitx5 gets its own HOME/XDG_CONFIG_HOME under
# $ECEF_TEST_OUT_DIR/ime-home and its own DBus session bus (dbus-run-session),
# so the user's real fcitx5/IBus and configuration are never touched.
#
# Env knobs (plus everything tests/run-test.sh accepts):
#   ECEF_TEST_DISPLAY=:150          X display (gpu_x.py started if none runs there)
#   ECEF_TEST_IME_ONTHESPOT=1       fcitx5 XIM frontend on-the-spot preedit
#   ECEF_TEST_IME_NO_SERVER=1       do not start fcitx5 (XMODIFIERS still set)
#   ECEF_TEST_IME_RESTART=1         kill/restart fcitx5 mid-test (only ecef-host
#                                  gets XMODIFIERS=@im=fcitx via ECEF_TEST_HOST,
#                                  since Emacs XIM blocks in XSetICValues when its
#                                  server dies)
set -u

NAME="${1:-ime}"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
DISP="${ECEF_TEST_DISPLAY:-:150}"
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-ime-test-$$}"
IMEHOME="$OUT/ime-home"
export ECEF_TEST_DISPLAY="$DISP" ECEF_TEST_OUT_DIR="$OUT"

if [ -n "${DISPLAY:-}" ] && [ "$DISP" = "$DISPLAY" ]; then
  echo "refusing to run on your current display $DISP" >&2
  exit 2
fi
command -v fcitx5 >/dev/null || { echo "fcitx5 not installed" >&2; exit 2; }
command -v fcitx5-remote >/dev/null || { echo "fcitx5-remote not installed" >&2; exit 2; }
command -v dbus-run-session >/dev/null || { echo "dbus-run-session not installed" >&2; exit 2; }

mkdir -p "$IMEHOME/config/fcitx5/conf" "$IMEHOME/data" "$IMEHOME/cache" "$IMEHOME/state"
cat > "$IMEHOME/config/fcitx5/profile" <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=chewing

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=chewing
Layout=

[GroupOrder]
0=Default
EOF

if [ "${ECEF_TEST_IME_ONTHESPOT:-1}" = 1 ]; then OTS=True; else OTS=False; fi
printf 'UseOnTheSpot=%s\n' "$OTS" > "$IMEHOME/config/fcitx5/conf/xim.conf"

GPUX_PID=""
if ! DISPLAY="$DISP" xdpyinfo >/dev/null 2>&1; then
  env -u DISPLAY python3 "$TEST_DIR/gpu_x.py" serve "$DISP" >/dev/null 2>&1 &
  GPUX_PID=$!
  for _ in $(seq 600); do
    kill -0 "$GPUX_PID" 2>/dev/null || break
    python3 "$TEST_DIR/gpu_x.py" check "$DISP" >/dev/null 2>&1 && break
    sleep 0.1
  done
  if ! DISPLAY="$DISP" xdpyinfo >/dev/null 2>&1; then
    echo "failed to start GPU X server on $DISP" >&2
    [ -n "$GPUX_PID" ] && { kill "$GPUX_PID" 2>/dev/null; wait "$GPUX_PID" 2>/dev/null; }
    exit 1
  fi
fi

# Bare session bus: no service activation (portals, a11y, ...).
cat > "$IMEHOME/session.conf" <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF

if [ -n "${ECEF_TEST_IME_RESTART:-}" ]; then
  HOST_BIN="${ECEF_TEST_HOST:-$PROJ/build/host/ecef-host}"
  printf '#!/bin/sh\nXMODIFIERS=@im=fcitx exec "%s" "$@"\n' "$HOST_BIN" > "$IMEHOME/ecef-host-xim"
  chmod +x "$IMEHOME/ecef-host-xim"
  export ECEF_TEST_HOST="$IMEHOME/ecef-host-xim"
fi

export ECEF_TEST_IME_HOME="$IMEHOME" ECEF_TEST_DIR="$TEST_DIR" ECEF_TEST_IME_NAME="$NAME"
# Scrub ambient desktop/session/toolkit/audio vars before launching private dbus + fcitx5.
eval "$(python3 "$TEST_DIR/test_isolation.py" scrub-shell --keep-home --preserve-xauth)"
dbus-run-session --config-file="$IMEHOME/session.conf" -- bash -c '
  FPID=""
  if [ -z "${ECEF_TEST_IME_NO_SERVER:-}" ]; then
    env DISPLAY="$ECEF_TEST_DISPLAY" HOME="$ECEF_TEST_IME_HOME" \
        XDG_CONFIG_HOME="$ECEF_TEST_IME_HOME/config" \
        XDG_DATA_HOME="$ECEF_TEST_IME_HOME/data" \
        XDG_CACHE_HOME="$ECEF_TEST_IME_HOME/cache" \
        XDG_STATE_HOME="$ECEF_TEST_IME_HOME/state" \
        fcitx5 --disable=wayland,waylandim,kimpanel,notificationitem \
        > "$ECEF_TEST_OUT_DIR/fcitx5.log" 2>&1 &
    FPID=$!
    for _ in $(seq 100); do
      DISPLAY="$ECEF_TEST_DISPLAY" xprop -root XIM_SERVERS 2>/dev/null | grep -q "@server=fcitx" && \
        fcitx5-remote >/dev/null 2>&1 && break
      sleep 0.1
    done
    sleep 0.4
    echo "[ime-run] fcitx5 pid $FPID: $(DISPLAY="$ECEF_TEST_DISPLAY" xprop -root XIM_SERVERS 2>/dev/null)" >&2
  fi
  if [ -n "${ECEF_TEST_IME_LOCALE:-}" ]; then
    export LANG="$ECEF_TEST_IME_LOCALE" LC_ALL="$ECEF_TEST_IME_LOCALE"
  elif [ "$ECEF_TEST_IME_NAME" = ime ] && locale -a 2>/dev/null | grep -qi "^ja_JP\.utf"; then
    export LANG=ja_JP.UTF-8 LC_ALL=ja_JP.UTF-8
  fi
  export XMODIFIERS=@im=fcitx
  [ -n "${ECEF_TEST_IME_RESTART:-}" ] && unset XMODIFIERS
  export ECEF_TEST_IME_FCITX_PID="$FPID"
  "$ECEF_TEST_DIR/run-test.sh" "$ECEF_TEST_IME_NAME"
  RC=$?
  if [ -n "$FPID" ]; then kill "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; fi
  exit $RC
'
RC=$?
[ -n "$GPUX_PID" ] && { kill "$GPUX_PID" 2>/dev/null; wait "$GPUX_PID" 2>/dev/null; }
exit $RC
