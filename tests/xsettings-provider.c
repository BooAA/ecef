/* Minimal XSETTINGS manager for tests: owns _XSETTINGS_S0 and publishes
   Gdk/WindowScalingFactor=N and Xft/DPI=96*N*1024 (like GNOME at Nx).
   Optional stdin integer lines (e.g. "2\n") update settings live. */
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <unistd.h>

static unsigned char buf[256];
static int pos;
static void put8 (int v) { buf[pos++] = v; }
static void put16 (int v) { buf[pos++] = v & 0xff; buf[pos++] = (v >> 8) & 0xff; }
static void put32 (unsigned v) { for (int i = 0; i < 4; i++) buf[pos++] = (v >> (8 * i)) & 0xff; }
static void putname (const char *n)
{
  int l = strlen (n);
  put16 (l);
  memcpy (buf + pos, n, l);
  pos += l;
  while (pos % 4) buf[pos++] = 0;
}
static void put_int (const char *name, int value, unsigned serial)
{
  put8 (0); put8 (0); putname (name); put32 (serial); put32 (value);
}

static void publish (Display *d, Window w, Atom prop, unsigned serial, int scale)
{
  pos = 0;
  put8 (0); put8 (0); put8 (0); put8 (0);   /* LSBFirst + pad */
  put32 (serial);
  put32 (2);                               /* n settings */
  put_int ("Gdk/WindowScalingFactor", scale, serial);
  put_int ("Xft/DPI", 96 * scale * 1024, serial);
  XChangeProperty (d, w, prop, prop, 8, PropModeReplace, buf, pos);
  XFlush (d);
}

int main (int argc, char **argv)
{
  int scale = argc > 1 ? atoi (argv[1]) : 2;
  unsigned serial = 1;
  Display *d = XOpenDisplay (NULL);
  if (!d) return 1;
  Window w = XCreateSimpleWindow (d, DefaultRootWindow (d), 0, 0, 1, 1, 0, 0, 0);
  Atom sel = XInternAtom (d, "_XSETTINGS_S0", False);
  Atom prop = XInternAtom (d, "_XSETTINGS_SETTINGS", False);
  publish (d, w, prop, serial, scale);
  XSetSelectionOwner (d, sel, w, CurrentTime);
  XFlush (d);
  printf ("xsettings: owner 0x%lx scale %d\n", w, scale);
  fflush (stdout);

  int xfd = ConnectionNumber (d);
  int watch_stdin = 1;
  for (;;) {
    while (XPending (d)) { XEvent e; XNextEvent (d, &e); }
    fd_set fds;
    FD_ZERO (&fds);
    FD_SET (xfd, &fds);
    if (watch_stdin) FD_SET (STDIN_FILENO, &fds);
    int maxfd = (watch_stdin && STDIN_FILENO > xfd) ? STDIN_FILENO : xfd;
    if (select (maxfd + 1, &fds, NULL, NULL, NULL) < 0) continue;
    if (watch_stdin && FD_ISSET (STDIN_FILENO, &fds)) {
      char line[32];
      ssize_t n = read (STDIN_FILENO, line, sizeof (line) - 1);
      if (n <= 0) {
        watch_stdin = 0;
      } else {
        line[n] = '\0';
        int next = atoi (line);
        if (next > 0) {
          scale = next;
          publish (d, w, prop, ++serial, scale);
          printf ("xsettings: updated scale %d\n", scale);
          fflush (stdout);
        }
      }
    }
  }
}
