// SPDX-License-Identifier: GPL-3.0-or-later
#include "chromium_flags.h"
#include "ecef_proto.h"
#include "host.h"
#include "hostlog.h"
#include "widevine.h"
#include "x11_embed.h"

#include "include/cef_app.h"
#include "include/cef_command_line.h"
#include "include/cef_version.h"

#include <cerrno>
#include <climits>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sched.h>
#include <string>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

#ifndef ECEF_VERSION_STR
#define ECEF_VERSION_STR "1.2.0"
#endif
#ifndef ECEF_CEF_BUILD_ID
#define ECEF_CEF_BUILD_ID "unknown"
#endif
#ifndef ECEF_PATCH_SET
#define ECEF_PATCH_SET "unknown"
#endif

namespace {

bool readManifestField(const std::string &path, const std::string &key, std::string &out)
{
    std::ifstream f(path);
    if (!f.is_open()) return false;
    const std::string prefix = key + ":";
    std::string line;
    while (std::getline(f, line)) {
        if (line.compare(0, prefix.size(), prefix) == 0) {
            size_t pos = prefix.size();
            while (pos < line.size() && (line[pos] == ' ' || line[pos] == '\t')) ++pos;
            size_t end = line.size();
            while (end > pos && (line[end - 1] == '\r' || line[end - 1] == ' ' || line[end - 1] == '\t')) --end;
            if (end > pos) {
                out = line.substr(pos, end - pos);
                return true;
            }
        }
    }
    return false;
}

void printVersion(const std::string &dir)
{
    std::string version = ECEF_VERSION_STR;
    std::string patchSet = ECEF_PATCH_SET;
    std::string buildId = ECEF_CEF_BUILD_ID;

    std::vector<std::string> manifestPaths = {
        dir + "/BUILD-MANIFEST",
        dir + "/../../BUILD-MANIFEST",
    };
    if (const char *cefRoot = std::getenv("CEF_ROOT"); cefRoot && *cefRoot) {
        manifestPaths.push_back(std::string(cefRoot) + "/../BUILD-MANIFEST");
    }
    for (const auto &mp : manifestPaths) {
        std::string val;
        if ((patchSet.empty() || patchSet == "unknown") &&
            readManifestField(mp, "patch_set_sha256_16", val)) {
            patchSet = val;
        }
        if ((buildId.empty() || buildId == "unknown") &&
            readManifestField(mp, "build_id", val)) {
            buildId = val;
        }
        if (!patchSet.empty() && patchSet != "unknown" &&
            !buildId.empty() && buildId != "unknown") {
            break;
        }
    }

    std::printf("ecef %s (CEF %s, Chromium %d.%d.%d.%d, patch_set=%s, build_id=%s)\n",
                version.c_str(), CEF_VERSION,
                CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR,
                CHROME_VERSION_BUILD, CHROME_VERSION_PATCH,
                patchSet.c_str(), buildId.c_str());
}

bool canUseUserNamespaceSandbox()
{
    pid_t pid = fork();
    if (pid < 0) return false;
    if (pid == 0) {
        int rc = unshare(CLONE_NEWUSER);
        _exit(rc == 0 ? 0 : 1);
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

bool hasSuidSandboxHelper(const std::string &dir)
{
    std::string p = dir + "/chrome-sandbox";
    struct stat st{};
    if (stat(p.c_str(), &st) != 0) return false;
    return S_ISREG(st.st_mode) &&
           st.st_uid == 0 &&
           (st.st_mode & 04755) == 04755 &&
           access(p.c_str(), X_OK) == 0;
}

bool isProfileLockedByLiveHost(const std::string &dir, pid_t *ownerPidOut)
{
    if (ownerPidOut) *ownerPidOut = 0;
    std::string lockPath = dir + "/SingletonLock";
    char target[PATH_MAX];
    ssize_t n = readlink(lockPath.c_str(), target, sizeof(target) - 1);
    if (n <= 0) return false;
    target[n] = '\0';
    std::string linkStr(target, static_cast<size_t>(n));
    size_t dash = linkStr.rfind('-');
    if (dash == std::string::npos || dash + 1 >= linkStr.size()) return false;

    std::string lockHost = linkStr.substr(0, dash);
    char *endp = nullptr;
    long pidVal = std::strtol(linkStr.c_str() + dash + 1, &endp, 10);
    if (!endp || *endp != '\0' || pidVal <= 1) return false;
    pid_t pid = static_cast<pid_t>(pidVal);
    if (ownerPidOut) *ownerPidOut = pid;

    char localHost[256] = {};
    if (gethostname(localHost, sizeof(localHost) - 1) == 0) {
        localHost[sizeof(localHost) - 1] = '\0';
        if (!lockHost.empty() && lockHost != localHost) {
            return true;
        }
    }

    if (pid == getpid()) return false;
    if (kill(pid, 0) != 0 && errno != EPERM) {
        return false;
    }
    std::ifstream cmdf("/proc/" + std::to_string(pid) + "/cmdline", std::ios::binary);
    if (!cmdf) {
        // Process exists (e.g. different UID/restricted /proc); treat as locked.
        return true;
    }
    std::string cmd((std::istreambuf_iterator<char>(cmdf)), std::istreambuf_iterator<char>());
    return cmd.find("ecef-host") != std::string::npos;
}

std::string createEphemeralProfileDir(const std::string &baseDir)
{
    namespace fs = std::filesystem;
    std::vector<std::string> parents;
    if (!baseDir.empty()) {
        std::error_code ec;
        fs::path p = fs::path(baseDir).parent_path();
        if (!p.empty()) {
            fs::create_directories(p, ec);
            if (!ec) parents.push_back(p.string());
        }
    }
    if (const char *tmp = std::getenv("TMPDIR"); tmp && *tmp) {
        parents.push_back(tmp);
    }
    parents.push_back("/tmp");

    for (const std::string &parent : parents) {
        std::string tmpl = parent + "/ecef-session-XXXXXX";
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        if (char *created = mkdtemp(buf.data())) {
            return std::string(created);
        }
    }
    return {};
}

struct EphemeralDirGuard {
    std::string path;
    ~EphemeralDirGuard() {
        if (!path.empty()) {
            std::error_code ec;
            std::filesystem::remove_all(path, ec);
        }
    }
};

std::string exeDir()
{
    char buf[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", buf, sizeof(buf) - 1);
    if (n <= 0) return ".";
    buf[n] = '\0';
    std::string s(buf);
    size_t slash = s.rfind('/');
    return (slash == std::string::npos) ? "." : s.substr(0, slash);
}

class BrowserApp : public CefApp, public CefBrowserProcessHandler {
public:
    explicit BrowserApp(std::vector<std::pair<std::string, std::string>> switches)
        : switches_(std::move(switches))
    {
    }

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

    void OnBeforeCommandLineProcessing(const CefString & /*process_type*/,
                                       CefRefPtr<CefCommandLine> command_line) override
    {
        for (const auto &kv : switches_) {
            if (kv.second.empty()) {
                command_line->AppendSwitch(kv.first);
            } else if ((kv.first == "enable-features" || kv.first == "disable-features") &&
                       command_line->HasSwitch(kv.first)) {
                // Preserve comma-separated features already populated by CEF
                // (ChromeMainDelegateCef::BasicStartupComplete).
                std::string merged = ecef::mergeFeatureList(
                    command_line->GetSwitchValue(kv.first).ToString(), kv.second);
                command_line->AppendSwitchWithValue(kv.first, merged);
            } else {
                command_line->AppendSwitchWithValue(kv.first, kv.second);
            }
        }
    }

private:
    std::vector<std::pair<std::string, std::string>> switches_;
    IMPLEMENT_REFCOUNTING(BrowserApp);
};

} // namespace

int main(int argc, char **argv)
{
    int ipcFd = 3;
    pid_t expectedPpid = 0;
    bool debug = false;
    bool wayland = false;
    bool allowNoSandbox = false;
    std::string logFile;
    std::string profileDir;
    std::string widevineCdmArg;

    // Apply --env=KEY=VALUE before reading any ECEF_*/XMODIFIERS/XDG_* env vars.
    ecef::applyEnvArgs(argc, argv);

    if (const char *envNoSb = std::getenv("ECEF_ALLOW_NO_SANDBOX")) {
        if (std::strcmp(envNoSb, "1") == 0) allowNoSandbox = true;
    }
    if (const char *envProf = std::getenv("ECEF_PROFILE_DIR")) {
        if (*envProf) profileDir = envProf;
    }

    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--version") == 0 || std::strcmp(argv[i], "-V") == 0) {
            printVersion(exeDir());
            return 0;
        }
        auto parseLongArg = [](const char *s, long fallback) -> long {
            if (!s || !*s) return fallback;
            char *end = nullptr;
            errno = 0;
            long v = std::strtol(s, &end, 10);
            if (errno != 0 || end == s || *end != '\0') return fallback;
            return v;
        };
        if (std::strcmp(argv[i], "--fd") == 0 && i + 1 < argc) {
            ipcFd = static_cast<int>(parseLongArg(argv[++i], -1));
        } else if (std::strncmp(argv[i], "--fd=", 5) == 0) {
            ipcFd = static_cast<int>(parseLongArg(argv[i] + 5, -1));
        } else if (std::strcmp(argv[i], "--ppid") == 0 && i + 1 < argc) {
            expectedPpid = static_cast<pid_t>(parseLongArg(argv[++i], 0));
        } else if (std::strncmp(argv[i], "--ppid=", 7) == 0) {
            expectedPpid = static_cast<pid_t>(parseLongArg(argv[i] + 7, 0));
        } else if (std::strcmp(argv[i], "--debug") == 0) {
            debug = true;
        } else if (std::strcmp(argv[i], "--wayland") == 0) {
            wayland = true;
        } else if (std::strcmp(argv[i], "--allow-no-sandbox") == 0) {
            allowNoSandbox = true;
        } else if (std::strcmp(argv[i], "--log-file") == 0 && i + 1 < argc) {
            logFile = argv[++i];
        } else if (std::strncmp(argv[i], "--log-file=", 11) == 0) {
            logFile = argv[i] + 11;
        } else if (std::strcmp(argv[i], "--profile-dir") == 0 && i + 1 < argc) {
            profileDir = argv[++i];
        } else if (std::strncmp(argv[i], "--profile-dir=", 14) == 0) {
            profileDir = argv[i] + 14;
        } else if (std::strcmp(argv[i], ecef::kWidevineCdmPathArg) == 0 && i + 1 < argc) {
            widevineCdmArg = argv[++i];
        } else if (std::strncmp(argv[i], "--widevine-cdm-path=", 20) == 0) {
            widevineCdmArg = argv[i] + 20;
        }
    }

    if (!logFile.empty()) {
        ecef::redirectStderrToLog(logFile, ecef::kHostLogMaxBytes);
        setenv("ECEF_HOST_LOG_FILE", logFile.c_str(), 1);
    }

    if (expectedPpid > 0) {
        prctl(PR_SET_PDEATHSIG, SIGTERM);
        if (getppid() != expectedPpid) {
            return 0;
        }
    }

    std::signal(SIGPIPE, SIG_IGN);

    struct rlimit nofile{};
    if (getrlimit(RLIMIT_NOFILE, &nofile) == 0 && nofile.rlim_cur < nofile.rlim_max) {
        nofile.rlim_cur = nofile.rlim_max;
        setrlimit(RLIMIT_NOFILE, &nofile);
        getrlimit(RLIMIT_NOFILE, &nofile);
    }

    const bool hwVideoDecode =
        ecef::hwVideoDecodeRequested(argc, argv, std::getenv(ecef::kHwVideoDecodeEnv));
    const bool pdfViewer =
        ecef::pdfViewerRequested(argc, argv, std::getenv(ecef::kPdfViewerEnv));
    const bool enableGeolocation =
        ecef::geolocationRequested(argc, argv, std::getenv(ecef::kEnableGeolocationEnv));
    const bool persistSessionCookies =
        ecef::persistSessionCookiesRequested(argc, argv, std::getenv(ecef::kPersistSessionCookiesEnv));
    const int remoteDebuggingPort = ecef::parseRemoteDebuggingPort(argc, argv);

    if (!wayland) {
        // WHY: Keep GTK/GDK strictly on X11 (for GtkIMContext and file dialogs)
        // while leaving WAYLAND_DISPLAY intact so Chromium WebRTC detects
        // Wayland sessions (XDG_SESSION_TYPE=wayland) and routes getDisplayMedia
        // through PipeWire / xdg-desktop-portal on GNOME Wayland + Xwayland.
        setenv("GDK_BACKEND", "x11", 1);
        // Infer GTK_IM_MODULE from XMODIFIERS when unset so Chromium's GtkIMContext
        // uses fcitx5/ibus over D-Bus (supporting cursor spot updates and daemon
        // restarts cleanly), while preserving XIM when XMODIFIERS names another IM.
        if (!std::getenv("GTK_IM_MODULE")) {
            if (const char *xmod = std::getenv("XMODIFIERS")) {
                if (std::strstr(xmod, "fcitx")) {
                    setenv("GTK_IM_MODULE", "fcitx", 0);
                } else if (std::strstr(xmod, "ibus")) {
                    setenv("GTK_IM_MODULE", "ibus", 0);
                }
            }
        }
    }

    // GPU-only product policy: refuse explicit software GL overrides and
    // notify Emacs via ECEF_EVT_GPU_FAILED before exiting so Lisp surfaces
    // an immediate user-error without a restart loop.
    const char *swGl = std::getenv("LIBGL_ALWAYS_SOFTWARE");
    const char *gal = std::getenv("GALLIUM_DRIVER");
    if ((swGl && std::strcmp(swGl, "1") == 0) ||
        (gal && (std::strcmp(gal, "llvmpipe") == 0 || std::strcmp(gal, "softpipe") == 0))) {
        std::fprintf(stderr,
                     "ecef-host: ERROR: software OpenGL rendering requested "
                     "(LIBGL_ALWAYS_SOFTWARE/GALLIUM_DRIVER); ecef requires hardware GPU acceleration.\n");
        if (ipcFd >= 0) {
            EcefChan ch{};
            ecef_chan_init(&ch, ipcFd, ECEF_CHAN_MAX_OUT);
            const char *payload =
                "{\"reason\":\"software OpenGL renderer (llvmpipe/softpipe) refused\"}";
            ecef_chan_queue(&ch, ECEF_EVT_GPU_FAILED, ECEF_FLAG_ESSENTIAL, 0, 0,
                            payload, std::strlen(payload));
            ecef_chan_flush(&ch);
            // Leave fd open until exit so kernel delivers bytes cleanly.
            ch.fd = -1;
            ecef_chan_close(&ch);
        }
        return 1;
    }

    const std::string dir = exeDir();

    // Enforce Chromium sandbox by default (unprivileged user namespaces +
    // seccomp-bpf, falling back to SUID chrome-sandbox if installed).
    // Refuse to run unsandboxed unless explicitly opted out via
    // --allow-no-sandbox / ECEF_ALLOW_NO_SANDBOX=1.
    bool useNoSandbox = false;
    if (allowNoSandbox) {
        useNoSandbox = true;
        std::fprintf(stderr,
                     "ecef-host: WARNING: running WITHOUT Chromium sandbox "
                     "(--allow-no-sandbox / ECEF_ALLOW_NO_SANDBOX=1). "
                     "Web renderers are NOT isolated!\n");
    } else if (!canUseUserNamespaceSandbox() && !hasSuidSandboxHelper(dir)) {
        std::fprintf(stderr,
                     "ecef-host: ERROR: Chromium sandbox is unavailable "
                     "(unprivileged user namespaces are blocked and no SUID "
                     "chrome-sandbox helper is installed at %s/chrome-sandbox).\n"
                     "On Ubuntu 24.04+, AppArmor restricts unprivileged userns by default; "
                     "either add an AppArmor profile for ecef-host/ecef-helper, enable "
                     "unprivileged userns, or install SUID chrome-sandbox (root:root 4755).\n"
                     "Refusing to start unsandboxed (set `ecef-allow-no-sandbox' / "
                     "--allow-no-sandbox to opt out insecurely).\n",
                     dir.c_str());
        return 1;
    }

    // Strip ecef-host-only flags before handing argv to CEF.
    std::vector<char *> cefArgv;
    cefArgv.reserve(static_cast<size_t>(argc));
    for (int i = 0; i < argc; ++i) {
        if (i > 0) {
            if ((std::strcmp(argv[i], "--fd") == 0 ||
                 std::strcmp(argv[i], "--ppid") == 0 ||
                 std::strcmp(argv[i], "--log-file") == 0 ||
                 std::strcmp(argv[i], "--profile-dir") == 0 ||
                 std::strcmp(argv[i], "--env") == 0 ||
                 std::strcmp(argv[i], ecef::kRemoteDebuggingPortArg) == 0 ||
                 std::strcmp(argv[i], ecef::kWidevineCdmPathArg) == 0) &&
                i + 1 < argc) {
                ++i;
                continue;
            }
            if (std::strncmp(argv[i], "--fd=", 5) == 0 ||
                std::strncmp(argv[i], "--ppid=", 7) == 0 ||
                std::strcmp(argv[i], "--debug") == 0 ||
                std::strcmp(argv[i], "--wayland") == 0 ||
                std::strcmp(argv[i], ecef::kHwVideoDecodeArg) == 0 ||
                std::strcmp(argv[i], ecef::kPdfViewerArg) == 0 ||
                std::strcmp(argv[i], ecef::kNoPdfViewerArg) == 0 ||
                std::strcmp(argv[i], ecef::kEnableGeolocationArg) == 0 ||
                std::strcmp(argv[i], ecef::kPersistSessionCookiesArg) == 0 ||
                std::strcmp(argv[i], "--allow-no-sandbox") == 0 ||
                std::strncmp(argv[i], "--env=", 6) == 0 ||
                std::strncmp(argv[i], "--log-file=", 11) == 0 ||
                std::strncmp(argv[i], "--profile-dir=", 14) == 0 ||
                std::strncmp(argv[i], "--remote-debugging-port=", 24) == 0 ||
                std::strncmp(argv[i], "--widevine-cdm-path=", 20) == 0) {
                continue;
            }
        }
        cefArgv.push_back(argv[i]);
    }
    ecef::ChromiumFlagOptions flagOpts;
    flagOpts.wayland = wayland;
    flagOpts.hwVideoDecode = hwVideoDecode;
    if (ecef::shouldUseImplicitVaapiLayout(flagOpts)) {
        // WHY: Signal X11/Xwayland mode to Chromium's VA-API DRI3 1.2 modifier
        // ladder (ADR-020). On DRI3 >= 1.2 servers Chromium uses native tiled
        // VPP surfaces + PixmapFromBuffers; on DRI3 < 1.2 or explicit
        // ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY=1 it falls back to ADR-019 LINEAR.
        setenv("ECEF_VAAPI_X11_SESSION", "1", 0);
    } else {
        // WHY: On native Wayland (--wayland, pwayl/pgtk + EWM), DMA-BUFs carry
        // explicit DRM format modifiers end-to-end; never inherit an X11 override.
        unsetenv("ECEF_VAAPI_X11_SESSION");
        unsetenv("ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY");
    }
    const char *extraFlags = std::getenv("ECEF_CHROMIUM_FLAGS");
    const auto chromiumSwitches = ecef::mergeChromiumSwitches(flagOpts, extraFlags);
    bool hwAccel = true;
    for (const auto &kv : chromiumSwitches) {
        if (kv.first == "disable-gpu") {
            hwAccel = false;
            break;
        }
    }

    CefMainArgs mainArgs(static_cast<int>(cefArgv.size()), cefArgv.data());
    CefRefPtr<BrowserApp> app = new BrowserApp(chromiumSwitches);

    CefSettings settings;
    settings.no_sandbox = useNoSandbox;
    settings.windowless_rendering_enabled = false;
    settings.log_severity = debug ? LOGSEVERITY_INFO : LOGSEVERITY_WARNING;
    if (remoteDebuggingPort > 0) {
        settings.remote_debugging_port = remoteDebuggingPort;
    }
    if (persistSessionCookies) {
        settings.persist_session_cookies = 1;
    }
    CefString(&settings.browser_subprocess_path) = dir + "/ecef-helper";
    CefString(&settings.resources_dir_path) = dir;
    CefString(&settings.locales_dir_path) = dir + "/locales";

    std::string cacheBase = profileDir;
    if (cacheBase.empty()) {
        const char *xdgCache = std::getenv("XDG_CACHE_HOME");
        const char *home = std::getenv("HOME");
        if (xdgCache && *xdgCache) {
            cacheBase = std::string(xdgCache) + "/ecef/cef-profile";
        } else if (home && *home) {
            cacheBase = std::string(home) + "/.cache/ecef/cef-profile";
        }
    }
    EphemeralDirGuard ephemeralProfile;
    if (!cacheBase.empty()) {
        pid_t lockPid = 0;
        if (isProfileLockedByLiveHost(cacheBase, &lockPid)) {
            std::string fallback = createEphemeralProfileDir(cacheBase);
            if (!fallback.empty()) {
                std::fprintf(stderr,
                             "ecef-host: profile '%s' is locked by active ecef-host (pid=%ld); "
                             "falling back to ephemeral session profile '%s'\n",
                             cacheBase.c_str(), static_cast<long>(lockPid), fallback.c_str());
                ephemeralProfile.path = fallback;
                cacheBase = fallback;
            } else {
                std::fprintf(stderr,
                             "ecef-host: WARNING: profile '%s' is locked by active ecef-host (pid=%ld) "
                             "and ephemeral fallback directory creation failed\n",
                             cacheBase.c_str(), static_cast<long>(lockPid));
            }
        }
        CefString(&settings.root_cache_path) = cacheBase;
        CefString(&settings.cache_path) = cacheBase;
    }

    const std::string widevineCdmDir =
        ecef::detectWidevineCdmDir(dir, widevineCdmArg, std::getenv(ecef::kWidevineCdmPathEnv));
    const std::string widevineVersion = ecef::readWidevineVersion(widevineCdmDir);
    if (!widevineCdmArg.empty() && widevineCdmArg != "auto" &&
        !ecef::isWidevineDisabledToken(widevineCdmArg) && widevineCdmDir.empty()) {
        std::fprintf(stderr,
                     "ecef-host: WARNING: --widevine-cdm-path '%s' is not a valid WidevineCdm "
                     "directory (expected manifest.json and %s)\n",
                     widevineCdmArg.c_str(), ecef::widevinePlatformSubdir());
    }
    if (!cacheBase.empty()) {
        if (!ecef::prepareWidevineHintFile(cacheBase, widevineCdmDir) && !widevineCdmDir.empty()) {
            std::fprintf(stderr,
                         "ecef-host: WARNING: failed to write Widevine CDM hint file under '%s'\n",
                         cacheBase.c_str());
        }
    }

    // WHY: XSETTINGS daemons that publish both Gdk/WindowScalingFactor=N and
    // pre-scaled Xft/DPI=96*N*1024 without Gdk/UnscaledDPI cause GTK3/Chromium
    // (GtkUi::GetDisplayConfig) to multiply monitor_scale * font_scale = N*N
    // (e.g. 4.0 at 2x).  That double-divides Aura's DIP bounds (window.outerWidth,
    // window.screen, WebContents::GetSize) and trips Chromium's 400x300
    // file-chooser minimum window-size guard.  Pinning GDK_SCALE=1 when
    // Gdk/UnscaledDPI is absent keeps monitor_scale=1 while letting Chromium
    // track live Xft/DPI changes directly.
    if (!wayland && !std::getenv("GDK_SCALE") && !std::getenv("GDK_DPI_SCALE")) {
        const ecef::XSettingsScale xs = ecef::X11Embed::probeXSettingsScale();
        if (xs.gdkScale > 0 && xs.xftDpiScale > 0.05 && !xs.hasUnscaledDpi) {
            setenv("GDK_SCALE", "1", 0);
        }
    }

    if (!CefInitialize(mainArgs, settings, app, nullptr)) {
        std::fprintf(stderr, "ecef-host: CefInitialize failed\n");
        return 1;
    }

    if (debug) {
        std::fprintf(stderr,
                     "ecef-host: started pid=%ld fd=%d platform=%s nofile=%llu/%llu widevine=%s(%s)\n",
                     static_cast<long>(getpid()), ipcFd,
                     wayland ? "wayland" : "x11",
                     static_cast<unsigned long long>(nofile.rlim_cur),
                     static_cast<unsigned long long>(nofile.rlim_max),
                     widevineVersion.empty() ? "none" : widevineVersion.c_str(),
                     widevineCdmDir.empty() ? "disabled" : widevineCdmDir.c_str());
    }

    {
        ecef::Host host(ipcFd, debug, wayland, hwVideoDecode, hwAccel, pdfViewer,
                        enableGeolocation, widevineCdmDir, widevineVersion,
                        remoteDebuggingPort, persistSessionCookies);
        if (!host.start()) {
            CefShutdown();
            return 1;
        }
        ecef::Host::setCefReady(true);
        CefRunMessageLoop();
        ecef::Host::setCefReady(false);
    }

    CefShutdown();
    return 0;
}
