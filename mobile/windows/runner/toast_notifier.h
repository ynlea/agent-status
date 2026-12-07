#ifndef RUNNER_TOAST_NOTIFIER_H_
#define RUNNER_TOAST_NOTIFIER_H_

#include <windows.h>

#include <memory>
#include <string>
#include <vector>

// Custom window message posted from WinRT toast activation callbacks back to
// the Flutter UI thread so MethodChannel invocations stay thread-safe.
inline constexpr UINT kWmQingyaToastActivated = WM_APP + 0x41;

// Stable AppUserModelID shared by process startup, Start Menu shortcut, and
// Inno Setup installer.
inline constexpr wchar_t kQingyaAppUserModelId[] = L"ynlea.Qingya";

struct ToastRequest {
  std::string title;
  std::string body;
  std::string attribution;
  std::string tag;
  std::string group;
  std::string payload;
  bool silent = false;
};

// Native Windows WinRT Toast notifier for unpackaged Win32 Flutter builds.
// Compiled cleanly with /W4 /WX and _HAS_EXCEPTIONS=0.
class ToastNotifier {
 public:
  explicit ToastNotifier(HWND target_hwnd);
  ~ToastNotifier();

  ToastNotifier(const ToastNotifier&) = delete;
  ToastNotifier& operator=(const ToastNotifier&) = delete;

  bool Show(const ToastRequest& req, std::string* error_out);
  std::vector<std::string> DrainActivations();
  void Shutdown();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_TOAST_NOTIFIER_H_
