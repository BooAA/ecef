// SPDX-License-Identifier: GPL-3.0-or-later
#include "diag.h"

#include "cef_task_util.h"
#include "host.h"

#include <algorithm>
#include <climits>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <fstream>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

namespace ecef {

namespace {

std::string readTrimmed(const std::string &path)
{
    std::ifstream f(path);
    if (!f.is_open()) return {};
    std::ostringstream ss;
    ss << f.rdbuf();
    std::string s = ss.str();
    while (!s.empty() && (s.back() == '\n' || s.back() == '\r' ||
                          s.back() == ' ' || s.back() == '\t')) {
        s.pop_back();
    }
    size_t start = 0;
    while (start < s.size() && (s[start] == ' ' || s[start] == '\t' ||
                                s[start] == '\n' || s[start] == '\r')) {
        ++start;
    }
    if (start > 0) s.erase(0, start);
    return s;
}

std::string envOrEmpty(const char *name)
{
    const char *v = std::getenv(name);
    return v ? std::string(v) : std::string();
}

std::string symlinkBasename(const std::string &path)
{
    char buf[PATH_MAX];
    ssize_t n = readlink(path.c_str(), buf, sizeof(buf) - 1);
    if (n <= 0) return {};
    buf[n] = '\0';
    std::string target(buf);
    while (!target.empty() && target.back() == '/') target.pop_back();
    size_t slash = target.rfind('/');
    return (slash == std::string::npos) ? target : target.substr(slash + 1);
}

std::vector<std::string> sortedRenderNodes(const char *dirPath)
{
    std::vector<std::string> names;
    if (DIR *dr = opendir(dirPath)) {
        while (struct dirent *ent = readdir(dr)) {
            if (std::strncmp(ent->d_name, "renderD", 7) == 0) {
                names.emplace_back(ent->d_name);
            }
        }
        closedir(dr);
    }
    std::sort(names.begin(), names.end());
    return names;
}

constexpr unsigned int kGL_VENDOR   = 0x1F00;
constexpr unsigned int kGL_RENDERER = 0x1F01;
constexpr unsigned int kGL_VERSION  = 0x1F02;

using GlGetStringFn = const unsigned char *(*)(unsigned int);

bool tryProbeEgl(CefRefPtr<CefDictionaryValue> &out)
{
    void *eglLib = dlopen("libEGL.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!eglLib) return false;

    using EGLDisplay = void *;
    using EGLConfig  = void *;
    using EGLContext = void *;
    using EGLSurface = void *;
    using EGLNativeDisplayType = void *;
    using EGLint     = int32_t;
    using EGLBoolean = unsigned int;
    using EGLenum    = unsigned int;

    auto eglGetDisplay = reinterpret_cast<EGLDisplay (*)(EGLNativeDisplayType)>(
        dlsym(eglLib, "eglGetDisplay"));
    auto eglInitialize = reinterpret_cast<EGLBoolean (*)(EGLDisplay, EGLint *, EGLint *)>(
        dlsym(eglLib, "eglInitialize"));
    auto eglTerminate = reinterpret_cast<EGLBoolean (*)(EGLDisplay)>(
        dlsym(eglLib, "eglTerminate"));
    auto eglBindAPI = reinterpret_cast<EGLBoolean (*)(EGLenum)>(
        dlsym(eglLib, "eglBindAPI"));
    auto eglChooseConfig = reinterpret_cast<EGLBoolean (*)(
        EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *)>(
        dlsym(eglLib, "eglChooseConfig"));
    auto eglCreatePbufferSurface = reinterpret_cast<EGLSurface (*)(
        EGLDisplay, EGLConfig, const EGLint *)>(
        dlsym(eglLib, "eglCreatePbufferSurface"));
    auto eglDestroySurface = reinterpret_cast<EGLBoolean (*)(EGLDisplay, EGLSurface)>(
        dlsym(eglLib, "eglDestroySurface"));
    auto eglCreateContext = reinterpret_cast<EGLContext (*)(
        EGLDisplay, EGLConfig, EGLContext, const EGLint *)>(
        dlsym(eglLib, "eglCreateContext"));
    auto eglDestroyContext = reinterpret_cast<EGLBoolean (*)(EGLDisplay, EGLContext)>(
        dlsym(eglLib, "eglDestroyContext"));
    auto eglMakeCurrent = reinterpret_cast<EGLBoolean (*)(
        EGLDisplay, EGLSurface, EGLSurface, EGLContext)>(
        dlsym(eglLib, "eglMakeCurrent"));
    auto eglGetProcAddress = reinterpret_cast<void *(*)(const char *)>(
        dlsym(eglLib, "eglGetProcAddress"));

    if (!eglGetDisplay || !eglInitialize || !eglTerminate || !eglBindAPI ||
        !eglChooseConfig || !eglCreatePbufferSurface || !eglDestroySurface ||
        !eglCreateContext || !eglDestroyContext || !eglMakeCurrent) {
        dlclose(eglLib);
        return false;
    }

    constexpr EGLint kEGL_SURFACE_TYPE          = 0x3033;
    constexpr EGLint kEGL_PBUFFER_BIT           = 0x0001;
    constexpr EGLint kEGL_RENDERABLE_TYPE       = 0x3040;
    constexpr EGLint kEGL_OPENGL_ES2_BIT        = 0x0004;
    constexpr EGLint kEGL_OPENGL_BIT            = 0x0008;
    constexpr EGLint kEGL_NONE                  = 0x3038;
    constexpr EGLint kEGL_WIDTH                 = 0x3057;
    constexpr EGLint kEGL_HEIGHT                = 0x3056;
    constexpr EGLint kEGL_CONTEXT_CLIENT_VER    = 0x3098;
    constexpr EGLenum kEGL_OPENGL_ES_API        = 0x30A0;
    constexpr EGLenum kEGL_OPENGL_API           = 0x30A2;

    EGLDisplay dpy = eglGetDisplay(nullptr);
    EGLint major = 0, minor = 0;
    if (!dpy || !eglInitialize(dpy, &major, &minor)) {
        dlclose(eglLib);
        return false;
    }

    struct ApiAttempt {
        EGLenum api;
        EGLint renderableBit;
        const char *glLibName;
        bool es2Ctx;
    };
    const ApiAttempt attempts[] = {
        {kEGL_OPENGL_API,    kEGL_OPENGL_BIT,     "libGL.so.1",     false},
        {kEGL_OPENGL_ES_API, kEGL_OPENGL_ES2_BIT, "libGLESv2.so.2", true},
    };

    bool ok = false;
    for (const auto &att : attempts) {
        if (!eglBindAPI(att.api)) continue;
        const EGLint cfgAttribs[] = {
            kEGL_SURFACE_TYPE,    kEGL_PBUFFER_BIT,
            kEGL_RENDERABLE_TYPE, att.renderableBit,
            kEGL_NONE
        };
        EGLConfig cfg = nullptr;
        EGLint numCfg = 0;
        if (!eglChooseConfig(dpy, cfgAttribs, &cfg, 1, &numCfg) || numCfg < 1 || !cfg) {
            continue;
        }
        const EGLint pbufAttribs[] = {kEGL_WIDTH, 1, kEGL_HEIGHT, 1, kEGL_NONE};
        EGLSurface surf = eglCreatePbufferSurface(dpy, cfg, pbufAttribs);
        const EGLint esCtxAttribs[] = {kEGL_CONTEXT_CLIENT_VER, 2, kEGL_NONE};
        const EGLint glCtxAttribs[] = {kEGL_NONE};
        EGLContext ctx = eglCreateContext(dpy, cfg, nullptr,
                                          att.es2Ctx ? esCtxAttribs : glCtxAttribs);
        if (!ctx) {
            if (surf) eglDestroySurface(dpy, surf);
            continue;
        }
        if (eglMakeCurrent(dpy, surf, surf, ctx)) {
            void *glLib = nullptr;
            GlGetStringFn glGetString = nullptr;
            if (eglGetProcAddress) {
                glGetString = reinterpret_cast<GlGetStringFn>(eglGetProcAddress("glGetString"));
            }
            if (!glGetString) {
                glLib = dlopen(att.glLibName, RTLD_NOW | RTLD_LOCAL);
                if (glLib) {
                    glGetString = reinterpret_cast<GlGetStringFn>(dlsym(glLib, "glGetString"));
                }
            }
            if (glGetString) {
                auto readStr = [glGetString](unsigned int name) -> std::string {
                    const unsigned char *s = glGetString(name);
                    return s ? std::string(reinterpret_cast<const char *>(s)) : std::string();
                };
                std::string vendor = readStr(kGL_VENDOR);
                std::string renderer = readStr(kGL_RENDERER);
                std::string version = readStr(kGL_VERSION);
                if (!vendor.empty() || !renderer.empty() || !version.empty()) {
                    out->SetString("vendor", vendor);
                    out->SetString("renderer", renderer);
                    out->SetString("version", version);
                    ok = true;
                }
            }
            if (glLib) dlclose(glLib);
            eglMakeCurrent(dpy, nullptr, nullptr, nullptr);
        }
        eglDestroyContext(dpy, ctx);
        if (surf) eglDestroySurface(dpy, surf);
        if (ok) break;
    }

    eglTerminate(dpy);
    dlclose(eglLib);
    return ok;
}

bool tryProbeGlx(CefRefPtr<CefDictionaryValue> &out)
{
    Display *dpy = XOpenDisplay(nullptr);
    if (!dpy) return false;

    void *glxLib = dlopen("libGLX.so.0", RTLD_NOW | RTLD_LOCAL);
    void *glLib = dlopen("libGL.so.1", RTLD_NOW | RTLD_LOCAL);
    void *symLib = glxLib ? glxLib : glLib;
    if (!symLib) {
        if (glLib) dlclose(glLib);
        if (glxLib) dlclose(glxLib);
        XCloseDisplay(dpy);
        return false;
    }

    using GLXFBConfig = void *;
    using GLXContext  = void *;
    using GLXPbuffer  = XID;
    using GLXDrawable = XID;

    auto glXChooseFBConfig = reinterpret_cast<GLXFBConfig *(*)(Display *, int, const int *, int *)>(
        dlsym(symLib, "glXChooseFBConfig"));
    auto glXCreatePbuffer = reinterpret_cast<GLXPbuffer (*)(Display *, GLXFBConfig, const int *)>(
        dlsym(symLib, "glXCreatePbuffer"));
    auto glXDestroyPbuffer = reinterpret_cast<void (*)(Display *, GLXPbuffer)>(
        dlsym(symLib, "glXDestroyPbuffer"));
    auto glXCreateNewContext = reinterpret_cast<GLXContext (*)(
        Display *, GLXFBConfig, int, GLXContext, Bool)>(
        dlsym(symLib, "glXCreateNewContext"));
    auto glXDestroyContext = reinterpret_cast<void (*)(Display *, GLXContext)>(
        dlsym(symLib, "glXDestroyContext"));
    auto glXMakeContextCurrent = reinterpret_cast<Bool (*)(
        Display *, GLXDrawable, GLXDrawable, GLXContext)>(
        dlsym(symLib, "glXMakeContextCurrent"));
    auto glGetString = reinterpret_cast<GlGetStringFn>(
        dlsym(glLib ? glLib : symLib, "glGetString"));

    bool ok = false;
    if (glXChooseFBConfig && glXCreatePbuffer && glXDestroyPbuffer &&
        glXCreateNewContext && glXDestroyContext && glXMakeContextCurrent && glGetString) {
        constexpr int kGLX_DRAWABLE_TYPE  = 0x8010;
        constexpr int kGLX_PBUFFER_BIT    = 0x00000004;
        constexpr int kGLX_RENDER_TYPE    = 0x8011;
        constexpr int kGLX_RGBA_BIT       = 0x00000001;
        constexpr int kGLX_PBUFFER_WIDTH  = 0x8041;
        constexpr int kGLX_PBUFFER_HEIGHT = 0x8040;
        constexpr int kGLX_RGBA_TYPE      = 0x8014;

        const int fbAttribs[] = {
            kGLX_DRAWABLE_TYPE, kGLX_PBUFFER_BIT,
            kGLX_RENDER_TYPE,   kGLX_RGBA_BIT,
            None
        };
        int n = 0;
        GLXFBConfig *cfgs = glXChooseFBConfig(dpy, DefaultScreen(dpy), fbAttribs, &n);
        if (cfgs && n > 0) {
            const int pbufAttribs[] = {
                kGLX_PBUFFER_WIDTH,  1,
                kGLX_PBUFFER_HEIGHT, 1,
                None
            };
            GLXPbuffer pbuf = glXCreatePbuffer(dpy, cfgs[0], pbufAttribs);
            GLXContext ctx = glXCreateNewContext(dpy, cfgs[0], kGLX_RGBA_TYPE, nullptr, True);
            if (pbuf && ctx) {
                if (glXMakeContextCurrent(dpy, pbuf, pbuf, ctx)) {
                    auto readStr = [glGetString](unsigned int name) -> std::string {
                        const unsigned char *s = glGetString(name);
                        return s ? std::string(reinterpret_cast<const char *>(s)) : std::string();
                    };
                    std::string vendor = readStr(kGL_VENDOR);
                    std::string renderer = readStr(kGL_RENDERER);
                    std::string version = readStr(kGL_VERSION);
                    if (!vendor.empty() || !renderer.empty() || !version.empty()) {
                        out->SetString("vendor", vendor);
                        out->SetString("renderer", renderer);
                        out->SetString("version", version);
                        ok = true;
                    }
                    glXMakeContextCurrent(dpy, None, None, nullptr);
                }
            }
            if (ctx) glXDestroyContext(dpy, ctx);
            if (pbuf) glXDestroyPbuffer(dpy, pbuf);
            XFree(cfgs);
        }
    }

    if (glLib) dlclose(glLib);
    if (glxLib) dlclose(glxLib);
    XCloseDisplay(dpy);
    return ok;
}

// Minimal libva ABI (stable C API; avoids a build dependency on libva-dev).
using VADisplay = void *;
using VAStatus = int;
using VAProfile = int;
using VAEntrypoint = int;
constexpr VAEntrypoint kVAEntrypointVLD = 1;

CefRefPtr<CefDictionaryValue> probeVaapi()
{
    auto o = CefDictionaryValue::Create();
    o->SetString("LIBVA_DRIVER_NAME", envOrEmpty("LIBVA_DRIVER_NAME"));

    void *va = dlopen("libva.so.2", RTLD_NOW | RTLD_LOCAL);
    void *vadrm = va ? dlopen("libva-drm.so.2", RTLD_NOW | RTLD_LOCAL) : nullptr;
    if (!va || !vadrm) {
        o->SetString("status", "libva not available");
        if (vadrm) dlclose(vadrm);
        if (va) dlclose(va);
        return o;
    }

    auto getDisplay = reinterpret_cast<VADisplay (*)(int)>(dlsym(vadrm, "vaGetDisplayDRM"));
    auto init = reinterpret_cast<VAStatus (*)(VADisplay, int *, int *)>(dlsym(va, "vaInitialize"));
    auto term = reinterpret_cast<VAStatus (*)(VADisplay)>(dlsym(va, "vaTerminate"));
    auto vendor = reinterpret_cast<const char *(*)(VADisplay)>(dlsym(va, "vaQueryVendorString"));
    auto maxProfiles = reinterpret_cast<int (*)(VADisplay)>(dlsym(va, "vaMaxNumProfiles"));
    auto maxEntry = reinterpret_cast<int (*)(VADisplay)>(dlsym(va, "vaMaxNumEntrypoints"));
    auto profiles = reinterpret_cast<VAStatus (*)(VADisplay, VAProfile *, int *)>(
        dlsym(va, "vaQueryConfigProfiles"));
    auto entrypoints = reinterpret_cast<VAStatus (*)(VADisplay, VAProfile, VAEntrypoint *, int *)>(
        dlsym(va, "vaQueryConfigEntrypoints"));
    auto profileStr = reinterpret_cast<const char *(*)(VAProfile)>(dlsym(va, "vaProfileStr"));

    if (!getDisplay || !init || !term || !vendor) {
        o->SetString("status", "libva symbols missing");
        dlclose(vadrm);
        dlclose(va);
        return o;
    }

    std::string node;
    const auto names = sortedRenderNodes("/dev/dri");
    if (!names.empty()) {
        node = "/dev/dri/" + names.front();
    }
    const int fd = node.empty() ? -1 : open(node.c_str(), O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        o->SetString("status", "no render node");
    } else {
        o->SetString("node", node);
        VADisplay dpy = getDisplay(fd);
        int major = 0, minor = 0;
        if (!dpy || init(dpy, &major, &minor) != 0) {
            o->SetString("status", "vaInitialize failed");
        } else {
            o->SetString("status", "ok");
            o->SetString("api", std::to_string(major) + "." + std::to_string(minor));
            const char *v = vendor(dpy);
            o->SetString("vendor", v ? std::string(v) : std::string());
            if (maxProfiles && maxEntry && profiles && entrypoints) {
                auto decode = CefListValue::Create();
                size_t decIdx = 0;
                std::vector<VAProfile> plist(static_cast<size_t>(std::max(0, maxProfiles(dpy))));
                std::vector<VAEntrypoint> elist(static_cast<size_t>(std::max(0, maxEntry(dpy))));
                int np = 0;
                if (!plist.empty() && profiles(dpy, plist.data(), &np) == 0) {
                    const int npBound = std::clamp(np, 0, static_cast<int>(plist.size()));
                    for (int i = 0; i < npBound; ++i) {
                        const auto pi = static_cast<size_t>(i);
                        int ne = 0;
                        if (elist.empty() || entrypoints(dpy, plist[pi], elist.data(), &ne) != 0) {
                            continue;
                        }
                        const int neBound = std::clamp(ne, 0, static_cast<int>(elist.size()));
                        for (int j = 0; j < neBound; ++j) {
                            if (elist[static_cast<size_t>(j)] == kVAEntrypointVLD) {
                                const char *ps = profileStr ? profileStr(plist[pi]) : nullptr;
                                decode->SetString(decIdx++, ps ? std::string(ps)
                                                               : std::to_string(plist[pi]));
                                break;
                            }
                        }
                    }
                }
                o->SetList("decode_profiles", decode);
            }
            term(dpy);
        }
        close(fd);
    }

    dlclose(vadrm);
    dlclose(va);
    return o;
}

} // namespace

CefRefPtr<CefDictionaryValue> probeGlInfo(Display *x11Dpy)
{
    auto o = CefDictionaryValue::Create();
    if (tryProbeEgl(o)) {
        return o;
    }
    if ((x11Dpy != nullptr || !envOrEmpty("DISPLAY").empty()) && tryProbeGlx(o)) {
        return o;
    }
    o->SetString("error", "no GL context");
    return o;
}

CefRefPtr<CefListValue> probeDrmNodes()
{
    auto arr = CefListValue::Create();
    size_t idx = 0;
    for (const std::string &n : sortedRenderNodes("/sys/class/drm")) {
        const std::string dev = "/sys/class/drm/" + n + "/device";
        auto o = CefDictionaryValue::Create();
        o->SetString("node", "/dev/dri/" + n);
        o->SetString("vendor", readTrimmed(dev + "/vendor"));
        o->SetString("device", readTrimmed(dev + "/device"));
        o->SetString("subsystem_vendor", readTrimmed(dev + "/subsystem_vendor"));
        o->SetString("subsystem_device", readTrimmed(dev + "/subsystem_device"));
        o->SetString("driver", symlinkBasename(dev + "/driver"));
        arr->SetDictionary(idx++, o);
    }
    return arr;
}

CefRefPtr<CefDictionaryValue> probeX11Info(Display *dpy)
{
    auto o = CefDictionaryValue::Create();
    if (!dpy) return o;
    const char *vendor = XServerVendor(dpy);
    o->SetString("vendor", vendor ? std::string(vendor) : std::string());
    o->SetInt("release", VendorRelease(dpy));
    for (const char *ext : {"DRI3", "Present", "XWAYLAND", "GLX"}) {
        int majorOp = 0, firstEv = 0, firstErr = 0;
        const bool present = XQueryExtension(dpy, ext, &majorOp, &firstEv, &firstErr) != False;
        o->SetBool(ext, present);
    }
    return o;
}

void collectVaapiDiagnostics(int timeoutMs,
                             bool hwDecodeActive,
                             pid_t hostPid,
                             std::function<void(CefRefPtr<CefDictionaryValue>)> done)
{
    struct State {
        std::mutex mu;
        bool delivered = false;
        std::function<void(CefRefPtr<CefDictionaryValue>)> done;
    };
    auto st = std::make_shared<State>();
    st->done = std::move(done);

    auto deliver = [st](CefRefPtr<CefDictionaryValue> payload) {
        std::function<void(CefRefPtr<CefDictionaryValue>)> cb;
        {
            std::lock_guard<std::mutex> lk(st->mu);
            if (st->delivered) return;
            st->delivered = true;
            cb = std::move(st->done);
        }
        if (cb) cb(std::move(payload));
    };

    postUiDelayedTask(timeoutMs, [deliver]() {
        auto timeout = CefDictionaryValue::Create();
        timeout->SetString("status", "timeout");
        deliver(timeout);
    });

    std::thread([deliver, hwDecodeActive, hostPid]() {
        CefRefPtr<CefDictionaryValue> o = probeVaapi();
        // WHY: Parse the host log on the worker thread alongside libva probing
        // so ECEF_CMD_DIAG never performs synchronous file I/O on TID_UI and
        // remains the single canonical parser for VA-API runtime state.
        const VaapiRuntimeState vaRuntime = probeVaapiRuntimeState("", hostPid);
        std::string decodePath = vaRuntime.decodePath;
        if (decodePath.empty() && !hwDecodeActive) {
            decodePath = "sw-fallback";
        }
        if (!decodePath.empty()) {
            o->SetString("decode_path", decodePath);
        }
        if (!vaRuntime.vppModifier.empty()) {
            o->SetString("vpp_modifier", vaRuntime.vppModifier);
        }
        if (!vaRuntime.disabledReason.empty()) {
            o->SetString("hw_decode_disabled_reason", vaRuntime.disabledReason);
        }
        if (!Host::isCefReady()) return;
        postUiTask([deliver, o]() {
            deliver(o);
        });
    }).detach();
}

} // namespace ecef
