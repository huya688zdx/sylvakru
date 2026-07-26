// 日志垫片：Android 走 logcat，其他平台（Linux 冒烟等）落到 stderr，
// 让 usbdevfs 后端等非 JNI 代码不直接依赖 <android/log.h>。
#ifndef SYLVAKRU_USB_LOG_H
#define SYLVAKRU_USB_LOG_H

#if defined(__ANDROID__)

#include <android/log.h>

#define SYLVAKRU_LOGD(tag, ...) \
    __android_log_print(ANDROID_LOG_DEBUG, tag, __VA_ARGS__)
#define SYLVAKRU_LOGI(tag, ...) \
    __android_log_print(ANDROID_LOG_INFO, tag, __VA_ARGS__)
#define SYLVAKRU_LOGW(tag, ...) \
    __android_log_print(ANDROID_LOG_WARN, tag, __VA_ARGS__)

#else

#include <cstdio>

#define SYLVAKRU_LOG_STDERR(level, tag, ...)          \
    do {                                              \
        std::fprintf(stderr, "%s/%s: ", level, tag);  \
        std::fprintf(stderr, __VA_ARGS__);            \
        std::fprintf(stderr, "\n");                   \
    } while (0)

#define SYLVAKRU_LOGD(tag, ...) SYLVAKRU_LOG_STDERR("D", tag, __VA_ARGS__)
#define SYLVAKRU_LOGI(tag, ...) SYLVAKRU_LOG_STDERR("I", tag, __VA_ARGS__)
#define SYLVAKRU_LOGW(tag, ...) SYLVAKRU_LOG_STDERR("W", tag, __VA_ARGS__)

#endif

#endif  // SYLVAKRU_USB_LOG_H
