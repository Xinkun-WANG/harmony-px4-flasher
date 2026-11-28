#pragma once

#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <linux/usbdevice_fs.h>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

class UsbSession {
public:
    static std::shared_ptr<UsbSession> Open(int fd, unsigned control, unsigned data, unsigned input, unsigned output);
    ~UsbSession();

    size_t Read(uint8_t *output, size_t length, unsigned timeout);
    size_t Write(const uint8_t *input, size_t length, unsigned timeout);
    std::string Diagnostics();
    void Close();

private:
    static constexpr size_t kDepth = 16;
    static constexpr size_t kTransferBytes = 16 * 1024;
    static constexpr size_t kQueueBytes = 1024 * 1024;

    struct Transfer {
        std::array<uint8_t, kTransferBytes> buffer{};
        std::unique_ptr<usbdevfs_urb> urb = std::make_unique<usbdevfs_urb>();
        bool pending = false;
        bool complete = false;
    };

    UsbSession(int fd, unsigned control, unsigned data, unsigned input, unsigned output);
    void Start();
    void Claim(unsigned interface);
    void SetLineState(unsigned value);
    void Pump();
    void Submit(Transfer &transfer);
    bool Reap(unsigned long request);
    void Deliver();
    void Drain() noexcept;
    bool Enqueue(const Transfer &transfer);

    int fd_;
    unsigned control_;
    unsigned data_;
    unsigned input_;
    unsigned output_;
    std::vector<unsigned> claimed_;
    std::vector<unsigned> detached_;
    bool lineOpen_ = false;
    std::mutex transmit_;
    std::atomic<bool> closing_{false};
    std::thread receiver_;
    std::array<Transfer, kDepth> transfers_;
    std::deque<Transfer *> pending_;

    std::mutex receive_;
    std::condition_variable ready_;
    std::unique_ptr<usbdevfs_urb> outgoing_ = std::make_unique<usbdevfs_urb>();
    std::vector<uint8_t> outgoingBytes_;
    bool outgoingPending_ = false;
    std::vector<uint8_t> queue_ = std::vector<uint8_t>(kQueueBytes);
    size_t head_ = 0;
    size_t queued_ = 0;
    bool started_ = false;
    std::string error_;
    uint64_t receivedBytes_ = 0;
    uint64_t transferCount_ = 0;
    uint64_t deliveredCount_ = 0;
    size_t queuePeak_ = 0;
};
