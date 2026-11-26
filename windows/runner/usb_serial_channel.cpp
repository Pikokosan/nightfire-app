#include "usb_serial_channel.h"

// initguid.h must come first so devguid.h defines GUID_DEVCLASS_PORTS here.
#include <initguid.h>
#include <devguid.h>
#include <setupapi.h>

#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cwctype>
#include <utility>

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

// The nice!nano radio (Adafruit VID 239A, PID 00B3), as on Android.
constexpr wchar_t kRadioHardwareId[] = L"VID_239A&PID_00B3";

std::string Utf8(const std::wstring& text) {
  if (text.empty()) return {};
  int size = WideCharToMultiByte(CP_UTF8, 0, text.data(),
                                 static_cast<int>(text.size()), nullptr, 0,
                                 nullptr, nullptr);
  std::string out(size, '\0');
  WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                      out.data(), size, nullptr, nullptr);
  return out;
}

std::wstring Wide(const std::string& text) {
  if (text.empty()) return {};
  int size = MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                 static_cast<int>(text.size()), nullptr, 0);
  std::wstring out(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                      out.data(), size);
  return out;
}

std::string SystemError(DWORD code) {
  wchar_t* buffer = nullptr;
  DWORD length = FormatMessageW(
      FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM |
          FORMAT_MESSAGE_IGNORE_INSERTS,
      nullptr, code, 0, reinterpret_cast<wchar_t*>(&buffer), 0, nullptr);
  std::wstring message = length ? std::wstring(buffer, length) : L"";
  if (buffer) LocalFree(buffer);
  while (!message.empty() && std::iswspace(message.back())) message.pop_back();
  if (message.empty()) message = L"Windows error " + std::to_wstring(code);
  return Utf8(message);
}

std::wstring Upper(std::wstring text) {
  std::transform(text.begin(), text.end(), text.begin(),
                 [](wchar_t c) { return static_cast<wchar_t>(std::towupper(c)); });
  return text;
}

}  // namespace

UsbSerialChannel::UsbSerialChannel(flutter::BinaryMessenger* messenger,
                                   HWND window)
    : window_(window) {
  write_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  methods_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "com.nightfire/usb",
      &flutter::StandardMethodCodec::GetInstance());
  methods_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleCall(call, std::move(result));
  });
  events_ = std::make_unique<flutter::EventChannel<EncodableValue>>(
      messenger, "com.nightfire/usb_rx",
      &flutter::StandardMethodCodec::GetInstance());
  events_->SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<EncodableValue>>(
          [this](const EncodableValue*,
                 std::unique_ptr<flutter::EventSink<EncodableValue>>&& events)
              -> std::unique_ptr<flutter::StreamHandlerError<EncodableValue>> {
            sink_ = std::move(events);
            return nullptr;
          },
          [this](const EncodableValue*)
              -> std::unique_ptr<flutter::StreamHandlerError<EncodableValue>> {
            sink_.reset();
            return nullptr;
          }));
}

UsbSerialChannel::~UsbSerialChannel() {
  methods_->SetMethodCallHandler(nullptr);
  events_->SetStreamHandler(nullptr);
  Close();
  if (write_event_) CloseHandle(write_event_);
}

std::vector<UsbSerialChannel::Port> UsbSerialChannel::FindRadios() {
  std::vector<Port> radios;
  HDEVINFO set =
      SetupDiGetClassDevsW(&GUID_DEVCLASS_PORTS, nullptr, nullptr, DIGCF_PRESENT);
  if (set == INVALID_HANDLE_VALUE) return radios;
  SP_DEVINFO_DATA info{};
  info.cbSize = sizeof(info);
  for (DWORD index = 0; SetupDiEnumDeviceInfo(set, index, &info); ++index) {
    wchar_t ids[2048] = {};
    if (!SetupDiGetDeviceRegistryPropertyW(set, &info, SPDRP_HARDWAREID,
                                           nullptr, reinterpret_cast<PBYTE>(ids),
                                           sizeof(ids) - sizeof(wchar_t),
                                           nullptr)) {
      continue;
    }
    // REG_MULTI_SZ: check every hardware ID in the list.
    bool radio = false;
    for (const wchar_t* id = ids; *id; id += wcslen(id) + 1) {
      if (Upper(id).find(kRadioHardwareId) != std::wstring::npos) {
        radio = true;
        break;
      }
    }
    if (!radio) continue;

    HKEY key = SetupDiOpenDevRegKey(set, &info, DICS_FLAG_GLOBAL, 0, DIREG_DEV,
                                    KEY_READ);
    if (key == INVALID_HANDLE_VALUE) continue;
    wchar_t name[64] = {};
    DWORD size = sizeof(name) - sizeof(wchar_t);
    DWORD type = 0;
    LONG status = RegQueryValueExW(key, L"PortName", nullptr, &type,
                                   reinterpret_cast<LPBYTE>(name), &size);
    RegCloseKey(key);
    if (status != ERROR_SUCCESS || type != REG_SZ || !name[0]) continue;

    wchar_t friendly[256] = {};
    std::wstring label;
    if (SetupDiGetDeviceRegistryPropertyW(
            set, &info, SPDRP_FRIENDLYNAME, nullptr,
            reinterpret_cast<PBYTE>(friendly),
            sizeof(friendly) - sizeof(wchar_t), nullptr) &&
        friendly[0]) {
      label = std::wstring(L"Nightfire radio • ") + friendly;
    } else {
      label = std::wstring(L"Nightfire radio (") + name + L")";
    }
    radios.push_back({name, label});
  }
  SetupDiDestroyDeviceInfoList(set);
  std::sort(radios.begin(), radios.end(),
            [](const Port& a, const Port& b) { return a.name < b.name; });
  return radios;
}

void UsbSerialChannel::HandleCall(
    const flutter::MethodCall<EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "devices") {
    EncodableList list;
    for (const auto& radio : FindRadios()) {
      list.push_back(EncodableMap{
          {EncodableValue("id"), EncodableValue(Utf8(radio.name))},
          {EncodableValue("label"), EncodableValue(Utf8(radio.label))},
      });
    }
    result->Success(EncodableValue(list));
  } else if (method == "connect") {
    const auto* requested = std::get_if<std::string>(call.arguments());
    auto radios = FindRadios();
    const Port* port = nullptr;
    for (const auto& radio : radios) {
      if (requested && radio.name == Wide(*requested)) port = &radio;
    }
    // As on Android: fall back to the only attached radio if the requested
    // port has gone, for example after it was replugged into another socket.
    if (!port && radios.size() == 1) port = &radios.front();
    if (!port) {
      result->Error("device", "Nightfire radio not found");
      return;
    }
    std::string error = Open(port->name);
    if (error.empty()) {
      result->Success();
    } else {
      result->Error("open", error);
    }
  } else if (method == "disconnect") {
    Close();
    result->Success();
  } else if (method == "write") {
    const auto* data = std::get_if<std::vector<uint8_t>>(call.arguments());
    if (!data) {
      result->Error("write", "Expected bytes");
      return;
    }
    std::string error = Write(*data);
    if (error.empty()) {
      result->Success();
    } else {
      result->Error(port_ == INVALID_HANDLE_VALUE ? "closed" : "write", error);
    }
  } else {
    result->NotImplemented();
  }
}

std::string UsbSerialChannel::Open(const std::wstring& name) {
  Close();
  std::wstring path = L"\\\\.\\" + name;
  HANDLE port = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE, 0,
                            nullptr, OPEN_EXISTING, FILE_FLAG_OVERLAPPED,
                            nullptr);
  if (port == INVALID_HANDLE_VALUE) {
    DWORD code = GetLastError();
    if (code == ERROR_ACCESS_DENIED) {
      return Utf8(name) +
             " is in use by another program. Close serial terminals, the "
             "emulator relay or the Android emulator's USB passthrough.";
    }
    return "Unable to open " + Utf8(name) + ": " + SystemError(code);
  }

  auto fail = [&](const char* step) {
    std::string message = std::string(step) + ": " + SystemError(GetLastError());
    CloseHandle(port);
    return message;
  };

  SetupComm(port, 4096, 4096);
  DCB dcb{};
  dcb.DCBlength = sizeof(dcb);
  if (!GetCommState(port, &dcb)) return fail("Cannot read serial settings");
  dcb.BaudRate = 115200;
  dcb.ByteSize = 8;
  dcb.Parity = NOPARITY;
  dcb.StopBits = ONESTOPBIT;
  dcb.fBinary = TRUE;
  dcb.fParity = FALSE;
  dcb.fOutxCtsFlow = FALSE;
  dcb.fOutxDsrFlow = FALSE;
  dcb.fDsrSensitivity = FALSE;
  dcb.fOutX = FALSE;
  dcb.fInX = FALSE;
  dcb.fNull = FALSE;
  dcb.fAbortOnError = FALSE;
  // The radio firmware waits for DTR before it talks to the host.
  dcb.fDtrControl = DTR_CONTROL_ENABLE;
  dcb.fRtsControl = RTS_CONTROL_ENABLE;
  if (!SetCommState(port, &dcb)) return fail("Serial settings rejected");

  // Reads return as soon as any byte arrives, or after 250 ms with none, so
  // the reader can notice a closed port. Writes give up after one second.
  COMMTIMEOUTS timeouts{};
  timeouts.ReadIntervalTimeout = MAXDWORD;
  timeouts.ReadTotalTimeoutMultiplier = MAXDWORD;
  timeouts.ReadTotalTimeoutConstant = 250;
  timeouts.WriteTotalTimeoutConstant = 1000;
  if (!SetCommTimeouts(port, &timeouts)) return fail("Serial timeouts rejected");
  PurgeComm(port, PURGE_RXCLEAR | PURGE_TXCLEAR);

  port_ = port;
  uint64_t generation = ++generation_;
  reading_ = true;
  reader_ = std::thread([this, port, generation] { ReadLoop(port, generation); });
  return {};
}

std::string UsbSerialChannel::Write(const std::vector<uint8_t>& data) {
  if (port_ == INVALID_HANDLE_VALUE) return "USB disconnected";
  size_t offset = 0;
  while (offset < data.size()) {
    OVERLAPPED overlapped{};
    overlapped.hEvent = write_event_;
    ResetEvent(write_event_);
    DWORD written = 0;
    DWORD chunk = static_cast<DWORD>(data.size() - offset);
    if (!WriteFile(port_, data.data() + offset, chunk, &written, &overlapped)) {
      if (GetLastError() != ERROR_IO_PENDING) {
        return "USB write failed: " + SystemError(GetLastError());
      }
      // Completes within WriteTotalTimeoutConstant.
      if (!GetOverlappedResult(port_, &overlapped, &written, TRUE)) {
        return "USB write failed: " + SystemError(GetLastError());
      }
    }
    if (written == 0) return "USB write timed out";
    offset += written;
  }
  return {};
}

void UsbSerialChannel::ReadLoop(HANDLE port, uint64_t generation) {
  OVERLAPPED overlapped{};
  overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  uint8_t buffer[1024];
  auto fail = [&](const std::string& code, const std::string& message) {
    Post({{}, message, code, generation});
  };
  while (reading_) {
    ResetEvent(overlapped.hEvent);
    DWORD count = 0;
    if (!ReadFile(port, buffer, sizeof(buffer), &count, &overlapped)) {
      DWORD code = GetLastError();
      if (code != ERROR_IO_PENDING) {
        if (reading_) fail("read", "USB read failed: " + SystemError(code));
        break;
      }
      if (!GetOverlappedResult(port, &overlapped, &count, TRUE)) {
        code = GetLastError();
        if (!reading_) break;  // Cancelled by Close().
        fail("detached", "USB radio removed (" + SystemError(code) + ")");
        break;
      }
    }
    if (count > 0) {
      Post({std::vector<uint8_t>(buffer, buffer + count), {}, {}, generation});
      continue;
    }
    // An idle read timed out. Some drivers keep returning empty reads after
    // the cable is pulled, so confirm the port is still there.
    DWORD errors = 0;
    COMSTAT status{};
    if (!ClearCommError(port, &errors, &status)) {
      if (reading_) fail("detached", "USB cable removed");
      break;
    }
  }
  CloseHandle(overlapped.hEvent);
}

void UsbSerialChannel::Post(Event event) {
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    queue_.push_back(std::move(event));
  }
  PostMessageW(window_, kRxMessage, 0, 0);
}

void UsbSerialChannel::DrainReader() {
  std::deque<Event> events;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    events.swap(queue_);
  }
  for (auto& event : events) {
    if (event.generation != generation_) continue;  // From a closed port.
    if (event.error.empty()) {
      if (sink_) sink_->Success(EncodableValue(std::move(event.data)));
    } else {
      Close();
      if (sink_) sink_->Error(event.code, event.error);
      return;  // Anything after the error belongs to the closed port.
    }
  }
}

void UsbSerialChannel::Close() {
  ++generation_;
  reading_ = false;
  if (port_ != INVALID_HANDLE_VALUE) CancelIoEx(port_, nullptr);
  if (reader_.joinable()) reader_.join();
  if (port_ != INVALID_HANDLE_VALUE) {
    CloseHandle(port_);
    port_ = INVALID_HANDLE_VALUE;
  }
}
