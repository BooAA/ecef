/* proto-fuzz.c --- fuzzer for ecef_proto.h framing, channel lanes, and backpressure
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * Built with clang -fsanitize=fuzzer,address,undefined -DEWE_LIBFUZZER
 * when clang is available, or as a standalone deterministic mutation
 * fuzzer otherwise (accepting -max_total_time=N and -runs=N).
 */

#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>

#include "ecef_proto.h"

static volatile size_t sink;

static void
touch_bytes (const uint8_t *p, size_t len)
{
  if (!p || len == 0)
    return;
  /* Check for embedded NULs (forbidden by PROTOCOL.md) and touch ends/middle. */
  const void *nul = memchr (p, '\0', len);
  sink += (nul != NULL);
  sink += p[0] + p[len / 2] + p[len - 1];
}

/* --- Stream decode fuzzing with variable chunking & compaction --- */

static void
fuzz_chan_stream (const uint8_t *data, size_t size)
{
  EcefChan c;
  ecef_chan_init (&c, -1, ECEF_CHAN_MAX_OUT);

  size_t off = 0;
  size_t chunk = (size > 0 ? (size_t) (data[0] & 31u) : 0u) + 1u;
  while (off < size)
    {
      size_t n = size - off;
      if (n > chunk)
        n = chunk;
      if (c.in_pos > 0)
        {
          ecef_buf_consume (&c.in, c.in_pos);
          c.in_pos = 0;
        }
      if (!ecef_buf_append (&c.in, data + off, n))
        break;
      off += n;

      EcefHeader hdr;
      const uint8_t *payload = NULL;
      int r;
      while ((r = ecef_chan_next (&c, &hdr, &payload)) == 1)
        {
          assert (hdr.payload_len <= ECEF_MAX_PAYLOAD);
          assert (payload != NULL);
          touch_bytes (payload, hdr.payload_len);
          sink += (size_t) ecef_msg_is_high_priority (hdr.type, hdr.flags);
          sink += (size_t) ecef_msg_is_essential (hdr.type, hdr.flags);
          sink += (size_t) ecef_msg_is_coalescable (hdr.type, hdr.flags);
          sink += (size_t) hdr.view_id ^ (size_t) hdr.serial;
        }
      if (r < 0)
        break;
    }

  ecef_chan_close (&c);
}

/* --- Round-trip encode/decode fuzzing --- */

static void
fuzz_roundtrip (const uint8_t *data, size_t size)
{
  if (size < 12)
    return;

  uint16_t type = ecef_get_u16_le (data + 0);
  uint16_t flags = ecef_get_u16_le (data + 2);
  uint32_t view_id = ecef_get_u32_le (data + 4);
  uint32_t serial = ecef_get_u32_le (data + 8);
  const uint8_t *pay = data + 12;
  size_t plen = size - 12;

  /* Use a dummy non-negative fd placeholder only for queuing into buffers
   * (never flushed to kernel; reset to -1 before close). */
  EcefChan tx, rx;
  ecef_chan_init (&tx, 0, ECEF_CHAN_MAX_OUT);
  ecef_chan_init (&rx, -1, ECEF_CHAN_MAX_OUT);

  bool ok = ecef_chan_queue (&tx, type, flags, view_id, serial, pay, plen);
  assert (ok);
  const EcefBuf *src = tx.out_hi.len ? &tx.out_hi : &tx.out;
  assert (src->len == ECEF_HEADER_SIZE + plen);
  assert (ecef_buf_append (&rx.in, src->data, src->len));

  EcefHeader hdr;
  const uint8_t *rpay = NULL;
  int r = ecef_chan_next (&rx, &hdr, &rpay);
  assert (r == 1);
  assert (hdr.payload_len == plen);
  assert (hdr.type == type);
  assert (hdr.flags == flags);
  assert (hdr.view_id == view_id);
  assert (hdr.serial == serial);
  if (plen > 0)
    assert (memcmp (rpay, pay, plen) == 0);

  /* No trailing frame. */
  assert (ecef_chan_next (&rx, &hdr, &rpay) == 0);

  tx.fd = -1;
  ecef_chan_close (&tx);
  ecef_chan_close (&rx);
}

/* --- EcefBuf append/consume edge-case fuzzing --- */

static void
fuzz_buf_ops (const uint8_t *data, size_t size)
{
  EcefBuf b;
  ecef_buf_init (&b);

  size_t i = 0;
  while (i < size)
    {
      uint8_t cmd = data[i++];
      if ((cmd & 1u) == 0)
        {
          size_t n = (i < size) ? (size_t) (data[i++] & 63u) : 0u;
          if (n > size - i)
            n = size - i;
          assert (ecef_buf_append (&b, data + i, n));
          i += n;
        }
      else
        {
          size_t n = (i < size) ? (size_t) data[i++] : 0u;
          ecef_buf_consume (&b, n);
        }
      assert (b.len <= b.cap);
    }

  ecef_buf_free (&b);
}

/* --- Deterministic invariants: priority preemption & essential reserve --- */

static void
test_priority_preempt (void)
{
  enum { N_MSGS = 64, PAY_LEN = 4099 };
  uint8_t *pay = (uint8_t *) malloc (PAY_LEN);
  assert (pay != NULL);
  memset (pay, 'm', PAY_LEN);

  /* 1. Frame-boundary preemption: PING/PONG queued behind normal backlog go first. */
  int sv[2];
  assert (socketpair (AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, sv) == 0);
  EcefChan tx, rx;
  ecef_chan_init (&tx, sv[0], ECEF_CHAN_MAX_OUT);
  ecef_chan_init (&rx, sv[1], ECEF_CHAN_MAX_OUT);

  for (uint32_t i = 1; i <= 8; i++)
    assert (ecef_chan_queue (&tx, ECEF_CMD_LOAD_URL, ECEF_FLAG_NONE, i, i, pay, PAY_LEN));
  assert (ecef_chan_queue (&tx, ECEF_MSG_PING, ECEF_FLAG_HIGH_PRIORITY, 0, 100, NULL, 0));
  assert (ecef_chan_queue (&tx, ECEF_MSG_PONG, ECEF_FLAG_HIGH_PRIORITY, 0, 101, NULL, 0));
  assert (ecef_chan_has_pending_out (&tx) && tx.out_hi.len > 0 && tx.out.len > 0 && tx.out_rem == 0);

  uint32_t got = 0, expect_id = 1;
  while (got < 10)
    {
      assert (ecef_chan_flush (&tx) >= 0);
      assert (ecef_chan_read (&rx) == 0);
      EcefHeader h;
      const uint8_t *p = NULL;
      int r;
      while ((r = ecef_chan_next (&rx, &h, &p)) == 1)
        {
          if (got == 0)
            assert (h.type == ECEF_MSG_PING && h.serial == 100);
          else if (got == 1)
            assert (h.type == ECEF_MSG_PONG && h.serial == 101);
          else
            {
              assert (h.type == ECEF_CMD_LOAD_URL && h.view_id == expect_id++);
              assert (h.payload_len == PAY_LEN && memcmp (p, pay, PAY_LEN) == 0);
            }
          got++;
        }
      assert (r == 0);
    }
  assert (!ecef_chan_has_pending_out (&tx) && tx.out_rem == 0);
  ecef_chan_close (&tx);
  ecef_chan_close (&rx);

  /* 2. Mid-frame EAGAIN preemption: finish in-flight frame, then preempt with PING/PONG. */
  assert (socketpair (AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, sv) == 0);
  int small = 4096;
  setsockopt (sv[0], SOL_SOCKET, SO_SNDBUF, &small, sizeof small);
  setsockopt (sv[1], SOL_SOCKET, SO_RCVBUF, &small, sizeof small);
  ecef_chan_init (&tx, sv[0], ECEF_CHAN_MAX_OUT);
  ecef_chan_init (&rx, sv[1], ECEF_CHAN_MAX_OUT);
  for (uint32_t i = 1; i <= N_MSGS; i++)
    assert (ecef_chan_queue (&tx, ECEF_CMD_LOAD_URL, ECEF_FLAG_NONE, i, i, pay, PAY_LEN));
  int fr = ecef_chan_flush (&tx);
  assert (fr == 1);
  assert (tx.out_rem > 0 && tx.out.len > tx.out_rem);

  assert (ecef_chan_queue (&tx, ECEF_MSG_PING, ECEF_FLAG_HIGH_PRIORITY, 0, 200, NULL, 0));
  assert (ecef_chan_queue (&tx, ECEF_MSG_PONG, ECEF_FLAG_HIGH_PRIORITY, 0, 201, NULL, 0));
  assert (tx.out_hi.len > 0 && tx.out_rem > 0);
  assert (ecef_chan_flush (&tx) == 1);

  uint32_t normal_seen = 0, ping_after = 0, pong_after = 0;
  bool got_ping = false, got_pong = false;
  while (normal_seen < N_MSGS || !got_ping || !got_pong)
    {
      assert (ecef_chan_read (&rx) == 0);
      assert (ecef_chan_flush (&tx) >= 0);
      EcefHeader h;
      const uint8_t *p = NULL;
      int r;
      while ((r = ecef_chan_next (&rx, &h, &p)) == 1)
        {
          if (h.type == ECEF_MSG_PING)
            {
              assert (!got_ping);
              got_ping = true;
              ping_after = normal_seen;
            }
          else if (h.type == ECEF_MSG_PONG)
            {
              assert (got_ping && !got_pong);
              got_pong = true;
              pong_after = normal_seen;
            }
          else
            {
              assert (h.type == ECEF_CMD_LOAD_URL && h.view_id == normal_seen + 1);
              assert (h.payload_len == PAY_LEN);
              normal_seen++;
            }
        }
      assert (r == 0);
    }
  assert (ping_after >= 1 && ping_after < N_MSGS);
  assert (pong_after == ping_after);
  assert (!ecef_chan_has_pending_out (&tx) && tx.out_rem == 0);
  ecef_chan_close (&tx);
  ecef_chan_close (&rx);

  /* 3. Backpressure: saturated normal lane drops non-essential but accepts essential & hi. */
  ecef_chan_init (&tx, 0, (ECEF_HEADER_SIZE + PAY_LEN) * 2u);
  assert (ecef_chan_queue (&tx, ECEF_CMD_RESIZE, ECEF_FLAG_NONE, 1, 0, pay, PAY_LEN));
  assert (ecef_chan_queue (&tx, ECEF_CMD_RESIZE, ECEF_FLAG_NONE, 1, 0, pay, PAY_LEN));
  /* Third non-essential frame exceeds max_out -> dropped */
  assert (!ecef_chan_queue (&tx, ECEF_CMD_RESIZE, ECEF_FLAG_NONE, 1, 0, pay, PAY_LEN));
  assert (tx.dropped == 1);
  /* Essential frame fits in essential reserve */
  assert (ecef_chan_queue (&tx, ECEF_EVT_UI_REQUEST, ECEF_FLAG_ESSENTIAL, 1, 1, pay, 64));
  /* High-priority heartbeat fits in dedicated hi lane */
  assert (ecef_chan_queue (&tx, ECEF_MSG_PING, ECEF_FLAG_HIGH_PRIORITY, 0, 1, NULL, 0));
  assert (tx.out_hi.len == ECEF_HEADER_SIZE);
  tx.fd = -1;
  ecef_chan_close (&tx);

  free (pay);
}

static void
init_invariants (void)
{
  static bool inited = false;
  if (!inited)
    {
      test_priority_preempt ();
      inited = true;
    }
}

int LLVMFuzzerTestOneInput (const uint8_t *data, size_t size);

int
LLVMFuzzerTestOneInput (const uint8_t *data, size_t size)
{
  init_invariants ();
  if (size < 2)
    return 0;

  uint8_t mode = data[0] & 3u;
  const uint8_t *rest = data + 1;
  size_t rlen = size - 1;

  switch (mode)
    {
    case 0:
    case 1:
      fuzz_chan_stream (rest, rlen);
      break;
    case 2:
      fuzz_roundtrip (rest, rlen);
      break;
    case 3:
      fuzz_buf_ops (rest, rlen);
      break;
    }
  return 0;
}

#ifndef ECEF_LIBFUZZER

static uint64_t rng_state = 0x9e3779b97f4a7c15ULL;

static uint64_t
xorshift64 (void)
{
  uint64_t x = rng_state;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  rng_state = x;
  return x;
}

static size_t
make_seed (uint8_t *buf, size_t cap, int kind)
{
  static const struct {
    uint16_t type;
    uint16_t flags;
    uint32_t vid;
    uint32_t ser;
    const char *json;
  } seeds[] = {
    { ECEF_MSG_HELLO, ECEF_FLAG_ESSENTIAL, 0, 0, "{\"version\":1}" },
    { ECEF_CMD_CREATE_VIEW, ECEF_FLAG_ESSENTIAL, 1, 0, "{\"url\":\"https://example.com\",\"toplevel\":false}" },
    { ECEF_CMD_EXEC_JS, ECEF_FLAG_NONE, 1, 7, "{\"code\":\"1+1\",\"world\":1}" },
    { ECEF_EVT_TITLE, ECEF_FLAG_COALESCABLE, 1, 0, "{\"title\":\"Example\"}" },
    { ECEF_EVT_UI_REQUEST, ECEF_FLAG_ESSENTIAL, 1, 42, "{\"kind\":\"permission\",\"permission\":\"camera\"}" },
    { ECEF_CMD_UI_REPLY, ECEF_FLAG_ESSENTIAL, 1, 42, "{\"accepted\":true}" },
    { ECEF_CMD_DIAG, ECEF_FLAG_NONE, 1, 88, "{\"request\":true,\"screenshot_path\":\"/tmp/s.png\"}" },
    { ECEF_CMD_WHEEL, ECEF_FLAG_NONE, 1, 0, "{\"x\":100.0,\"y\":200.0,\"dx\":0,\"dy\":-120}" },
    { ECEF_MSG_PING, ECEF_FLAG_HIGH_PRIORITY, 0, 99, "" },
  };
  int idx = kind % (int) (sizeof (seeds) / sizeof (seeds[0]));
  EcefChan c;
  ecef_chan_init (&c, 0, ECEF_CHAN_MAX_OUT);
  size_t jlen = strlen (seeds[idx].json);
  ecef_chan_queue (&c, seeds[idx].type, seeds[idx].flags, seeds[idx].vid,
                  seeds[idx].ser, seeds[idx].json, jlen);
  const EcefBuf *src = c.out_hi.len ? &c.out_hi : &c.out;
  size_t n = src->len;
  if (n + 1 > cap)
    n = cap - 1;
  buf[0] = 0;
  memcpy (buf + 1, src->data, n);
  c.fd = -1;
  ecef_chan_close (&c);
  return n + 1;
}

int
main (int argc, char **argv)
{
  long max_secs = 0;
  unsigned long long max_runs = 100000;
  for (int i = 1; i < argc; i++)
    {
      if (!strncmp (argv[i], "-max_total_time=", 16))
        {
          max_secs = atol (argv[i] + 16);
          max_runs = 0;
        }
      else if (!strncmp (argv[i], "-runs=", 6))
        max_runs = strtoull (argv[i] + 6, NULL, 10);
    }

  enum { CAP = 4096, NSEEDS = 9 };
  uint8_t seeds[NSEEDS][CAP];
  size_t seed_lens[NSEEDS];
  for (int k = 0; k < NSEEDS; k++)
    seed_lens[k] = make_seed (seeds[k], CAP, k);

  uint8_t buf[CAP];
  time_t t0 = time (NULL);
  unsigned long long iters = 0;
  for (;;)
    {
      if (max_runs && iters >= max_runs)
        break;
      if (max_secs && (iters & 1023) == 0 && (time (NULL) - t0) >= max_secs)
        break;

      uint64_t r = xorshift64 ();
      size_t len;
      if ((r & 3) == 0)
        {
          int s = (int) ((r >> 2) % NSEEDS);
          len = seed_lens[s];
          memcpy (buf, seeds[s], len);
          int muts = (int) ((r >> 8) & 7) + 1;
          for (int m = 0; m < muts; m++)
            {
              uint64_t v = xorshift64 ();
              size_t pos = v % len;
              if ((v >> 32) & 1)
                buf[pos] ^= (uint8_t) (1u << ((v >> 40) & 7));
              else
                buf[pos] = (uint8_t) (v >> 48);
            }
          if ((r >> 16) & 1)
            len = (size_t) (xorshift64 () % len) + 1;
        }
      else
        {
          len = (size_t) (xorshift64 () % 512) + 2;
          for (size_t j = 0; j < len; j++)
            buf[j] = (uint8_t) xorshift64 ();
        }

      LLVMFuzzerTestOneInput (buf, len);
      iters++;
    }
  printf ("proto-fuzz: %llu runs in %lds, 0 crashes\n", iters, (long) (time (NULL) - t0));
  return 0;
}

#endif
