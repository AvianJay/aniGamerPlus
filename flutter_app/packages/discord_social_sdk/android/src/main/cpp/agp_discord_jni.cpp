// JNI glue between NativeBridge.java and the shared presence core.
//
// Strings cross JNI as UTF-8 byte arrays: JNI's NewStringUTF/GetStringUTFChars
// use "modified UTF-8", which mangles characters outside the BMP (emoji in
// display names or titles).
#include <jni.h>

#include <memory>
#include <string>

#include "agp_discord_core.h"

namespace {

JavaVM* g_vm = nullptr;

JNIEnv* Env() {
  JNIEnv* env = nullptr;
  if (g_vm == nullptr) return nullptr;
  if (g_vm->GetEnv(reinterpret_cast<void**>(&env), JNI_VERSION_1_6) == JNI_OK) return env;
  // Callbacks only run inside RunCallbacks on the Java main thread, so this is
  // a fallback that should never be needed.
  if (g_vm->AttachCurrentThread(&env, nullptr) != JNI_OK) return nullptr;
  return env;
}

std::string ToString(JNIEnv* env, jbyteArray bytes) {
  if (bytes == nullptr) return {};
  const jsize length = env->GetArrayLength(bytes);
  std::string value(static_cast<size_t>(length), '\0');
  if (length > 0) {
    env->GetByteArrayRegion(bytes, 0, length, reinterpret_cast<jbyte*>(value.data()));
  }
  return value;
}

// Returns nullptr (read as "" on the Java side) if the allocation fails; the
// OutOfMemoryError is cleared so later JNI calls stay legal.
jbyteArray ToBytes(JNIEnv* env, const std::string& value) {
  jbyteArray bytes = env->NewByteArray(static_cast<jsize>(value.size()));
  if (bytes == nullptr) {
    env->ExceptionClear();
    return nullptr;
  }
  if (!value.empty()) {
    env->SetByteArrayRegion(bytes, 0, static_cast<jsize>(value.size()),
                            reinterpret_cast<const jbyte*>(value.data()));
  }
  return bytes;
}

jmethodID Method(JNIEnv* env, jclass type, const char* name, const char* signature) {
  jmethodID method = env->GetMethodID(type, name, signature);
  if (method == nullptr) env->ExceptionClear();
  return method;
}

class JniEvents final : public agp_discord::Events {
 public:
  JniEvents(JNIEnv* env, jobject target) : target_(env->NewGlobalRef(target)) {
    jclass type = env->GetObjectClass(target);
    // Method() clears a NoSuchMethodError, so each lookup runs without a
    // pending exception; valid() reports any that failed.
    on_status_ = Method(env, type, "onNativeStatus", "(III)V");
    on_expiring_ = Method(env, type, "onNativeTokenExpiring", "()V");
    on_tokens_ = Method(env, type, "onNativeTokens", "(JZIIIZF[B[B[B[BI)V");
    on_user_ = Method(env, type, "onNativeUser", "(JZIIIZF[B[B[B)V");
    on_done_ = Method(env, type, "onNativeDone", "(JZIIIZF[B)V");
    env->DeleteLocalRef(type);
  }

  ~JniEvents() override {
    if (JNIEnv* env = Env()) env->DeleteGlobalRef(target_);
  }

  bool valid() const { return on_status_ && on_expiring_ && on_tokens_ && on_user_ && on_done_; }

  void OnStatus(int32_t status, int32_t error, int32_t detail) override {
    JNIEnv* env = Env();
    if (!env) return;
    env->CallVoidMethod(target_, on_status_, status, error, detail);
    Clear(env);
  }

  void OnTokenExpiring() override {
    JNIEnv* env = Env();
    if (!env) return;
    env->CallVoidMethod(target_, on_expiring_);
    Clear(env);
  }

  void OnTokens(int64_t request, const agp_discord::Outcome& o,
                const agp_discord::Tokens& tokens) override {
    JNIEnv* env = Env();
    if (!env) return;
    jbyteArray message = ToBytes(env, o.message);
    jbyteArray access = ToBytes(env, tokens.access_token);
    jbyteArray refresh = ToBytes(env, tokens.refresh_token);
    jbyteArray scope = ToBytes(env, tokens.scope);
    env->CallVoidMethod(target_, on_tokens_, static_cast<jlong>(request), o.ok, o.type,
                        o.http_status, o.error_code, o.retryable, o.retry_after, message,
                        access, refresh, scope, tokens.expires_in);
    Clear(env);
    env->DeleteLocalRef(message);
    env->DeleteLocalRef(access);
    env->DeleteLocalRef(refresh);
    env->DeleteLocalRef(scope);
  }

  void OnUser(int64_t request, const agp_discord::Outcome& o, const std::string& id,
              const std::string& name) override {
    JNIEnv* env = Env();
    if (!env) return;
    jbyteArray message = ToBytes(env, o.message);
    jbyteArray user_id = ToBytes(env, id);
    jbyteArray user_name = ToBytes(env, name);
    env->CallVoidMethod(target_, on_user_, static_cast<jlong>(request), o.ok, o.type,
                        o.http_status, o.error_code, o.retryable, o.retry_after, message,
                        user_id, user_name);
    Clear(env);
    env->DeleteLocalRef(message);
    env->DeleteLocalRef(user_id);
    env->DeleteLocalRef(user_name);
  }

  void OnDone(int64_t request, const agp_discord::Outcome& o) override {
    JNIEnv* env = Env();
    if (!env) return;
    jbyteArray message = ToBytes(env, o.message);
    env->CallVoidMethod(target_, on_done_, static_cast<jlong>(request), o.ok, o.type,
                        o.http_status, o.error_code, o.retryable, o.retry_after, message);
    Clear(env);
    env->DeleteLocalRef(message);
  }

 private:
  // A Java exception must not stay pending across further JNI calls.
  static void Clear(JNIEnv* env) {
    if (env->ExceptionCheck()) env->ExceptionClear();
  }

  jobject target_;
  jmethodID on_status_ = nullptr;
  jmethodID on_expiring_ = nullptr;
  jmethodID on_tokens_ = nullptr;
  jmethodID on_user_ = nullptr;
  jmethodID on_done_ = nullptr;
};

struct Handle {
  std::unique_ptr<JniEvents> events;
  std::unique_ptr<agp_discord::Core> core;
};

Handle* FromLong(jlong value) { return reinterpret_cast<Handle*>(value); }

}  // namespace

extern "C" {

JNIEXPORT jint JNI_OnLoad(JavaVM* vm, void*) {
  g_vm = vm;
  return JNI_VERSION_1_6;
}

JNIEXPORT jlong JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeCreate(
    JNIEnv* env, jobject self, jlong application_id) {
  auto handle = std::make_unique<Handle>();
  handle->events = std::make_unique<JniEvents>(env, self);
  if (!handle->events->valid()) {
    if (env->ExceptionCheck()) env->ExceptionClear();
    return 0;
  }
  handle->core = std::make_unique<agp_discord::Core>(static_cast<uint64_t>(application_id),
                                                     handle->events.get());
  return reinterpret_cast<jlong>(handle.release());
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeDestroy(
    JNIEnv*, jobject, jlong handle) {
  Handle* value = FromLong(handle);
  if (value == nullptr) return;
  value->core.reset();
  value->events.reset();
  delete value;
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeRunCallbacks(
    JNIEnv*, jclass) {
  agp_discord::Core::RunCallbacks();
}

JNIEXPORT jbyteArray JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeVersion(
    JNIEnv* env, jclass) {
  return ToBytes(env, agp_discord::Core::Version());
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeAuthorize(
    JNIEnv*, jobject, jlong handle, jlong request) {
  FromLong(handle)->core->Authorize(request);
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeAbortAuthorize(
    JNIEnv*, jobject, jlong handle) {
  FromLong(handle)->core->AbortAuthorize();
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeRefreshToken(
    JNIEnv* env, jobject, jlong handle, jlong request, jbyteArray token) {
  FromLong(handle)->core->RefreshToken(request, ToString(env, token));
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeFetchCurrentUser(
    JNIEnv* env, jobject, jlong handle, jlong request, jbyteArray token) {
  FromLong(handle)->core->FetchCurrentUser(request, ToString(env, token));
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeConnect(
    JNIEnv* env, jobject, jlong handle, jlong request, jbyteArray token) {
  FromLong(handle)->core->Connect(request, ToString(env, token));
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeDisconnect(
    JNIEnv*, jobject, jlong handle) {
  FromLong(handle)->core->Disconnect();
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeRevokeToken(
    JNIEnv* env, jobject, jlong handle, jlong request, jbyteArray token) {
  FromLong(handle)->core->RevokeToken(request, ToString(env, token));
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeUpdatePresence(
    JNIEnv* env, jobject, jlong handle, jlong request, jint type, jbyteArray name,
    jbyteArray details, jbyteArray state, jbyteArray large_image, jbyteArray large_text,
    jlong start_ms, jlong end_ms) {
  agp_discord::Presence presence;
  presence.type = type;
  presence.name = ToString(env, name);
  presence.details = ToString(env, details);
  presence.state = ToString(env, state);
  presence.large_image = ToString(env, large_image);
  presence.large_text = ToString(env, large_text);
  presence.start_ms = start_ms > 0 ? static_cast<uint64_t>(start_ms) : 0;
  presence.end_ms = end_ms > 0 ? static_cast<uint64_t>(end_ms) : 0;
  FromLong(handle)->core->UpdatePresence(request, presence);
}

JNIEXPORT void JNICALL Java_tw_avianjay_discord_1social_1sdk_NativeBridge_nativeClearPresence(
    JNIEnv*, jobject, jlong handle) {
  FromLong(handle)->core->ClearPresence();
}

}  // extern "C"
