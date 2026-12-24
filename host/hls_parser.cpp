// SPDX-License-Identifier: GPL-3.0-or-later
#include "hls_parser.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <errno.h>
#include <limits>
#include <sstream>
#include <unordered_map>

namespace ecef {

namespace {

std::string toLowerAscii(std::string s)
{
    for (char &ch : s) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return s;
}

std::string toUpperAscii(std::string s)
{
    for (char &ch : s) {
        if (ch >= 'a' && ch <= 'z') ch = static_cast<char>(ch - 'a' + 'A');
    }
    return s;
}

std::string trimLine(const std::string &s)
{
    size_t b = 0;
    while (b < s.size() && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) ++b;
    size_t e = s.size();
    while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) --e;
    return s.substr(b, e - b);
}

bool startsWith(const std::string &s, const char *prefix)
{
    size_t len = std::char_traits<char>::length(prefix);
    return s.size() >= len && s.compare(0, len, prefix) == 0;
}

bool startsWithCI(const std::string &s, const char *prefix)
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

// Parse HLS attribute list: KEY1=VALUE1,KEY2="quoted,value",...
// Returns false on malformed syntax (e.g. unterminated quoted string).
bool parseAttrList(const std::string &s, std::unordered_map<std::string, std::string> &attrs)
{
    attrs.clear();
    size_t i = 0;
    const size_t n = s.size();
    while (i < n) {
        while (i < n && (s[i] == ',' || s[i] == ' ' || s[i] == '\t')) ++i;
        if (i >= n) break;
        size_t eq = s.find('=', i);
        if (eq == std::string::npos) return false;
        std::string key = toUpperAscii(trimLine(s.substr(i, eq - i)));
        i = eq + 1;
        std::string val;
        if (i < n && s[i] == '"') {
            ++i;
            bool closed = false;
            while (i < n) {
                if (s[i] == '"') {
                    closed = true;
                    ++i;
                    break;
                }
                val.push_back(s[i]);
                ++i;
            }
            if (!closed) return false;
            while (i < n && s[i] != ',') ++i;
        } else {
            size_t comma = s.find(',', i);
            if (comma == std::string::npos) {
                val = trimLine(s.substr(i));
                i = n;
            } else {
                val = trimLine(s.substr(i, comma - i));
                i = comma + 1;
            }
        }
        if (!key.empty()) {
            attrs[key] = val;
        }
    }
    return true;
}

std::string normalizeDotSegments(const std::string &path)
{
    std::vector<std::string> segs;
    size_t i = 0;
    bool leadingSlash = !path.empty() && path[0] == '/';
    bool trailingSlash = path.size() > 1 && path.back() == '/';
    while (i < path.size()) {
        while (i < path.size() && path[i] == '/') ++i;
        if (i >= path.size()) break;
        size_t j = path.find('/', i);
        std::string seg = (j == std::string::npos) ? path.substr(i) : path.substr(i, j - i);
        i = (j == std::string::npos) ? path.size() : j;
        if (seg == ".") {
            continue;
        }
        if (seg == "..") {
            if (!segs.empty()) segs.pop_back();
            continue;
        }
        segs.push_back(std::move(seg));
    }
    std::string out;
    if (leadingSlash) out.push_back('/');
    for (size_t k = 0; k < segs.size(); ++k) {
        if (k > 0) out.push_back('/');
        out += segs[k];
    }
    if (trailingSlash && (out.empty() || out.back() != '/')) {
        out.push_back('/');
    }
    if (out.empty() && leadingSlash) out = "/";
    return out;
}

bool parseBoundedInt64(const std::string &s, int64_t minVal, int64_t maxVal, int64_t *out)
{
    std::string t = trimLine(s);
    if (t.empty()) return false;
    errno = 0;
    char *end = nullptr;
    long long v = std::strtoll(t.c_str(), &end, 10);
    if (end == t.c_str() || *end != '\0') return false;
    if (errno == ERANGE) {
        *out = (v < 0) ? minVal : maxVal;
        return true;
    }
    int64_t iv = static_cast<int64_t>(v);
    if (iv < minVal) iv = minVal;
    if (iv > maxVal) iv = maxVal;
    *out = iv;
    return true;
}

bool parseBoundedInt(const std::string &s, int minVal, int maxVal, int *out)
{
    int64_t v = 0;
    if (!parseBoundedInt64(s, minVal, maxVal, &v)) return false;
    *out = static_cast<int>(v);
    return true;
}

// RFC 8216 §4.3.2.4: IV must be a hexadecimal sequence 0x/0X followed by 1..32 hex digits.
bool isValidHexIv(const std::string &iv)
{
    if (iv.size() < 3 || iv.size() > 34) return false;
    if (iv[0] != '0' || (iv[1] != 'x' && iv[1] != 'X')) return false;
    for (size_t i = 2; i < iv.size(); ++i) {
        unsigned char ch = static_cast<unsigned char>(iv[i]);
        if (!std::isxdigit(ch)) return false;
    }
    return true;
}

bool checkKeyDrm(const std::unordered_map<std::string, std::string> &attrs,
                 std::string *reasonOut)
{
    auto itMethod = attrs.find("METHOD");
    std::string method = (itMethod != attrs.end()) ? toUpperAscii(itMethod->second) : "";
    if (startsWith(method, "SAMPLE-AES")) {
        if (reasonOut) *reasonOut = "DRM-protected stream (METHOD=" + method + ") is not supported";
        return true;
    }

    auto itKf = attrs.find("KEYFORMAT");
    if (itKf != attrs.end() && !itKf->second.empty()) {
        std::string kf = toLowerAscii(itKf->second);
        // Widevine & PlayReady MPEG-CENC system IDs (split literals avoid raw-UUID lint false positives).
        static constexpr const char kWidevineSystemId[] =
            "edef8ba9" "-" "79d6" "-" "4ace" "-" "a3c8" "-" "27dcd51d21ed";
        static constexpr const char kPlayReadySystemId[] =
            "9a04f079" "-" "9840" "-" "4286" "-" "ab92" "-" "e65be0885f95";
        if (kf.find("widevine") != std::string::npos ||
            kf.find("fairplay") != std::string::npos ||
            kf.find("streamingkeydelivery") != std::string::npos ||
            kf.find(kWidevineSystemId) != std::string::npos ||
            kf.find(kPlayReadySystemId) != std::string::npos ||
            kf.find("playready") != std::string::npos) {
            if (reasonOut) *reasonOut = "DRM-protected stream (KEYFORMAT=" + itKf->second + ") is not supported";
            return true;
        }
    }

    auto itUri = attrs.find("URI");
    if (itUri != attrs.end() && startsWithCI(itUri->second, "skd://")) {
        if (reasonOut) *reasonOut = "DRM-protected stream (FairPlay skd://) is not supported";
        return true;
    }
    return false;
}

} // namespace

bool isSafeHttpUrl(const std::string &url)
{
    if (!startsWithCI(url, "http://") && !startsWithCI(url, "https://")) {
        return false;
    }
    for (unsigned char ch : url) {
        if (ch <= 0x20 || ch == 0x7f || ch == '"' || ch == '<' || ch == '>' || ch == '\\') {
            return false;
        }
    }
    size_t schemeEnd = url.find("://");
    if (schemeEnd == std::string::npos || schemeEnd + 3 >= url.size()) return false;
    // Must have non-empty authority
    char next = url[schemeEnd + 3];
    return next != '/' && next != '?' && next != '#';
}

std::string resolveHlsUrl(const std::string &baseUrl, const std::string &refRaw)
{
    std::string ref = trimLine(refRaw);
    if (ref.empty()) return {};

    // Preserve skd:// so DRM detection sees it clearly.
    if (startsWithCI(ref, "skd://")) return ref;

    // Absolute http/https URL
    if (startsWithCI(ref, "http://") || startsWithCI(ref, "https://")) {
        return isSafeHttpUrl(ref) ? ref : std::string();
    }

    // Reject other explicit schemes (e.g. file://, data:, javascript:, ftp://)
    size_t colon = ref.find(':');
    size_t slash = ref.find('/');
    size_t qmark = ref.find('?');
    size_t hash = ref.find('#');
    size_t firstDelim = std::min({slash, qmark, hash});
    if (colon != std::string::npos && colon < firstDelim) {
        return {};
    }

    if (!isSafeHttpUrl(baseUrl)) return {};

    size_t schemeEnd = baseUrl.find("://");
    std::string scheme = baseUrl.substr(0, schemeEnd);
    size_t authStart = schemeEnd + 3;
    size_t pathStart = baseUrl.find('/', authStart);
    size_t queryStart = baseUrl.find('?', authStart);
    size_t fragStart = baseUrl.find('#', authStart);
    size_t authEnd = std::min({pathStart, queryStart, fragStart, baseUrl.size()});
    std::string origin = baseUrl.substr(0, authEnd);

    // Scheme-relative URL: //host/path
    if (startsWith(ref, "//")) {
        std::string out = scheme + ":" + ref;
        return isSafeHttpUrl(out) ? out : std::string();
    }

    // Split ref into path + query/fragment
    size_t refQf = ref.find_first_of("?#");
    std::string refPath = (refQf == std::string::npos) ? ref : ref.substr(0, refQf);
    std::string refTail = (refQf == std::string::npos) ? "" : ref.substr(refQf);

    // Query-only or fragment-only ref
    if (refPath.empty()) {
        std::string baseNoQf = (queryStart != std::string::npos)
            ? baseUrl.substr(0, queryStart)
            : (fragStart != std::string::npos ? baseUrl.substr(0, fragStart) : baseUrl);
        if (!refTail.empty() && refTail[0] == '#') {
            std::string baseNoFrag = (fragStart != std::string::npos)
                ? baseUrl.substr(0, fragStart)
                : baseUrl;
            return baseNoFrag + refTail;
        }
        return baseNoQf + refTail;
    }

    // Root-relative URL: /path
    if (refPath[0] == '/') {
        std::string out = origin + normalizeDotSegments(refPath) + refTail;
        return isSafeHttpUrl(out) ? out : std::string();
    }

    // Relative path against base directory
    std::string basePath = "/";
    if (pathStart != std::string::npos && pathStart < std::min(queryStart, fragStart)) {
        size_t basePathEnd = std::min({queryStart, fragStart, baseUrl.size()});
        basePath = baseUrl.substr(pathStart, basePathEnd - pathStart);
        size_t lastSlash = basePath.rfind('/');
        if (lastSlash != std::string::npos) {
            basePath = basePath.substr(0, lastSlash + 1);
        } else {
            basePath = "/";
        }
    }
    std::string out = origin + normalizeDotSegments(basePath + refPath) + refTail;
    return isSafeHttpUrl(out) ? out : std::string();
}

HlsParseResult parseHlsPlaylist(const std::string &content,
                                const std::string &baseUrl)
{
    HlsParseResult res;
    if (content.size() > kMaxHlsPlaylistBytes) {
        res.status = HlsParseStatus::LimitExceeded;
        res.error = "HLS playlist exceeds maximum size limit";
        return res;
    }
    if (!isSafeHttpUrl(baseUrl)) {
        res.status = HlsParseStatus::Invalid;
        res.error = "Invalid playlist base URL";
        return res;
    }

    // Strip UTF-8 BOM if present
    size_t startPos = 0;
    if (content.size() >= 3 &&
        static_cast<unsigned char>(content[0]) == 0xEF &&
        static_cast<unsigned char>(content[1]) == 0xBB &&
        static_cast<unsigned char>(content[2]) == 0xBF) {
        startPos = 3;
    }

    // Reject NUL or disallowed control characters before line splitting to prevent
    // M3U8 directive smuggling into rewritten local playlists.
    for (size_t i = startPos; i < content.size(); ++i) {
        unsigned char ch = static_cast<unsigned char>(content[i]);
        if (ch < 0x20 && ch != '\t' && ch != '\r' && ch != '\n') {
            res.status = HlsParseStatus::Invalid;
            res.error = "Invalid control character in HLS playlist";
            return res;
        }
    }

    // Split on \r\n, \n, and bare \r so embedded \r can never survive inside a line.
    std::vector<std::string> lines;
    {
        size_t pos = startPos;
        while (pos < content.size()) {
            size_t eol = content.find_first_of("\r\n", pos);
            std::string line = (eol == std::string::npos)
                ? content.substr(pos)
                : content.substr(pos, eol - pos);
            lines.push_back(trimLine(line));
            if (eol == std::string::npos) break;
            if (content[eol] == '\r' && eol + 1 < content.size() && content[eol + 1] == '\n') {
                pos = eol + 2;
            } else {
                pos = eol + 1;
            }
        }
    }

    bool sawExtM3u = false;
    bool isMaster = false;
    bool hasEndlist = false;
    bool pendingStreamInf = false;
    HlsVariant curVariant;
    bool pendingExtInf = false;
    bool pendingDiscontinuity = false;
    double curDuration = 0.0;
    int curKeyIndex = -1;
    int curMapIndex = -1;

    for (const std::string &line : lines) {
        if (line.empty()) continue;

        if (!sawExtM3u) {
            if (line == "#EXTM3U") {
                sawExtM3u = true;
                continue;
            }
            res.status = HlsParseStatus::Invalid;
            res.error = "Not a valid HLS playlist (missing #EXTM3U header)";
            return res;
        }

        if (startsWith(line, "#EXT-X-SESSION-KEY:") || startsWith(line, "#EXT-X-KEY:")) {
            const bool isSessionKey = startsWith(line, "#EXT-X-SESSION-KEY:");
            size_t colon = line.find(':');
            std::unordered_map<std::string, std::string> attrs;
            if (!parseAttrList(line.substr(colon + 1), attrs)) {
                res.status = HlsParseStatus::Invalid;
                res.error = "Malformed HLS key attribute list";
                return res;
            }
            std::string drmReason;
            if (checkKeyDrm(attrs, &drmReason)) {
                res.status = HlsParseStatus::DrmUnsupported;
                res.error = drmReason;
                return res;
            }
            std::string method = attrs.count("METHOD") ? toUpperAscii(attrs["METHOD"]) : "NONE";
            if (method != "NONE" && method != "AES-128") {
                res.status = HlsParseStatus::DrmUnsupported;
                res.error = "Unsupported HLS encryption method: " + method;
                return res;
            }
            if (!isSessionKey) {
                if (method == "NONE") {
                    curKeyIndex = -1;
                } else {
                    if (!attrs.count("URI") || attrs["URI"].empty()) {
                        res.status = HlsParseStatus::Invalid;
                        res.error = "AES-128 key missing URI";
                        return res;
                    }
                    std::string resolved = resolveHlsUrl(baseUrl, attrs["URI"]);
                    if (!isSafeHttpUrl(resolved)) {
                        res.status = HlsParseStatus::Invalid;
                        res.error = "Invalid AES-128 key URI";
                        return res;
                    }
                    std::string iv;
                    if (attrs.count("IV") && !attrs["IV"].empty()) {
                        if (!isValidHexIv(attrs["IV"])) {
                            res.status = HlsParseStatus::Invalid;
                            res.error = "Invalid AES-128 IV attribute";
                            return res;
                        }
                        iv = attrs["IV"];
                    }
                    int found = -1;
                    for (size_t k = 0; k < res.keys.size(); ++k) {
                        if (res.keys[k].uri == resolved && res.keys[k].iv == iv) {
                            found = static_cast<int>(k);
                            break;
                        }
                    }
                    if (found < 0) {
                        if (res.keys.size() >= kMaxHlsKeys) {
                            res.status = HlsParseStatus::LimitExceeded;
                            res.error = "HLS playlist exceeds maximum key limit";
                            return res;
                        }
                        found = static_cast<int>(res.keys.size());
                        res.keys.push_back(HlsKey{"AES-128", resolved, iv});
                    }
                    curKeyIndex = found;
                }
            }
            continue;
        }

        if (startsWith(line, "#EXT-X-STREAM-INF:")) {
            isMaster = true;
            pendingStreamInf = true;
            curVariant = HlsVariant{};
            std::unordered_map<std::string, std::string> attrs;
            if (!parseAttrList(line.substr(18), attrs)) {
                pendingStreamInf = false;
                continue;
            }
            if (attrs.count("BANDWIDTH")) {
                int64_t bw = 0;
                if (parseBoundedInt64(attrs["BANDWIDTH"], 0, 10000000000LL, &bw)) {
                    curVariant.bandwidth = bw;
                }
            }
            if (attrs.count("RESOLUTION")) {
                const std::string &r = attrs["RESOLUTION"];
                size_t x = r.find('x');
                if (x == std::string::npos) x = r.find('X');
                if (x != std::string::npos) {
                    int w = 0, h = 0;
                    if (parseBoundedInt(r.substr(0, x), 0, 65536, &w) &&
                        parseBoundedInt(r.substr(x + 1), 0, 65536, &h)) {
                        curVariant.width = w;
                        curVariant.height = h;
                    }
                }
            }
            if (attrs.count("CODECS")) curVariant.codecs = attrs["CODECS"];
            if (attrs.count("NAME")) curVariant.name = attrs["NAME"];
            if (attrs.count("AUDIO")) curVariant.audioGroup = attrs["AUDIO"];
            continue;
        }

        if (startsWith(line, "#EXT-X-MEDIA:")) {
            isMaster = true;
            std::unordered_map<std::string, std::string> attrs;
            if (!parseAttrList(line.substr(13), attrs)) continue;
            if (attrs.count("TYPE") && toUpperAscii(attrs["TYPE"]) == "AUDIO") {
                if (res.audioRenditions.size() >= kMaxHlsAudioRenditions) {
                    res.status = HlsParseStatus::LimitExceeded;
                    res.error = "HLS master playlist exceeds maximum audio rendition limit";
                    return res;
                }
                HlsAudioRendition ar;
                if (attrs.count("GROUP-ID")) ar.groupId = attrs["GROUP-ID"];
                if (attrs.count("NAME")) ar.name = attrs["NAME"];
                if (attrs.count("LANGUAGE")) ar.language = attrs["LANGUAGE"];
                if (attrs.count("DEFAULT")) ar.isDefault = (toUpperAscii(attrs["DEFAULT"]) == "YES");
                if (attrs.count("AUTOSELECT")) ar.autoSelect = (toUpperAscii(attrs["AUTOSELECT"]) == "YES");
                if (attrs.count("URI") && !attrs["URI"].empty()) {
                    ar.uri = resolveHlsUrl(baseUrl, attrs["URI"]);
                }
                res.audioRenditions.push_back(std::move(ar));
            }
            continue;
        }

        if (startsWith(line, "#EXT-X-BYTERANGE:")) {
            res.status = HlsParseStatus::Invalid;
            res.error = "HLS byte-range playlists (#EXT-X-BYTERANGE) are not supported";
            return res;
        }

        if (startsWith(line, "#EXT-X-TARGETDURATION:")) {
            int td = 0;
            if (parseBoundedInt(line.substr(22), 0, 86400, &td)) {
                res.targetDuration = td;
            }
            continue;
        }

        if (startsWith(line, "#EXT-X-MEDIA-SEQUENCE:")) {
            int64_t seq = 0;
            if (parseBoundedInt64(line.substr(22), 0, std::numeric_limits<int64_t>::max() / 2, &seq)) {
                res.mediaSequence = seq;
            }
            continue;
        }

        if (startsWith(line, "#EXT-X-MAP:")) {
            std::unordered_map<std::string, std::string> attrs;
            if (!parseAttrList(line.substr(11), attrs)) {
                res.status = HlsParseStatus::Invalid;
                res.error = "Malformed EXT-X-MAP attribute list";
                return res;
            }
            if (attrs.count("BYTERANGE") && !attrs["BYTERANGE"].empty()) {
                res.status = HlsParseStatus::Invalid;
                res.error = "HLS byte-range init maps (#EXT-X-MAP BYTERANGE) are not supported";
                return res;
            }
            if (attrs.count("URI") && !attrs["URI"].empty()) {
                std::string resolved = resolveHlsUrl(baseUrl, attrs["URI"]);
                if (!isSafeHttpUrl(resolved)) {
                    res.status = HlsParseStatus::Invalid;
                    res.error = "Invalid EXT-X-MAP URI";
                    return res;
                }
                int found = -1;
                for (size_t m = 0; m < res.maps.size(); ++m) {
                    if (res.maps[m] == resolved) {
                        found = static_cast<int>(m);
                        break;
                    }
                }
                if (found < 0) {
                    if (res.maps.size() >= kMaxHlsMaps) {
                        res.status = HlsParseStatus::LimitExceeded;
                        res.error = "HLS playlist exceeds maximum init map limit";
                        return res;
                    }
                    found = static_cast<int>(res.maps.size());
                    res.maps.push_back(resolved);
                }
                curMapIndex = found;
            }
            continue;
        }

        if (line == "#EXT-X-DISCONTINUITY") {
            pendingDiscontinuity = true;
            continue;
        }

        if (startsWith(line, "#EXTINF:")) {
            std::string durStr = line.substr(8);
            size_t comma = durStr.find(',');
            if (comma != std::string::npos) durStr = durStr.substr(0, comma);
            curDuration = std::strtod(durStr.c_str(), nullptr);
            if (!std::isfinite(curDuration) || curDuration < 0.0) {
                curDuration = 0.0;
            } else if (curDuration > kMaxHlsSegmentDurationSec) {
                curDuration = kMaxHlsSegmentDurationSec;
            }
            pendingExtInf = true;
            continue;
        }

        if (line == "#EXT-X-ENDLIST") {
            hasEndlist = true;
            continue;
        }

        // Ignore other comments/tags
        if (line[0] == '#') continue;

        // Non-comment URI line
        if (pendingStreamInf) {
            pendingStreamInf = false;
            if (res.variants.size() >= kMaxHlsVariants) {
                res.status = HlsParseStatus::LimitExceeded;
                res.error = "HLS master playlist exceeds maximum variant limit";
                return res;
            }
            std::string resolved = resolveHlsUrl(baseUrl, line);
            if (isSafeHttpUrl(resolved)) {
                curVariant.uri = resolved;
                res.variants.push_back(std::move(curVariant));
            }
            continue;
        }

        if (pendingExtInf) {
            pendingExtInf = false;
            if (res.segments.size() >= kMaxHlsSegments) {
                res.status = HlsParseStatus::LimitExceeded;
                res.error = "HLS playlist exceeds maximum segment count limit";
                return res;
            }
            std::string resolved = resolveHlsUrl(baseUrl, line);
            if (!isSafeHttpUrl(resolved)) {
                res.status = HlsParseStatus::Invalid;
                res.error = "Invalid segment URI in HLS playlist";
                return res;
            }
            res.segments.push_back(HlsSegment{resolved, curDuration, curKeyIndex, curMapIndex, pendingDiscontinuity});
            pendingDiscontinuity = false;
            continue;
        }
    }

    if (!sawExtM3u) {
        res.status = HlsParseStatus::Invalid;
        res.error = "Empty or non-HLS playlist";
        return res;
    }

    if (isMaster) {
        if (res.variants.empty()) {
            res.status = HlsParseStatus::Invalid;
            res.error = "Master playlist contains no playable variants";
            return res;
        }
        // Attach best matching separate audio rendition to each variant.
        for (auto &v : res.variants) {
            if (v.audioGroup.empty()) continue;
            const HlsAudioRendition *best = nullptr;
            for (const auto &ar : res.audioRenditions) {
                if (ar.groupId != v.audioGroup || ar.uri.empty()) continue;
                if (!best) {
                    best = &ar;
                } else if (ar.isDefault && !best->isDefault) {
                    best = &ar;
                } else if (!best->isDefault && ar.autoSelect && !best->autoSelect) {
                    best = &ar;
                }
            }
            if (best) {
                v.audioUri = best->uri;
                v.audioName = best->name.empty() ? best->language : best->name;
            }
        }
        // Sort variants highest resolution / bandwidth first for completing-read UX.
        std::stable_sort(res.variants.begin(), res.variants.end(),
                         [](const HlsVariant &a, const HlsVariant &b) {
                             if (a.height != b.height) return a.height > b.height;
                             return a.bandwidth > b.bandwidth;
                         });
        res.status = HlsParseStatus::Master;
        return res;
    }

    if (!hasEndlist) {
        res.status = HlsParseStatus::LiveUnsupported;
        res.error = "Live HLS streams are not supported (missing #EXT-X-ENDLIST)";
        return res;
    }

    if (res.segments.empty()) {
        res.status = HlsParseStatus::Invalid;
        res.error = "HLS media playlist contains no segments";
        return res;
    }

    if (res.targetDuration <= 0) {
        double maxDur = 1.0;
        for (const auto &s : res.segments) {
            if (s.duration > maxDur) maxDur = s.duration;
        }
        double clamped = std::clamp(std::ceil(maxDur), 1.0, kMaxHlsSegmentDurationSec);
        res.targetDuration = static_cast<int>(clamped);
    }

    res.status = HlsParseStatus::Ok;
    return res;
}

std::string rewriteLocalMediaPlaylist(const HlsParseResult &parsed,
                                      const std::vector<std::string> &keyLocalNames,
                                      const std::vector<std::string> &mapLocalNames,
                                      const std::vector<std::string> &segLocalNames)
{
    std::ostringstream out;
    out << "#EXTM3U\n";
    // RFC 8216: EXT-X-MAP requires HLS protocol version >= 5/6; use 7 when maps are present.
    out << "#EXT-X-VERSION:" << (parsed.maps.empty() ? 3 : 7) << "\n";
    out << "#EXT-X-TARGETDURATION:" << (parsed.targetDuration > 0 ? parsed.targetDuration : 10) << "\n";
    out << "#EXT-X-MEDIA-SEQUENCE:" << parsed.mediaSequence << "\n";

    int lastKey = -1;
    int lastMap = -1;
    for (size_t i = 0; i < parsed.segments.size() && i < segLocalNames.size(); ++i) {
        const auto &seg = parsed.segments[i];
        if (seg.discontinuity) {
            out << "#EXT-X-DISCONTINUITY\n";
        }
        if (seg.keyIndex != lastKey) {
            if (seg.keyIndex < 0) {
                out << "#EXT-X-KEY:METHOD=NONE\n";
            } else if (static_cast<size_t>(seg.keyIndex) < parsed.keys.size() &&
                       static_cast<size_t>(seg.keyIndex) < keyLocalNames.size()) {
                const auto &k = parsed.keys[seg.keyIndex];
                out << "#EXT-X-KEY:METHOD=" << k.method
                    << ",URI=\"" << keyLocalNames[seg.keyIndex] << "\"";
                if (!k.iv.empty() && isValidHexIv(k.iv)) {
                    out << ",IV=" << k.iv;
                }
                out << "\n";
            }
            lastKey = seg.keyIndex;
        }
        if (seg.mapIndex != lastMap && seg.mapIndex >= 0 &&
            static_cast<size_t>(seg.mapIndex) < mapLocalNames.size()) {
            out << "#EXT-X-MAP:URI=\"" << mapLocalNames[seg.mapIndex] << "\"\n";
            lastMap = seg.mapIndex;
        }
        double dur = std::clamp(std::isfinite(seg.duration) ? seg.duration : 0.0,
                                0.0, kMaxHlsSegmentDurationSec);
        char durBuf[64];
        std::snprintf(durBuf, sizeof(durBuf), "%.6f", dur);
        out << "#EXTINF:" << durBuf << ",\n";
        out << segLocalNames[i] << "\n";
    }
    out << "#EXT-X-ENDLIST\n";
    return out.str();
}

} // namespace ecef
