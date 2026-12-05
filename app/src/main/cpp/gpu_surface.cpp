#include <jni.h>
#include <android/log.h>
#include <android/native_window_jni.h>
#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <cmath>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>

#define GLOGI(...) __android_log_print(ANDROID_LOG_INFO, "BLGpuSurface", __VA_ARGS__)
#define GLOGE(...) __android_log_print(ANDROID_LOG_ERROR, "BLGpuSurface", __VA_ARGS__)

namespace {

struct GpuState {
    std::mutex mu;
    ANativeWindow* window = nullptr;
    EGLDisplay display = EGL_NO_DISPLAY;
    EGLSurface surface = EGL_NO_SURFACE;
    EGLContext context = EGL_NO_CONTEXT;
    int width = 0;
    int height = 0;
    int ipcSockFd = -1;
    std::string ipcSockPath;
    uint64_t frameCount = 0;
    bool ready = false;
};

GpuState g_gpu;

void closeIpcSocketLocked() {
    if (g_gpu.ipcSockFd >= 0) {
        close(g_gpu.ipcSockFd);
        g_gpu.ipcSockFd = -1;
    }
    if (!g_gpu.ipcSockPath.empty()) {
        unlink(g_gpu.ipcSockPath.c_str());
        g_gpu.ipcSockPath.clear();
    }
}

void destroyEglLocked() {
    g_gpu.ready = false;
    if (g_gpu.display != EGL_NO_DISPLAY) {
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
    closeIpcSocketLocked();
}

bool bindIpcSocketLocked(const std::string& path) {
    closeIpcSocketLocked();
    if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) return false;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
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
    return true;
}

}  // namespace

extern "C" JNIEXPORT jstring JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_initGpuSurface(
        JNIEnv* env, jobject /*thiz*/, jobject jsurface, jstring jsockPath) {
    std::lock_guard<std::mutex> lock(g_gpu.mu);
    destroyEglLocked();

    ANativeWindow* win = ANativeWindow_fromSurface(env, jsurface);
    if (!win) {
        return env->NewStringUTF("ERR: ANativeWindow_fromSurface uğursuz oldu");
    }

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

    eglSwapInterval(dpy, 1);

    g_gpu.window = win;
    g_gpu.display = dpy;
    g_gpu.surface = surf;
    g_gpu.context = ctx;
    eglQuerySurface(dpy, surf, EGL_WIDTH, &g_gpu.width);
    eglQuerySurface(dpy, surf, EGL_HEIGHT, &g_gpu.height);
    g_gpu.frameCount = 0;
    g_gpu.ready = true;

    const char* sp = jsockPath ? env->GetStringUTFChars(jsockPath, nullptr) : nullptr;
    std::string sockStr = sp ? sp : "";
    if (sp) env->ReleaseStringUTFChars(jsockPath, sp);
    const bool sockOk = bindIpcSocketLocked(sockStr);

    const char* vendor = reinterpret_cast<const char*>(glGetString(GL_VENDOR));
    const char* renderer = reinterpret_cast<const char*>(glGetString(GL_RENDERER));
    const char* version = reinterpret_cast<const char*>(glGetString(GL_VERSION));

    std::string info = std::string("OK|") +
                       (renderer ? renderer : "?") + " | " +
                       (version ? version : "?") + " | " +
                       std::to_string(g_gpu.width) + "x" + std::to_string(g_gpu.height) +
                       " | IPC:" + (sockOk ? "HAZIR" : "YOX") +
                       " (" + (vendor ? vendor : "?") + ")";
    GLOGI("GPU Surface hazır: %s", info.c_str());
    return env->NewStringUTF(info.c_str());
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_renderGpuFrame(JNIEnv* /*env*/, jobject /*thiz*/) {
    std::lock_guard<std::mutex> lock(g_gpu.mu);
    if (!g_gpu.ready || g_gpu.display == EGL_NO_DISPLAY) return JNI_FALSE;

    g_gpu.frameCount++;
    const float t = static_cast<float>(g_gpu.frameCount) * 0.025f;
    const float pulse = 0.06f + 0.04f * sinf(t);

    glViewport(0, 0, g_gpu.width, g_gpu.height);
    glClearColor(0.05f + pulse, 0.03f, 0.09f + pulse * 0.6f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    return eglSwapBuffers(g_gpu.display, g_gpu.surface) ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_destroyGpuSurface(JNIEnv* /*env*/, jobject /*thiz*/) {
    std::lock_guard<std::mutex> lock(g_gpu.mu);
    destroyEglLocked();
    GLOGI("GPU Surface bağlandı");
}
