#include <jni.h>
#include <android/log.h>
#include <dlfcn.h>
#include <vulkan/vulkan.h>

#include <fcntl.h>
#include <poll.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#define LOG_TAG "BLDroid"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)

namespace {

struct VulkanInfo {
    uint32_t apiVersion = 0;   // 0 = dəstəklənmir
    std::string detail;        // cihaz adı və ya xətanın səbəbi
};

// libvulkan.so dinamik yüklənir: Vulkan olmayan cihazda crash olmur.
VulkanInfo probeVulkan() {
    VulkanInfo info;

    void* lib = dlopen("libvulkan.so", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        info.detail = "libvulkan.so tapılmadı";
        return info;
    }

    auto getInstanceProc = reinterpret_cast<PFN_vkGetInstanceProcAddr>(
            dlsym(lib, "vkGetInstanceProcAddr"));
    if (!getInstanceProc) {
        info.detail = "vkGetInstanceProcAddr tapılmadı";
        return info;
    }

    auto createInstance = reinterpret_cast<PFN_vkCreateInstance>(
            getInstanceProc(VK_NULL_HANDLE, "vkCreateInstance"));
    if (!createInstance) {
        info.detail = "vkCreateInstance tapılmadı";
        return info;
    }

    VkApplicationInfo app{};
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.pApplicationName = "BrutalLegendDroid";
    app.apiVersion = VK_API_VERSION_1_0;

    VkInstanceCreateInfo createInfo{};
    createInfo.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    createInfo.pApplicationInfo = &app;

    VkInstance instance = VK_NULL_HANDLE;
    if (createInstance(&createInfo, nullptr, &instance) != VK_SUCCESS || !instance) {
        info.detail = "Vulkan instance yaradıla bilmədi";
        return info;
    }

    auto destroyInstance = reinterpret_cast<PFN_vkDestroyInstance>(
            getInstanceProc(instance, "vkDestroyInstance"));
    auto enumDevices = reinterpret_cast<PFN_vkEnumeratePhysicalDevices>(
            getInstanceProc(instance, "vkEnumeratePhysicalDevices"));
    auto getProps = reinterpret_cast<PFN_vkGetPhysicalDeviceProperties>(
            getInstanceProc(instance, "vkGetPhysicalDeviceProperties"));

    uint32_t count = 0;
    if (enumDevices && getProps &&
        enumDevices(instance, &count, nullptr) == VK_SUCCESS && count > 0) {
        std::vector<VkPhysicalDevice> devices(count);
        enumDevices(instance, &count, devices.data());
        if (count > 0 && devices[0]) {
            VkPhysicalDeviceProperties props{};
            getProps(devices[0], &props);
            info.apiVersion = props.apiVersion;
            info.detail = props.deviceName;
        }
    }
    if (info.apiVersion == 0) {
        info.detail = "Vulkan fiziki cihazı tapılmadı";
    }

    if (destroyInstance) destroyInstance(instance, nullptr);
    return info;
}

const VulkanInfo& vulkanInfo() {
    static const VulkanInfo cached = probeVulkan();
    return cached;
}


// ---------------------------------------------------------------------------
// 32-bit ELF analizatoru (Mərhələ 2): Box86 üçün lazım olan DT_NEEDED siyahısı
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct Ehdr32 {
    uint8_t e_ident[16];
    uint16_t e_type, e_machine;
    uint32_t e_version, e_entry, e_phoff, e_shoff, e_flags;
    uint16_t e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx;
};
struct Phdr32 {
    uint32_t p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_flags, p_align;
};
struct Dyn32 {
    int32_t d_tag;
    uint32_t d_val;
};
#pragma pack(pop)
static_assert(sizeof(Ehdr32) == 52, "Ehdr32 ölçüsü səhvdir");
static_assert(sizeof(Phdr32) == 32, "Phdr32 ölçüsü səhvdir");
static_assert(sizeof(Dyn32) == 8, "Dyn32 ölçüsü səhvdir");

bool preadFull(int fd, void* buf, size_t len, uint64_t off) {
    auto* p = static_cast<uint8_t*>(buf);
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, p + done, len - done, static_cast<off_t>(off + done));
        if (n <= 0) return false;
        done += static_cast<size_t>(n);
    }
    return true;
}

std::string inspectElfFd(int fd) {
    std::string out;
    auto line = [&](const std::string& s) { out += s; out += '\n'; };

    struct stat st{};
    if (fstat(fd, &st) != 0) return "XƏTA: fstat uğursuz oldu\n";
    line("Fayl ölçüsü: " + std::to_string(static_cast<long long>(st.st_size)) + " bayt");

    Ehdr32 eh{};
    if (!preadFull(fd, &eh, sizeof(eh), 0)) {
        line("XƏTA: ELF başlığı oxunmadı (fayl çox kiçikdir)");
        return out;
    }
    if (eh.e_ident[0] != 0x7f || eh.e_ident[1] != 'E' || eh.e_ident[2] != 'L' ||
        eh.e_ident[3] != 'F') {
        line("XƏTA: ELF faylı deyil (magic uyğun gəlmir)");
        return out;
    }

    const int cls = eh.e_ident[4];
    const int data = eh.e_ident[5];
    line(std::string("EI_CLASS: ") + (cls == 1 ? "ELFCLASS32 (32-bit) [OK]"
                                       : cls == 2 ? "ELFCLASS64 (64-bit) [UYĞUN DEYİL]"
                                                  : "naməlum"));
    line(std::string("EI_DATA: ") + (data == 1 ? "little-endian [OK]"
                                     : data == 2 ? "big-endian [UYĞUN DEYİL]"
                                                 : "naməlum"));
    const bool isX86 = eh.e_machine == 3;  // EM_386
    line("e_machine: " + std::to_string(eh.e_machine) +
         (isX86 ? " (EM_386, x86 32-bit) [OK]" : " [x86 32-bit DEYİL]"));
    line(std::string("e_type: ") + (eh.e_type == 2 ? "ET_EXEC"
                                    : eh.e_type == 3 ? "ET_DYN (PIE/shared)"
                                                     : std::to_string(eh.e_type)));
    char entry[32];
    snprintf(entry, sizeof(entry), "0x%x", eh.e_entry);
    line(std::string("Entry point: ") + entry);

    if (cls != 1 || data != 1 || !isX86) {
        line("NƏTİCƏ: bu, 32-bit x86 Linux ELF deyil. Box86 ilə işləməz.");
        return out;
    }
    if (eh.e_phentsize != sizeof(Phdr32) || eh.e_phnum == 0 || eh.e_phnum > 256) {
        line("XƏTA: program header cədvəli səhvdir");
        return out;
    }

    std::vector<Phdr32> phs(eh.e_phnum);
    if (!preadFull(fd, phs.data(), phs.size() * sizeof(Phdr32), eh.e_phoff)) {
        line("XƏTA: program header-lər oxunmadı");
        return out;
    }

    std::vector<Phdr32> loads;
    Phdr32 dyn{};
    bool hasDyn = false;
    std::string interp;
    for (const Phdr32& ph : phs) {
        if (ph.p_type == 1) {  // PT_LOAD
            loads.push_back(ph);
        } else if (ph.p_type == 2) {  // PT_DYNAMIC
            dyn = ph;
            hasDyn = true;
        } else if (ph.p_type == 3 && ph.p_filesz > 0 && ph.p_filesz <= 256) {  // PT_INTERP
            char b[257] = {};
            if (preadFull(fd, b, ph.p_filesz, ph.p_offset)) interp = b;
        }
    }
    if (!interp.empty()) line("Interpreter: " + interp);

    if (!hasDyn) {
        line("PT_DYNAMIC yoxdur: statik ELF (DT_NEEDED yoxdur)");
        return out;
    }

    const uint32_t dynSize = std::min<uint32_t>(dyn.p_filesz, 1u << 20);
    std::vector<Dyn32> dyns(dynSize / sizeof(Dyn32));
    if (dyns.empty() ||
        !preadFull(fd, dyns.data(), dyns.size() * sizeof(Dyn32), dyn.p_offset)) {
        line("XƏTA: .dynamic bölməsi oxunmadı");
        return out;
    }

    std::vector<uint32_t> needed;
    uint32_t strtabVa = 0, strsz = 0, sonameOff = 0, rpathOff = 0, runpathOff = 0;
    bool hasStrtab = false, hasSoname = false, hasRpath = false, hasRunpath = false;
    for (const Dyn32& d : dyns) {
        if (d.d_tag == 0) break;  // DT_NULL
        switch (d.d_tag) {
            case 1:  needed.push_back(d.d_val); break;                       // DT_NEEDED
            case 5:  strtabVa = d.d_val; hasStrtab = true; break;           // DT_STRTAB
            case 10: strsz = d.d_val; break;                                 // DT_STRSZ
            case 14: sonameOff = d.d_val; hasSoname = true; break;          // DT_SONAME
            case 15: rpathOff = d.d_val; hasRpath = true; break;            // DT_RPATH
            case 29: runpathOff = d.d_val; hasRunpath = true; break;        // DT_RUNPATH
            default: break;
        }
    }

    uint64_t strOff = 0;
    bool mapped = false;
    if (hasStrtab) {
        for (const Phdr32& l : loads) {
            if (strtabVa >= l.p_vaddr && static_cast<uint64_t>(strtabVa) <
                                              static_cast<uint64_t>(l.p_vaddr) + l.p_filesz) {
                strOff = static_cast<uint64_t>(l.p_offset) + (strtabVa - l.p_vaddr);
                mapped = true;
                break;
            }
        }
    }
    if (!mapped || strsz == 0 || strsz > (4u << 20)) {
        line("XƏTA: .dynstr tapılmadı və ya səhvdir");
        return out;
    }
    std::vector<char> tab(static_cast<size_t>(strsz) + 1, 0);
    if (!preadFull(fd, tab.data(), strsz, strOff)) {
        line("XƏTA: .dynstr oxunmadı");
        return out;
    }
    auto nameAt = [&](uint32_t o) -> std::string {
        if (o >= strsz) return "<ofset xaricindədir>";
        return std::string(&tab[o]);
    };

    line("DT_NEEDED (" + std::to_string(needed.size()) + "):");
    for (uint32_t o : needed) line("  - " + nameAt(o));
    if (hasSoname) line("DT_SONAME: " + nameAt(sonameOff));
    if (hasRpath) line("DT_RPATH: " + nameAt(rpathOff));
    if (hasRunpath) line("DT_RUNPATH: " + nameAt(runpathOff));
    line("NƏTİCƏ: 32-bit x86 ELF təsdiqləndi.");
    return out;
}

std::string inspectElfPath(const std::string& path) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return "XƏTA: fayl açılmadı: " + path + " (" + strerror(errno) + ")\n";
    std::string r = inspectElfFd(fd);
    close(fd);
    return r;
}

// ---------------------------------------------------------------------------
// stdout/stderr -> pipe -> JNI callback (Mərhələ 2)
// ---------------------------------------------------------------------------
JavaVM* g_vm = nullptr;
jobject g_listener = nullptr;
jmethodID g_onLog = nullptr;
int g_pipe[2] = {-1, -1};
int g_saved[2] = {-1, -1};
std::thread g_thread;
std::atomic<bool> g_running{false};

// JNI NewStringUTF yalnız düzgün UTF-8 qəbul edir; səhv baytlar '?' ilə əvəz olunur.
std::string sanitizeUtf8(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    size_t i = 0;
    const size_t n = s.size();
    while (i < n) {
        const unsigned char c = static_cast<unsigned char>(s[i]);
        if (c < 0x80) {
            if (c == '\n' || c == '\t' || c >= 0x20) out.push_back(static_cast<char>(c));
            else out.push_back('?');
            i++;
        } else if (c >= 0xC2 && c <= 0xDF && i + 1 < n &&
                   (static_cast<unsigned char>(s[i + 1]) & 0xC0) == 0x80) {
            out.append(s, i, 2);
            i += 2;
        } else if (c >= 0xE0 && c <= 0xEF && i + 2 < n &&
                   (static_cast<unsigned char>(s[i + 1]) & 0xC0) == 0x80 &&
                   (static_cast<unsigned char>(s[i + 2]) & 0xC0) == 0x80) {
            const unsigned char c1 = static_cast<unsigned char>(s[i + 1]);
            if ((c == 0xE0 && c1 < 0xA0) || (c == 0xED && c1 >= 0xA0)) {
                out.push_back('?');
                i++;
            } else {
                out.append(s, i, 3);
                i += 3;
            }
        } else {
            out.push_back('?');
            i++;
        }
    }
    return out;
}

void emitLine(JNIEnv* env, const std::string& raw) {
    std::string line = raw;
    while (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty()) return;
    const std::string safe = sanitizeUtf8(line);
    jstring js = env->NewStringUTF(safe.c_str());
    if (js) {
        env->CallVoidMethod(g_listener, g_onLog, js);
        env->DeleteLocalRef(js);
    }
    if (env->ExceptionCheck()) env->ExceptionClear();
}

void pipeReader() {
    JNIEnv* env = nullptr;
    if (g_vm->AttachCurrentThread(&env, nullptr) != JNI_OK) return;

    std::string pending;
    char buf[4096];
    const int fd = g_pipe[0];
    while (true) {
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        const int r = poll(&pfd, 1, 200);
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) {  // newline gəlməyən natamam sətri də göstər
            if (!pending.empty()) {
                emitLine(env, pending);
                pending.clear();
            }
            continue;
        }
        if (pfd.revents & POLLIN) {
            const ssize_t n = read(fd, buf, sizeof(buf));
            if (n > 0) {
                pending.append(buf, static_cast<size_t>(n));
                size_t pos;
                while ((pos = pending.find('\n')) != std::string::npos) {
                    emitLine(env, pending.substr(0, pos));
                    pending.erase(0, pos + 1);
                }
            } else if (n == 0) {
                break;
            } else if (errno != EINTR && errno != EAGAIN) {
                break;
            }
        } else if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) {
            break;
        }
    }
    if (!pending.empty()) emitLine(env, pending);
    g_vm->DetachCurrentThread();
}

void restoreStdStreams() {
    fflush(stdout);
    fflush(stderr);
    for (int i = 0; i < 2; i++) {
        const int target = i == 0 ? STDOUT_FILENO : STDERR_FILENO;
        if (g_saved[i] >= 0) {
            dup2(g_saved[i], target);
            close(g_saved[i]);
            g_saved[i] = -1;
        } else {
            close(target);
        }
    }
}

}  // namespace

extern "C" JNIEXPORT jstring JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_getAbiInfo(JNIEnv* env, jobject /*thiz*/) {
#if defined(__aarch64__)
    const char* abi = "arm64-v8a";
#elif defined(__arm__)
    const char* abi = "armeabi-v7a";
#elif defined(__x86_64__)
    const char* abi = "x86_64";
#else
    const char* abi = "unknown";
#endif
    std::string s = std::string("ABI: ") + abi +
                    " | NDK API " + std::to_string(__ANDROID_API__) +
                    " | clang " + std::to_string(__clang_major__);
    LOGI("%s", s.c_str());
    return env->NewStringUTF(s.c_str());
}

extern "C" JNIEXPORT jint JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_getVulkanApiVersion(JNIEnv* /*env*/, jobject /*thiz*/) {
    return static_cast<jint>(vulkanInfo().apiVersion);
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_getVulkanDetail(JNIEnv* env, jobject /*thiz*/) {
    return env->NewStringUTF(vulkanInfo().detail.c_str());
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_inspectElf(JNIEnv* env, jobject /*thiz*/, jstring jpath) {
    const char* p = env->GetStringUTFChars(jpath, nullptr);
    std::string path = p ? p : "";
    if (p) env->ReleaseStringUTFChars(jpath, p);
    return env->NewStringUTF(sanitizeUtf8(inspectElfPath(path)).c_str());
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_inspectElfFd(JNIEnv* env, jobject /*thiz*/, jint fd) {
    return env->NewStringUTF(sanitizeUtf8(inspectElfFd(fd)).c_str());
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_startLogPipe(JNIEnv* env, jobject /*thiz*/, jobject listener) {
    if (g_running.load()) return JNI_TRUE;
    if (env->GetJavaVM(&g_vm) != JNI_OK) return JNI_FALSE;

    jclass cls = env->FindClass("com/kaitrexx/brutallegend/LogListener");
    if (!cls) {
        env->ExceptionClear();
        return JNI_FALSE;
    }
    g_onLog = env->GetMethodID(cls, "onNativeLog", "(Ljava/lang/String;)V");
    env->DeleteLocalRef(cls);
    if (!g_onLog) {
        env->ExceptionClear();
        return JNI_FALSE;
    }

    if (pipe(g_pipe) != 0) return JNI_FALSE;
    fcntl(g_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(g_pipe[1], F_SETFD, FD_CLOEXEC);

    setvbuf(stdout, nullptr, _IOLBF, 0);
    setvbuf(stderr, nullptr, _IONBF, 0);
    fflush(stdout);
    fflush(stderr);
    g_saved[0] = dup(STDOUT_FILENO);
    g_saved[1] = dup(STDERR_FILENO);
    dup2(g_pipe[1], STDOUT_FILENO);
    dup2(g_pipe[1], STDERR_FILENO);

    g_listener = env->NewGlobalRef(listener);
    g_running.store(true);
    g_thread = std::thread(pipeReader);
    LOGI("stdout/stderr pipe başladıldı");
    return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_stopLogPipe(JNIEnv* env, jobject /*thiz*/) {
    if (!g_running.exchange(false)) return;
    restoreStdStreams();
    if (g_pipe[1] >= 0) {
        close(g_pipe[1]);
        g_pipe[1] = -1;
    }
    if (g_thread.joinable()) g_thread.join();
    if (g_pipe[0] >= 0) {
        close(g_pipe[0]);
        g_pipe[0] = -1;
    }
    if (g_listener) {
        env->DeleteGlobalRef(g_listener);
        g_listener = nullptr;
    }
}

extern "C" JNIEXPORT void JNICALL
Java_com_kaitrexx_brutallegend_NativeBridge_runPipeSelfTest(JNIEnv* /*env*/, jobject /*thiz*/) {
    printf("[stdout] printf testi: native -> pipe -> konsol işləyir (ə ı ö ü ş ç ğ)\n");
    fflush(stdout);
    fprintf(stderr, "[stderr] fprintf testi: xəta axını da tutulur\n");
    std::thread([] {
        printf("[stdout] başqa thread-dən də yazmaq mümkündür\n");
        fflush(stdout);
    }).join();
}
