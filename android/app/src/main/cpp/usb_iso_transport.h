// USB 等时输出传输后端抽象：阶段3从 usb_exclusive_engine.cpp 拆分。
// - 本头文件与 usb_iso_transport.cpp 为平台无关部分（接口 + 纯计算助手），
//   反馈解码/包长切分的数值行为改动必须先过 usb_iso_transport_test 对拍；
// - usbdevfs 后端（Android/Linux）见 usb_iso_transport_usbdevfs.cpp；
// - 桌面独占（WASAPI/CoreAudio）不走本接口，各自用系统独占 API；
//   Linux 冒烟可加 libusb 后端（libusb_wrap_sys_device 同样接受 fd）。
#ifndef SYLVAKRU_USB_ISO_TRANSPORT_H
#define SYLVAKRU_USB_ISO_TRANSPORT_H

#include <cstdint>
#include <string>

namespace sylvakru {

// 单个 URB/传输最多承载的等时包数（usbdevfs 与 libusb 语义一致）
inline constexpr int kMaxIsoPacketsPerUrb = 16;
inline constexpr int kDefaultMaxPendingUrbs = 8;
inline constexpr int kAbsoluteMaxPendingUrbs = 512;

// 反馈端点解码结果：raw 为小端拼出的原始寄存器值（仅日志用），
// frames_per_packet_q16 为换算成 Q16.16 的每包帧数（无效时为 0）
struct UsbFeedbackDecode {
    int raw = 0;
    int frames_per_packet_q16 = 0;
};

// 解码异步反馈端点回读：
// - actual_length >= 4：UAC2 16.16 格式，原样即 Q16；
// - actual_length == 3：UAC1 10.14 格式，左移 2 位换算成 Q16；
// - actual_length < 3：数据不完整，返回全 0（调用方跳过本次更新）
UsbFeedbackDecode decodeUsbFeedback(const uint8_t* data, int actual_length);

// 生效的等时包大小：未配置（<=0）时退到端点 maxPacketSize，配置过大时钳制
int effectiveIsoPacketSize(int configured_packet_size, int max_packet_size);

// 把 length 字节切成至多 kMaxIsoPacketsPerUrb 个等时包长（写入 out_lengths，
// 容量必须 >= kMaxIsoPacketsPerUrb），返回包数。length 超出单个 URB 容量时
// 只描述前 kMaxIsoPacketsPerUrb 包（调用方需先按 URB 容量分块）
int splitIsoPacketLengths(int length, int iso_packet_size, int* out_lengths);

// 等时输出传输后端接口。所有方法线程安全（实现内部自锁）；
// 返回 std::string 的方法以空串表示成功、非空为英文错误信息（沿用原约定）。
// open 的 fd 语义由后端定义：usbdevfs 为已授权的设备节点 fd（后端内部 dup，
// 不接管调用方 fd）；Android 上由 UsbDeviceConnection 提供。
class UsbIsoTransport {
public:
    virtual ~UsbIsoTransport() = default;

    virtual std::string open(
        int fd,
        int interface_number,
        int alternate_setting,
        int endpoint_address,
        int max_packet_size,
        int feedback_endpoint_address,
        int feedback_max_packet_size,
        bool interface_already_claimed) = 0;

    // 把 data 按当前等时包大小分块提交；每次提交后非阻塞收回已完成传输，
    // 在途传输达到上限时阻塞等待（背压节奏与原实现一致）
    virtual std::string writePcm(const uint8_t* data, int length) = 0;

    // 按调用方给定的逐包长度提交单个 URB（反馈驱动的精确包长路径）
    virtual std::string writeIsoPackets(
        const uint8_t* data,
        int length,
        const int* packet_lengths,
        int packet_count) = 0;

    // 最近一次有效反馈换算的每包帧数（Q16.16），尚无反馈时为 0
    virtual int feedbackFramesPerPacketQ16() = 0;

    // 收回已完成传输后写出遥测 [在途等时包数, 累计等时包数, 在途输出URB数,
    // 等时错误计数]；values 容量必须 >= 4
    virtual void telemetry(long long values[4]) = 0;

    virtual void setIsoPacketSize(int packet_size) = 0;

    virtual void setMaxPendingOutputUrbs(int max_pending_urbs) = 0;

    // 丢弃并收回全部在途输出传输（反馈传输保留并自动重挂），用于 seek/暂停
    virtual std::string flushOutput() = 0;

    virtual void close() = 0;
};

// usbdevfs 后端工厂（Android/Linux），调用方持有并 delete
UsbIsoTransport* createUsbdevfsIsoTransport();

}  // namespace sylvakru

#endif  // SYLVAKRU_USB_ISO_TRANSPORT_H
