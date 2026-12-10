#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shobjidl.h>
#include <windows.h>

#include <cstdlib>

#include "flutter_window.h"
#include "toast_notifier.h"
#include "utils.h"

#ifndef DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
#define DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 ((DPI_AWARENESS_CONTEXT) - 4)
#endif

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // 在任何窗口创建前声明 Per-Monitor V2，避免高分屏被位图拉伸发糊。
  ::SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

  // Windows 上 Impeller 在透明浮窗合成与文字清晰度上不如 Skia；
  // Release 包会忽略 FLUTTER_ENGINE_SWITCHES，因此在 DartProject 上显式关闭。
  // 参见 flutter/flutter#165761 等。
  _putenv_s("FLUTTER_ENGINE_SWITCHES", "1");
  _putenv_s("FLUTTER_ENGINE_SWITCH_1", "enable-impeller=false");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  bool is_island_process = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--island") {
      is_island_process = true;
      break;
    }
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!is_island_process && !::AttachConsole(ATTACH_PARENT_PROCESS) &&
      ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  // Pin explicit AppUserModelID early so taskbar & Windows Toast notifications
  // always associate with Qingya (main process only).
  if (!is_island_process) {
    ::SetCurrentProcessExplicitAppUserModelID(kQingyaAppUserModelId);
  }

  flutter::DartProject project(L"data");
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, is_island_process);
  if (is_island_process) {
    Win32Window::Point origin(0, 0);
    Win32Window::Size size(108, 18);
    const DWORD style = static_cast<DWORD>(WS_POPUP);
    const DWORD ex_style = static_cast<DWORD>(
        WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE);
    if (!window.CreateWithStyle(L"QingyaIsland", origin, size, style,
                                ex_style)) {
      ::CoUninitialize();
      return EXIT_FAILURE;
    }
    window.SetQuitOnClose(true);
  } else {
    Win32Window::Point origin(10, 10);
    Win32Window::Size size(1280, 720);
    // Title is also set from Dart via window_manager; keep a readable default.
    if (!window.Create(L"Qingya", origin, size)) {
      ::CoUninitialize();
      return EXIT_FAILURE;
    }
    // Close is handled in Dart (hide to tray / island). Only tray Exit destroys.
    window.SetQuitOnClose(false);
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
