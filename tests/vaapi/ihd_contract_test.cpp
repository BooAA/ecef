// SPDX-License-Identifier: GPL-3.0-or-later
// Mock-i915 contract test for unmodified Intel iHD_drv_video.so.
//
// WHY: Stock Intel iHD_drv_video.so does not link libdrm.so; its only kernel
// DRM entry points are ioctl() and mmap() on the DRM fd. By interposing those
// two libc symbols on a synthetic fd (via -rdynamic), we can load real,
// unmodified iHD + GmmLib on any CPU-only host, inject any Intel PCI ID, and
// assert the exact DRM format modifier selected by vaCreateSurfaces2 +
// vaExportSurfaceHandle for VA_RT_FORMAT_RGB32 surfaces.

#include <algorithm>
#include <cerrno>
#include <cinttypes>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <drm/drm.h>
#include <drm/drm_fourcc.h>
#include <drm/i915_drm.h>
#include <fcntl.h>
#include <map>
#include <string>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <va/va.h>
#include <va/va_backend.h>
#include <va/va_backend_prot.h>
#include <va/va_backend_vpp.h>
#include <va/va_drmcommon.h>
#include <vector>

#ifndef DRM_FORMAT_MOD_LINEAR
#define DRM_FORMAT_MOD_LINEAR 0ULL
#endif
#ifndef I915_FORMAT_MOD_Y_TILED
#define I915_FORMAT_MOD_Y_TILED fourcc_mod_code(INTEL, 2)
#endif
#ifndef I915_FORMAT_MOD_4_TILED
#define I915_FORMAT_MOD_4_TILED fourcc_mod_code(INTEL, 9)
#endif

namespace {

int g_mock_fd = -1;
uint32_t g_devid = 0x7d45;
uint32_t g_next_handle = 1;
uint32_t g_next_ctx = 1;
uint32_t g_next_vm = 1;
bool g_verbose_ioctl = false;

struct MockBo {
    uint64_t size = 0;
    uint32_t tiling = 0;
    uint32_t stride = 0;
};
std::map<uint32_t, MockBo> g_bos;

void copy_drm_string(char *dst, __kernel_size_t *len_inout, const char *src) {
    size_t slen = std::strlen(src);
    if (dst && *len_inout > 0) {
        size_t n = std::min<size_t>(static_cast<size_t>(*len_inout), slen);
        std::memcpy(dst, src, n);
        if (static_cast<size_t>(*len_inout) > slen) {
            dst[slen] = '\0';
        }
    }
    *len_inout = slen;
}

const char *mod_name(uint64_t mod) {
    switch (mod) {
        case DRM_FORMAT_MOD_LINEAR:
            return "DRM_FORMAT_MOD_LINEAR";
        case I915_FORMAT_MOD_X_TILED:
            return "I915_FORMAT_MOD_X_TILED";
        case I915_FORMAT_MOD_Y_TILED:
            return "I915_FORMAT_MOD_Y_TILED";
        case I915_FORMAT_MOD_4_TILED:
            return "I915_FORMAT_MOD_4_TILED";
        case fourcc_mod_code(INTEL, 14):
            return "I915_FORMAT_MOD_4_TILED_MTL_MC_CCS";
        case fourcc_mod_code(INTEL, 15):
            return "I915_FORMAT_MOD_4_TILED_MTL_RC_CCS_CC";
        default:
            return "OTHER";
    }
}

VADriverInit resolve_driver_init(void *handle) {
    std::string preferred = "__vaDriverInit_" + std::to_string(VA_MAJOR_VERSION) +
                            "_" + std::to_string(VA_MINOR_VERSION);
    if (auto *fn = reinterpret_cast<VADriverInit>(dlsym(handle, preferred.c_str()))) {
        return fn;
    }
    for (int minor = 26; minor >= 16; --minor) {
        std::string sym = "__vaDriverInit_1_" + std::to_string(minor);
        if (auto *fn = reinterpret_cast<VADriverInit>(dlsym(handle, sym.c_str()))) {
            return fn;
        }
    }
    return nullptr;
}

struct ContractCase {
    const char *name;
    uint32_t usage_hint;
    bool add_linear_mod;
    uint64_t expected_mod;
};

struct DeviceSpec {
    uint32_t devid;
    const char *label;
    uint64_t expected_vpp_write_mod;
};

}  // namespace

extern "C" void *mmap(void *addr, size_t length, int prot, int flags, int fd, off_t offset) {
    using mmap_fn_t = void *(*)(void *, size_t, int, int, int, off_t);
    static mmap_fn_t real_mmap = nullptr;
    if (!real_mmap) {
        real_mmap = reinterpret_cast<mmap_fn_t>(dlsym(RTLD_NEXT, "mmap"));
    }
    if (fd == g_mock_fd && g_mock_fd >= 0) {
        return real_mmap(addr, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    }
    return real_mmap(addr, length, prot, flags, fd, offset);
}

extern "C" int ioctl(int fd, unsigned long req, ...) {
    va_list ap;
    va_start(ap, req);
    void *arg = va_arg(ap, void *);
    va_end(ap);

    using ioctl_fn_t = int (*)(int, unsigned long, ...);
    static ioctl_fn_t real_ioctl = nullptr;
    if (fd != g_mock_fd || g_mock_fd < 0) {
        if (!real_ioctl) {
            real_ioctl = reinterpret_cast<ioctl_fn_t>(dlsym(RTLD_NEXT, "ioctl"));
        }
        return real_ioctl(fd, req, arg);
    }

    switch (req) {
        case DRM_IOCTL_VERSION: {
            auto *v = static_cast<drm_version *>(arg);
            v->version_major = 1;
            v->version_minor = 6;
            v->version_patchlevel = 0;
            copy_drm_string(v->name, &v->name_len, "i915");
            copy_drm_string(v->date, &v->date_len, "20240101");
            copy_drm_string(v->desc, &v->desc_len, "Intel Graphics Mock");
            return 0;
        }
        case DRM_IOCTL_I915_GETPARAM: {
            auto *gp = static_cast<drm_i915_getparam_t *>(arg);
            int val = 0;
            switch (gp->param) {
                case I915_PARAM_CHIPSET_ID: val = static_cast<int>(g_devid); break;
                case I915_PARAM_REVISION: val = 0; break;
                case I915_PARAM_HAS_LLC: val = 0; break;
                case I915_PARAM_HAS_ALIASING_PPGTT: val = 3; break;
                case I915_PARAM_HAS_EXEC_SOFTPIN: val = 1; break;
                case I915_PARAM_HAS_EXECBUF2: val = 1; break;
                case I915_PARAM_HAS_BSD: val = 1; break;
                case I915_PARAM_HAS_BLT: val = 1; break;
                case I915_PARAM_HAS_VEBOX: val = 1; break;
                case I915_PARAM_HAS_EXEC_ASYNC: val = 1; break;
                case I915_PARAM_HAS_WAIT_TIMEOUT: val = 1; break;
                case I915_PARAM_HAS_RELAXED_FENCING: val = 1; break;
                case I915_PARAM_MMAP_VERSION: val = 1; break;
                case I915_PARAM_MMAP_GTT_VERSION: val = 4; break;
                case I915_PARAM_SUBSLICE_TOTAL: val = 8; break;
                case I915_PARAM_EU_TOTAL: val = 64; break;
                case I915_PARAM_HUC_STATUS: val = 1; break;
                case I915_PARAM_HAS_CONTEXT_ISOLATION: val = 1; break;
                case I915_PARAM_HAS_EXEC_FENCE: val = 1; break;
                case I915_PARAM_HAS_EXEC_FENCE_ARRAY: val = 1; break;
                case I915_PARAM_HAS_EXEC_TIMELINE_FENCES: val = 1; break;
                case I915_PARAM_HAS_USERPTR_PROBE: val = 1; break;
                case I915_PARAM_CS_TIMESTAMP_FREQUENCY: val = 19200000; break;
                case I915_PARAM_HAS_GEM: val = 1; break;
                case I915_PARAM_CMD_PARSER_VERSION: val = 9; break;
                case I915_PARAM_HAS_EXEC_BATCH_FIRST: val = 1; break;
                default:
                    if (g_verbose_ioctl) {
                        std::fprintf(stderr, "[mock] GETPARAM unhandled param=%d\n", gp->param);
                    }
                    val = 0;
                    break;
            }
            if (gp->value) {
                *gp->value = val;
            }
            return 0;
        }
        case DRM_IOCTL_I915_GEM_GET_APERTURE: {
            auto *ap_arg = static_cast<drm_i915_gem_get_aperture *>(arg);
            ap_arg->aper_size = 4ULL << 30;
            ap_arg->aper_available_size = 4ULL << 30;
            return 0;
        }
        case DRM_IOCTL_I915_QUERY: {
            auto *q = static_cast<drm_i915_query *>(arg);
            auto *items = reinterpret_cast<drm_i915_query_item *>(q->items_ptr);
            for (uint32_t i = 0; i < q->num_items; ++i) {
                if (items[i].query_id == DRM_I915_QUERY_ENGINE_INFO) {
                    constexpr uint32_t kNumEngines = 4;
                    uint32_t needed = sizeof(drm_i915_query_engine_info) +
                                      kNumEngines * sizeof(drm_i915_engine_info);
                    if (items[i].length == 0) {
                        items[i].length = static_cast<int32_t>(needed);
                    } else if (items[i].length >= static_cast<int32_t>(needed)) {
                        auto *info = reinterpret_cast<drm_i915_query_engine_info *>(items[i].data_ptr);
                        std::memset(info, 0, needed);
                        info->num_engines = kNumEngines;
                        info->engines[0].engine = {I915_ENGINE_CLASS_RENDER, 0};
                        info->engines[1].engine = {I915_ENGINE_CLASS_COPY, 0};
                        info->engines[2].engine = {I915_ENGINE_CLASS_VIDEO, 0};
                        info->engines[3].engine = {I915_ENGINE_CLASS_VIDEO_ENHANCE, 0};
                        items[i].length = static_cast<int32_t>(needed);
                    }
                } else if (items[i].query_id == DRM_I915_QUERY_MEMORY_REGIONS) {
                    constexpr uint32_t kNumRegions = 1;
                    uint32_t needed = sizeof(drm_i915_query_memory_regions) +
                                      kNumRegions * sizeof(drm_i915_memory_region_info);
                    if (items[i].length == 0) {
                        items[i].length = static_cast<int32_t>(needed);
                    } else if (items[i].length >= static_cast<int32_t>(needed)) {
                        auto *info = reinterpret_cast<drm_i915_query_memory_regions *>(items[i].data_ptr);
                        std::memset(info, 0, needed);
                        info->num_regions = kNumRegions;
                        info->regions[0].region = {I915_MEMORY_CLASS_SYSTEM, 0};
                        info->regions[0].probed_size = 16ULL << 30;
                        info->regions[0].unallocated_size = 16ULL << 30;
                        items[i].length = static_cast<int32_t>(needed);
                    }
                } else {
                    if (g_verbose_ioctl) {
                        std::fprintf(stderr, "[mock] I915_QUERY unhandled query_id=%" PRIu64 "\n",
                                     static_cast<uint64_t>(items[i].query_id));
                    }
                    items[i].length = -EINVAL;
                }
            }
            return 0;
        }
        case DRM_IOCTL_I915_GEM_CREATE: {
            auto *c = static_cast<drm_i915_gem_create *>(arg);
            c->handle = g_next_handle++;
            g_bos[c->handle] = MockBo{c->size, I915_TILING_NONE, 0};
            return 0;
        }
        case DRM_IOCTL_I915_GEM_CREATE_EXT: {
            auto *c = static_cast<drm_i915_gem_create_ext *>(arg);
            c->handle = g_next_handle++;
            g_bos[c->handle] = MockBo{c->size, I915_TILING_NONE, 0};
            return 0;
        }
        case DRM_IOCTL_I915_GEM_SET_TILING: {
            auto *t = static_cast<drm_i915_gem_set_tiling *>(arg);
            g_bos[t->handle].tiling = t->tiling_mode;
            g_bos[t->handle].stride = t->stride;
            t->swizzle_mode = I915_BIT_6_SWIZZLE_NONE;
            return 0;
        }
        case DRM_IOCTL_I915_GEM_GET_TILING: {
            auto *t = static_cast<drm_i915_gem_get_tiling *>(arg);
            t->tiling_mode = g_bos[t->handle].tiling;
            t->swizzle_mode = I915_BIT_6_SWIZZLE_NONE;
            t->phys_swizzle_mode = I915_BIT_6_SWIZZLE_NONE;
            return 0;
        }
        case DRM_IOCTL_GEM_CLOSE: {
            auto *c = static_cast<drm_gem_close *>(arg);
            g_bos.erase(c->handle);
            return 0;
        }
        case DRM_IOCTL_PRIME_HANDLE_TO_FD: {
            auto *p = static_cast<drm_prime_handle *>(arg);
            p->fd = dup(g_mock_fd);
            return 0;
        }
        case DRM_IOCTL_I915_GEM_CONTEXT_CREATE: {
            auto *c = static_cast<drm_i915_gem_context_create *>(arg);
            c->ctx_id = g_next_ctx++;
            return 0;
        }
        case DRM_IOCTL_I915_GEM_CONTEXT_CREATE_EXT: {
            auto *c = static_cast<drm_i915_gem_context_create_ext *>(arg);
            c->ctx_id = g_next_ctx++;
            return 0;
        }
        case DRM_IOCTL_I915_GEM_USERPTR: {
            auto *u = static_cast<drm_i915_gem_userptr *>(arg);
            u->handle = g_next_handle++;
            g_bos[u->handle] = MockBo{u->user_size, I915_TILING_NONE, 0};
            return 0;
        }
        case DRM_IOCTL_I915_GET_RESET_STATS:
        case DRM_IOCTL_I915_GEM_CONTEXT_DESTROY:
        case DRM_IOCTL_I915_GEM_CONTEXT_SETPARAM:
        case DRM_IOCTL_I915_GEM_VM_DESTROY:
        case DRM_IOCTL_I915_GEM_BUSY:
        case DRM_IOCTL_I915_GEM_WAIT:
        case DRM_IOCTL_I915_GEM_SET_DOMAIN:
        case DRM_IOCTL_I915_GEM_MMAP_OFFSET:
        case DRM_IOCTL_I915_GEM_SET_CACHING:
        case DRM_IOCTL_I915_GEM_MADVISE:
            return 0;
        case DRM_IOCTL_I915_GEM_CONTEXT_GETPARAM: {
            auto *p = static_cast<drm_i915_gem_context_param *>(arg);
            if (p->param == I915_CONTEXT_PARAM_GTT_SIZE) {
                p->value = 1ULL << 48;
            }
            return 0;
        }
        case DRM_IOCTL_I915_GEM_VM_CREATE: {
            auto *v = static_cast<drm_i915_gem_vm_control *>(arg);
            v->vm_id = g_next_vm++;
            return 0;
        }
        default:
            if (g_verbose_ioctl) {
                std::fprintf(stderr, "[mock] UNHANDLED ioctl req=0x%lx (nr=0x%lx)\n",
                             req, static_cast<unsigned long>(_IOC_NR(req)));
            }
            return 0;
    }
}

namespace {

bool run_for_device(const char *driver_path, const DeviceSpec &spec) {
    g_devid = spec.devid;
    g_next_handle = 1;
    g_next_ctx = 1;
    g_next_vm = 1;
    g_bos.clear();

    g_mock_fd = open("/dev/null", O_RDWR);
    if (g_mock_fd < 0) {
        std::perror("open /dev/null");
        std::printf("FAIL 0x%04x (%s) open /dev/null failed\n", spec.devid, spec.label);
        return false;
    }

    void *handle = dlopen(driver_path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        std::printf("FAIL 0x%04x (%s) dlopen failed: %s\n", spec.devid, spec.label, dlerror());
        close(g_mock_fd);
        g_mock_fd = -1;
        return false;
    }

    VADriverInit init_fn = resolve_driver_init(handle);
    if (!init_fn) {
        std::printf("FAIL 0x%04x (%s) __vaDriverInit symbol not found\n", spec.devid, spec.label);
        dlclose(handle);
        close(g_mock_fd);
        g_mock_fd = -1;
        return false;
    }

    VADriverContext ctx{};
    VADriverVTable vtable{};
    VADriverVTableVPP vtable_vpp{};
    VADriverVTableProt vtable_prot{};
    drm_state drm{};
    drm.fd = g_mock_fd;
    drm.auth_type = 3;
    ctx.vtable = &vtable;
    ctx.vtable_vpp = &vtable_vpp;
    ctx.vtable_prot = &vtable_prot;
    ctx.drm_state = &drm;
    ctx.display_type = VA_DISPLAY_DRM;

    VAStatus init_st = init_fn(&ctx);
    if (init_st != VA_STATUS_SUCCESS) {
        std::printf("FAIL 0x%04x (%s) __vaDriverInit failed status=%d\n",
                    spec.devid, spec.label, init_st);
        dlclose(handle);
        close(g_mock_fd);
        g_mock_fd = -1;
        return false;
    }

    uint64_t linear_mod = DRM_FORMAT_MOD_LINEAR;
    VADRMFormatModifierList mod_list{};
    mod_list.num_modifiers = 1;
    mod_list.modifiers = &linear_mod;

    const std::vector<ContractCase> cases = {
        {"generic",      VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC,
         false, DRM_FORMAT_MOD_LINEAR},
        {"x11_patched",  VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC,
         true,  DRM_FORMAT_MOD_LINEAR},
        {"vpp_write",    VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE,
         false, spec.expected_vpp_write_mod},
        // Native Wayland (Ozone/Wayland under EWM pwayl/pgtk) keeps stock
        // Chromium 160's {GENERIC | VPP_WRITE} hint without linear forcing;
        // iHD allocates tiled (Tile4 on MTL/ARL, Y-tiled on ADL-P), which is
        // expected and optimal because Wayland zwp_linux_dmabuf_v1 carries
        // the DRM format modifier end-to-end to the compositor.
        {"wayland_mode", VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC | VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE,
         false, spec.expected_vpp_write_mod},
    };

    bool device_ok = true;
    std::string summary;
    for (const auto &tc : cases) {
        std::vector<VASurfaceAttrib> attrs;
        VASurfaceAttrib usage_attr{};
        usage_attr.type = VASurfaceAttribUsageHint;
        usage_attr.flags = VA_SURFACE_ATTRIB_SETTABLE;
        usage_attr.value.type = VAGenericValueTypeInteger;
        usage_attr.value.value.i = static_cast<int32_t>(tc.usage_hint);
        attrs.push_back(usage_attr);

        if (tc.add_linear_mod) {
            VASurfaceAttrib mod_attr{};
            mod_attr.type = VASurfaceAttribDRMFormatModifiers;
            mod_attr.flags = VA_SURFACE_ATTRIB_SETTABLE;
            mod_attr.value.type = VAGenericValueTypePointer;
            mod_attr.value.value.p = &mod_list;
            attrs.push_back(mod_attr);
        }

        VASurfaceID sid = VA_INVALID_SURFACE;
        VAStatus cst = ctx.vtable->vaCreateSurfaces2(
            &ctx, VA_RT_FORMAT_RGB32, 1920, 1080, &sid, 1,
            attrs.data(), static_cast<unsigned int>(attrs.size()));

        VADRMPRIMESurfaceDescriptor desc{};
        VAStatus est = VA_STATUS_ERROR_UNKNOWN;
        if (cst == VA_STATUS_SUCCESS) {
            est = ctx.vtable->vaExportSurfaceHandle(
                &ctx, sid, VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
                VA_EXPORT_SURFACE_READ_ONLY | VA_EXPORT_SURFACE_SEPARATE_LAYERS, &desc);
            for (uint32_t o = 0; o < desc.num_objects; ++o) {
                if (desc.objects[o].fd >= 0) {
                    close(desc.objects[o].fd);
                }
            }
            ctx.vtable->vaDestroySurfaces(&ctx, &sid, 1);
        }

        uint64_t got_mod = (est == VA_STATUS_SUCCESS && desc.num_objects > 0)
                               ? desc.objects[0].drm_format_modifier
                               : UINT64_MAX;
        uint32_t pitch = (est == VA_STATUS_SUCCESS && desc.num_layers > 0)
                             ? desc.layers[0].pitch[0]
                             : 0;
        uint32_t size = (est == VA_STATUS_SUCCESS && desc.num_objects > 0)
                            ? desc.objects[0].size
                            : 0;

        bool case_ok = (cst == VA_STATUS_SUCCESS) &&
                       (est == VA_STATUS_SUCCESS) &&
                       (desc.num_objects > 0) &&
                       (got_mod == tc.expected_mod);
        if (!case_ok) {
            device_ok = false;
        }

        char buf[256];
        std::snprintf(buf, sizeof(buf),
                      "%s=%s(0x%016" PRIx64 ",exp=0x%016" PRIx64 ",cst=%d,est=%d,pitch=%u,size=%u)",
                      tc.name, mod_name(got_mod), got_mod, tc.expected_mod, cst, est, pitch, size);
        if (!summary.empty()) {
            summary += " ";
        }
        summary += buf;
    }

    const std::string vendor = ctx.str_vendor ? ctx.str_vendor : "(null)";
    ctx.vtable->vaTerminate(&ctx);
    dlclose(handle);
    close(g_mock_fd);
    g_mock_fd = -1;

    std::printf("%s 0x%04x (%s) vendor=%s %s\n",
                device_ok ? "PASS" : "FAIL",
                spec.devid,
                spec.label,
                vendor.c_str(),
                summary.c_str());
    return device_ok;
}

}  // namespace

int main(int argc, char **argv) {
    if (argc < 2) {
        std::fprintf(stderr, "Usage: %s <path/to/iHD_drv_video.so> [--verbose]\n", argv[0]);
        return 2;
    }
    if (argc > 2 && std::strcmp(argv[2], "--verbose") == 0) {
        g_verbose_ioctl = true;
    }

    const std::vector<DeviceSpec> devices = {
        {0x7d45, "Meteor Lake",  I915_FORMAT_MOD_4_TILED},
        {0x7d67, "Arrow Lake-S", I915_FORMAT_MOD_4_TILED},
        {0x7d41, "Arrow Lake-H", I915_FORMAT_MOD_4_TILED},
        {0x46a6, "Alder Lake-P", I915_FORMAT_MOD_Y_TILED},
    };

    bool all_ok = true;
    for (const auto &dev : devices) {
        if (!run_for_device(argv[1], dev)) {
            all_ok = false;
        }
    }
    return all_ok ? 0 : 1;
}
