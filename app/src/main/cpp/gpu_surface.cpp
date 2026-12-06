#include <jni.h>
#include <android/hardware_buffer.h>
#include <android/log.h>
#include <android/native_window_jni.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#define GLOGI(...) __android_log_print(ANDROID_LOG_INFO, "BLGpuSurface", __VA_ARGS__)
#define GLOGE(...) __android_log_print(ANDROID_LOG_ERROR, "BLGpuSurface", __VA_ARGS__)

#ifndef EGL_NATIVE_BUFFER_ANDROID
#define EGL_NATIVE_BUFFER_ANDROID 0x3140
#endif
#ifndef EGL_IMAGE_PRESERVED_KHR
#define EGL_IMAGE_PRESERVED_KHR 0x30D2
#endif

namespace {

typedef EGLClientBuffer (*pfn_eglGetNativeClientBufferANDROID)(const struct AHardwareBuffer *buffer);
typedef EGLImageKHR (*pfn_eglCreateImageKHR)(EGLDisplay dpy, EGLContext ctx, EGLenum target, EGLClientBuffer buffer, const EGLint *attrib_list);
typedef EGLBoolean (*pfn_eglDestroyImageKHR)(EGLDisplay dpy, EGLImageKHR image);
typedef void (*pfn_glEGLImageTargetTexture2DOES)(GLenum target, GLeglImageOES image);

const char* kVertShader = R"(#version 300 es
layout(location = 0) in vec2 aPos;
layout(location = 1) in vec2 aUv;
uniform float uFlipY;
out vec2 vUv;
void main() {
    vUv = vec2(aUv.x, mix(aUv.y, 1.0 - aUv.y, uFlipY));
    gl_Position = vec4(aPos, 0.0, 1.0);
}
)";

const char* kFragShader = R"(#version 300 es
precision mediump float;
in vec2 vUv;
uniform sampler2D uTex;
out vec4 fragColor;
void main() {
    fragColor = texture(uTex, vUv);
}
)";

struct GpuState {
    std::mutex mu;
    ANativeWindow* window = nullptr;
    EGLDisplay display = EGL_NO_DISPLAY;
    EGLSurface surface = EGL_NO_SURFACE;
    EGLContext context = EGL_NO_CONTEXT;
    GLuint program = 0;
    GLint uFlipYLoc = -1;
    GLuint tex = 0;
    GLuint vao = 0;
    GLuint vbo = 0;
    int width = 0;
    int height = 0;
    int ipcSockFd = -1;
    std::atomic<int> ipcClientFd{-1};
    std::string ipcSockPath;
    uint64_t frameCount = 0;
    std::atomic<uint64_t> gameFrameCount{0};
    bool ready = false;

    std::atomic<bool> ipcRunning{false};
    std::thread ipcThread;

    std::mutex frameMu;
    std::condition_variable frameCv;
    std::vector<uint8_t> pendingPixels;
    uint32_t pendingW = 0;
    uint32_t pendingH = 0;
    uint32_t texW = 0;
    uint32_t texH = 0;
    bool hasFrame = false;
    bool frameDirty = false;
    int inputSockFd = -1;

    // Zero-Copy AHardwareBuffer slots (double buffered)
    bool useAhb = false;
    int ahbActiveSlot = 0;
    AHardwareBuffer* pendingAhb[3] = { nullptr, nullptr, nullptr };
    bool pendingAhbDirty[3] = { false, false, false };
    AHardwareBuffer* boundAhb[3] = { nullptr, nullptr, nullptr };
    EGLImageKHR ahbImgs[3] = { EGL_NO_IMAGE_KHR, EGL_NO_IMAGE_KHR, EGL_NO_IMAGE_KHR };
    GLuint ahbTexs[3] = { 0, 0, 0 };

    pfn_eglGetNativeClientBufferANDROID fnGetNativeBuf = nullptr;
    pfn_eglCreateImageKHR fnCreateImg = nullptr;
    pfn_eglDestroyImageKHR fnDestroyImg = nullptr;
    pfn_glEGLImageTargetTexture2DOES fnImgTex = nullptr;
};

GpuState g_gpu;

GLuint compileShader(GLenum type, const char* src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, nullptr);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        glDeleteShader(s);
        return 0;
    }
    return s;
}

void initQuadResourcesLocked() {
    GLuint vs = compileShader(GL_VERTEX_SHADER, kVertShader);
    GLuint fs = compileShader(GL_FRAGMENT_SHADER, kFragShader);
    if (!vs || !fs) return;
    g_gpu.program = glCreateProgram();
    glAttachShader(g_gpu.program, vs);
    glAttachShader(g_gpu.program, fs);
    glLinkProgram(g_gpu.program);
    g_gpu.uFlipYLoc = glGetUniformLocation(g_gpu.program, "uFlipY");
    glDeleteShader(vs);
    glDeleteShader(fs);

    const float verts[] = {
        -1.f, -1.f, 0.f, 0.f,
         1.f, -1.f, 1.f, 0.f,
        -1.f,  1.f, 0.f, 1.f,
         1.f,  1.f, 1.f, 1.f,
    };
    glGenVertexArrays(1, &g_gpu.vao);
    glBindVertexArray(g_gpu.vao);
    glGenBuffers(1, &g_gpu.vbo);
    glBindBuffer(GL_ARRAY_BUFFER, g_gpu.vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), nullptr);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float),
                          reinterpret_cast<void*>(2 * sizeof(float)));
    glBindVertexArray(0);

    glGenTextures(1, &g_gpu.tex);
    glBindTexture(GL_TEXTURE_2D, g_gpu.tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

    glGenTextures(3, g_gpu.ahbTexs);
    for (int i = 0; i < 3; i++) {
        glBindTexture(GL_TEXTURE_2D, g_gpu.ahbTexs[i]);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    }

    g_gpu.fnGetNativeBuf = reinterpret_cast<pfn_eglGetNativeClientBufferANDROID>(
        eglGetProcAddress("eglGetNativeClientBufferANDROID"));
    g_gpu.fnCreateImg = reinterpret_cast<pfn_eglCreateImageKHR>(
        eglGetProcAddress("eglCreateImageKHR"));
    g_gpu.fnDestroyImg = reinterpret_cast<pfn_eglDestroyImageKHR>(
        eglGetProcAddress("eglDestroyImageKHR"));
    g_gpu.fnImgTex = reinterpret_cast<pfn_glEGLImageTargetTexture2DOES>(
        eglGetProcAddress("glEGLImageTargetTexture2DOES"));
}

bool readExact(int fd, void* dst, size_t len) {
    auto* p = static_cast<uint8_t*>(dst);
    size_t got = 0;
    while (got < len && g_gpu.ipcRunning.load()) {
        pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        int pr = poll(&pfd, 1, 200);
        if (pr == 0) continue;
        if (pr < 0) return false;
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    return got == len;
}

void ipcServerLoop(int listenFd) {
    GLOGI("IPC frame receiver başladı (Zero-Copy AHB + CPU fallback)");
    while (g_gpu.ipcRunning.load()) {
        pollfd pfd{};
        pfd.fd = listenFd;
        pfd.events = POLLIN;
        int pr = poll(&pfd, 1, 200);
        if (pr <= 0) continue;
        int client = accept(listenFd, nullptr, nullptr);
        if (client < 0) continue;
        g_gpu.ipcClientFd.store(client);
        GLOGI("IPC müştəri qoşuldu");

        while (g_gpu.ipcRunning.load()) {
            uint32_t hdr[2] = {0, 0};
            if (!readExact(client, hdr, sizeof(hdr))) break;

            if (hdr[0] == 0x41484231u) {
                // 'AHB1': Zero-Copy AHardwareBuffer registration
                const uint32_t slot = hdr[1] % 3u;
                uint32_t dims[2] = {0, 0};
                if (!readExact(client, dims, sizeof(dims))) break;
                AHardwareBuffer* ahb = nullptr;
                if (AHardwareBuffer_recvHandleFromUnixSocket(client, &ahb) != 0 || !ahb) {
                    GLOGE("AHardwareBuffer_recvHandleFromUnixSocket failed!");
                    break;
                }
                {
                    std::lock_guard<std::mutex> fl(g_gpu.frameMu);
                    if (g_gpu.pendingAhb[slot]) AHardwareBuffer_release(g_gpu.pendingAhb[slot]);
                    g_gpu.pendingAhb[slot] = ahb;
                    g_gpu.pendingAhbDirty[slot] = true;
                }
                GLOGI("Zero-Copy AHB slot %u alındı (%ux%u)", slot, dims[0], dims[1]);
                continue;
            }

            if (hdr[0] == 0x50525354u) {
                // 'PRST': Zero-Copy present notification (8 bytes!)
                const int slot = static_cast<int>(hdr[1] % 3u);
                {
                    std::lock_guard<std::mutex> fl(g_gpu.frameMu);
                    g_gpu.ahbActiveSlot = slot;
                    g_gpu.useAhb = true;
                    g_gpu.hasFrame = true;
                    g_gpu.frameDirty = true;
                    g_gpu.gameFrameCount.fetch_add(1, std::memory_order_relaxed);
                }
                g_gpu.frameCv.notify_one();
                continue;
            }

            // Legacy CPU pixel frame fallback (w <= 4096)
            const uint32_t w = hdr[0];
            const uint32_t h = hdr[1];
            if (w == 0 || h == 0 || w > 4096 || h > 4096) break;
            const size_t bytes = static_cast<size_t>(w) * static_cast<size_t>(h) * 4u;
            static std::vector<uint8_t> recvBuf;
            if (recvBuf.size() != bytes) recvBuf.resize(bytes);
            if (!readExact(client, recvBuf.data(), bytes)) break;
            {
                std::lock_guard<std::mutex> fl(g_gpu.frameMu);
                g_gpu.pendingPixels.swap(recvBuf);
                g_gpu.pendingW = w;
                g_gpu.pendingH = h;
                g_gpu.useAhb = false;
                g_gpu.hasFrame = true;
                g_gpu.frameDirty = true;
                g_gpu.gameFrameCount.fetch_add(1, std::memory_order_relaxed);
            }
            g_gpu.frameCv.notify_one();
        }
        g_gpu.ipcClientFd.store(-1);
        close(client);
    }
    GLOGI("IPC frame receiver dayandı");
}

void stopIpcLocked() {
    g_gpu.ipcRunning.store(false);
    g_gpu.frameCv.notify_all();
    int cfd = g_gpu.ipcClientFd.exchange(-1);
    if (cfd >= 0) shutdown(cfd, SHUT_RDWR);
    if (g_gpu.ipcSockFd >= 0) {
        shutdown(g_gpu.ipcSockFd, SHUT_RDWR);
        close(g_gpu.ipcSockFd);
        g_gpu.ipcSockFd = -1;
    }
    if (g_gpu.ipcThread.joinable()) g_gpu.ipcThread.join();
    if (!g_gpu.ipcSockPath.empty()) {
        unlink(g_gpu.ipcSockPath.c_str());
        g_gpu.ipcSockPath.clear();
    }
}

void destroyEglLocked() {
    g_gpu.ready = false;
    stopIpcLocked();
    if (g_gpu.display != EGL_NO_DISPLAY) {
        for (int i = 0; i < 3; i++) {
            if (g_gpu.ahbImgs[i] != EGL_NO_IMAGE_KHR && g_gpu.fnDestroyImg) {
                g_gpu.fnDestroyImg(g_gpu.display, g_gpu.ahbImgs[i]);
                g_gpu.ahbImgs[i] = EGL_NO_IMAGE_KHR;
            }
            if (g_gpu.ahbTexs[i]) { glDeleteTextures(1, &g_gpu.ahbTexs[i]); g_gpu.ahbTexs[i] = 0; }
            if (g_gpu.boundAhb[i]) { AHardwareBuffer_release(g_gpu.boundAhb[i]); g_gpu.boundAhb[i] = nullptr; }
        }
        if (g_gpu.tex) { glDeleteTextures(1, &g_gpu.tex); g_gpu.tex = 0; }
        if (g_gpu.vbo) { glDeleteBuffers(1, &g_gpu.vbo); g_gpu.vbo = 0; }
        if (g_gpu.vao) { glDeleteVertexArrays(1, &g_gpu.vao); g_gpu.vao = 0; }
        if (g_gpu.program) { glDeleteProgram(g_gpu.program); g_gpu.program = 0; }
        eglMakeCurrent(g_gpu.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (g_gpu.context != EGL_NO_CONTEXT) {
            eglDestroyContext(g_gpu.display, g_gpu.context);
            g_gpu.context = EGL_NO_CONTEXT;
        }
        if (g_gpu.surface != EGL_NO_SURFACE) {
            eglDestroySurface(g_gpu.display, g_gpu.surface);
            g_gpu.surface = EGL_NO_SURFACE;
        }
        eglTerminate(g_gpu.display);
        g_gpu.display = EGL_NO_DISPLAY;
    }
    if (g_gpu.window) {
        ANativeWindow_release(g_gpu.window);
        g_gpu.window = nullptr;
    }
    g_gpu.width = 0;
    g_gpu.height = 0;
    {
        std::lock_guard<std::mutex> fl(g_gpu.frameMu);
        for (int i = 0; i < 3; i++) {
            if (g_gpu.pendingAhb[i]) { AHardwareBuffer_release(g_gpu.pendingAhb[i]); g_gpu.pendingAhb[i] = nullptr; }
            g_gpu.pendingAhbDirty[i] = false;
        }
        g_gpu.pendingPixels.clear();
        g_gpu.useAhb = false;
        g_gpu.hasFrame = false;
        g_gpu.frameDirty = false;
        g_gpu.texW = 0;
        g_gpu.texH = 0;
    }
}

bool bindIpcSocketLocked(const std::string& path) {
    stopIpcLocked();
    if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) return false;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    unlink(path.c_str());
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);
    if (bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 || listen(fd, 4) != 0) {
        close(fd);
        return false;
    }
    g_gpu.ipcSockFd = fd;
    g_gpu.ipcSockPath = path;
    g_gpu.ipcRunning.store(true);
    g_gpu.ipcThread = std::thread(ipcServerLoop, fd);
    return true;
}

}  // namespace

extern "C" JNIEXPORT jstring JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_initGpuSurface(
        JNIEnv* env, jobject /*thiz*/, jobject jsurface, jstring jsockPath) {
    std::lock_guard<std::mutex> lock(g_gpu.mu);
    destroyEglLocked();

    ANativeWindow* win = ANativeWindow_fromSurface(env, jsurface);
    if (!win) return env->NewStringUTF("ERR: ANativeWindow_fromSurface uğursuz oldu");

    EGLDisplay dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, nullptr, nullptr)) {
        ANativeWindow_release(win);
        return env->NewStringUTF("ERR: eglInitialize uğursuz oldu");
    }

    const EGLint cfgAttribs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_DEPTH_SIZE, 24,
        EGL_NONE
    };
    EGLConfig config = nullptr;
    EGLint numConfigs = 0;
    if (!eglChooseConfig(dpy, cfgAttribs, &config, 1, &numConfigs) || numConfigs < 1) {
        eglTerminate(dpy);
        ANativeWindow_release(win);
        return env->NewStringUTF("ERR: eglChooseConfig (GLES3) tapılmadı");
    }

    EGLSurface surf = eglCreateWindowSurface(dpy, config, win, nullptr);
    if (surf == EGL_NO_SURFACE) {
        eglTerminate(dpy);
        ANativeWindow_release(win);
        return env->NewStringUTF("ERR: eglCreateWindowSurface uğursuz oldu");
    }

    const EGLint ctxAttribs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    EGLContext ctx = eglCreateContext(dpy, config, EGL_NO_CONTEXT, ctxAttribs);
    if (ctx == EGL_NO_CONTEXT) {
        eglDestroySurface(dpy, surf);
        eglTerminate(dpy);
        ANativeWindow_release(win);
        return env->NewStringUTF("ERR: eglCreateContext (GLES3) uğursuz oldu");
    }

    if (!eglMakeCurrent(dpy, surf, surf, ctx)) {
        eglDestroyContext(dpy, ctx);
        eglDestroySurface(dpy, surf);
        eglTerminate(dpy);
        ANativeWindow_release(win);
        return env->NewStringUTF("ERR: eglMakeCurrent uğursuz oldu");
    }

    eglSwapInterval(dpy, 0);

    g_gpu.window = win;
    g_gpu.display = dpy;
    g_gpu.surface = surf;
    g_gpu.context = ctx;
    eglQuerySurface(dpy, surf, EGL_WIDTH, &g_gpu.width);
    eglQuerySurface(dpy, surf, EGL_HEIGHT, &g_gpu.height);
    initQuadResourcesLocked();
    g_gpu.frameCount = 0;
    g_gpu.gameFrameCount.store(0, std::memory_order_relaxed);
    g_gpu.ready = true;

    const char* sp = jsockPath ? env->GetStringUTFChars(jsockPath, nullptr) : nullptr;
    std::string sockStr = sp ? sp : "";
    if (sp) env->ReleaseStringUTFChars(jsockPath, sp);
    const bool sockOk = bindIpcSocketLocked(sockStr);

    const char* renderer = reinterpret_cast<const char*>(glGetString(GL_RENDERER));
    std::string info = std::string("OK|") +
                       (renderer ? renderer : "?") + " | " +
                       std::to_string(g_gpu.width) + "x" + std::to_string(g_gpu.height) +
                       " | IPC:" + (sockOk ? "HAZIR" : "YOX");
    GLOGI("GPU Surface hazır: %s", info.c_str());
    return env->NewStringUTF(info.c_str());
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_renderGpuFrame(JNIEnv* /*env*/, jobject /*thiz*/) {
    {
        std::unique_lock<std::mutex> fl(g_gpu.frameMu);
        if (g_gpu.hasFrame && !g_gpu.frameDirty && g_gpu.ipcRunning.load()) {
            g_gpu.frameCv.wait_for(fl, std::chrono::milliseconds(100), [] {
                return g_gpu.frameDirty || !g_gpu.ipcRunning.load();
            });
        }
        if (g_gpu.hasFrame && !g_gpu.frameDirty) {
            return g_gpu.ready ? JNI_TRUE : JNI_FALSE;
        }
    }
    std::lock_guard<std::mutex> lock(g_gpu.mu);
    if (!g_gpu.ready || g_gpu.display == EGL_NO_DISPLAY) return JNI_FALSE;

    g_gpu.frameCount++;
    glViewport(0, 0, g_gpu.width, g_gpu.height);

    GLuint activeTex = 0;
    {
        std::lock_guard<std::mutex> fl(g_gpu.frameMu);
        if (g_gpu.useAhb && g_gpu.program && g_gpu.fnGetNativeBuf && g_gpu.fnCreateImg && g_gpu.fnImgTex) {
            for (int i = 0; i < 3; i++) {
                if (g_gpu.pendingAhbDirty[i] && g_gpu.pendingAhb[i]) {
                    if (g_gpu.ahbImgs[i] != EGL_NO_IMAGE_KHR && g_gpu.fnDestroyImg) {
                        g_gpu.fnDestroyImg(g_gpu.display, g_gpu.ahbImgs[i]);
                        g_gpu.ahbImgs[i] = EGL_NO_IMAGE_KHR;
                    }
                    if (g_gpu.boundAhb[i]) AHardwareBuffer_release(g_gpu.boundAhb[i]);
                    g_gpu.boundAhb[i] = g_gpu.pendingAhb[i];
                    g_gpu.pendingAhb[i] = nullptr;
                    g_gpu.pendingAhbDirty[i] = false;

                    EGLClientBuffer cb = g_gpu.fnGetNativeBuf(g_gpu.boundAhb[i]);
                    const EGLint attrs[] = { EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE };
                    if (cb) {
                        g_gpu.ahbImgs[i] = g_gpu.fnCreateImg(
                            g_gpu.display, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID, cb, attrs);
                        if (g_gpu.ahbImgs[i] != EGL_NO_IMAGE_KHR) {
                            glBindTexture(GL_TEXTURE_2D, g_gpu.ahbTexs[i]);
                            g_gpu.fnImgTex(GL_TEXTURE_2D, g_gpu.ahbImgs[i]);
                        }
                    }
                }
            }
            int s = g_gpu.ahbActiveSlot % 3;
            if (g_gpu.ahbImgs[s] != EGL_NO_IMAGE_KHR) {
                activeTex = g_gpu.ahbTexs[s];
            }
            g_gpu.frameDirty = false;
        } else if (g_gpu.hasFrame && g_gpu.tex && g_gpu.program) {
            if (g_gpu.frameDirty && !g_gpu.pendingPixels.empty()) {
                glBindTexture(GL_TEXTURE_2D, g_gpu.tex);
                if (g_gpu.texW == g_gpu.pendingW && g_gpu.texH == g_gpu.pendingH) {
                    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0,
                                    static_cast<GLsizei>(g_gpu.pendingW),
                                    static_cast<GLsizei>(g_gpu.pendingH),
                                    GL_RGBA, GL_UNSIGNED_BYTE, g_gpu.pendingPixels.data());
                } else {
                    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA,
                                 static_cast<GLsizei>(g_gpu.pendingW),
                                 static_cast<GLsizei>(g_gpu.pendingH),
                                 0, GL_RGBA, GL_UNSIGNED_BYTE, g_gpu.pendingPixels.data());
                    g_gpu.texW = g_gpu.pendingW;
                    g_gpu.texH = g_gpu.pendingH;
                }
                g_gpu.frameDirty = false;
            }
            activeTex = g_gpu.tex;
        }
    }

    if (activeTex != 0) {
        glUseProgram(g_gpu.program);
        if (g_gpu.uFlipYLoc >= 0) glUniform1f(g_gpu.uFlipYLoc, g_gpu.useAhb ? 1.0f : 0.0f);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, activeTex);
        glBindVertexArray(g_gpu.vao);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        glBindVertexArray(0);
    } else {
        const float t = static_cast<float>(g_gpu.frameCount) * 0.025f;
        const float pulse = 0.05f + 0.03f * sinf(t);
        glClearColor(0.05f + pulse, 0.03f, 0.09f + pulse * 0.6f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
    }

    return eglSwapBuffers(g_gpu.display, g_gpu.surface) ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_getGameFrameCount(JNIEnv* /*env*/, jobject /*thiz*/) {
    return static_cast<jlong>(g_gpu.gameFrameCount.load(std::memory_order_relaxed));
}

extern "C" JNIEXPORT void JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_destroyGpuSurface(JNIEnv* /*env*/, jobject /*thiz*/) {
    std::lock_guard<std::mutex> lock(g_gpu.mu);
    destroyEglLocked();
    GLOGI("GPU Surface bağlandı");
}

extern "C" JNIEXPORT void JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_sendInputEvent(
        JNIEnv* env, jobject /*thiz*/, jstring jsockPath, jint type, jint code, jint value) {
    if (!jsockPath) return;
    const char* path = env->GetStringUTFChars(jsockPath, nullptr);
    if (!path || !path[0]) {
        if (path) env->ReleaseStringUTFChars(jsockPath, path);
        return;
    }
    if (g_gpu.inputSockFd < 0) {
        g_gpu.inputSockFd = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    }
    if (g_gpu.inputSockFd >= 0) {
        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
        int32_t pkt[3] = { static_cast<int32_t>(type), static_cast<int32_t>(code), static_cast<int32_t>(value) };
        sendto(g_gpu.inputSockFd, pkt, sizeof(pkt), MSG_DONTWAIT,
               reinterpret_cast<sockaddr*>(&addr), sizeof(addr));
    }
    env->ReleaseStringUTFChars(jsockPath, path);
}
