// SPDX-License-Identifier: GPL-3.0-or-later
#include "wayland_clipboard.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace ecef {

namespace {

void putU32(std::vector<uint8_t> &out, uint32_t v)
{
    const size_t off = out.size();
    out.resize(off + 4);
    std::memcpy(out.data() + off, &v, 4);
}

void putStr(std::vector<uint8_t> &out, const std::string &s)
{
    const uint32_t len = static_cast<uint32_t>(s.size() + 1);
    putU32(out, len);
    const size_t padded = (static_cast<size_t>(len) + 3u) & ~size_t{3};
    const size_t off = out.size();
    out.resize(off + padded, 0);
    std::memcpy(out.data() + off, s.data(), s.size());
}

uint32_t getU32(const uint8_t *p)
{
    uint32_t v = 0;
    std::memcpy(&v, p, 4);
    return v;
}

constexpr int kMaxAsyncClipboardWriters = 4;
std::atomic<int> g_activeClipboardWriters{0};

} // namespace

std::string parseWaylandWireString(const uint8_t *p, size_t maxLen, size_t *consumed)
{
    if (!p || maxLen < 4) {
        if (consumed) *consumed = maxLen;
        return {};
    }
    const uint32_t len = getU32(p);
    const size_t padded = (static_cast<size_t>(len) + 3u) & ~size_t{3};
    if (4 + padded > maxLen) {
        if (consumed) *consumed = maxLen;
        return {};
    }
    if (consumed) *consumed = 4 + padded;
    if (len == 0) return {};
    return std::string(reinterpret_cast<const char *>(p + 4), len - 1);
}

WaylandClipboard::~WaylandClipboard()
{
    closeConnection();
}

void WaylandClipboard::closeConnection()
{
    while (!pendingRecvFds_.empty()) {
        if (pendingRecvFds_.front() >= 0) {
            close(pendingRecvFds_.front());
        }
        pendingRecvFds_.pop_front();
    }
    if (fd_ >= 0) {
        close(fd_);
        fd_ = -1;
    }
    ready_ = false;
    sourceId_ = 0;
    deviceId_ = 0;
    mgrId_ = 0;
    seatId_ = 0;
    inBuf_.clear();
}

uint32_t WaylandClipboard::allocId()
{
    return nextId_++;
}

bool WaylandClipboard::sendMsg(uint32_t objId, uint16_t opcode, const uint8_t *payload, size_t len)
{
    if (fd_ < 0) return false;
    const uint32_t total = static_cast<uint32_t>(8 + len);
    std::vector<uint8_t> buf(total);
    const uint32_t hdr[2] = {objId, (total << 16) | static_cast<uint32_t>(opcode)};
    std::memcpy(buf.data(), hdr, 8);
    if (len > 0 && payload) {
        std::memcpy(buf.data() + 8, payload, len);
    }
    size_t sent = 0;
    while (sent < buf.size()) {
        ssize_t n = send(fd_, buf.data() + sent, buf.size() - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

bool WaylandClipboard::init()
{
    const char *disp = std::getenv("WAYLAND_DISPLAY");
    const char *runtime = std::getenv("XDG_RUNTIME_DIR");
    if (!disp || !*disp) return false;
    std::string path = (disp[0] == '/')
        ? std::string(disp)
        : (runtime && *runtime ? std::string(runtime) + "/" + disp : "");
    if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) return false;

    fd_ = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd_ < 0) return false;

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);
    if (connect(fd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        close(fd_);
        fd_ = -1;
        return false;
    }

    registryId_ = allocId(); // 2
    syncCbId_ = allocId();   // 3
    std::vector<uint8_t> p;
    putU32(p, registryId_);
    sendMsg(1, 1 /* wl_display::get_registry */, p.data(), p.size());
    p.clear();
    putU32(p, syncCbId_);
    sendMsg(1, 0 /* wl_display::sync */, p.data(), p.size());

    // Pump initial globals synchronously (bounded short wait)
    for (int i = 0; i < 40 && !ready_; ++i) {
        pollfd pfd{fd_, POLLIN, 0};
        if (poll(&pfd, 1, 25) <= 0) break;
        if (!drainEvents()) break;
    }

    if (fd_ < 0 || seatName_ == 0 || mgrName_ == 0) {
        closeConnection();
        return false;
    }

    int flags = fcntl(fd_, F_GETFL, 0);
    if (flags >= 0) fcntl(fd_, F_SETFL, flags | O_NONBLOCK);

    seatId_ = allocId();
    p.clear();
    putU32(p, seatName_);
    putStr(p, "wl_seat");
    putU32(p, std::min(seatVersion_, 1u));
    putU32(p, seatId_);
    sendMsg(registryId_, 0 /* wl_registry::bind */, p.data(), p.size());

    mgrId_ = allocId();
    p.clear();
    putU32(p, mgrName_);
    putStr(p, mgrInterface_);
    putU32(p, std::min(mgrVersion_, 1u));
    putU32(p, mgrId_);
    sendMsg(registryId_, 0 /* wl_registry::bind */, p.data(), p.size());

    deviceId_ = allocId();
    p.clear();
    putU32(p, deviceId_);
    putU32(p, seatId_);
    sendMsg(mgrId_, 1 /* get_data_device */, p.data(), p.size());

    if (hasPendingText_) {
        std::string pending = std::move(text_);
        hasPendingText_ = false;
        setText(pending);
    }
    return true;
}

void WaylandClipboard::setText(const std::string &text)
{
    text_ = text;
    if (fd_ < 0 || deviceId_ == 0 || mgrId_ == 0) {
        hasPendingText_ = true;
        return;
    }
    if (sourceId_ != 0) {
        sendMsg(sourceId_, 1 /* destroy */, nullptr, 0);
        sourceId_ = 0;
    }
    sourceId_ = allocId();
    std::vector<uint8_t> p;
    putU32(p, sourceId_);
    sendMsg(mgrId_, 0 /* create_data_source */, p.data(), p.size());

    for (const char *mime : {"text/plain;charset=utf-8", "text/plain", "UTF8_STRING"}) {
        p.clear();
        putStr(p, mime);
        sendMsg(sourceId_, 0 /* offer */, p.data(), p.size());
    }
    p.clear();
    putU32(p, sourceId_);
    sendMsg(deviceId_, 0 /* set_selection */, p.data(), p.size());
}

bool WaylandClipboard::drainEvents()
{
    if (fd_ < 0) return false;
    bool disconnected = false;
    for (;;) {
        uint8_t buf[4096];
        uint8_t cbuf[CMSG_SPACE(sizeof(int) * 16)]{};
        iovec iov{buf, sizeof(buf)};
        msghdr msg{};
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cbuf;
        msg.msg_controllen = sizeof(cbuf);
        ssize_t n = recvmsg(fd_, &msg, MSG_DONTWAIT | MSG_CMSG_CLOEXEC);
        if (n > 0) {
            for (cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm; cm = CMSG_NXTHDR(&msg, cm)) {
                if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
                    const size_t nfds = (cm->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                    const int *fds = reinterpret_cast<const int *>(CMSG_DATA(cm));
                    for (size_t i = 0; i < nfds; ++i) {
                        if (fds[i] >= 0) {
                            pendingRecvFds_.push_back(fds[i]);
                        }
                    }
                }
            }
            inBuf_.append(reinterpret_cast<const char *>(buf), static_cast<size_t>(n));
        } else if (n == 0) {
            disconnected = true;
            break;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            break;
        } else {
            disconnected = true;
            break;
        }
    }

    size_t pos = 0;
    while (inBuf_.size() - pos >= 8) {
        const uint8_t *p = reinterpret_cast<const uint8_t *>(inBuf_.data() + pos);
        const uint32_t objId = getU32(p);
        const uint32_t sizeOp = getU32(p + 4);
        const uint16_t opcode = static_cast<uint16_t>(sizeOp & 0xffffu);
        const uint32_t msgLen = sizeOp >> 16;
        if (msgLen < 8) {
            inBuf_.clear();
            pos = 0;
            break;
        }
        if (inBuf_.size() - pos < msgLen) break;
        handleEvent(objId, opcode, p + 8, msgLen - 8);
        pos += msgLen;
    }
    if (pos > 0) {
        inBuf_.erase(0, pos);
    }

    if (disconnected) {
        closeConnection();
        return false;
    }
    return true;
}

void WaylandClipboard::handleEvent(uint32_t objId, uint16_t opcode, const uint8_t *payload, size_t len)
{
    if (objId == syncCbId_ && opcode == 0 /* wl_callback::done */) {
        ready_ = true;
        return;
    }
    if (objId == registryId_ && opcode == 0 /* wl_registry::global */ && len >= 8) {
        const uint32_t name = getU32(payload);
        size_t strConsumed = 0;
        const std::string iface = parseWaylandWireString(payload + 4, len - 4, &strConsumed);
        if (4 + strConsumed + 4 <= len) {
            const uint32_t ver = getU32(payload + 4 + strConsumed);
            if (iface == "wl_seat" && seatName_ == 0) {
                seatName_ = name;
                seatVersion_ = ver;
            } else if (iface == "ext_data_control_manager_v1") {
                mgrName_ = name;
                mgrVersion_ = ver;
                mgrInterface_ = iface;
            } else if (iface == "zwlr_data_control_manager_v1" && mgrName_ == 0) {
                mgrName_ = name;
                mgrVersion_ = ver;
                mgrInterface_ = iface;
            } else if (iface == "xdg_wm_base" && ver > xdgWmBaseVersion_) {
                xdgWmBaseVersion_ = ver;
            }
        }
        return;
    }
    if (objId == sourceId_ && opcode == 0 /* data_control_source::send */) {
        handleDataOfferSend(payload, len);
        return;
    }
    if (objId == sourceId_ && opcode == 1 /* data_control_source::cancelled */) {
        sendMsg(sourceId_, 1 /* destroy */, nullptr, 0);
        sourceId_ = 0;
        return;
    }
}

void WaylandClipboard::handleDataOfferSend(const uint8_t * /*payload*/, size_t /*len*/)
{
    if (pendingRecvFds_.empty()) return;
    int wfd = pendingRecvFds_.front();
    pendingRecvFds_.pop_front();
    if (wfd < 0) return;

    int flags = fcntl(wfd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(wfd, F_SETFL, flags | O_NONBLOCK);
    }

    size_t written = 0;
    while (written < text_.size()) {
        ssize_t n = write(wfd, text_.data() + written, text_.size() - written);
        if (n > 0) {
            written += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else {
            close(wfd);
            return;
        }
    }
    if (written >= text_.size()) {
        close(wfd);
        return;
    }

    // Pipe buffer filled (>64 KiB or slow reader): finish asynchronously on a
    // bounded-timeout worker thread so TID_UI never stalls, capped to prevent
    // unbounded thread creation under paste floods.
    if (g_activeClipboardWriters.fetch_add(1, std::memory_order_acq_rel) >=
        kMaxAsyncClipboardWriters) {
        g_activeClipboardWriters.fetch_sub(1, std::memory_order_acq_rel);
        close(wfd);
        return;
    }
    std::string remaining(text_.data() + written, text_.size() - written);
    std::thread([wfd, data = std::move(remaining)]() {
        struct WriterGuard {
            ~WriterGuard() {
                g_activeClipboardWriters.fetch_sub(1, std::memory_order_acq_rel);
            }
        } guard;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        size_t off = 0;
        while (off < data.size()) {
            const auto now = std::chrono::steady_clock::now();
            if (now >= deadline) break;
            const int waitMs = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count());
            pollfd pfd{wfd, POLLOUT, 0};
            int pr = poll(&pfd, 1, std::max(1, waitMs));
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (pr == 0) break;
            if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) break;
            if (pfd.revents & POLLOUT) {
                ssize_t n = write(wfd, data.data() + off, data.size() - off);
                if (n > 0) {
                    off += static_cast<size_t>(n);
                } else if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
                    continue;
                } else {
                    break;
                }
            }
        }
        close(wfd);
    }).detach();
}

} // namespace ecef
