// SPDX-License-Identifier: GPL-3.0-or-later
// Include cef_urlrequest.h before X11 headers (via host.h) because Xlib.h defines
// `#define Status int`, which collides with CefURLRequest::Status.
#include "include/cef_urlrequest.h"

#include "media_downloader.h"
#include "cef_task_util.h"
#include "host.h"
#include "ecef_proto.h"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <deque>
#include <dirent.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

namespace ecef {

namespace {

int64_t nowMs()
{
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string tempDirBase()
{
    const char *t = std::getenv("TMPDIR");
    if (t && t[0] == '/' && t[1] != '\0') {
        std::string s(t);
        while (s.size() > 1 && s.back() == '/') s.pop_back();
        return s;
    }
    return "/tmp";
}

std::string createPrivateTempDir()
{
    std::string tmpl = tempDirBase() + "/ecef-media-XXXXXX";
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    char *dir = mkdtemp(buf.data());
    if (!dir) return {};
    // Enforce 0700 explicitly (mkdtemp already uses 0700, belt-and-suspenders).
    chmod(dir, 0700);
    return std::string(dir);
}

bool writeTextFile(const std::string &path, const std::string &content)
{
    FILE *f = std::fopen(path.c_str(), "wb");
    if (!f) return false;
    size_t written = content.empty() ? 0 : std::fwrite(content.data(), 1, content.size(), f);
    bool ok = (written == content.size()) && (std::fflush(f) == 0);
    std::fclose(f);
    return ok;
}

bool isTransientHttpStatus(int status)
{
    return status == 0 || status == 408 || status == 429 ||
           (status >= 500 && status <= 599);
}

} // namespace

// CefURLRequestClient that either buffers small responses (playlists) in memory
// or streams segment payloads directly to a file in the private temp dir.
class MediaDownloader::FetchClient : public CefURLRequestClient {
public:
    using DoneCallback = std::function<void(bool ok, int httpStatus, bool transientErr,
                                            int64_t bytesWritten, std::string body,
                                            std::string errMsg)>;

    FetchClient(std::string destPath, size_t maxBytes,
                std::function<bool(int64_t)> checkGlobalBytes,
                DoneCallback done)
        : destPath_(std::move(destPath)),
          maxBytes_(maxBytes),
          checkGlobalBytes_(std::move(checkGlobalBytes)),
          done_(std::move(done))
    {
    }

    ~FetchClient() override
    {
        closeFile();
    }

    void cancel()
    {
        cancelled_ = true;
        closeFile();
    }

    void OnRequestComplete(CefRefPtr<CefURLRequest> request) override
    {
        closeFile();
        if (cancelled_ || !done_) return;

        auto cb = std::move(done_);
        if (sizeExceeded_) {
            if (!destPath_.empty()) unlink(destPath_.c_str());
            cb(false, httpStatus_, false, bytesReceived_, {},
               "Download exceeded maximum size limit");
            return;
        }
        if (ioError_) {
            if (!destPath_.empty()) unlink(destPath_.c_str());
            cb(false, httpStatus_, false, bytesReceived_, {},
               "Failed writing to temporary download file");
            return;
        }

        auto status = request ? request->GetRequestStatus() : UR_FAILED;
        auto resp = request ? request->GetResponse() : nullptr;
        httpStatus_ = resp ? resp->GetStatus() : 0;

        if (status == UR_SUCCESS && httpStatus_ >= 200 && httpStatus_ < 300) {
            cb(true, httpStatus_, false, bytesReceived_, std::move(body_), {});
            return;
        }

        if (!destPath_.empty()) unlink(destPath_.c_str());
        if (status == UR_CANCELED) {
            cb(false, httpStatus_, false, bytesReceived_, {}, "Cancelled");
            return;
        }

        bool transient = (status == UR_FAILED) || isTransientHttpStatus(httpStatus_);
        std::string msg;
        if (httpStatus_ > 0) {
            msg = "HTTP " + std::to_string(httpStatus_);
        } else if (request) {
            msg = "Network error (" + std::to_string(static_cast<int>(request->GetRequestError())) + ")";
        } else {
            msg = "Network request failed";
        }
        cb(false, httpStatus_, transient, bytesReceived_, {}, msg);
    }

    void OnUploadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}
    void OnDownloadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}

    void OnDownloadData(CefRefPtr<CefURLRequest> request,
                        const void *data,
                        size_t dataLength) override
    {
        if (cancelled_ || sizeExceeded_ || ioError_ || !data || dataLength == 0) return;

        if (bytesReceived_ + static_cast<int64_t>(dataLength) > static_cast<int64_t>(maxBytes_)) {
            sizeExceeded_ = true;
            if (request) request->Cancel();
            return;
        }
        if (checkGlobalBytes_ && !checkGlobalBytes_(static_cast<int64_t>(dataLength))) {
            sizeExceeded_ = true;
            if (request) request->Cancel();
            return;
        }

        if (destPath_.empty()) {
            body_.append(static_cast<const char *>(data), dataLength);
            bytesReceived_ += static_cast<int64_t>(dataLength);
            return;
        }

        if (!file_) {
            file_ = std::fopen(destPath_.c_str(), "wb");
            if (!file_) {
                ioError_ = true;
                if (request) request->Cancel();
                return;
            }
        }
        if (std::fwrite(data, 1, dataLength, file_) != dataLength) {
            ioError_ = true;
            if (request) request->Cancel();
            return;
        }
        bytesReceived_ += static_cast<int64_t>(dataLength);
    }

    bool GetAuthCredentials(bool, const CefString &, int, const CefString &,
                            const CefString &, CefRefPtr<CefAuthCallback>) override
    {
        return false;
    }

private:
    void closeFile()
    {
        if (file_) {
            std::fclose(file_);
            file_ = nullptr;
        }
    }

    std::string destPath_;
    size_t maxBytes_ = 0;
    std::function<bool(int64_t)> checkGlobalBytes_;
    DoneCallback done_;
    FILE *file_ = nullptr;
    std::string body_;
    int64_t bytesReceived_ = 0;
    int httpStatus_ = 0;
    bool cancelled_ = false;
    bool sizeExceeded_ = false;
    bool ioError_ = false;

    IMPLEMENT_REFCOUNTING(FetchClient);
};

struct MediaDownloader::ProbeBatch {
    uint64_t batchId = 0;
    uint32_t viewId = 0;
    uint32_t serial = 0;
    std::string pageTitle;
    std::vector<SniffedMedia> items;
    std::unordered_map<size_t, HlsParseResult> hlsResults;
    std::vector<CefRefPtr<CefURLRequest>> activeReqs;
    std::vector<CefRefPtr<FetchClient>> activeClients;
    size_t pending = 0;
    bool finished = false;
};

struct MediaDownloader::DownloadJob {
    struct Task {
        std::string url;
        std::string localName;
        bool isSegment = false;
        int retries = 0;
        bool done = false;
        bool inFlight = false;
        CefRefPtr<CefURLRequest> req = nullptr;
        CefRefPtr<FetchClient> client = nullptr;
    };

    uint32_t dlId = 0;
    uint32_t viewId = 0;
    std::string videoUrl;
    std::string audioUrl;
    std::string referrer;
    std::string userAgent;
    std::string outputPath;
    std::string filename;
    std::string tempDir;
    int concurrency = kDefaultConcurrency;
    CefRefPtr<CefRequestContext> requestContext;

    bool cancelled = false;
    bool failed = false;
    int masterRedirects = 0;

    bool videoPlaylistDone = false;
    bool audioPlaylistDone = true;
    HlsParseResult videoParsed;
    HlsParseResult audioParsed;
    CefRefPtr<CefURLRequest> videoPlReq;
    CefRefPtr<FetchClient> videoPlClient;
    CefRefPtr<CefURLRequest> audioPlReq;
    CefRefPtr<FetchClient> audioPlClient;

    std::vector<std::string> vKeyNames;
    std::vector<std::string> vMapNames;
    std::vector<std::string> vSegNames;
    std::vector<std::string> aKeyNames;
    std::vector<std::string> aMapNames;
    std::vector<std::string> aSegNames;

    std::vector<Task> tasks;
    std::deque<size_t> retryQueue;
    size_t nextTaskIdx = 0;
    int inFlightCount = 0;
    size_t tasksDone = 0;
    size_t segmentsDone = 0;
    size_t segmentsTotal = 0;
    int64_t totalBytes = 0;
    int64_t startMs = 0;
    int64_t lastProgressMs = 0;
};

MediaDownloader::MediaDownloader(Host *host) : host_(host) {}

MediaDownloader::~MediaDownloader()
{
    shutdown();
}

void MediaDownloader::removeDirectoryRecursive(const std::string &dir)
{
    if (dir.empty()) return;
    // Safety guard: only ever recursively delete our own <TMPDIR>/ecef-media-* dirs.
    const std::string prefix = tempDirBase() + "/ecef-media-";
    if (dir.rfind(prefix, 0) != 0) return;

    DIR *d = opendir(dir.c_str());
    if (!d) {
        rmdir(dir.c_str());
        return;
    }
    while (dirent *ent = readdir(d)) {
        if (std::strcmp(ent->d_name, ".") == 0 || std::strcmp(ent->d_name, "..") == 0) {
            continue;
        }
        std::string child = dir + "/" + ent->d_name;
        struct stat st{};
        if (lstat(child.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
            removeDirectoryRecursive(child);
        } else {
            unlink(child.c_str());
        }
    }
    closedir(d);
    rmdir(dir.c_str());
}

CefRefPtr<CefURLRequest> MediaDownloader::createRequest(
    const std::string &url,
    const std::string &referrer,
    const std::string &userAgent,
    CefRefPtr<CefRequestContext> ctx,
    CefRefPtr<CefURLRequestClient> client)
{
    CefRefPtr<CefRequest> req = CefRequest::Create();
    req->SetURL(url);
    req->SetMethod("GET");
    // WHY: UR_FLAG_ALLOW_STORED_CREDENTIALS sends the page's cookies from the
    // request context without ever exposing cookies to any child process.
    // UR_FLAG_NO_RETRY_ON_5XX lets MediaDownloader enforce exact bounded retries.
    req->SetFlags(UR_FLAG_ALLOW_STORED_CREDENTIALS | UR_FLAG_NO_RETRY_ON_5XX);
    if (!referrer.empty() && isSafeHttpUrl(referrer)) {
        req->SetReferrer(referrer, REFERRER_POLICY_DEFAULT);
    }
    if (!userAgent.empty()) {
        req->SetHeaderByName("User-Agent", userAgent, true);
    }
    return CefURLRequest::Create(req, client, ctx);
}

void MediaDownloader::probeAndEmitMediaList(uint32_t viewId,
                                            uint32_t serial,
                                            const std::string &pageTitle,
                                            std::vector<SniffedMedia> items,
                                            CefRefPtr<CefRequestContext> requestContext,
                                            const std::string &userAgent)
{
    if (shuttingDown_ || !host_ || !host_->ipc()) return;

    auto batch = std::make_shared<ProbeBatch>();
    batch->batchId = nextBatchId_++;
    batch->viewId = viewId;
    batch->serial = serial;
    batch->pageTitle = pageTitle;
    batch->items = std::move(items);

    const uint64_t batchId = batch->batchId;
    size_t probed = 0;
    for (size_t i = 0; i < batch->items.size() && probed < kMaxProbePlaylists; ++i) {
        const auto &item = batch->items[i];
        if (item.kind != MediaKind::Hls || !isSafeHttpUrl(item.url)) continue;
        ++probed;
        ++batch->pending;

        CefRefPtr<FetchClient> client = new FetchClient(
            "", kMaxHlsPlaylistBytes, nullptr,
            [this, batchId, i](bool ok, int, bool, int64_t, std::string body, std::string) {
                auto it = probeBatches_.find(batchId);
                if (it == probeBatches_.end()) return;
                auto b = it->second;
                if (b->finished) return;
                if (ok && !body.empty()) {
                    b->hlsResults[i] = parseHlsPlaylist(body, b->items[i].url);
                }
                if (b->pending > 0) --b->pending;
                if (b->pending == 0) {
                    finishProbeBatch(batchId);
                }
            });
        CefRefPtr<CefURLRequest> req = createRequest(
            item.url, item.referrer, userAgent, requestContext, client);
        batch->activeClients.push_back(client);
        batch->activeReqs.push_back(req);
    }

    probeBatches_[batchId] = batch;

    if (batch->pending == 0) {
        finishProbeBatch(batchId);
        return;
    }

    // Bound probe latency so a stalled HLS server never blocks the media list UI.
    std::weak_ptr<std::atomic<bool>> aliveWeak = alive_;
    postUiDelayedTask(5000, [this, aliveWeak, batchId]() {
        auto alive = aliveWeak.lock();
        if (!alive || !alive->load(std::memory_order_acquire)) return;
        if (probeBatches_.count(batchId)) {
            finishProbeBatch(batchId);
        }
    });
}

void MediaDownloader::finishProbeBatch(uint64_t batchId)
{
    auto it = probeBatches_.find(batchId);
    if (it == probeBatches_.end()) return;
    auto batch = it->second;
    if (batch->finished) return;
    batch->finished = true;

    // WHY: Never call Cancel() on an already-completed CefURLRequest or drop
    // its last ref synchronously inside OnRequestComplete(), which re-enters
    // CefBrowserURLRequest::Context::OnComplete.
    auto oldReqs = std::move(batch->activeReqs);
    auto oldClients = std::move(batch->activeClients);
    for (auto &c : oldClients) {
        if (c) c->cancel();
    }
    for (auto &r : oldReqs) {
        if (r) {
            auto st = r->GetRequestStatus();
            if (st == UR_IO_PENDING || st == UR_UNKNOWN) {
                r->Cancel();
            }
        }
    }
    postUiTask([reqs = std::move(oldReqs), clients = std::move(oldClients)]() mutable {
        reqs.clear();
        clients.clear();
    });
    probeBatches_.erase(it);

    if (shuttingDown_ || !host_ || !host_->ipc()) return;

    auto list = CefListValue::Create();
    for (size_t i = 0; i < batch->items.size(); ++i) {
        const auto &item = batch->items[i];
        auto d = CefDictionaryValue::Create();
        d->SetString("url", item.url);
        d->SetString("type", item.typeLabel);
        const char *kindStr = "video";
        if (item.kind == MediaKind::Hls) kindStr = "hls";
        else if (item.kind == MediaKind::Audio) kindStr = "audio";
        d->SetString("kind", kindStr);
        d->SetString("mime_type", item.mimeType);
        d->SetDouble("size", static_cast<double>(item.size));
        d->SetString("referrer", item.referrer);
        d->SetString("title", item.title.empty() ? batch->pageTitle : item.title);

        auto hrIt = batch->hlsResults.find(i);
        if (hrIt != batch->hlsResults.end()) {
            const auto &hr = hrIt->second;
            switch (hr.status) {
            case HlsParseStatus::Master: {
                d->SetString("hls_status", "master");
                auto vlist = CefListValue::Create();
                for (size_t v = 0; v < hr.variants.size(); ++v) {
                    const auto &var = hr.variants[v];
                    auto vd = CefDictionaryValue::Create();
                    vd->SetString("url", var.uri);
                    vd->SetDouble("bandwidth", static_cast<double>(var.bandwidth));
                    vd->SetInt("width", var.width);
                    vd->SetInt("height", var.height);
                    vd->SetString("codecs", var.codecs);
                    vd->SetString("name", var.name);
                    if (!var.audioUri.empty()) {
                        vd->SetString("audio_url", var.audioUri);
                        vd->SetString("audio_name", var.audioName);
                    }
                    vlist->SetDictionary(v, vd);
                }
                d->SetList("variants", vlist);
                break;
            }
            case HlsParseStatus::Ok:
                d->SetString("hls_status", "vod");
                d->SetInt("segments", static_cast<int>(hr.segments.size()));
                break;
            case HlsParseStatus::DrmUnsupported:
                d->SetString("hls_status", "drm");
                d->SetString("hls_error", hr.error);
                break;
            case HlsParseStatus::LiveUnsupported:
                d->SetString("hls_status", "live");
                d->SetString("hls_error", hr.error);
                break;
            default:
                d->SetString("hls_status", "error");
                d->SetString("hls_error", hr.error);
                break;
            }
        }
        list->SetDictionary(i, d);
    }

    auto out = CefDictionaryValue::Create();
    out->SetList("items", list);
    host_->ipc()->sendDict(ECEF_EVT_MEDIA_LIST, batch->viewId, batch->serial,
                           out, ECEF_FLAG_ESSENTIAL);
}

uint32_t MediaDownloader::startHlsDownload(uint32_t viewId,
                                           const std::string &url,
                                           const std::string &audioUrl,
                                           const std::string &referrer,
                                           const std::string &outputPath,
                                           const std::string &filename,
                                           int concurrency,
                                           CefRefPtr<CefRequestContext> requestContext,
                                           const std::string &userAgent)
{
    if (shuttingDown_ || !host_ || !host_->ipc()) return 0;

    uint32_t dlId = host_->allocDownloadId();
    auto sendImmediateFail = [&](const std::string &err) {
        auto d = CefDictionaryValue::Create();
        d->SetInt("id", static_cast<int>(dlId));
        d->SetString("kind", "hls");
        d->SetString("state", "failed");
        d->SetString("url", url);
        d->SetString("filename", filename);
        d->SetString("path", outputPath);
        d->SetString("error", err);
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, viewId, dlId, d, ECEF_FLAG_ESSENTIAL);
    };

    if (!isSafeHttpUrl(url)) {
        sendImmediateFail("Invalid HLS URL");
        return dlId;
    }
    if (!audioUrl.empty() && !isSafeHttpUrl(audioUrl)) {
        sendImmediateFail("Invalid HLS audio rendition URL");
        return dlId;
    }
    if (outputPath.empty()) {
        sendImmediateFail("Missing output path");
        return dlId;
    }

    std::string tempDir = createPrivateTempDir();
    if (tempDir.empty()) {
        sendImmediateFail("Failed to create private temporary directory");
        return dlId;
    }

    const std::string safeFilename = sanitizeMediaFilename(filename, ".mp4");
    auto job = std::make_shared<DownloadJob>();
    job->dlId = dlId;
    job->viewId = viewId;
    job->videoUrl = url;
    job->audioUrl = audioUrl;
    job->referrer = referrer;
    job->userAgent = userAgent;
    job->outputPath = outputPath;
    job->filename = safeFilename;
    job->tempDir = tempDir;
    job->concurrency = std::clamp(concurrency > 0 ? concurrency : kDefaultConcurrency,
                                  1, kMaxConcurrency);
    job->requestContext = requestContext;
    job->startMs = nowMs();
    job->audioPlaylistDone = audioUrl.empty();

    jobs_[dlId] = job;

    // Emit initial progress event (including temp_dir so Emacs can clean up if
    // ecef-host crashes mid-download) so *ecef-downloads* tracks the job immediately.
    {
        auto d = CefDictionaryValue::Create();
        d->SetInt("id", static_cast<int>(dlId));
        d->SetString("kind", "hls");
        d->SetString("state", "progress");
        d->SetString("url", url);
        d->SetString("filename", safeFilename);
        d->SetString("path", outputPath);
        d->SetString("temp_dir", tempDir);
        d->SetInt("segments_done", 0);
        d->SetInt("segments_total", 0);
        d->SetDouble("received", 0.0);
        d->SetDouble("total", 0.0);
        d->SetDouble("speed", 0.0);
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, viewId, dlId, d, ECEF_FLAG_ESSENTIAL);
    }

    job->videoPlClient = new FetchClient(
        "", kMaxHlsPlaylistBytes, nullptr,
        [this, dlId](bool ok, int status, bool, int64_t, std::string body, std::string err) {
            onPlaylistFetched(dlId, false, ok, status, body, err);
        });
    job->videoPlReq = createRequest(job->videoUrl, job->referrer, job->userAgent,
                                    job->requestContext, job->videoPlClient);

    if (!job->audioUrl.empty()) {
        job->audioPlClient = new FetchClient(
            "", kMaxHlsPlaylistBytes, nullptr,
            [this, dlId](bool ok, int status, bool, int64_t, std::string body, std::string err) {
                onPlaylistFetched(dlId, true, ok, status, body, err);
            });
        job->audioPlReq = createRequest(job->audioUrl, job->referrer, job->userAgent,
                                        job->requestContext, job->audioPlClient);
    }
    return dlId;
}

void MediaDownloader::onPlaylistFetched(uint32_t dlId, bool isAudio, bool ok,
                                        int /*httpStatus*/, const std::string &body,
                                        const std::string &errMsg)
{
    auto it = jobs_.find(dlId);
    if (it == jobs_.end()) return;
    auto job = it->second;
    if (job->cancelled || job->failed) return;

    if (!ok) {
        failJob(dlId, std::string(isAudio ? "Failed to fetch audio playlist: "
                                          : "Failed to fetch HLS playlist: ") + errMsg);
        return;
    }

    const std::string &baseUrl = isAudio ? job->audioUrl : job->videoUrl;
    HlsParseResult parsed = parseHlsPlaylist(body, baseUrl);

    if (parsed.status == HlsParseStatus::Master && !isAudio && job->masterRedirects == 0) {
        // Fallback if a master URL was sent directly: pick highest-quality variant.
        // Defer dropping the completed playlist request/client off OnRequestComplete's stack.
        auto oldReq = std::move(job->videoPlReq);
        auto oldClient = std::move(job->videoPlClient);
        postUiTask([r = std::move(oldReq), c = std::move(oldClient)]() mutable {
            r = nullptr;
            c = nullptr;
        });
        job->masterRedirects++;
        const auto &best = parsed.variants.front();
        job->videoUrl = best.uri;
        if (job->audioUrl.empty() && !best.audioUri.empty()) {
            job->audioUrl = best.audioUri;
            job->audioPlaylistDone = false;
            job->audioPlClient = new FetchClient(
                "", kMaxHlsPlaylistBytes, nullptr,
                [this, dlId](bool aok, int astatus, bool, int64_t, std::string abody, std::string aerr) {
                    onPlaylistFetched(dlId, true, aok, astatus, abody, aerr);
                });
            job->audioPlReq = createRequest(job->audioUrl, job->referrer, job->userAgent,
                                            job->requestContext, job->audioPlClient);
        }
        job->videoPlClient = new FetchClient(
            "", kMaxHlsPlaylistBytes, nullptr,
            [this, dlId](bool vok, int vstatus, bool, int64_t, std::string vbody, std::string verr) {
                onPlaylistFetched(dlId, false, vok, vstatus, vbody, verr);
            });
        job->videoPlReq = createRequest(job->videoUrl, job->referrer, job->userAgent,
                                        job->requestContext, job->videoPlClient);
        return;
    }

    if (parsed.status != HlsParseStatus::Ok) {
        failJob(dlId, parsed.error.empty() ? "Unsupported HLS playlist" : parsed.error);
        return;
    }

    if (isAudio) {
        job->audioParsed = std::move(parsed);
        job->audioPlaylistDone = true;
    } else {
        job->videoParsed = std::move(parsed);
        job->videoPlaylistDone = true;
    }

    if (job->videoPlaylistDone && job->audioPlaylistDone) {
        startSegmentPhase(*job);
    }
}

void MediaDownloader::startSegmentPhase(DownloadJob &job)
{
    auto addParsedTasks = [&](const HlsParseResult &p, const char *prefix,
                              std::vector<std::string> &keyNames,
                              std::vector<std::string> &mapNames,
                              std::vector<std::string> &segNames) {
        char buf[64];
        keyNames.reserve(p.keys.size());
        for (size_t i = 0; i < p.keys.size(); ++i) {
            std::snprintf(buf, sizeof(buf), "%s_key_%03zu.key", prefix, i);
            keyNames.emplace_back(buf);
            job.tasks.push_back(DownloadJob::Task{p.keys[i].uri, buf, false});
        }
        mapNames.reserve(p.maps.size());
        for (size_t i = 0; i < p.maps.size(); ++i) {
            std::snprintf(buf, sizeof(buf), "%s_map_%03zu.bin", prefix, i);
            mapNames.emplace_back(buf);
            job.tasks.push_back(DownloadJob::Task{p.maps[i], buf, false});
        }
        segNames.reserve(p.segments.size());
        for (size_t i = 0; i < p.segments.size(); ++i) {
            std::snprintf(buf, sizeof(buf), "%s_seg_%06zu.ts", prefix, i);
            segNames.emplace_back(buf);
            job.tasks.push_back(DownloadJob::Task{p.segments[i].uri, buf, true});
            job.segmentsTotal++;
        }
    };

    addParsedTasks(job.videoParsed, "v", job.vKeyNames, job.vMapNames, job.vSegNames);
    if (!job.audioUrl.empty()) {
        addParsedTasks(job.audioParsed, "a", job.aKeyNames, job.aMapNames, job.aSegNames);
    }

    if (job.tasks.empty()) {
        failJob(job.dlId, "HLS playlist contains no downloadable segments");
        return;
    }

    emitProgress(job, true);
    pumpQueue(job);
}

void MediaDownloader::pumpQueue(DownloadJob &job)
{
    if (job.cancelled || job.failed) return;
    while (job.inFlightCount < job.concurrency) {
        size_t idx = 0;
        if (!job.retryQueue.empty()) {
            idx = job.retryQueue.front();
            job.retryQueue.pop_front();
        } else if (job.nextTaskIdx < job.tasks.size()) {
            idx = job.nextTaskIdx++;
        } else {
            break;
        }
        launchTask(job, idx);
    }
}

void MediaDownloader::launchTask(DownloadJob &job, size_t taskIdx)
{
    if (job.cancelled || job.failed || taskIdx >= job.tasks.size()) return;
    auto &task = job.tasks[taskIdx];
    task.inFlight = true;
    job.inFlightCount++;

    const uint32_t dlId = job.dlId;
    const std::string destPath = job.tempDir + "/" + task.localName;
    const size_t maxSingleBytes = task.isSegment ? (512u * 1024u * 1024u) : (16u * 1024u * 1024u);

    auto checkGlobal = [this, dlId](int64_t delta) -> bool {
        auto it = jobs_.find(dlId);
        if (it == jobs_.end() || it->second->cancelled || it->second->failed) return false;
        if (it->second->totalBytes + delta > kMaxDownloadBytes) return false;
        it->second->totalBytes += delta;
        return true;
    };

    task.client = new FetchClient(
        destPath, maxSingleBytes, std::move(checkGlobal),
        [this, dlId, taskIdx](bool ok, int status, bool transient, int64_t bytes,
                              std::string, std::string err) {
            onTaskDone(dlId, taskIdx, ok, status, transient, bytes, err);
        });
    task.req = createRequest(task.url, job.referrer, job.userAgent,
                             job.requestContext, task.client);
}

void MediaDownloader::onTaskDone(uint32_t dlId, size_t taskIdx, bool ok,
                                 int /*httpStatus*/, bool transientError,
                                 int64_t bytesWritten, const std::string &errMsg)
{
    auto it = jobs_.find(dlId);
    if (it == jobs_.end()) return;
    auto job = it->second;
    if (job->cancelled || job->failed) return;
    if (taskIdx >= job->tasks.size()) return;

    auto &task = job->tasks[taskIdx];
    task.inFlight = false;
    auto oldReq = std::move(task.req);
    auto oldClient = std::move(task.client);
    postUiTask([r = std::move(oldReq), c = std::move(oldClient)]() mutable {
        r = nullptr;
        c = nullptr;
    });
    if (job->inFlightCount > 0) job->inFlightCount--;

    if (ok) {
        task.done = true;
        job->tasksDone++;
        if (task.isSegment) job->segmentsDone++;
        emitProgress(*job, false);

        if (job->tasksDone >= job->tasks.size()) {
            finalizeJob(*job);
        } else {
            pumpQueue(*job);
        }
        return;
    }

    // Subtract discarded partial bytes from the failed attempt so totalBytes
    // and speed stay accurate and retries do not falsely trip kMaxDownloadBytes.
    if (bytesWritten > 0) {
        job->totalBytes = std::max<int64_t>(0, job->totalBytes - bytesWritten);
    }

    if (transientError && task.retries < kMaxRetries) {
        task.retries++;
        int delayMs = 300 * (1 << (task.retries - 1));
        std::weak_ptr<std::atomic<bool>> aliveWeak = alive_;
        // Gate delayed retries through retryQueue + pumpQueue so in-flight
        // requests never exceed job->concurrency.
        postUiDelayedTask(delayMs, [this, aliveWeak, dlId, taskIdx]() {
            auto alive = aliveWeak.lock();
            if (!alive || !alive->load(std::memory_order_acquire)) return;
            auto jt = jobs_.find(dlId);
            if (jt == jobs_.end() || jt->second->cancelled || jt->second->failed) return;
            jt->second->retryQueue.push_back(taskIdx);
            pumpQueue(*jt->second);
        });
        pumpQueue(*job);
        return;
    }

    failJob(dlId, "Segment download failed: " + errMsg);
}

void MediaDownloader::finalizeJob(DownloadJob &job)
{
    const std::string videoPlPath = job.tempDir + "/local.m3u8";
    const std::string videoPlText = rewriteLocalMediaPlaylist(
        job.videoParsed, job.vKeyNames, job.vMapNames, job.vSegNames);
    if (!writeTextFile(videoPlPath, videoPlText)) {
        failJob(job.dlId, "Failed to write local HLS playlist");
        return;
    }

    std::string audioPlPath;
    if (!job.audioUrl.empty()) {
        audioPlPath = job.tempDir + "/audio.m3u8";
        const std::string audioPlText = rewriteLocalMediaPlaylist(
            job.audioParsed, job.aKeyNames, job.aMapNames, job.aSegNames);
        if (!writeTextFile(audioPlPath, audioPlText)) {
            failJob(job.dlId, "Failed to write local audio HLS playlist");
            return;
        }
    }

    const uint32_t dlId = job.dlId;
    ownedTempDirs_[dlId] = job.tempDir;

    if (!shuttingDown_ && host_ && host_->ipc()) {
        auto d = CefDictionaryValue::Create();
        d->SetInt("id", static_cast<int>(dlId));
        d->SetString("kind", "hls");
        d->SetString("state", "fetched");
        d->SetString("url", job.videoUrl);
        d->SetString("filename", job.filename);
        d->SetString("path", job.outputPath);
        d->SetString("temp_dir", job.tempDir);
        d->SetString("playlist_path", videoPlPath);
        if (!audioPlPath.empty()) {
            d->SetString("audio_playlist_path", audioPlPath);
        }
        d->SetInt("segments_done", static_cast<int>(job.segmentsDone));
        d->SetInt("segments_total", static_cast<int>(job.segmentsTotal));
        d->SetDouble("received", static_cast<double>(job.totalBytes));
        d->SetDouble("total", static_cast<double>(job.totalBytes));
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, job.viewId, dlId, d, ECEF_FLAG_ESSENTIAL);
    }

    auto jt = jobs_.find(dlId);
    if (jt != jobs_.end()) {
        auto keep = std::move(jt->second);
        jobs_.erase(jt);
        postUiTask([keepAlive = std::move(keep)]() mutable { keepAlive.reset(); });
    }
}

void MediaDownloader::failJob(uint32_t dlId, const std::string &reason)
{
    auto it = jobs_.find(dlId);
    if (it == jobs_.end()) return;
    auto job = it->second;
    if (job->failed || job->cancelled) return;
    job->failed = true;

    auto cancelIfPending = [](CefRefPtr<CefURLRequest> &r) {
        if (r) {
            auto st = r->GetRequestStatus();
            if (st == UR_IO_PENDING || st == UR_UNKNOWN) {
                r->Cancel();
            }
        }
    };
    if (job->videoPlClient) job->videoPlClient->cancel();
    cancelIfPending(job->videoPlReq);
    if (job->audioPlClient) job->audioPlClient->cancel();
    cancelIfPending(job->audioPlReq);
    for (auto &t : job->tasks) {
        if (t.client) t.client->cancel();
        cancelIfPending(t.req);
    }

    removeDirectoryRecursive(job->tempDir);

    if (!shuttingDown_ && host_ && host_->ipc()) {
        auto d = CefDictionaryValue::Create();
        d->SetInt("id", static_cast<int>(dlId));
        d->SetString("kind", "hls");
        d->SetString("state", "failed");
        d->SetString("url", job->videoUrl);
        d->SetString("filename", job->filename);
        d->SetString("path", job->outputPath);
        d->SetString("error", reason);
        host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, job->viewId, dlId, d, ECEF_FLAG_ESSENTIAL);
    }

    jobs_.erase(it);
    postUiTask([keepAlive = std::move(job)]() mutable { keepAlive.reset(); });
}

void MediaDownloader::emitProgress(DownloadJob &job, bool force)
{
    if (shuttingDown_ || !host_ || !host_->ipc()) return;
    int64_t now = nowMs();
    if (!force && (now - job.lastProgressMs) < 100 && job.segmentsDone < job.segmentsTotal) {
        return;
    }
    job.lastProgressMs = now;

    double elapsedSec = std::max(0.05, static_cast<double>(now - job.startMs) / 1000.0);
    double speed = static_cast<double>(job.totalBytes) / elapsedSec;

    auto d = CefDictionaryValue::Create();
    d->SetInt("id", static_cast<int>(job.dlId));
    d->SetString("kind", "hls");
    d->SetString("state", "progress");
    d->SetString("url", job.videoUrl);
    d->SetString("filename", job.filename);
    d->SetString("path", job.outputPath);
    d->SetInt("segments_done", static_cast<int>(job.segmentsDone));
    d->SetInt("segments_total", static_cast<int>(job.segmentsTotal));
    d->SetDouble("received", static_cast<double>(job.totalBytes));
    d->SetDouble("total", 0.0);
    d->SetDouble("speed", speed);
    host_->ipc()->sendCoalescedDict(ECEF_EVT_DOWNLOAD, job.viewId, d,
                                    ECEF_FLAG_COALESCABLE, job.dlId);
}

bool MediaDownloader::cancelDownload(uint32_t dlId)
{
    auto it = jobs_.find(dlId);
    if (it != jobs_.end()) {
        auto job = it->second;
        job->cancelled = true;
        auto cancelIfPending = [](CefRefPtr<CefURLRequest> &r) {
            if (r) {
                auto st = r->GetRequestStatus();
                if (st == UR_IO_PENDING || st == UR_UNKNOWN) {
                    r->Cancel();
                }
            }
        };
        if (job->videoPlClient) job->videoPlClient->cancel();
        cancelIfPending(job->videoPlReq);
        if (job->audioPlClient) job->audioPlClient->cancel();
        cancelIfPending(job->audioPlReq);
        for (auto &t : job->tasks) {
            if (t.client) t.client->cancel();
            cancelIfPending(t.req);
        }
        removeDirectoryRecursive(job->tempDir);
        if (!shuttingDown_ && host_ && host_->ipc()) {
            auto d = CefDictionaryValue::Create();
            d->SetInt("id", static_cast<int>(dlId));
            d->SetString("kind", "hls");
            d->SetString("state", "cancelled");
            d->SetString("url", job->videoUrl);
            d->SetString("filename", job->filename);
            d->SetString("path", job->outputPath);
            host_->ipc()->sendDict(ECEF_EVT_DOWNLOAD, job->viewId, dlId, d, ECEF_FLAG_ESSENTIAL);
        }
        jobs_.erase(it);
        postUiTask([keepAlive = std::move(job)]() mutable { keepAlive.reset(); });
        return true;
    }
    return cleanupDownload(dlId);
}

bool MediaDownloader::cleanupDownload(uint32_t dlId)
{
    auto it = ownedTempDirs_.find(dlId);
    if (it == ownedTempDirs_.end()) return false;
    removeDirectoryRecursive(it->second);
    ownedTempDirs_.erase(it);
    return true;
}

void MediaDownloader::shutdown()
{
    shuttingDown_ = true;
    alive_->store(false, std::memory_order_release);
    for (auto &kv : probeBatches_) {
        if (!kv.second) continue;
        kv.second->finished = true;
        for (auto &c : kv.second->activeClients) {
            if (c) c->cancel();
        }
        for (auto &r : kv.second->activeReqs) {
            if (r) r->Cancel();
        }
    }
    probeBatches_.clear();

    for (auto &kv : jobs_) {
        if (!kv.second) continue;
        auto &job = *kv.second;
        job.cancelled = true;
        if (job.videoPlClient) job.videoPlClient->cancel();
        if (job.videoPlReq) job.videoPlReq->Cancel();
        if (job.audioPlClient) job.audioPlClient->cancel();
        if (job.audioPlReq) job.audioPlReq->Cancel();
        for (auto &t : job.tasks) {
            if (t.client) t.client->cancel();
            if (t.req) t.req->Cancel();
        }
        removeDirectoryRecursive(job.tempDir);
    }
    jobs_.clear();

    for (auto &kv : ownedTempDirs_) {
        removeDirectoryRecursive(kv.second);
    }
    ownedTempDirs_.clear();
}

} // namespace ecef
