// UsbIsoTransport 的 usbdevfs 后端（Android/Linux）：URB 提交/收回/丢弃、
// 接口 claim、altsetting 切换。由阶段3从 usb_exclusive_engine.cpp 原样平移，
// 各方法与原 g_*/Transport 全局实现逐一对应、行为不变；
// 平台无关的反馈解码与包长切分在 usb_iso_transport.cpp。
#include <errno.h>
#include <fcntl.h>
#include <linux/usbdevice_fs.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <mutex>
#include <string>
#include <vector>

#include "usb_iso_transport.h"
#include "usb_log.h"

namespace sylvakru {
namespace {

constexpr const char* kTag = "SylvakruUsbExclusive";

struct PendingUrb {
    usbdevfs_urb* urb;
    uint8_t* buffer;
    int length;
    int packets;
    bool feedback;
};

long long monotonicMillis() {
    timespec now = {};
    clock_gettime(CLOCK_MONOTONIC, &now);
    return static_cast<long long>(now.tv_sec) * 1000LL + now.tv_nsec / 1000000LL;
}

std::string errorMessage(const char* action) {
    return std::string(action) + " failed: " + strerror(errno);
}

void freePendingUrb(PendingUrb pending) {
    free(pending.buffer);
    free(pending.urb);
}

class UsbdevfsIsoTransport : public UsbIsoTransport {
public:
    ~UsbdevfsIsoTransport() override {
        std::lock_guard<std::mutex> lock(mutex_);
        closeLocked();
    }

    std::string open(
        int fd,
        int interface_number,
        int alternate_setting,
        int endpoint_address,
        int max_packet_size,
        int feedback_endpoint_address,
        int feedback_max_packet_size,
        bool interface_already_claimed) override {
        std::lock_guard<std::mutex> lock(mutex_);
        closeLocked();

        SYLVAKRU_LOGI(
            kTag,
            "open requested fd=%d interface=%d alt=%d endpoint=0x%x maxPacket=%d",
            fd,
            interface_number,
            alternate_setting,
            endpoint_address,
            max_packet_size);

        const int duplicated = dup(fd);
        if (duplicated < 0) {
            return errorMessage("dup");
        }

        fd_ = duplicated;
        interface_number_ = interface_number;
        endpoint_address_ = endpoint_address;
        max_packet_size_ = max_packet_size;
        feedback_endpoint_address_ = feedback_endpoint_address;
        feedback_packet_size_ = feedback_max_packet_size;

        if (interface_already_claimed) {
            SYLVAKRU_LOGI(
                kTag,
                "USB interface already claimed by UsbDeviceConnection interface=%d",
                interface_number_);
        } else {
            const auto claim_error = claimInterfaceLocked();
            if (!claim_error.empty()) {
                closeLocked();
                return claim_error;
            }
        }

        usbdevfs_setinterface set_interface = {};
        set_interface.interface = static_cast<unsigned int>(interface_number);
        set_interface.altsetting = static_cast<unsigned int>(alternate_setting);
        if (ioctl(fd_, USBDEVFS_SETINTERFACE, &set_interface) < 0) {
            const auto error = errorMessage("USBDEVFS_SETINTERFACE");
            closeLocked();
            return error;
        }
        SYLVAKRU_LOGI(
            kTag,
            "USBDEVFS_SETINTERFACE ok interface=%d alt=%d",
            interface_number,
            alternate_setting);

        if (feedback_endpoint_address_ != 0 && feedback_packet_size_ > 0) {
            const auto feedback_error = submitFeedbackLocked();
            if (!feedback_error.empty()) {
                SYLVAKRU_LOGW(kTag, "%s", feedback_error.c_str());
            } else {
                SYLVAKRU_LOGI(
                    kTag,
                    "USB feedback endpoint armed endpoint=0x%x maxPacket=%d",
                    feedback_endpoint_address_,
                    feedback_packet_size_);
            }
        }

        return {};
    }

    std::string writePcm(const uint8_t* data, int length) override {
        if (data == nullptr || length <= 0) {
            return {};
        }
        std::lock_guard<std::mutex> lock(mutex_);
        const int iso_packet_size =
            effectiveIsoPacketSize(iso_packet_size_, max_packet_size_);
        const int max_chunk = std::max(1, iso_packet_size * kMaxIsoPacketsPerUrb);
        std::string error;
        int offset = 0;
        while (offset < length && error.empty()) {
            const int chunk = std::min(max_chunk, length - offset);
            error = submitIsoChunkLocked(data + offset, chunk);
            offset += chunk;
        }
        if (error.empty() && write_log_count_ < 5) {
            ++write_log_count_;
            SYLVAKRU_LOGD(
                kTag,
                "writePcm submitted %d bytes to endpoint=0x%x isoPacket=%d",
                length,
                endpoint_address_,
                iso_packet_size_);
        }
        return error;
    }

    std::string writeIsoPackets(
        const uint8_t* data,
        int length,
        const int* packet_lengths,
        int packet_count) override {
        std::lock_guard<std::mutex> lock(mutex_);
        const auto error =
            submitIsoPacketsLocked(data, length, packet_lengths, packet_count);
        if (error.empty() && write_log_count_ < 5) {
            ++write_log_count_;
            SYLVAKRU_LOGD(
                kTag,
                "writeIsoPackets submitted %d bytes packets=%d endpoint=0x%x",
                length,
                packet_count,
                endpoint_address_);
        }
        return error;
    }

    int feedbackFramesPerPacketQ16() override {
        std::lock_guard<std::mutex> lock(mutex_);
        return feedback_frames_per_packet_q16_;
    }

    void telemetry(long long values[4]) override {
        std::lock_guard<std::mutex> lock(mutex_);
        if (fd_ >= 0) {
            reapCompletedLocked();
        }
        long long pending_iso_packets = 0;
        long long pending_output_urbs = 0;
        for (const auto& pending : pending_urbs_) {
            if (!pending.feedback) {
                pending_iso_packets += pending.packets;
                ++pending_output_urbs;
            }
        }
        values[0] = pending_iso_packets;
        values[1] = total_iso_packets_;
        values[2] = pending_output_urbs;
        values[3] = iso_error_count_;
    }

    void setIsoPacketSize(int packet_size) override {
        std::lock_guard<std::mutex> lock(mutex_);
        iso_packet_size_ = std::max(0, std::min(packet_size, max_packet_size_));
        SYLVAKRU_LOGI(kTag, "iso packet size set to %d bytes", iso_packet_size_);
    }

    void setMaxPendingOutputUrbs(int max_pending_urbs) override {
        std::lock_guard<std::mutex> lock(mutex_);
        max_pending_urbs_ = std::max(
            kDefaultMaxPendingUrbs,
            std::min(max_pending_urbs, kAbsoluteMaxPendingUrbs));
        SYLVAKRU_LOGI(kTag, "max pending output URBs set to %d", max_pending_urbs_);
    }

    std::string flushOutput() override {
        std::lock_guard<std::mutex> lock(mutex_);
        return flushOutputLocked();
    }

    void close() override {
        std::lock_guard<std::mutex> lock(mutex_);
        closeLocked();
    }

private:
    void logCompletedUrbLocked(const PendingUrb& pending) {
        if (pending.feedback) {
            return;
        }
        if (pending.urb->status != 0) {
            ++iso_error_count_;
            SYLVAKRU_LOGW(
                kTag,
                "URB completed with status=%d length=%d packets=%d",
                pending.urb->status,
                pending.length,
                pending.packets);
        }
        for (int i = 0; i < pending.packets; ++i) {
            if (pending.urb->iso_frame_desc[i].status != 0) {
                ++iso_error_count_;
                SYLVAKRU_LOGW(
                    kTag,
                    "iso frame status=%d actual=%u requested=%u index=%d/%d",
                    pending.urb->iso_frame_desc[i].status,
                    pending.urb->iso_frame_desc[i].actual_length,
                    pending.urb->iso_frame_desc[i].length,
                    i,
                    pending.packets);
            }
        }
    }

    void handleFeedbackUrbLocked(const PendingUrb& pending) {
        if (pending.urb->status != 0 || pending.packets <= 0) {
            if (pending.urb->status != 0) {
                SYLVAKRU_LOGW(
                    kTag,
                    "feedback URB status=%d length=%d packets=%d",
                    pending.urb->status,
                    pending.length,
                    pending.packets);
            }
            return;
        }

        const auto& frame = pending.urb->iso_frame_desc[0];
        if (frame.status != 0 || frame.actual_length < 3) {
            if (frame.status != 0 && feedback_log_count_ < 8) {
                SYLVAKRU_LOGW(
                    kTag,
                    "feedback frame status=%d actual=%u requested=%u",
                    frame.status,
                    frame.actual_length,
                    frame.length);
            }
            return;
        }

        const int actual = std::min<int>(frame.actual_length, pending.length);
        const auto decoded = decodeUsbFeedback(pending.buffer, actual);
        if (decoded.frames_per_packet_q16 > 0) {
            feedback_frames_per_packet_q16_ = decoded.frames_per_packet_q16;
        }
        if (feedback_log_count_ < 12) {
            ++feedback_log_count_;
            SYLVAKRU_LOGI(
                kTag,
                "USB feedback actual=%d raw=0x%x framesPerPacketQ16=%d approxFrames=%.6f",
                actual,
                decoded.raw,
                decoded.frames_per_packet_q16,
                static_cast<double>(decoded.frames_per_packet_q16) / 65536.0);
        }
    }

    std::string reapOneLocked(bool blocking, bool* reaped = nullptr) {
        if (pending_urbs_.empty()) {
            return {};
        }

        void* completed = nullptr;
        const int request = blocking ? USBDEVFS_REAPURB : USBDEVFS_REAPURBNDELAY;
        if (ioctl(fd_, request, &completed) < 0) {
            if (!blocking && errno == EAGAIN) {
                return {};
            }
            return errorMessage(blocking ? "USBDEVFS_REAPURB" : "USBDEVFS_REAPURBNDELAY");
        }
        auto found = std::find_if(
            pending_urbs_.begin(),
            pending_urbs_.end(),
            [completed](const PendingUrb& pending) { return pending.urb == completed; });
        if (found == pending_urbs_.end()) {
            return "USBDEVFS_REAPURB returned an unknown URB.";
        }
        if (reaped != nullptr) {
            *reaped = true;
        }

        const PendingUrb completed_pending = *found;
        if (completed_pending.feedback) {
            handleFeedbackUrbLocked(completed_pending);
        } else {
            logCompletedUrbLocked(completed_pending);
        }
        freePendingUrb(completed_pending);
        pending_urbs_.erase(found);
        if (completed_pending.feedback && fd_ >= 0 && feedback_endpoint_address_ != 0) {
            const auto feedback_error = submitFeedbackLocked();
            if (!feedback_error.empty()) {
                return feedback_error;
            }
        }
        return {};
    }

    std::string reapCompletedLocked() {
        std::string error;
        // 非阻塞收回全部已完成 URB。之前每次只收一个，切歌排空轮询看到的
        // pending 数远落后于实际播放进度，排空永远等不到 0 只能超时硬关，
        // DISCARDURB 掐断残留音频出小音爆。
        while (error.empty() && !pending_urbs_.empty()) {
            bool reaped = false;
            error = reapOneLocked(false, &reaped);
            if (!reaped) {
                break;
            }
        }
        while (error.empty() &&
               static_cast<int>(pending_urbs_.size()) >= max_pending_urbs_) {
            error = reapOneLocked(true);
        }
        return error;
    }

    void discardPendingLocked() {
        for (const auto& pending : pending_urbs_) {
            ioctl(fd_, USBDEVFS_DISCARDURB, pending.urb);
        }
    }

    // seek/暂停时丢弃在途输出 URB：DISCARDURB 后仍要通过 REAPURB 收回并释放；
    // 反馈 URB 不丢（收回后 reapOneLocked 会自动重挂）。
    std::string flushOutputLocked() {
        if (fd_ < 0) {
            return {};
        }
        for (const auto& pending : pending_urbs_) {
            if (!pending.feedback) {
                ioctl(fd_, USBDEVFS_DISCARDURB, pending.urb);
            }
        }
        const auto has_output = [this] {
            for (const auto& pending : pending_urbs_) {
                if (!pending.feedback) {
                    return true;
                }
            }
            return false;
        };
        std::string error;
        while (error.empty() && has_output()) {
            error = reapOneLocked(true);
        }
        return error;
    }

    void freeAllPendingLocked() {
        for (auto& pending : pending_urbs_) {
            freePendingUrb(pending);
        }
        pending_urbs_.clear();
    }

    std::string claimInterfaceLocked() {
        usbdevfs_disconnect_claim disconnect_claim = {};
        disconnect_claim.interface = static_cast<unsigned int>(interface_number_);

        if (ioctl(fd_, USBDEVFS_DISCONNECT_CLAIM, &disconnect_claim) == 0) {
            SYLVAKRU_LOGI(
                kTag,
                "USBDEVFS_DISCONNECT_CLAIM ok interface=%d",
                interface_number_);
            return {};
        }

        const int disconnect_claim_errno = errno;
        SYLVAKRU_LOGW(
            kTag,
            "USBDEVFS_DISCONNECT_CLAIM failed interface=%d: %s",
            interface_number_,
            strerror(disconnect_claim_errno));

        if (ioctl(fd_, USBDEVFS_CLAIMINTERFACE, &interface_number_) == 0) {
            SYLVAKRU_LOGI(
                kTag,
                "USBDEVFS_CLAIMINTERFACE ok interface=%d",
                interface_number_);
            return {};
        }

        return errorMessage("USBDEVFS_CLAIMINTERFACE");
    }

    void closeLocked() {
        if (fd_ < 0) {
            return;
        }

        SYLVAKRU_LOGI(
            kTag,
            "closing exclusive USB fd=%d interface=%d endpoint=0x%x pendingUrbs=%zu",
            fd_,
            interface_number_,
            endpoint_address_,
            pending_urbs_.size());
        discardPendingLocked();
        if (interface_number_ >= 0) {
            // UAC 标准停流信号：先回 alt 0 再释放接口。少了这步 Macaron 从
            // native DSD 退出时固件停在 DSD 状态，后续 PCM 会话声道错乱（单声道）
            // 且反馈端点一直报上一个会话的速率，只能拔插恢复。
            usbdevfs_setinterface set_interface = {};
            set_interface.interface = static_cast<unsigned int>(interface_number_);
            set_interface.altsetting = 0;
            ioctl(fd_, USBDEVFS_SETINTERFACE, &set_interface);
            ioctl(fd_, USBDEVFS_RELEASEINTERFACE, &interface_number_);
        }
        ::close(fd_);
        freeAllPendingLocked();
        fd_ = -1;
        interface_number_ = -1;
        endpoint_address_ = -1;
        max_packet_size_ = 0;
        iso_packet_size_ = 0;
        feedback_endpoint_address_ = 0;
        feedback_packet_size_ = 0;
        feedback_frames_per_packet_q16_ = 0;
        feedback_log_count_ = 0;
        write_log_count_ = 0;
        total_bytes_ = 0;
        total_urbs_ = 0;
        total_iso_packets_ = 0;
        last_stats_ms_ = 0;
        iso_error_count_ = 0;
        max_pending_urbs_ = kDefaultMaxPendingUrbs;
    }

    std::string submitIsoPacketsLocked(
        const uint8_t* data,
        int length,
        const int* packet_lengths,
        int packet_count) {
        if (fd_ < 0) {
            return "USB exclusive device is not open.";
        }
        if (endpoint_address_ < 0 || max_packet_size_ <= 0) {
            return "USB exclusive endpoint is not configured.";
        }
        if (data == nullptr || length <= 0 || packet_lengths == nullptr || packet_count <= 0) {
            return {};
        }

        const int packets = std::min(packet_count, kMaxIsoPacketsPerUrb);
        int described_length = 0;
        for (int i = 0; i < packets; ++i) {
            if (packet_lengths[i] <= 0 || packet_lengths[i] > max_packet_size_) {
                return "USB exclusive iso packet length is invalid.";
            }
            described_length += packet_lengths[i];
        }
        if (described_length != length) {
            return "USB exclusive iso packet lengths do not match PCM length.";
        }

        const size_t urb_size =
            sizeof(usbdevfs_urb) + sizeof(usbdevfs_iso_packet_desc) * packets;
        auto* urb = static_cast<usbdevfs_urb*>(calloc(1, urb_size));
        auto* buffer = static_cast<uint8_t*>(malloc(length));
        if (urb == nullptr || buffer == nullptr) {
            free(urb);
            free(buffer);
            return "Failed to allocate USB isochronous transfer.";
        }

        memcpy(buffer, data, length);
        urb->type = USBDEVFS_URB_TYPE_ISO;
        urb->endpoint = static_cast<unsigned char>(endpoint_address_);
        urb->status = 0;
        urb->flags = USBDEVFS_URB_ISO_ASAP;
        urb->buffer = buffer;
        urb->buffer_length = length;
        urb->number_of_packets = packets;

        for (int i = 0; i < packets; ++i) {
            urb->iso_frame_desc[i].length = static_cast<unsigned int>(packet_lengths[i]);
        }

        if (ioctl(fd_, USBDEVFS_SUBMITURB, urb) < 0) {
            const auto error = errorMessage("USBDEVFS_SUBMITURB");
            free(buffer);
            free(urb);
            return error;
        }

        pending_urbs_.push_back(PendingUrb{urb, buffer, length, packets, false});
        total_bytes_ += length;
        total_urbs_ += 1;
        total_iso_packets_ += packets;
        const long long now_ms = monotonicMillis();
        if (last_stats_ms_ == 0) {
            last_stats_ms_ = now_ms;
        } else if (now_ms - last_stats_ms_ >= 1000) {
            SYLVAKRU_LOGI(
                kTag,
                "USB write stats bytes=%lld urbs=%lld isoPackets=%lld pendingUrbs=%zu isoPacketSize=%d endpoint=0x%x",
                total_bytes_,
                total_urbs_,
                total_iso_packets_,
                pending_urbs_.size(),
                iso_packet_size_,
                endpoint_address_);
            last_stats_ms_ = now_ms;
        }
        return reapCompletedLocked();
    }

    std::string submitIsoChunkLocked(const uint8_t* data, int length) {
        const int iso_packet_size =
            effectiveIsoPacketSize(iso_packet_size_, max_packet_size_);
        int packet_lengths[kMaxIsoPacketsPerUrb] = {};
        const int packets = splitIsoPacketLengths(length, iso_packet_size, packet_lengths);
        return submitIsoPacketsLocked(data, length, packet_lengths, packets);
    }

    std::string submitFeedbackLocked() {
        if (fd_ < 0 || feedback_endpoint_address_ == 0 || feedback_packet_size_ <= 0) {
            return {};
        }

        const int packets = 1;
        const int length = std::min(4, std::max(3, feedback_packet_size_));
        const size_t urb_size =
            sizeof(usbdevfs_urb) + sizeof(usbdevfs_iso_packet_desc) * packets;
        auto* urb = static_cast<usbdevfs_urb*>(calloc(1, urb_size));
        auto* buffer = static_cast<uint8_t*>(calloc(1, length));
        if (urb == nullptr || buffer == nullptr) {
            free(urb);
            free(buffer);
            return "Failed to allocate USB feedback transfer.";
        }

        urb->type = USBDEVFS_URB_TYPE_ISO;
        urb->endpoint = static_cast<unsigned char>(feedback_endpoint_address_);
        urb->status = 0;
        urb->flags = USBDEVFS_URB_ISO_ASAP;
        urb->buffer = buffer;
        urb->buffer_length = length;
        urb->number_of_packets = packets;
        urb->iso_frame_desc[0].length = static_cast<unsigned int>(length);

        if (ioctl(fd_, USBDEVFS_SUBMITURB, urb) < 0) {
            const auto error = errorMessage("USBDEVFS_SUBMITURB feedback");
            free(buffer);
            free(urb);
            return error;
        }

        pending_urbs_.push_back(PendingUrb{urb, buffer, length, packets, true});
        return {};
    }

    std::mutex mutex_;
    int fd_ = -1;
    int interface_number_ = -1;
    int endpoint_address_ = -1;
    int max_packet_size_ = 0;
    int iso_packet_size_ = 0;
    int feedback_endpoint_address_ = 0;
    int feedback_packet_size_ = 0;
    int feedback_frames_per_packet_q16_ = 0;
    int feedback_log_count_ = 0;
    int write_log_count_ = 0;
    long long total_bytes_ = 0;
    long long total_urbs_ = 0;
    long long total_iso_packets_ = 0;
    long long last_stats_ms_ = 0;
    long long iso_error_count_ = 0;
    int max_pending_urbs_ = kDefaultMaxPendingUrbs;
    std::vector<PendingUrb> pending_urbs_;
};

}  // namespace

UsbIsoTransport* createUsbdevfsIsoTransport() {
    return new UsbdevfsIsoTransport();
}

}  // namespace sylvakru
