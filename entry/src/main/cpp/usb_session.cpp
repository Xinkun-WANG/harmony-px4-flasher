#include "usb_session.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <poll.h>
#include <stdexcept>
#include <system_error>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

using namespace std::chrono_literals;

namespace {
int UsbIoctl(int fd, unsigned long operation, void *argument)
{
    int result;
    do {
        result = ioctl(fd, operation, argument);
    } while (result < 0 && errno == EINTR);
    return result;
}

[[noreturn]] void Fail(const std::string &operation, int error = errno)
{
    throw std::system_error(error, std::generic_category(),
        operation + " (errno=" + std::to_string(error) + ")");
}
}

UsbSession::UsbSession(int fd, unsigned control, unsigned data, unsigned input, unsigned output)
    : fd_(fd), control_(control), data_(data), input_(input), output_(output)
{
    claimed_.reserve(2);
    detached_.reserve(2);
}

std::shared_ptr<UsbSession> UsbSession::Open(int fd, unsigned control, unsigned data, unsigned input, unsigned output)
{
    const std::string descriptor = "USB getFileDescriptor 返回 " + std::to_string(fd);
    struct stat info {};
    const int statError = fstat(fd, &info) < 0 ? errno : 0;
    if (statError == EBADF) {
        Fail(descriptor + " · fstat", statError);
    }
    // Probe the USB API before claiming any interface or taking ownership of the fd.
    uint32_t capabilities = 0;
    if (UsbIoctl(fd, USBDEVFS_GET_CAPABILITIES, &capabilities) < 0) {
        const int probeError = errno;
        std::string status;
        if (statError != 0) {
            status = "fstat errno=" + std::to_string(statError);
        } else if (S_ISCHR(info.st_mode)) {
            const auto deviceMajor = major(info.st_rdev);
            status = "字符设备 major=" + std::to_string(deviceMajor);
            // Linux assigns major 189 to USB device nodes.
            if (deviceMajor == 189) {
                close(fd);
            }
        } else {
            status = "文件类型=" + std::to_string(info.st_mode & S_IFMT);
        }
        Fail(descriptor + " · " + status + " · USBDEVFS_GET_CAPABILITIES", probeError);
    }
    std::unique_ptr<UsbSession> session;
    try {
        session.reset(new UsbSession(fd, control, data, input, output));
    } catch (...) {
        close(fd);
        throw;
    }
    session->Start();
    return std::shared_ptr<UsbSession>(std::move(session));
}

UsbSession::~UsbSession()
{
    Close();
}

void UsbSession::Start()
{
    if (control_ > 255 || data_ > 255 || control_ == data_ ||
        input_ < 0x81 || input_ > 0x8f || output_ < 1 || output_ > 0x0f) {
        throw std::runtime_error("原生 USB 缺少有效的 CDC 接口或端点");
    }
    Claim(control_);
    Claim(data_);
    uint8_t line[] = { 0x00, 0xc2, 0x01, 0x00, 0, 0, 8 }; // 115200, 8N1
    usbdevfs_ctrltransfer control{0x21, 0x20, 0, static_cast<uint16_t>(control_), sizeof(line), 1000, line};
    const int written = UsbIoctl(fd_, USBDEVFS_CONTROL, &control);
    if (written < 0) {
        Fail("CDC SET_LINE_CODING");
    }
    if (written != static_cast<int>(sizeof(line))) {
        throw std::runtime_error("CDC 串口参数写入不完整");
    }
    SetLineState(3);
    lineOpen_ = true;
    receiver_ = std::thread([this] { Pump(); });
    std::unique_lock lock(receive_);
    ready_.wait(lock, [this] { return started_ || !error_.empty(); });
    if (!error_.empty()) {
        throw std::runtime_error(error_);
    }
}

void UsbSession::Claim(unsigned interface)
{
    if (UsbIoctl(fd_, USBDEVFS_CLAIMINTERFACE, &interface) == 0) {
        claimed_.push_back(interface);
        return;
    }
    if (errno != EBUSY) {
        Fail("USBDEVFS_CLAIMINTERFACE");
    }
    usbdevfs_disconnect_claim claim{};
    claim.interface = interface;
    claim.flags = USBDEVFS_DISCONNECT_CLAIM_IF_DRIVER;
    std::memcpy(claim.driver, "cdc_acm", sizeof("cdc_acm"));
    if (UsbIoctl(fd_, USBDEVFS_DISCONNECT_CLAIM, &claim) < 0) {
        Fail("USBDEVFS_DISCONNECT_CLAIM (cdc_acm)");
    }
    claimed_.push_back(interface);
    detached_.push_back(interface);
}

void UsbSession::SetLineState(unsigned value)
{
    usbdevfs_ctrltransfer control{0x21, 0x22, static_cast<uint16_t>(value),
        static_cast<uint16_t>(control_), 0, 1000, nullptr};
    if (UsbIoctl(fd_, USBDEVFS_CONTROL, &control) < 0) {
        Fail("CDC SET_CONTROL_LINE_STATE");
    }
}

void UsbSession::Submit(Transfer &transfer)
{
    auto &urb = *transfer.urb;
    urb.type = USBDEVFS_URB_TYPE_BULK;
    urb.endpoint = input_;
    urb.buffer = transfer.buffer.data();
    urb.buffer_length = transfer.buffer.size();
    if (UsbIoctl(fd_, USBDEVFS_SUBMITURB, &urb) < 0) {
        Fail("USB Bulk IN · USBDEVFS_SUBMITURB");
    }
    transfer.pending = true;
    transfer.complete = false;
    pending_.push_back(&transfer);
}

bool UsbSession::Reap(unsigned long request)
{
    usbdevfs_urb *completed = nullptr;
    if (UsbIoctl(fd_, request, &completed) < 0) {
        if (errno == EAGAIN) {
            return false;
        }
        Fail("USBDEVFS_REAPURB");
    }
    if (completed == outgoing_.get()) {
        {
            std::lock_guard lock(receive_);
            outgoingPending_ = false;
        }
        ready_.notify_all();
        return true;
    }
    for (auto &transfer : transfers_) {
        if (transfer.urb.get() == completed && transfer.pending) {
            transfer.pending = false;
            transfer.complete = true;
            return true;
        }
    }
    throw std::runtime_error("USB 返回了无法识别的传输请求");
}

void UsbSession::Pump()
{
    try {
        for (auto &transfer : transfers_) {
            Submit(transfer);
        }
        {
            std::lock_guard lock(receive_);
            started_ = true;
        }
        ready_.notify_all();
        while (!closing_) {
            Deliver();
            pollfd descriptor{fd_, POLLOUT, 0};
            const int result = poll(&descriptor, 1, 40);
            if (result < 0 && errno != EINTR) {
                Fail("USB poll");
            }
            if (descriptor.revents & (POLLERR | POLLHUP | POLLNVAL)) {
                Fail("USB 设备已断开", ENODEV);
            }
            if (!(descriptor.revents & POLLOUT)) {
                continue;
            }
            while (!closing_ && Reap(USBDEVFS_REAPURBNDELAY)) {
                Deliver();
            }
        }
    } catch (const std::exception &error) {
        {
            std::lock_guard lock(receive_);
            error_ = error.what();
        }
        ready_.notify_all();
    }
    Drain();
}

void UsbSession::Deliver()
{
    // Keep IN bytes in submission order. A full read queue must still let OUT completions through.
    while (!closing_ && !pending_.empty() && pending_.front()->complete && Enqueue(*pending_.front())) {
        auto &transfer = *pending_.front();
        pending_.pop_front();
        if (!closing_) {
            Submit(transfer);
        }
    }
}

void UsbSession::Drain() noexcept
{
    {
        std::lock_guard lock(receive_);
        if (outgoingPending_) {
            UsbIoctl(fd_, USBDEVFS_DISCARDURB, outgoing_.get());
        }
    }
    for (auto &transfer : transfers_) {
        if (transfer.pending) {
            UsbIoctl(fd_, USBDEVFS_DISCARDURB, transfer.urb.get());
        }
    }
    try {
        // No new requests can be submitted once the pump is closing or has reported an error.
        for (;;) {
            {
                std::lock_guard lock(receive_);
                if (!outgoingPending_ && std::none_of(transfers_.begin(), transfers_.end(),
                    [](const Transfer &item) { return item.pending; })) {
                    break;
                }
            }
            if (!Reap(USBDEVFS_REAPURB)) {
                break;
            }
        }
    } catch (...) {
        // Device removal retires the remaining requests in the kernel.
    }
}

bool UsbSession::Enqueue(const Transfer &transfer)
{
    const auto &urb = *transfer.urb;
    if (urb.status != 0) {
        Fail("USB Bulk IN", -urb.status);
    }
    if (urb.actual_length < 0 || static_cast<size_t>(urb.actual_length) > transfer.buffer.size()) {
        throw std::runtime_error("USB Bulk IN 返回无效长度");
    }
    const size_t length = urb.actual_length;
    std::lock_guard lock(receive_);
    if (closing_ || queue_.size() - queued_ < length) {
        return false;
    }
    ++transferCount_;
    if (length == 0) {
        return true;
    }
    const size_t tail = (head_ + queued_) % queue_.size();
    const size_t first = std::min(length, queue_.size() - tail);
    std::memcpy(queue_.data() + tail, transfer.buffer.data(), first);
    std::memcpy(queue_.data(), transfer.buffer.data() + first, length - first);
    queued_ += length;
    receivedBytes_ += length;
    queuePeak_ = std::max(queuePeak_, queued_);
    ready_.notify_all();
    return true;
}

size_t UsbSession::Read(uint8_t *output, size_t length, unsigned timeout)
{
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout);
    std::unique_lock lock(receive_);
    ready_.wait_until(lock, deadline, [this] { return closing_ || queued_ > 0 || !error_.empty(); });
    if (closing_) {
        throw std::runtime_error("原生 USB 会话已关闭");
    }
    if (queued_ == 0) {
        if (!error_.empty()) {
            throw std::runtime_error(error_);
        }
        return 0;
    }
    // Aggregate short USB completions before waking the ArkTS parser.
    const auto batchUntil = std::min(deadline, std::chrono::steady_clock::now() + 4ms);
    ready_.wait_until(lock, batchUntil, [this, length] { return closing_ || queued_ >= length || !error_.empty(); });
    if (closing_) {
        throw std::runtime_error("原生 USB 会话已关闭");
    }
    const size_t count = std::min(length, queued_);
    const size_t first = std::min(count, queue_.size() - head_);
    std::memcpy(output, queue_.data() + head_, first);
    std::memcpy(output + first, queue_.data(), count - first);
    head_ = (head_ + count) % queue_.size();
    queued_ -= count;
    ++deliveredCount_;
    ready_.notify_all();
    return count;
}

size_t UsbSession::Write(const uint8_t *input, size_t length, unsigned timeout)
{
    std::lock_guard transmitLock(transmit_);
    std::unique_lock receiveLock(receive_);
    if (closing_) {
        throw std::runtime_error("原生 USB 会话已关闭");
    }
    if (!error_.empty()) {
        throw std::runtime_error(error_);
    }
    if (outgoingPending_) {
        throw std::runtime_error("上一条 USB Bulk OUT 请求尚未回收");
    }
    // The buffers belong to the session until the kernel reaps the request, including on timeout.
    outgoingBytes_.assign(input, input + length);
    *outgoing_ = usbdevfs_urb{};
    outgoing_->type = USBDEVFS_URB_TYPE_BULK;
    outgoing_->endpoint = output_;
    outgoing_->buffer = outgoingBytes_.data();
    outgoing_->buffer_length = static_cast<int>(length);
    if (UsbIoctl(fd_, USBDEVFS_SUBMITURB, outgoing_.get()) < 0) {
        Fail("USB Bulk OUT · USBDEVFS_SUBMITURB");
    }
    outgoingPending_ = true;
    const bool completed = ready_.wait_for(receiveLock, std::chrono::milliseconds(timeout),
        [this] { return closing_ || !error_.empty() || !outgoingPending_; });
    if (!completed) {
        UsbIoctl(fd_, USBDEVFS_DISCARDURB, outgoing_.get());
        Fail("USB Bulk OUT 等待完成", ETIMEDOUT);
    }
    if (closing_) {
        throw std::runtime_error("原生 USB 会话已关闭");
    }
    if (!error_.empty()) {
        throw std::runtime_error(error_);
    }
    if (outgoing_->status != 0) {
        Fail("USB Bulk OUT · 请求完成", -outgoing_->status);
    }
    if (outgoing_->actual_length < 0 || static_cast<size_t>(outgoing_->actual_length) > length) {
        throw std::runtime_error("USB Bulk OUT 返回无效长度");
    }
    return outgoing_->actual_length;
}

std::string UsbSession::Diagnostics()
{
    std::lock_guard lock(receive_);
    const auto report = "USB · 原生 Bulk IN · " + std::to_string(receivedBytes_) + " 字节 / " +
        std::to_string(transferCount_) + " 次内核接收 · 交付 ArkTS " + std::to_string(deliveredCount_) +
        " 批 · 内核队列深度 " + std::to_string(kDepth) + " · 接收队列峰值 " + std::to_string(queuePeak_) + " 字节";
    receivedBytes_ = 0;
    transferCount_ = 0;
    deliveredCount_ = 0;
    queuePeak_ = queued_;
    return report;
}

void UsbSession::Close()
{
    {
        std::lock_guard lock(receive_);
        if (closing_.exchange(true)) {
            return;
        }
    }
    ready_.notify_all();
    if (receiver_.joinable()) {
        receiver_.join();
    }
    std::lock_guard lock(transmit_);
    if (lineOpen_) {
        try {
            SetLineState(0);
        } catch (...) {
        }
    }
    for (auto it = claimed_.rbegin(); it != claimed_.rend(); ++it) {
        UsbIoctl(fd_, USBDEVFS_RELEASEINTERFACE, &*it);
    }
    for (unsigned interface : detached_) {
        usbdevfs_ioctl attach{static_cast<int>(interface), USBDEVFS_CONNECT, nullptr};
        UsbIoctl(fd_, USBDEVFS_IOCTL, &attach);
    }
    close(fd_);
}
