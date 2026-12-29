// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <deque>
#include <string>

namespace ecef {

std::string parseWaylandWireString(const uint8_t *p, size_t maxLen, size_t *consumed);

// Dependency-free Wayland clipboard setter using ext_data_control_v1 or
// zwlr_data_control_manager_v1 over a direct AF_UNIX Wayland wire socket.
class WaylandClipboard {
public:
    WaylandClipboard() = default;
    ~WaylandClipboard();

    bool init();
    int fd() const { return fd_; }
    uint32_t xdgWmBaseVersion() const { return xdgWmBaseVersion_; }
    void setText(const std::string &text);
    // Returns false if the compositor disconnected or a fatal socket error
    // occurred (in which case fd_ is closed and must not be re-armed).
    bool drainEvents();

private:
    void closeConnection();
    bool sendMsg(uint32_t objId, uint16_t opcode, const uint8_t *payload, size_t len);
    uint32_t allocId();
    void handleEvent(uint32_t objId, uint16_t opcode, const uint8_t *payload, size_t len);
    void handleDataOfferSend(const uint8_t *payload, size_t len);

    int fd_ = -1;
    uint32_t nextId_ = 2;
    uint32_t registryId_ = 0;
    uint32_t syncCbId_ = 0;
    uint32_t seatName_ = 0;
    uint32_t seatVersion_ = 1;
    uint32_t mgrName_ = 0;
    uint32_t mgrVersion_ = 1;
    uint32_t xdgWmBaseVersion_ = 0;
    std::string mgrInterface_;
    uint32_t seatId_ = 0;
    uint32_t mgrId_ = 0;
    uint32_t deviceId_ = 0;
    uint32_t sourceId_ = 0;
    bool ready_ = false;
    bool hasPendingText_ = false;
    std::string text_;
    std::string inBuf_;
    std::deque<int> pendingRecvFds_;
};

} // namespace ecef
