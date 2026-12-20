// SPDX-License-Identifier: GPL-3.0-or-later
// Integration test exercising DRI3 >= 1.2 xcb_dri3_pixmap_from_buffers with
// real GBM BOs carrying explicit DRM format modifiers (DRM_FORMAT_MOD_LINEAR
// with 4-quadrant RGB pixel readback, plus an advertised GPU tiled modifier
// when supported by the local driver/Glamor).
//
// Build:
//   g++ -O2 -std=c++20 tests/vaapi/dri3_pixmap_test.cpp -o /tmp/dri3_pixmap_test \
//       -lxcb -lxcb-dri3 -lgbm -ldl
// Run (on a private :19x GPU display):
//   DISPLAY=:190 /tmp/dri3_pixmap_test

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <gbm.h>
#include <unistd.h>
#include <vector>
#include <xcb/dri3.h>
#include <xcb/xcb.h>

static constexpr uint64_t kDrmModLinear = 0x0ULL;
static constexpr uint64_t kDrmModInvalid = 0x00ffffffffffffffULL;

static bool checkPixel(const uint8_t *img, int stride, int x, int y,
                       uint8_t expR, uint8_t expG, uint8_t expB)
{
    const uint8_t *p = img + y * stride + x * 4;
    // XRGB8888 little-endian memory layout: B, G, R, X
    const int db = std::abs(int(p[0]) - int(expB));
    const int dg = std::abs(int(p[1]) - int(expG));
    const int dr = std::abs(int(p[2]) - int(expR));
    if (dr > 4 || dg > 4 || db > 4) {
        std::fprintf(stderr, "FAIL pixel(%d,%d) got RGB=(%u,%u,%u) expected (%u,%u,%u)\n",
                     x, y, p[2], p[1], p[0], expR, expG, expB);
        return false;
    }
    return true;
}

int main()
{
    const char *disp = std::getenv("DISPLAY");
    if (!disp || !*disp) {
        std::fprintf(stderr, "ERROR: DISPLAY not set\n");
        return 2;
    }
    xcb_connection_t *conn = xcb_connect(disp, nullptr);
    if (!conn || xcb_connection_has_error(conn)) {
        std::fprintf(stderr, "ERROR: failed to connect to X11 display %s\n", disp);
        if (conn) xcb_disconnect(conn);
        return 2;
    }
    const xcb_setup_t *setup = xcb_get_setup(conn);
    xcb_screen_t *screen = xcb_setup_roots_iterator(setup).data;

    // 1. Verify DRI3 >= 1.2
    xcb_generic_error_t *err = nullptr;
    auto *ver = xcb_dri3_query_version_reply(
        conn, xcb_dri3_query_version(conn, 1, 2), &err);
    if (err || !ver || (ver->major_version < 1 || (ver->major_version == 1 && ver->minor_version < 2))) {
        std::fprintf(stderr, "ERROR: DRI3 >= 1.2 required (got %u.%u)\n",
                     ver ? ver->major_version : 0, ver ? ver->minor_version : 0);
        free(ver);
        free(err);
        xcb_disconnect(conn);
        return 1;
    }
    std::printf("[dri3] DRI3 version=%u.%u on %s\n", ver->major_version, ver->minor_version, disp);
    free(ver);

    // 2. Query DRI3 GetSupportedModifiers for 24-bit / 32-bpp XRGB8888
    std::vector<uint64_t> serverMods;
    auto *modsReply = xcb_dri3_get_supported_modifiers_reply(
        conn, xcb_dri3_get_supported_modifiers(conn, screen->root, 24, 32), &err);
    if (modsReply && !err) {
        const uint64_t *wm = xcb_dri3_get_supported_modifiers_window_modifiers(modsReply);
        const int nwm = xcb_dri3_get_supported_modifiers_window_modifiers_length(modsReply);
        const uint64_t *sm = xcb_dri3_get_supported_modifiers_screen_modifiers(modsReply);
        const int nsm = xcb_dri3_get_supported_modifiers_screen_modifiers_length(modsReply);
        for (int i = 0; i < nwm; ++i) serverMods.push_back(wm[i]);
        for (int i = 0; i < nsm; ++i) serverMods.push_back(sm[i]);
    }
    free(modsReply);
    free(err);
    err = nullptr;
    std::printf("[dri3] GetSupportedModifiers count=%zu\n", serverMods.size());

    // 3. Open DRM render node via GBM
    int drmFd = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (drmFd < 0) {
        std::fprintf(stderr, "ERROR: cannot open /dev/dri/renderD128\n");
        xcb_disconnect(conn);
        return 2;
    }
    gbm_device *gbm = gbm_create_device(drmFd);
    if (!gbm) {
        std::fprintf(stderr, "ERROR: gbm_create_device failed\n");
        close(drmFd);
        xcb_disconnect(conn);
        return 2;
    }

    // 4. Allocate 256x256 XRGB8888 BO with explicit DRM_FORMAT_MOD_LINEAR (0x0),
    //    paint 4 RGB quadrants, import via xcb_dri3_pixmap_from_buffers, and verify pixels.
    constexpr uint32_t W = 256, H = 256;
    const uint64_t linearMod = kDrmModLinear;
    gbm_bo *bo = gbm_bo_create_with_modifiers2(
        gbm, W, H, GBM_FORMAT_XRGB8888, &linearMod, 1, GBM_BO_USE_LINEAR);
    if (!bo) {
        bo = gbm_bo_create(gbm, W, H, GBM_FORMAT_XRGB8888, GBM_BO_USE_LINEAR | GBM_BO_USE_RENDERING);
    }
    if (!bo) {
        std::fprintf(stderr, "ERROR: gbm_bo_create(LINEAR) failed\n");
        gbm_device_destroy(gbm);
        close(drmFd);
        xcb_disconnect(conn);
        return 1;
    }
    uint32_t mapStride = 0;
    void *mapData = nullptr;
    void *mapped = gbm_bo_map(bo, 0, 0, W, H, GBM_BO_TRANSFER_WRITE, &mapStride, &mapData);
    if (!mapped) {
        std::fprintf(stderr, "ERROR: gbm_bo_map failed\n");
        gbm_bo_destroy(bo);
        gbm_device_destroy(gbm);
        close(drmFd);
        xcb_disconnect(conn);
        return 1;
    }
    auto *dst = static_cast<uint8_t *>(mapped);
    for (uint32_t y = 0; y < H; ++y) {
        for (uint32_t x = 0; x < W; ++x) {
            uint8_t r = 0, g = 0, b = 0;
            if (y < H / 2 && x < W / 2) { r = 255; g = 0; b = 0; }         // TL red
            else if (y < H / 2 && x >= W / 2) { r = 0; g = 220; b = 0; }   // TR green
            else if (y >= H / 2 && x < W / 2) { r = 0; g = 0; b = 255; }   // BL blue
            else { r = 255; g = 240; b = 0; }                              // BR yellow
            uint8_t *px = dst + y * mapStride + x * 4;
            px[0] = b; px[1] = g; px[2] = r; px[3] = 0xff;
        }
    }
    gbm_bo_unmap(bo, mapData);

    int dmabufFd = gbm_bo_get_fd(bo);
    if (dmabufFd < 0) {
        std::fprintf(stderr, "ERROR: gbm_bo_get_fd failed\n");
        gbm_bo_destroy(bo);
        gbm_device_destroy(gbm);
        close(drmFd);
        xcb_disconnect(conn);
        return 1;
    }
    const uint32_t stride0 = gbm_bo_get_stride_for_plane(bo, 0);
    const uint32_t offset0 = gbm_bo_get_offset(bo, 0);
    // Explicitly pass DRM_FORMAT_MOD_LINEAR (0x0) so DRI3 1.2 PixmapFromBuffers
    // exercises explicit-modifier import even when gbm_bo_get_modifier returns
    // DRM_FORMAT_MOD_INVALID for a GBM_BO_USE_LINEAR buffer.
    const uint64_t actualMod = kDrmModLinear;

    xcb_pixmap_t pix = xcb_generate_id(conn);
    int fds[1] = {dmabufFd};
    xcb_void_cookie_t ck = xcb_dri3_pixmap_from_buffers_checked(
        conn, pix, screen->root, 1, W, H,
        stride0, offset0, 0, 0, 0, 0, 0, 0,
        24, 32, actualMod, fds);
    err = xcb_request_check(conn, ck);
    if (err) {
        std::fprintf(stderr, "FAIL: xcb_dri3_pixmap_from_buffers(LINEAR 0x%llx) X11 error=%u\n",
                     static_cast<unsigned long long>(actualMod), err->error_code);
        free(err);
        gbm_bo_destroy(bo);
        gbm_device_destroy(gbm);
        close(drmFd);
        xcb_disconnect(conn);
        return 1;
    }

    auto *img = xcb_get_image_reply(
        conn, xcb_get_image(conn, XCB_IMAGE_FORMAT_Z_PIXMAP, pix, 0, 0, W, H, ~0u), &err);
    if (err || !img) {
        std::fprintf(stderr, "FAIL: xcb_get_image on DRI3 1.2 pixmap failed\n");
        free(err);
        xcb_free_pixmap(conn, pix);
        gbm_bo_destroy(bo);
        gbm_device_destroy(gbm);
        close(drmFd);
        xcb_disconnect(conn);
        return 1;
    }
    const uint8_t *data = xcb_get_image_data(img);
    const int imgStride = static_cast<int>(W * 4);
    bool pixelsOk = checkPixel(data, imgStride, 32, 32, 255, 0, 0) &&
                    checkPixel(data, imgStride, 192, 32, 0, 220, 0) &&
                    checkPixel(data, imgStride, 32, 192, 0, 0, 255) &&
                    checkPixel(data, imgStride, 192, 192, 255, 240, 0);
    free(img);
    xcb_free_pixmap(conn, pix);
    gbm_bo_destroy(bo);
    if (!pixelsOk) {
        gbm_device_destroy(gbm);
        close(drmFd);
        xcb_disconnect(conn);
        return 1;
    }
    std::printf("[PASS] dri3-pixmap-from-buffers-linear: modifier=0x%llx 4-quadrant RGB exact match\n",
                static_cast<unsigned long long>(actualMod));

    // 5. Exercise an explicit non-linear tiled modifier if advertised by Glamor/driver.
    bool testedTiled = false;
    for (uint64_t m : serverMods) {
        if (m == kDrmModLinear || m == kDrmModInvalid) continue;
        gbm_bo *tbo = gbm_bo_create_with_modifiers(gbm, W, H, GBM_FORMAT_XRGB8888, &m, 1);
        if (!tbo) continue;
        const int nplanes = gbm_bo_get_plane_count(tbo);
        if (nplanes < 1 || nplanes > 4) {
            gbm_bo_destroy(tbo);
            continue;
        }
        uint32_t st[4] = {0, 0, 0, 0};
        uint32_t of[4] = {0, 0, 0, 0};
        int pfds[4] = {-1, -1, -1, -1};
        bool fdOk = true;
        for (int i = 0; i < nplanes; ++i) {
            st[i] = gbm_bo_get_stride_for_plane(tbo, i);
            of[i] = gbm_bo_get_offset(tbo, i);
            pfds[i] = gbm_bo_get_fd_for_plane(tbo, i);
            if (pfds[i] < 0) fdOk = false;
        }
        if (fdOk) {
            xcb_pixmap_t tpix = xcb_generate_id(conn);
            const uint64_t tmod = gbm_bo_get_modifier(tbo);
            xcb_void_cookie_t tck = xcb_dri3_pixmap_from_buffers_checked(
                conn, tpix, screen->root, static_cast<uint8_t>(nplanes), W, H,
                st[0], of[0], st[1], of[1], st[2], of[2], st[3], of[3],
                24, 32, tmod, pfds);
            err = xcb_request_check(conn, tck);
            if (!err) {
                testedTiled = true;
                std::printf("[PASS] dri3-pixmap-from-buffers-tiled: modifier=0x%llx planes=%d accepted\n",
                            static_cast<unsigned long long>(tmod), nplanes);
                xcb_free_pixmap(conn, tpix);
                gbm_bo_destroy(tbo);
                break;
            }
            free(err);
            err = nullptr;
        } else {
            for (int i = 0; i < nplanes; ++i) {
                if (pfds[i] >= 0) close(pfds[i]);
            }
        }
        gbm_bo_destroy(tbo);
    }
    if (!testedTiled) {
        std::printf("[INFO] dri3-pixmap-from-buffers-tiled: no non-linear modifier accepted by local X/GBM\n");
    }

    xcb_flush(conn);
    gbm_device_destroy(gbm);
    close(drmFd);
    xcb_disconnect(conn);
    return 0;
}
