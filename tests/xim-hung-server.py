#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A hung XIM server: owns "@server=NAME" and lists it in XIM_SERVERS, then
never reads its X connection (like an fcitx5 stuck on an engine).

    DISPLAY=:150 tests/xim-hung-server.py NAME [--answer-once]

With --answer-once it answers the first LOCALES request and only then hangs:
a server that hangs in the middle of the XIM handshake.

Prints "ready" once the selection is owned; runs until killed.
"""
import ctypes
import ctypes.util
import signal
import sys

name = sys.argv[1] if len(sys.argv) > 1 else "ewehang"
answer_once = "--answer-once" in sys.argv[2:]
x = ctypes.CDLL(ctypes.util.find_library("X11"))
x.XOpenDisplay.restype = ctypes.c_void_p
x.XOpenDisplay.argtypes = [ctypes.c_char_p]
x.XDefaultRootWindow.restype = ctypes.c_ulong
x.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
x.XCreateSimpleWindow.restype = ctypes.c_ulong
x.XCreateSimpleWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong] + [ctypes.c_int] * 2 \
    + [ctypes.c_uint] * 3 + [ctypes.c_ulong] * 2
x.XInternAtom.restype = ctypes.c_ulong
x.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
x.XSetSelectionOwner.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]
x.XGetSelectionOwner.restype = ctypes.c_ulong
x.XGetSelectionOwner.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
x.XChangeProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong,
                              ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
x.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
x.XNextEvent.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
x.XSendEvent.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_long, ctypes.c_void_p]


class SelectionRequest(ctypes.Structure):
    """XSelectionRequestEvent, padded to sizeof(XEvent)."""
    _fields_ = [("type", ctypes.c_int), ("serial", ctypes.c_ulong), ("send_event", ctypes.c_int),
                ("display", ctypes.c_void_p), ("owner", ctypes.c_ulong),
                ("requestor", ctypes.c_ulong), ("selection", ctypes.c_ulong),
                ("target", ctypes.c_ulong), ("property", ctypes.c_ulong), ("time", ctypes.c_ulong),
                ("pad", ctypes.c_long * 16)]


class SelectionNotify(ctypes.Structure):
    """XSelectionEvent, padded to sizeof(XEvent)."""
    _fields_ = [("type", ctypes.c_int), ("serial", ctypes.c_ulong), ("send_event", ctypes.c_int),
                ("display", ctypes.c_void_p), ("requestor", ctypes.c_ulong),
                ("selection", ctypes.c_ulong), ("target", ctypes.c_ulong),
                ("property", ctypes.c_ulong), ("time", ctypes.c_ulong),
                ("pad", ctypes.c_long * 16)]


dpy = x.XOpenDisplay(None)
if not dpy:
    sys.exit("cannot open display")
root = x.XDefaultRootWindow(dpy)
win = x.XCreateSimpleWindow(dpy, root, 0, 0, 1, 1, 0, 0, 0)
sel = x.XInternAtom(dpy, ("@server=" + name).encode(), 0)
servers = x.XInternAtom(dpy, b"XIM_SERVERS", 0)
x.XInternAtom(dpy, b"LOCALES", 0)
x.XInternAtom(dpy, b"TRANSPORT", 0)
XA_ATOM, PROP_MODE_PREPEND = 4, 1
x.XSetSelectionOwner(dpy, sel, win, 0)
atom = (ctypes.c_ulong * 1)(sel)
x.XChangeProperty(dpy, root, servers, XA_ATOM, 32, PROP_MODE_PREPEND, atom, 1)
x.XSync(dpy, 0)
if x.XGetSelectionOwner(dpy, sel) != win:
    sys.exit("could not own the selection")
print("ready", flush=True)
signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
SELECTION_REQUEST, SELECTION_NOTIFY, PROP_MODE_REPLACE = 30, 31, 0
while answer_once:
    ev = SelectionRequest()
    x.XNextEvent(dpy, ctypes.byref(ev))
    if ev.type != SELECTION_REQUEST:
        continue
    data = b"@locale=C,POSIX,C.UTF-8,C.utf8,en_US.UTF-8,en_US.utf8,ja_JP.UTF-8,ja_JP.utf8"
    x.XChangeProperty(dpy, ev.requestor, ev.property, ev.target, 8, PROP_MODE_REPLACE, data, len(data))
    reply = SelectionNotify(type=SELECTION_NOTIFY, send_event=1, display=dpy, requestor=ev.requestor,
                            selection=ev.selection, target=ev.target, property=ev.property,
                            time=ev.time)
    x.XSendEvent(dpy, ev.requestor, 0, 0, ctypes.byref(reply))
    x.XSync(dpy, 0)
    print("answered", flush=True)
    break
while True:
    signal.pause()
