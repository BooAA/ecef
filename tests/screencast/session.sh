#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Isolated GNOME Wayland desktop session for ecef's screen-share test:
# private D-Bus, PipeWire + WirePlumber, headless gnome-shell (virtual
# monitor), Xwayland on DISP, xdg-desktop-portal with a dialog-less
# ScreenCast backend (fake_screencast.py, records Mutter's primary monitor).
# Nothing touches the user's session.
#
#   session.sh start DIR DISP    (prints READY; writes DIR/env.sh)
#   session.sh stop DIR
set -u
cmd=$1; D=$2
HERE=$(cd "$(dirname "$0")" && pwd)
if [ "$cmd" = stop ]; then
  [ -f "$D/pids" ] && for p in $(tac "$D/pids"); do
    kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
  done
  sleep 0.5
  [ -f "$D/pids" ] && for p in $(tac "$D/pids"); do
    kill -KILL -"$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true
  done
  # Bus-activated services are children of the bus; they record their pids.
  for f in "$D"/*.pid; do
    [ -f "$f" ] || continue
    p="$(cat "$f" 2>/dev/null || true)"
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true
  done
  exit 0
fi
DISP=$3
XDP=${XDP:-/usr/libexec/xdg-desktop-portal}
WL=ecef-screencast-wl
mkdir -p "$D"/{home,run,data,config,cache,state,services,portals}
chmod 700 "$D/run"
: > "$D/pids"
cat > "$D/bus.conf" <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=$D/run/bus</listen>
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
  <listen>unix:path=$D/run/sysbus</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
svc() { # name exec-line logname
  cat > "$D/services/$1.service" <<EOF
[D-BUS Service]
Name=$1
Exec=/bin/sh -c 'echo \$\$ > $D/$3.pid; exec $2 >> $D/$3.log 2>&1'
EOF
}
mkdir -p "$D/config/xdg-desktop-portal"
printf '[preferred]\ndefault=fakescreencast\norg.freedesktop.impl.portal.ScreenCast=fakescreencast\n' \
  > "$D/config/xdg-desktop-portal/gnome-portals.conf"
printf '[portal]\nDBusName=org.freedesktop.impl.portal.desktop.fakescreencast\nInterfaces=org.freedesktop.impl.portal.ScreenCast\nUseIn=gnome\n' \
  > "$D/portals/fakescreencast.portal"
svc org.freedesktop.impl.portal.desktop.fakescreencast "python3 $HERE/fake_screencast.py" fakescreencast
svc org.freedesktop.portal.Desktop "env XDG_DESKTOP_PORTAL_DIR=$D/portals $XDP -v" xdp
svc org.freedesktop.impl.portal.PermissionStore "/usr/libexec/xdg-permission-store" permstore
svc ca.desrt.dconf "/usr/libexec/dconf-service" dconf

eval "$(python3 "$HERE/../test_isolation.py" scrub-shell --no-audio)"
export HOME=$D/home
export XDG_RUNTIME_DIR=$D/run XDG_DATA_HOME=$D/data XDG_CONFIG_HOME=$D/config XDG_CACHE_HOME=$D/cache XDG_STATE_HOME=$D/state
export GSETTINGS_BACKEND=memory
export XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_TYPE=wayland WAYLAND_DISPLAY=$WL
export DBUS_SESSION_BUS_ADDRESS=unix:path=$D/run/bus
# Isolate from the host system D-Bus with an empty private dbus-daemon so
# gnome-shell/wireplumber/xdg-desktop-portal connect cleanly yet receive instant
# ServiceUnknown instead of stalling 25s+ on RealtimeKit1/login1 under load.
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=$D/run/sysbus
export PIPEWIRE_RUNTIME_DIR=$D/run PIPEWIRE_REMOTE=pipewire-0
export NO_AT_BRIDGE=1 GTK_A11Y=none GNOME_ACCESSIBILITY=0
setsid dbus-daemon --config-file="$D/sysbus.conf" --nofork --nopidfile >"$D/sysbus.log" 2>&1 & echo $! >> "$D/pids"
for _ in $(seq 50); do [ -S "$D/run/sysbus" ] && break; sleep 0.1; done
setsid dbus-daemon --config-file="$D/bus.conf" --nofork --nopidfile >"$D/bus.log" 2>&1 & echo $! >> "$D/pids"
for _ in $(seq 50); do [ -S "$D/run/bus" ] && break; sleep 0.1; done
setsid pipewire > "$D/pipewire.log" 2>&1 & echo $! >> "$D/pids"
for _ in $(seq 50); do [ -S "$D/run/pipewire-0" ] && break; sleep 0.1; done
setsid wireplumber > "$D/wireplumber.log" 2>&1 & echo $! >> "$D/pids"
setsid gnome-shell --headless --wayland --no-x11 --virtual-monitor 1600x1000 --wayland-display $WL \
  > "$D/gs.log" 2>&1 & GS_PID=$!; echo "$GS_PID" >> "$D/pids"
for _ in $(seq 300); do
  [ -S "$D/run/$WL" ] && break
  kill -0 "$GS_PID" 2>/dev/null || break
  sleep 0.1
done
setsid Xwayland "$DISP" -geometry 1280x1024 -dpi 100 -nolisten tcp -noreset > "$D/xw.log" 2>&1 & XW_PID=$!; echo "$XW_PID" >> "$D/pids"
for _ in $(seq 100); do
  xdpyinfo -display "$DISP" >/dev/null 2>&1 && break
  kill -0 "$XW_PID" 2>/dev/null || break
  sleep 0.1
done
# Pre-activate Mutter ScreenCast + org.freedesktop.portal.Desktop and wait until
# org.freedesktop.portal.Desktop owns its bus name before printing READY.
python3 - <<'PY'
import sys, time
import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib
conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
conn.call_sync('org.gnome.Mutter.ScreenCast', '/org/gnome/Mutter/ScreenCast',
               'org.freedesktop.DBus.Properties', 'GetAll',
               GLib.Variant('(s)', ('org.gnome.Mutter.ScreenCast',)),
               None, Gio.DBusCallFlags.NONE, 15000, None)
try:
    conn.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus',
                   'org.freedesktop.DBus', 'StartServiceByName',
                   GLib.Variant('(su)', ('org.freedesktop.portal.Desktop', 0)),
                   None, Gio.DBusCallFlags.NONE, 45000, None)
except GLib.Error as e:
    print(f"StartServiceByName warning: {e}", file=sys.stderr)
deadline = time.monotonic() + 45.0
while time.monotonic() < deadline:
    has = conn.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus',
                         'org.freedesktop.DBus', 'NameHasOwner',
                         GLib.Variant('(s)', ('org.freedesktop.portal.Desktop',)),
                         None, Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
    if has:
        sys.exit(0)
    time.sleep(0.2)
print("org.freedesktop.portal.Desktop did not acquire bus name", file=sys.stderr)
sys.exit(1)
PY
PORTAL_OK=$?
{
  for v in HOME XDG_RUNTIME_DIR XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_CURRENT_DESKTOP \
           XDG_SESSION_TYPE WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS; do
    echo "export $v=${!v}"
  done
  echo "export DISPLAY=$DISP"
} > "$D/env.sh"
[ "$PORTAL_OK" -eq 0 ] && [ -S "$D/run/$WL" ] && xdpyinfo -display "$DISP" >/dev/null 2>&1 && echo READY || echo FAILED
