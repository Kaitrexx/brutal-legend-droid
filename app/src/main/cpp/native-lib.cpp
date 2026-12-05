#include <jni.h>
#include <android/log.h>
#include <dlfcn.h>
#include <vulkan/vulkan.h>

#include <cstdint>
#include <string>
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
