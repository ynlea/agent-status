#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <cstdint>
#include <memory>
#include <string>

#include "win32_window.h"

class ToastNotifier;

// Hosts the Flutter view in one of two isolated process modes:
//   1. Main window mode (default): stays a standard WS_OVERLAPPEDWINDOW for
//      native DWM maximize/minimize/taskbar animations, and manages a Job
//      Object-bound child process (`qingya.exe --island`) for the screen-top
//      Dynamic Island.
//   2. Island process mode (`--island`): stays a frameless, transparent,
//      top-most, non-activating WS_POPUP window rendering the Flutter
//      IslandSurface directly without interfering with the main window.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool island_process_mode = false);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Main process channels.
  void SetupWindowGeometryChannel();
  void HandleGeometryMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void SetupIslandProcessChannel();
  void HandleIslandProcessMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void SetupUpdaterChannel();
  void HandleUpdaterMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void SetupNotificationChannel();
  void HandleNotificationMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void DrainToastActivations();

  // Island process channel.
  void SetupIslandWindowChannel();
  void HandleIslandWindowMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // Main window styling, geometry, and lifecycle helpers.
  void ApplyModernWindowChrome(HWND hwnd);
  void SetThemeBackground(uint32_t argb, bool dark);
  HMONITOR ResolveMainMonitor();
  bool CaptureMainBounds();
  bool MinimizeMainWindow();
  bool HideMainWindowToTray();
  bool SetMaximized(bool maximized);
  bool PresentMainWindow(bool maximize, bool preserve_state);
  bool CenterOnActiveDisplay(double logical_width, double logical_height);

  void NotifyMainBackgrounded(bool minimized);
  void NotifyMainForegrounded();
  void ScheduleBackgroundMemoryTrim();
  void CancelBackgroundMemoryTrim();
  void PostVisibilitySync(bool visible, bool minimized, bool maximized);
  void PostMaximizedSync(bool maximized);

  // Main process -> child island process lifecycle helpers (Job Object).
  bool EnsureIslandJobObject();
  bool SpawnIslandProcess(int port, const std::string& token);
  bool IsIslandProcessAlive();
  void TerminateIslandProcess();

  // Island process styling and physical-pixel placement helpers.
  void ApplyTransparentIslandChrome(HWND hwnd);
  HMONITOR ResolveIslandMonitor(const std::wstring& preferred_device,
                                bool lock_monitor);
  void ApplyPhysicalBounds(HWND hwnd, HWND insert_after, const RECT& target,
                           UINT extra_flags);
  void CenterIslandClientArea(HWND hwnd, const RECT& work, LONG phys_y);
  bool ApplyIslandPlacement(double logical_width, double logical_height,
                            const std::wstring& preferred_device,
                            bool lock_monitor, bool ensure_visible);
  void HideIslandWindow();

  flutter::DartProject project_;
  bool island_process_mode_ = false;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      geometry_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      island_process_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      island_window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      updater_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      notification_channel_;
  std::unique_ptr<ToastNotifier> toast_notifier_;

  // Main window background brush for zero-flash WM_ERASEBKGND during resize.
  HBRUSH bg_brush_ = nullptr;
  COLORREF bg_color_ = RGB(0xF6, 0xF5, 0xF2);
  bool dark_theme_ = false;

  // Main window lifecycle & saved monitor/bounds tracking.
  bool destroying_ = false;
  bool main_shown_once_ = false;
  bool main_backgrounded_ = false;
  bool trim_timer_active_ = false;
  bool last_reported_maximized_ = false;
  bool has_saved_main_rect_ = false;
  bool saved_main_maximized_ = false;
  RECT saved_main_rect_{};
  std::wstring saved_main_monitor_device_;

  // Coalesced visibility notification payload for WM_APP dispatch.
  bool pending_vis_visible_ = true;
  bool pending_vis_minimized_ = false;
  bool pending_vis_maximized_ = false;
  std::string pending_vis_monitor_device_;

  // Child island process handles (main process only).
  HANDLE island_job_ = nullptr;
  HANDLE island_process_ = nullptr;

  // Island window locked monitor & logical geometry (island process only).
  bool applying_island_bounds_ = false;
  std::wstring island_monitor_device_;
  double island_logical_w_ = 0.0;
  double island_logical_h_ = 0.0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
