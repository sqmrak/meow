#include "brighton_performance.h"
#include "brighton_jit.h"
#include <android/log.h>
#include <stdlib.h>

static JavaVM *java_vm;
static jclass performance_class;
static jmethodID begin_method, work_method, pause_method, finish_method;

struct thread_performance {
    JNIEnv *env;
    jobject object;
    int attached;
    int failed;
};

static int clear_exception(JNIEnv *env) {
    if (!(*env)->ExceptionCheck(env)) return 0;
    (*env)->ExceptionDescribe(env);
    (*env)->ExceptionClear(env);
    __android_log_print(ANDROID_LOG_WARN, "Brighton", "ADPF callback failed");
    return 1;
}

static void *begin_work(int32_t tid, int64_t target_ns) {
    struct thread_performance *state = calloc(1, sizeof(*state));
    if (!state) {
        __android_log_print(ANDROID_LOG_WARN, "Brighton", "ADPF thread state allocation failed");
        return NULL;
    }
    jint result = (*java_vm)->GetEnv(java_vm, (void **)&state->env, JNI_VERSION_1_6);
    if (result == JNI_EDETACHED) {
        /* art names an anonymous thread Thread-N, the report's per-thread cpu table needs to know this one */
        JavaVMAttachArgs arguments = {JNI_VERSION_1_6, "brighton-ios", NULL};
        result = (*java_vm)->AttachCurrentThread(java_vm, &state->env, &arguments);
        state->attached = result == JNI_OK;
    }
    if (result != JNI_OK) {
        __android_log_print(ANDROID_LOG_WARN, "Brighton", "ADPF thread attach failed: %d", result);
        free(state);
        return NULL;
    }
    JNIEnv *env = state->env;
    jobject local = (*env)->CallStaticObjectMethod(env, performance_class, begin_method, (jint)tid, (jlong)target_ns);
    int failed = clear_exception(env);
    if (!failed && local) {
        state->object = (*env)->NewGlobalRef(env, local);
        failed = clear_exception(env);
        if (!state->object) {
            (*env)->CallVoidMethod(env, local, finish_method);
            clear_exception(env);
        }
    }
    if (local) (*env)->DeleteLocalRef(env, local);
    failed |= clear_exception(env);
    if (failed || !state->object) {
        if (state->object) (*env)->DeleteGlobalRef(env, state->object);
        if (state->attached) (*java_vm)->DetachCurrentThread(java_vm);
        free(state);
        return NULL;
    }
    return state;
}

static void report_work(void *opaque, int64_t actual_ns, int64_t target_ns) {
    struct thread_performance *state = opaque;
    if (state->failed) return;
    (*state->env)->CallVoidMethod(state->env, state->object, work_method, (jlong)actual_ns, (jlong)target_ns);
    state->failed = clear_exception(state->env);
}

static void pause_work(void *opaque) {
    struct thread_performance *state = opaque;
    if (state->failed) return;
    (*state->env)->CallVoidMethod(state->env, state->object, pause_method);
    state->failed = clear_exception(state->env);
}

static void finish_work(void *opaque) {
    struct thread_performance *state = opaque;
    (*state->env)->CallVoidMethod(state->env, state->object, finish_method);
    clear_exception(state->env);
    (*state->env)->DeleteGlobalRef(state->env, state->object);
    if (state->attached) (*java_vm)->DetachCurrentThread(java_vm);
    free(state);
}

void brighton_performance_install(JavaVM *vm, JNIEnv *env) {
    jclass local = (*env)->FindClass(env, "dev/brighton/BrightonThreadPerformance");
    if (clear_exception(env) || !local) return;
    begin_method = (*env)->GetStaticMethodID(env, local, "begin", "(IJ)Ldev/brighton/BrightonThreadPerformance;");
    if (clear_exception(env)) goto unavailable;
    work_method = (*env)->GetMethodID(env, local, "work", "(JJ)V");
    if (clear_exception(env)) goto unavailable;
    pause_method = (*env)->GetMethodID(env, local, "pause", "()V");
    if (clear_exception(env)) goto unavailable;
    finish_method = (*env)->GetMethodID(env, local, "finish", "()V");
    if (clear_exception(env)) goto unavailable;
    int failed = clear_exception(env);
    if (!failed) performance_class = (*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    failed |= clear_exception(env);
    if (failed || !performance_class || !begin_method || !work_method || !pause_method || !finish_method) return;
    java_vm = vm;
    brighton_thread_set_hooks(begin_work, report_work, pause_work, finish_work);
    return;
unavailable:
    (*env)->DeleteLocalRef(env, local);
}
