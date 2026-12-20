// SPDX-License-Identifier: GPL-3.0-or-later
#include "desktop_portal.h"

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <string>
#include <sys/prctl.h>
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

struct MockPortalVTable {
    void *methodCall = nullptr;
    void *(*getProperty)(void *, const char *, const char *, const char *,
                         const char *, void **, void *) = nullptr;
    void *setProperty = nullptr;
    void *padding[8] = {};
};

struct MockNodeInfo {
    int refCount;
    char *path;
    void **interfaces;
    void **nodes;
    void **annotations;
};

int gMockVersion = -1; // -1 = no ScreenCast interface, >=0 = uint32 version
int gMockDelayMs = 0;

void *mockGetProperty(void * /*conn*/,
                      const char * /*sender*/,
                      const char * /*path*/,
                      const char * /*iface*/,
                      const char *prop,
                      void ** /*err*/,
                      void * /*userData*/)
{
    if (gMockDelayMs > 0) {
        usleep(static_cast<useconds_t>(gMockDelayMs) * 1000u);
    }
    void *gio = dlopen("libgio-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD);
    if (!gio) return nullptr;
    using VariantNewFn = void *(*)(const char *, ...);
    auto variantNew = reinterpret_cast<VariantNewFn>(dlsym(gio, "g_variant_new"));
    if (!variantNew || gMockVersion < 0 || !prop || std::strcmp(prop, "version") != 0) {
        return nullptr;
    }
    return variantNew("u", static_cast<uint32_t>(gMockVersion));
}

int runMockPortal(int version, int readyFd, int delayMs = 0)
{
    gMockVersion = version;
    gMockDelayMs = delayMs;

    ecef::detail::GioDbusApi api;
    if (!api.load()) return 2;

    void *gio = dlopen("libgio-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD);
    using NodeNewFn = MockNodeInfo *(*)(const char *, void **);
    using RegObjFn = unsigned int (*)(void *, const char *, void *, const MockPortalVTable *,
                                      void *, void *, void **);
    using MainLoopNewFn = void *(*)(void *, int);
    using MainLoopRunFn = void (*)(void *);
    auto nodeNew = reinterpret_cast<NodeNewFn>(dlsym(gio, "g_dbus_node_info_new_for_xml"));
    auto regObj = reinterpret_cast<RegObjFn>(dlsym(gio, "g_dbus_connection_register_object"));
    auto loopNew = reinterpret_cast<MainLoopNewFn>(dlsym(gio, "g_main_loop_new"));
    auto loopRun = reinterpret_cast<MainLoopRunFn>(dlsym(gio, "g_main_loop_run"));
    if (!nodeNew || !regObj || !loopNew || !loopRun) return 3;

    void *conn = api.openSessionBus();
    if (!conn) return 4;

    const char *xml = (version >= 0)
        ? "<node><interface name='org.freedesktop.portal.ScreenCast'>"
          "<property name='version' type='u' access='read'/>"
          "</interface></node>"
        : "<node><interface name='org.freedesktop.portal.Settings'>"
          "<property name='version' type='u' access='read'/>"
          "</interface></node>";

    void *err = nullptr;
    MockNodeInfo *node = nodeNew(xml, &err);
    if (!node || !node->interfaces || !node->interfaces[0]) return 5;

    MockPortalVTable vtable{};
    vtable.getProperty = &mockGetProperty;
    if (regObj(conn, "/org/freedesktop/portal/desktop", node->interfaces[0],
               &vtable, nullptr, nullptr, &err) == 0) {
        return 6;
    }

    void *reqRes = api.callSync(conn,
                                "org.freedesktop.DBus",
                                "/org/freedesktop/DBus",
                                "org.freedesktop.DBus",
                                "RequestName",
                                api.variantNew("(su)", "org.freedesktop.portal.Desktop", 0u),
                                nullptr, 0, 1000, nullptr, &err);
    if (!reqRes) return 7;
    api.variantUnref(reqRes);

    char ok = '1';
    ssize_t wr = write(readyFd, &ok, 1);
    (void)wr;
    close(readyFd);

    void *loop = loopNew(nullptr, 0);
    loopRun(loop);
    return 0;
}

ChildGuard spawnMockPortal(const char *busAddr, int version, int delayMs = 0)
{
    int readyPipe[2];
    CHECK(pipe(readyPipe) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        close(readyPipe[0]);
        setenv("DBUS_SESSION_BUS_ADDRESS", busAddr, 1);
        char verBuf[32];
        char fdBuf[32];
        char delayBuf[32];
        std::snprintf(verBuf, sizeof(verBuf), "%d", version);
        std::snprintf(fdBuf, sizeof(fdBuf), "%d", readyPipe[1]);
        std::snprintf(delayBuf, sizeof(delayBuf), "%d", delayMs);
        execl("/proc/self/exe", "ecef-desktop-portal-test",
              "--mock-portal", verBuf, fdBuf, delayBuf, nullptr);
        _exit(127);
    }
    close(readyPipe[1]);
    char ch = 0;
    ssize_t rd = read(readyPipe[0], &ch, 1);
    close(readyPipe[0]);
    CHECK(rd == 1 && ch == '1');
    return ChildGuard{pid};
}

} // namespace

int main(int argc, char **argv)
{
    if (argc >= 4 && std::strcmp(argv[1], "--mock-portal") == 0) {
        int delayMs = (argc >= 5) ? std::atoi(argv[4]) : 0;
        return runMockPortal(std::atoi(argv[2]), std::atoi(argv[3]), delayMs);
    }
    if (argc >= 3 && std::strcmp(argv[1], "--activatable-portal") == 0) {
        // Simulate a slow D-Bus-activated portal service (sleeps before exporting
        // ScreenCast and claiming org.freedesktop.portal.Desktop).
        // Die automatically when dbus-daemon exits and detach from CTest's
        // stdout/stderr pipes so CTest never blocks waiting for pipe EOF.
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        alarm(15);
        int devNull = open("/dev/null", O_RDWR);
        if (devNull >= 0) {
            dup2(devNull, STDIN_FILENO);
            dup2(devNull, STDOUT_FILENO);
            dup2(devNull, STDERR_FILENO);
            if (devNull > 2) close(devNull);
        }
        if (const char *starter = std::getenv("DBUS_STARTER_ADDRESS"); starter && *starter) {
            setenv("DBUS_SESSION_BUS_ADDRESS", starter, 1);
        }
        int bootDelayMs = std::atoi(argv[2]);
        if (bootDelayMs > 0) {
            usleep(static_cast<useconds_t>(bootDelayMs) * 1000u);
        }
        int readyNull = open("/dev/null", O_WRONLY);
        return runMockPortal(4, readyNull >= 0 ? readyNull : 2, 0);
    }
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
    char tmpl[] = "/tmp/ecef-portal-test-XXXXXX";
    char *tmp = mkdtemp(tmpl);
    CHECK(tmp != nullptr);
    TempDirGuard dirGuard{tmp};

    setenv("XDG_RUNTIME_DIR", tmp, 1);
    unsetenv("DBUS_SESSION_BUS_ADDRESS");
    // Prevent GLib from falling back to X11 D-Bus autolaunch when DISPLAY is
    // inherited from the test runner environment.
    unsetenv("DISPLAY");
    CHECK(!ecef::isScreenCastPortalAvailable());

    setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/ecef-test-dbus-sock", 1);
    CHECK(!ecef::isScreenCastPortalAvailable());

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
            prctl(PR_SET_PDEATHSIG, SIGTERM);
            unsetenv("LD_PRELOAD");
            close(pipefd[0]);
            dup2(pipefd[1], STDOUT_FILENO);
            close(pipefd[1]);
            int devNull = open("/dev/null", O_WRONLY);
            if (devNull >= 0) {
                dup2(devNull, STDERR_FILENO);
                if (devNull > 2) close(devNull);
            }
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
        CHECK(!ecef::isScreenCastPortalAvailable());

        // Portal bus name owned WITHOUT ScreenCast interface -> refused + diagnostic detail + hint.
        {
            ChildGuard noScPortal = spawnMockPortal(addr.c_str(), -1);
            auto res = ecef::probeScreenCastPortal();
            CHECK(!res.available);
            CHECK(!res.detail.empty());
            std::string fakePortalDir = std::string(tmp) + "/portals";
            std::filesystem::create_directories(fakePortalDir);
            std::FILE *gpf = std::fopen((fakePortalDir + "/gnome.portal").c_str(), "w");
            CHECK(gpf != nullptr);
            std::fputs("[portal]\n", gpf);
            std::fclose(gpf);
            const std::string gnomeHint =
                ecef::buildScreenCastMissingHint(res.detail, "GNOME", fakePortalDir.c_str(), false);
            CHECK(gnomeHint.find("systemctl --user restart xdg-desktop-portal-gnome xdg-desktop-portal") != std::string::npos);
            const std::string ewmHint =
                ecef::buildScreenCastMissingHint(res.detail, "ewm", fakePortalDir.c_str(), true);
            CHECK(ewmHint.find("ewm-session") != std::string::npos);
            CHECK(ewmHint.find("ewm-portals.conf") != std::string::npos);
            const std::string ewmGnomeHint =
                ecef::buildScreenCastMissingHint(res.detail, "ewm:GNOME", fakePortalDir.c_str(), true);
            CHECK(ewmGnomeHint.find("ewm-session") != std::string::npos);
            const std::string waylandFallbackHint =
                ecef::buildScreenCastMissingHint(res.detail, "", fakePortalDir.c_str(), true);
            CHECK(waylandFallbackHint.find("ewm-session") != std::string::npos);
            const std::string genericHint =
                ecef::buildScreenCastMissingHint(res.detail, "sway", fakePortalDir.c_str(), false);
            CHECK(genericHint.find("Install or enable a portal backend with ScreenCast") != std::string::npos);
        }

        // ScreenCast interface exported with version 0 -> refused.
        {
            ChildGuard zeroVerPortal = spawnMockPortal(addr.c_str(), 0);
            auto res = ecef::probeScreenCastPortal();
            CHECK(!res.available);
            CHECK(!res.detail.empty());
        }

        // ScreenCast interface exported with version >= 1 -> available.
        {
            ChildGuard validPortal = spawnMockPortal(addr.c_str(), 4);
            auto res = ecef::probeScreenCastPortal();
            CHECK(res.available);
            CHECK(res.detail.find("version=4") != std::string::npos);
        }

        // Probe error / timeout exceeding timeoutMs -> fail-closed with logged detail.
        {
            ChildGuard timeoutPortal = spawnMockPortal(addr.c_str(), 4, 600);
            auto res = ecef::probeScreenCastPortal(150);
            CHECK(!res.available);
            CHECK(!res.detail.empty());
        }

        // Activatable-but-not-yet-running slow portal -> D-Bus activates within 3000 ms.
        {
            std::string svcDir = std::string(tmp) + "/services";
            std::filesystem::create_directories(svcDir);
            std::string actCfg = std::string(tmp) + "/bus-act.conf";
            std::FILE *acf = std::fopen(actCfg.c_str(), "w");
            CHECK(acf != nullptr);
            std::fprintf(acf,
                         "<!DOCTYPE busconfig PUBLIC \"-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN\"\n"
                         " \"http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd\">\n"
                         "<busconfig>\n"
                         "  <type>session</type>\n"
                         "  <listen>unix:tmpdir=%s</listen>\n"
                         "  <servicedir>%s</servicedir>\n"
                         "  <policy context=\"default\">\n"
                         "    <allow send_destination=\"*\"/>\n"
                         "    <allow eavesdrop=\"true\"/>\n"
                         "    <allow own=\"*\"/>\n"
                         "    <allow user=\"*\"/>\n"
                         "  </policy>\n"
                         "</busconfig>\n",
                         tmp, svcDir.c_str());
            std::fclose(acf);

            char selfExe[1024] = {};
            ssize_t elen = readlink("/proc/self/exe", selfExe, sizeof(selfExe) - 1);
            CHECK(elen > 0);
            selfExe[elen] = '\0';

            std::string svcFile = svcDir + "/org.freedesktop.portal.Desktop.service";
            std::FILE *sf = std::fopen(svcFile.c_str(), "w");
            CHECK(sf != nullptr);
            std::fprintf(sf,
                         "[D-BUS Service]\n"
                         "Name=org.freedesktop.portal.Desktop\n"
                         "Exec=%s --activatable-portal 200\n",
                         selfExe);
            std::fclose(sf);

            int apipe[2];
            CHECK(pipe(apipe) == 0);
            pid_t apid = fork();
            CHECK(apid >= 0);
            if (apid == 0) {
                prctl(PR_SET_PDEATHSIG, SIGTERM);
                unsetenv("LD_PRELOAD");
                unsetenv("DBUS_SESSION_BUS_ADDRESS");
                close(apipe[0]);
                dup2(apipe[1], STDOUT_FILENO);
                close(apipe[1]);
                int devNull = open("/dev/null", O_WRONLY);
                if (devNull >= 0) {
                    dup2(devNull, STDERR_FILENO);
                    if (devNull > 2) close(devNull);
                }
                execl("/usr/bin/dbus-daemon", "dbus-daemon",
                      "--config-file", actCfg.c_str(),
                      "--nofork", "--nopidfile", "--print-address=1",
                      nullptr);
                _exit(127);
            }
            close(apipe[1]);
            ChildGuard actBus{apid};

            std::string actAddr;
            char abuf[256];
            ssize_t an = 0;
            while ((an = read(apipe[0], abuf, sizeof(abuf))) > 0) {
                actAddr.append(abuf, static_cast<size_t>(an));
                if (actAddr.find('\n') != std::string::npos) break;
            }
            close(apipe[0]);
            while (!actAddr.empty() && (actAddr.back() == '\n' || actAddr.back() == '\r')) {
                actAddr.pop_back();
            }
            CHECK(!actAddr.empty());

            setenv("DBUS_SESSION_BUS_ADDRESS", actAddr.c_str(), 1);
            auto res = ecef::probeScreenCastPortal(3000);
            CHECK(res.available);
        }
    }

    std::printf("ecef-desktop-portal-test: PASS\n");
    return 0;
}
