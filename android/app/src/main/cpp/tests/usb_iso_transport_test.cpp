#include "usb_iso_transport.h"

#include <cassert>
#include <cstdio>

// 对拍原 usb_exclusive_engine.cpp 的内联逻辑：反馈端点解码
//（handleFeedbackUrb）与等时包长切分（submitIsoChunkLocked）。
// usbdevfs 后端本身依赖内核，无法宿主测试，真机播放验证。

namespace {

void feedbackThreeBytesDecodesAsUac1TenDotFourteen() {
    // UAC1 10.14：48.000 帧/包 → raw = 48 << 14 = 0x0C0000，小端 00 00 0C
    const uint8_t data[] = {0x00, 0x00, 0x0C};
    const auto decoded = sylvakru::decodeUsbFeedback(data, 3);
    assert(decoded.raw == 0x0C0000);
    // 左移 2 位对齐 Q16：48 << 16
    assert(decoded.frames_per_packet_q16 == (48 << 16));
}

void feedbackFourBytesDecodesAsUac2SixteenDotSixteen() {
    // UAC2 16.16：6.125 帧/包 → 0x00062000，小端 00 20 06 00
    const uint8_t data[] = {0x00, 0x20, 0x06, 0x00};
    const auto decoded = sylvakru::decodeUsbFeedback(data, 4);
    assert(decoded.raw == 0x00062000);
    // 已是 Q16，原样透传
    assert(decoded.frames_per_packet_q16 == 0x00062000);
}

void feedbackShortReadReturnsZero() {
    const uint8_t data[] = {0x12, 0x34};
    const auto decoded = sylvakru::decodeUsbFeedback(data, 2);
    assert(decoded.raw == 0);
    assert(decoded.frames_per_packet_q16 == 0);
    assert(sylvakru::decodeUsbFeedback(nullptr, 4).frames_per_packet_q16 == 0);
}

void feedbackFractionalUac1ValueKeepsFraction() {
    // 44.1kHz 全速：44.1 帧/包 → 10.14 raw = 0x0B0666（44.09985…），
    // 换算 Q16 后仍保留小数部分
    const uint8_t data[] = {0x66, 0x06, 0x0B};
    const auto decoded = sylvakru::decodeUsbFeedback(data, 3);
    assert(decoded.raw == 0x0B0666);
    assert(decoded.frames_per_packet_q16 == 0x0B0666 << 2);
    assert(decoded.frames_per_packet_q16 / 65536 == 44);
}

void effectivePacketSizeFallsBackToMaxPacket() {
    // 未配置（0）与配置过大都退到端点 maxPacketSize
    assert(sylvakru::effectiveIsoPacketSize(0, 512) == 512);
    assert(sylvakru::effectiveIsoPacketSize(-1, 512) == 512);
    assert(sylvakru::effectiveIsoPacketSize(1024, 512) == 512);
    assert(sylvakru::effectiveIsoPacketSize(192, 512) == 192);
}

void splitExactMultipleFillsEqualPackets() {
    int lengths[sylvakru::kMaxIsoPacketsPerUrb] = {};
    const int packets = sylvakru::splitIsoPacketLengths(192 * 4, 192, lengths);
    assert(packets == 4);
    for (int i = 0; i < packets; ++i) {
        assert(lengths[i] == 192);
    }
}

void splitRemainderGoesToLastPacket() {
    int lengths[sylvakru::kMaxIsoPacketsPerUrb] = {};
    const int packets = sylvakru::splitIsoPacketLengths(192 * 2 + 60, 192, lengths);
    assert(packets == 3);
    assert(lengths[0] == 192);
    assert(lengths[1] == 192);
    assert(lengths[2] == 60);
}

void splitShortLengthYieldsSinglePacket() {
    int lengths[sylvakru::kMaxIsoPacketsPerUrb] = {};
    const int packets = sylvakru::splitIsoPacketLengths(60, 192, lengths);
    assert(packets == 1);
    assert(lengths[0] == 60);
}

void splitCapsAtMaxPacketsPerUrb() {
    // 超出单 URB 容量只描述前 16 包（writePcm 分块保证不会出现，
    // 但语义与原实现一致：packets 钳到 kMaxIsoPacketsPerUrb）
    int lengths[sylvakru::kMaxIsoPacketsPerUrb] = {};
    const int packets =
        sylvakru::splitIsoPacketLengths(192 * (sylvakru::kMaxIsoPacketsPerUrb + 4), 192, lengths);
    assert(packets == sylvakru::kMaxIsoPacketsPerUrb);
    for (int i = 0; i < packets; ++i) {
        assert(lengths[i] == 192);
    }
}

}  // namespace

int main() {
    feedbackThreeBytesDecodesAsUac1TenDotFourteen();
    feedbackFourBytesDecodesAsUac2SixteenDotSixteen();
    feedbackShortReadReturnsZero();
    feedbackFractionalUac1ValueKeepsFraction();
    effectivePacketSizeFallsBackToMaxPacket();
    splitExactMultipleFillsEqualPackets();
    splitRemainderGoesToLastPacket();
    splitShortLengthYieldsSinglePacket();
    splitCapsAtMaxPacketsPerUrb();
    std::printf("usb_iso_transport_test: all tests passed\n");
    return 0;
}
