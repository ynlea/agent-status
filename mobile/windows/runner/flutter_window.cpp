#include "flutter_window.h"

#include <dwmapi.h>
#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>
#include <shellapi.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "toast_notifier.h"
#include "utils.h"

namespace {

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

#ifndef DWMWCP_DONOTROUND
#define DWMWCP_DONOTROUND 1
#endif

#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif

#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif

#ifndef DWMWA_COLOR_NONE
#define DWMWA_COLOR_NONE 0xFFFFFFFEU
#endif

constexpr const char kGeometryChannelName[] = "qingya/window_geometry";
constexpr const char kIslandProcessChannelName[] = "qingya/island_process";
constexpr const char kIslandWindowChannelName[] = "qingya/island_window";
constexpr const char kUpdaterChannelName[] = "qingya/updater";
constexpr const char kNotificationChannelName[] = "qingya/notifications";

constexpr UINT kWmQingyaVisibilitySync = WM_APP + 0x44;
constexpr UINT kWmQingyaMaximizedSync = WM_APP + 0x45;
constexpr UINT_PTR kTrimMemoryTimerId = 0x517A;
constexpr UINT kTrimMemoryDelayMs = 1500;

// 动态切换 Windows 效率模式（EcoQoS），让后台主窗与轻量灵动岛优先调度到能效核并放宽定时器精度。
void SetProcessEfficiencyMode(bool enable) {
  HMODULE kernel32 = ::GetModuleHandleW(L"kernel32.dll");
  if (!kernel32) return;
  using SetProcessInformationFn =
      BOOL(WINAPI*)(HANDLE, DWORD, LPVOID, DWORD);
  auto fn = reinterpret_cast<SetProcessInformationFn>(
      ::GetProcAddress(kernel32, "SetProcessInformation"));
  if (!fn) return;

  struct PowerThrottlingStateLocal {
    ULONG version;
    ULONG control_mask;
    ULONG state_mask;
  };
  constexpr DWORD kProcessPowerThrottlingClass = 4U;
  constexpr ULONG kCurrentVersion = 1U;
  constexpr ULONG kExecutionSpeed = 0x1U;
  constexpr ULONG kIgnoreTimerResolution = 0x4U;

  HANDLE proc = ::GetCurrentProcess();
  PowerThrottlingStateLocal state{};
  state.version = kCurrentVersion;
  state.control_mask = kExecutionSpeed | kIgnoreTimerResolution;
  state.state_mask = enable ? state.control_mask : 0U;
  if (!fn(proc, kProcessPowerThrottlingClass, &state,
          static_cast<DWORD>(sizeof(state)))) {
    // Windows 10 旧版本不支持 IGNORE_TIMER_RESOLUTION，降级仅控制 EXECUTION_SPEED。
    state.control_mask = kExecutionSpeed;
    state.state_mask = enable ? kExecutionSpeed : 0U;
    fn(proc, kProcessPowerThrottlingClass, &state,
       static_cast<DWORD>(sizeof(state)));
  }
}

// 压缩进程堆并收缩物理工作集，让隐藏到托盘或后台的窗口及时归还空闲内存页。
void TrimProcessMemory() {
  const DWORD count = ::GetProcessHeaps(0, nullptr);
  if (count > 0 && count <= 256) {
    std::vector<HANDLE> heaps(count, nullptr);
    const DWORD got = ::GetProcessHeaps(count, heaps.data());
    const DWORD limit = std::min(got, count);
    for (DWORD i = 0; i < limit; ++i) {
      if (heaps[i]) {
        ::HeapCompact(heaps[i], 0);
      }
    }
  } else if (HANDLE heap = ::GetProcessHeap()) {
    ::HeapCompact(heap, 0);
  }
  ::SetProcessWorkingSetSize(::GetCurrentProcess(), static_cast<SIZE_T>(-1),
                             static_cast<SIZE_T>(-1));
}

// Accurate Windows 11 detection (build >= 22000) without deprecated GetVersion.
bool IsWindows11OrGreaterNative() {
  static const bool kIsWin11 = []() {
    HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll");
    if (!ntdll) return true;
    using RtlGetVersionFn = LONG(WINAPI*)(OSVERSIONINFOW*);
    auto fn = reinterpret_cast<RtlGetVersionFn>(
        ::GetProcAddress(ntdll, "RtlGetVersion"));
    if (!fn) return true;
    OSVERSIONINFOW info{};
    info.dwOSVersionInfoSize = sizeof(info);
    if (fn(&info) != 0) return true;
    return info.dwMajorVersion > 10 ||
           (info.dwMajorVersion == 10 && info.dwBuildNumber >= 22000);
  }();
  return kIsWin11;
}

struct MonitorSearchContext {
  const std::wstring* target_device = nullptr;
  HMONITOR found = nullptr;
};

BOOL CALLBACK FindMonitorByDeviceProc(HMONITOR hmon, HDC, LPRECT,
                                      LPARAM lparam) {
  auto* ctx = reinterpret_cast<MonitorSearchContext*>(lparam);
  if (!ctx || !ctx->target_device || ctx->target_device->empty()) {
    return FALSE;
  }
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (::GetMonitorInfoW(hmon, &mi) && *ctx->target_device == mi.szDevice) {
    ctx->found = hmon;
    return FALSE;
  }
  return TRUE;
}

HMONITOR FindMonitorByDeviceName(const std::wstring& device_name) {
  if (device_name.empty()) {
    return nullptr;
  }
  MonitorSearchContext ctx;
  ctx.target_device = &device_name;
  ::EnumDisplayMonitors(nullptr, nullptr, FindMonitorByDeviceProc,
                        reinterpret_cast<LPARAM>(&ctx));
  return ctx.found;
}

std::wstring GetMonitorDeviceName(HMONITOR monitor) {
  if (!monitor) {
    return L"";
  }
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!::GetMonitorInfoW(monitor, &mi)) {
    return L"";
  }
  return std::wstring(mi.szDevice);
}

double GetMonitorScale(HMONITOR monitor) {
  UINT dpi = monitor ? FlutterDesktopGetDpiForMonitor(monitor) : 96U;
  if (dpi == 0U) {
    dpi = 96U;
  }
  return static_cast<double>(dpi) / 96.0;
}

LONG ScaleToPhysical(double logical, double scale) {
  return std::max<LONG>(1, static_cast<LONG>(std::lround(logical * scale)));
}

RECT ClampRectToWorkArea(const RECT& rect, const RECT& work) {
  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG work_h = std::max<LONG>(1, work.bottom - work.top);
  const LONG w =
      std::min<LONG>(std::max<LONG>(1, rect.right - rect.left), work_w);
  const LONG h =
      std::min<LONG>(std::max<LONG>(1, rect.bottom - rect.top), work_h);
  const LONG left = std::clamp(rect.left, work.left, work.right - w);
  const LONG top = std::clamp(rect.top, work.top, work.bottom - h);
  return RECT{left, top, left + w, top + h};
}

template <typename T>
const T* TryAs(const flutter::EncodableValue* value) {
  if (!value) {
    return nullptr;
  }
  return std::get_if<T>(
      static_cast<const flutter::EncodableValue::super*>(value));
}

bool TryGetDouble(const flutter::EncodableMap& map, const char* key,
                  double* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* d = TryAs<double>(&it->second)) {
    *out = *d;
    return true;
  }
  if (const auto* i32 = TryAs<int32_t>(&it->second)) {
    *out = static_cast<double>(*i32);
    return true;
  }
  if (const auto* i64 = TryAs<int64_t>(&it->second)) {
    *out = static_cast<double>(*i64);
    return true;
  }
  return false;
}

bool TryGetInt(const flutter::EncodableMap& map, const char* key, int* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* i32 = TryAs<int32_t>(&it->second)) {
    *out = static_cast<int>(*i32);
    return true;
  }
  if (const auto* i64 = TryAs<int64_t>(&it->second)) {
    *out = static_cast<int>(*i64);
    return true;
  }
  if (const auto* d = TryAs<double>(&it->second)) {
    *out = static_cast<int>(*d);
    return true;
  }
  return false;
}

bool TryGetUInt32(const flutter::EncodableMap& map, const char* key,
                  uint32_t* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* i64 = TryAs<int64_t>(&it->second)) {
    *out = static_cast<uint32_t>(*i64);
    return true;
  }
  if (const auto* i32 = TryAs<int32_t>(&it->second)) {
    *out = static_cast<uint32_t>(*i32);
    return true;
  }
  return false;
}

bool TryGetBool(const flutter::EncodableMap& map, const char* key, bool* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* b = TryAs<bool>(&it->second)) {
    *out = *b;
    return true;
  }
  return false;
}

bool TryGetString(const flutter::EncodableMap& map, const char* key,
                  std::string* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (const auto* s = TryAs<std::string>(&it->second)) {
    *out = *s;
    return true;
  }
  return false;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return L"";
  }
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return L"";
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        wide.data(), needed);
  return wide;
}

std::wstring GetCurrentExePath() {
  std::vector<wchar_t> buf(MAX_PATH, L'\0');
  while (buf.size() <= 32768U) {
    const DWORD len = ::GetModuleFileNameW(
        nullptr, buf.data(), static_cast<DWORD>(buf.size()));
    if (len == 0) {
      return L"";
    }
    if (len < buf.size() - 1U) {
      return std::wstring(buf.data(), len);
    }
    buf.resize(buf.size() * 2U, L'\0');
  }
  return L"";
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool island_process_mode)
    : project_(project), island_process_mode_(island_process_mode) {}

FlutterWindow::~FlutterWindow() {
  TerminateIslandProcess();
  if (island_job_) {
    ::CloseHandle(island_job_);
    island_job_ = nullptr;
  }
  if (bg_brush_) {
    ::DeleteObject(bg_brush_);
    bg_brush_ = nullptr;
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }
  // Win32Window::CreateWithStyle 建窗前会先调用一次 Destroy() 清理旧状态；
  // 进入 OnCreate 时必须重置 destroying_，避免主窗整个生命周期被误判为正在销毁。
  destroying_ = false;

  RECT frame = GetClientArea();
  const int init_w = std::max<int>(1, static_cast<int>(frame.right - frame.left));
  const int init_h = std::max<int>(1, static_cast<int>(frame.bottom - frame.top));

  if (island_process_mode_) {
    SetProcessEfficiencyMode(true);
    ApplyTransparentIslandChrome(GetHandle());

    flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
        init_w, init_h, project_);
    if (!flutter_controller_->engine() || !flutter_controller_->view()) {
      return false;
    }
    // Intentionally skip RegisterPlugins in --island mode: the child window
    // renders pure Flutter UI and manages its own frameless transparent HWND
    // via qingya/island_window without window_manager / tray_manager hooks.
    SetupIslandWindowChannel();
    SetChildContent(flutter_controller_->view()->GetNativeWindow(),
                    /*focus=*/false);
    // Stay hidden until the main process pushes visible=true via IPC.
    flutter_controller_->ForceRedraw();
    return true;
  }

  bg_brush_ = ::CreateSolidBrush(bg_color_);
  ApplyModernWindowChrome(GetHandle());

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      init_w, init_h, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupWindowGeometryChannel();
  SetupIslandProcessChannel();
  SetupUpdaterChannel();
  SetupNotificationChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow(),
                  /*focus=*/true);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::OnDestroy() {
  if (!GetHandle() && !flutter_controller_) {
    Win32Window::OnDestroy();
    return;
  }
  destroying_ = true;
  CancelBackgroundMemoryTrim();
  TerminateIslandProcess();
  if (island_job_) {
    ::CloseHandle(island_job_);
    island_job_ = nullptr;
  }
  if (toast_notifier_) {
    toast_notifier_->Shutdown();
    toast_notifier_.reset();
  }
  notification_channel_.reset();
  updater_channel_.reset();
  island_window_channel_.reset();
  island_process_channel_.reset();
  geometry_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }
  if (bg_brush_) {
    ::DeleteObject(bg_brush_);
    bg_brush_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::ApplyModernWindowChrome(HWND hwnd) {
  if (!hwnd) return;
  // 1px top DWM sheet preserves Windows 11 rounded corners, native drop shadow,
  // and silky DWM maximize/minimize/restore transitions with a custom titlebar.
  const MARGINS margins{0, 0, 1, 0};
  ::DwmExtendFrameIntoClientArea(hwnd, &margins);

  const DWORD corner_pref = DWMWCP_ROUND;
  ::DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                          sizeof(corner_pref));

  const BOOL dark = dark_theme_ ? TRUE : FALSE;
  ::DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark,
                          sizeof(dark));
}

void FlutterWindow::ApplyTransparentIslandChrome(HWND hwnd) {
  if (!hwnd) return;
  // Zero DWM margins eliminate any square drop-shadow frame around the pill.
  const MARGINS zero_margins{0, 0, 0, 0};
  ::DwmExtendFrameIntoClientArea(hwnd, &zero_margins);

  // Prevent Windows 11 DWM from adding forced corner rounding or a 1px border
  // around the transparent popup canvas.
  const DWORD corner_pref = DWMWCP_DONOTROUND;
  ::DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                          sizeof(corner_pref));
  const COLORREF border_none = DWMWA_COLOR_NONE;
  ::DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border_none,
                          sizeof(border_none));

  // Apply ACCENT_ENABLE_TRANSPARENTGRADIENT (same mechanism proven by
  // window_manager.setBackgroundColor(Colors.transparent)) so Flutter's
  // Skia/ANGLE compositor blends transparent pixels directly against DWM.
  HMODULE user32 = ::GetModuleHandleW(L"user32.dll");
  if (!user32) return;
  struct AccentPolicy {
    int accent_state;
    int flags;
    int color;
    int animation_id;
  };
  struct WindowCompositionAttribData {
    int attribute;
    PVOID data;
    ULONG data_size;
  };
  using SetWindowCompositionAttributeFn =
      BOOL(WINAPI*)(HWND, WindowCompositionAttribData*);
  auto fn = reinterpret_cast<SetWindowCompositionAttributeFn>(
      ::GetProcAddress(user32, "SetWindowCompositionAttribute"));
  if (fn) {
    // 2 == ACCENT_ENABLE_TRANSPARENTGRADIENT, 19 == WCA_ACCENT_POLICY.
    AccentPolicy policy{2, 2, 0, 0};
    WindowCompositionAttribData data{
        19, &policy, static_cast<ULONG>(sizeof(policy))};
    fn(hwnd, &data);
  }
}

void FlutterWindow::SetThemeBackground(uint32_t argb, bool dark) {
  const BYTE r = static_cast<BYTE>((argb >> 16) & 0xFFU);
  const BYTE g = static_cast<BYTE>((argb >> 8) & 0xFFU);
  const BYTE b = static_cast<BYTE>(argb & 0xFFU);
  const COLORREF next_color = RGB(r, g, b);
  if (next_color != bg_color_ || !bg_brush_) {
    bg_color_ = next_color;
    if (bg_brush_) {
      ::DeleteObject(bg_brush_);
    }
    bg_brush_ = ::CreateSolidBrush(bg_color_);
  }
  dark_theme_ = dark;
  HWND hwnd = GetHandle();
  ApplyModernWindowChrome(hwnd);
  if (hwnd) {
    ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                       SWP_FRAMECHANGED);
  }
}

void FlutterWindow::SetupWindowGeometryChannel() {
  geometry_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kGeometryChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  geometry_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleGeometryMethodCall(call, std::move(result));
      });
}

void FlutterWindow::SetupIslandProcessChannel() {
  island_process_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kIslandProcessChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  island_process_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleIslandProcessMethodCall(call, std::move(result));
      });
}

void FlutterWindow::SetupIslandWindowChannel() {
  island_window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kIslandWindowChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  island_window_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleIslandWindowMethodCall(call, std::move(result));
      });
}

void FlutterWindow::SetupUpdaterChannel() {
  updater_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kUpdaterChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  updater_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleUpdaterMethodCall(call, std::move(result));
  });
}

void FlutterWindow::SetupNotificationChannel() {
  toast_notifier_ = std::make_unique<ToastNotifier>(GetHandle());
  notification_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kNotificationChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  notification_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleNotificationMethodCall(call, std::move(result));
      });
}

void FlutterWindow::HandleNotificationMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "showNotification") {
    result->NotImplemented();
    return;
  }
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());
  ToastRequest req;
  if (!args || !TryGetString(*args, "title", &req.title) || req.title.empty()) {
    result->Error("invalid_args", "title is required");
    return;
  }
  TryGetString(*args, "body", &req.body);
  TryGetString(*args, "attribution", &req.attribution);
  TryGetString(*args, "tag", &req.tag);
  TryGetString(*args, "group", &req.group);
  TryGetString(*args, "payload", &req.payload);
  TryGetBool(*args, "silent", &req.silent);

  if (!toast_notifier_) {
    toast_notifier_ = std::make_unique<ToastNotifier>(GetHandle());
  }
  std::string err;
  if (!toast_notifier_->Show(req, &err)) {
    result->Error("toast_failed", err.empty() ? "Show toast failed" : err);
    return;
  }
  result->Success(flutter::EncodableValue(true));
}

void FlutterWindow::DrainToastActivations() {
  if (!toast_notifier_ || !notification_channel_) {
    return;
  }
  const auto payloads = toast_notifier_->DrainActivations();
  for (const auto& payload : payloads) {
    flutter::EncodableMap args;
    args[flutter::EncodableValue("payload")] = flutter::EncodableValue(payload);
    notification_channel_->InvokeMethod(
        "onNotificationActivated",
        std::make_unique<flutter::EncodableValue>(args));
  }
}

void FlutterWindow::HandleUpdaterMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "launchInstaller") {
    result->NotImplemented();
    return;
  }
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());
  std::string raw_path;
  if (!args || !TryGetString(*args, "path", &raw_path) || raw_path.empty()) {
    result->Error("invalid_args", "path is required");
    return;
  }
  std::string raw_args;
  TryGetString(*args, "arguments", &raw_args);

  std::wstring wpath = Utf8ToWide(raw_path);
  if (wpath.empty()) {
    result->Error("invalid_path", "Invalid installer path encoding");
    return;
  }
  std::replace(wpath.begin(), wpath.end(), L'/', L'\\');

  const DWORD attrs = ::GetFileAttributesW(wpath.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES ||
      (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    result->Error("file_not_found", "Installer file not found");
    return;
  }

  std::wstring wdir;
  const size_t slash = wpath.find_last_of(L'\\');
  if (slash != std::wstring::npos && slash > 0) {
    wdir = wpath.substr(0, slash);
  }
  const std::wstring wargs = Utf8ToWide(raw_args);

  SHELLEXECUTEINFOW sei{};
  sei.cbSize = sizeof(sei);
  sei.fMask = SEE_MASK_NOASYNC;
  sei.hwnd = nullptr;
  sei.lpVerb = L"open";
  sei.lpFile = wpath.c_str();
  sei.lpParameters = wargs.empty() ? nullptr : wargs.c_str();
  sei.lpDirectory = wdir.empty() ? nullptr : wdir.c_str();
  sei.nShow = SW_SHOWNORMAL;

  if (!::ShellExecuteExW(&sei)) {
    const DWORD err = ::GetLastError();
    if (err == ERROR_CANCELLED) {
      result->Error("cancelled", "User cancelled installer launch");
      return;
    }
    result->Error("launch_failed",
                  "ShellExecuteExW failed with error " + std::to_string(err));
    return;
  }
  result->Success(flutter::EncodableValue(true));
}

void FlutterWindow::HandleIslandProcessMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());

  if (method == "spawnIslandProcess") {
    int port = 0;
    std::string token;
    if (!args || !TryGetInt(*args, "port", &port) || port <= 0 ||
        port > 65535 || !TryGetString(*args, "token", &token) ||
        token.empty()) {
      result->Error("invalid_args", "valid port and token are required");
      return;
    }
    result->Success(flutter::EncodableValue(SpawnIslandProcess(port, token)));
    return;
  }

  if (method == "isIslandProcessAlive") {
    result->Success(flutter::EncodableValue(IsIslandProcessAlive()));
    return;
  }

  if (method == "terminateIslandProcess") {
    TerminateIslandProcess();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "getMainMonitorDevice") {
    const std::wstring device = GetMonitorDeviceName(ResolveMainMonitor());
    result->Success(flutter::EncodableValue(Utf8FromUtf16(device.c_str())));
    return;
  }

  result->NotImplemented();
}

void FlutterWindow::HandleIslandWindowMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());

  if (method == "positionIsland") {
    double width = 108.0;
    double height = 18.0;
    std::string monitor_device;
    bool lock_monitor = false;
    bool ensure_visible = false;
    if (!args || !TryGetDouble(*args, "width", &width) ||
        !TryGetDouble(*args, "height", &height)) {
      result->Error("invalid_args", "width and height are required");
      return;
    }
    TryGetString(*args, "monitorDevice", &monitor_device);
    TryGetBool(*args, "lockMonitor", &lock_monitor);
    TryGetBool(*args, "ensureVisible", &ensure_visible);
    const bool ok = ApplyIslandPlacement(
        width, height, Utf8ToWide(monitor_device), lock_monitor,
        ensure_visible);
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "hideIsland") {
    HideIslandWindow();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "exitIsland") {
    result->Success(flutter::EncodableValue(true));
    if (HWND hwnd = GetHandle()) {
      ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
    } else {
      ::PostQuitMessage(0);
    }
    return;
  }

  result->NotImplemented();
}

void FlutterWindow::HandleGeometryMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());

  if (method == "getWindowState") {
    HWND hwnd = GetHandle();
    flutter::EncodableMap resp;
    resp[flutter::EncodableValue("minimized")] =
        flutter::EncodableValue(hwnd != nullptr && ::IsIconic(hwnd) != FALSE);
    resp[flutter::EncodableValue("maximized")] =
        flutter::EncodableValue(hwnd != nullptr && ::IsZoomed(hwnd) != FALSE);
    resp[flutter::EncodableValue("visible")] = flutter::EncodableValue(
        hwnd != nullptr && ::IsWindowVisible(hwnd) != FALSE);
    resp[flutter::EncodableValue("focused")] = flutter::EncodableValue(
        hwnd != nullptr && ::GetForegroundWindow() == hwnd);
    result->Success(flutter::EncodableValue(resp));
    return;
  }

  if (method == "setThemeBackground") {
    uint32_t argb = 0xFFF6F5F2U;
    bool dark = false;
    if (args) {
      TryGetUInt32(*args, "argb", &argb);
      TryGetBool(*args, "dark", &dark);
    }
    SetThemeBackground(argb, dark);
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "minimizeWindow") {
    result->Success(flutter::EncodableValue(MinimizeMainWindow()));
    return;
  }

  if (method == "hideWindow") {
    result->Success(flutter::EncodableValue(HideMainWindowToTray()));
    return;
  }

  if (method == "setMaximized") {
    bool maximized = false;
    if (args) {
      TryGetBool(*args, "maximized", &maximized);
    }
    result->Success(flutter::EncodableValue(SetMaximized(maximized)));
    return;
  }

  if (method == "presentMainWindow") {
    bool maximize = false;
    bool preserve_state = true;
    if (args) {
      TryGetBool(*args, "maximize", &maximize);
      TryGetBool(*args, "preserveState", &preserve_state);
    }
    result->Success(
        flutter::EncodableValue(PresentMainWindow(maximize, preserve_state)));
    return;
  }

  if (method == "captureMainBounds") {
    result->Success(flutter::EncodableValue(CaptureMainBounds()));
    return;
  }

  if (method == "centerOnActiveDisplay") {
    double width = 1180.0;
    double height = 760.0;
    if (args) {
      TryGetDouble(*args, "width", &width);
      TryGetDouble(*args, "height", &height);
    }
    result->Success(
        flutter::EncodableValue(CenterOnActiveDisplay(width, height)));
    return;
  }

  if (method == "trimMemory") {
    TrimProcessMemory();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  result->NotImplemented();
}

bool FlutterWindow::EnsureIslandJobObject() {
  if (island_job_) {
    return true;
  }
  HANDLE job = ::CreateJobObjectW(nullptr, nullptr);
  if (!job) {
    return false;
  }
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
  info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if (!::SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info,
                                 sizeof(info))) {
    ::CloseHandle(job);
    return false;
  }
  island_job_ = job;
  return true;
}

bool FlutterWindow::SpawnIslandProcess(int port, const std::string& token) {
  if (destroying_ || island_process_mode_) {
    return false;
  }
  TerminateIslandProcess();

  const std::wstring exe_path = GetCurrentExePath();
  if (exe_path.empty()) {
    return false;
  }

  std::wstring exe_dir;
  const size_t slash = exe_path.find_last_of(L"\\/");
  if (slash != std::wstring::npos && slash > 0) {
    exe_dir = exe_path.substr(0, slash);
  }

  std::wstring cmd = L"\"" + exe_path + L"\" --island --island-port=" +
                     std::to_wstring(port) + L" --island-token=" +
                     Utf8ToWide(token);
  std::vector<wchar_t> cmd_buf(cmd.begin(), cmd.end());
  cmd_buf.push_back(L'\0');

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  if (!::CreateProcessW(exe_path.c_str(), cmd_buf.data(), nullptr, nullptr,
                        FALSE, CREATE_SUSPENDED, nullptr,
                        exe_dir.empty() ? nullptr : exe_dir.c_str(), &si,
                        &pi)) {
    return false;
  }

  if (EnsureIslandJobObject()) {
    ::AssignProcessToJobObject(island_job_, pi.hProcess);
  }
  ::ResumeThread(pi.hThread);
  ::CloseHandle(pi.hThread);
  island_process_ = pi.hProcess;
  return true;
}

bool FlutterWindow::IsIslandProcessAlive() {
  if (!island_process_) {
    return false;
  }
  const DWORD wait = ::WaitForSingleObject(island_process_, 0);
  if (wait == WAIT_TIMEOUT) {
    return true;
  }
  ::CloseHandle(island_process_);
  island_process_ = nullptr;
  return false;
}

void FlutterWindow::TerminateIslandProcess() {
  if (!island_process_) {
    return;
  }
  if (::WaitForSingleObject(island_process_, 0) == WAIT_TIMEOUT) {
    ::TerminateProcess(island_process_, 0);
  }
  ::CloseHandle(island_process_);
  island_process_ = nullptr;
}

HMONITOR FlutterWindow::ResolveMainMonitor() {
  if (!saved_main_monitor_device_.empty()) {
    if (HMONITOR matched = FindMonitorByDeviceName(saved_main_monitor_device_)) {
      return matched;
    }
  }
  if (has_saved_main_rect_) {
    if (HMONITOR matched =
            ::MonitorFromRect(&saved_main_rect_, MONITOR_DEFAULTTONEAREST)) {
      return matched;
    }
  }
  if (HWND hwnd = GetHandle()) {
    if (::IsWindowVisible(hwnd) && !::IsIconic(hwnd)) {
      if (HMONITOR matched =
              ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST)) {
        return matched;
      }
    }
  }
  POINT cursor{};
  if (::GetCursorPos(&cursor)) {
    if (HMONITOR matched =
            ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)) {
      return matched;
    }
  }
  const POINT origin{0, 0};
  return ::MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
}

bool FlutterWindow::CaptureMainBounds() {
  HWND hwnd = GetHandle();
  if (!hwnd || ::IsIconic(hwnd) || !::IsWindowVisible(hwnd)) {
    return false;
  }
  HMONITOR mon = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  if (mon) {
    saved_main_monitor_device_ = GetMonitorDeviceName(mon);
  }
  const bool maximized = ::IsZoomed(hwnd) != FALSE;
  saved_main_maximized_ = maximized;
  if (!maximized) {
    RECT rect{};
    if (::GetWindowRect(hwnd, &rect) && rect.right > rect.left &&
        rect.bottom > rect.top) {
      saved_main_rect_ = rect;
      has_saved_main_rect_ = true;
    }
  }
  return true;
}

bool FlutterWindow::MinimizeMainWindow() {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;
  main_shown_once_ = true;
  CaptureMainBounds();
  if (!::IsIconic(hwnd)) {
    // Use native WM_SYSCOMMAND so Windows DWM plays the standard minimize
    // animation down to the taskbar without flickering or proxy windows.
    ::PostMessageW(hwnd, WM_SYSCOMMAND, SC_MINIMIZE, 0);
  }
  return true;
}

bool FlutterWindow::HideMainWindowToTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;
  main_shown_once_ = true;
  CaptureMainBounds();
  NotifyMainBackgrounded(/*minimized=*/false);
  if (::IsWindowVisible(hwnd)) {
    ::ShowWindow(hwnd, SW_HIDE);
  }
  return true;
}

bool FlutterWindow::SetMaximized(bool maximized) {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;
  ::PostMessageW(hwnd, WM_SYSCOMMAND, maximized ? SC_MAXIMIZE : SC_RESTORE, 0);
  return true;
}

bool FlutterWindow::PresentMainWindow(bool maximize, bool preserve_state) {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;

  main_shown_once_ = true;

  if (::IsIconic(hwnd)) {
    ::SendMessageW(hwnd, WM_SYSCOMMAND, SC_RESTORE, 0);
    if (!preserve_state && maximize && !::IsZoomed(hwnd)) {
      ::PostMessageW(hwnd, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
    }
  } else if (!::IsWindowVisible(hwnd)) {
    if (has_saved_main_rect_) {
      HMONITOR mon = ResolveMainMonitor();
      MONITORINFO mi{};
      mi.cbSize = sizeof(mi);
      if (mon && ::GetMonitorInfoW(mon, &mi)) {
        const RECT clamped = ClampRectToWorkArea(saved_main_rect_, mi.rcWork);
        ::SetWindowPos(hwnd, nullptr, clamped.left, clamped.top,
                       clamped.right - clamped.left,
                       clamped.bottom - clamped.top,
                       SWP_NOACTIVATE | SWP_NOZORDER);
      }
    }
    const bool want_max = preserve_state ? saved_main_maximized_ : maximize;
    ::ShowWindow(hwnd, want_max ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
  } else if (!preserve_state) {
    if (maximize && !::IsZoomed(hwnd)) {
      ::PostMessageW(hwnd, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
    } else if (!maximize && ::IsZoomed(hwnd)) {
      ::PostMessageW(hwnd, WM_SYSCOMMAND, SC_RESTORE, 0);
    }
  }

  ::SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
  ::BringWindowToTop(hwnd);
  const BOOL focused = ::SetForegroundWindow(hwnd);
  if (!focused || ::GetForegroundWindow() != hwnd) {
    ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    ::SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    ::BringWindowToTop(hwnd);
    ::SetForegroundWindow(hwnd);
  }
  if (::GetForegroundWindow() == hwnd && flutter_controller_ &&
      flutter_controller_->view()) {
    if (HWND child = flutter_controller_->view()->GetNativeWindow()) {
      ::SetFocus(child);
    }
  }

  NotifyMainForegrounded();
  return true;
}

bool FlutterWindow::CenterOnActiveDisplay(double logical_width,
                                          double logical_height) {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;

  POINT cursor{};
  HMONITOR monitor = nullptr;
  if (::GetCursorPos(&cursor)) {
    monitor = ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
  }
  if (!monitor) {
    monitor = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  }
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!monitor || !::GetMonitorInfoW(monitor, &mi)) {
    return false;
  }

  const RECT work = mi.rcWork;
  const double scale = GetMonitorScale(monitor);
  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG work_h = std::max<LONG>(1, work.bottom - work.top);
  const LONG phys_w =
      std::min(ScaleToPhysical(logical_width, scale), work_w);
  const LONG phys_h =
      std::min(ScaleToPhysical(logical_height, scale), work_h);
  const LONG left = work.left + (work_w - phys_w) / 2;
  const LONG top = work.top + (work_h - phys_h) / 2;
  ::SetWindowPos(hwnd, nullptr, left, top, phys_w, phys_h,
                 SWP_NOACTIVATE | SWP_NOZORDER);
  saved_main_monitor_device_ = mi.szDevice;
  saved_main_rect_ = RECT{left, top, left + phys_w, top + phys_h};
  has_saved_main_rect_ = true;
  return true;
}

void FlutterWindow::NotifyMainBackgrounded(bool minimized) {
  if (destroying_ || !main_shown_once_) return;
  if (main_backgrounded_) {
    return;
  }
  main_backgrounded_ = true;
  SetProcessEfficiencyMode(true);
  ScheduleBackgroundMemoryTrim();
  PostVisibilitySync(/*visible=*/false, minimized, /*maximized=*/false);
}

void FlutterWindow::NotifyMainForegrounded() {
  if (destroying_) return;
  HWND hwnd = GetHandle();
  const bool maximized = (hwnd != nullptr && ::IsZoomed(hwnd) != FALSE);
  if (!main_backgrounded_) {
    return;
  }
  main_backgrounded_ = false;
  CancelBackgroundMemoryTrim();
  SetProcessEfficiencyMode(false);
  PostVisibilitySync(/*visible=*/true, /*minimized=*/false, maximized);
}

void FlutterWindow::ScheduleBackgroundMemoryTrim() {
  HWND hwnd = GetHandle();
  if (!hwnd || destroying_) return;
  ::SetTimer(hwnd, kTrimMemoryTimerId, kTrimMemoryDelayMs, nullptr);
  trim_timer_active_ = true;
}

void FlutterWindow::CancelBackgroundMemoryTrim() {
  if (!trim_timer_active_) return;
  trim_timer_active_ = false;
  if (HWND hwnd = GetHandle()) {
    ::KillTimer(hwnd, kTrimMemoryTimerId);
  }
}

void FlutterWindow::PostVisibilitySync(bool visible, bool minimized,
                                       bool maximized) {
  pending_vis_visible_ = visible;
  pending_vis_minimized_ = minimized;
  pending_vis_maximized_ = maximized;
  pending_vis_monitor_device_ =
      Utf8FromUtf16(GetMonitorDeviceName(ResolveMainMonitor()).c_str());
  if (HWND hwnd = GetHandle()) {
    ::PostMessageW(hwnd, kWmQingyaVisibilitySync, 0, 0);
  }
}

void FlutterWindow::PostMaximizedSync(bool maximized) {
  if (maximized == last_reported_maximized_) return;
  last_reported_maximized_ = maximized;
  if (HWND hwnd = GetHandle()) {
    ::PostMessageW(hwnd, kWmQingyaMaximizedSync, maximized ? 1 : 0, 0);
  }
}

HMONITOR FlutterWindow::ResolveIslandMonitor(
    const std::wstring& preferred_device, bool lock_monitor) {
  if (!preferred_device.empty()) {
    if (HMONITOR matched = FindMonitorByDeviceName(preferred_device)) {
      return matched;
    }
  }
  if (!lock_monitor && !island_monitor_device_.empty()) {
    if (HMONITOR matched = FindMonitorByDeviceName(island_monitor_device_)) {
      return matched;
    }
  }
  POINT cursor{};
  if (::GetCursorPos(&cursor)) {
    if (HMONITOR matched =
            ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)) {
      return matched;
    }
  }
  if (HWND hwnd = GetHandle()) {
    if (HMONITOR matched =
            ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST)) {
      return matched;
    }
  }
  const POINT origin{0, 0};
  return ::MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
}

void FlutterWindow::ApplyPhysicalBounds(HWND hwnd, HWND insert_after,
                                        const RECT& target, UINT extra_flags) {
  const LONG width = std::max<LONG>(1, target.right - target.left);
  const LONG height = std::max<LONG>(1, target.bottom - target.top);
  const UINT flags = SWP_NOACTIVATE | extra_flags;

  applying_island_bounds_ = true;
  ::SetWindowPos(hwnd, insert_after, target.left, target.top, width, height,
                 flags);

  RECT actual{};
  if (::GetWindowRect(hwnd, &actual) &&
      (actual.left != target.left || actual.top != target.top ||
       actual.right != target.right || actual.bottom != target.bottom)) {
    ::SetWindowPos(hwnd, insert_after, target.left, target.top, width, height,
                   SWP_NOACTIVATE |
                       (insert_after == nullptr ? SWP_NOZORDER : 0U));
  }
  applying_island_bounds_ = false;
}

void FlutterWindow::CenterIslandClientArea(HWND hwnd, const RECT& work,
                                           LONG phys_y) {
  if (!hwnd) return;
  RECT client{};
  POINT client_origin{0, 0};
  RECT win{};
  if (!::GetClientRect(hwnd, &client) ||
      !::ClientToScreen(hwnd, &client_origin) || !::GetWindowRect(hwnd, &win)) {
    return;
  }
  const LONG client_w = std::max<LONG>(1, client.right - client.left);
  const LONG client_h = std::max<LONG>(1, client.bottom - client.top);

  if (flutter_controller_ && flutter_controller_->view()) {
    HWND child = flutter_controller_->view()->GetNativeWindow();
    if (child) {
      RECT child_rect{};
      if (!::GetClientRect(child, &child_rect) ||
          (child_rect.right - child_rect.left) != client_w ||
          (child_rect.bottom - child_rect.top) != client_h) {
        ::MoveWindow(child, 0, 0, client_w, client_h, TRUE);
      }
    }
  }

  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG clamped_w = std::min(client_w, work_w);
  const LONG desired_client_left = std::clamp(
      work.left + (work_w - clamped_w) / 2, work.left, work.right - clamped_w);
  const LONG dx = desired_client_left - client_origin.x;
  const LONG dy = phys_y - win.top;
  if (dx != 0 || dy != 0) {
    applying_island_bounds_ = true;
    ::SetWindowPos(hwnd, HWND_TOPMOST, win.left + dx, win.top + dy, 0, 0,
                   SWP_NOACTIVATE | SWP_NOSIZE);
    applying_island_bounds_ = false;
  }
}

bool FlutterWindow::ApplyIslandPlacement(double logical_width,
                                         double logical_height,
                                         const std::wstring& preferred_device,
                                         bool lock_monitor,
                                         bool ensure_visible) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }

  const double safe_w = std::clamp(logical_width, 1.0, 10000.0);
  const double safe_h = std::clamp(logical_height, 1.0, 10000.0);

  HMONITOR monitor = ResolveIslandMonitor(preferred_device, lock_monitor);
  if (!monitor) {
    return false;
  }

  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!::GetMonitorInfoW(monitor, &mi)) {
    return false;
  }
  island_monitor_device_ = mi.szDevice;
  island_logical_w_ = safe_w;
  island_logical_h_ = safe_h;

  const RECT work = mi.rcWork;
  const double scale = GetMonitorScale(monitor);
  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG work_h = std::max<LONG>(1, work.bottom - work.top);
  const LONG phys_w = std::min(ScaleToPhysical(safe_w, scale), work_w);
  const LONG phys_h = std::min(ScaleToPhysical(safe_h, scale), work_h);
  const LONG phys_x = std::clamp(work.left + (work_w - phys_w) / 2, work.left,
                                 work.right - phys_w);
  const LONG phys_y = std::clamp(work.top, work.top, work.bottom - phys_h);

  const bool was_visible = (::IsWindowVisible(hwnd) != FALSE);
  const RECT target{phys_x, phys_y, phys_x + phys_w, phys_y + phys_h};
  ApplyPhysicalBounds(hwnd, HWND_TOPMOST, target, SWP_FRAMECHANGED);

  if (ensure_visible && !was_visible) {
    ApplyTransparentIslandChrome(hwnd);
    applying_island_bounds_ = true;
    ::ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    applying_island_bounds_ = false;
    ApplyPhysicalBounds(hwnd, HWND_TOPMOST, target, 0U);
  }
  CenterIslandClientArea(hwnd, work, phys_y);
  if (flutter_controller_) {
    flutter_controller_->ForceRedraw();
  }
  return true;
}

void FlutterWindow::HideIslandWindow() {
  island_monitor_device_.clear();
  if (HWND hwnd = GetHandle()) {
    if (::IsWindowVisible(hwnd)) {
      ::ShowWindow(hwnd, SW_HIDE);
    }
  }
  TrimProcessMemory();
}

LRESULT FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (island_process_mode_) {
    switch (message) {
      case WM_MOUSEACTIVATE:
        return MA_NOACTIVATE;

      case WM_ACTIVATE:
        // Never steal focus from the user's active application.
        return 0;

      case WM_NCCALCSIZE:
        if (wparam == TRUE) {
          return 0;
        }
        break;

      case WM_NCACTIVATE:
        return TRUE;

      case WM_GETMINMAXINFO: {
        auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
        if (mmi) {
          mmi->ptMinTrackSize.x = 1;
          mmi->ptMinTrackSize.y = 1;
        }
        return 0;
      }

      case WM_ERASEBKGND:
        // Transparent composition surface: skip opaque GDI background fill.
        return 1;
    }

    // Give Flutter an opportunity to handle top-level window messages first
    // (critical for WM_DPICHANGED so Flutter updates its devicePixelRatio
    // before we re-anchor the island window in physical pixels).
    if (flutter_controller_) {
      std::optional<LRESULT> result =
          flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                        lparam);
      if (result) {
        return *result;
      }
    }

    switch (message) {
      case WM_DWMCOMPOSITIONCHANGED:
        ApplyTransparentIslandChrome(hwnd);
        break;

      case WM_DPICHANGED:
        if (applying_island_bounds_) {
          return 0;
        }
        if (island_logical_w_ > 0.0 && island_logical_h_ > 0.0) {
          ApplyIslandPlacement(island_logical_w_, island_logical_h_, L"",
                               /*lock_monitor=*/false,
                               /*ensure_visible=*/false);
        }
        return 0;

      case WM_DISPLAYCHANGE:
        if (::IsWindowVisible(hwnd) && island_logical_w_ > 0.0 &&
            island_logical_h_ > 0.0) {
          ApplyIslandPlacement(island_logical_w_, island_logical_h_, L"",
                               /*lock_monitor=*/false,
                               /*ensure_visible=*/false);
        }
        break;

      case WM_SETTINGCHANGE:
        if (wparam == SPI_SETWORKAREA && ::IsWindowVisible(hwnd) &&
            island_logical_w_ > 0.0 && island_logical_h_ > 0.0) {
          ApplyIslandPlacement(island_logical_w_, island_logical_h_, L"",
                               /*lock_monitor=*/false,
                               /*ensure_visible=*/false);
        }
        break;

      case WM_FONTCHANGE:
        if (flutter_controller_) {
          flutter_controller_->engine()->ReloadSystemFonts();
        }
        break;
    }

    return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  }

  // ── Main window mode ─────────────────────────────────────────────────────
  if (message == WM_TIMER && wparam == kTrimMemoryTimerId) {
    CancelBackgroundMemoryTrim();
    if (main_backgrounded_ && !destroying_) {
      TrimProcessMemory();
    }
    return 0;
  }
  if (message == kWmQingyaToastActivated) {
    DrainToastActivations();
    return 0;
  }
  if (message == kWmQingyaVisibilitySync) {
    if (!destroying_ && geometry_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("visible")] =
          flutter::EncodableValue(pending_vis_visible_);
      args[flutter::EncodableValue("minimized")] =
          flutter::EncodableValue(pending_vis_minimized_);
      args[flutter::EncodableValue("maximized")] =
          flutter::EncodableValue(pending_vis_maximized_);
      args[flutter::EncodableValue("monitorDevice")] =
          flutter::EncodableValue(pending_vis_monitor_device_);
      geometry_channel_->InvokeMethod(
          "onMainVisibilityChanged",
          std::make_unique<flutter::EncodableValue>(args));
    }
    return 0;
  }
  if (message == kWmQingyaMaximizedSync) {
    if (!destroying_ && geometry_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("maximized")] =
          flutter::EncodableValue(wparam != 0);
      geometry_channel_->InvokeMethod(
          "onMainMaximizedChanged",
          std::make_unique<flutter::EncodableValue>(args));
    }
    return 0;
  }

  // Paint the active theme scaffold color on WM_ERASEBKGND to eliminate white
  // flashes during maximize, restore, and resize transitions.
  if (message == WM_ERASEBKGND && bg_brush_) {
    HDC hdc = reinterpret_cast<HDC>(wparam);
    RECT rc{};
    if (hdc && ::GetClientRect(hwnd, &rc)) {
      ::FillRect(hdc, &rc, bg_brush_);
      return 1;
    }
  }

  // Handle WM_NCCALCSIZE before window_manager so maximized insets use exact
  // monitor work area while keeping native DWM rounded corners, drop shadows,
  // and maximize/minimize animations intact.
  if (message == WM_NCCALCSIZE && wparam == TRUE && !::IsIconic(hwnd)) {
    const DWORD style =
        static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_STYLE));
    if ((style & WS_CAPTION) != 0 && (style & WS_THICKFRAME) != 0) {
      auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
      if (::IsZoomed(hwnd)) {
        HMONITOR mon =
            ::MonitorFromRect(&params->rgrc[0], MONITOR_DEFAULTTONEAREST);
        MONITORINFO mi{};
        mi.cbSize = sizeof(mi);
        if (mon && ::GetMonitorInfoW(mon, &mi)) {
          params->rgrc[0] = mi.rcWork;
          if (mi.rcWork.left == mi.rcMonitor.left &&
              mi.rcWork.top == mi.rcMonitor.top &&
              mi.rcWork.right == mi.rcMonitor.right &&
              mi.rcWork.bottom == mi.rcMonitor.bottom) {
            APPBARDATA abd{};
            abd.cbSize = sizeof(abd);
            if ((::SHAppBarMessage(ABM_GETSTATE, &abd) & ABS_AUTOHIDE) != 0) {
              params->rgrc[0].bottom -= 1;
            }
          }
          return 0;
        }
      } else {
        const LONG original_top = params->rgrc[0].top;
        const LRESULT def_res = ::DefWindowProcW(hwnd, message, wparam, lparam);
        if (def_res != 0) {
          return def_res;
        }
        params->rgrc[0].top =
            original_top + (IsWindows11OrGreaterNative() ? 0 : 1);
        return 0;
      }
    }
  }

  if (message == WM_DWMCOMPOSITIONCHANGED ||
      message == WM_DWMCOLORIZATIONCOLORCHANGED) {
    ApplyModernWindowChrome(hwnd);
    if (message == WM_DWMCOLORIZATIONCOLORCHANGED) {
      return 0;
    }
  }

  // Track main window minimize / restore / maximize transitions directly on
  // the Win32 thread so the child island process updates immediately.
  if (message == WM_SIZE) {
    if (wparam == SIZE_MINIMIZED) {
      NotifyMainBackgrounded(/*minimized=*/true);
    } else if (wparam == SIZE_MAXIMIZED || wparam == SIZE_RESTORED) {
      const bool zoomed = (wparam == SIZE_MAXIMIZED);
      PostMaximizedSync(zoomed);
      if (::IsWindowVisible(hwnd)) {
        main_shown_once_ = true;
        CaptureMainBounds();
        NotifyMainForegrounded();
      }
    }
  } else if (message == WM_SHOWWINDOW) {
    if (wparam == TRUE) {
      main_shown_once_ = true;
      if (!::IsIconic(hwnd)) {
        CaptureMainBounds();
        NotifyMainForegrounded();
      }
    } else if (wparam == FALSE && main_shown_once_ && !destroying_) {
      NotifyMainBackgrounded(/*minimized=*/false);
    }
  } else if (message == WM_EXITSIZEMOVE) {
    CaptureMainBounds();
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  if (message == WM_FONTCHANGE && flutter_controller_) {
    flutter_controller_->engine()->ReloadSystemFonts();
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
