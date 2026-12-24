// SPDX-License-Identifier: GPL-3.0-or-later
#include "hls_parser.h"
#include "media_sniffer.h"

#include <atomic>
#include <cassert>
#include <cstdio>
#include <string>
#include <thread>
#include <vector>

using namespace ecef;

static void testSnifferClassification()
{
    std::string label;

    // HLS by extension and MIME
    assert(classifyMedia("https://example.com/live/master.m3u8?token=abc", "text/plain", &label) == MediaKind::Hls);
    assert(label == "HLS");
    assert(classifyMedia("https://example.com/stream", "application/vnd.apple.mpegurl; charset=utf-8", &label) == MediaKind::Hls);
    assert(label == "HLS");
    assert(classifyMedia("http://127.0.0.1:8080/play", "application/x-mpegURL", &label) == MediaKind::Hls);
    assert(label == "HLS");

    // Direct video/audio
    assert(classifyMedia("https://cdn.example/clip.mp4", "video/mp4", &label) == MediaKind::Video);
    assert(label == "MP4");
    assert(classifyMedia("https://cdn.example/clip.webm", "video/webm", &label) == MediaKind::Video);
    assert(label == "WebM");
    assert(classifyMedia("https://cdn.example/track.mp3", "audio/mpeg", &label) == MediaKind::Audio);
    assert(label == "MP3");
    assert(classifyMedia("https://cdn.example/raw.mp4", "application/octet-stream", &label) == MediaKind::Video);
    assert(label == "MP4");
    assert(classifyMedia("https://cdn.example/song.m4a", "", &label) == MediaKind::Audio);
    assert(label == "M4A");

    // Excluded segments and non-HTTP schemes
    assert(classifyMedia("https://cdn.example/seg001.ts", "video/mp2t", &label) == MediaKind::Unknown);
    assert(classifyMedia("https://cdn.example/seg001.ts", "application/octet-stream", &label) == MediaKind::Unknown);
    assert(classifyMedia("https://cdn.example/seg001.m4s", "video/iso.segment", &label) == MediaKind::Unknown);
    assert(classifyMedia("https://cdn.example/seg001.m4s", "video/mp4", &label) == MediaKind::Unknown);
    assert(classifyMedia("blob:https://example.com/1234-5678", "video/mp4", &label) == MediaKind::Unknown);
    assert(classifyMedia("data:video/mp4;base64,AAAA", "video/mp4", &label) == MediaKind::Unknown);
    assert(classifyMedia("file:///tmp/test.mp4", "video/mp4", &label) == MediaKind::Unknown);
    assert(classifyMedia("https://example.com/index.html", "text/html", &label) == MediaKind::Unknown);

    // Content-Length / Content-Range parsing
    assert(parseMediaSize("12345", "") == 12345);
    assert(parseMediaSize("1024", "bytes 0-1023/98765") == 98765);
    assert(parseMediaSize("1024", "bytes 0-1023/*") == 1024);
    assert(parseMediaSize("", "") == -1);
    assert(parseMediaSize("-5", "") == -1);

    // Filename sanitization (path traversal prevention)
    assert(sanitizeMediaFilename("../../etc/passwd", ".mp4") == "etc_passwd.mp4");
    {
        std::string s = sanitizeMediaFilename("My Video: 1080p / Test?", ".mp4");
        assert(s.find('/') == std::string::npos);
        assert(s.find(':') == std::string::npos);
        assert(s.find('?') == std::string::npos);
        assert(s.size() > 4 && s.substr(s.size() - 4) == ".mp4");
    }
    assert(sanitizeMediaFilename("...", ".mp4") == "media.mp4");
    assert(sanitizeMediaFilename("already.mp4", ".mp4") == "already.mp4");
}

static void testSnifferListDedupAndCap()
{
    MediaSnifferList list;
    SniffedMedia a;
    a.url = "https://example.com/video.mp4";
    a.kind = MediaKind::Video;
    a.typeLabel = "MP4";
    a.size = -1;
    list.record(a);

    // Recording same URL with known size updates existing entry instead of duplicating
    a.size = 42000;
    list.record(a);
    auto snap = list.snapshot();
    assert(snap.size() == 1);
    assert(snap[0].size == 42000);

    // Cap enforcement
    for (size_t i = 0; i < MediaSnifferList::kMaxEntries + 20; ++i) {
        SniffedMedia e;
        e.url = "https://example.com/v" + std::to_string(i) + ".mp4";
        e.kind = MediaKind::Video;
        e.typeLabel = "MP4";
        list.record(e);
    }
    assert(list.size() == MediaSnifferList::kMaxEntries);
    list.clear();
    assert(list.size() == 0);
}

static void testUrlResolution()
{
    assert(resolveHlsUrl("https://cdn.example.com/a/b/master.m3u8", "720p/index.m3u8") ==
           "https://cdn.example.com/a/b/720p/index.m3u8");
    assert(resolveHlsUrl("https://cdn.example.com/a/b/master.m3u8", "../other/seg.ts") ==
           "https://cdn.example.com/a/other/seg.ts");
    assert(resolveHlsUrl("https://cdn.example.com/a/b/master.m3u8", "/root/seg.ts?k=1") ==
           "https://cdn.example.com/root/seg.ts?k=1");
    assert(resolveHlsUrl("https://cdn.example.com/a/b/master.m3u8", "//other.cdn/x.ts") ==
           "https://other.cdn/x.ts");
    assert(resolveHlsUrl("https://cdn.example.com/a/b/master.m3u8", "skd://key-id") ==
           "skd://key-id");
    // Disallow file:// or javascript:
    assert(resolveHlsUrl("https://cdn.example.com/a/master.m3u8", "file:///etc/passwd").empty());
    assert(resolveHlsUrl("https://cdn.example.com/a/master.m3u8", "javascript:alert(1)").empty());
}

static void testMasterPlaylist()
{
    const std::string master =
        "#EXTM3U\n"
        "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"English\",LANGUAGE=\"en\",DEFAULT=YES,URI=\"audio/en.m3u8\"\n"
        "#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=640x360,CODECS=\"avc1.4d401f\",AUDIO=\"aud\"\n"
        "low/video.m3u8\n"
        "#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1280x720,CODECS=\"avc1.64001f\",AUDIO=\"aud\"\n"
        "high/video.m3u8\n";

    auto res = parseHlsPlaylist(master, "https://example.com/hls/master.m3u8");
    assert(res.status == HlsParseStatus::Master);
    assert(res.variants.size() == 2);
    // Sorted highest resolution first
    assert(res.variants[0].width == 1280 && res.variants[0].height == 720);
    assert(res.variants[0].bandwidth == 4000000);
    assert(res.variants[0].uri == "https://example.com/hls/high/video.m3u8");
    assert(res.variants[0].audioUri == "https://example.com/hls/audio/en.m3u8");
    assert(res.variants[1].height == 360);
    assert(res.variants[1].audioUri == "https://example.com/hls/audio/en.m3u8");
}

static void testAes128AndRewrite()
{
    const std::string media =
        "#EXTM3U\n"
        "#EXT-X-VERSION:3\n"
        "#EXT-X-TARGETDURATION:4\n"
        "#EXT-X-MEDIA-SEQUENCE:10\n"
        "#EXT-X-KEY:METHOD=AES-128,URI=\"keys/k1.key\",IV=0x0000000000000000000000000000000a\n"
        "#EXTINF:3.5,\n"
        "../../weird/seg0.ts\n"
        "#EXTINF:4.0,\n"
        "seg1.ts\n"
        "#EXT-X-ENDLIST\n";

    auto res = parseHlsPlaylist(media, "https://example.com/a/b/stream.m3u8");
    assert(res.status == HlsParseStatus::Ok);
    assert(res.keys.size() == 1);
    assert(res.keys[0].method == "AES-128");
    assert(res.keys[0].uri == "https://example.com/a/b/keys/k1.key");
    assert(res.keys[0].iv == "0x0000000000000000000000000000000a");
    assert(res.segments.size() == 2);
    assert(res.segments[0].uri == "https://example.com/weird/seg0.ts");
    assert(res.segments[0].keyIndex == 0);

    std::string rewritten = rewriteLocalMediaPlaylist(
        res, {"v_key_000.key"}, {}, {"v_seg_000000.ts", "v_seg_000001.ts"});
    // Rewritten playlist must contain only flat local names, no URLs or ".."
    assert(rewritten.find("http://") == std::string::npos);
    assert(rewritten.find("https://") == std::string::npos);
    assert(rewritten.find("..") == std::string::npos);
    assert(rewritten.find("URI=\"v_key_000.key\"") != std::string::npos);
    assert(rewritten.find("v_seg_000000.ts") != std::string::npos);
    assert(rewritten.find("#EXT-X-ENDLIST") != std::string::npos);
}

static void testRefusals()
{
    // Live stream (no #EXT-X-ENDLIST)
    const std::string live =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXTINF:2.0,\n"
        "seg1.ts\n";
    auto rLive = parseHlsPlaylist(live, "https://example.com/live.m3u8");
    assert(rLive.status == HlsParseStatus::LiveUnsupported);
    assert(!rLive.error.empty());

    // DRM: SAMPLE-AES
    const std::string sampleAes =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"https://example.com/k\"\n"
        "#EXTINF:2.0,\n"
        "seg1.ts\n"
        "#EXT-X-ENDLIST\n";
    auto rDrm1 = parseHlsPlaylist(sampleAes, "https://example.com/drm.m3u8");
    assert(rDrm1.status == HlsParseStatus::DrmUnsupported);

    // DRM: Widevine KEYFORMAT (split system ID literal)
    const std::string widevine =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXT-X-KEY:METHOD=AES-128,URI=\"https://example.com/k\",KEYFORMAT=\"urn:uuid:"
        "edef8ba9" "-" "79d6" "-" "4ace" "-" "a3c8" "-" "27dcd51d21ed\"\n"
        "#EXTINF:2.0,\n"
        "seg1.ts\n"
        "#EXT-X-ENDLIST\n";
    auto rDrm2 = parseHlsPlaylist(widevine, "https://example.com/drm.m3u8");
    assert(rDrm2.status == HlsParseStatus::DrmUnsupported);

    // DRM: FairPlay skd://
    const std::string fairplay =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXT-X-KEY:METHOD=AES-128,URI=\"skd://asset-123\"\n"
        "#EXTINF:2.0,\n"
        "seg1.ts\n"
        "#EXT-X-ENDLIST\n";
    auto rDrm3 = parseHlsPlaylist(fairplay, "https://example.com/drm.m3u8");
    assert(rDrm3.status == HlsParseStatus::DrmUnsupported);

    // Reject file:// segment URI
    const std::string fileUri =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXTINF:2.0,\n"
        "file:///etc/passwd\n"
        "#EXT-X-ENDLIST\n";
    auto rFile = parseHlsPlaylist(fileUri, "https://example.com/bad.m3u8");
    assert(rFile.status == HlsParseStatus::Invalid);

    // BLOCKER #1 regression: huge #EXTINF duration must clamp cleanly without UB
    const std::string hugeExtInf =
        "#EXTM3U\n"
        "#EXTINF:488888888888888888888.0,\n"
        "seg0.ts\n"
        "#EXT-X-ENDLIST\n";
    auto rHuge = parseHlsPlaylist(hugeExtInf, "https://example.com/huge.m3u8");
    assert(rHuge.status == HlsParseStatus::Ok);
    assert(rHuge.targetDuration == static_cast<int>(kMaxHlsSegmentDurationSec));
    assert(rHuge.segments[0].duration == kMaxHlsSegmentDurationSec);
    std::string rwHuge = rewriteLocalMediaPlaylist(rHuge, {}, {}, {"v_seg_000000.ts"});
    assert(rwHuge.find("86400.000000") != std::string::npos);

    // BLOCKER #2 regression: IV directive injection (\r, quotes, commas, non-hex) rejected
    const std::string ivCrInject =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXT-X-KEY:METHOD=AES-128,URI=\"k.key\",IV=\"0x01\r#EXTINF:1,\r/etc/passwd\"\n"
        "#EXTINF:2.0,\n"
        "seg0.ts\n"
        "#EXT-X-ENDLIST\n";
    auto rInject1 = parseHlsPlaylist(ivCrInject, "https://example.com/inj.m3u8");
    assert(rInject1.status == HlsParseStatus::Invalid);

    const std::string ivBadHex =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXT-X-KEY:METHOD=AES-128,URI=\"k.key\",IV=0xZZZZ\n"
        "#EXTINF:2.0,\n"
        "seg0.ts\n"
        "#EXT-X-ENDLIST\n";
    assert(parseHlsPlaylist(ivBadHex, "https://example.com/inj.m3u8").status == HlsParseStatus::Invalid);

    std::string nulPlaylist = "#EXTM3U\n#EXTINF:2.0,\nseg0.ts\n#EXT-X-ENDLIST\n";
    nulPlaylist.push_back('\0');
    assert(parseHlsPlaylist(nulPlaylist, "https://example.com/nul.m3u8").status == HlsParseStatus::Invalid);

    // MAJOR #3 regression: master playlist variants & audio renditions caps
    {
        std::string manyVars = "#EXTM3U\n";
        for (size_t i = 0; i <= kMaxHlsVariants; ++i) {
            manyVars += "#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360\n";
            manyVars += "v" + std::to_string(i) + ".m3u8\n";
        }
        assert(parseHlsPlaylist(manyVars, "https://example.com/m.m3u8").status == HlsParseStatus::LimitExceeded);

        std::string manyAud = "#EXTM3U\n";
        for (size_t i = 0; i <= kMaxHlsAudioRenditions; ++i) {
            manyAud += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"n" + std::to_string(i) + "\",URI=\"a.m3u8\"\n";
        }
        assert(parseHlsPlaylist(manyAud, "https://example.com/m.m3u8").status == HlsParseStatus::LimitExceeded);
    }

    // MAJOR #4 regression: #EXT-X-BYTERANGE and EXT-X-MAP BYTERANGE refused clearly
    const std::string byteRange =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXTINF:2.0,\n"
        "#EXT-X-BYTERANGE:1024@0\n"
        "single.mp4\n"
        "#EXT-X-ENDLIST\n";
    auto rBr = parseHlsPlaylist(byteRange, "https://example.com/br.m3u8");
    assert(rBr.status == HlsParseStatus::Invalid);
    assert(rBr.error.find("BYTERANGE") != std::string::npos);

    const std::string mapByteRange =
        "#EXTM3U\n"
        "#EXT-X-TARGETDURATION:2\n"
        "#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"720@0\"\n"
        "#EXTINF:2.0,\n"
        "seg0.m4s\n"
        "#EXT-X-ENDLIST\n";
    auto rMbr = parseHlsPlaylist(mapByteRange, "https://example.com/mbr.m3u8");
    assert(rMbr.status == HlsParseStatus::Invalid);
    assert(rMbr.error.find("BYTERANGE") != std::string::npos);

    // MINOR #9 & #11: EXT-X-SESSION-KEY PlayReady UUID & unknown method in master playlist
    const std::string sessionPlayReady =
        "#EXTM3U\n"
        "#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"https://example.com/k\",KEYFORMAT=\"urn:uuid:"
        "9a04f079" "-" "9840" "-" "4286" "-" "ab92" "-" "e65be0885f95\"\n"
        "#EXT-X-STREAM-INF:BANDWIDTH=1000000\n"
        "v.m3u8\n";
    assert(parseHlsPlaylist(sessionPlayReady, "https://example.com/m.m3u8").status == HlsParseStatus::DrmUnsupported);

    const std::string sessionUnknown =
        "#EXTM3U\n"
        "#EXT-X-SESSION-KEY:METHOD=CUSTOM-DRM,URI=\"https://example.com/k\"\n"
        "#EXT-X-STREAM-INF:BANDWIDTH=1000000\n"
        "v.m3u8\n";
    assert(parseHlsPlaylist(sessionUnknown, "https://example.com/m.m3u8").status == HlsParseStatus::DrmUnsupported);

    // MINOR #8, #11 & NIT #15: EXT-X-MAP (emits VERSION:7), omitted IV + non-zero MEDIA-SEQUENCE, EXT-X-DISCONTINUITY
    const std::string fmp4Disc =
        "#EXTM3U\n"
        "#EXT-X-VERSION:7\n"
        "#EXT-X-TARGETDURATION:4\n"
        "#EXT-X-MEDIA-SEQUENCE:42\n"
        "#EXT-X-KEY:METHOD=AES-128,URI=\"k.key\"\n"
        "#EXT-X-MAP:URI=\"init.mp4\"\n"
        "#EXTINF:4.0,\n"
        "seg0.m4s\n"
        "#EXT-X-DISCONTINUITY\n"
        "#EXTINF:4.0,\n"
        "seg1.m4s\n"
        "#EXT-X-ENDLIST\n";
    auto rFmp4 = parseHlsPlaylist(fmp4Disc, "https://example.com/fmp4/index.m3u8");
    assert(rFmp4.status == HlsParseStatus::Ok);
    assert(rFmp4.mediaSequence == 42);
    assert(rFmp4.keys.size() == 1 && rFmp4.keys[0].iv.empty());
    assert(rFmp4.maps.size() == 1 && rFmp4.maps[0] == "https://example.com/fmp4/init.mp4");
    assert(rFmp4.segments.size() == 2);
    assert(!rFmp4.segments[0].discontinuity && rFmp4.segments[1].discontinuity);
    std::string rwFmp4 = rewriteLocalMediaPlaylist(
        rFmp4, {"v_key_000.key"}, {"v_map_000.bin"}, {"v_seg_000000.ts", "v_seg_000001.ts"});
    assert(rwFmp4.find("#EXT-X-VERSION:7\n") != std::string::npos);
    assert(rwFmp4.find("#EXT-X-MEDIA-SEQUENCE:42\n") != std::string::npos);
    assert(rwFmp4.find("#EXT-X-MAP:URI=\"v_map_000.bin\"\n") != std::string::npos);
    assert(rwFmp4.find("#EXT-X-DISCONTINUITY\n") != std::string::npos);
    assert(rwFmp4.find(",IV=") == std::string::npos);
}

static void testConcurrentSnifferList()
{
    // Exercises cross-thread MediaSnifferList access (simulating TID_IO
    // OnResourceResponse writers racing with TID_UI snapshot/clear readers)
    // under TSan to verify lock discipline and cap invariants.
    MediaSnifferList list;
    std::atomic<bool> stop{false};

    std::vector<std::thread> writers;
    for (int t = 0; t < 4; ++t) {
        writers.emplace_back([&, t]() {
            for (int i = 0; i < 600; ++i) {
                SniffedMedia e;
                e.url = "https://cdn.example/t" + std::to_string(t) + "/v" + std::to_string(i % 180) + ".mp4";
                e.kind = MediaKind::Video;
                e.typeLabel = "MP4";
                e.mimeType = "video/mp4";
                e.size = static_cast<int64_t>(i * 1024);
                e.referrer = "https://example.com/page";
                list.record(e);
            }
        });
    }

    std::thread reader([&]() {
        while (!stop.load(std::memory_order_acquire)) {
            auto snap = list.snapshot();
            assert(snap.size() <= MediaSnifferList::kMaxEntries);
            for (const auto &it : snap) {
                assert(!it.url.empty());
                assert(it.kind != MediaKind::Unknown);
            }
        }
    });

    std::thread clearer([&]() {
        for (int i = 0; i < 40; ++i) {
            list.clear();
            std::this_thread::yield();
        }
    });

    for (auto &w : writers) w.join();
    clearer.join();
    stop.store(true, std::memory_order_release);
    reader.join();

    assert(list.size() <= MediaSnifferList::kMaxEntries);
}

int main()
{
    testSnifferClassification();
    testSnifferListDedupAndCap();
    testUrlResolution();
    testMasterPlaylist();
    testAes128AndRewrite();
    testRefusals();
    testConcurrentSnifferList();
    std::printf("test_media: all assertions passed\n");
    return 0;
}
