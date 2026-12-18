// SPDX-License-Identifier: GPL-3.0-or-later
// Engine-agnostic wall-clock X11 input-to-present latency probe.
//
// Usage:
//   xprobe key   <x> <y> <count> <gap_ms>
//   xprobe wheel <x> <y> <count> <gap_ms>
//   xprobe hover <x0> <y0> <x1> <y1> <px> <py> <count> <gap_ms>
//
// Moves pointer to (x, y) [or sweeps (x0, y0) -> (x1, y1)], reads pixel
// luminance at (x, y) [or probe pixel (px, py)] via XGetImage on the root
// window, injects an XTest key ('a'), mouse wheel (button 5), or pointer motion
// event at t0, and polls XGetImage until luminance flips by > 80 (black <->
// white), recording t1 - t0 in milliseconds. Prints a JSON array of latency
// samples to stdout.

#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <X11/extensions/XTest.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static int pixel_lum(Display *dpy, Window root, int x, int y) {
    XImage *img = XGetImage(dpy, root, x, y, 1, 1, AllPlanes, ZPixmap);
    if (!img) return -1;
    unsigned long p = XGetPixel(img, 0, 0);
    XDestroyImage(img);
    int r = (p >> 16) & 0xff;
    int g = (p >> 8) & 0xff;
    int b = p & 0xff;
    return (r + g + b) / 3;
}

static void sleep_us(long us) {
    struct timespec ts;
    ts.tv_sec = us / 1000000;
    ts.tv_nsec = (us % 1000000) * 1000;
    nanosleep(&ts, NULL);
}

int main(int argc, char **argv) {
    if (argc < 6) {
        fprintf(stderr, "usage: %s <key|wheel> <x> <y> <count> <gap_ms>\n"
                        "       %s hover <x0> <y0> <x1> <y1> <px> <py> <count> <gap_ms>\n",
                argv[0], argv[0]);
        return 2;
    }
    int is_hover = (strcmp(argv[1], "hover") == 0);
    int is_key = (strcmp(argv[1], "key") == 0);
    int x0 = atoi(argv[2]);
    int y0 = atoi(argv[3]);
    int x1 = x0, y1 = y0, px = x0, py = y0, count = 0, gap_ms = 0;
    if (is_hover) {
        if (argc < 10) {
            fprintf(stderr, "usage: %s hover <x0> <y0> <x1> <y1> <px> <py> <count> <gap_ms>\n",
                    argv[0]);
            return 2;
        }
        x1 = atoi(argv[4]);
        y1 = atoi(argv[5]);
        px = atoi(argv[6]);
        py = atoi(argv[7]);
        count = atoi(argv[8]);
        gap_ms = atoi(argv[9]);
    } else {
        count = atoi(argv[4]);
        gap_ms = atoi(argv[5]);
    }

    Display *dpy = XOpenDisplay(NULL);
    if (!dpy) {
        fprintf(stderr, "xprobe: cannot open DISPLAY\n");
        return 1;
    }
    Window root = DefaultRootWindow(dpy);
    KeyCode kc = XKeysymToKeycode(dpy, XK_a);

    XTestFakeMotionEvent(dpy, -1, x0, y0, CurrentTime);
    XFlush(dpy);
    sleep_us(50000);

    printf("[");
    int emitted = 0;
    for (int i = 0; i < count; i++) {
        int lum0 = pixel_lum(dpy, root, px, py);
        if (lum0 < 0) break;

        double t0 = now_ms();
        if (is_hover) {
            int mx = x0 + (int)(((long)(x1 - x0) * (i + 1)) / (count > 0 ? count : 1));
            int my = y0 + (int)(((long)(y1 - y0) * (i + 1)) / (count > 0 ? count : 1));
            XTestFakeMotionEvent(dpy, -1, mx, my, CurrentTime);
        } else if (is_key) {
            XTestFakeKeyEvent(dpy, kc, True, CurrentTime);
            XTestFakeKeyEvent(dpy, kc, False, CurrentTime);
        } else {
            XTestFakeButtonEvent(dpy, 5, True, CurrentTime);
            XTestFakeButtonEvent(dpy, 5, False, CurrentTime);
        }
        XFlush(dpy);

        double dt = -1.0;
        double deadline = t0 + 500.0;
        while (now_ms() < deadline) {
            int lum = pixel_lum(dpy, root, px, py);
            int diff = lum - lum0;
            if (diff < 0) diff = -diff;
            if (diff > 80) {
                dt = now_ms() - t0;
                break;
            }
            sleep_us(300);
        }
        if (dt >= 0.0) {
            if (emitted > 0) printf(",");
            printf("%.2f", dt);
            emitted++;
        }
        sleep_us((long)gap_ms * 1000L);
    }
    printf("]\n");
    XCloseDisplay(dpy);
    return 0;
}
