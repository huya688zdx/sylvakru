// UsbExclusiveNative 的 JNI 边界：句柄即 UsbIsoTransport*（Android 固定用
// usbdevfs 后端），本文件只做 Java 数组存取与参数钳制，传输逻辑见
// usb_iso_transport_usbdevfs.cpp。阶段3由 usb_exclusive_engine.cpp 拆分而来，
// JNI 方法名与签名不变。
#include <jni.h>
#include <android/log.h>

#include <algorithm>
#include <string>

#include "usb_iso_transport.h"

namespace {

constexpr const char* kTag = "SylvakruUsbExclusive";

sylvakru::UsbIsoTransport* fromHandle(jlong handle) {
    return reinterpret_cast<sylvakru::UsbIsoTransport*>(handle);
}

jstring nullableError(JNIEnv* env, const std::string& error) {
    if (error.empty()) {
        return nullptr;
    }
    __android_log_print(ANDROID_LOG_WARN, kTag, "%s", error.c_str());
    return env->NewStringUTF(error.c_str());
}

}  // namespace

extern "C" JNIEXPORT jlong JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeCreate(JNIEnv*, jobject) {
    return reinterpret_cast<jlong>(sylvakru::createUsbdevfsIsoTransport());
}

extern "C" JNIEXPORT void JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeDestroy(JNIEnv*, jobject, jlong handle) {
    delete fromHandle(handle);
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeOpen(
    JNIEnv* env,
    jobject,
    jlong handle,
    jint fd,
    jint interface_number,
    jint alternate_setting,
    jint endpoint_address,
    jint max_packet_size,
    jint feedback_endpoint_address,
    jint feedback_max_packet_size,
    jboolean interface_already_claimed) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return nullableError(env, "USB exclusive transport handle is invalid.");
    }
    return nullableError(env, transport->open(
        fd,
        interface_number,
        alternate_setting,
        endpoint_address,
        max_packet_size,
        feedback_endpoint_address,
        feedback_max_packet_size,
        interface_already_claimed == JNI_TRUE));
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeWritePcm(
    JNIEnv* env,
    jobject,
    jlong handle,
    jbyteArray bytes,
    jint length) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return nullableError(env, "USB exclusive transport handle is invalid.");
    }
    if (bytes == nullptr || length <= 0) {
        return nullptr;
    }

    const jsize array_length = env->GetArrayLength(bytes);
    const int safe_length = std::min<int>(length, array_length);
    auto* input = reinterpret_cast<uint8_t*>(env->GetByteArrayElements(bytes, nullptr));
    if (input == nullptr) {
        return nullableError(env, "Failed to access PCM buffer.");
    }

    const std::string error = transport->writePcm(input, safe_length);
    env->ReleaseByteArrayElements(bytes, reinterpret_cast<jbyte*>(input), JNI_ABORT);
    return nullableError(env, error);
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeWriteIsoPackets(
    JNIEnv* env,
    jobject,
    jlong handle,
    jbyteArray bytes,
    jintArray packet_lengths,
    jint packet_count) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return nullableError(env, "USB exclusive transport handle is invalid.");
    }
    if (bytes == nullptr || packet_lengths == nullptr || packet_count <= 0) {
        return nullptr;
    }

    const jsize array_length = env->GetArrayLength(bytes);
    const jsize lengths_length = env->GetArrayLength(packet_lengths);
    const int safe_packet_count = std::min<int>(
        std::min<int>(packet_count, lengths_length),
        sylvakru::kMaxIsoPacketsPerUrb);
    if (safe_packet_count <= 0) {
        return nullptr;
    }

    int safe_length = 0;
    jint stack_lengths[sylvakru::kMaxIsoPacketsPerUrb] = {};
    env->GetIntArrayRegion(packet_lengths, 0, safe_packet_count, stack_lengths);
    for (int i = 0; i < safe_packet_count; ++i) {
        if (stack_lengths[i] <= 0) {
            return nullableError(env, "USB exclusive iso packet length is invalid.");
        }
        safe_length += stack_lengths[i];
    }
    if (safe_length > array_length) {
        return nullableError(env, "USB exclusive iso packet data is shorter than packet lengths.");
    }

    auto* input = reinterpret_cast<uint8_t*>(env->GetByteArrayElements(bytes, nullptr));
    if (input == nullptr) {
        return nullableError(env, "Failed to access PCM buffer.");
    }

    const std::string error = transport->writeIsoPackets(
        input, safe_length, stack_lengths, safe_packet_count);
    env->ReleaseByteArrayElements(bytes, reinterpret_cast<jbyte*>(input), JNI_ABORT);
    return nullableError(env, error);
}

extern "C" JNIEXPORT jint JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeFeedbackFramesPerPacketQ16(
    JNIEnv*,
    jobject,
    jlong handle) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return 0;
    }
    return transport->feedbackFramesPerPacketQ16();
}

extern "C" JNIEXPORT jlongArray JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeTransportTelemetry(
    JNIEnv* env,
    jobject,
    jlong handle) {
    auto* transport = fromHandle(handle);
    jlong values[] = {0, 0, 0, 0};
    if (transport != nullptr) {
        long long telemetry[4] = {0, 0, 0, 0};
        transport->telemetry(telemetry);
        for (int i = 0; i < 4; ++i) {
            values[i] = static_cast<jlong>(telemetry[i]);
        }
    }
    jlongArray result = env->NewLongArray(4);
    if (result != nullptr) {
        env->SetLongArrayRegion(result, 0, 4, values);
    }
    return result;
}

extern "C" JNIEXPORT void JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeSetIsoPacketSize(
    JNIEnv*,
    jobject,
    jlong handle,
    jint packet_size) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return;
    }
    transport->setIsoPacketSize(packet_size);
}

extern "C" JNIEXPORT void JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeSetMaxPendingOutputUrbs(
    JNIEnv*,
    jobject,
    jlong handle,
    jint max_pending_urbs) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return;
    }
    transport->setMaxPendingOutputUrbs(max_pending_urbs);
}

extern "C" JNIEXPORT jstring JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeFlushOutput(
    JNIEnv* env,
    jobject,
    jlong handle) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return nullptr;
    }
    const std::string error = transport->flushOutput();
    if (error.empty()) {
        return nullptr;
    }
    return env->NewStringUTF(error.c_str());
}

extern "C" JNIEXPORT void JNICALL
Java_com_afalphy_sylvakru_UsbExclusiveNative_nativeClose(JNIEnv*, jobject, jlong handle) {
    auto* transport = fromHandle(handle);
    if (transport == nullptr) {
        return;
    }
    transport->close();
}
