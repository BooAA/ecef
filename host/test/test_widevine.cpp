// SPDX-License-Identifier: GPL-3.0-or-later
#include "widevine.h"

#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <unistd.h>

namespace fs = std::filesystem;

// Not assert(): the default build type is Release (-DNDEBUG), which compiles
// assert() away, so this test passed vacuously under `make test` and never ran
// the side-effecting calls (e.g. prepareWidevineHintFile).
#define CHECK(cond) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::exit(1); \
    } \
} while (0)

static void makeFakeCdm(const fs::path &dir, const std::string &version)
{
    fs::create_directories(dir / "_platform_specific" / "linux_x64");
    {
        std::ofstream mf(dir / "manifest.json");
        mf << "{\n"
           << "  \"manifest_version\": 2,\n"
           << "  \"name\": \"WidevineCdm\",\n"
           << "  \"version\": \"" << version << "\"\n"
           << "}\n";
    }
    {
        std::ofstream so(dir / "_platform_specific" / "linux_x64" / "libwidevinecdm.so");
        so << "fake-elf";
    }
}

int main()
{
    fs::path tmp = fs::temp_directory_path() /
                   ("ecef-widevine-test-" + std::to_string(static_cast<long>(getpid())));
    fs::remove_all(tmp);
    fs::create_directories(tmp);

    // 1. Auto-detect prefers per-user XDG path over bundle-local and Chrome.
    fs::path xdgHome = tmp / "xdg-data";
    fs::path fakeHome = tmp / "home";
    fs::path xdgCdm = xdgHome / "ecef" / "WidevineCdm";
    fs::path homeCdm = fakeHome / ".local" / "share" / "ecef" / "WidevineCdm";
    fs::path exeDir = tmp / "bundle" / "build" / "host";
    fs::path localCdm = exeDir / "WidevineCdm";
    fs::path rootCdm = tmp / "bundle" / "WidevineCdm";
    makeFakeCdm(xdgCdm, "4.10.0.1");
    makeFakeCdm(homeCdm, "4.10.0.2");
    makeFakeCdm(localCdm, "4.10.1.0");
    makeFakeCdm(rootCdm, "4.10.2.0");

    std::string detected = ecef::detectWidevineCdmDir(
        exeDir.string(), "", nullptr, xdgHome.c_str(), fakeHome.c_str());
    CHECK(detected == fs::canonical(xdgCdm).string());
    CHECK(ecef::readWidevineVersion(detected) == "4.10.0.1");

    // When XDG_DATA_HOME is empty, falls back to $HOME/.local/share/ecef/WidevineCdm.
    detected = ecef::detectWidevineCdmDir(
        exeDir.string(), "", nullptr, "", fakeHome.c_str());
    CHECK(detected == fs::canonical(homeCdm).string());
    CHECK(ecef::readWidevineVersion(detected) == "4.10.0.2");

    // Without per-user CDM, falls back to bundle-local (<exeDir>/WidevineCdm).
    fs::remove_all(xdgCdm);
    detected = ecef::detectWidevineCdmDir(
        exeDir.string(), "", nullptr, xdgHome.c_str(), fakeHome.c_str());
    CHECK(detected == fs::canonical(localCdm).string());
    CHECK(ecef::readWidevineVersion(detected) == "4.10.1.0");

    // Removing <exeDir>/WidevineCdm falls back to <exeDir>/../../WidevineCdm.
    fs::remove_all(localCdm);
    detected = ecef::detectWidevineCdmDir(
        exeDir.string(), "auto", nullptr, xdgHome.c_str(), fakeHome.c_str());
    CHECK(detected == fs::canonical(rootCdm).string());
    CHECK(ecef::readWidevineVersion(detected) == "4.10.2.0");

    // 2. Explicit env / arg overrides take precedence over per-user XDG.
    makeFakeCdm(xdgCdm, "4.10.0.1");
    detected = ecef::detectWidevineCdmDir(
        exeDir.string(), "", rootCdm.c_str(), xdgHome.c_str(), fakeHome.c_str());
    CHECK(detected == fs::canonical(rootCdm).string());
    detected = ecef::detectWidevineCdmDir(
        exeDir.string(), rootCdm.string(), nullptr, xdgHome.c_str(), fakeHome.c_str());
    CHECK(detected == fs::canonical(rootCdm).string());

    // 3. Explicit disable ("none") returns empty string.
    CHECK(ecef::detectWidevineCdmDir(
               exeDir.string(), "none", nullptr, xdgHome.c_str(), fakeHome.c_str()).empty());
    CHECK(ecef::detectWidevineCdmDir(
               exeDir.string(), "", "none", xdgHome.c_str(), fakeHome.c_str()).empty());

    // 4. Explicit invalid path returns empty string (does not silently fall back).
    CHECK(ecef::detectWidevineCdmDir(
               exeDir.string(), (tmp / "missing").string(), nullptr,
               xdgHome.c_str(), fakeHome.c_str()).empty());

    // 5. Hint file write & removal.
    fs::path profileDir = tmp / "profile";
    fs::create_directories(profileDir);
    CHECK(ecef::prepareWidevineHintFile(profileDir.string(), detected));
    fs::path hintPath = profileDir / "WidevineCdm" / "latest-component-updated-widevine-cdm";
    CHECK(fs::is_regular_file(hintPath));
    {
        std::ifstream ifs(hintPath);
        std::string body((std::istreambuf_iterator<char>(ifs)),
                         std::istreambuf_iterator<char>());
        CHECK(body.find("\"Path\":\"") != std::string::npos);
        CHECK(body.find(detected) != std::string::npos);
    }

    // Disabling removes the hint file.
    CHECK(ecef::prepareWidevineHintFile(profileDir.string(), ""));
    CHECK(!fs::exists(hintPath));

    fs::remove_all(tmp);
    std::printf("test_widevine: PASS\n");
    return 0;
}
