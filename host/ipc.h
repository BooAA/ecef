// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "ecef_proto.h"

#include "include/cef_values.h"

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace ecef {

struct IpcFrame {
    uint16_t type = 0;
    uint16_t flags = 0;
    uint32_t viewId = 0;
    uint32_t serial = 0;
    std::string payload;
};

class Ipc {
public:
    using FrameCallback = std::function<void(std::vector<IpcFrame> &&)>;
    using DisconnectCallback = std::function<void()>;

    Ipc(int fd, bool debug, FrameCallback onFrames, DisconnectCallback onDisconnect);
    ~Ipc();

    void start();
    void stop();

    // Optional: watch an X11 connection fd with EPOLLONESHOT and invoke cb on TID_UI.
    // Call rearmX11Fd() on TID_UI after draining XPending().
    void setX11Fd(int xfd, std::function<void()> onX11Readable);
    void rearmX11Fd();

    // Thread-safe send methods (called from TID_UI).
    bool sendRaw(uint16_t type, uint32_t viewId, uint32_t serial,
                 const std::string &payload, uint16_t flags = ECEF_FLAG_NONE);
    bool sendDict(uint16_t type, uint32_t viewId, uint32_t serial,
                  CefRefPtr<CefDictionaryValue> dict, uint16_t flags = ECEF_FLAG_NONE);
    void sendCoalescedDict(uint16_t type, uint32_t viewId,
                           CefRefPtr<CefDictionaryValue> dict,
                           uint16_t flags = ECEF_FLAG_COALESCABLE,
                           uint32_t subKey = 0);
    void flushCoalesced();

    static std::string dictToJson(CefRefPtr<CefDictionaryValue> dict);
    static CefRefPtr<CefDictionaryValue> jsonToDict(const std::string &json);

private:
    void ioLoop();
    void signalWake();
    void updateSockEpoll(bool wantWrite);

    struct CoalescedKey {
        uint32_t viewId = 0;
        uint16_t type = 0;
        uint32_t subKey = 0;
        bool operator==(const CoalescedKey &o) const {
            return viewId == o.viewId && type == o.type && subKey == o.subKey;
        }
    };
    struct CoalescedKeyHash {
        size_t operator()(const CoalescedKey &k) const noexcept {
            return (static_cast<size_t>(k.viewId) * 1315423911u) ^
                   (static_cast<size_t>(k.type) << 16) ^ k.subKey;
        }
    };
    struct CoalescedEntry {
        uint16_t flags = ECEF_FLAG_COALESCABLE;
        CefRefPtr<CefDictionaryValue> dict;
    };

    int fd_ = -1;
    int epfd_ = -1;
    int wakeFd_ = -1;
    int x11Fd_ = -1;
    bool debug_ = false;
    bool sockWantWrite_ = false;
    std::atomic<bool> stopRequested_{false};
    std::atomic<bool> closed_{false};
    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);

    FrameCallback onFrames_;
    DisconnectCallback onDisconnect_;
    std::function<void()> onX11Readable_;

    std::mutex outMu_;
    EcefChan chan_{};
    std::unordered_map<CoalescedKey, CoalescedEntry, CoalescedKeyHash> coalesced_;
    std::vector<CoalescedKey> coalescedOrder_;
    bool coalesceFlushScheduled_ = false;

    std::thread ioThread_;
};

} // namespace ecef
