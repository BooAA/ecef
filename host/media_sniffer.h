// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

namespace ecef {

enum class MediaKind {
    Unknown,
    Hls,
    Video,
    Audio,
};

struct SniffedMedia {
    std::string url;
    MediaKind kind = MediaKind::Unknown;
    std::string typeLabel;  // "HLS", "MP4", "WebM", "MP3", "audio", etc.
    std::string mimeType;
    int64_t size = -1;      // Total byte size when known, else -1
    std::string referrer;
    std::string title;
};

// Pure classifier (no CEF dependencies) so it can be unit-tested and fuzzed directly.
// Excludes blob:/MSE/non-HTTP URLs and HLS/DASH segments (.ts, .m4s, etc.).
MediaKind classifyMedia(const std::string &url,
                        const std::string &mimeType,
                        std::string *typeLabelOut = nullptr);

// Parse total byte length from Content-Range ("bytes X-Y/TOTAL") or Content-Length.
// Returns -1 when unknown or invalid.
int64_t parseMediaSize(const std::string &contentLength,
                       const std::string &contentRange);

// Sanitize a page title or URL basename into a safe single filename component
// (no path separators, no ".." traversal, no control characters).
std::string sanitizeMediaFilename(const std::string &raw,
                                  const std::string &defaultExt = ".mp4");

// Thread-safe per-view de-duplicated capped list of sniffed media resources.
// Written from TID_IO (View::OnResourceResponse) and read/cleared on TID_UI.
class MediaSnifferList {
public:
    static constexpr size_t kMaxEntries = 128;

    void record(const SniffedMedia &entry);
    void clear();
    std::vector<SniffedMedia> snapshot() const;
    size_t size() const;

private:
    mutable std::mutex mu_;
    std::vector<SniffedMedia> items_;
};

} // namespace ecef
