#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""fake_screencast.py: an org.freedesktop.impl.portal.ScreenCast backend without a dialog.

Start() records the primary monitor through Mutter's own org.gnome.Mutter.ScreenCast API
(what xdg-desktop-portal-gnome does after the user picked a monitor in its dialog) and
returns the PipeWire node, so getDisplayMedia() can be tested end to end in a headless
gnome-shell session where nobody can click the portal dialog."""
import sys
import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib

BUS_NAME = 'org.freedesktop.impl.portal.desktop.fakescreencast'
XML = '''<node><interface name="org.freedesktop.impl.portal.ScreenCast">
<method name="CreateSession"><arg type="o" direction="in"/><arg type="o" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="u" direction="out"/><arg type="a{sv}" direction="out"/></method>
<method name="SelectSources"><arg type="o" direction="in"/><arg type="o" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="u" direction="out"/><arg type="a{sv}" direction="out"/></method>
<method name="Start"><arg type="o" direction="in"/><arg type="o" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="u" direction="out"/><arg type="a{sv}" direction="out"/></method>
<property name="AvailableSourceTypes" type="u" access="read"/>
<property name="AvailableCursorModes" type="u" access="read"/>
<property name="version" type="u" access="read"/>
</interface></node>'''


def log(*a):
    print('fake_screencast:', *a, file=sys.stderr, flush=True)


def on_call(conn, sender, path, iface, method, params, inv):
    log(method, params.unpack()[1:3] if method != 'Start' else params.unpack()[1:4])
    if method in ('CreateSession', 'SelectSources'):
        inv.return_value(GLib.Variant('(ua{sv})', (0, {})))
        return
    # Start: record the primary monitor with Mutter.
    mutter = Gio.DBusProxy.new_sync(conn, Gio.DBusProxyFlags.NONE, None, 'org.gnome.Mutter.ScreenCast',
                                    '/org/gnome/Mutter/ScreenCast', 'org.gnome.Mutter.ScreenCast', None)
    session_path = mutter.call_sync('CreateSession', GLib.Variant('(a{sv})', ({},)), 0, 5000, None).unpack()[0]
    session = Gio.DBusProxy.new_sync(conn, Gio.DBusProxyFlags.NONE, None, 'org.gnome.Mutter.ScreenCast',
                                     session_path, 'org.gnome.Mutter.ScreenCast.Session', None)
    stream_path = session.call_sync('RecordMonitor', GLib.Variant('(sa{sv})', ('', {'cursor-mode': GLib.Variant('u', 1)})),
                                    0, 5000, None).unpack()[0]

    def on_stream_added(c, s, p, i, n, signal_params):
        node = signal_params.unpack()[0]
        log('PipeWire node', node, 'for', stream_path)
        inv.return_value(GLib.Variant('(ua{sv})', (0, {
            'streams': GLib.Variant('a(ua{sv})', [(node, {'source_type': GLib.Variant('u', 1)})])})))
    conn.signal_subscribe('org.gnome.Mutter.ScreenCast', 'org.gnome.Mutter.ScreenCast.Stream', 'PipeWireStreamAdded',
                          stream_path, None, Gio.DBusSignalFlags.NONE, on_stream_added)
    session.call_sync('Start', None, 0, 5000, None)
    keep.append(session)


def on_get(conn, sender, path, iface, prop):
    return GLib.Variant('u', {'AvailableSourceTypes': 3, 'AvailableCursorModes': 7, 'version': 5}[prop])


keep = []
conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
node = Gio.DBusNodeInfo.new_for_xml(XML)
conn.register_object('/org/freedesktop/portal/desktop', node.interfaces[0], on_call, on_get, None)
Gio.bus_own_name_on_connection(conn, BUS_NAME, Gio.BusNameOwnerFlags.NONE, None, None)
log('ready')
GLib.MainLoop().run()
