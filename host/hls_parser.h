// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace ecef {

static constexpr size_t kMaxHlsPlaylistBytes = 16u * 1024u * 1024u;
static constexpr size_t kMaxHlsSegments = 20000u;
static constexpr size_t kMaxHlsKeys = 256u;
static constexpr size_t kMaxHlsMaps = 256u;
static constexpr size_t kMaxHlsVariants = 128u;
static constexpr size_t kMaxHlsAudioRenditions = 128u;
static constexpr double kMaxHlsSegmentDurationSec = 86400.0;

struct HlsAudioRendition {
    std::string groupId;
    std::string name;
    std::string language;
    std::string uri;
    bool isDefault = false;
    bool autoSelect = false;
};

struct HlsVariant {
    int64_t bandwidth = 0;
    int width = 0;
    int height = 0;
    std::string codecs;
    std::string name;
    std::string audioGroup;
    std::string uri;
    std::string audioUri;
    std::string audioName;
};

struct HlsKey {
    std::string method;  // "AES-128"
    std::string uri;
    std::string iv;      // optional 0x... hex string
};

struct HlsSegment {
    std::string uri;
    double duration = 0.0;
    int keyIndex = -1;
    int mapIndex = -1;
    bool discontinuity = false;
};

enum class HlsParseStatus {
    Ok,              // Valid VOD media playlist (#EXT-X-ENDLIST present)
    Master,          // Master playlist with variants
    DrmUnsupported,  // SAMPLE-AES*, Widevine/FairPlay KEYFORMAT, skd://
    LiveUnsupported, // Media playlist without #EXT-X-ENDLIST
    Invalid,         // Malformed / empty / non-HTTP URI
    LimitExceeded,   // Exceeds size/segment/key caps
};

struct HlsParseResult {
    HlsParseStatus status = HlsParseStatus::Invalid;
    std::string error;
    std::vector<HlsVariant> variants;
    std::vector<HlsAudioRendition> audioRenditions;
    int targetDuration = 0;
    int64_t mediaSequence = 0;
    std::vector<HlsKey> keys;
    std::vector<std::string> maps;
    std::vector<HlsSegment> segments;
};

// Check whether a URL is a valid http:// or https:// URL without control chars.
bool isSafeHttpUrl(const std::string &url);

// Resolve a relative or absolute URI against an HTTP(S) base URL (RFC 3986).
// Preserves skd:// URIs verbatim so DRM detection can identify them; returns
// empty string for invalid or disallowed schemes.
std::string resolveHlsUrl(const std::string &baseUrl, const std::string &ref);

// Parse an HLS master or media playlist.
HlsParseResult parseHlsPlaylist(const std::string &content,
                                const std::string &baseUrl);

// Rewrite a parsed VOD media playlist to reference only flat local filenames
// inside the private temp directory (eliminating any path traversal from URIs).
std::string rewriteLocalMediaPlaylist(const HlsParseResult &parsed,
                                      const std::vector<std::string> &keyLocalNames,
                                      const std::vector<std::string> &mapLocalNames,
                                      const std::vector<std::string> &segLocalNames);

} // namespace ecef
