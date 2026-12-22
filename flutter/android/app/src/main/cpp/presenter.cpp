// The engine's side of EnginePresenter.kt: lends fotufilm.h's presenter hardware buffers to write
// a photograph into, and hands each written one to Kotlin to show. A buffer in half floats keeps
// the light above white that an HDR print carries. Built by tools/build-android-engine.sh.
#include <android/hardware_buffer.h>
#include <android/hardware_buffer_jni.h>
#include <dlfcn.h>
#include <jni.h>

#include <atomic>

#include "fotufilm.h"

namespace {

struct Presenter {
    JavaVM *vm = nullptr;
    jobject host = nullptr;
    jmethodID present = nullptr;
};

std::atomic<float> gHeadroom{1.0f};

/// This thread's JNI environment; a thread attached here is detached as it ends.
JNIEnv *environment(JavaVM *vm) {
    struct Attached {
        JavaVM *vm = nullptr;
        ~Attached() {
            if (vm) vm->DetachCurrentThread();
        }
    };
    thread_local Attached attached;
    JNIEnv *env = nullptr;
    if (vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6) == JNI_OK) return env;
    if (vm->AttachCurrentThreadAsDaemon(&env, nullptr) != JNI_OK) return nullptr;
    attached.vm = vm;
    return env;
}

float headroom(void *) { return gHeadroom.load(std::memory_order_relaxed); }

int32_t acquire(void *, uint32_t width, uint32_t height, int32_t format,
                fotufilm_surface *surface) {
    const bool deep = format == FOTUFILM_SURFACE_RGBA16F_EXTENDED_LINEAR_P3;
    if (!surface || (!deep && format != FOTUFILM_SURFACE_RGBA8_DISPLAY_P3)) return FOTUFILM_ERROR;
    AHardwareBuffer_Desc wanted{};
    wanted.width = width;
    wanted.height = height;
    wanted.layers = 1;
    wanted.format = deep ? AHARDWAREBUFFER_FORMAT_R16G16B16A16_FLOAT
                         : AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM;
    wanted.usage = AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN | AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE;
    AHardwareBuffer *buffer = nullptr;
    if (AHardwareBuffer_allocate(&wanted, &buffer) != 0) return FOTUFILM_ERROR;
    void *pixels = nullptr;
    if (AHardwareBuffer_lock(buffer, AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN, -1, nullptr,
                             &pixels) != 0 || !pixels) {
        AHardwareBuffer_release(buffer);
        return FOTUFILM_ERROR;
    }
    AHardwareBuffer_Desc made{};
    AHardwareBuffer_describe(buffer, &made);
    surface->width = width;
    surface->height = height;
    surface->format = format;
    surface->pixels = pixels;
    surface->row_bytes = static_cast<size_t>(made.stride) * (deep ? 8 : 4);
    surface->native = buffer;
    surface->host = buffer;
    return FOTUFILM_OK;
}

uint64_t present(void *context, const char *layer, const fotufilm_surface *surface,
                 const char *info) {
    auto *presenter = static_cast<Presenter *>(context);
    if (!surface || !surface->host) return 0;
    auto *buffer = static_cast<AHardwareBuffer *>(surface->host);
    AHardwareBuffer_unlock(buffer, nullptr);
    JNIEnv *env = environment(presenter->vm);
    if (!env || env->PushLocalFrame(8) != 0) {
        AHardwareBuffer_release(buffer);
        return 0;
    }
    // The Java object holds the buffer from here.
    jobject shared = AHardwareBuffer_toHardwareBuffer(env, buffer);
    AHardwareBuffer_release(buffer);
    jlong frame = 0;
    if (shared) {
        frame = env->CallLongMethod(
            presenter->host, presenter->present, env->NewStringUTF(layer ? layer : ""), shared,
            static_cast<jint>(surface->width), static_cast<jint>(surface->height),
            static_cast<jboolean>(surface->format == FOTUFILM_SURFACE_RGBA16F_EXTENDED_LINEAR_P3),
            env->NewStringUTF(info ? info : "{}"));
    }
    if (env->ExceptionCheck()) {
        env->ExceptionDescribe();
        env->ExceptionClear();
        frame = 0;
    }
    env->PopLocalFrame(nullptr);
    return static_cast<uint64_t>(frame);
}

void discard(void *, const fotufilm_surface *surface) {
    if (!surface || !surface->host) return;
    auto *buffer = static_cast<AHardwareBuffer *>(surface->host);
    AHardwareBuffer_unlock(buffer, nullptr);
    AHardwareBuffer_release(buffer);
}

}  // namespace

extern "C" JNIEXPORT jboolean JNICALL
Java_com_muastudio_fotufilm_flutter_EnginePresenter_nativeAttach(JNIEnv *env, jobject self,
                                                                 jlong engine) {
    // Dart has the library open already.
    void *library = dlopen("libfotufilm.so", RTLD_NOW);
    if (!library || !engine) return JNI_FALSE;
    using SetPresenter = void (*)(fotufilm_engine *, const fotufilm_presenter *);
    auto set = reinterpret_cast<SetPresenter>(dlsym(library, "fotufilm_engine_set_presenter"));
    if (!set) return JNI_FALSE;
    auto *presenter = new Presenter;  // As long as the engine, which outlives the screen.
    if (env->GetJavaVM(&presenter->vm) != JNI_OK) return JNI_FALSE;
    presenter->host = env->NewGlobalRef(self);
    presenter->present = env->GetMethodID(
        env->GetObjectClass(self), "present",
        "(Ljava/lang/String;Landroid/hardware/HardwareBuffer;IIZLjava/lang/String;)J");
    if (!presenter->host || !presenter->present) return JNI_FALSE;
    fotufilm_presenter callbacks{};
    callbacks.context = presenter;
    callbacks.headroom = headroom;
    callbacks.acquire = acquire;
    callbacks.present = present;
    callbacks.discard = discard;
    set(reinterpret_cast<fotufilm_engine *>(engine), &callbacks);
    return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_muastudio_fotufilm_flutter_EnginePresenter_nativeHeadroom(JNIEnv *, jobject,
                                                                   jfloat headroom) {
    gHeadroom.store(headroom, std::memory_order_relaxed);
}
