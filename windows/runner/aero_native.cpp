#include "aero_native.h"

#include <windows.h>

#include <audioclient.h>
#include <dwmapi.h>
#include <mmdeviceapi.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <string>
#include <thread>
#include <vector>

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

constexpr int kRate = 16000;
constexpr uint64_t kMaxSamples = uint64_t{kRate} * 60 * 60 * 4;  // 4 hours

std::string Utf8(const std::wstring& w) {
  if (w.empty()) return {};
  const int len = static_cast<int>(w.size());
  const int n = ::WideCharToMultiByte(CP_UTF8, 0, w.data(), len, nullptr, 0,
                                      nullptr, nullptr);
  std::string s(static_cast<size_t>(n), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, w.data(), len, s.data(), n, nullptr,
                        nullptr);
  return s;
}

std::wstring Wide(const std::string& s) {
  if (s.empty()) return {};
  const int len = static_cast<int>(s.size());
  const int n = ::MultiByteToWideChar(CP_UTF8, 0, s.data(), len, nullptr, 0);
  std::wstring w(static_cast<size_t>(n), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, s.data(), len, w.data(), n);
  return w;
}

std::wstring FileName(const std::wstring& path) {
  const size_t cut = path.find_last_of(L"\\#");
  return cut == std::wstring::npos ? path : path.substr(cut + 1);
}

// ---------------------------------------------------------------- windows

BOOL CALLBACK OnWindow(HWND hwnd, LPARAM param) {
  auto* list = reinterpret_cast<EncodableList*>(param);
  if (!::IsWindowVisible(hwnd) || ::GetWindow(hwnd, GW_OWNER) != nullptr) {
    return TRUE;
  }
  if (::GetWindowLongPtr(hwnd, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) return TRUE;
  DWORD cloaked = 0;
  ::DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked));
  if (cloaked != 0) return TRUE;
  DWORD pid = 0;
  ::GetWindowThreadProcessId(hwnd, &pid);
  if (pid == ::GetCurrentProcessId()) return TRUE;
  // Reads the title Windows keeps, so a frozen app cannot block Aero.
  wchar_t title[512] = {};
  if (::InternalGetWindowText(hwnd, title, 512) <= 0) return TRUE;
  std::wstring exe;
  if (HANDLE p =
          ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) {
    wchar_t path[1024] = {};
    DWORD size = 1024;
    if (::QueryFullProcessImageNameW(p, 0, path, &size)) exe = FileName(path);
    ::CloseHandle(p);
  }
  list->push_back(EncodableValue(EncodableMap{
      {EncodableValue("title"), EncodableValue(Utf8(title))},
      {EncodableValue("exe"), EncodableValue(Utf8(exe))},
      {EncodableValue("hung"),
       EncodableValue(::IsHungAppWindow(hwnd) != FALSE)},
      {EncodableValue("front"),
       EncodableValue(hwnd == ::GetForegroundWindow())},
  }));
  return TRUE;
}

// Windows records which apps are using the microphone right now: an app
// whose last use has started but not stopped is using it.
void MicUsersIn(const std::wstring& key_path, bool recurse,
                EncodableList* out) {
  HKEY key;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, key_path.c_str(), 0, KEY_READ,
                      &key) != ERROR_SUCCESS) {
    return;
  }
  for (DWORD i = 0;; i++) {
    wchar_t name[512];
    DWORD len = 512;
    if (::RegEnumKeyExW(key, i, name, &len, nullptr, nullptr, nullptr,
                        nullptr) != ERROR_SUCCESS) {
      break;
    }
    if (recurse && std::wstring(name) == L"NonPackaged") {
      MicUsersIn(key_path + L"\\NonPackaged", false, out);
      continue;
    }
    ULONGLONG start = 0;
    ULONGLONG stop = 1;
    DWORD size = sizeof(start);
    if (::RegGetValueW(key, name, L"LastUsedTimeStart", RRF_RT_REG_QWORD,
                       nullptr, &start, &size) != ERROR_SUCCESS) {
      continue;
    }
    size = sizeof(stop);
    if (::RegGetValueW(key, name, L"LastUsedTimeStop", RRF_RT_REG_QWORD,
                       nullptr, &stop, &size) != ERROR_SUCCESS) {
      continue;
    }
    if (start != 0 && stop == 0) {
      out->push_back(EncodableValue(Utf8(FileName(name))));
    }
  }
  ::RegCloseKey(key);
}

EncodableMap Snapshot() {
  EncodableList windows;
  ::EnumWindows(OnWindow, reinterpret_cast<LPARAM>(&windows));
  EncodableList mic;
  MicUsersIn(
      L"Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager"
      L"\\ConsentStore\\microphone",
      true, &mic);

  LASTINPUTINFO input{};
  input.cbSize = sizeof(input);
  int idle = 0;
  if (::GetLastInputInfo(&input)) {
    idle = static_cast<int>((::GetTickCount() - input.dwTime) / 1000);
  }
  SYSTEM_POWER_STATUS power{};
  int battery = -1;
  bool charging = true;
  if (::GetSystemPowerStatus(&power)) {
    if (power.BatteryLifePercent <= 100 && !(power.BatteryFlag & 128)) {
      battery = power.BatteryLifePercent;
    }
    charging = power.ACLineStatus != 0;
  }
  MEMORYSTATUSEX mem{};
  mem.dwLength = sizeof(mem);
  ::GlobalMemoryStatusEx(&mem);
  wchar_t sysdir[MAX_PATH] = L"C:\\";
  ::GetSystemWindowsDirectoryW(sysdir, MAX_PATH);
  sysdir[3] = L'\0';
  ULARGE_INTEGER free_bytes{};
  ULARGE_INTEGER total{};
  ::GetDiskFreeSpaceExW(sysdir, &free_bytes, &total, nullptr);
  constexpr double kGb = 1024.0 * 1024.0 * 1024.0;
  return EncodableMap{
      {EncodableValue("windows"), EncodableValue(windows)},
      {EncodableValue("mic"), EncodableValue(mic)},
      {EncodableValue("idle"), EncodableValue(idle)},
      {EncodableValue("battery"), EncodableValue(battery)},
      {EncodableValue("charging"), EncodableValue(charging)},
      {EncodableValue("memory"),
       EncodableValue(static_cast<int>(mem.dwMemoryLoad))},
      {EncodableValue("freeGb"),
       EncodableValue(static_cast<double>(free_bytes.QuadPart) / kGb)},
      {EncodableValue("totalGb"),
       EncodableValue(static_cast<double>(total.QuadPart) / kGb)},
  };
}

// -------------------------------------------------------------- recording

template <typename T>
void Release(T** p) {
  if (*p) {
    (*p)->Release();
    *p = nullptr;
  }
}

// One sound source (the speakers' output or the microphone), converted by
// Windows to 16 kHz mono.
class Source {
 public:
  ~Source() {
    if (client_) client_->Stop();
    Release(&capture_);
    Release(&client_);
  }

  bool Open(IMMDeviceEnumerator* devices, bool speakers) {
    IMMDevice* device = nullptr;
    if (FAILED(devices->GetDefaultAudioEndpoint(
            speakers ? eRender : eCapture, eConsole, &device))) {
      return false;
    }
    HRESULT hr =
        device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                         reinterpret_cast<void**>(&client_));
    device->Release();
    if (FAILED(hr)) return false;
    WAVEFORMATEX f{};
    f.wFormatTag = WAVE_FORMAT_PCM;
    f.nChannels = 1;
    f.nSamplesPerSec = kRate;
    f.wBitsPerSample = 16;
    f.nBlockAlign = 2;
    f.nAvgBytesPerSec = kRate * 2;
    DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                  AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    if (speakers) flags |= AUDCLNT_STREAMFLAGS_LOOPBACK;
    hr = client_->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 10000000, 0, &f,
                             nullptr);
    if (SUCCEEDED(hr)) {
      hr = client_->GetService(__uuidof(IAudioCaptureClient),
                               reinterpret_cast<void**>(&capture_));
    }
    if (SUCCEEDED(hr)) hr = client_->Start();
    return SUCCEEDED(hr);
  }

  // Moves everything captured so far into the queue. False when the device
  // went away (unplugged, or the default changed).
  bool Pump() {
    UINT32 packet = 0;
    HRESULT hr;
    while (SUCCEEDED(hr = capture_->GetNextPacketSize(&packet)) && packet) {
      BYTE* data = nullptr;
      UINT32 frames = 0;
      DWORD flags = 0;
      hr = capture_->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
      if (FAILED(hr)) return false;
      if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
        queue_.insert(queue_.end(), frames, 0);
      } else {
        const auto* s = reinterpret_cast<const int16_t*>(data);
        queue_.insert(queue_.end(), s, s + frames);
      }
      capture_->ReleaseBuffer(frames);
    }
    // Clocks drift a little: never lag more than a second behind.
    if (queue_.size() > kRate) {
      queue_.erase(queue_.begin(), queue_.end() - kRate / 2);
    }
    return SUCCEEDED(hr);
  }

  void MixInto(std::vector<int>* out) {
    const size_t n = std::min(out->size(), queue_.size());
    for (size_t i = 0; i < n; i++) (*out)[i] += queue_[i];
    queue_.erase(queue_.begin(), queue_.begin() + n);
  }

 private:
  IAudioClient* client_ = nullptr;
  IAudioCaptureClient* capture_ = nullptr;
  std::vector<int16_t> queue_;
};

class Recorder {
 public:
  ~Recorder() { Stop(); }

  bool Start(const std::wstring& path) {
    if (running_) return false;
    if (thread_.joinable()) thread_.join();
    file_ = ::CreateFileW(path.c_str(), GENERIC_WRITE, FILE_SHARE_READ,
                          nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file_ == INVALID_HANDLE_VALUE) return false;
    written_ = 0;
    peak_ = 0;
    has_mic_ = false;
    has_sound_ = false;
    WriteHeader();
    running_ = true;
    thread_ = std::thread([this] { Run(); });
    return true;
  }

  void Stop() {
    running_ = false;
    if (thread_.joinable()) thread_.join();
  }

  EncodableMap Status() {
    return EncodableMap{
        {EncodableValue("recording"), EncodableValue(running_.load())},
        {EncodableValue("seconds"),
         EncodableValue(static_cast<int>(written_ / kRate))},
        {EncodableValue("mic"), EncodableValue(has_mic_.load())},
        {EncodableValue("sound"), EncodableValue(has_sound_.load())},
        {EncodableValue("peak"), EncodableValue(peak_.exchange(0))},
    };
  }

 private:
  void WriteHeader() {
    const uint32_t bytes = static_cast<uint32_t>(written_ * 2);
    uint8_t h[44] = {'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'A', 'V', 'E',
                     'f', 'm', 't', ' ', 16, 0, 0, 0, 1, 0, 1, 0,
                     0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 16, 0,
                     'd', 'a', 't', 'a', 0, 0, 0, 0};
    const auto put = [&h](int at, uint32_t v) {
      for (int i = 0; i < 4; i++) {
        h[at + i] = static_cast<uint8_t>(v >> (8 * i));
      }
    };
    put(4, bytes + 36);
    put(24, kRate);
    put(28, kRate * 2);
    put(40, bytes);
    ::SetFilePointer(file_, 0, nullptr, FILE_BEGIN);
    DWORD done = 0;
    ::WriteFile(file_, h, sizeof(h), &done, nullptr);
    ::SetFilePointer(file_, 0, nullptr, FILE_END);
  }

  void Run() {
    const HRESULT com = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    IMMDeviceEnumerator* devices = nullptr;
    ::CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                       IID_PPV_ARGS(&devices));
    std::unique_ptr<Source> sources[2];  // speakers, microphone
    const ULONGLONG began = ::GetTickCount64();
    ULONGLONG next_open = 0;
    ULONGLONG next_header = began + 5000;
    while (running_ && devices) {
      const ULONGLONG now = ::GetTickCount64();
      if (now >= next_open) {
        // Also picks a headset up again after it was unplugged.
        next_open = now + 3000;
        for (int i = 0; i < 2; i++) {
          if (sources[i]) continue;
          auto s = std::make_unique<Source>();
          if (s->Open(devices, i == 0)) sources[i] = std::move(s);
        }
        has_sound_ = sources[0] != nullptr;
        has_mic_ = sources[1] != nullptr;
      }
      for (auto& s : sources) {
        if (s && !s->Pump()) s.reset();
      }
      // The clock decides how much to write; silence fills any gap, because
      // Windows sends nothing at all while no sound is playing.
      const ULONGLONG elapsed = now - began;
      const uint64_t want =
          elapsed > 300 ? (elapsed - 300) * kRate / 1000 : 0;
      if (want > written_) {
        std::vector<int> mix(static_cast<size_t>(want - written_), 0);
        for (auto& s : sources) {
          if (s) s->MixInto(&mix);
        }
        std::vector<int16_t> out(mix.size());
        int peak = peak_;
        for (size_t i = 0; i < mix.size(); i++) {
          out[i] = static_cast<int16_t>(std::clamp(mix[i], -32768, 32767));
          peak = std::max(peak, std::abs(static_cast<int>(out[i])));
        }
        peak_ = peak;
        DWORD done = 0;
        if (!::WriteFile(file_, out.data(),
                         static_cast<DWORD>(out.size() * 2), &done, nullptr)) {
          running_ = false;  // disk full
        }
        written_ += done / 2;
      }
      if (now >= next_header) {
        // Keeps the file playable even if the PC loses power.
        next_header = now + 5000;
        WriteHeader();
      }
      if (written_ >= kMaxSamples) running_ = false;
      ::Sleep(40);
    }
    running_ = false;
    for (auto& s : sources) s.reset();
    Release(&devices);
    WriteHeader();
    ::CloseHandle(file_);
    file_ = INVALID_HANDLE_VALUE;
    if (SUCCEEDED(com)) ::CoUninitialize();
  }

  std::atomic<bool> running_{false};
  std::atomic<bool> has_mic_{false};
  std::atomic<bool> has_sound_{false};
  std::atomic<int> peak_{0};
  std::atomic<uint64_t> written_{0};
  std::thread thread_;
  HANDLE file_ = INVALID_HANDLE_VALUE;
};

std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_channel;
std::unique_ptr<Recorder> g_recorder;

}  // namespace

void RegisterAeroNative(flutter::BinaryMessenger* messenger) {
  g_recorder = std::make_unique<Recorder>();
  g_channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "aero/pc", &flutter::StandardMethodCodec::GetInstance());
  g_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        const std::string& m = call.method_name();
        if (m == "snapshot") {
          result->Success(EncodableValue(Snapshot()));
        } else if (m == "record") {
          const auto* path = std::get_if<std::string>(call.arguments());
          result->Success(
              EncodableValue(path && g_recorder->Start(Wide(*path))));
        } else if (m == "recordStatus") {
          result->Success(EncodableValue(g_recorder->Status()));
        } else if (m == "stop") {
          g_recorder->Stop();
          result->Success(EncodableValue(g_recorder->Status()));
        } else {
          result->NotImplemented();
        }
      });
}

void ShutdownAeroNative() {
  g_channel.reset();
  g_recorder.reset();
}
