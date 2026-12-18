// SPDX-License-Identifier: GPL-3.0-or-later
#include "desktop_portal.h"

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::exit(1); \
    } \
} while (0)

namespace {

struct TempDirGuard {
    std::string path;
    ~TempDirGuard()
    {
        if (!path.empty()) {
            std::error_code ec;
            std::filesystem::remove_all(path, ec);
        }
    }
};

struct ChildGuard {
    pid_t pid = -1;
    ~ChildGuard()
    {
        if (pid > 0) {
            kill(pid, SIGTERM);
            int st = 0;
            waitpid(pid, &st, 0);
        }
    }
};

} // namespace

int main()
{
    // 1. Wayland capture session detection (X11 must never require portal).
    CHECK(ecef::waylandCaptureSession(true, nullptr, nullptr));
    CHECK(ecef::waylandCaptureSession(true, "wayland-0", "wayland"));
    CHECK(!ecef::waylandCaptureSession(false, nullptr, nullptr));
    CHECK(!ecef::waylandCaptureSession(false, nullptr, "wayland"));
    CHECK(!ecef::waylandCaptureSession(false, "", "wayland"));
    CHECK(!ecef::waylandCaptureSession(false, "wayland-0", nullptr));
    CHECK(!ecef::waylandCaptureSession(false, "wayland-0", "x11"));
    CHECK(ecef::waylandCaptureSession(false, "wayland-0", "wayland"));

    // 2. Missing / unreachable session D-Bus reports portal unavailable.
    CHECK(!ecef::isDbusServiceAvailable(nullptr));
    CHECK(!ecef::isDbusServiceAvailable(""));

    char tmpl[] = "/tmp/ecef-portal-test-XXXXXX";
    char *tmp = mkdtemp(tmpl);
    CHECK(tmp != nullptr);
    TempDirGuard dirGuard{tmp};

    setenv("XDG_RUNTIME_DIR", tmp, 1);
    unsetenv("DBUS_SESSION_BUS_ADDRESS");
    // Prevent GLib from falling back to X11 D-Bus autolaunch when DISPLAY is
    // inherited from the test runner environment.
    unsetenv("DISPLAY");
    CHECK(!ecef::isDbusServiceAvailable("org.freedesktop.portal.Desktop"));

    setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/ecef-test-dbus-sock", 1);
    CHECK(!ecef::isDbusServiceAvailable("org.freedesktop.portal.Desktop"));

    // 3. Live private dbus-daemon (when installed): verify NameHasOwner +
    //    ListActivatableNames against a clean bus without portal service.
    if (access("/usr/bin/dbus-daemon", X_OK) == 0) {
        std::string cfgPath = std::string(tmp) + "/bus.conf";
        std::FILE *cf = std::fopen(cfgPath.c_str(), "w");
        CHECK(cf != nullptr);
        std::fprintf(cf,
                     "<!DOCTYPE busconfig PUBLIC \"-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN\"\n"
                     " \"http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd\">\n"
                     "<busconfig>\n"
                     "  <type>session</type>\n"
                     "  <listen>unix:tmpdir=%s</listen>\n"
                     "  <policy context=\"default\">\n"
                     "    <allow send_destination=\"*\"/>\n"
                     "    <allow eavesdrop=\"true\"/>\n"
                     "    <allow own=\"*\"/>\n"
                     "    <allow user=\"*\"/>\n"
                     "  </policy>\n"
                     "</busconfig>\n",
                     tmp);
        std::fclose(cf);

        int pipefd[2];
        CHECK(pipe(pipefd) == 0);
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0) {
            close(pipefd[0]);
            dup2(pipefd[1], STDOUT_FILENO);
            close(pipefd[1]);
            execl("/usr/bin/dbus-daemon", "dbus-daemon",
                  "--config-file", cfgPath.c_str(),
                  "--nofork", "--nopidfile", "--print-address=1",
                  nullptr);
            _exit(127);
        }
        close(pipefd[1]);
        ChildGuard child{pid};

        std::string addr;
        char buf[256];
        ssize_t n = 0;
        while ((n = read(pipefd[0], buf, sizeof(buf))) > 0) {
            addr.append(buf, static_cast<size_t>(n));
            if (addr.find('\n') != std::string::npos) break;
        }
        close(pipefd[0]);
        while (!addr.empty() && (addr.back() == '\n' || addr.back() == '\r')) {
            addr.pop_back();
        }
        CHECK(!addr.empty());

        setenv("DBUS_SESSION_BUS_ADDRESS", addr.c_str(), 1);
        CHECK(ecef::isDbusServiceAvailable("org.freedesktop.DBus"));
        CHECK(!ecef::isDbusServiceAvailable("org.freedesktop.portal.Desktop"));
    }

    std::printf("ecef-desktop-portal-test: PASS\n");
    return 0;
}
