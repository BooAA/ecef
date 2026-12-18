/* dummy-host.c --- Tiny C11 dummy host for hermetic testing of ecef-module.so
 *
 * Copyright (C) 2026 ecef contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#define _GNU_SOURCE
#include "ecef_proto.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static volatile sig_atomic_t g_stop = 0;

static void on_term(int sig) {
    (void)sig;
    g_stop = 1;
}

static long parse_json_int(const char *json, const char *key, long fallback) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\":", key);
    const char *p = strstr(json, pat);
    if (!p)
        return fallback;
    p += strlen(pat);
    while (*p == ' ' || *p == '\t')
        p++;
    char *end = NULL;
    long v = strtol(p, &end, 10);
    return (end != p) ? v : fallback;
}

int main(int argc, char **argv) {
    int sock_fd = -1;
    pid_t ppid = 0;
    int extra_args = 0;
    long delay_hello_ms = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--fd") == 0 && i + 1 < argc) {
            sock_fd = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--ppid") == 0 && i + 1 < argc) {
            ppid = (pid_t)atol(argv[++i]);
        } else if (strcmp(argv[i], "--delay-hello-ms") == 0 && i + 1 < argc) {
            delay_hello_ms = atol(argv[++i]);
        } else {
            extra_args++;
        }
    }

    if (sock_fd < 0) {
        fprintf(stderr, "dummy-host: missing --fd\n");
        return 2;
    }

    /* Die automatically if Emacs exits unexpectedly */
    (void)prctl(PR_SET_PDEATHSIG, SIGTERM);
    if (ppid > 0 && getppid() != ppid)
        return 0;

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_term);
    signal(SIGINT, on_term);

    fcntl(sock_fd, F_SETFL, fcntl(sock_fd, F_GETFL) | O_NONBLOCK);
    fcntl(sock_fd, F_SETFD, FD_CLOEXEC);

    EcefChan chan;
    ecef_chan_init(&chan, sock_fd, ECEF_CHAN_MAX_OUT);

    bool hanging = false;
    uint32_t ui_serial = 100;
    bool hello_pending = false;
    uint32_t hello_serial = 0;
    int64_t hello_due_ms = 0;

    /* Flood generator state */
    long flood_remaining = 0;
    long flood_seq = 0;
    size_t flood_size = 64;
    bool flood_coalescable = false;
    uint32_t flood_view_id = 1;

    while (!g_stop) {
        if (hello_pending && now_ms() >= hello_due_ms) {
            hello_pending = false;
            char rep[160];
            int rlen = snprintf(rep, sizeof(rep),
                                "{\"version\":%u,\"ok\":true,\"backend\":\"dummy\","
                                "\"hw_accel\":false,\"pid\":%d,\"extra_args\":%d}",
                                ECEF_PROTO_VERSION, (int)getpid(), extra_args);
            ecef_chan_queue(&chan, ECEF_MSG_HELLO_REPLY, ECEF_FLAG_ESSENTIAL,
                           ECEF_VIEW_GLOBAL, hello_serial, rep, (size_t)rlen);
        }

        /* Pump flood messages while output queue has room */
        while (flood_remaining > 0 && chan.out.len < (512u << 10)) {
            char msg[4096];
            size_t target = flood_size;
            if (target > sizeof(msg) - 1)
                target = sizeof(msg) - 1;
            int n = snprintf(msg, sizeof(msg), "{\"flood_seq\":%ld,\"pad\":\"", ++flood_seq);
            if (n < 0)
                n = 0;
            size_t pos = (size_t)n;
            while (pos + 2 < target)
                msg[pos++] = 'x';
            msg[pos++] = '"';
            msg[pos++] = '}';
            uint16_t type = flood_coalescable ? ECEF_EVT_LOAD_PROGRESS : (ECEF_MSG_USER_BASE + 2);
            uint16_t flags = flood_coalescable ? ECEF_FLAG_COALESCABLE : ECEF_FLAG_NONE;
            ecef_chan_queue(&chan, type, flags, flood_view_id, (uint32_t)flood_seq, msg, pos);
            flood_remaining--;
            if (flood_remaining == 0) {
                /* Send essential flood-done sentinel */
                char done[64];
                int dlen = snprintf(done, sizeof(done), "{\"flood_done\":%ld}", flood_seq);
                ecef_chan_queue(&chan, ECEF_MSG_USER_BASE + 3, ECEF_FLAG_ESSENTIAL,
                               flood_view_id, (uint32_t)flood_seq, done, (size_t)dlen);
            }
        }

        if (ecef_chan_has_pending_out(&chan)) {
            if (ecef_chan_flush(&chan) < 0)
                break;
        }

        short ev = POLLIN;
        if (ecef_chan_has_pending_out(&chan) || flood_remaining > 0)
            ev |= POLLOUT;

        struct pollfd pfd = { .fd = chan.fd, .events = ev, .revents = 0 };
        int pr = poll(&pfd, 1, 50);
        if (pr < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (pr == 0)
            continue;

        if (pfd.revents & (POLLIN | POLLHUP | POLLERR)) {
            int rr = ecef_chan_read(&chan);
            EcefHeader h;
            const uint8_t *payload = NULL;
            int fr = 0;
            while ((fr = ecef_chan_next(&chan, &h, &payload)) == 1) {
                if (h.type == ECEF_MSG_HELLO) {
                    if (delay_hello_ms > 0) {
                        hello_pending = true;
                        hello_serial = h.serial;
                        hello_due_ms = now_ms() + delay_hello_ms;
                    } else {
                        char rep[160];
                        int rlen = snprintf(rep, sizeof(rep),
                                            "{\"version\":%u,\"ok\":true,\"backend\":\"dummy\","
                                            "\"hw_accel\":false,\"pid\":%d,\"extra_args\":%d}",
                                            ECEF_PROTO_VERSION, (int)getpid(), extra_args);
                        ecef_chan_queue(&chan, ECEF_MSG_HELLO_REPLY, ECEF_FLAG_ESSENTIAL,
                                       ECEF_VIEW_GLOBAL, h.serial, rep, (size_t)rlen);
                    }
                } else if (h.type == ECEF_MSG_PING) {
                    if (!hanging) {
                        ecef_chan_queue(&chan, ECEF_MSG_PONG,
                                       ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL,
                                       ECEF_VIEW_GLOBAL, h.serial, payload, h.payload_len);
                    }
                } else if (h.type == ECEF_MSG_SHUTDOWN) {
                    g_stop = 1;
                    break;
                } else if (h.type == ECEF_CMD_UI_REPLY) {
                    /* Acknowledge UI reply with matching serial */
                    ecef_chan_queue(&chan, ECEF_MSG_USER_BASE + 10, ECEF_FLAG_ESSENTIAL,
                                   h.view_id, h.serial, payload, h.payload_len);
                } else {
                    /* NUL-terminate small copy for simple directive checks */
                    char tmp[512];
                    size_t clen = h.payload_len < sizeof(tmp) - 1 ? h.payload_len : sizeof(tmp) - 1;
                    if (clen > 0 && payload != NULL)
                        memcpy(tmp, payload, clen);
                    tmp[clen] = '\0';

                    if (strstr(tmp, "\"cmd\":\"hang\"")) {
                        hanging = true;
                        const char *ack = "{\"hanging\":true}";
                        ecef_chan_queue(&chan, ECEF_MSG_USER_BASE + 1, ECEF_FLAG_ESSENTIAL,
                                       h.view_id, h.serial, ack, strlen(ack));
                    } else if (strstr(tmp, "\"cmd\":\"crash\"")) {
                        _exit(42);
                    } else if (strstr(tmp, "\"cmd\":\"flood\"")) {
                        flood_remaining = parse_json_int(tmp, "count", 1000);
                        long sz = parse_json_int(tmp, "size", 64);
                        flood_size = sz > 32 ? (size_t)sz : 64u;
                        flood_coalescable = strstr(tmp, "\"coalescable\":true") != NULL;
                        flood_view_id = h.view_id ? h.view_id : 1u;
                        flood_seq = 0;
                    } else if (strstr(tmp, "\"cmd\":\"ui_request\"")) {
                        uint32_t s = ++ui_serial;
                        const char *req = "{\"kind\":\"permission\",\"permission\":\"camera\",\"origin\":\"https://example.test\"}";
                        ecef_chan_queue(&chan, ECEF_EVT_UI_REQUEST, ECEF_FLAG_ESSENTIAL,
                                       h.view_id, s, req, strlen(req));
                    } else {
                        /* Default: echo back verbatim */
                        ecef_chan_queue(&chan, h.type, h.flags, h.view_id, h.serial,
                                       payload, h.payload_len);
                    }
                }
            }
            if (fr < 0 || rr < 0)
                break;
        }
        if (pfd.revents & POLLOUT) {
            if (ecef_chan_flush(&chan) < 0)
                break;
        }
    }

    ecef_chan_close(&chan);
    return 0;
}
