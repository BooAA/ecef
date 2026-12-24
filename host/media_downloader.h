// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "hls_parser.h"
#include "media_sniffer.h"
#include "include/cef_request_context.h"

class CefURLRequest;
class CefURLRequestClient;

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace ecef {

class Host;

// Browser-stack HLS manifest prober and parallel segment downloader.
// Owned by Host (not View) and holds CefRefPtr<CefRequestContext> per job so
// closing a view does not break in-flight downloads. All methods run on TID_UI.
class MediaDownloader {
public:
    static constexpr int kDefaultConcurrency = 6;
    static constexpr int kMaxConcurrency = 16;
    static constexpr int kMaxRetries = 3;
    static constexpr int64_t kMaxDownloadBytes = 8LL * 1024 * 1024 * 1024; // 8 GiB
    static constexpr size_t kMaxProbePlaylists = 8;

    explicit MediaDownloader(Host *host);
    ~MediaDownloader();

    // Probe any HLS items in `items` for variant metadata via CefURLRequest,
    // then emit ECEF_EVT_MEDIA_LIST with `serial`.
    void probeAndEmitMediaList(uint32_t viewId,
                               uint32_t serial,
                               const std::string &pageTitle,
                               std::vector<SniffedMedia> items,
                               CefRefPtr<CefRequestContext> requestContext,
                               const std::string &userAgent);

    // Start downloading an HLS stream (video playlist + optional separate audio
    // rendition) via CefURLRequest into a private 0700 temp directory.
    // Returns the allocated download ID (> 0), or 0 on immediate rejection.
    uint32_t startHlsDownload(uint32_t viewId,
                              const std::string &url,
                              const std::string &audioUrl,
                              const std::string &referrer,
                              const std::string &outputPath,
                              const std::string &filename,
                              int concurrency,
                              CefRefPtr<CefRequestContext> requestContext,
                              const std::string &userAgent);

    // Cancel an active HLS download or clean up its temp dir. Returns true if dlId matched.
    bool cancelDownload(uint32_t dlId);

    // Clean up a completed/merged download's temp directory if still tracked.
    bool cleanupDownload(uint32_t dlId);

    // Cancel all active jobs and remove all tracked temp directories (on Host shutdown).
    void shutdown();

    static void removeDirectoryRecursive(const std::string &dir);

private:
    struct ProbeBatch;
    struct DownloadJob;
    class FetchClient;

    CefRefPtr<CefURLRequest> createRequest(const std::string &url,
                                           const std::string &referrer,
                                           const std::string &userAgent,
                                           CefRefPtr<CefRequestContext> ctx,
                                           CefRefPtr<CefURLRequestClient> client);

    void finishProbeBatch(uint64_t batchId);
    void onPlaylistFetched(uint32_t dlId, bool isAudio, bool ok, int httpStatus,
                           const std::string &body, const std::string &errMsg);
    void startSegmentPhase(DownloadJob &job);
    void pumpQueue(DownloadJob &job);
    void launchTask(DownloadJob &job, size_t taskIdx);
    void onTaskDone(uint32_t dlId, size_t taskIdx, bool ok, int httpStatus,
                    bool transientError, int64_t bytesWritten, const std::string &errMsg);
    void finalizeJob(DownloadJob &job);
    void failJob(uint32_t dlId, const std::string &reason);
    void emitProgress(DownloadJob &job, bool force = false);

    Host *host_ = nullptr;
    bool shuttingDown_ = false;
    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);
    uint64_t nextBatchId_ = 1;
    std::unordered_map<uint64_t, std::shared_ptr<ProbeBatch>> probeBatches_;
    std::unordered_map<uint32_t, std::shared_ptr<DownloadJob>> jobs_;
    std::unordered_map<uint32_t, std::string> ownedTempDirs_;
};

} // namespace ecef
