// SPDX-License-Identifier: GPL-3.0-or-later
#include "chromium_flags.h"

#include <cstdio>
#include <cstdlib>
#include <string>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::exit(1); \
    } \
} while (0)

static bool hasSwitch(const std::vector<std::pair<std::string, std::string>> &sw,
                      const std::string &name,
                      const std::string &val = "")
{
    for (const auto &kv : sw) {
        if (kv.first == name && kv.second == val) return true;
    }
    return false;
}

int main()
{
    {
        ecef::ChromiumFlagOptions o;
        auto sw = ecef::defaultChromiumSwitches(o);
        CHECK(hasSwitch(sw, "disable-software-rasterizer"));
        CHECK(hasSwitch(sw, "site-per-process"));
        CHECK(hasSwitch(sw, "disable-component-update"));
        CHECK(hasSwitch(sw, "disable-sync"));
        CHECK(!hasSwitch(sw, "disable-smooth-scrolling"));
        CHECK(hasSwitch(sw, "disable-accelerated-video-decode"));
        CHECK(hasSwitch(sw, "disable-default-apps"));
        CHECK(hasSwitch(sw, "disable-domain-reliability"));
        CHECK(hasSwitch(sw, "no-pings"));
        CHECK(hasSwitch(sw, "disable-features",
                        "SuppressFullscreenFromUnfocusedView,"
                        "MediaRouter,OptimizationHints,Translate,"
                        "EnableOopPrintDrivers,AcceleratedVideoDecodeLinuxGL"));
        CHECK(hasSwitch(sw, "ozone-platform", "x11"));
        CHECK(hasSwitch(sw, "password-store", "basic"));
        CHECK(!hasSwitch(sw, "autoplay-policy", "no-user-gesture-required"));
        CHECK(ecef::formatChromiumSwitches(sw).find("enable-features") == std::string::npos);
        CHECK(ecef::formatChromiumSwitches(sw).find("MemoryPurgeInBackground") == std::string::npos);
    }
    {
        ecef::ChromiumFlagOptions o;
        o.wayland = true;
        o.hwVideoDecode = true;
        auto sw = ecef::defaultChromiumSwitches(o);
        CHECK(!hasSwitch(sw, "disable-accelerated-video-decode"));
        CHECK(hasSwitch(sw, "disable-features",
                        "SuppressFullscreenFromUnfocusedView,"
                        "MediaRouter,OptimizationHints,Translate,EnableOopPrintDrivers,"
                        "SubmitEmptyVideoFrameWhenPageHidden"));
        CHECK(hasSwitch(sw, "ozone-platform", "wayland"));
        CHECK(hasSwitch(sw, "class", "org.gnu.emacs.ecef"));
        CHECK(hasSwitch(sw, "enable-wayland-ime"));
        CHECK(hasSwitch(sw, "enable-features",
                        "CDPScreenshotNewSurface,WaylandWindowOcclusion,AcceleratedVideoDecodeLinuxGL"));
    }
    {
        char arg0[] = "ecef-host";
        char arg1[] = "--hw-video-decode";
        char *argv[] = {arg0, arg1};
        CHECK(ecef::hwVideoDecodeRequested(2, argv, nullptr));
        CHECK(!ecef::hwVideoDecodeRequested(1, argv, nullptr));
        CHECK(ecef::hwVideoDecodeRequested(1, argv, "1"));
        CHECK(!ecef::hwVideoDecodeRequested(1, argv, "0"));
    }
    {
        char arg0[] = "ecef-host";
        char argOn[] = "--pdf-viewer";
        char argOff[] = "--no-pdf-viewer";
        char *argvNone[] = {arg0};
        char *argvOff[] = {arg0, argOff};
        char *argvOn[] = {arg0, argOn};
        char *argvBoth[] = {arg0, argOff, argOn};
        CHECK(ecef::pdfViewerRequested(1, argvNone, nullptr));
        CHECK(ecef::pdfViewerRequested(1, argvNone, "1"));
        CHECK(!ecef::pdfViewerRequested(1, argvNone, "0"));
        CHECK(!ecef::pdfViewerRequested(2, argvOff, nullptr));
        CHECK(!ecef::pdfViewerRequested(2, argvOff, "1"));
        CHECK(ecef::pdfViewerRequested(2, argvOn, "0"));
        CHECK(ecef::pdfViewerRequested(3, argvBoth, "0"));
    }
    {
        CHECK(ecef::mergeFeatureList("LensOverlay,Foo", "Foo,Bar") == "LensOverlay,Foo,Bar");
        CHECK(ecef::mergeFeatureList("", "A,B") == "A,B");
        CHECK(ecef::mergeFeatureList("A,B", "") == "A,B");
    }
    {
        char arg0[] = "ecef-host";
        char argGeo[] = "--enable-geolocation";
        char *argvNone[] = {arg0};
        char *argvGeo[] = {arg0, argGeo};
        CHECK(!ecef::geolocationRequested(1, argvNone, nullptr));
        CHECK(!ecef::geolocationRequested(1, argvNone, "0"));
        CHECK(ecef::geolocationRequested(1, argvNone, "1"));
        CHECK(ecef::geolocationRequested(2, argvGeo, nullptr));
        CHECK(ecef::geolocationRequested(2, argvGeo, "0"));
    }
    {
        char arg0[] = "ecef-host";
        char argPersist[] = "--persist-session-cookies";
        char *argvNone[] = {arg0};
        char *argvPersist[] = {arg0, argPersist};
        CHECK(!ecef::persistSessionCookiesRequested(1, argvNone, nullptr));
        CHECK(!ecef::persistSessionCookiesRequested(1, argvNone, "0"));
        CHECK(ecef::persistSessionCookiesRequested(1, argvNone, "1"));
        CHECK(ecef::persistSessionCookiesRequested(2, argvPersist, nullptr));
    }
    {
        char arg0[] = "ecef-host";
        char argSp[] = "--remote-debugging-port";
        char argVal[] = "9222";
        char argEq[] = "--remote-debugging-port=9333";
        char argBad[] = "--remote-debugging-port=99999";
        char *argvNone[] = {arg0};
        char *argvSp[] = {arg0, argSp, argVal};
        char *argvEq[] = {arg0, argEq};
        char *argvBad[] = {arg0, argBad};
        CHECK(ecef::parseRemoteDebuggingPort(1, argvNone) == 0);
        CHECK(ecef::parseRemoteDebuggingPort(3, argvSp) == 9222);
        CHECK(ecef::parseRemoteDebuggingPort(2, argvEq) == 9333);
        CHECK(ecef::parseRemoteDebuggingPort(2, argvBad) == 0);
    }
    {
        unsetenv("ECEF_TEST_EXTRA_A");
        unsetenv("ECEF_TEST_EXTRA_B");
        CHECK(!ecef::applyEnvAssignment(nullptr));
        CHECK(!ecef::applyEnvAssignment(""));
        CHECK(!ecef::applyEnvAssignment("NOEQUALS"));
        CHECK(!ecef::applyEnvAssignment("=emptykey"));

        char arg0[] = "ecef-host";
        char arg1[] = "--env";
        char arg2[] = "ECEF_TEST_EXTRA_A=@im=fcitx";
        char arg3[] = "--env=ECEF_TEST_EXTRA_B=fcitx";
        char arg4[] = "--env=ECEF_TEST_EXTRA_EMPTY=";
        char *argv[] = {arg0, arg1, arg2, arg3, arg4};
        ecef::applyEnvArgs(5, argv);
        const char *va = std::getenv("ECEF_TEST_EXTRA_A");
        const char *vb = std::getenv("ECEF_TEST_EXTRA_B");
        const char *vc = std::getenv("ECEF_TEST_EXTRA_EMPTY");
        CHECK(va && std::string(va) == "@im=fcitx");
        CHECK(vb && std::string(vb) == "fcitx");
        CHECK(vc && std::string(vc) == "");
        unsetenv("ECEF_TEST_EXTRA_A");
        unsetenv("ECEF_TEST_EXTRA_B");
        unsetenv("ECEF_TEST_EXTRA_EMPTY");
    }
    {
        // ECEF_VAAPI_IMPLICIT_LAYOUT_ONLY decision:
        // set iff ecef-host runs Ozone/X11 (Xorg or Xwayland), unset on native Wayland (--wayland).
        ecef::ChromiumFlagOptions x11Opts;
        x11Opts.wayland = false;
        CHECK(ecef::shouldUseImplicitVaapiLayout(x11Opts));
        auto swX11 = ecef::defaultChromiumSwitches(x11Opts);
        CHECK(hasSwitch(swX11, "ozone-platform", "x11"));

        ecef::ChromiumFlagOptions wlOpts;
        wlOpts.wayland = true;
        CHECK(!ecef::shouldUseImplicitVaapiLayout(wlOpts));
        auto swWl = ecef::defaultChromiumSwitches(wlOpts);
        CHECK(hasSwitch(swWl, "ozone-platform", "wayland"));
    }
    std::printf("ecef-chromium-flags-test: PASS\n");
    return 0;
}
