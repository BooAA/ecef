// SPDX-License-Identifier: GPL-3.0-or-later
//
// Host log: ecef-host's stderr (inherited by Chromium's child processes) goes
// to a size-capped file, normally $XDG_STATE_HOME/ecef/host.log, so that
// `ecef-bug-report' can attach its tail.  When the file exceeds the cap it is
// renamed to <file>.1 (one generation kept) and a new file is opened.
#pragma once

#include <cerrno>
#include <cstdio>
#include <ctime>
#include <fcntl.h>
#include <string>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

namespace ecef {

inline constexpr off_t kHostLogMaxBytes = 1024 * 1024;

namespace detail {
inline void mkdirParents(const std::string &file)
{
    for (size_t pos = 1; (pos = file.find('/', pos)) != std::string::npos; ++pos) {
        const std::string dir = file.substr(0, pos);
        if (mkdir(dir.c_str(), 0700) != 0 && errno != EEXIST)
            return;
    }
}
} // namespace detail

inline bool rotateLogIfNeeded(const std::string &path, off_t maxBytes)
{
    struct stat st{};
    if (stat(path.c_str(), &st) != 0 || st.st_size <= maxBytes)
        return false;
    return rename(path.c_str(), (path + ".1").c_str()) == 0;
}

inline bool redirectStderrToLog(const std::string &path, off_t maxBytes)
{
    detail::mkdirParents(path);
    rotateLogIfNeeded(path, maxBytes);
    const int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (fd < 0)
        return false;
    if (fd != STDERR_FILENO) {
        if (dup2(fd, STDERR_FILENO) < 0) {
            close(fd);
            return false;
        }
        close(fd);
    }
    setvbuf(stderr, nullptr, _IONBF, 0);
    char stamp[64];
    const time_t now = time(nullptr);
    struct tm tmv{};
    localtime_r(&now, &tmv);
    strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M:%S", &tmv);
    std::fprintf(stderr, "==== ecef-host %s pid=%ld ====\n", stamp, static_cast<long>(getpid()));
    return true;
}

} // namespace ecef
