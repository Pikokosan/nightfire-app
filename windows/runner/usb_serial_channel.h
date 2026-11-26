#ifndef RUNNER_USB_SERIAL_CHANNEL_H_
#define RUNNER_USB_SERIAL_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// Windows side of the "com.nightfire/usb" channels that the Android activity
// also serves. The radio enumerates as a USB CDC COM port, so it is opened with
// the Win32 serial API at 115200 8N1 with DTR asserted.
//
// The reader thread posts kRxMessage to the Flutter window; the window calls
// DrainReader() on the platform thread, which is the only thread allowed to
// use the event sink.
class UsbSerialChannel {
 public:
  static constexpr UINT kRxMessage = WM_APP + 0x4e46;

  UsbSerialChannel(flutter::BinaryMessenger* messenger, HWND window);
  ~UsbSerialChannel();

  UsbSerialChannel(const UsbSerialChannel&) = delete;
  UsbSerialChannel& operator=(const UsbSerialChannel&) = delete;

  // Delivers data and errors queued by the reader thread.
  void DrainReader();

 private:
  struct Port {
    std::wstring name;  // COM12
    std::wstring label;
  };
  struct Event {
    std::vector<uint8_t> data;
    std::string error;  // Empty for data.
    std::string code;
    uint64_t generation = 0;
  };

  static std::vector<Port> FindRadios();
  void HandleCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  std::string Open(const std::wstring& port);
  std::string Write(const std::vector<uint8_t>& data);
  void Close();
  void ReadLoop(HANDLE port, uint64_t generation);
  void Post(Event event);

  HWND window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> methods_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> events_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink_;

  HANDLE port_ = INVALID_HANDLE_VALUE;
  HANDLE write_event_ = nullptr;
  std::thread reader_;
  std::atomic<bool> reading_{false};
  // Bumped on every open/close so events from an old port are dropped.
  std::atomic<uint64_t> generation_{0};

  std::mutex queue_mutex_;
  std::deque<Event> queue_;
};

#endif  // RUNNER_USB_SERIAL_CHANNEL_H_
