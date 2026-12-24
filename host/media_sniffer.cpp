// SPDX-License-Identifier: GPL-3.0-or-later
#include "media_sniffer.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>

namespace ecef {

namespace {

std::string toLowerAscii(std::string s)
{
    for (char &ch : s) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return s;
}

std::string trimAscii(const std::string &s)
{
    size_t b = 0;
    while (b < s.size() && std::isspace(static_cast<unsigned char>(s[b]))) ++b;
    size_t e = s.size();
    while (e > b && std::isspace(static_cast<unsigned char>(s[e - 1]))) --e;
    return s.substr(b, e - b);
}

bool startsWithCaseInsensitive(const std::string &s, const char *prefix)
{
    size_t i = 0;
    while (prefix[i] != '\0') {
        if (i >= s.size()) return false;
        char a = s[i];
        char b = prefix[i];
        if (a >= 'A' && a <= 'Z') a = static_cast<char>(a - 'A' + 'a');
        if (b >= 'A' && b <= 'Z') b = static_cast<char>(b - 'A' + 'a');
        if (a != b) return false;
        ++i;
    }
    return true;
}

std::string normalizeMime(const std::string &mime)
{
    size_t semi = mime.find(';');
    std::string base = (semi == std::string::npos) ? mime : mime.substr(0, semi);
    return toLowerAscii(trimAscii(base));
}

std::string extractPathExtension(const std::string &url)
{
    // Strip scheme://authority to avoid matching TLD dots when there is no path.
    size_t schemeEnd = url.find("://");
    if (schemeEnd == std::string::npos) return {};
    size_t pathStart = url.find('/', schemeEnd + 3);
    if (pathStart == std::string::npos) return {};
    size_t pathEnd = url.find_first_of("?#", pathStart);
    std::string path = (pathEnd == std::string::npos)
        ? url.substr(pathStart)
        : url.substr(pathStart, pathEnd - pathStart);
    size_t slash = path.rfind('/');
    std::string base = (slash == std::string::npos) ? path : path.substr(slash + 1);
    size_t dot = base.rfind('.');
    if (dot == std::string::npos || dot + 1 >= base.size()) return {};
    return toLowerAscii(base.substr(dot));
}

bool isExcludedSegmentExt(const std::string &ext)
{
    return ext == ".ts" || ext == ".m2ts" || ext == ".m4s" ||
           ext == ".cmfv" || ext == ".cmfa" || ext == ".cmf" ||
           ext == ".vtt" || ext == ".webvtt" || ext == ".srt" ||
           ext == ".key";
}

bool isHlsMime(const std::string &mime)
{
    return mime == "application/vnd.apple.mpegurl" ||
           mime == "application/x-mpegurl" ||
           mime == "audio/mpegurl" ||
           mime == "audio/x-mpegurl";
}

bool parseNonNegativeInt64(const std::string &s, int64_t *out)
{
    std::string t = trimAscii(s);
    if (t.empty()) return false;
    int64_t val = 0;
    for (char ch : t) {
        if (ch < '0' || ch > '9') return false;
        int d = ch - '0';
        if (val > (INT64_MAX - d) / 10) return false;
        val = val * 10 + d;
    }
    *out = val;
    return true;
}

} // namespace

MediaKind classifyMedia(const std::string &url,
                        const std::string &mimeType,
                        std::string *typeLabelOut)
{
    if (typeLabelOut) typeLabelOut->clear();

    // Only sniff http/https resources; exclude blob:, data:, file:, chrome:, etc.
    if (!startsWithCaseInsensitive(url, "http://") &&
        !startsWithCaseInsensitive(url, "https://")) {
        return MediaKind::Unknown;
    }

    const std::string ext = extractPathExtension(url);
    const std::string mime = normalizeMime(mimeType);

    // Exclude HLS/DASH segments and MPEG-TS chunks so the user list stays clean.
    if (isExcludedSegmentExt(ext) || mime == "video/mp2t") {
        return MediaKind::Unknown;
    }

    // HLS playlists
    if (ext == ".m3u8" || isHlsMime(mime)) {
        if (typeLabelOut) *typeLabelOut = "HLS";
        return MediaKind::Hls;
    }

    // Direct video by MIME
    if (mime.rfind("video/", 0) == 0) {
        if (typeLabelOut) {
            if (mime == "video/mp4" || ext == ".mp4" || ext == ".m4v") *typeLabelOut = "MP4";
            else if (mime == "video/webm" || ext == ".webm") *typeLabelOut = "WebM";
            else if (mime == "video/x-matroska" || ext == ".mkv") *typeLabelOut = "MKV";
            else if (mime == "video/quicktime" || ext == ".mov") *typeLabelOut = "MOV";
            else if (mime == "video/ogg" || ext == ".ogv") *typeLabelOut = "OGG";
            else *typeLabelOut = "video";
        }
        return MediaKind::Video;
    }

    // Direct audio by MIME
    if (mime.rfind("audio/", 0) == 0) {
        if (typeLabelOut) {
            if (mime == "audio/mpeg" || ext == ".mp3") *typeLabelOut = "MP3";
            else if (mime == "audio/mp4" || ext == ".m4a") *typeLabelOut = "M4A";
            else if (mime == "audio/webm" || ext == ".webm") *typeLabelOut = "WebM";
            else if (mime == "audio/ogg" || ext == ".ogg" || ext == ".oga") *typeLabelOut = "OGG";
            else if (mime == "audio/opus" || ext == ".opus") *typeLabelOut = "OPUS";
            else if (mime == "audio/flac" || ext == ".flac") *typeLabelOut = "FLAC";
            else if (mime == "audio/wav" || mime == "audio/x-wav" || ext == ".wav") *typeLabelOut = "WAV";
            else if (mime == "audio/aac" || ext == ".aac") *typeLabelOut = "AAC";
            else *typeLabelOut = "audio";
        }
        return MediaKind::Audio;
    }

    // Fallback: known media extension when server sends octet-stream or empty MIME
    if (mime.empty() || mime == "application/octet-stream" || mime == "binary/octet-stream") {
        if (ext == ".mp4" || ext == ".m4v") {
            if (typeLabelOut) *typeLabelOut = "MP4";
            return MediaKind::Video;
        }
        if (ext == ".webm") {
            if (typeLabelOut) *typeLabelOut = "WebM";
            return MediaKind::Video;
        }
        if (ext == ".mkv") {
            if (typeLabelOut) *typeLabelOut = "MKV";
            return MediaKind::Video;
        }
        if (ext == ".mov") {
            if (typeLabelOut) *typeLabelOut = "MOV";
            return MediaKind::Video;
        }
        if (ext == ".mp3") {
            if (typeLabelOut) *typeLabelOut = "MP3";
            return MediaKind::Audio;
        }
        if (ext == ".m4a") {
            if (typeLabelOut) *typeLabelOut = "M4A";
            return MediaKind::Audio;
        }
        if (ext == ".ogg" || ext == ".oga") {
            if (typeLabelOut) *typeLabelOut = "OGG";
            return MediaKind::Audio;
        }
        if (ext == ".opus") {
            if (typeLabelOut) *typeLabelOut = "OPUS";
            return MediaKind::Audio;
        }
        if (ext == ".flac") {
            if (typeLabelOut) *typeLabelOut = "FLAC";
            return MediaKind::Audio;
        }
        if (ext == ".wav") {
            if (typeLabelOut) *typeLabelOut = "WAV";
            return MediaKind::Audio;
        }
        if (ext == ".aac") {
            if (typeLabelOut) *typeLabelOut = "AAC";
            return MediaKind::Audio;
        }
    }

    return MediaKind::Unknown;
}

int64_t parseMediaSize(const std::string &contentLength,
                       const std::string &contentRange)
{
    // Prefer Content-Range total ("bytes 0-1023/50000") since range requests
    // set Content-Length to only the chunk size.
    size_t slash = contentRange.rfind('/');
    if (slash != std::string::npos && slash + 1 < contentRange.size()) {
        int64_t total = -1;
        if (parseNonNegativeInt64(contentRange.substr(slash + 1), &total)) {
            return total;
        }
    }
    int64_t len = -1;
    if (parseNonNegativeInt64(contentLength, &len)) {
        return len;
    }
    return -1;
}

std::string sanitizeMediaFilename(const std::string &raw,
                                  const std::string &defaultExt)
{
    std::string out;
    out.reserve(std::min<size_t>(raw.size(), 120) + defaultExt.size());
    bool prevSpace = false;
    for (unsigned char ch : raw) {
        if (ch < 0x20 || ch == 0x7f) continue;
        if (ch == '/' || ch == '\\' || ch == ':' || ch == '*' ||
            ch == '?' || ch == '"' || ch == '<' || ch == '>' || ch == '|') {
            if (!out.empty() && !prevSpace) {
                out.push_back('_');
                prevSpace = true;
            }
            continue;
        }
        if (std::isspace(ch)) {
            if (!out.empty() && !prevSpace) {
                out.push_back(' ');
                prevSpace = true;
            }
            continue;
        }
        out.push_back(static_cast<char>(ch));
        prevSpace = false;
        if (out.size() >= 120) break;
    }
    // Trim leading/trailing spaces and dots (prevents hidden files or ".." traversal).
    while (!out.empty() && (out.front() == ' ' || out.front() == '.' || out.front() == '_')) {
        out.erase(out.begin());
    }
    while (!out.empty() && (out.back() == ' ' || out.back() == '.' || out.back() == '_')) {
        out.pop_back();
    }
    if (out.empty()) {
        out = "media";
    }
    if (!defaultExt.empty()) {
        std::string lowerOut = toLowerAscii(out);
        std::string lowerExt = toLowerAscii(defaultExt);
        if (lowerOut.size() < lowerExt.size() ||
            lowerOut.compare(lowerOut.size() - lowerExt.size(), lowerExt.size(), lowerExt) != 0) {
            out += defaultExt;
        }
    }
    return out;
}

void MediaSnifferList::record(const SniffedMedia &entry)
{
    if (entry.url.empty() || entry.kind == MediaKind::Unknown) return;
    std::lock_guard<std::mutex> lk(mu_);
    for (auto &existing : items_) {
        if (existing.url == entry.url) {
            if (entry.size > existing.size) existing.size = entry.size;
            if (existing.mimeType.empty() && !entry.mimeType.empty()) existing.mimeType = entry.mimeType;
            if (existing.referrer.empty() && !entry.referrer.empty()) existing.referrer = entry.referrer;
            if (existing.title.empty() && !entry.title.empty()) existing.title = entry.title;
            return;
        }
    }
    if (items_.size() >= kMaxEntries) {
        // Evict oldest entry to keep the list bounded while retaining recent media.
        items_.erase(items_.begin());
    }
    items_.push_back(entry);
}

void MediaSnifferList::clear()
{
    std::lock_guard<std::mutex> lk(mu_);
    items_.clear();
}

std::vector<SniffedMedia> MediaSnifferList::snapshot() const
{
    std::lock_guard<std::mutex> lk(mu_);
    return items_;
}

size_t MediaSnifferList::size() const
{
    std::lock_guard<std::mutex> lk(mu_);
    return items_.size();
}

} // namespace ecef
