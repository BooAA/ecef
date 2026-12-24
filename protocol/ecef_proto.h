/* ecef_proto.h --- Dependency-free C11/C++20 wire protocol for ecef
 *
 * Copyright (C) 2026 ecef contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Shared by ecef-module.so (C11, no GLib) and ecef-host (C++20/CEF).
 * Wire format: 16-byte little-endian header + UTF-8 JSON payload.
 */

#ifndef ECEF_PROTO_H
#define ECEF_PROTO_H

#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ECEF_PROTO_VERSION 1u

/* Limits */
#define ECEF_HEADER_SIZE             16u
#define ECEF_MAX_PAYLOAD             (16u << 20)  /* 16 MiB */
#define ECEF_CHAN_MAX_OUT            (4u << 20)   /* 4 MiB normal lane soft cap */
#define ECEF_CHAN_ESSENTIAL_RESERVE  (256u << 10) /* 256 KiB essential/hi reserve */
#define ECEF_CHAN_MAX_IN             (32u << 20)  /* 32 MiB read buffer cap */
#define ECEF_BUF_IDLE_CAP            (256u << 10) /* 256 KiB idle shrink cap */

/* View ID ranges */
#define ECEF_VIEW_GLOBAL             0u
#define ECEF_VIEW_HOST_BIT           0x80000000u

/* Message flags */
enum {
    ECEF_FLAG_NONE          = 0x0000u,
    ECEF_FLAG_HIGH_PRIORITY = 0x0001u,
    ECEF_FLAG_ESSENTIAL     = 0x0002u,
    ECEF_FLAG_COALESCABLE   = 0x0004u,
};

/* Message types */
enum {
    /* Control & heartbeat (1..99) */
    ECEF_MSG_HELLO           = 1,
    ECEF_MSG_HELLO_REPLY     = 2,
    ECEF_MSG_PING            = 3,
    ECEF_MSG_PONG            = 4,
    ECEF_MSG_SHUTDOWN        = 5,

    /* Module -> Host commands (100..499) */
    ECEF_CMD_CREATE_VIEW     = 100,
    ECEF_CMD_DESTROY_VIEW    = 101,
    ECEF_CMD_REPARENT        = 102,
    ECEF_CMD_RESIZE          = 103,
    ECEF_CMD_SET_VISIBLE     = 104,
    ECEF_CMD_SET_FOCUS       = 105,
    ECEF_CMD_LOAD_URL        = 110,
    ECEF_CMD_NAVIGATE        = 111,
    ECEF_CMD_SET_ZOOM        = 112,
    ECEF_CMD_FIND_TEXT       = 113,
    ECEF_CMD_EXEC_JS         = 120,
    ECEF_CMD_USER_SCRIPT     = 121,
    ECEF_CMD_SET_KEYS        = 130,
    ECEF_CMD_UI_REPLY        = 131,
    ECEF_CMD_DOWNLOAD_ACTION = 132,
    ECEF_CMD_CLIPBOARD       = 133,
    ECEF_CMD_POINTER_MOVE    = 134,
    ECEF_CMD_SET_USER_AGENT  = 135,
    ECEF_CMD_CLICK           = 136,
    ECEF_CMD_CLEAR_PERMISSIONS = 137,
    ECEF_CMD_SET_AUDIO_MUTED = 138,
    ECEF_CMD_SET_SETTINGS    = 139,
    ECEF_CMD_DIAG            = 140,
    ECEF_CMD_WHEEL           = 141,
    ECEF_CMD_PRINT_TO_PDF    = 142,
    ECEF_CMD_DEVTOOLS        = 143,
    ECEF_CMD_MEDIA_LIST      = 144,
    ECEF_CMD_MEDIA_DOWNLOAD  = 145,

    /* Host -> Module events (500..899) */
    ECEF_EVT_TITLE           = 500,
    ECEF_EVT_URL             = 501,
    ECEF_EVT_LOAD_PROGRESS   = 502,
    ECEF_EVT_LOAD_STATE      = 503,
    ECEF_EVT_LINK_HOVERED    = 504,
    ECEF_EVT_FIND_RESULT     = 505,
    ECEF_EVT_XWINDOW         = 506,
    ECEF_EVT_FOCUS_CHANGED   = 507,
    ECEF_EVT_KEY             = 508,
    ECEF_EVT_JS_RESULT       = 509,
    ECEF_EVT_SCRIPT_MSG      = 510,
    ECEF_EVT_UI_REQUEST      = 511,
    ECEF_EVT_NEW_VIEW        = 512,
    ECEF_EVT_DOWNLOAD        = 513,
    ECEF_EVT_FULLSCREEN      = 514,
    ECEF_EVT_RENDER_CRASH    = 515,
    ECEF_EVT_GPU_FAILED      = 516,
    ECEF_EVT_NOTIFICATION    = 517,
    ECEF_EVT_AUDIO_STATE     = 518,
    ECEF_EVT_CLOSE_REQUESTED = 519,
    ECEF_EVT_DIAG            = 520,
    ECEF_EVT_PRINT_RESULT    = 521,
    ECEF_EVT_CONSOLE         = 522,
    ECEF_EVT_MEDIA_LIST      = 523,

    /* Module-synthesized lifecycle events (900..999, pipe only) */
    ECEF_EVT_HOST_READY      = 900,
    ECEF_EVT_HOST_DIED       = 901,
    ECEF_EVT_HOST_RESTARTED  = 902,
    ECEF_EVT_HOST_FAILED     = 903,
    ECEF_EVT_HOST_STOPPED    = 904,

    /* Application / test range (1000..65535) */
    ECEF_MSG_USER_BASE       = 1000,
};

typedef struct {
    uint32_t payload_len;
    uint16_t type;
    uint16_t flags;
    uint32_t view_id;
    uint32_t serial;
} EcefHeader;

/* Little-endian encode/decode helpers */
static inline void ecef_put_u16_le(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
}

static inline void ecef_put_u32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline uint16_t ecef_get_u16_le(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static inline uint32_t ecef_get_u32_le(const uint8_t *p) {
    return (uint32_t)p[0]
        | ((uint32_t)p[1] << 8)
        | ((uint32_t)p[2] << 16)
        | ((uint32_t)p[3] << 24);
}

static inline void ecef_header_encode(uint8_t out[ECEF_HEADER_SIZE], const EcefHeader *h) {
    ecef_put_u32_le(out + 0, h->payload_len);
    ecef_put_u16_le(out + 4, h->type);
    ecef_put_u16_le(out + 6, h->flags);
    ecef_put_u32_le(out + 8, h->view_id);
    ecef_put_u32_le(out + 12, h->serial);
}

static inline void ecef_header_decode(const uint8_t in[ECEF_HEADER_SIZE], EcefHeader *h) {
    h->payload_len = ecef_get_u32_le(in + 0);
    h->type        = ecef_get_u16_le(in + 4);
    h->flags       = ecef_get_u16_le(in + 6);
    h->view_id     = ecef_get_u32_le(in + 8);
    h->serial      = ecef_get_u32_le(in + 12);
}

static inline bool ecef_msg_is_high_priority(uint16_t type, uint16_t flags) {
    return type == ECEF_MSG_PING || type == ECEF_MSG_PONG
        || (flags & ECEF_FLAG_HIGH_PRIORITY) != 0;
}

static inline bool ecef_msg_is_essential(uint16_t type, uint16_t flags) {
    if ((flags & ECEF_FLAG_ESSENTIAL) != 0)
        return true;
    switch (type) {
    case ECEF_MSG_HELLO:
    case ECEF_MSG_HELLO_REPLY:
    case ECEF_MSG_PING:
    case ECEF_MSG_PONG:
    case ECEF_MSG_SHUTDOWN:
    case ECEF_CMD_CREATE_VIEW:
    case ECEF_CMD_DESTROY_VIEW:
    case ECEF_CMD_REPARENT:
    case ECEF_CMD_USER_SCRIPT:
    case ECEF_CMD_SET_KEYS:
    case ECEF_CMD_UI_REPLY:
    case ECEF_CMD_DOWNLOAD_ACTION:
    case ECEF_CMD_SET_USER_AGENT:
    case ECEF_CMD_CLEAR_PERMISSIONS:
    case ECEF_CMD_SET_SETTINGS:
    case ECEF_CMD_PRINT_TO_PDF:
    case ECEF_CMD_DEVTOOLS:
    case ECEF_CMD_MEDIA_LIST:
    case ECEF_CMD_MEDIA_DOWNLOAD:
    case ECEF_EVT_XWINDOW:
    case ECEF_EVT_KEY:
    case ECEF_EVT_UI_REQUEST:
    case ECEF_EVT_NEW_VIEW:
    case ECEF_EVT_DOWNLOAD:
    case ECEF_EVT_FULLSCREEN:
    case ECEF_EVT_RENDER_CRASH:
    case ECEF_EVT_GPU_FAILED:
    case ECEF_EVT_NOTIFICATION:
    case ECEF_EVT_CLOSE_REQUESTED:
    case ECEF_EVT_PRINT_RESULT:
    case ECEF_EVT_MEDIA_LIST:
    case ECEF_EVT_HOST_READY:
    case ECEF_EVT_HOST_DIED:
    case ECEF_EVT_HOST_RESTARTED:
    case ECEF_EVT_HOST_FAILED:
    case ECEF_EVT_HOST_STOPPED:
        return true;
    default:
        return false;
    }
}

static inline bool ecef_msg_is_coalescable(uint16_t type, uint16_t flags) {
    if ((flags & ECEF_FLAG_COALESCABLE) != 0)
        return true;
    switch (type) {
    case ECEF_EVT_TITLE:
    case ECEF_EVT_URL:
    case ECEF_EVT_LOAD_PROGRESS:
    case ECEF_EVT_LINK_HOVERED:
    case ECEF_EVT_FIND_RESULT:
    case ECEF_EVT_AUDIO_STATE:
        return true;
    default:
        return false;
    }
}

/* Simple growable byte buffer */
typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} EcefBuf;

static inline void ecef_buf_init(EcefBuf *b) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static inline void ecef_buf_free(EcefBuf *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static inline bool ecef_buf_reserve(EcefBuf *b, size_t add) {
    if (add > SIZE_MAX - b->len)
        return false;
    size_t need = b->len + add;
    if (need <= b->cap)
        return true;
    size_t ncap = b->cap ? b->cap : 4096u;
    while (ncap < need) {
        if (ncap > SIZE_MAX / 2u) {
            ncap = need;
            break;
        }
        ncap *= 2u;
    }
    uint8_t *p = (uint8_t *)realloc(b->data, ncap);
    if (!p)
        return false;
    b->data = p;
    b->cap = ncap;
    return true;
}

static inline bool ecef_buf_append(EcefBuf *b, const void *src, size_t n) {
    if (n == 0)
        return true;
    if (!ecef_buf_reserve(b, n))
        return false;
    memcpy(b->data + b->len, src, n);
    b->len += n;
    return true;
}

static inline void ecef_buf_maybe_shrink(EcefBuf *b, size_t max_idle_cap) {
    if (b->len == 0 && b->cap > max_idle_cap) {
        uint8_t *p = (uint8_t *)realloc(b->data, max_idle_cap);
        if (p) {
            b->data = p;
            b->cap = max_idle_cap;
        }
    }
}

static inline void ecef_buf_consume(EcefBuf *b, size_t n) {
    if (n >= b->len) {
        b->len = 0;
        ecef_buf_maybe_shrink(b, ECEF_BUF_IDLE_CAP);
        return;
    }
    memmove(b->data, b->data + n, b->len - n);
    b->len -= n;
}

/* Framed non-blocking socket channel with normal + high-priority lanes */
typedef struct {
    int fd;
    EcefBuf out;          /* normal lane */
    EcefBuf out_hi;       /* high-priority heartbeat lane */
    size_t out_rem;      /* remaining bytes of in-flight normal frame (0 = boundary) */
    EcefBuf in;           /* incoming bytes */
    size_t in_pos;       /* read cursor into `in` */
    size_t max_out;      /* soft cap for normal lane */
    uint64_t dropped;    /* dropped outgoing frames due to backpressure */
} EcefChan;

static inline void ecef_chan_init(EcefChan *c, int fd, size_t max_out) {
    c->fd = fd;
    ecef_buf_init(&c->out);
    ecef_buf_init(&c->out_hi);
    c->out_rem = 0;
    ecef_buf_init(&c->in);
    c->in_pos = 0;
    c->max_out = max_out ? max_out : ECEF_CHAN_MAX_OUT;
    c->dropped = 0;
}

static inline void ecef_chan_close(EcefChan *c) {
    if (c->fd >= 0) {
        close(c->fd);
        c->fd = -1;
    }
    ecef_buf_free(&c->out);
    ecef_buf_free(&c->out_hi);
    c->out_rem = 0;
    ecef_buf_free(&c->in);
    c->in_pos = 0;
}

static inline bool ecef_chan_has_pending_out(const EcefChan *c) {
    return c->out.len > 0 || c->out_hi.len > 0;
}

/* Enqueue a frame. Returns true on success, false if dropped (oversize/full/OOM). */
static inline bool ecef_chan_queue(EcefChan *c, uint16_t type, uint16_t flags,
                                  uint32_t view_id, uint32_t serial,
                                  const void *payload, size_t payload_len) {
    if (c->fd < 0 || payload_len > ECEF_MAX_PAYLOAD) {
        c->dropped++;
        return false;
    }
    size_t need = ECEF_HEADER_SIZE + payload_len;
    bool hi = ecef_msg_is_high_priority(type, flags);
    bool ess = ecef_msg_is_essential(type, flags);
    EcefBuf *dst = hi ? &c->out_hi : &c->out;
    size_t cap = hi ? ECEF_CHAN_ESSENTIAL_RESERVE
                    : c->max_out + (ess ? ECEF_CHAN_ESSENTIAL_RESERVE : 0u);

    if (dst->len > 0 && (need > cap || dst->len > cap - need)) {
        c->dropped++;
        return false;
    }

    if (!ecef_buf_reserve(dst, need)) {
        c->dropped++;
        return false;
    }

    EcefHeader h = {
        .payload_len = (uint32_t)payload_len,
        .type = type,
        .flags = flags,
        .view_id = view_id,
        .serial = serial,
    };
    uint8_t hdr[ECEF_HEADER_SIZE];
    ecef_header_encode(hdr, &h);
    memcpy(dst->data + dst->len, hdr, ECEF_HEADER_SIZE);
    dst->len += ECEF_HEADER_SIZE;
    if (payload_len > 0 && payload != NULL) {
        memcpy(dst->data + dst->len, payload, payload_len);
        dst->len += payload_len;
    }
    return true;
}

static inline int ecef_chan_write_buf(int fd, EcefBuf *buf, size_t limit, size_t *rem) {
    size_t done = 0;
    int ret = 0;
    while (done < limit) {
        ssize_t n = send(fd, buf->data + done, limit - done, MSG_NOSIGNAL | MSG_DONTWAIT);
        if (n > 0) {
            done += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            ret = 1;
            break;
        } else {
            ret = -1;
            break;
        }
    }
    if (done == 0)
        return ret;

    if (rem) {
        if (done == buf->len) {
            *rem = 0;
        } else {
            size_t off = 0, adv = done;
            while (adv > 0) {
                if (*rem == 0) {
                    uint32_t plen = ecef_get_u32_le(buf->data + off);
                    *rem = ECEF_HEADER_SIZE + (size_t)plen;
                }
                size_t step = adv < *rem ? adv : *rem;
                *rem -= step;
                off += step;
                adv -= step;
            }
        }
    }
    ecef_buf_consume(buf, done);
    return ret;
}

/* Flush queued bytes non-blockingly.
 * Returns: 0 = all written, 1 = EAGAIN (more pending), -1 = fatal error.
 */
static inline int ecef_chan_flush(EcefChan *c) {
    if (c->fd < 0)
        return -1;
    int r;
    if (c->out_rem > 0 && c->out_hi.len > 0) {
        r = ecef_chan_write_buf(c->fd, &c->out, c->out_rem, &c->out_rem);
        if (r != 0)
            return r;
    }
    if (c->out_hi.len > 0) {
        r = ecef_chan_write_buf(c->fd, &c->out_hi, c->out_hi.len, NULL);
        if (r != 0)
            return r;
    }
    if (c->out.len > 0) {
        return ecef_chan_write_buf(c->fd, &c->out, c->out.len, &c->out_rem);
    }
    return 0;
}

/* Read available bytes from socket non-blockingly.
 * Returns: 0 = ok (may have read 0 on EAGAIN), -1 = EOF or fatal error.
 */
static inline int ecef_chan_read(EcefChan *c) {
    if (c->fd < 0)
        return -1;
    if (c->in_pos > 0) {
        ecef_buf_consume(&c->in, c->in_pos);
        c->in_pos = 0;
    }
    for (;;) {
        if (c->in.len >= ECEF_CHAN_MAX_IN)
            return 0;
        uint8_t tmp[65536];
        size_t want = sizeof(tmp);
        if (ECEF_CHAN_MAX_IN - c->in.len < want)
            want = ECEF_CHAN_MAX_IN - c->in.len;
        ssize_t n = recv(c->fd, tmp, want, MSG_DONTWAIT);
        if (n > 0) {
            if (!ecef_buf_append(&c->in, tmp, (size_t)n))
                return -1;
            if ((size_t)n < want)
                return 0;
        } else if (n == 0) {
            return -1;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            return 0;
        } else {
            return -1;
        }
    }
}

/* Peek/consume next complete frame.
 * Returns:
 *   1 if a frame was decoded into *hdr and *payload_out (pointer valid until next
 *     ecef_chan_read or ecef_chan_next call; NOT NUL-terminated).
 *   0 if incomplete (need more bytes).
 *  -1 if malformed (payload_len > ECEF_MAX_PAYLOAD).
 */
static inline int ecef_chan_next(EcefChan *c, EcefHeader *hdr, const uint8_t **payload_out) {
    size_t avail = c->in.len - c->in_pos;
    if (avail < ECEF_HEADER_SIZE) {
        if (c->in.len == 0)
            ecef_buf_maybe_shrink(&c->in, ECEF_BUF_IDLE_CAP);
        return 0;
    }
    const uint8_t *p = c->in.data + c->in_pos;
    ecef_header_decode(p, hdr);
    if (hdr->payload_len > ECEF_MAX_PAYLOAD)
        return -1;
    size_t frame_len = ECEF_HEADER_SIZE + (size_t)hdr->payload_len;
    if (avail < frame_len)
        return 0;
    *payload_out = p + ECEF_HEADER_SIZE;
    c->in_pos += frame_len;
    if (c->in_pos == c->in.len) {
        c->in.len = 0;
        c->in_pos = 0;
    }
    return 1;
}

#ifdef __cplusplus
}
#endif

#endif /* ECEF_PROTO_H */
