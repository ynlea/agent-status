#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <flutter_windows.h>
#include <shellapi.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "toast_notifier.h"

namespace {

constexpr const char kGeometryChannelName[] = "qingya/window_geometry";
constexpr const char kUpdaterChannelName[] = "qingya/updater";
constexpr const char kNotificationChannelName[] = "qingya/notifications";
constexpr const wchar_t kTaskbarProxyClassName[] = L"QINGYA_TASKBAR_PROXY";
constexpr UINT kWmQingyaTaskbarRestore = WM_APP + 0x42;
constexpr UINT kWmQingyaTaskbarProxyClosed = WM_APP + 0x43;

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
  if (GetMonitorInfoW(hmon, &mi) && *ctx->target_device == mi.szDevice) {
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
  EnumDisplayMonitors(nullptr, nullptr, FindMonitorByDeviceProc,
                      reinterpret_cast<LPARAM>(&ctx));
  return ctx.found;
}

std::wstring GetMonitorDeviceName(HMONITOR monitor) {
  if (!monitor) {
    return L"";
  }
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(monitor, &mi)) {
    return L"";
  }
  return std::wstring(mi.szDevice);
}

double GetMonitorScale(HMONITOR monitor) {
  UINT dpi = monitor ? FlutterDesktopGetDpiForMonitor(monitor) : 96;
  if (dpi == 0) {
    dpi = 96;
  }
  return static_cast<double>(dpi) / 96.0;
}

LONG ScaleToPhysical(double logical, double scale) {
  return std::max<LONG>(1, static_cast<LONG>(std::lround(logical * scale)));
}

RECT ClampRectToWorkArea(const RECT& rect, const RECT& work) {
  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG work_h = std::max<LONG>(1, work.bottom - work.top);
  const LONG w = std::min<LONG>(std::max<LONG>(1, rect.right - rect.left), work_w);
  const LONG h = std::min<LONG>(std::max<LONG>(1, rect.bottom - rect.top), work_h);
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
  const int needed = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return L"";
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      wide.data(), needed);
  return wide;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupWindowGeometryChannel();
  SetupUpdaterChannel();
  SetupNotificationChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  DestroyTaskbarProxyWindow();
  if (toast_notifier_) {
    toast_notifier_->Shutdown();
    toast_notifier_.reset();
  }
  notification_channel_.reset();
  updater_channel_.reset();
  geometry_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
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

void FlutterWindow::SetupUpdaterChannel() {
  updater_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kUpdaterChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  updater_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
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

  const DWORD attrs = GetFileAttributesW(wpath.c_str());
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

  // Use ShellExecuteExW with SEE_MASK_NOASYNC and desktop owner (nullptr) so
  // UAC / SmartScreen / Inno Setup handoff finishes before qingya.exe exits.
  SHELLEXECUTEINFOW sei{};
  sei.cbSize = sizeof(sei);
  sei.fMask = SEE_MASK_NOASYNC;
  sei.hwnd = nullptr;
  sei.lpVerb = L"open";
  sei.lpFile = wpath.c_str();
  sei.lpParameters = wargs.empty() ? nullptr : wargs.c_str();
  sei.lpDirectory = wdir.empty() ? nullptr : wdir.c_str();
  sei.nShow = SW_SHOWNORMAL;

  if (!ShellExecuteExW(&sei)) {
    const DWORD err = GetLastError();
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

void FlutterWindow::HandleGeometryMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());

  if (method == "getWindowState") {
    HWND hwnd = GetHandle();
    flutter::EncodableMap resp;
    resp[flutter::EncodableValue("minimized")] =
        flutter::EncodableValue(hwnd != nullptr && IsIconic(hwnd) != FALSE);
    resp[flutter::EncodableValue("maximized")] =
        flutter::EncodableValue(hwnd != nullptr && IsZoomed(hwnd) != FALSE);
    resp[flutter::EncodableValue("visible")] = flutter::EncodableValue(
        hwnd != nullptr && IsWindowVisible(hwnd) != FALSE);
    result->Success(flutter::EncodableValue(resp));
    return;
  }

  if (method == "unminimizeWindow") {
    result->Success(flutter::EncodableValue(UnminimizeWindow()));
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
    bool preserve_state = false;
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

  if (method == "positionIsland") {
    double width = 0.0;
    double height = 0.0;
    bool lock_monitor = false;
    bool ensure_visible = false;
    if (!args || !TryGetDouble(*args, "width", &width) ||
        !TryGetDouble(*args, "height", &height)) {
      result->Error("invalid_args", "width and height are required");
      return;
    }
    TryGetBool(*args, "lockMonitor", &lock_monitor);
    TryGetBool(*args, "ensureVisible", &ensure_visible);
    result->Success(flutter::EncodableValue(
        ApplyIslandPlacement(width, height, lock_monitor, ensure_visible)));
    return;
  }

  if (method == "setIslandMode") {
    bool enabled = false;
    bool keep_taskbar = false;
    bool has_keep_taskbar = false;
    if (args) {
      TryGetBool(*args, "enabled", &enabled);
      has_keep_taskbar = TryGetBool(*args, "keepTaskbar", &keep_taskbar);
    }
    island_mode_ = enabled;
    if (enabled) {
      // Show the minimized taskbar proxy BEFORE stripping the main HWND's
      // taskbar entry so the Windows taskbar button stays continuously present.
      if (has_keep_taskbar) {
        SetTaskbarProxyVisible(keep_taskbar);
      }
      ApplyIslandWindowStyle(GetHandle());
    } else {
      island_monitor_device_.clear();
      island_logical_width_ = 0.0;
      island_logical_height_ = 0.0;
      RestoreMainWindowStyle(GetHandle());
      if (has_keep_taskbar && keep_taskbar) {
        SetTaskbarProxyVisible(true);
      }
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "setTaskbarProxy") {
    bool visible = false;
    if (args) {
      TryGetBool(*args, "visible", &visible);
    }
    result->Success(flutter::EncodableValue(SetTaskbarProxyVisible(visible)));
    return;
  }

  if (method == "restoreMainBounds") {
    double default_w = 1180.0;
    double default_h = 760.0;
    double min_w = 920.0;
    double min_h = 620.0;
    bool from_island = false;
    if (args) {
      TryGetDouble(*args, "defaultWidth", &default_w);
      TryGetDouble(*args, "defaultHeight", &default_h);
      TryGetDouble(*args, "minWidth", &min_w);
      TryGetDouble(*args, "minHeight", &min_h);
      TryGetBool(*args, "fromIsland", &from_island);
    }
    bool maximized = false;
    const bool ok = RestoreMainBounds(default_w, default_h, min_w, min_h,
                                      from_island, &maximized);
    flutter::EncodableMap resp;
    resp[flutter::EncodableValue("restored")] = flutter::EncodableValue(ok);
    resp[flutter::EncodableValue("maximized")] =
        flutter::EncodableValue(maximized);
    result->Success(flutter::EncodableValue(resp));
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

  result->NotImplemented();
}

HMONITOR FlutterWindow::ResolveTargetMonitor(
    const std::wstring& preferred_device, bool prefer_saved_main,
    bool prefer_cursor) {
  if (!preferred_device.empty()) {
    if (HMONITOR matched = FindMonitorByDeviceName(preferred_device)) {
      return matched;
    }
  }
  if (prefer_saved_main) {
    if (!saved_main_monitor_device_.empty()) {
      if (HMONITOR matched =
              FindMonitorByDeviceName(saved_main_monitor_device_)) {
        return matched;
      }
    }
    if (has_saved_main_rect_) {
      if (HMONITOR matched =
              MonitorFromRect(&saved_main_rect_, MONITOR_DEFAULTTONEAREST)) {
        return matched;
      }
    }
  }
  if (prefer_cursor) {
    POINT cursor{};
    if (GetCursorPos(&cursor)) {
      if (HMONITOR matched =
              MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)) {
        return matched;
      }
    }
  }
  if (HWND hwnd = GetHandle()) {
    if (HMONITOR matched = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST)) {
      return matched;
    }
  }
  const POINT origin{0, 0};
  return MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
}

bool FlutterWindow::CaptureMainBounds() {
  HWND hwnd = GetHandle();
  if (!hwnd || island_mode_ || island_style_applied_) {
    return false;
  }
  if (IsIconic(hwnd)) {
    return false;
  }
  {
    const DWORD style =
        static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_STYLE));
    constexpr DWORD kPopupStyle = static_cast<DWORD>(WS_POPUP);
    constexpr DWORD kOverlappedStyle = static_cast<DWORD>(WS_OVERLAPPEDWINDOW);
    constexpr DWORD kTransientStateMask =
        static_cast<DWORD>(WS_MINIMIZE | WS_MAXIMIZE | WS_VISIBLE);
    if ((style & kPopupStyle) == 0) {
      saved_main_style_ = (style & ~kTransientStateMask) | kOverlappedStyle;
      has_saved_main_style_ = true;
    }
    const DWORD exstyle =
        static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
    if ((exstyle & static_cast<DWORD>(WS_EX_TOOLWINDOW)) == 0) {
      saved_had_appwindow_ =
          (exstyle & static_cast<DWORD>(WS_EX_APPWINDOW)) != 0;
      has_saved_main_exstyle_ = true;
    }
  }
  HMONITOR mon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  if (mon) {
    saved_main_monitor_device_ = GetMonitorDeviceName(mon);
  }
  const bool maximized = IsZoomed(hwnd) != FALSE;
  saved_main_maximized_ = maximized;
  if (!maximized) {
    RECT rect{};
    if (GetWindowRect(hwnd, &rect) && rect.right > rect.left &&
        rect.bottom > rect.top) {
      saved_main_rect_ = rect;
      has_saved_main_rect_ = true;
    }
  }
  return true;
}

void FlutterWindow::ApplyIslandWindowStyle(HWND hwnd) {
  if (!hwnd) {
    return;
  }
  if (IsIconic(hwnd) || IsZoomed(hwnd)) {
    applying_native_bounds_ = true;
    ShowWindow(hwnd, SW_RESTORE);
    applying_native_bounds_ = false;
  }
  constexpr DWORD kPopupStyle = static_cast<DWORD>(WS_POPUP);
  constexpr DWORD kOverlappedStyle = static_cast<DWORD>(WS_OVERLAPPEDWINDOW);
  constexpr DWORD kTransientStateMask =
      static_cast<DWORD>(WS_MINIMIZE | WS_MAXIMIZE | WS_VISIBLE);
  constexpr DWORD kChromeMask = static_cast<DWORD>(
      WS_CAPTION | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX |
      WS_SYSMENU | WS_DLGFRAME | WS_BORDER | WS_MINIMIZE | WS_MAXIMIZE);
  const DWORD current =
      static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_STYLE));
  if (!has_saved_main_style_ && !island_style_applied_) {
    saved_main_style_ =
        ((current & ~kPopupStyle & ~kTransientStateMask) | kOverlappedStyle);
    has_saved_main_style_ = true;
  }
  const DWORD current_ex =
      static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
  if (!has_saved_main_exstyle_ && !island_style_applied_) {
    saved_had_appwindow_ =
        (current_ex & static_cast<DWORD>(WS_EX_APPWINDOW)) != 0;
    has_saved_main_exstyle_ = true;
  }
  // Remove WS_CAPTION/WS_SYSMENU and switch to WS_POPUP so Windows win32k
  // never clamps the narrow strip (108px) up to SM_CXMIN (~136-160px).
  // Also apply WS_EX_TOOLWINDOW so Taskbar / Alt-Tab never treat the island as
  // a normal app window (preventing stray minimize / ghost taskbar icons).
  const DWORD popup_style = (current & ~kChromeMask) | kPopupStyle;
  const DWORD tool_exstyle =
      (current_ex & ~static_cast<DWORD>(WS_EX_APPWINDOW)) |
      static_cast<DWORD>(WS_EX_TOOLWINDOW);
  island_style_applied_ = true;
  if (popup_style != current || tool_exstyle != current_ex) {
    applying_native_bounds_ = true;
    if (popup_style != current) {
      SetWindowLongPtrW(hwnd, GWL_STYLE, static_cast<LONG_PTR>(popup_style));
    }
    if (tool_exstyle != current_ex) {
      SetWindowLongPtrW(hwnd, GWL_EXSTYLE, static_cast<LONG_PTR>(tool_exstyle));
    }
    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_FRAMECHANGED);
    applying_native_bounds_ = false;
  }
}

void FlutterWindow::RestoreMainWindowStyle(HWND hwnd) {
  if (!hwnd) {
    return;
  }
  if (IsIconic(hwnd)) {
    applying_native_bounds_ = true;
    ShowWindow(hwnd, SW_RESTORE);
    applying_native_bounds_ = false;
  }
  if (!island_style_applied_) {
    return;
  }
  constexpr DWORD kPopupStyle = static_cast<DWORD>(WS_POPUP);
  constexpr DWORD kOverlappedStyle = static_cast<DWORD>(WS_OVERLAPPEDWINDOW);
  constexpr DWORD kVisibleStyle = static_cast<DWORD>(WS_VISIBLE);
  constexpr DWORD kTransientStateMask =
      static_cast<DWORD>(WS_MINIMIZE | WS_MAXIMIZE | WS_VISIBLE);
  const DWORD current =
      static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_STYLE));
  const DWORD visible_bit = current & kVisibleStyle;
  const DWORD base = has_saved_main_style_
                         ? saved_main_style_
                         : ((current & ~kPopupStyle & ~kTransientStateMask) |
                            kOverlappedStyle);
  const DWORD restored = (base & ~kTransientStateMask) | visible_bit;

  const DWORD current_ex =
      static_cast<DWORD>(GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
  DWORD restored_ex = current_ex & ~static_cast<DWORD>(WS_EX_TOOLWINDOW);
  if (has_saved_main_exstyle_ && saved_had_appwindow_) {
    restored_ex |= static_cast<DWORD>(WS_EX_APPWINDOW);
  }
  island_style_applied_ = false;
  if (restored != current || restored_ex != current_ex) {
    applying_native_bounds_ = true;
    if (restored != current) {
      SetWindowLongPtrW(hwnd, GWL_STYLE, static_cast<LONG_PTR>(restored));
    }
    if (restored_ex != current_ex) {
      SetWindowLongPtrW(hwnd, GWL_EXSTYLE, static_cast<LONG_PTR>(restored_ex));
    }
    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_FRAMECHANGED);
    applying_native_bounds_ = false;
  }
}

void FlutterWindow::CenterIslandClientArea(HWND hwnd, const RECT& work,
                                           LONG phys_y) {
  if (!hwnd) {
    return;
  }
  RECT client{};
  POINT client_origin{0, 0};
  RECT win{};
  if (!GetClientRect(hwnd, &client) ||
      !ClientToScreen(hwnd, &client_origin) ||
      !GetWindowRect(hwnd, &win)) {
    return;
  }
  const LONG client_w = std::max<LONG>(1, client.right - client.left);
  const LONG client_h = std::max<LONG>(1, client.bottom - client.top);

  // Ensure Flutter's child view HWND always matches the outer client area.
  if (flutter_controller_ && flutter_controller_->view()) {
    HWND child = flutter_controller_->view()->GetNativeWindow();
    if (child) {
      RECT child_rect{};
      if (!GetClientRect(child, &child_rect) ||
          (child_rect.right - child_rect.left) != client_w ||
          (child_rect.bottom - child_rect.top) != client_h) {
        MoveWindow(child, 0, 0, client_w, client_h, TRUE);
      }
    }
  }

  // Re-center using the actual rendered client surface width & screen origin,
  // guaranteeing zero rightward offset even if the OS ever alters window size.
  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG clamped_w = std::min(client_w, work_w);
  const LONG desired_client_left = std::clamp(
      work.left + (work_w - clamped_w) / 2, work.left, work.right - clamped_w);
  const LONG dx = desired_client_left - client_origin.x;
  const LONG dy = phys_y - win.top;
  if (dx != 0 || dy != 0) {
    applying_native_bounds_ = true;
    SetWindowPos(hwnd, HWND_TOPMOST, win.left + dx, win.top + dy, 0, 0,
                 SWP_NOACTIVATE | SWP_NOSIZE);
    applying_native_bounds_ = false;
  }
}

void FlutterWindow::ApplyPhysicalBounds(HWND hwnd, HWND insert_after,
                                        const RECT& target, UINT extra_flags) {
  const LONG width = std::max<LONG>(1, target.right - target.left);
  const LONG height = std::max<LONG>(1, target.bottom - target.top);
  const UINT flags = SWP_NOACTIVATE | extra_flags;

  applying_native_bounds_ = true;
  SetWindowPos(hwnd, insert_after, target.left, target.top, width, height,
               flags);

  // Cross-monitor moves between different DPI monitors can trigger
  // WM_DPICHANGED during the first SetWindowPos; verify and settle once more
  // on the destination monitor's DPI so final bounds match pixel-for-pixel.
  RECT actual{};
  if (GetWindowRect(hwnd, &actual) &&
      (actual.left != target.left || actual.top != target.top ||
       actual.right != target.right || actual.bottom != target.bottom)) {
    SetWindowPos(hwnd, insert_after, target.left, target.top, width, height,
                 SWP_NOACTIVATE | (insert_after == nullptr ? SWP_NOZORDER : 0U));
  }
  applying_native_bounds_ = false;
}

bool FlutterWindow::ApplyIslandPlacement(double logical_width,
                                         double logical_height,
                                         bool lock_monitor,
                                         bool ensure_visible) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }

  const double safe_w = std::clamp(logical_width, 1.0, 10000.0);
  const double safe_h = std::clamp(logical_height, 1.0, 10000.0);

  HMONITOR monitor = nullptr;
  if (lock_monitor || island_monitor_device_.empty()) {
    monitor = ResolveTargetMonitor(L"", /*prefer_saved_main=*/true,
                                   /*prefer_cursor=*/true);
  } else {
    monitor = ResolveTargetMonitor(island_monitor_device_,
                                   /*prefer_saved_main=*/false,
                                   /*prefer_cursor=*/true);
  }
  if (!monitor) {
    return false;
  }

  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(monitor, &mi)) {
    return false;
  }
  island_monitor_device_ = mi.szDevice;

  const RECT work = mi.rcWork;
  const double scale = GetMonitorScale(monitor);
  const LONG work_w = std::max<LONG>(1, work.right - work.left);
  const LONG work_h = std::max<LONG>(1, work.bottom - work.top);
  const LONG phys_w = std::min(ScaleToPhysical(safe_w, scale), work_w);
  const LONG phys_h = std::min(ScaleToPhysical(safe_h, scale), work_h);

  // Always derive horizontal position from the monitor's physical work-area
  // center rather than reading current window bounds, preventing any drift.
  const LONG phys_x =
      std::clamp(work.left + (work_w - phys_w) / 2, work.left, work.right - phys_w);
  const LONG phys_y =
      std::clamp(work.top, work.top, work.bottom - phys_h);

  island_mode_ = true;
  island_logical_width_ = safe_w;
  island_logical_height_ = safe_h;
  ApplyIslandWindowStyle(hwnd);

  const RECT target{phys_x, phys_y, phys_x + phys_w, phys_y + phys_h};
  ApplyPhysicalBounds(hwnd, HWND_TOPMOST, target, SWP_FRAMECHANGED);
  if (ensure_visible && !IsWindowVisible(hwnd)) {
    applying_native_bounds_ = true;
    ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    applying_native_bounds_ = false;
    ApplyPhysicalBounds(hwnd, HWND_TOPMOST, target, 0U);
  }
  CenterIslandClientArea(hwnd, work, phys_y);
  return true;
}

bool FlutterWindow::RestoreMainBounds(double default_logical_w,
                                      double default_logical_h,
                                      double min_logical_w,
                                      double min_logical_h,
                                      bool from_island,
                                      bool* out_maximized) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }
  const bool was_island_style = island_style_applied_;
  island_mode_ = false;
  island_monitor_device_.clear();
  island_logical_width_ = 0.0;
  island_logical_height_ = 0.0;
  RestoreMainWindowStyle(hwnd);

  if (out_maximized) {
    *out_maximized = saved_main_maximized_;
  }

  // Tray-hidden window that remained maximized needs no bounds reset; never
  // skip restoration when returning from island mode or an undersized rect.
  if (!from_island && !was_island_style && IsZoomed(hwnd) && !IsIconic(hwnd)) {
    RECT cur{};
    const double cur_scale =
        GetMonitorScale(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST));
    if (GetWindowRect(hwnd, &cur) &&
        (cur.right - cur.left) >= ScaleToPhysical(min_logical_w, cur_scale) &&
        (cur.bottom - cur.top) >= ScaleToPhysical(min_logical_h, cur_scale)) {
      if (out_maximized) {
        *out_maximized = true;
      }
      return true;
    }
  }

  if (IsIconic(hwnd) || IsZoomed(hwnd)) {
    applying_native_bounds_ = true;
    ShowWindow(hwnd, SW_RESTORE);
    applying_native_bounds_ = false;
  }

  HMONITOR monitor = ResolveTargetMonitor(saved_main_monitor_device_,
                                          /*prefer_saved_main=*/true,
                                          /*prefer_cursor=*/true);
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!monitor || !GetMonitorInfoW(monitor, &mi)) {
    return false;
  }

  const RECT work = mi.rcWork;
  const double scale = GetMonitorScale(monitor);
  const LONG min_phys_w = ScaleToPhysical(min_logical_w, scale);
  const LONG min_phys_h = ScaleToPhysical(min_logical_h, scale);

  RECT target{};
  if (has_saved_main_rect_) {
    const LONG saved_w = saved_main_rect_.right - saved_main_rect_.left;
    const LONG saved_h = saved_main_rect_.bottom - saved_main_rect_.top;
    if (saved_w >= min_phys_w / 2 && saved_h >= min_phys_h / 2) {
      target = ClampRectToWorkArea(saved_main_rect_, work);
    }
  }
  if (target.right <= target.left || target.bottom <= target.top) {
    const LONG work_w = std::max<LONG>(1, work.right - work.left);
    const LONG work_h = std::max<LONG>(1, work.bottom - work.top);
    const LONG phys_w =
        std::min(ScaleToPhysical(default_logical_w, scale), work_w);
    const LONG phys_h =
        std::min(ScaleToPhysical(default_logical_h, scale), work_h);
    const LONG left = work.left + (work_w - phys_w) / 2;
    const LONG top = work.top + (work_h - phys_h) / 2;
    target = RECT{left, top, left + phys_w, top + phys_h};
  }

  ApplyPhysicalBounds(hwnd, HWND_NOTOPMOST, target, SWP_FRAMECHANGED);
  return true;
}

bool FlutterWindow::PresentMainWindow(bool maximize, bool preserve_state) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }
  applying_native_bounds_ = true;
  if (preserve_state) {
    if (IsIconic(hwnd)) {
      ShowWindow(hwnd, SW_RESTORE);
    } else if (!IsWindowVisible(hwnd)) {
      ShowWindow(hwnd, IsZoomed(hwnd) ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    }
  } else {
    if (IsIconic(hwnd)) {
      ShowWindow(hwnd, SW_RESTORE);
    }
    ShowWindow(hwnd, maximize ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
  }
  applying_native_bounds_ = false;

  SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
  BringWindowToTop(hwnd);
  const BOOL focused = SetForegroundWindow(hwnd);
  if (!focused || GetForegroundWindow() != hwnd) {
    SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
    BringWindowToTop(hwnd);
    SetForegroundWindow(hwnd);
  }
  if (GetForegroundWindow() == hwnd && flutter_controller_ &&
      flutter_controller_->view()) {
    if (HWND child = flutter_controller_->view()->GetNativeWindow()) {
      SetFocus(child);
    }
  }
  // Main HWND is now visible on the taskbar; hide the temporary proxy cleanly.
  SetTaskbarProxyVisible(false);
  return true;
}

bool FlutterWindow::EnsureTaskbarProxyWindow() {
  if (taskbar_proxy_hwnd_ && IsWindow(taskbar_proxy_hwnd_)) {
    return true;
  }
  HINSTANCE instance = GetModuleHandleW(nullptr);
  if (!taskbar_proxy_class_registered_) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = FlutterWindow::TaskbarProxyWndProc;
    wc.hInstance = instance;
    wc.hIcon = LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
    wc.hIconSm = static_cast<HICON>(LoadImageW(
        instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
        GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
        LR_DEFAULTCOLOR | LR_SHARED));
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.lpszClassName = kTaskbarProxyClassName;
    if (RegisterClassExW(&wc) == 0 &&
        GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
      return false;
    }
    taskbar_proxy_class_registered_ = true;
  }

  std::wstring title = L"\u8F7B\u82BD";
  if (HWND main_hwnd = GetHandle()) {
    wchar_t buf[128]{};
    if (GetWindowTextW(main_hwnd, buf, 128) > 0) {
      title = buf;
    }
  }

  updating_taskbar_proxy_ = true;
  taskbar_proxy_hwnd_ = CreateWindowExW(
      static_cast<DWORD>(WS_EX_APPWINDOW), kTaskbarProxyClassName,
      title.c_str(),
      static_cast<DWORD>(WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU |
                         WS_MINIMIZEBOX),
      -32000, -32000, 1, 1, nullptr, nullptr, instance, this);
  updating_taskbar_proxy_ = false;
  return taskbar_proxy_hwnd_ != nullptr;
}

bool FlutterWindow::SetTaskbarProxyVisible(bool visible) {
  if (!visible) {
    taskbar_proxy_visible_ = false;
    taskbar_proxy_restore_tick_ = 0;
    if (taskbar_proxy_hwnd_ && IsWindow(taskbar_proxy_hwnd_)) {
      updating_taskbar_proxy_ = true;
      ShowWindow(taskbar_proxy_hwnd_, SW_HIDE);
      updating_taskbar_proxy_ = false;
    }
    return true;
  }

  if (!EnsureTaskbarProxyWindow()) {
    return false;
  }
  if (HWND main_hwnd = GetHandle()) {
    wchar_t buf[128]{};
    if (GetWindowTextW(main_hwnd, buf, 128) > 0) {
      SetWindowTextW(taskbar_proxy_hwnd_, buf);
    }
  }
  taskbar_proxy_visible_ = true;
  taskbar_proxy_restore_tick_ = 0;
  updating_taskbar_proxy_ = true;
  // Show strictly minimized without activating: invisible on screen, while
  // keeping Qingya's normal taskbar button and Alt+Tab entry alive.
  ShowWindow(taskbar_proxy_hwnd_, SW_SHOWMINNOACTIVE);
  updating_taskbar_proxy_ = false;
  return true;
}

void FlutterWindow::DestroyTaskbarProxyWindow() {
  taskbar_proxy_visible_ = false;
  taskbar_proxy_restore_tick_ = 0;
  if (taskbar_proxy_hwnd_) {
    HWND proxy = taskbar_proxy_hwnd_;
    taskbar_proxy_hwnd_ = nullptr;
    if (IsWindow(proxy)) {
      updating_taskbar_proxy_ = true;
      DestroyWindow(proxy);
      updating_taskbar_proxy_ = false;
    }
  }
  if (taskbar_proxy_class_registered_) {
    UnregisterClassW(kTaskbarProxyClassName, GetModuleHandleW(nullptr));
    taskbar_proxy_class_registered_ = false;
  }
}

void FlutterWindow::TriggerTaskbarProxyRestore() {
  const ULONGLONG now = GetTickCount64();
  if (taskbar_proxy_restore_tick_ != 0 &&
      (now - taskbar_proxy_restore_tick_) < 250) {
    return;
  }
  taskbar_proxy_restore_tick_ = now;
  if (HWND main_hwnd = GetHandle()) {
    PostMessageW(main_hwnd, kWmQingyaTaskbarRestore, 0, 0);
  }
}

LRESULT CALLBACK FlutterWindow::TaskbarProxyWndProc(
    HWND hwnd, UINT const message, WPARAM const wparam,
    LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
    if (cs) {
      SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
  }

  auto* self = reinterpret_cast<FlutterWindow*>(
      GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (!self) {
    return DefWindowProcW(hwnd, message, wparam, lparam);
  }

  switch (message) {
    case WM_QUERYOPEN:
      if (!self->updating_taskbar_proxy_ && self->taskbar_proxy_visible_) {
        self->TriggerTaskbarProxyRestore();
      }
      return 0;

    case WM_SYSCOMMAND: {
      const UINT cmd = static_cast<UINT>(wparam & 0xFFF0);
      if (cmd == SC_RESTORE || cmd == SC_MAXIMIZE) {
        if (!self->updating_taskbar_proxy_ && self->taskbar_proxy_visible_) {
          self->TriggerTaskbarProxyRestore();
        }
        return 0;
      }
      break;
    }

    case WM_ACTIVATE:
      if (LOWORD(wparam) != WA_INACTIVE && !self->updating_taskbar_proxy_ &&
          self->taskbar_proxy_visible_) {
        self->TriggerTaskbarProxyRestore();
        return 0;
      }
      break;

    case WM_CLOSE:
      self->SetTaskbarProxyVisible(false);
      if (HWND main_hwnd = self->GetHandle()) {
        PostMessageW(main_hwnd, kWmQingyaTaskbarProxyClosed, 0, 0);
      }
      return 0;

    case WM_NCDESTROY:
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
      if (self->taskbar_proxy_hwnd_ == hwnd) {
        self->taskbar_proxy_hwnd_ = nullptr;
        self->taskbar_proxy_visible_ = false;
      }
      break;
  }

  return DefWindowProcW(hwnd, message, wparam, lparam);
}

bool FlutterWindow::UnminimizeWindow() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }
  if (IsIconic(hwnd)) {
    applying_native_bounds_ = true;
    ShowWindow(hwnd, SW_RESTORE);
    applying_native_bounds_ = false;
  }
  return true;
}

bool FlutterWindow::SetMaximized(bool maximized) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }
  ShowWindow(hwnd, maximized ? SW_MAXIMIZE : SW_RESTORE);
  return true;
}

bool FlutterWindow::CenterOnActiveDisplay(double logical_width,
                                          double logical_height) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return false;
  }
  HMONITOR monitor = ResolveTargetMonitor(L"", /*prefer_saved_main=*/false,
                                          /*prefer_cursor=*/true);
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!monitor || !GetMonitorInfoW(monitor, &mi)) {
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
  const RECT target{left, top, left + phys_w, top + phys_h};
  ApplyPhysicalBounds(hwnd, nullptr, target, SWP_NOZORDER);
  return true;
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kWmQingyaToastActivated) {
    DrainToastActivations();
    return 0;
  }
  if (message == kWmQingyaTaskbarRestore) {
    if (geometry_channel_) {
      geometry_channel_->InvokeMethod("onTaskbarRestoreRequested", nullptr);
    }
    return 0;
  }
  if (message == kWmQingyaTaskbarProxyClosed) {
    if (geometry_channel_) {
      geometry_channel_->InvokeMethod("onTaskbarProxyClosed", nullptr);
    }
    return 0;
  }

  // In island mode, override WM_GETMINMAXINFO and WM_NCCALCSIZE before plugins
  // and OS defaults so the WS_POPUP island never gets non-client insets or
  // minimum-width clamping.
  if (island_mode_ && message == WM_GETMINMAXINFO) {
    auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
    if (mmi != nullptr) {
      mmi->ptMinTrackSize.x = 1;
      mmi->ptMinTrackSize.y = 1;
      return 0;
    }
  }
  if (island_mode_ && message == WM_NCCALCSIZE && wparam != 0) {
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages
  // (important for WM_DPICHANGED so Flutter updates its devicePixelRatio).
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    case WM_DPICHANGED:
      if (applying_native_bounds_) {
        return 0;
      }
      if (island_mode_) {
        // Re-anchor cleanly on live DPI change while floating in island mode.
        if (island_logical_width_ > 0.0 && island_logical_height_ > 0.0) {
          ApplyIslandPlacement(island_logical_width_, island_logical_height_,
                               /*lock_monitor=*/false,
                               /*ensure_visible=*/false);
        }
        return 0;
      }
      break;

    case WM_DISPLAYCHANGE:
      if (island_mode_ && !applying_native_bounds_ &&
          island_logical_width_ > 0.0 && island_logical_height_ > 0.0) {
        ApplyIslandPlacement(island_logical_width_, island_logical_height_,
                             /*lock_monitor=*/false,
                             /*ensure_visible=*/false);
      }
      break;

    case WM_SETTINGCHANGE:
      if (island_mode_ && !applying_native_bounds_ &&
          wparam == SPI_SETWORKAREA && island_logical_width_ > 0.0 &&
          island_logical_height_ > 0.0) {
        ApplyIslandPlacement(island_logical_width_, island_logical_height_,
                             /*lock_monitor=*/false,
                             /*ensure_visible=*/false);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
