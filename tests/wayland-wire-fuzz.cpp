// SPDX-License-Identifier: GPL-3.0-or-later
// wayland-wire-fuzz.cpp --- fuzzer for ecef::parseWaylandWireString
//
// Built with clang++ -fsanitize=fuzzer,address,undefined -DECEF_LIBFUZZER
// when clang++ is available, or as a standalone ASan+UBSan corpus replay
// and mutation fuzzer otherwise (accepting -max_total_time=N, -runs=N, and
// corpus file/directory arguments).

#include "wayland_clipboard.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <string>
#include <sys/stat.h>
#include <vector>

static volatile size_t g_sink = 0;

static void checkInvariantsOnce()
{
    static bool done = false;
    if (done) return;
    done = true;

    // Overflow regression: 0xFFFFFFFD..0xFFFFFFFF must not wrap padded length to 0.
    for (uint32_t badLen : {0xFFFFFFFDu, 0xFFFFFFFEu, 0xFFFFFFFFu}) {
        uint8_t buf[16]{};
        std::memcpy(buf, &badLen, 4);
        size_t consumed = 0;
        std::string s = ecef::parseWaylandWireString(buf, sizeof(buf), &consumed);
        assert(s.empty());
        assert(consumed == sizeof(buf));
    }

    // Valid wire string: "wl_seat\0"
    {
        uint8_t buf[12]{};
        uint32_t len = 8;
        std::memcpy(buf, &len, 4);
        std::memcpy(buf + 4, "wl_seat\0", 8);
        size_t consumed = 0;
        std::string s = ecef::parseWaylandWireString(buf, sizeof(buf), &consumed);
        assert(s == "wl_seat");
        assert(consumed == 12);
    }

    // Null / empty / truncated inputs
    {
        size_t consumed = 123;
        assert(ecef::parseWaylandWireString(nullptr, 0, &consumed).empty());
        assert(consumed == 0);
        assert(ecef::parseWaylandWireString(nullptr, 8, &consumed).empty());
        assert(consumed == 8);
        uint8_t z[4]{};
        assert(ecef::parseWaylandWireString(z, 0, &consumed).empty());
        assert(consumed == 0);
        assert(ecef::parseWaylandWireString(z, 3, &consumed).empty());
        assert(consumed == 3);
        assert(ecef::parseWaylandWireString(z, 4, &consumed).empty());
        assert(consumed == 4);
    }
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    checkInvariantsOnce();

    // 1. Direct parse on full buffer (with and without consumed out-param).
    size_t consumed = 0;
    std::string s = ecef::parseWaylandWireString(data, size, &consumed);
    assert(consumed <= size);
    assert(s.size() <= size);
    g_sink += s.size() + consumed;
    if (!s.empty()) {
        g_sink += static_cast<unsigned char>(s.front()) + static_cast<unsigned char>(s.back());
    }

    std::string s2 = ecef::parseWaylandWireString(data, size, nullptr);
    assert(s2 == s);

    // 2. Chained Wayland wire strings: must always make forward progress.
    size_t off = 0;
    while (off < size) {
        size_t step = 0;
        std::string part = ecef::parseWaylandWireString(data + off, size - off, &step);
        assert(step > 0);
        assert(step <= size - off);
        assert(part.size() <= size - off);
        g_sink += part.size() + step;
        off += step;
    }

    // 3. Unaligned / sub-slice offsets and lengths.
    if (size >= 2) {
        size_t subOff = static_cast<size_t>(data[0]) % size;
        size_t maxRem = size - subOff;
        size_t subLen = static_cast<size_t>(data[1]) % (maxRem + 1);
        size_t subConsumed = 0;
        std::string sub = ecef::parseWaylandWireString(data + subOff, subLen, &subConsumed);
        assert(subConsumed <= subLen);
        assert(sub.size() <= subLen);
        g_sink += sub.size() + subConsumed;
    }

    return 0;
}

#ifndef ECEF_LIBFUZZER

static uint64_t g_rng = 0x9e3779b97f4a7c15ULL;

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

    // Replay all corpus seeds first.
    for (const auto &seed : corpus) {
        LLVMFuzzerTestOneInput(seed.empty() ? nullptr : seed.data(), seed.size());
    }

    if (hasRuns && maxRuns == 0) {
        std::printf("wayland-wire-fuzz: replayed %zu seeds, 0 crashes\n", corpus.size());
        return 0;
    }

    if (corpus.empty()) {
        std::vector<uint8_t> s1(12, 0);
        uint32_t len = 8;
        std::memcpy(s1.data(), &len, 4);
        std::memcpy(s1.data() + 4, "wl_seat\0", 8);
        corpus.push_back(std::move(s1));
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
            size_t len = static_cast<size_t>(xorshift64() % 256);
            buf.resize(len);
            for (size_t j = 0; j < len; ++j) {
                buf[j] = static_cast<uint8_t>(xorshift64());
            }
        }

        LLVMFuzzerTestOneInput(buf.empty() ? nullptr : buf.data(), buf.size());
        ++iters;
    }

    std::printf("wayland-wire-fuzz: %llu runs (%zu seeds) in %lds, 0 crashes\n",
                iters, corpus.size(), static_cast<long>(std::time(nullptr) - t0));
    return 0;
}

#endif
