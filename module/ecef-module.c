/* ecef-module.c --- C11 Emacs dynamic module for ecef (Emacs + CEF)
 *
 * Copyright (C) 2026 ecef contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Pure C11, zero GLib dependency.
 * - emacs_module_init() starts a native pthread running an epoll loop.
 * - epoll multiplexes:
 *     * eventfd      (commands from Emacs Lisp; Lisp never blocks)
 *     * host socket  (Unix SOCK_STREAM socketpair with ecef-host)
 *     * pidfd        (race-free host exit detection)
 *     * watchdog tfd (timerfd heartbeat ping/pong + kill & restart)
 *     * restart tfd  (timerfd rate-limited restart backoff)
 *     * pipe fd      (Emacs open_channel write fd, batched non-blocking writes)
 */

#define _GNU_SOURCE
#include <emacs-module.h>
#include "ecef_proto.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define EXPORT __attribute__((visibility("default")))
EXPORT int plugin_is_GPL_compatible;

/* ------------------------------------------------------------------ */
/* Constants & defaults                                               */
/* ------------------------------------------------------------------ */

#define ECEF_CMD_QUEUE_MAX            65536u
#define ECEF_DEFAULT_STARTUP_TIMEOUT_MS 15000u
/* WHY: 1000 ms x 2 misses keeps <= 3.0 s hang detection (tick 1 sends PING at
 * misses=0, ticks 2-3 reach misses=2 -> 2.0-3.0 s total, matching the prior
 * 350 ms x 6 = 2.1-2.45 s budget) while cutting idle PING/PONG wakeups ~2.9x.
 * Crash detection remains instant via pidfd + EPOLLRDHUP, and tests can still
 * configure shorter intervals via `ecef-module-configure'.
 */
#define ECEF_DEFAULT_PING_INTERVAL_MS 1000u
#define ECEF_DEFAULT_PING_MISS_MAX    2u
#define ECEF_DEFAULT_RESTART_MAX      4u
#define ECEF_DEFAULT_RESTART_BACKOFF  100u
#define ECEF_RESTART_WINDOW_US        (60LL * 1000000LL)
#define ECEF_RESTART_RECENT_US        (5LL * 1000000LL)
#define ECEF_PING_RESUME_US           (5LL * 1000000LL)
#define ECEF_PING_SUSPEND_US          (500LL * 1000LL)
#define ECEF_DEFAULT_PIPE_MAX_PENDING (8u << 20)   /* 8 MiB */
#define ECEF_PIPE_ESSENTIAL_RESERVE   (512u << 10) /* 512 KiB */
#define ECEF_PIPE_BATCH_TARGET        65536u
#define ECEF_MAX_RESTART_HISTORY      32u

enum {
    ECEF_STATE_IDLE = 0,
    ECEF_STATE_STARTING,
    ECEF_STATE_RUNNING,
    ECEF_STATE_RESTARTING,
    ECEF_STATE_FAILED,
};

enum {
    TAG_EVFD = 1,
    TAG_SOCK,
    TAG_PIDFD,
    TAG_WATCHDOG,
    TAG_RESTART,
    TAG_PIPE,
};

/* ------------------------------------------------------------------ */
/* Time & Linux syscall helpers                                       */
/* ------------------------------------------------------------------ */

static int64_t clock_us(clockid_t clk) {
    struct timespec ts;
    if (clock_gettime(clk, &ts) != 0)
        return 0;
    return (int64_t)ts.tv_sec * 1000000LL + (int64_t)(ts.tv_nsec / 1000L);
}

static int open_pidfd(pid_t pid) {
#ifdef SYS_pidfd_open
    int fd = (int)syscall(SYS_pidfd_open, pid, 0u);
    if (fd >= 0)
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
#else
    (void)pid;
    errno = ENOSYS;
    return -1;
#endif
}

static bool arm_timer_ms(int tfd, uint32_t initial_ms, uint32_t interval_ms) {
    struct itimerspec its;
    memset(&its, 0, sizeof(its));
    its.it_value.tv_sec  = (time_t)(initial_ms / 1000u);
    its.it_value.tv_nsec = (long)((initial_ms % 1000u) * 1000000u);
    its.it_interval.tv_sec  = (time_t)(interval_ms / 1000u);
    its.it_interval.tv_nsec = (long)((interval_ms % 1000u) * 1000000u);
    return timerfd_settime(tfd, 0, &its, NULL) == 0;
}

static void disarm_timer(int tfd) {
    struct itimerspec its;
    memset(&its, 0, sizeof(its));
    (void)timerfd_settime(tfd, 0, &its, NULL);
}

static uint64_t drain_timerfd(int tfd) {
    uint64_t total = 0;
    uint64_t expirations;
    while (read(tfd, &expirations, sizeof(expirations)) > 0) {
        total += expirations;
    }
    return total;
}

static bool host_is_stopped(pid_t pid) {
    if (pid <= 0)
        return false;
    char path[64], buf[256];
    snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0)
        return false;
    buf[n] = '\0';
    const char *rp = strrchr(buf, ')');
    return rp != NULL && rp[1] == ' ' && (rp[2] == 'T' || rp[2] == 't');
}

/* ------------------------------------------------------------------ */
/* SyncWait (optional wait for ecef-module-stop)                       */
/* ------------------------------------------------------------------ */

typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t cond;
    bool done;
    int refs;
} SyncWait;

static SyncWait *sync_wait_new(void) {
    SyncWait *w = (SyncWait *)calloc(1, sizeof(*w));
    if (!w)
        return NULL;
    pthread_mutex_init(&w->lock, NULL);
    pthread_condattr_t attr;
    pthread_condattr_init(&attr);
    pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
    pthread_cond_init(&w->cond, &attr);
    pthread_condattr_destroy(&attr);
    w->refs = 2;
    return w;
}

static void sync_wait_unref(SyncWait *w) {
    pthread_mutex_lock(&w->lock);
    bool last = (--w->refs == 0);
    pthread_mutex_unlock(&w->lock);
    if (last) {
        pthread_mutex_destroy(&w->lock);
        pthread_cond_destroy(&w->cond);
        free(w);
    }
}

static void sync_wait_signal(SyncWait *w) {
    pthread_mutex_lock(&w->lock);
    w->done = true;
    pthread_cond_broadcast(&w->cond);
    pthread_mutex_unlock(&w->lock);
    sync_wait_unref(w);
}

static bool sync_wait_timed(SyncWait *w, uint32_t timeout_ms) {
    struct timespec dl;
    clock_gettime(CLOCK_MONOTONIC, &dl);
    dl.tv_sec += (time_t)(timeout_ms / 1000u);
    dl.tv_nsec += (long)((timeout_ms % 1000u) * 1000000u);
    if (dl.tv_nsec >= 1000000000L) {
        dl.tv_sec += 1;
        dl.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&w->lock);
    while (!w->done) {
        if (pthread_cond_timedwait(&w->cond, &w->lock, &dl) == ETIMEDOUT)
            break;
    }
    bool ok = w->done;
    pthread_mutex_unlock(&w->lock);
    sync_wait_unref(w);
    return ok;
}

/* ------------------------------------------------------------------ */
/* Command queue (Emacs main thread -> worker thread)                 */
/* ------------------------------------------------------------------ */

enum {
    CMD_START = 1,
    CMD_SEND,
    CMD_STOP,
    CMD_SET_PIPE,
    CMD_CONFIGURE,
    CMD_EXIT_THREAD,
};

typedef struct {
    uint32_t startup_timeout_ms;
    uint32_t ping_interval_ms;
    uint32_t ping_miss_max;
    uint32_t restart_backoff_ms;
    uint32_t restart_max;
    size_t   max_pipe_pending;
    size_t   max_out_queue;
} EcefConfig;

typedef struct {
    int kind;
    /* CMD_START */
    char *host_path;
    char **args;
    size_t nargs;
    /* CMD_SEND */
    uint32_t view_id;
    uint16_t type;
    uint16_t flags;
    uint32_t serial;
    char *payload;
    size_t payload_len;
    /* CMD_SET_PIPE */
    int pipe_fd;
    /* CMD_CONFIGURE */
    EcefConfig cfg;
    uint32_t cfg_mask;
    /* CMD_STOP / CMD_EXIT_THREAD */
    SyncWait *wait;
} EcefCmd;

enum {
    CFG_PING_INTERVAL   = 1u << 0,
    CFG_PING_MISS_MAX   = 1u << 1,
    CFG_RESTART_BACKOFF = 1u << 2,
    CFG_RESTART_MAX     = 1u << 3,
    CFG_MAX_PIPE        = 1u << 4,
    CFG_MAX_OUT         = 1u << 5,
    CFG_STARTUP_TIMEOUT = 1u << 6,
};

typedef struct {
    EcefCmd *items;
    size_t len;
    size_t cap;
} CmdVec;

static void cmd_free_fields(EcefCmd *c) {
    free(c->host_path);
    if (c->args) {
        for (size_t i = 0; i < c->nargs; i++)
            free(c->args[i]);
        free(c->args);
    }
    free(c->payload);
    c->host_path = NULL;
    c->args = NULL;
    c->nargs = 0;
    c->payload = NULL;
    c->payload_len = 0;
}

static bool cmd_vec_push(CmdVec *v, const EcefCmd *cmd) {
    if (v->len >= ECEF_CMD_QUEUE_MAX)
        return false;
    if (v->len == v->cap) {
        size_t ncap = v->cap ? v->cap * 2u : 256u;
        if (ncap > ECEF_CMD_QUEUE_MAX)
            ncap = ECEF_CMD_QUEUE_MAX;
        EcefCmd *p = (EcefCmd *)realloc(v->items, ncap * sizeof(*p));
        if (!p)
            return false;
        v->items = p;
        v->cap = ncap;
    }
    v->items[v->len++] = *cmd;
    return true;
}

/* ------------------------------------------------------------------ */
/* Module -> Emacs pipe queue with O(1) coalescing & backpressure     */
/* ------------------------------------------------------------------ */

typedef struct PipeNode {
    uint16_t type;
    uint16_t flags;
    uint32_t view_id;
    uint32_t serial;
    char *payload;
    size_t payload_len;
    struct PipeNode *next;
} PipeNode;

typedef struct {
    int fd;
    bool want_out;
    PipeNode *head;
    PipeNode *tail;
    size_t pending_bytes;
    EcefBuf write_buf;
    size_t write_pos;
    size_t max_pending;
} PipeQueue;

static void pipe_queue_init(PipeQueue *pq, size_t max_pending) {
    pq->fd = -1;
    pq->want_out = false;
    pq->head = pq->tail = NULL;
    pq->pending_bytes = 0;
    ecef_buf_init(&pq->write_buf);
    pq->write_pos = 0;
    pq->max_pending = max_pending ? max_pending : ECEF_DEFAULT_PIPE_MAX_PENDING;
}

static void pipe_queue_clear_nodes(PipeQueue *pq) {
    PipeNode *n = pq->head;
    while (n) {
        PipeNode *next = n->next;
        free(n->payload);
        free(n);
        n = next;
    }
    pq->head = pq->tail = NULL;
    pq->pending_bytes = 0;
    pq->write_buf.len = 0;
    pq->write_pos = 0;
}

static void pipe_queue_close(PipeQueue *pq, int epfd) {
    if (pq->fd >= 0) {
        if (epfd >= 0)
            epoll_ctl(epfd, EPOLL_CTL_DEL, pq->fd, NULL);
        close(pq->fd);
        pq->fd = -1;
    }
    pq->want_out = false;
    pipe_queue_clear_nodes(pq);
}

/* ------------------------------------------------------------------ */
/* Global module state                                                */
/* ------------------------------------------------------------------ */

static pthread_t g_worker_thread;
static bool g_worker_started = false;
static int g_epfd = -1;
static int g_evfd = -1;
static int g_watchdog_tfd = -1;
static int g_restart_tfd = -1;

static pthread_mutex_t g_q_lock = PTHREAD_MUTEX_INITIALIZER;
static CmdVec g_q_in = {0};
static CmdVec g_q_drain = {0};

/* Atomic stats readable from Emacs main thread without blocking */
static atomic_bool g_thread_alive = false;
static atomic_int g_state = ECEF_STATE_IDLE;
static atomic_int g_host_pid_stat = 0;
static atomic_int g_pipe_fd_stat = -1;
static atomic_uint_fast64_t g_stat_restarts = 0;
static atomic_uint_fast64_t g_stat_sent = 0;
static atomic_uint_fast64_t g_stat_received = 0;
static atomic_uint_fast64_t g_stat_dropped_out = 0;
static atomic_uint_fast64_t g_stat_dropped_pipe = 0;
static atomic_uint_fast64_t g_stat_coalesced_pipe = 0;
static atomic_uint_fast32_t g_stat_ping_misses = 0;
static atomic_uint_fast64_t g_stat_max_stall_us = 0;

/* Worker-thread-only state */
static EcefConfig g_cfg = {
    .startup_timeout_ms = ECEF_DEFAULT_STARTUP_TIMEOUT_MS,
    .ping_interval_ms   = ECEF_DEFAULT_PING_INTERVAL_MS,
    .ping_miss_max      = ECEF_DEFAULT_PING_MISS_MAX,
    .restart_backoff_ms = ECEF_DEFAULT_RESTART_BACKOFF,
    .restart_max        = ECEF_DEFAULT_RESTART_MAX,
    .max_pipe_pending   = ECEF_DEFAULT_PIPE_MAX_PENDING,
    .max_out_queue      = ECEF_CHAN_MAX_OUT,
};

static char *g_host_path = NULL;
static char **g_host_args = NULL;
static size_t g_host_nargs = 0;

static EcefChan g_chan = { .fd = -1 };
static bool g_sock_want_out = false;
static pid_t g_host_pid = 0;
static int g_pidfd = -1;
static bool g_host_alive = false;
static bool g_stopping = false;
static bool g_is_restart = false;
static bool g_hello_received = false;

static bool g_ping_pending = false;
static uint32_t g_ping_misses = 0;
static uint32_t g_ping_seq = 0;
static int64_t g_last_ping_boot = 0;
static int64_t g_last_suspend_off = 0;
static int64_t g_last_host_rx_us = 0;

static int64_t g_restart_times[ECEF_MAX_RESTART_HISTORY];
static PipeQueue g_pipe;

/* ------------------------------------------------------------------ */
/* Epoll registration helpers                                         */
/* ------------------------------------------------------------------ */

static void epoll_add_fd(int fd, uint32_t events, uint32_t tag) {
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = events;
    ev.data.u32 = tag;
    (void)epoll_ctl(g_epfd, EPOLL_CTL_ADD, fd, &ev);
}

static void epoll_mod_fd(int fd, uint32_t events, uint32_t tag) {
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = events;
    ev.data.u32 = tag;
    (void)epoll_ctl(g_epfd, EPOLL_CTL_MOD, fd, &ev);
}

static void sock_update_epoll(void) {
    if (g_chan.fd < 0)
        return;
    bool want = ecef_chan_has_pending_out(&g_chan);
    if (want != g_sock_want_out) {
        g_sock_want_out = want;
        uint32_t ev = EPOLLIN | EPOLLRDHUP | (want ? EPOLLOUT : 0u);
        epoll_mod_fd(g_chan.fd, ev, TAG_SOCK);
    }
}

static void pipe_update_epoll(void) {
    if (g_pipe.fd < 0)
        return;
    bool want = (g_pipe.write_buf.len > g_pipe.write_pos) || (g_pipe.head != NULL);
    if (want != g_pipe.want_out) {
        g_pipe.want_out = want;
        if (want)
            epoll_add_fd(g_pipe.fd, EPOLLOUT, TAG_PIPE);
        else
            epoll_ctl(g_epfd, EPOLL_CTL_DEL, g_pipe.fd, NULL);
    }
}

/* ------------------------------------------------------------------ */
/* Pipe queue enqueue & batched flush (worker thread)                 */
/* ------------------------------------------------------------------ */

static void pipe_enqueue(uint16_t type, uint16_t flags, uint32_t view_id,
                         uint32_t serial, const char *payload, size_t payload_len) {
    if (g_pipe.fd < 0)
        return;
    if (!payload)
        payload_len = 0;

    bool coal = ecef_msg_is_coalescable(type, flags);
    bool ess  = ecef_msg_is_essential(type, flags);

    /* If coalescable and an older queued coalescable record matches
     * (view_id, type, serial), replace its payload in place to prevent
     * unbounded growth while Lisp is slow. Requiring serial equality prevents
     * concurrent downloads in the same view (subKey in serial) from clobbering
     * each other, and checking ecef_msg_is_coalescable on the existing node
     * ensures progress never overwrites essential requested/completed events.
     */
    if (coal && g_pipe.head != NULL) {
        for (PipeNode *n = g_pipe.head; n != NULL; n = n->next) {
            if (n->view_id == view_id && n->type == type &&
                ecef_msg_is_coalescable(n->type, n->flags) &&
                (type != ECEF_EVT_DOWNLOAD || n->serial == serial)) {
                char *copy = NULL;
                if (payload_len > 0) {
                    copy = (char *)malloc(payload_len);
                    if (!copy) {
                        atomic_fetch_add(&g_stat_dropped_pipe, 1);
                        return;
                    }
                    memcpy(copy, payload, payload_len);
                }
                g_pipe.pending_bytes -= n->payload_len;
                free(n->payload);
                n->payload = copy;
                n->payload_len = payload_len;
                n->serial = serial;
                n->flags = flags;
                g_pipe.pending_bytes += payload_len;
                atomic_fetch_add(&g_stat_coalesced_pipe, 1);
                return;
            }
        }
    }

    size_t rec_est = 32u + payload_len;
    size_t limit = g_pipe.max_pending + (ess ? ECEF_PIPE_ESSENTIAL_RESERVE : 0u);
    if (g_pipe.pending_bytes > 0 &&
        (rec_est > limit || g_pipe.pending_bytes > limit - rec_est)) {
        atomic_fetch_add(&g_stat_dropped_pipe, 1);
        return;
    }

    PipeNode *node = (PipeNode *)malloc(sizeof(*node));
    if (!node) {
        atomic_fetch_add(&g_stat_dropped_pipe, 1);
        return;
    }
    char *copy = NULL;
    if (payload_len > 0) {
        copy = (char *)malloc(payload_len);
        if (!copy) {
            free(node);
            atomic_fetch_add(&g_stat_dropped_pipe, 1);
            return;
        }
        memcpy(copy, payload, payload_len);
    }
    node->type = type;
    node->flags = flags;
    node->view_id = view_id;
    node->serial = serial;
    node->payload = copy;
    node->payload_len = payload_len;
    node->next = NULL;

    if (g_pipe.tail)
        g_pipe.tail->next = node;
    else
        g_pipe.head = node;
    g_pipe.tail = node;
    g_pipe.pending_bytes += rec_est;
}

static void __attribute__((format(printf, 4, 5)))
pipe_emit_json(uint16_t type, uint32_t view_id, uint32_t serial,
               const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
    pipe_enqueue(type, ECEF_FLAG_ESSENTIAL, view_id, serial, buf, len);
}

static void pipe_fill_batch(void) {
    if (g_pipe.write_pos > 0) {
        if (g_pipe.write_pos >= g_pipe.write_buf.len) {
            g_pipe.write_buf.len = 0;
            g_pipe.write_pos = 0;
        } else {
            ecef_buf_consume(&g_pipe.write_buf, g_pipe.write_pos);
            g_pipe.write_pos = 0;
        }
    }

    while (g_pipe.head != NULL && g_pipe.write_buf.len < ECEF_PIPE_BATCH_TARGET) {
        PipeNode *n = g_pipe.head;
        g_pipe.head = n->next;
        if (!g_pipe.head)
            g_pipe.tail = NULL;
        size_t rec_est = 32u + n->payload_len;
        if (g_pipe.pending_bytes >= rec_est)
            g_pipe.pending_bytes -= rec_est;
        else
            g_pipe.pending_bytes = 0;

        char hdr[64];
        int hlen = snprintf(hdr, sizeof(hdr), "%u%c%u%c%u%c",
                            (unsigned)n->type, '\0',
                            (unsigned)n->view_id, '\0',
                            (unsigned)n->serial, '\0');
        /* snprintf stops at %c='\0'? No! %c writes '\0' and returns exact count. */
        if (hlen > 0 && (size_t)hlen < sizeof(hdr)) {
            if (ecef_buf_reserve(&g_pipe.write_buf, (size_t)hlen + n->payload_len + 1u)) {
                memcpy(g_pipe.write_buf.data + g_pipe.write_buf.len, hdr, (size_t)hlen);
                g_pipe.write_buf.len += (size_t)hlen;
                if (n->payload_len > 0 && n->payload != NULL) {
                    /* Copy fast with memcpy and sanitize only if an embedded NUL exists. */
                    uint8_t *dst = g_pipe.write_buf.data + g_pipe.write_buf.len;
                    memcpy(dst, n->payload, n->payload_len);
                    uint8_t *nul = (uint8_t *)memchr(dst, '\0', n->payload_len);
                    while (nul != NULL) {
                        *nul = (uint8_t)' ';
                        size_t rem = n->payload_len - (size_t)(nul - dst) - 1u;
                        nul = rem > 0 ? (uint8_t *)memchr(nul + 1, '\0', rem) : NULL;
                    }
                    g_pipe.write_buf.len += n->payload_len;
                }
                g_pipe.write_buf.data[g_pipe.write_buf.len++] = '\0';
            }
        }
        free(n->payload);
        free(n);
    }
}

static void pipe_flush(void) {
    if (g_pipe.fd < 0)
        return;

    for (;;) {
        if (g_pipe.write_pos >= g_pipe.write_buf.len) {
            if (!g_pipe.head) {
                g_pipe.write_buf.len = 0;
                g_pipe.write_pos = 0;
                ecef_buf_maybe_shrink(&g_pipe.write_buf, ECEF_BUF_IDLE_CAP);
                break;
            }
            pipe_fill_batch();
            if (g_pipe.write_buf.len == 0)
                break;
        }

        size_t rem = g_pipe.write_buf.len - g_pipe.write_pos;
        ssize_t n = write(g_pipe.fd, g_pipe.write_buf.data + g_pipe.write_pos, rem);
        if (n > 0) {
            g_pipe.write_pos += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else {
            /* Pipe closed by Emacs */
            pipe_queue_close(&g_pipe, g_epfd);
            atomic_store(&g_pipe_fd_stat, -1);
            return;
        }
    }
    pipe_update_epoll();
}

/* ------------------------------------------------------------------ */
/* Host supervision: spawn, teardown, watchdog, restart               */
/* ------------------------------------------------------------------ */

static void handle_host_death(const char *reason, pid_t reaped_pid);

static void format_wait_status(int status, char *buf, size_t len) {
    if (WIFSIGNALED(status))
        snprintf(buf, len, "signal %d", WTERMSIG(status));
    else if (WIFEXITED(status))
        snprintf(buf, len, "exit %d", WEXITSTATUS(status));
    else
        snprintf(buf, len, "exited");
}

static void teardown_host(bool send_shutdown) {
    disarm_timer(g_watchdog_tfd);
    g_ping_pending = false;
    g_ping_misses = 0;
    atomic_store(&g_stat_ping_misses, 0);
    g_last_ping_boot = 0;
    g_last_suspend_off = 0;
    g_last_host_rx_us = 0;
    g_hello_received = false;

    if (g_chan.fd >= 0) {
        if (send_shutdown) {
            ecef_chan_queue(&g_chan, ECEF_MSG_SHUTDOWN, ECEF_FLAG_ESSENTIAL,
                           ECEF_VIEW_GLOBAL, 0, NULL, 0);
            (void)ecef_chan_flush(&g_chan);
        }
        epoll_ctl(g_epfd, EPOLL_CTL_DEL, g_chan.fd, NULL);
        ecef_chan_close(&g_chan);
        g_sock_want_out = false;
    }

    if (g_pidfd >= 0) {
        epoll_ctl(g_epfd, EPOLL_CTL_DEL, g_pidfd, NULL);
        close(g_pidfd);
        g_pidfd = -1;
    }

    if (g_host_pid > 0) {
        pid_t pid = g_host_pid;
        g_host_pid = 0;
        atomic_store(&g_host_pid_stat, 0);

        int status = 0;
        if (waitpid(pid, &status, WNOHANG) == 0) {
            if (send_shutdown) {
                kill(pid, SIGTERM);
                for (int i = 0; i < 20; i++) {
                    if (waitpid(pid, &status, WNOHANG) != 0)
                        goto reaped;
                    struct timespec ts = { 0, 10 * 1000 * 1000 }; /* 10 ms */
                    nanosleep(&ts, NULL);
                }
            }
            kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
            }
        }
    }
reaped:
    g_host_alive = false;
}

static bool restart_allowed(void) {
    uint32_t max_r = g_cfg.restart_max;
    if (max_r > ECEF_MAX_RESTART_HISTORY)
        max_r = ECEF_MAX_RESTART_HISTORY;
    if (max_r == 0)
        return false;
    int64_t now = clock_us(CLOCK_MONOTONIC);
    uint32_t recent = 0;
    for (uint32_t i = 0; i < max_r; i++) {
        if (g_restart_times[i] > 0 && now - g_restart_times[i] < ECEF_RESTART_WINDOW_US)
            recent++;
    }
    return recent < max_r;
}

static void record_restart_time(void) {
    memmove(&g_restart_times[1], &g_restart_times[0],
            (ECEF_MAX_RESTART_HISTORY - 1) * sizeof(g_restart_times[0]));
    g_restart_times[0] = clock_us(CLOCK_MONOTONIC);
}

static bool spawn_host(bool is_restart) {
    if (!g_host_path || access(g_host_path, X_OK) != 0) {
        atomic_store(&g_state, ECEF_STATE_FAILED);
        pipe_emit_json(ECEF_EVT_HOST_FAILED, ECEF_VIEW_GLOBAL, 0,
                       "{\"reason\":\"host binary not executable\"}");
        return false;
    }

    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) != 0) {
        if (!is_restart || !restart_allowed()) {
            atomic_store(&g_state, ECEF_STATE_FAILED);
            pipe_emit_json(ECEF_EVT_HOST_FAILED, ECEF_VIEW_GLOBAL, 0,
                           "{\"reason\":\"socketpair failed\"}");
        }
        return false;
    }

    int bufsz = 4 << 20;
    (void)setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
    (void)setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof(bufsz));
    (void)setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
    (void)setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &bufsz, sizeof(bufsz));

    /* Ensure child_fd != 3 so posix_spawn_file_actions_adddup2(child_fd, 3)
     * always clears FD_CLOEXEC on fd 3 in the child.
     */
    if (sv[1] == 3) {
        int moved = fcntl(sv[1], F_DUPFD_CLOEXEC, 4);
        if (moved < 0) {
            close(sv[0]);
            close(sv[1]);
            return false;
        }
        close(sv[1]);
        sv[1] = moved;
    }

    char ppid_str[32];
    snprintf(ppid_str, sizeof(ppid_str), "%ld", (long)getpid());

    size_t argc = 5 + g_host_nargs;
    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    if (!argv) {
        close(sv[0]);
        close(sv[1]);
        return false;
    }
    char opt_fd[] = "--fd";
    char val_fd[] = "3";
    char opt_ppid[] = "--ppid";
    argv[0] = g_host_path;
    argv[1] = opt_fd;
    argv[2] = val_fd;
    argv[3] = opt_ppid;
    argv[4] = ppid_str;
    for (size_t i = 0; i < g_host_nargs; i++)
        argv[5 + i] = g_host_args[i];
    argv[argc] = NULL;

    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3);

    posix_spawnattr_init(&attr);
    sigset_t empty, defs;
    sigemptyset(&empty);
    sigfillset(&defs);
    sigdelset(&defs, SIGKILL);
    sigdelset(&defs, SIGSTOP);
    posix_spawnattr_setsigmask(&attr, &empty);
    posix_spawnattr_setsigdefault(&attr, &defs);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);

    char **spawn_env = environ;
    char **filtered_env = NULL;
    if (getenv("ECEF_TEST_SAN") != NULL && environ != NULL) {
        size_t nenv = 0;
        while (environ[nenv] != NULL)
            nenv++;
        filtered_env = (char **)calloc(nenv + 1, sizeof(char *));
        if (filtered_env) {
            size_t j = 0;
            for (size_t i = 0; i < nenv; i++) {
                if (strncmp(environ[i], "LD_PRELOAD=", 11) != 0)
                    filtered_env[j++] = environ[i];
            }
            filtered_env[j] = NULL;
            spawn_env = filtered_env;
        }
    }

    pid_t pid = 0;
    int rc = posix_spawn(&pid, g_host_path, &fa, &attr, argv, spawn_env);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    free(filtered_env);
    free(argv);
    close(sv[1]);

    if (rc != 0) {
        close(sv[0]);
        if (!is_restart || !restart_allowed()) {
            atomic_store(&g_state, ECEF_STATE_FAILED);
            pipe_emit_json(ECEF_EVT_HOST_FAILED, ECEF_VIEW_GLOBAL, 0,
                           "{\"reason\":\"posix_spawn failed\",\"errno\":%d}", rc);
        }
        return false;
    }

    fcntl(sv[0], F_SETFL, fcntl(sv[0], F_GETFL) | O_NONBLOCK);
    ecef_chan_init(&g_chan, sv[0], g_cfg.max_out_queue);
    g_sock_want_out = false;
    epoll_add_fd(g_chan.fd, EPOLLIN | EPOLLRDHUP, TAG_SOCK);

    g_host_pid = pid;
    atomic_store(&g_host_pid_stat, (int)pid);
    g_host_alive = true;
    g_stopping = false;
    g_is_restart = is_restart;
    g_hello_received = false;
    g_ping_pending = false;
    g_ping_misses = 0;
    atomic_store(&g_stat_ping_misses, 0);
    g_last_ping_boot = 0;
    g_last_suspend_off = 0;
    g_last_host_rx_us = 0;

    g_pidfd = open_pidfd(pid);
    if (g_pidfd >= 0)
        epoll_add_fd(g_pidfd, EPOLLIN, TAG_PIDFD);

    atomic_store(&g_state, ECEF_STATE_STARTING);

    /* Queue protocol handshake */
    char hello[64];
    int hlen = snprintf(hello, sizeof(hello), "{\"version\":%u}", ECEF_PROTO_VERSION);
    if (hlen > 0) {
        ecef_chan_queue(&g_chan, ECEF_MSG_HELLO, ECEF_FLAG_ESSENTIAL,
                       ECEF_VIEW_GLOBAL, 0, hello, (size_t)hlen);
        atomic_fetch_add(&g_stat_sent, 1);
    }

    /* Arm startup timeout until HELLO_REPLY; ping watchdog starts after handshake. */
    if (g_cfg.startup_timeout_ms > 0)
        arm_timer_ms(g_watchdog_tfd, g_cfg.startup_timeout_ms, 0);
    else
        disarm_timer(g_watchdog_tfd);

    return true;
}

static void handle_host_death(const char *reason, pid_t reaped_pid) {
    if (!g_host_alive)
        return;
    pid_t dead_pid = (reaped_pid > 0) ? reaped_pid : g_host_pid;
    bool was_stopping = g_stopping;
    teardown_host(false);

    if (was_stopping) {
        atomic_store(&g_state, ECEF_STATE_IDLE);
        pipe_emit_json(ECEF_EVT_HOST_STOPPED, ECEF_VIEW_GLOBAL, 0,
                       "{\"pid\":%d}", (int)dead_pid);
        return;
    }

    bool will_restart = restart_allowed();
    pipe_emit_json(ECEF_EVT_HOST_DIED, ECEF_VIEW_GLOBAL, 0,
                   "{\"pid\":%d,\"reason\":\"%s\",\"restarting\":%s}",
                   (int)dead_pid, reason ? reason : "unknown",
                   will_restart ? "true" : "false");

    if (!will_restart) {
        atomic_store(&g_state, ECEF_STATE_FAILED);
        pipe_emit_json(ECEF_EVT_HOST_FAILED, ECEF_VIEW_GLOBAL, 0,
                       "{\"reason\":\"restart limit exceeded\"}");
        return;
    }

    atomic_store(&g_state, ECEF_STATE_RESTARTING);
    int64_t now = clock_us(CLOCK_MONOTONIC);
    uint32_t delay = (g_restart_times[0] > 0 && now - g_restart_times[0] < ECEF_RESTART_RECENT_US)
        ? g_cfg.restart_backoff_ms : 1u;
    if (delay == 0)
        delay = 1u;
    arm_timer_ms(g_restart_tfd, delay, 0);
}

static void on_watchdog_tick(void) {
    if (drain_timerfd(g_watchdog_tfd) == 0)
        return;
    if (!g_host_alive) {
        disarm_timer(g_watchdog_tfd);
        return;
    }

    if (!g_hello_received) {
        if (host_is_stopped(g_host_pid)) {
            if (g_cfg.startup_timeout_ms > 0)
                arm_timer_ms(g_watchdog_tfd, g_cfg.startup_timeout_ms, 0);
            return;
        }
        if (g_host_pid > 0)
            kill(g_host_pid, SIGKILL);
        handle_host_death("startup timeout", 0);
        return;
    }

    int64_t mono = clock_us(CLOCK_MONOTONIC);
#ifdef CLOCK_BOOTTIME
    int64_t boot = clock_us(CLOCK_BOOTTIME);
#else
    int64_t boot = mono;
#endif
    int64_t suspend_off = boot - mono;
    bool resumed = g_last_ping_boot > 0
        && (boot - g_last_ping_boot > ECEF_PING_RESUME_US
            || suspend_off - g_last_suspend_off > ECEF_PING_SUSPEND_US);
    g_last_ping_boot = boot;
    g_last_suspend_off = suspend_off;
    if (resumed) {
        g_ping_misses = 0;
        atomic_store(&g_stat_ping_misses, 0);
        return;
    }

    if (!g_ping_pending) {
        /* WHY: Any non-PONG frame from ecef-host already proves TID_UI is
         * alive within the last ping interval, so skip redundant PINGs while
         * the host is actively emitting events.
         */
        if (g_last_host_rx_us > 0 &&
            mono - g_last_host_rx_us < (int64_t)g_cfg.ping_interval_ms * 1000LL) {
            return;
        }
        g_ping_pending = true;
        g_ping_misses = 0;
        atomic_store(&g_stat_ping_misses, 0);
        char pbuf[48];
        int plen = snprintf(pbuf, sizeof(pbuf), "{\"seq\":%u}", ++g_ping_seq);
        if (plen > 0 && (size_t)plen < sizeof(pbuf)) {
            if (ecef_chan_queue(&g_chan, ECEF_MSG_PING,
                               ECEF_FLAG_HIGH_PRIORITY | ECEF_FLAG_ESSENTIAL,
                               ECEF_VIEW_GLOBAL, g_ping_seq, pbuf, (size_t)plen)) {
                atomic_fetch_add(&g_stat_sent, 1);
            } else {
                atomic_store(&g_stat_dropped_out, g_chan.dropped);
            }
        }
    } else if (host_is_stopped(g_host_pid)) {
        g_ping_misses = 0;
        atomic_store(&g_stat_ping_misses, 0);
    } else {
        g_ping_misses++;
        atomic_store(&g_stat_ping_misses, g_ping_misses);
        if (g_ping_misses >= g_cfg.ping_miss_max) {
            if (g_host_pid > 0)
                kill(g_host_pid, SIGKILL);
            handle_host_death("hung", 0);
        }
    }
}

static void on_restart_tick(void) {
    if (drain_timerfd(g_restart_tfd) == 0)
        return;
    if (g_host_alive || g_stopping)
        return;
    record_restart_time();
    atomic_fetch_add(&g_stat_restarts, 1);
    if (!spawn_host(true)) {
        if (atomic_load(&g_state) != ECEF_STATE_FAILED && restart_allowed()) {
            uint32_t delay = g_cfg.restart_backoff_ms > 0 ? g_cfg.restart_backoff_ms : 100u;
            if (delay > 500u)
                delay = 500u;
            arm_timer_ms(g_restart_tfd, delay, 0);
        }
    }
}

/* ------------------------------------------------------------------ */
/* Host socket I/O & frame dispatch (worker thread)                   */
/* ------------------------------------------------------------------ */

static void dispatch_host_frame(const EcefHeader *h, const uint8_t *payload) {
    atomic_fetch_add(&g_stat_received, 1);

    if (h->type == ECEF_MSG_PONG) {
        g_ping_pending = false;
        g_ping_misses = 0;
        atomic_store(&g_stat_ping_misses, 0);
        return;
    }

    if (h->type == ECEF_MSG_HELLO_REPLY) {
        if (!g_hello_received) {
            g_hello_received = true;
            g_ping_pending = false;
            g_ping_misses = 0;
            atomic_store(&g_stat_ping_misses, 0);
            g_last_ping_boot = 0;
            g_last_suspend_off = 0;
            g_last_host_rx_us = 0;
            if (g_cfg.ping_interval_ms > 0)
                arm_timer_ms(g_watchdog_tfd, g_cfg.ping_interval_ms, g_cfg.ping_interval_ms);
            else
                disarm_timer(g_watchdog_tfd);
        }
        atomic_store(&g_state, ECEF_STATE_RUNNING);
        uint64_t restarts = atomic_load(&g_stat_restarts);
        if (g_is_restart) {
            pipe_emit_json(ECEF_EVT_HOST_RESTARTED, ECEF_VIEW_GLOBAL, 0,
                           "{\"pid\":%d,\"restarts\":%" PRIu64 "}",
                           (int)g_host_pid, restarts);
        } else {
            pipe_emit_json(ECEF_EVT_HOST_READY, ECEF_VIEW_GLOBAL, 0,
                           "{\"pid\":%d,\"restarts\":%" PRIu64 "}",
                           (int)g_host_pid, restarts);
        }
        /* Also forward HELLO_REPLY payload if caller wants backend details */
        pipe_enqueue(h->type, h->flags | ECEF_FLAG_ESSENTIAL, h->view_id, h->serial,
                     (const char *)payload, h->payload_len);
        return;
    }

    g_last_host_rx_us = clock_us(CLOCK_MONOTONIC);
    pipe_enqueue(h->type, h->flags, h->view_id, h->serial,
                 (const char *)payload, h->payload_len);
}

static void drain_host_socket(int *read_rc, int *parse_rc) {
    *read_rc = 0;
    *parse_rc = 0;
    if (g_chan.fd < 0)
        return;
    *read_rc = ecef_chan_read(&g_chan);
    EcefHeader h;
    const uint8_t *payload = NULL;
    int pr = 0;
    while (g_chan.fd >= 0 && (pr = ecef_chan_next(&g_chan, &h, &payload)) == 1) {
        dispatch_host_frame(&h, payload);
    }
    *parse_rc = pr;
}

static void on_sock_readable(void) {
    if (g_chan.fd < 0)
        return;
    int r = 0, pr = 0;
    drain_host_socket(&r, &pr);
    if (!g_host_alive)
        return;
    if (pr < 0) {
        handle_host_death("malformed frame", 0);
    } else if (r < 0) {
        if (g_host_pid > 0) {
            int status = 0;
            pid_t pid = g_host_pid;
            if (waitpid(pid, &status, WNOHANG) > 0) {
                char reason[64];
                format_wait_status(status, reason, sizeof(reason));
                g_host_pid = 0;
                atomic_store(&g_host_pid_stat, 0);
                handle_host_death(reason, pid);
                return;
            }
        }
        handle_host_death("socket closed", 0);
    }
}

static void flush_host_socket(void) {
    if (g_chan.fd < 0 || !ecef_chan_has_pending_out(&g_chan))
        return;
    int r = ecef_chan_flush(&g_chan);
    if (r < 0) {
        handle_host_death("socket write error", 0);
        return;
    }
    sock_update_epoll();
}

static void on_pidfd_readable(void) {
    if (g_host_pid <= 0)
        return;
    /* Drain any final frames written just before exit without losing the wait status. */
    if (g_chan.fd >= 0) {
        int r = 0, pr = 0;
        drain_host_socket(&r, &pr);
    }
    if (!g_host_alive || g_host_pid <= 0)
        return;

    int status = 0;
    pid_t pid = g_host_pid;
    pid_t r = waitpid(pid, &status, WNOHANG);
    if (r <= 0)
        return;

    char reason[64];
    format_wait_status(status, reason, sizeof(reason));

    g_host_pid = 0;
    atomic_store(&g_host_pid_stat, 0);
    handle_host_death(reason, pid);
}

/* ------------------------------------------------------------------ */
/* Command processing (worker thread)                                 */
/* ------------------------------------------------------------------ */

static void set_host_spec(char *path, char **args, size_t nargs) {
    free(g_host_path);
    if (g_host_args) {
        for (size_t i = 0; i < g_host_nargs; i++)
            free(g_host_args[i]);
        free(g_host_args);
    }
    g_host_path = path;
    g_host_args = args;
    g_host_nargs = nargs;
}

static bool process_commands(void) {
    /* Ordering invariant (paired with enqueue_cmd's `wake = (g_q_in.len == 1)'):
     * draining g_evfd BEFORE locking g_q_lock and swapping g_q_in guarantees
     * no lost wakeup.  Any push before the swap is processed in this pass; any
     * push after the swap sees len 0->1 and writes g_evfd after our drain,
     * waking epoll_wait on the next iteration. */
    uint64_t cnt;
    while (read(g_evfd, &cnt, sizeof(cnt)) > 0) {
    }

    pthread_mutex_lock(&g_q_lock);
    CmdVec work = g_q_in;
    g_q_in = g_q_drain;
    g_q_drain = work;
    g_q_in.len = 0;
    pthread_mutex_unlock(&g_q_lock);

    bool keep_running = true;
    for (size_t i = 0; i < g_q_drain.len; i++) {
        EcefCmd *c = &g_q_drain.items[i];
        switch (c->kind) {
        case CMD_SET_PIPE:
            pipe_queue_close(&g_pipe, g_epfd);
            g_pipe.fd = c->pipe_fd;
            atomic_store(&g_pipe_fd_stat, c->pipe_fd);
            break;

        case CMD_CONFIGURE:
            if (c->cfg_mask & CFG_STARTUP_TIMEOUT)
                g_cfg.startup_timeout_ms = c->cfg.startup_timeout_ms;
            if (c->cfg_mask & CFG_PING_INTERVAL)
                g_cfg.ping_interval_ms = c->cfg.ping_interval_ms;
            if (c->cfg_mask & CFG_PING_MISS_MAX)
                g_cfg.ping_miss_max = c->cfg.ping_miss_max ? c->cfg.ping_miss_max : 1u;
            if (c->cfg_mask & CFG_RESTART_BACKOFF)
                g_cfg.restart_backoff_ms = c->cfg.restart_backoff_ms;
            if (c->cfg_mask & CFG_RESTART_MAX)
                g_cfg.restart_max = c->cfg.restart_max;
            if (c->cfg_mask & CFG_MAX_PIPE) {
                g_cfg.max_pipe_pending = c->cfg.max_pipe_pending;
                g_pipe.max_pending = c->cfg.max_pipe_pending;
            }
            if (c->cfg_mask & CFG_MAX_OUT) {
                g_cfg.max_out_queue = c->cfg.max_out_queue;
                if (g_chan.fd >= 0)
                    g_chan.max_out = c->cfg.max_out_queue;
            }
            if (g_host_alive && !g_hello_received && (c->cfg_mask & CFG_STARTUP_TIMEOUT)) {
                if (g_cfg.startup_timeout_ms > 0)
                    arm_timer_ms(g_watchdog_tfd, g_cfg.startup_timeout_ms, 0);
                else
                    disarm_timer(g_watchdog_tfd);
            }
            if (g_host_alive && g_hello_received && (c->cfg_mask & CFG_PING_INTERVAL)) {
                if (g_cfg.ping_interval_ms > 0)
                    arm_timer_ms(g_watchdog_tfd, g_cfg.ping_interval_ms, g_cfg.ping_interval_ms);
                else
                    disarm_timer(g_watchdog_tfd);
            }
            break;

        case CMD_START:
            disarm_timer(g_restart_tfd);
            if (g_host_alive) {
                g_stopping = true;
                teardown_host(true);
            }
            memset(g_restart_times, 0, sizeof(g_restart_times));
            /* Ownership of host_path & args transfers to global spec */
            set_host_spec(c->host_path, c->args, c->nargs);
            c->host_path = NULL;
            c->args = NULL;
            c->nargs = 0;
            spawn_host(false);
            break;

        case CMD_SEND:
            if (g_host_alive && g_chan.fd >= 0) {
                if (ecef_chan_queue(&g_chan, c->type, c->flags, c->view_id,
                                   c->serial, c->payload, c->payload_len)) {
                    atomic_fetch_add(&g_stat_sent, 1);
                } else {
                    atomic_store(&g_stat_dropped_out, g_chan.dropped);
                }
            }
            break;

        case CMD_STOP: {
            disarm_timer(g_restart_tfd);
            g_stopping = true;
            pid_t old_pid = g_host_pid;
            if (g_host_alive)
                teardown_host(true);
            atomic_store(&g_state, ECEF_STATE_IDLE);
            pipe_emit_json(ECEF_EVT_HOST_STOPPED, ECEF_VIEW_GLOBAL, 0,
                           "{\"pid\":%d}", (int)old_pid);
            if (c->wait) {
                pipe_flush();
                sync_wait_signal(c->wait);
                c->wait = NULL;
            }
            break;
        }

        case CMD_EXIT_THREAD:
            disarm_timer(g_restart_tfd);
            g_stopping = true;
            if (g_host_alive)
                teardown_host(true);
            pipe_queue_close(&g_pipe, g_epfd);
            atomic_store(&g_pipe_fd_stat, -1);
            keep_running = false;
            if (c->wait) {
                sync_wait_signal(c->wait);
                c->wait = NULL;
            }
            break;
        }
        cmd_free_fields(c);
    }
    g_q_drain.len = 0;
    return keep_running;
}

/* ------------------------------------------------------------------ */
/* Worker thread main epoll loop                                      */
/* ------------------------------------------------------------------ */

static void *worker_main(void *arg) {
    (void)arg;
    pthread_setname_np(pthread_self(), "ecef-module");

    struct epoll_event events[16];
    bool running = true;
    while (running) {
        int n = epoll_wait(g_epfd, events, 16, -1);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        int64_t iter_t0 = clock_us(CLOCK_MONOTONIC);
        for (int i = 0; i < n; i++) {
            uint32_t tag = events[i].data.u32;
            uint32_t ev  = events[i].events;
            switch (tag) {
            case TAG_EVFD:
                if (!process_commands())
                    running = false;
                break;
            case TAG_SOCK:
                if (ev & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR))
                    on_sock_readable();
                if ((ev & EPOLLOUT) && g_host_alive)
                    flush_host_socket();
                break;
            case TAG_PIDFD:
                on_pidfd_readable();
                break;
            case TAG_WATCHDOG:
                on_watchdog_tick();
                break;
            case TAG_RESTART:
                on_restart_tick();
                break;
            case TAG_PIPE:
                pipe_flush();
                break;
            default:
                break;
            }
        }
        /* Batch flush both host socket and Emacs pipe once per epoll iteration */
        if (running) {
            flush_host_socket();
            pipe_flush();
        }
        int64_t dt_us = clock_us(CLOCK_MONOTONIC) - iter_t0;
        if (dt_us > 0) {
            uint64_t u = (uint64_t)dt_us;
            uint64_t cur = atomic_load_explicit(&g_stat_max_stall_us, memory_order_relaxed);
            while (u > cur &&
                   !atomic_compare_exchange_weak_explicit(
                       &g_stat_max_stall_us, &cur, u,
                       memory_order_relaxed, memory_order_relaxed)) {
            }
        }
    }

    set_host_spec(NULL, NULL, 0);
    ecef_buf_free(&g_pipe.write_buf);
    atomic_store(&g_thread_alive, false);
    return NULL;
}

/* ------------------------------------------------------------------ */
/* Enqueue from Emacs main thread (never blocks)                      */
/* ------------------------------------------------------------------ */

static bool enqueue_cmd(const EcefCmd *cmd) {
    pthread_mutex_lock(&g_q_lock);
    bool ok = cmd_vec_push(&g_q_in, cmd);
    /* Only signal eventfd on 0->1 transition; see ordering invariant in
     * process_commands() which drains g_evfd before locking and swapping. */
    bool wake = ok && (g_q_in.len == 1);
    pthread_mutex_unlock(&g_q_lock);
    if (wake) {
        uint64_t one = 1;
        ssize_t r;
        do {
            r = write(g_evfd, &one, sizeof(one));
        } while (r < 0 && errno == EINTR);
    }
    return ok;
}

/* ------------------------------------------------------------------ */
/* Emacs Lisp interface                                               */
/* ------------------------------------------------------------------ */

static emacs_value Qnil, Qt;

static bool env_ok(emacs_env *env) {
    return env->non_local_exit_check(env) == emacs_funcall_exit_return;
}

static char *extract_string(emacs_env *env, emacs_value val, size_t *len_out) {
    ptrdiff_t size = 0;
    if (!env->copy_string_contents(env, val, NULL, &size))
        return NULL;
    char *buf = (char *)malloc((size_t)size);
    if (!buf)
        return NULL;
    if (!env->copy_string_contents(env, val, buf, &size)) {
        free(buf);
        return NULL;
    }
    if (len_out)
        *len_out = size > 0 ? (size_t)(size - 1) : 0;
    return buf;
}

static int attach_pipe_process(emacs_env *env, emacs_value pipe_proc) {
    int fd = env->open_channel(env, pipe_proc);
    if (!env_ok(env) || fd < 0)
        return -1;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    EcefCmd cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.kind = CMD_SET_PIPE;
    cmd.pipe_fd = fd;
    if (!enqueue_cmd(&cmd)) {
        close(fd);
        return -1;
    }
    atomic_store(&g_pipe_fd_stat, fd);
    return fd;
}

/* (ecef-module-set-pipe PIPE-PROCESS) -> integer fd */
static emacs_value Fecef_module_set_pipe(emacs_env *env, ptrdiff_t nargs,
                                        emacs_value *args, void *data) {
    (void)nargs;
    (void)data;
    int fd = attach_pipe_process(env, args[0]);
    if (fd < 0)
        return Qnil;
    return env->make_integer(env, (intmax_t)fd);
}

/* (ecef-module-pipe-fd) -> integer fd or nil */
static emacs_value Fecef_module_pipe_fd(emacs_env *env, ptrdiff_t nargs,
                                       emacs_value *args, void *data) {
    (void)nargs;
    (void)args;
    (void)data;
    int fd = atomic_load(&g_pipe_fd_stat);
    return fd >= 0 ? env->make_integer(env, (intmax_t)fd) : Qnil;
}

/* (ecef-module-start HOST-PATH &optional ARGS PIPE-PROCESS) -> t */
static emacs_value Fecef_module_start(emacs_env *env, ptrdiff_t nargs,
                                     emacs_value *args, void *data) {
    (void)data;
    char *path = extract_string(env, args[0], NULL);
    if (!path)
        return Qnil;

    char **host_args = NULL;
    size_t host_nargs = 0;
    size_t host_cap = 0;

    if (nargs > 1 && env->is_not_nil(env, args[1])) {
        emacs_value list = args[1];
        emacs_value Fcar = env->intern(env, "car");
        emacs_value Fcdr = env->intern(env, "cdr");
        while (env_ok(env) && env->is_not_nil(env, list)) {
            emacs_value item = env->funcall(env, Fcar, 1, &list);
            list = env->funcall(env, Fcdr, 1, &list);
            if (!env_ok(env))
                break;
            char *s = extract_string(env, item, NULL);
            if (!s)
                break;
            if (host_nargs == host_cap) {
                size_t ncap = host_cap ? host_cap * 2u : 8u;
                char **p = (char **)realloc(host_args, ncap * sizeof(*p));
                if (!p) {
                    free(s);
                    break;
                }
                host_args = p;
                host_cap = ncap;
            }
            host_args[host_nargs++] = s;
        }
        if (!env_ok(env)) {
            free(path);
            for (size_t i = 0; i < host_nargs; i++)
                free(host_args[i]);
            free(host_args);
            return Qnil;
        }
    }

    if (nargs > 2 && env->is_not_nil(env, args[2])) {
        if (attach_pipe_process(env, args[2]) < 0) {
            free(path);
            for (size_t i = 0; i < host_nargs; i++)
                free(host_args[i]);
            free(host_args);
            return Qnil;
        }
    }

    EcefCmd cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.kind = CMD_START;
    cmd.host_path = path;
    cmd.args = host_args;
    cmd.nargs = host_nargs;
    if (!enqueue_cmd(&cmd)) {
        cmd_free_fields(&cmd);
        return Qnil;
    }
    return Qt;
}

/* (ecef-module-send VIEW-ID TYPE JSON-STRING &optional SERIAL FLAGS) -> t or nil */
static emacs_value Fecef_module_send(emacs_env *env, ptrdiff_t nargs,
                                    emacs_value *args, void *data) {
    (void)data;
    intmax_t view_id = env->extract_integer(env, args[0]);
    intmax_t type    = env->extract_integer(env, args[1]);
    if (!env_ok(env))
        return Qnil;

    char *payload = NULL;
    size_t payload_len = 0;
    if (env->is_not_nil(env, args[2])) {
        payload = extract_string(env, args[2], &payload_len);
        if (!payload)
            return Qnil;
    }

    uint32_t serial = 0;
    uint16_t flags = 0;
    if (nargs > 3 && env->is_not_nil(env, args[3]))
        serial = (uint32_t)env->extract_integer(env, args[3]);
    if (nargs > 4 && env->is_not_nil(env, args[4]))
        flags = (uint16_t)env->extract_integer(env, args[4]);
    if (!env_ok(env)) {
        free(payload);
        return Qnil;
    }

    EcefCmd cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.kind = CMD_SEND;
    cmd.view_id = (uint32_t)view_id;
    cmd.type = (uint16_t)type;
    cmd.flags = flags;
    cmd.serial = serial;
    cmd.payload = payload;
    cmd.payload_len = payload_len;

    if (!enqueue_cmd(&cmd)) {
        free(payload);
        return Qnil;
    }
    return Qt;
}

/* (ecef-module-stop &optional WAIT) -> t */
static emacs_value Fecef_module_stop(emacs_env *env, ptrdiff_t nargs,
                                    emacs_value *args, void *data) {
    (void)data;
    bool wait = nargs > 0 && env->is_not_nil(env, args[0]);
    SyncWait *sw = wait ? sync_wait_new() : NULL;

    EcefCmd cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.kind = CMD_STOP;
    cmd.wait = sw;
    if (!enqueue_cmd(&cmd)) {
        if (sw) {
            sync_wait_unref(sw);
            sync_wait_unref(sw);
        }
        return Qnil;
    }
    if (sw)
        return sync_wait_timed(sw, 2000u) ? Qt : Qnil;
    return Qt;
}

/* (ecef-module-configure PLIST) -> t */
static emacs_value Fecef_module_configure(emacs_env *env, ptrdiff_t nargs,
                                         emacs_value *args, void *data) {
    (void)nargs;
    (void)data;
    EcefCmd cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.kind = CMD_CONFIGURE;

    emacs_value Fplist_get = env->intern(env, "plist-get");
    emacs_value plist = args[0];

    struct {
        const char *kw;
        uint32_t bit;
    } opts[] = {
        { ":startup-timeout-ms", CFG_STARTUP_TIMEOUT },
        { ":ping-interval-ms",   CFG_PING_INTERVAL },
        { ":ping-miss-max",      CFG_PING_MISS_MAX },
        { ":restart-backoff-ms", CFG_RESTART_BACKOFF },
        { ":restart-max",        CFG_RESTART_MAX },
        { ":max-pipe-pending",   CFG_MAX_PIPE },
        { ":max-out-queue",      CFG_MAX_OUT },
    };

    for (size_t i = 0; i < sizeof(opts) / sizeof(opts[0]); i++) {
        emacs_value call_args[2] = { plist, env->intern(env, opts[i].kw) };
        emacs_value v = env->funcall(env, Fplist_get, 2, call_args);
        if (!env_ok(env))
            return Qnil;
        if (!env->is_not_nil(env, v))
            continue;
        intmax_t num = env->extract_integer(env, v);
        if (!env_ok(env))
            return Qnil;
        if (num < 0)
            num = 0;
        cmd.cfg_mask |= opts[i].bit;
        switch (opts[i].bit) {
        case CFG_STARTUP_TIMEOUT: cmd.cfg.startup_timeout_ms = (uint32_t)num; break;
        case CFG_PING_INTERVAL:   cmd.cfg.ping_interval_ms   = (uint32_t)num; break;
        case CFG_PING_MISS_MAX:   cmd.cfg.ping_miss_max      = (uint32_t)num; break;
        case CFG_RESTART_BACKOFF: cmd.cfg.restart_backoff_ms = (uint32_t)num; break;
        case CFG_RESTART_MAX:     cmd.cfg.restart_max        = (uint32_t)num; break;
        case CFG_MAX_PIPE:        cmd.cfg.max_pipe_pending   = (size_t)num;   break;
        case CFG_MAX_OUT:         cmd.cfg.max_out_queue      = (size_t)num;   break;
        default: break;
        }
    }

    return enqueue_cmd(&cmd) ? Qt : Qnil;
}

static const char *state_name(int st) {
    switch (st) {
    case ECEF_STATE_IDLE:       return "idle";
    case ECEF_STATE_STARTING:   return "starting";
    case ECEF_STATE_RUNNING:    return "running";
    case ECEF_STATE_RESTARTING: return "restarting";
    case ECEF_STATE_FAILED:     return "failed";
    default:                   return "unknown";
    }
}

/* (ecef-module-stats &optional RESET) -> plist */
static emacs_value Fecef_module_stats(emacs_env *env, ptrdiff_t nargs,
                                     emacs_value *args, void *data) {
    (void)data;
    bool reset = (nargs > 0 && env->is_not_nil(env, args[0]));
    uint64_t stall_us = reset
        ? atomic_exchange_explicit(&g_stat_max_stall_us, 0u, memory_order_relaxed)
        : atomic_load_explicit(&g_stat_max_stall_us, memory_order_relaxed);
    const char *st = state_name(atomic_load(&g_state));
    int pfd = atomic_load(&g_pipe_fd_stat);
    emacs_value items[] = {
        env->intern(env, ":thread-alive"),   atomic_load(&g_thread_alive) ? Qt : Qnil,
        env->intern(env, ":state"),          env->intern(env, st),
        env->intern(env, ":host-pid"),       env->make_integer(env, atomic_load(&g_host_pid_stat)),
        env->intern(env, ":pipe-fd"),        pfd >= 0 ? env->make_integer(env, pfd) : Qnil,
        env->intern(env, ":restarts"),       env->make_integer(env, (intmax_t)atomic_load(&g_stat_restarts)),
        env->intern(env, ":sent"),           env->make_integer(env, (intmax_t)atomic_load(&g_stat_sent)),
        env->intern(env, ":received"),       env->make_integer(env, (intmax_t)atomic_load(&g_stat_received)),
        env->intern(env, ":dropped-out"),    env->make_integer(env, (intmax_t)atomic_load(&g_stat_dropped_out)),
        env->intern(env, ":dropped-pipe"),   env->make_integer(env, (intmax_t)atomic_load(&g_stat_dropped_pipe)),
        env->intern(env, ":coalesced-pipe"), env->make_integer(env, (intmax_t)atomic_load(&g_stat_coalesced_pipe)),
        env->intern(env, ":ping-misses"),    env->make_integer(env, (intmax_t)atomic_load(&g_stat_ping_misses)),
        env->intern(env, ":max-stall-ms"),   env->make_float(env, (double)stall_us / 1000.0),
    };
    return env->funcall(env, env->intern(env, "list"),
                        (ptrdiff_t)(sizeof(items) / sizeof(items[0])), items);
}

/* ------------------------------------------------------------------ */
/* Optional libxcb keymap probe (for XIM delete-frame key-release sync) */
/* ------------------------------------------------------------------ */

typedef struct xcb_connection_t xcb_connection_t;
typedef struct { uint32_t sequence; } EcefXcbCookie;
typedef struct {
    uint8_t  response_type;
    uint8_t  pad0;
    uint16_t sequence;
    uint32_t length;
    uint8_t  keys[32];
} EcefXcbQueryKeymapReply;

static pthread_mutex_t g_xcb_mu = PTHREAD_MUTEX_INITIALIZER;
static void *g_xcb_dl = NULL;
static bool g_xcb_dl_tried = false;
static xcb_connection_t *(*p_xcb_connect)(const char *, int *) = NULL;
static void (*p_xcb_disconnect)(xcb_connection_t *) = NULL;
static int (*p_xcb_connection_has_error)(xcb_connection_t *) = NULL;
static EcefXcbCookie (*p_xcb_query_keymap)(xcb_connection_t *) = NULL;
static EcefXcbQueryKeymapReply *(*p_xcb_query_keymap_reply)(
    xcb_connection_t *, EcefXcbCookie, void **) = NULL;
static xcb_connection_t *g_xcb_conn = NULL;
static char *g_xcb_disp = NULL;

static void xcb_probe_close_locked(void) {
    if (g_xcb_conn && p_xcb_disconnect)
        p_xcb_disconnect(g_xcb_conn);
    g_xcb_conn = NULL;
    free(g_xcb_disp);
    g_xcb_disp = NULL;
}

static xcb_connection_t *xcb_probe_conn_locked(const char *disp) {
    if (!g_xcb_dl_tried) {
        g_xcb_dl_tried = true;
        g_xcb_dl = dlopen("libxcb.so.1", RTLD_LAZY | RTLD_LOCAL);
        if (g_xcb_dl) {
            *(void **)(&p_xcb_connect) = dlsym(g_xcb_dl, "xcb_connect");
            *(void **)(&p_xcb_disconnect) = dlsym(g_xcb_dl, "xcb_disconnect");
            *(void **)(&p_xcb_connection_has_error) = dlsym(g_xcb_dl, "xcb_connection_has_error");
            *(void **)(&p_xcb_query_keymap) = dlsym(g_xcb_dl, "xcb_query_keymap");
            *(void **)(&p_xcb_query_keymap_reply) = dlsym(g_xcb_dl, "xcb_query_keymap_reply");
        }
    }
    if (!p_xcb_connect || !p_xcb_disconnect || !p_xcb_connection_has_error ||
        !p_xcb_query_keymap || !p_xcb_query_keymap_reply)
        return NULL;

    const char *want = disp ? disp : "";
    if (g_xcb_conn) {
        if (p_xcb_connection_has_error(g_xcb_conn) != 0 ||
            strcmp(g_xcb_disp ? g_xcb_disp : "", want) != 0) {
            xcb_probe_close_locked();
        }
    }
    if (!g_xcb_conn) {
        xcb_connection_t *c = p_xcb_connect(disp, NULL);
        if (!c || p_xcb_connection_has_error(c) != 0) {
            if (c) p_xcb_disconnect(c);
            return NULL;
        }
        g_xcb_conn = c;
        g_xcb_disp = disp ? strdup(disp) : NULL;
    }
    return g_xcb_conn;
}

/* (ecef-module-x-keymap &optional DISPLAY) -> 32-byte unibyte string or nil */
static emacs_value Fecef_module_x_keymap(emacs_env *env, ptrdiff_t nargs,
                                        emacs_value *args, void *data) {
    (void)data;
    char *disp = (nargs > 0 && env->is_not_nil(env, args[0]))
                     ? extract_string(env, args[0], NULL)
                     : NULL;
    if (!env_ok(env)) {
        free(disp);
        return Qnil;
    }

    uint8_t keys[32];
    bool any = false;
    pthread_mutex_lock(&g_xcb_mu);
    xcb_connection_t *c = xcb_probe_conn_locked(disp);
    if (c) {
        EcefXcbQueryKeymapReply *km =
            p_xcb_query_keymap_reply(c, p_xcb_query_keymap(c), NULL);
        if (!km) {
            xcb_probe_close_locked();
        } else {
            memcpy(keys, km->keys, 32);
            for (int i = 0; i < 32; i++) {
                if (keys[i]) { any = true; break; }
            }
            free(km);
        }
    }
    pthread_mutex_unlock(&g_xcb_mu);
    free(disp);
    return any ? env->make_unibyte_string(env, (const char *)keys, 32) : Qnil;
}

/* Clean up worker thread & child host if Emacs exits */
static void module_atexit(void) {
    pthread_mutex_lock(&g_xcb_mu);
    xcb_probe_close_locked();
    pthread_mutex_unlock(&g_xcb_mu);
    if (!g_worker_started)
        return;
    SyncWait *sw = sync_wait_new();
    EcefCmd cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.kind = CMD_EXIT_THREAD;
    cmd.wait = sw;
    if (enqueue_cmd(&cmd) && sw) {
        (void)sync_wait_timed(sw, 1000u);
    } else if (sw) {
        sync_wait_unref(sw);
        sync_wait_unref(sw);
    }
    pthread_join(g_worker_thread, NULL);
    g_worker_started = false;
    if (g_watchdog_tfd >= 0) close(g_watchdog_tfd);
    if (g_restart_tfd >= 0) close(g_restart_tfd);
    if (g_evfd >= 0) close(g_evfd);
    if (g_epfd >= 0) close(g_epfd);
    free(g_q_in.items);
    free(g_q_drain.items);
}

typedef struct {
    const char *name;
    ptrdiff_t min_arity;
    ptrdiff_t max_arity;
    emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *);
    const char *doc;
} ModFn;

static const ModFn g_module_fns[] = {
    { "ecef-module-start", 1, 3, Fecef_module_start,
      "Start the ecef host process.\n(ecef-module-start HOST-PATH &optional ARGS PIPE-PROCESS)" },
    { "ecef-module-send", 3, 5, Fecef_module_send,
      "Send a message to the ecef host without blocking.\n(ecef-module-send VIEW-ID TYPE JSON-STRING &optional SERIAL FLAGS)" },
    { "ecef-module-stop", 0, 1, Fecef_module_stop,
      "Stop the ecef host process cleanly.\n(ecef-module-stop &optional WAIT)" },
    { "ecef-module-set-pipe", 1, 1, Fecef_module_set_pipe,
      "Attach a `make-pipe-process' for receiving events; returns the write fd.\n(ecef-module-set-pipe PIPE-PROCESS)" },
    { "ecef-module-pipe-fd", 0, 0, Fecef_module_pipe_fd,
      "Return the current event pipe write fd, or nil.\n(ecef-module-pipe-fd)" },
    { "ecef-module-configure", 1, 1, Fecef_module_configure,
      "Configure watchdog and queue parameters via a plist.\n(ecef-module-configure PLIST)" },
    { "ecef-module-stats", 0, 1, Fecef_module_stats,
      "Return a plist of module statistics; non-nil RESET clears :max-stall-ms.\n(ecef-module-stats &optional RESET)" },
    { "ecef-module-x-keymap", 0, 1, Fecef_module_x_keymap,
      "Return 32-byte X11 keymap if any key is pressed on DISPLAY, else nil.\n(ecef-module-x-keymap &optional DISPLAY)" },
};

EXPORT int emacs_module_init(struct emacs_runtime *rt) {
    if (rt->size < (ptrdiff_t)sizeof(*rt))
        return 1;
    emacs_env *env = rt->get_environment(rt);
    if (env->size < (ptrdiff_t)sizeof(struct emacs_env_28))
        return 2;

    Qnil = env->make_global_ref(env, env->intern(env, "nil"));
    Qt   = env->make_global_ref(env, env->intern(env, "t"));

    g_epfd = epoll_create1(EPOLL_CLOEXEC);
    g_evfd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    g_watchdog_tfd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    g_restart_tfd  = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
    if (g_epfd < 0 || g_evfd < 0 || g_watchdog_tfd < 0 || g_restart_tfd < 0)
        return 3;

    epoll_add_fd(g_evfd, EPOLLIN, TAG_EVFD);
    epoll_add_fd(g_watchdog_tfd, EPOLLIN, TAG_WATCHDOG);
    epoll_add_fd(g_restart_tfd, EPOLLIN, TAG_RESTART);

    pipe_queue_init(&g_pipe, g_cfg.max_pipe_pending);
    atomic_store(&g_thread_alive, true);
    if (pthread_create(&g_worker_thread, NULL, worker_main, NULL) != 0) {
        atomic_store(&g_thread_alive, false);
        return 4;
    }
    g_worker_started = true;
    atexit(module_atexit);

    emacs_value Fdefalias = env->intern(env, "defalias");
    for (size_t i = 0; i < sizeof(g_module_fns) / sizeof(g_module_fns[0]); i++) {
        emacs_value fn = env->make_function(env, g_module_fns[i].min_arity,
                                            g_module_fns[i].max_arity,
                                            g_module_fns[i].fn,
                                            g_module_fns[i].doc, NULL);
        emacs_value def_args[2] = { env->intern(env, g_module_fns[i].name), fn };
        env->funcall(env, Fdefalias, 2, def_args);
    }

    emacs_value feat = env->intern(env, "ecef-module");
    env->funcall(env, env->intern(env, "provide"), 1, &feat);
    return 0;
}
