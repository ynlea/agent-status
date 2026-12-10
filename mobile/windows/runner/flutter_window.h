#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <cstdint>
#include <memory>
#include <string>

#include "island_window.h"
#include "win32_window.h"

class ToastNotifier;

// Main application window hosting the Flutter view. Stays a standard
// WS_OVERLAPPEDWINDOW throughout its entire lifetime so Windows DWM plays
// native maximize, minimize, and taskbar animations without flicker, while an
// independent layered IslandWindow handles the screen-top Dynamic Island.
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void SetupWindowGeometryChannel();
  void HandleGeometryMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void SetupIslandChannel();
  void HandleIslandMethodCall(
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
  void PostVisibilitySync(bool visible, bool minimized, bool maximized);
  void PostMaximizedSync(bool maximized);

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      geometry_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      island_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      updater_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      notification_channel_;
  std::unique_ptr<ToastNotifier> toast_notifier_;
  std::unique_ptr<IslandWindow> island_window_;

  // Main window background brush for zero-flash WM_ERASEBKGND during resize.
  HBRUSH bg_brush_ = nullptr;
  COLORREF bg_color_ = RGB(0xF6, 0xF5, 0xF2);
  bool dark_theme_ = false;

  // Main window lifecycle & saved monitor/bounds tracking.
  bool destroying_ = false;
  bool main_shown_once_ = false;
  bool main_backgrounded_ = false;
  bool island_enabled_ = true;
  bool last_reported_maximized_ = false;
  bool has_saved_main_rect_ = false;
  bool saved_main_maximized_ = false;
  RECT saved_main_rect_{};
  std::wstring saved_main_monitor_device_;

  // Coalesced visibility notification payload for WM_APP dispatch.
  bool pending_vis_visible_ = true;
  bool pending_vis_minimized_ = false;
  bool pending_vis_maximized_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
