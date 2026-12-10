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

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "toast_notifier.h"

namespace {

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

#ifndef DWMWCP_ROUND
#define DWMWCP_ROUND 2
#endif

constexpr const char kGeometryChannelName[] = "qingya/window_geometry";
constexpr const char kIslandChannelName[] = "qingya/island";
constexpr const char kUpdaterChannelName[] = "qingya/updater";
constexpr const char kNotificationChannelName[] = "qingya/notifications";

constexpr UINT kWmQingyaVisibilitySync = WM_APP + 0x44;
constexpr UINT kWmQingyaMaximizedSync = WM_APP + 0x45;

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

bool ParseIslandSnapshot(const flutter::EncodableMap& map,
                         IslandSnapshot* out) {
  if (!out) return false;
  IslandSnapshot snap;
  TryGetBool(map, "enabled", &snap.enabled);
  TryGetBool(map, "reducedMotion", &snap.reduced_motion);
  TryGetBool(map, "connected", &snap.connected);
  TryGetInt(map, "onlineMachines", &snap.online_machines);
  TryGetInt(map, "workingSessions", &snap.working_sessions);
  TryGetInt(map, "confirmCount", &snap.confirm_count);
  TryGetInt(map, "workingCount", &snap.working_count);
  TryGetInt(map, "doneCount", &snap.done_count);
  TryGetString(map, "todayTokensText", &snap.today_tokens_text);
  TryGetString(map, "todayCostText", &snap.today_cost_text);
  TryGetBool(map, "sproutEnabled", &snap.sprout_enabled);
  TryGetString(map, "sproutStage", &snap.sprout_stage);
  TryGetInt(map, "sproutStageLevel", &snap.sprout_stage_level);
  TryGetString(map, "sproutStageTag", &snap.sprout_stage_tag);
  TryGetString(map, "sproutHintText", &snap.sprout_hint_text);
  TryGetDouble(map, "sproutProgress", &snap.sprout_progress);
  TryGetString(map, "sproutAssetFile", &snap.sprout_asset_file);
  TryGetString(map, "sproutMood", &snap.sprout_mood);
  TryGetString(map, "sproutPot", &snap.sprout_pot);

  auto ann_it = map.find(flutter::EncodableValue("announcement"));
  if (ann_it != map.end()) {
    if (const auto* ann_map = TryAs<flutter::EncodableMap>(&ann_it->second)) {
      snap.has_announcement = true;
      TryGetString(*ann_map, "id", &snap.announcement.id);
      TryGetString(*ann_map, "sessionKey", &snap.announcement.session_key);
      TryGetString(*ann_map, "state", &snap.announcement.state);
      TryGetString(*ann_map, "stateLabel", &snap.announcement.state_label);
      TryGetString(*ann_map, "machineName", &snap.announcement.machine_name);
      TryGetString(*ann_map, "agentSlug", &snap.announcement.agent_slug);
      TryGetString(*ann_map, "agentShortCode",
                   &snap.announcement.agent_short_code);
      TryGetString(*ann_map, "agentLabel", &snap.announcement.agent_label);
      TryGetString(*ann_map, "projectLabel", &snap.announcement.project_label);
      TryGetString(*ann_map, "prompt", &snap.announcement.prompt);
      TryGetInt(*ann_map, "durationSeconds",
                &snap.announcement.duration_seconds);
    }
  }

  auto sess_it = map.find(flutter::EncodableValue("sessions"));
  if (sess_it != map.end()) {
    if (const auto* list = TryAs<flutter::EncodableList>(&sess_it->second)) {
      snap.sessions.reserve(list->size());
      for (const auto& entry : *list) {
        const auto* item_map = TryAs<flutter::EncodableMap>(&entry);
        if (!item_map) continue;
        IslandSessionItem item;
        TryGetString(*item_map, "machineId", &item.machine_id);
        TryGetString(*item_map, "machineName", &item.machine_name);
        TryGetString(*item_map, "agent", &item.agent);
        TryGetString(*item_map, "agentShortCode", &item.agent_short_code);
        TryGetString(*item_map, "agentLabel", &item.agent_label);
        TryGetString(*item_map, "sessionId", &item.session_id);
        TryGetString(*item_map, "projectLabel", &item.project_label);
        TryGetString(*item_map, "state", &item.state);
        TryGetString(*item_map, "stateLabel", &item.state_label);
        TryGetString(*item_map, "prompt", &item.prompt);
        TryGetString(*item_map, "durationText", &item.duration_text);
        snap.sessions.push_back(std::move(item));
      }
    }
  }

  *out = std::move(snap);
  return true;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  if (bg_brush_) {
    ::DeleteObject(bg_brush_);
    bg_brush_ = nullptr;
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  bg_brush_ = ::CreateSolidBrush(bg_color_);
  ApplyModernWindowChrome(GetHandle());

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupWindowGeometryChannel();
  SetupIslandChannel();
  SetupUpdaterChannel();
  SetupNotificationChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // Create the independent layered Dynamic Island window (starts hidden).
  island_window_ = std::make_unique<IslandWindow>();
  IslandCallbacks island_cbs;
  island_cbs.on_open_main = [this]() {
    if (destroying_) return;
    PresentMainWindow(/*maximize=*/false, /*preserve_state=*/true);
    if (island_channel_) {
      island_channel_->InvokeMethod("onOpenMain", nullptr);
    }
  };
  island_cbs.on_open_session = [this](const std::string& machine_id,
                                      const std::string& agent,
                                      const std::string& session_id) {
    if (destroying_) return;
    PresentMainWindow(/*maximize=*/false, /*preserve_state=*/true);
    if (island_channel_) {
      flutter::EncodableMap args;
      args[flutter::EncodableValue("machineId")] =
          flutter::EncodableValue(machine_id);
      args[flutter::EncodableValue("agent")] = flutter::EncodableValue(agent);
      args[flutter::EncodableValue("sessionId")] =
          flutter::EncodableValue(session_id);
      island_channel_->InvokeMethod(
          "onOpenSession", std::make_unique<flutter::EncodableValue>(args));
    }
  };
  island_cbs.on_announcement_finished = [this](bool dismissed) {
    if (destroying_ || !island_channel_) return;
    flutter::EncodableMap args;
    args[flutter::EncodableValue("dismissed")] =
        flutter::EncodableValue(dismissed);
    island_channel_->InvokeMethod(
        "onAnnouncementFinished",
        std::make_unique<flutter::EncodableValue>(args));
  };
  island_window_->Create(island_cbs);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();
  return true;
}

void FlutterWindow::OnDestroy() {
  destroying_ = true;
  if (island_window_) {
    island_window_->Destroy();
    island_window_.reset();
  }
  if (toast_notifier_) {
    toast_notifier_->Shutdown();
    toast_notifier_.reset();
  }
  notification_channel_.reset();
  updater_channel_.reset();
  island_channel_.reset();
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

void FlutterWindow::SetupIslandChannel() {
  island_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kIslandChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  island_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleIslandMethodCall(call, std::move(result));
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

void FlutterWindow::HandleIslandMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto& method = call.method_name();
  const auto* args = TryAs<flutter::EncodableMap>(call.arguments());

  if (method == "updateState") {
    if (!args) {
      result->Error("invalid_args", "snapshot map is required");
      return;
    }
    IslandSnapshot snap;
    ParseIslandSnapshot(*args, &snap);
    island_enabled_ = snap.enabled;
    if (island_window_) {
      island_window_->UpdateSnapshot(snap);
      bool explicit_visible = false;
      const bool has_explicit_visible =
          TryGetBool(*args, "visible", &explicit_visible);
      if (!snap.enabled) {
        island_window_->SetVisible(false, nullptr);
      } else if (has_explicit_visible) {
        island_window_->SetVisible(explicit_visible && main_backgrounded_,
                                   ResolveMainMonitor());
      } else if (main_backgrounded_ && main_shown_once_ && !destroying_) {
        island_window_->SetVisible(true, ResolveMainMonitor());
      }
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "setVisible") {
    bool visible = false;
    if (args) {
      TryGetBool(*args, "visible", &visible);
    }
    if (island_window_) {
      island_window_->SetVisible(visible && island_enabled_ && !destroying_,
                                 ResolveMainMonitor());
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "resetPresentation") {
    if (island_window_) {
      island_window_->ResetPresentation();
    }
    result->Success(flutter::EncodableValue(true));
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

  result->NotImplemented();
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
  // Use native WM_SYSCOMMAND so Windows DWM runs the true maximize/restore
  // zoom transition and updates WINDOWPLACEMENT cleanly.
  ::PostMessageW(hwnd, WM_SYSCOMMAND, maximized ? SC_MAXIMIZE : SC_RESTORE, 0);
  return true;
}

bool FlutterWindow::PresentMainWindow(bool maximize, bool preserve_state) {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;

  main_shown_once_ = true;
  if (island_window_) {
    island_window_->SetVisible(false, nullptr);
  }

  if (::IsIconic(hwnd)) {
    // True native restore animation straight from the taskbar.
    ::SendMessageW(hwnd, WM_SYSCOMMAND, SC_RESTORE, 0);
    if (!preserve_state && maximize && !::IsZoomed(hwnd)) {
      ::PostMessageW(hwnd, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
    }
  } else if (!::IsWindowVisible(hwnd)) {
    // Restoring from tray-hidden state: ensure saved rect is still on-screen.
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
    if (island_window_ && island_enabled_ && !island_window_->IsVisible()) {
      island_window_->SetVisible(true, ResolveMainMonitor());
    }
    return;
  }
  main_backgrounded_ = true;
  if (island_window_ && island_enabled_) {
    island_window_->ResetPresentation();
    island_window_->SetVisible(true, ResolveMainMonitor());
  }
  PostVisibilitySync(/*visible=*/false, minimized, /*maximized=*/false);
}

void FlutterWindow::NotifyMainForegrounded() {
  if (destroying_) return;
  HWND hwnd = GetHandle();
  const bool maximized = (hwnd != nullptr && ::IsZoomed(hwnd) != FALSE);
  if (island_window_) {
    island_window_->SetVisible(false, nullptr);
  }
  if (!main_backgrounded_) {
    return;
  }
  main_backgrounded_ = false;
  PostVisibilitySync(/*visible=*/true, /*minimized=*/false, maximized);
}

void FlutterWindow::PostVisibilitySync(bool visible, bool minimized,
                                       bool maximized) {
  pending_vis_visible_ = visible;
  pending_vis_minimized_ = minimized;
  pending_vis_maximized_ = maximized;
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

LRESULT FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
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
  // monitor work area (avoiding window_manager's uninitialized WINDOWPLACEMENT
  // bug and hardcoded 8px DPI-unaware insets) while keeping native DWM
  // rounded corners, drop shadows, and maximize/minimize animations intact.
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
          // Leave 1px bottom margin when an auto-hide taskbar occupies the
          // full monitor so the taskbar can still be summoned.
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
  // the Win32 thread so the independent IslandWindow animates on frame 0 in
  // lockstep with Windows DWM.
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

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    case WM_DISPLAYCHANGE:
      if (island_window_) {
        island_window_->HandleDisplayEnvironmentChanged();
      }
      break;

    case WM_SETTINGCHANGE:
      if (wparam == SPI_SETWORKAREA && island_window_) {
        island_window_->HandleDisplayEnvironmentChanged();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
