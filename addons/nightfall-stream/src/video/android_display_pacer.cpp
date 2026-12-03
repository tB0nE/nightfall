#include "android_display_pacer.h"
#ifdef __ANDROID__
#include <jni.h>
#include <atomic>
#include <mutex>
#include <unordered_map>

extern JavaVM *nightfall_get_jvm();
extern jclass nightfall_get_godot_app_class();

struct DisplayPacerState {
    std::atomic<bool> enabled{true};
    std::function<void(int64_t)> tick;
};
namespace {
std::mutex registry_mutex;
std::unordered_map<int64_t,std::weak_ptr<DisplayPacerState>> registry;
std::atomic<int64_t> next_token{1};
struct JniScope {
    JavaVM *vm=nightfall_get_jvm();
    JNIEnv *env=nullptr;
    bool attached=false;
    JniScope() {
        if (!vm) return;
        const auto status=vm->GetEnv(reinterpret_cast<void **>(&env),JNI_VERSION_1_6);
        if(status==JNI_EDETACHED) attached=vm->AttachCurrentThread(&env,nullptr)==JNI_OK;
    }
    ~JniScope() { if(attached) vm->DetachCurrentThread(); }
};
void clear_error(JNIEnv *env) { if(env->ExceptionCheck()) env->ExceptionClear(); }
}

extern "C" JNIEXPORT void JNICALL Java_com_godot_game_GodotApp_displayPacingTick(
        JNIEnv *,jclass,jlong token,jlong frame_time) {
    std::shared_ptr<DisplayPacerState> state;
    {
        std::lock_guard<std::mutex> lock(registry_mutex);
        auto found=registry.find(token);
        if(found!=registry.end()) state=found->second.lock();
    }
    if(state && state->enabled.load()) state->tick(frame_time);
}

AndroidDisplayPacer::~AndroidDisplayPacer() { stop(); }

bool AndroidDisplayPacer::start(std::function<void(int64_t)> tick) {
    stop();
    JniScope jni;
    const auto env=jni.env;
    const auto cls=nightfall_get_godot_app_class();
    if(!env || !cls) return false;
    const auto start=env->GetStaticMethodID(cls,"startDisplayPacer","(J)Ljava/lang/Object;");
    if(!start) { clear_error(env); return false; }
    state_=std::make_shared<DisplayPacerState>(); state_->tick=std::move(tick);
    token_=next_token.fetch_add(1);
    {
        std::lock_guard<std::mutex> lock(registry_mutex);
        registry[token_]=state_;
    }
    jobject object=env->CallStaticObjectMethod(cls,start,static_cast<jlong>(token_));
    if(env->ExceptionCheck() || !object) { clear_error(env); stop(); return false; }
    object_=env->NewGlobalRef(object);
    if(!object_) {
        clear_error(env);
        auto close=env->GetStaticMethodID(cls,"stopDisplayPacer","(Ljava/lang/Object;)V");
        if(close) env->CallStaticVoidMethod(cls,close,object);
        clear_error(env);
    }
    env->DeleteLocalRef(object);
    if(!object_) { stop(); return false; }
    return true;
}

void AndroidDisplayPacer::stop() {
    if(state_) state_->enabled.store(false);
    {
        std::lock_guard<std::mutex> lock(registry_mutex);
        if(token_) registry.erase(token_);
    }
    token_=0; state_.reset();
    if(!object_) return;
    JniScope jni;
    if(jni.env) {
        const auto cls=nightfall_get_godot_app_class();
        auto close=cls ? jni.env->GetStaticMethodID(cls,"stopDisplayPacer","(Ljava/lang/Object;)V") : nullptr;
        if(close) jni.env->CallStaticVoidMethod(cls,close,reinterpret_cast<jobject>(object_));
        clear_error(jni.env);
        jni.env->DeleteGlobalRef(reinterpret_cast<jobject>(object_));
    }
    object_=nullptr;
}
#endif
