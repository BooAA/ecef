// SPDX-License-Identifier: GPL-3.0-or-later
#include "ipc.h"

#include "cef_task_util.h"

#include "include/cef_parser.h"

#include <cassert>
#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <unistd.h>

namespace ecef {

namespace {
constexpr uint64_t kTagSock = 1;
constexpr uint64_t kTagWake = 2;
constexpr uint64_t kTagX11  = 3;
constexpr size_t kMaxBatchFrames = 256;

struct SerializedCoalesced {
    uint16_t type = 0;
    uint16_t flags = ECEF_FLAG_COALESCABLE;
    uint32_t viewId = 0;
    uint32_t subKey = 0;
    std::string payload;
};

void postUi(const std::shared_ptr<std::atomic<bool>> &alive, std::function<void()> fn)
{
    postUiTask([alive, fn = std::move(fn)]() {
        if (alive->load(std::memory_order_acquire) && fn) fn();
    });
}
} // namespace

Ipc::Ipc(int fd, bool debug, FrameCallback onFrames, DisconnectCallback onDisconnect)
    : fd_(fd), debug_(debug), onFrames_(std::move(onFrames)), onDisconnect_(std::move(onDisconnect))
{
    int flags = fcntl(fd_, F_GETFL, 0);
    if (flags >= 0) fcntl(fd_, F_SETFL, flags | O_NONBLOCK);
    int fdFlags = fcntl(fd_, F_GETFD, 0);
    if (fdFlags >= 0) fcntl(fd_, F_SETFD, fdFlags | FD_CLOEXEC);

    ecef_chan_init(&chan_, fd_, ECEF_CHAN_MAX_OUT);

    epfd_ = epoll_create1(EPOLL_CLOEXEC);
    wakeFd_ = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);

    struct epoll_event ev{};
    ev.events = EPOLLIN;
    ev.data.u64 = kTagSock;
    epoll_ctl(epfd_, EPOLL_CTL_ADD, fd_, &ev);

    ev.events = EPOLLIN;
    ev.data.u64 = kTagWake;
    epoll_ctl(epfd_, EPOLL_CTL_ADD, wakeFd_, &ev);
}

Ipc::~Ipc()
{
    stop();
    if (wakeFd_ >= 0) close(wakeFd_);
    if (epfd_ >= 0) close(epfd_);
    std::lock_guard<std::mutex> lk(outMu_);
    ecef_chan_close(&chan_);
}

void Ipc::start()
{
    ioThread_ = std::thread([this]() { ioLoop(); });
}

void Ipc::stop()
{
    alive_->store(false, std::memory_order_release);
    stopRequested_.store(true);
    signalWake();
    if (ioThread_.joinable()) {
        ioThread_.join();
    }
}

void Ipc::setX11Fd(int xfd, std::function<void()> onX11Readable)
{
    x11Fd_ = xfd;
    onX11Readable_ = std::move(onX11Readable);
    if (epfd_ >= 0 && x11Fd_ >= 0) {
        struct epoll_event ev{};
        ev.events = EPOLLIN | EPOLLONESHOT;
        ev.data.u64 = kTagX11;
        epoll_ctl(epfd_, EPOLL_CTL_ADD, x11Fd_, &ev);
    }
}

void Ipc::rearmX11Fd()
{
    if (epfd_ >= 0 && x11Fd_ >= 0 && !stopRequested_.load()) {
        struct epoll_event ev{};
        ev.events = EPOLLIN | EPOLLONESHOT;
        ev.data.u64 = kTagX11;
        epoll_ctl(epfd_, EPOLL_CTL_MOD, x11Fd_, &ev);
    }
}

void Ipc::signalWake()
{
    if (wakeFd_ >= 0) {
        uint64_t one = 1;
        (void)write(wakeFd_, &one, sizeof(one));
    }
}

void Ipc::updateSockEpoll(bool wantWrite)
{
    if (wantWrite == sockWantWrite_ || epfd_ < 0 || fd_ < 0) return;
    sockWantWrite_ = wantWrite;
    struct epoll_event ev{};
    ev.events = EPOLLIN | (wantWrite ? static_cast<uint32_t>(EPOLLOUT) : 0u);
    ev.data.u64 = kTagSock;
    epoll_ctl(epfd_, EPOLL_CTL_MOD, fd_, &ev);
}

std::string Ipc::dictToJson(CefRefPtr<CefDictionaryValue> dict)
{
    if (!dict) return "{}";
    CefRefPtr<CefValue> val = CefValue::Create();
    val->SetDictionary(dict);
    return CefWriteJSON(val, JSON_WRITER_DEFAULT).ToString();
}

CefRefPtr<CefDictionaryValue> Ipc::jsonToDict(const std::string &json)
{
    if (json.empty()) return CefDictionaryValue::Create();
    CefRefPtr<CefValue> val = CefParseJSON(json, JSON_PARSER_RFC);
    if (val && val->GetType() == VTYPE_DICTIONARY) {
        return val->GetDictionary();
    }
    return CefDictionaryValue::Create();
}

bool Ipc::sendRaw(uint16_t type, uint32_t viewId, uint32_t serial,
                  const std::string &payload, uint16_t flags)
{
    if (closed_.load()) return false;
    assert(CefCurrentlyOn(TID_UI));
    std::vector<SerializedCoalesced> pending;
    // Preserve causal ordering: serialize coalesced events outside outMu_ before non-high-priority frames.
    if (!ecef_msg_is_high_priority(type, flags) && !coalesced_.empty()) {
        pending.reserve(coalescedOrder_.size());
        for (const auto &key : coalescedOrder_) {
            auto it = coalesced_.find(key);
            if (it == coalesced_.end()) continue;
            pending.push_back(SerializedCoalesced{
                key.type, it->second.flags, key.viewId, key.subKey, dictToJson(it->second.dict)
            });
        }
        coalesced_.clear();
        coalescedOrder_.clear();
    }
    bool ok = false;
    {
        std::lock_guard<std::mutex> lk(outMu_);
        for (const auto &item : pending) {
            ecef_chan_queue(&chan_, item.type, item.flags, item.viewId, item.subKey,
                            item.payload.empty() ? nullptr : item.payload.data(),
                            item.payload.size());
        }
        ok = ecef_chan_queue(&chan_, type, flags, viewId, serial,
                             payload.empty() ? nullptr : payload.data(),
                             payload.size());
    }
    if (!ok && debug_) {
        std::fprintf(stderr, "ecef-host: dropped outgoing frame type=%u view=%u len=%zu\n",
                     type, viewId, payload.size());
    }
    signalWake();
    return ok;
}

bool Ipc::sendDict(uint16_t type, uint32_t viewId, uint32_t serial,
                   CefRefPtr<CefDictionaryValue> dict, uint16_t flags)
{
    return sendRaw(type, viewId, serial, dictToJson(dict), flags);
}

void Ipc::sendCoalescedDict(uint16_t type, uint32_t viewId,
                            CefRefPtr<CefDictionaryValue> dict,
                            uint16_t flags, uint32_t subKey)
{
    if (closed_.load()) return;
    assert(CefCurrentlyOn(TID_UI));
    CoalescedKey key{viewId, type, subKey};
    if (coalesced_.find(key) == coalesced_.end()) {
        coalescedOrder_.push_back(key);
    }
    coalesced_[key] = CoalescedEntry{flags, dict};
    if (!coalesceFlushScheduled_) {
        coalesceFlushScheduled_ = true;
        postUi(alive_, [this]() { flushCoalesced(); });
    }
}

void Ipc::flushCoalesced()
{
    if (closed_.load()) return;
    assert(CefCurrentlyOn(TID_UI));
    coalesceFlushScheduled_ = false;
    if (coalesced_.empty()) return;
    std::vector<SerializedCoalesced> pending;
    pending.reserve(coalescedOrder_.size());
    for (const auto &key : coalescedOrder_) {
        auto it = coalesced_.find(key);
        if (it == coalesced_.end()) continue;
        pending.push_back(SerializedCoalesced{
            key.type, it->second.flags, key.viewId, key.subKey, dictToJson(it->second.dict)
        });
    }
    coalesced_.clear();
    coalescedOrder_.clear();
    if (pending.empty()) return;
    {
        std::lock_guard<std::mutex> lk(outMu_);
        for (const auto &item : pending) {
            ecef_chan_queue(&chan_, item.type, item.flags, item.viewId, item.subKey,
                            item.payload.empty() ? nullptr : item.payload.data(),
                            item.payload.size());
        }
    }
    signalWake();
}

void Ipc::ioLoop()
{
    struct epoll_event events[8];
    while (!stopRequested_.load()) {
        int n = epoll_wait(epfd_, events, 8, -1);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (int i = 0; i < n; ++i) {
            const uint64_t tag = events[i].data.u64;
            const uint32_t ev = events[i].events;

            if (tag == kTagWake) {
                uint64_t val = 0;
                while (read(wakeFd_, &val, sizeof(val)) > 0) {}
                if (stopRequested_.load()) break;

                std::lock_guard<std::mutex> lk(outMu_);
                if (ecef_chan_has_pending_out(&chan_)) {
                    int r = ecef_chan_flush(&chan_);
                    if (r < 0) {
                        closed_.store(true);
                        postUi(alive_, [this]() {
                            if (onDisconnect_) onDisconnect_();
                        });
                        return;
                    }
                    updateSockEpoll(ecef_chan_has_pending_out(&chan_));
                }
            } else if (tag == kTagX11) {
                if (onX11Readable_) {
                    postUi(alive_, [this]() {
                        if (onX11Readable_) onX11Readable_();
                    });
                }
            } else if (tag == kTagSock) {
                if (ev & EPOLLOUT) {
                    std::lock_guard<std::mutex> lk(outMu_);
                    int r = ecef_chan_flush(&chan_);
                    if (r < 0) {
                        closed_.store(true);
                        postUi(alive_, [this]() {
                            if (onDisconnect_) onDisconnect_();
                        });
                        return;
                    }
                    updateSockEpoll(ecef_chan_has_pending_out(&chan_));
                }
                if (ev & (EPOLLIN | EPOLLHUP | EPOLLERR)) {
                    // chan_.in / chan_.in_pos are exclusive to ioThread_ (outMu_ protects out queues).
                    const int rr = ecef_chan_read(&chan_);
                    // Drain all complete frames buffered in chan_ in bounded batches so
                    // >kMaxBatchFrames bursts never stall waiting for another socket write.
                    for (;;) {
                        std::vector<IpcFrame> batch;
                        while (batch.size() < kMaxBatchFrames) {
                            EcefHeader hdr{};
                            const uint8_t *payload = nullptr;
                            int nr = ecef_chan_next(&chan_, &hdr, &payload);
                            if (nr < 0) {
                                std::fprintf(stderr, "ecef-host: fatal protocol error (payload_len=%u)\n",
                                             hdr.payload_len);
                                std::fflush(stderr);
                                std::_Exit(1);
                            }
                            if (nr == 0) break;
                            IpcFrame f;
                            f.type = hdr.type;
                            f.flags = hdr.flags;
                            f.viewId = hdr.view_id;
                            f.serial = hdr.serial;
                            if (hdr.payload_len > 0 && payload != nullptr) {
                                f.payload.assign(reinterpret_cast<const char *>(payload), hdr.payload_len);
                            }
                            batch.push_back(std::move(f));
                        }
                        const bool more = (batch.size() == kMaxBatchFrames);
                        if (!batch.empty() && onFrames_) {
                            auto moved = std::make_shared<std::vector<IpcFrame>>(std::move(batch));
                            postUi(alive_, [this, moved]() {
                                if (onFrames_) onFrames_(std::move(*moved));
                            });
                        }
                        if (!more || stopRequested_.load()) break;
                    }
                    if (rr < 0) {
                        closed_.store(true);
                        postUi(alive_, [this]() {
                            if (onDisconnect_) onDisconnect_();
                        });
                        return;
                    }
                }
            }
        }
    }
}

} // namespace ecef
