// USB 等时传输的平台无关纯计算：反馈解码与包长切分。
// 数值行为与原 usb_exclusive_engine.cpp 内联逻辑逐位一致，
// 对拍测试见 tests/usb_iso_transport_test.cpp。
#include "usb_iso_transport.h"

#include <algorithm>

namespace sylvakru {

UsbFeedbackDecode decodeUsbFeedback(const uint8_t* data, int actual_length) {
    UsbFeedbackDecode decoded;
    if (data == nullptr || actual_length < 3) {
        return decoded;
    }
    for (int i = 0; i < std::min(actual_length, 4); ++i) {
        decoded.raw |= static_cast<int>(data[i]) << (i * 8);
    }
    // 4 字节及以上是 UAC2 的 16.16，本身就是 Q16；3 字节是 UAC1 的 10.14，
    // 左移 2 位对齐到 Q16
    decoded.frames_per_packet_q16 =
        actual_length >= 4 ? decoded.raw : decoded.raw << 2;
    return decoded;
}

int effectiveIsoPacketSize(int configured_packet_size, int max_packet_size) {
    return configured_packet_size > 0
        ? std::min(configured_packet_size, max_packet_size)
        : max_packet_size;
}

int splitIsoPacketLengths(int length, int iso_packet_size, int* out_lengths) {
    const int packets = std::max(
        1,
        std::min(kMaxIsoPacketsPerUrb, (length + iso_packet_size - 1) / iso_packet_size));
    int remaining = length;
    for (int i = 0; i < packets; ++i) {
        out_lengths[i] = std::min(iso_packet_size, remaining);
        remaining -= out_lengths[i];
    }
    return packets;
}

}  // namespace sylvakru
