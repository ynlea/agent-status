#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

#include "win32_window.h"

class ToastNotifier;

// A window that hosts a Flutter view and provides Win32 physical-pixel window
// geometry control for the Dynamic Island across multi-monitor / mixed-DPI
// setups.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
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
  void SetupUpdaterChannel();
  void HandleUpdaterMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void SetupNotificationChannel();
  void HandleNotificationMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void DrainToastActivations();

  HMONITOR ResolveTargetMonitor(const std::wstring& preferred_device,
                                bool prefer_saved_main,
                                bool prefer_cursor);
  bool CaptureMainBounds();
  bool ApplyIslandPlacement(double logical_width, double logical_height,
                            bool lock_monitor, bool ensure_visible);
  bool RestoreMainBounds(double default_logical_w, double default_logical_h,
                         double min_logical_w, double min_logical_h,
                         bool from_island, bool* out_maximized);
  bool PresentMainWindow(bool maximize, bool preserve_state);
  bool UnminimizeWindow();
  bool SetMaximized(bool maximized);
  bool CenterOnActiveDisplay(double logical_width, double logical_height);
  void ApplyIslandWindowStyle(HWND hwnd);
  void RestoreMainWindowStyle(HWND hwnd);
  void CenterIslandClientArea(HWND hwnd, const RECT& work, LONG phys_y);
  void ApplyPhysicalBounds(HWND hwnd, HWND insert_after, const RECT& target,
                           UINT extra_flags);
  bool EnsureTaskbarProxyWindow();
  bool SetTaskbarProxyVisible(bool visible);
  void DestroyTaskbarProxyWindow();
  void TriggerTaskbarProxyRestore();
  static LRESULT CALLBACK TaskbarProxyWndProc(HWND hwnd, UINT message,
                                              WPARAM wparam,
                                              LPARAM lparam) noexcept;

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native window geometry channel for drift-free, mixed-DPI island placement.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      geometry_channel_;

  // Native updater channel using ShellExecuteW for reliable UAC/installer launch.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      updater_channel_;

  // Native Windows WinRT Toast notification channel & notifier.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      notification_channel_;
  std::unique_ptr<ToastNotifier> toast_notifier_;

  // Island geometry state (protected against WM_DPICHANGED / SM_CXMIN clamping).
  bool island_mode_ = false;
  bool island_style_applied_ = false;
  bool applying_native_bounds_ = false;
  double island_logical_width_ = 0.0;
  double island_logical_height_ = 0.0;
  std::wstring island_monitor_device_;

  // Last captured normal-mode physical bounds, Win32 style, and monitor device.
  bool has_saved_main_rect_ = false;
  bool has_saved_main_style_ = false;
  bool has_saved_main_exstyle_ = false;
  bool saved_had_appwindow_ = false;
  bool saved_main_maximized_ = false;
  DWORD saved_main_style_ = 0;
  RECT saved_main_rect_{};
  std::wstring saved_main_monitor_device_;

  // Minimized top-level Win32 proxy HWND that keeps Qingya's taskbar button
  // alive when the main HWND morphs into the WS_EX_TOOLWINDOW Dynamic Island.
  HWND taskbar_proxy_hwnd_ = nullptr;
  bool taskbar_proxy_class_registered_ = false;
  bool taskbar_proxy_visible_ = false;
  bool updating_taskbar_proxy_ = false;
  ULONGLONG taskbar_proxy_restore_tick_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
