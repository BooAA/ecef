// SPDX-License-Identifier: GPL-3.0-or-later
// ipc-fuzz.cpp --- fuzzer for Chromium switch merging, Emacs key spec parsing,
// and multi-view IPC protocol coalescing/backpressure sequences.
//
// Built with clang++ -fsanitize=fuzzer,address,undefined -DECEF_LIBFUZZER
// when clang++ is available, or as a standalone ASan+UBSan corpus replay
// and mutation fuzzer otherwise (accepting -max_total_time=N, -runs=N, and
// corpus file/directory arguments).

#include "chromium_flags.h"
#include "ecef_proto.h"
#include "hls_parser.h"
#include "keys.h"
#include "media_sniffer.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <map>
#include <string>
#include <sys/stat.h>
#include <utility>
#include <vector>

static volatile size_t g_sink = 0;

static void fuzzChromiumFlags(const uint8_t *data, size_t size)
{
    // Cap string length to keep quadratic feature dedup fast under large fuzz inputs.
    const size_t n = size > 4096 ? 4096 : size;
    std::string raw(reinterpret_cast<const char *>(data), n);

    ecef::ChromiumFlagOptions opt;
    opt.wayland = (n > 0) && ((data[0] & 1u) != 0);
    opt.hwVideoDecode = (n > 0) && ((data[0] & 2u) != 0);

    auto sw = ecef::mergeChromiumSwitches(opt, raw.c_str());
    std::string formatted = ecef::formatChromiumSwitches(sw);
    g_sink += sw.size() + formatted.size();

    // Exercise mergeFeatureList directly with split halves.
    size_t mid = n / 2;
    std::string merged = ecef::mergeFeatureList(raw.substr(0, mid), raw.substr(mid));
    g_sink += merged.size();

    // Exercise CLI arg helpers with synthetic argv derived from whitespace tokens.
    std::vector<std::string> toks;
    toks.emplace_back("ecef-host");
    size_t pos = 0;
    while (pos < raw.size() && toks.size() < 16) {
        while (pos < raw.size() && (raw[pos] == ' ' || raw[pos] == '\n' || raw[pos] == '\0')) ++pos;
        if (pos >= raw.size()) break;
        size_t start = pos;
        while (pos < raw.size() && raw[pos] != ' ' && raw[pos] != '\n' && raw[pos] != '\0') ++pos;
        toks.emplace_back(raw.substr(start, pos - start));
    }
    std::vector<char *> argv;
    argv.reserve(toks.size());
    for (auto &t : toks) argv.push_back(t.data());
    g_sink += static_cast<size_t>(
        ecef::hwVideoDecodeRequested(static_cast<int>(argv.size()), argv.data(), raw.c_str()));
    g_sink += static_cast<size_t>(
        ecef::pdfViewerRequested(static_cast<int>(argv.size()), argv.data(), raw.c_str()));
}

static void fuzzKeys(const uint8_t *data, size_t size)
{
    const size_t n = size > 2048 ? 2048 : size;
    std::string text(reinterpret_cast<const char *>(data), n);

    std::vector<ecef::KeySpec> unfocus;
    std::vector<ecef::KeySpec> forward;

    size_t start = 0;
    size_t idx = 0;
    while (start <= text.size() && idx < 64) {
        size_t nl = text.find('\n', start);
        std::string line = (nl == std::string::npos)
            ? text.substr(start)
            : text.substr(start, nl - start);
        ecef::KeySpec ks;
        if (ecef::parseEmacsKeySpec(line, ks)) {
            assert(ks.vkey != 0);
            assert(ks.spec == line);
            if ((idx & 1u) == 0) {
                unfocus.push_back(ks);
            } else {
                forward.push_back(ks);
            }
        }
        ++idx;
        if (nl == std::string::npos) break;
        start = nl + 1;
    }

    ecef::KeyMatcher matcher;
    matcher.setKeys(unfocus, forward);

    // Every registered unfocus key must match as unfocus.
    for (const auto &k : unfocus) {
        bool isUnfocus = false;
        std::string specOut;
        bool matched = matcher.matchKey(k.vkey, k.mods, &isUnfocus, &specOut);
        assert(matched);
        assert(isUnfocus);
        g_sink += specOut.size();
    }

    // Probe arbitrary CefKeyEvent values derived from input bytes.
    if (size >= 8) {
        CefKeyEvent ev{};
        ev.type = (data[0] & 1u) ? KEYEVENT_RAWKEYDOWN : KEYEVENT_KEYDOWN;
        ev.windows_key_code = static_cast<int>(data[1]);
        ev.modifiers = static_cast<uint32_t>(data[2]) | (static_cast<uint32_t>(data[3]) << 8);
        bool isUnfocus = false;
        std::string specOut;
        g_sink += static_cast<size_t>(matcher.match(ev, &isUnfocus, &specOut));
        g_sink += specOut.size();
    }
}

static void fuzzMultiViewProtocol(const uint8_t *data, size_t size)
{
    // Exercise multi-view queuing, coalescing classification, and tight backpressure.
    EcefChan tx;
    EcefChan rx;
    // Small normal-lane cap (512 bytes) to trigger backpressure & essential reserve paths.
    ecef_chan_init(&tx, 0, 512);
    ecef_chan_init(&rx, -1, 512);

    // Track latest coalescable payload per (view_id, type).
    std::map<std::pair<uint32_t, uint16_t>, std::vector<uint8_t>> coalesced;

    size_t off = 0;
    size_t count = 0;
    while (off + 8 <= size && count < 128) {
        uint16_t mtype = ecef_get_u16_le(data + off);
        uint16_t flags = ecef_get_u16_le(data + off + 2);
        uint32_t vid = static_cast<uint32_t>(data[off + 4] & 7u);
        uint32_t serial = static_cast<uint32_t>(data[off + 5]);
        size_t plen = static_cast<size_t>(data[off + 6]);
        off += 8;
        if (plen > size - off) plen = size - off;
        const uint8_t *pay = (plen > 0) ? (data + off) : nullptr;
        off += plen;

        if (ecef_msg_is_coalescable(mtype, flags)) {
            coalesced[{vid, mtype}] = pay ? std::vector<uint8_t>(pay, pay + plen)
                                          : std::vector<uint8_t>{};
        }
        bool ok = ecef_chan_queue(&tx, mtype, flags, vid, serial, pay, plen);
        g_sink += static_cast<size_t>(ok);
        ++count;
    }

    // Drain high-priority lane then normal lane through rx decoder.
    auto drainBuf = [&](const EcefBuf &src) {
        if (src.len == 0) return;
        if (!ecef_buf_append(&rx.in, src.data, src.len)) return;
        EcefHeader hdr{};
        const uint8_t *rpay = nullptr;
        int r = 0;
        while ((r = ecef_chan_next(&rx, &hdr, &rpay)) == 1) {
            assert(hdr.payload_len <= ECEF_MAX_PAYLOAD);
            g_sink += hdr.type ^ hdr.view_id ^ hdr.serial ^ hdr.payload_len;
        }
        assert(r == 0);
    };
    drainBuf(tx.out_hi);
    drainBuf(tx.out);
    g_sink += coalesced.size() + static_cast<size_t>(tx.dropped);

    tx.fd = -1;
    ecef_chan_close(&tx);
    ecef_chan_close(&rx);
}

static void fuzzMediaAndHls(const uint8_t *data, size_t size)
{
    const size_t n = size > 4096 ? 4096 : size;
    std::string text(reinterpret_cast<const char *>(data), n);

    // Split fuzz input into URL/MIME/content pieces for sniffer and HLS parser.
    size_t nl = text.find('\n');
    std::string first = (nl == std::string::npos) ? text : text.substr(0, nl);
    std::string rest = (nl == std::string::npos) ? text : text.substr(nl + 1);

    std::string label;
    auto kind = ecef::classifyMedia(first, rest.substr(0, std::min<size_t>(rest.size(), 64)), &label);
    g_sink += static_cast<size_t>(kind) + label.size();
    g_sink += static_cast<size_t>(ecef::parseMediaSize(first, rest.substr(0, std::min<size_t>(rest.size(), 64))));
    g_sink += ecef::sanitizeMediaFilename(first, ".mp4").size();

    std::string resolved = ecef::resolveHlsUrl("https://example.com/a/b/master.m3u8", first);
    g_sink += resolved.size();

    auto parsed = ecef::parseHlsPlaylist(text, "https://example.com/a/b/master.m3u8");
    g_sink += static_cast<size_t>(parsed.status) + parsed.variants.size() + parsed.segments.size();
    if (parsed.status == ecef::HlsParseStatus::Ok) {
        std::vector<std::string> kNames(parsed.keys.size(), "v_key_000.key");
        std::vector<std::string> mNames(parsed.maps.size(), "v_map_000.bin");
        std::vector<std::string> sNames(parsed.segments.size(), "v_seg_000000.ts");
        std::string rw = ecef::rewriteLocalMediaPlaylist(parsed, kNames, mNames, sNames);
        // Security invariant: rewritten local playlist must never contain \r, \0,
        // schemes (://), path separators (/ or \), or ".." traversal in any URI/line.
        assert(rw.find('\r') == std::string::npos);
        assert(rw.find('\0') == std::string::npos);
        assert(rw.find("://") == std::string::npos);
        assert(rw.find("..") == std::string::npos);
        size_t pos = 0;
        while (pos < rw.size()) {
            size_t nl = rw.find('\n', pos);
            std::string line = (nl == std::string::npos) ? rw.substr(pos) : rw.substr(pos, nl - pos);
            if (!line.empty() && line[0] != '#') {
                assert(line.find('/') == std::string::npos);
                assert(line.find('\\') == std::string::npos);
                assert(line == "v_seg_000000.ts");
            } else if (line.rfind("#EXT-X-KEY:", 0) == 0 || line.rfind("#EXT-X-MAP:", 0) == 0) {
                size_t u = line.find("URI=\"");
                if (u != std::string::npos) {
                    size_t endq = line.find('"', u + 5);
                    assert(endq != std::string::npos);
                    std::string uri = line.substr(u + 5, endq - (u + 5));
                    assert(uri.find('/') == std::string::npos);
                    assert(uri.find('\\') == std::string::npos);
                    assert(uri.find("..") == std::string::npos);
                    assert(uri.find("://") == std::string::npos);
                }
            }
            if (nl == std::string::npos) break;
            pos = nl + 1;
        }
        g_sink += rw.size();
    }

    // Exercise new media IPC command/event framing & essential classification.
    assert(ecef_msg_is_essential(ECEF_CMD_MEDIA_LIST, 0));
    assert(ecef_msg_is_essential(ECEF_CMD_MEDIA_DOWNLOAD, 0));
    assert(ecef_msg_is_essential(ECEF_EVT_MEDIA_LIST, 0));
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (!data || size == 0) {
        fuzzChromiumFlags(reinterpret_cast<const uint8_t *>(""), 0);
        fuzzKeys(reinterpret_cast<const uint8_t *>(""), 0);
        fuzzMultiViewProtocol(reinterpret_cast<const uint8_t *>(""), 0);
        fuzzMediaAndHls(reinterpret_cast<const uint8_t *>(""), 0);
        return 0;
    }

    // Run all four domains on small inputs, or dispatch by first byte on larger ones.
    if (size <= 256) {
        fuzzChromiumFlags(data, size);
        fuzzKeys(data, size);
        fuzzMultiViewProtocol(data, size);
        fuzzMediaAndHls(data, size);
    } else {
        switch (data[0] % 4u) {
        case 0:
            fuzzChromiumFlags(data + 1, size - 1);
            break;
        case 1:
            fuzzKeys(data + 1, size - 1);
            break;
        case 2:
            fuzzMultiViewProtocol(data + 1, size - 1);
            break;
        default:
            fuzzMediaAndHls(data + 1, size - 1);
            break;
        }
    }
    return 0;
}

#ifndef ECEF_LIBFUZZER

static uint64_t g_rng = 0x517cc1b727220a95ULL;

static uint64_t xorshift64()
{
    uint64_t x = g_rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    g_rng = x;
    return x;
}

static bool readFileBytes(const std::string &path, std::vector<uint8_t> &out)
{
    FILE *f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    out.clear();
    uint8_t chunk[4096];
    size_t n = 0;
    while ((n = std::fread(chunk, 1, sizeof(chunk), f)) > 0) {
        out.insert(out.end(), chunk, chunk + n);
    }
    std::fclose(f);
    return true;
}

static void collectCorpus(const std::string &path, std::vector<std::vector<uint8_t>> &corpus)
{
    struct stat st{};
    if (stat(path.c_str(), &st) != 0) return;
    if (S_ISREG(st.st_mode)) {
        std::vector<uint8_t> data;
        if (readFileBytes(path, data)) corpus.push_back(std::move(data));
        return;
    }
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path.c_str());
        if (!d) return;
        while (dirent *ent = readdir(d)) {
            if (ent->d_name[0] == '.') continue;
            std::string full = path + "/" + ent->d_name;
            struct stat fst{};
            if (stat(full.c_str(), &fst) == 0 && S_ISREG(fst.st_mode)) {
                std::vector<uint8_t> data;
                if (readFileBytes(full, data)) corpus.push_back(std::move(data));
            }
        }
        closedir(d);
    }
}

int main(int argc, char **argv)
{
    long maxSecs = 0;
    bool hasRuns = false;
    unsigned long long maxRuns = 100000;
    std::vector<std::vector<uint8_t>> corpus;

    for (int i = 1; i < argc; ++i) {
        if (std::strncmp(argv[i], "-max_total_time=", 16) == 0) {
            maxSecs = std::atol(argv[i] + 16);
            if (!hasRuns) maxRuns = 0;
        } else if (std::strncmp(argv[i], "-runs=", 6) == 0) {
            maxRuns = std::strtoull(argv[i] + 6, nullptr, 10);
            hasRuns = true;
        } else if (argv[i][0] != '-') {
            collectCorpus(argv[i], corpus);
        }
    }

    for (const auto &seed : corpus) {
        LLVMFuzzerTestOneInput(seed.empty() ? nullptr : seed.data(), seed.size());
    }

    if (hasRuns && maxRuns == 0) {
        std::printf("ipc-fuzz: replayed %zu seeds, 0 crashes\n", corpus.size());
        return 0;
    }

    if (corpus.empty()) {
        const char *s = "--enable-features=Foo,Bar\nC-g\n<escape>\n";
        corpus.emplace_back(reinterpret_cast<const uint8_t *>(s),
                            reinterpret_cast<const uint8_t *>(s) + std::strlen(s));
    }

    std::vector<uint8_t> buf;
    time_t t0 = std::time(nullptr);
    unsigned long long iters = 0;
    for (;;) {
        if (hasRuns && iters >= maxRuns) break;
        if (!hasRuns && maxRuns && iters >= maxRuns) break;
        if (maxSecs > 0 && (iters & 1023u) == 0 && (std::time(nullptr) - t0) >= maxSecs) break;

        uint64_t r = xorshift64();
        if ((r & 3u) != 0 && !corpus.empty()) {
            const auto &seed = corpus[static_cast<size_t>((r >> 2) % corpus.size())];
            buf = seed;
            if (!buf.empty()) {
                int muts = static_cast<int>((r >> 8) & 7u) + 1;
                for (int m = 0; m < muts; ++m) {
                    uint64_t v = xorshift64();
                    size_t pos = static_cast<size_t>(v % buf.size());
                    if ((v >> 32) & 1u) {
                        buf[pos] ^= static_cast<uint8_t>(1u << ((v >> 40) & 7u));
                    } else {
                        buf[pos] = static_cast<uint8_t>(v >> 48);
                    }
                }
                if ((r >> 16) & 1u) {
                    buf.resize(static_cast<size_t>(xorshift64() % (buf.size() + 1)));
                }
            }
        } else {
            size_t len = static_cast<size_t>(xorshift64() % 384);
            buf.resize(len);
            for (size_t j = 0; j < len; ++j) {
                buf[j] = static_cast<uint8_t>(xorshift64());
            }
        }

        LLVMFuzzerTestOneInput(buf.empty() ? nullptr : buf.data(), buf.size());
        ++iters;
    }

    std::printf("ipc-fuzz: %llu runs (%zu seeds) in %lds, 0 crashes\n",
                iters, corpus.size(), static_cast<long>(std::time(nullptr) - t0));
    return 0;
}

#endif
